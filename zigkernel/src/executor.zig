//! Phase 2 stateless Zig cell compiler and streaming executor.
//!
//! Compiles each wrapped cell with `zig build-exe` (Debug mode, sharing a persistent
//! session `.zig-cache` on `/dev/shm` or `/tmp`), streams child `stdout` and `stderr`
//! concurrently in real time, remaps compile and runtime `cell.zig` line numbers, and
//! supports race-free immediate child termination on `interrupt_request`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const protocol = @import("protocol.zig");
const wrapper = @import("wrapper.zig");

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_chunk: *const fn (ctx: *anyopaque, stream_name: []const u8, bytes: []const u8) void,

    pub fn emit(self: StreamSink, stream_name: []const u8, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.on_chunk(self.ctx, stream_name, bytes);
    }
};

pub const ExecutionOutcome = union(enum) {
    ok,
    err: wrapper.RemappedDiagnostics,

    pub fn deinit(self: *ExecutionOutcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => {},
            .err => |*diag| diag.deinit(gpa),
        }
        self.* = .ok;
    }
};

const ActiveChild = struct {
    mutex: Io.Mutex = .init,
    executing: bool = false,
    interrupted: std.atomic.Value(bool) = .init(false),
    pid: ?std.process.Child.Id = null,
    pidfd: ?std.posix.fd_t = null,

    fn beginExecution(self: *ActiveChild, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.executing = true;
        self.interrupted.store(false, .release);
        self.pid = null;
        self.pidfd = null;
    }

    fn endExecution(self: *ActiveChild, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closePidfdLocked();
        self.pid = null;
        self.executing = false;
    }

    fn registerChild(self: *ActiveChild, io: Io, pid: std.process.Child.Id) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.interrupted.load(.acquire)) {
            killPid(pid, null);
            return;
        }
        self.pid = pid;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.syscall2(.pidfd_open, @as(u32, @bitCast(pid)), 0);
            if (linux.errno(rc) == .SUCCESS) {
                self.pidfd = @intCast(rc);
            }
        }
    }

    fn clearChild(self: *ActiveChild, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closePidfdLocked();
        self.pid = null;
    }

    fn interrupt(self: *ActiveChild, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (!self.executing) return false;
        self.interrupted.store(true, .release);
        if (self.pid) |pid| {
            killPid(pid, self.pidfd);
            return true;
        }
        return true;
    }

    fn closePidfdLocked(self: *ActiveChild) void {
        if (builtin.os.tag == .linux) {
            if (self.pidfd) |fd| {
                _ = std.os.linux.close(fd);
                self.pidfd = null;
            }
        }
    }
};

fn killPid(pid: std.process.Child.Id, pidfd: ?std.posix.fd_t) void {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        if (pidfd) |fd| {
            const rc = linux.syscall4(
                .pidfd_send_signal,
                @as(u32, @bitCast(fd)),
                @intFromEnum(std.posix.SIG.KILL),
                0,
                0,
            );
            if (linux.errno(rc) == .SUCCESS) return;
        }
        _ = linux.kill(pid, .KILL);
    } else if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        std.posix.kill(pid, .KILL) catch {};
    }
}

fn pathExists(io: Io, abs_path: []const u8) bool {
    const f = Io.Dir.openFileAbsolute(io, abs_path, .{ .mode = .read_only }) catch return false;
    f.close(io);
    return true;
}

/// Resolve the Zig compiler executable:
/// 1. Explicit `--zig` CLI override
/// 2. `ZIG` environment variable
/// 3. `zig` found on `PATH`
/// 4. `$HOME/.local/bin/zig` (common WSL2/Linux user install path)
/// 5. Fallback `"zig"`
pub fn resolveZigExecutable(
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    override_path: ?[]const u8,
) ![]u8 {
    if (override_path) |p| {
        if (p.len > 0) return gpa.dupe(u8, p);
    }
    if (environ_map.get("ZIG")) |env_zig| {
        if (env_zig.len > 0) return gpa.dupe(u8, env_zig);
    }
    if (environ_map.get("PATH")) |path_val| {
        var it = std.mem.splitScalar(u8, path_val, std.fs.path.delimiter);
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const candidate = try std.fs.path.join(gpa, &.{ dir, "zig" });
            if (std.fs.path.isAbsolute(candidate) and pathExists(io, candidate)) {
                return candidate;
            }
            gpa.free(candidate);
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            const candidate = try std.fs.path.join(gpa, &.{ home, ".local", "bin", "zig" });
            if (pathExists(io, candidate)) {
                return candidate;
            }
            gpa.free(candidate);
        }
    }
    return gpa.dupe(u8, "zig");
}

pub const Executor = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    zig_exe: []u8,
    session_dir_path: []u8,
    cache_dir_path: []u8,
    cell_src_path: []u8,
    cell_bin_path: []u8,
    emit_bin_arg: []u8,
    session_dir: Io.Dir,
    exec_mutex: Io.Mutex,
    active: ActiveChild,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        environ_map: *const std.process.Environ.Map,
        zig_override: ?[]const u8,
    ) !Executor {
        const zig_exe = try resolveZigExecutable(gpa, io, environ_map, zig_override);
        errdefer gpa.free(zig_exe);

        const uuid = protocol.generateUuidV4(io);
        const dir_name = uuid[0..13];

        // Prefer tmpfs (/dev/shm) for fast scratch compiles; fall back cleanly to /tmp.
        const session_dir_path = blk: {
            if (builtin.os.tag == .linux) {
                const shm_path = try std.fmt.allocPrint(gpa, "/dev/shm/zigkernel-{s}", .{dir_name});
                if (Io.Dir.cwd().createDirPath(io, shm_path)) {
                    break :blk shm_path;
                } else |_| {
                    gpa.free(shm_path);
                }
            }
            const tmp_path = try std.fmt.allocPrint(gpa, "/tmp/zigkernel-{s}", .{dir_name});
            try Io.Dir.cwd().createDirPath(io, tmp_path);
            break :blk tmp_path;
        };
        errdefer {
            Io.Dir.cwd().deleteTree(io, session_dir_path) catch {};
            gpa.free(session_dir_path);
        }

        const session_dir = try Io.Dir.openDirAbsolute(io, session_dir_path, .{});
        errdefer session_dir.close(io);

        const cache_dir_path = try std.fs.path.join(gpa, &.{ session_dir_path, ".zig-cache" });
        errdefer gpa.free(cache_dir_path);

        const cell_src_path = try std.fs.path.join(gpa, &.{ session_dir_path, "cell.zig" });
        errdefer gpa.free(cell_src_path);

        const cell_bin_path = try std.fs.path.join(gpa, &.{ session_dir_path, "cell_bin" });
        errdefer gpa.free(cell_bin_path);

        const emit_bin_arg = try std.fmt.allocPrint(gpa, "-femit-bin={s}", .{cell_bin_path});
        errdefer gpa.free(emit_bin_arg);

        return .{
            .gpa = gpa,
            .io = io,
            .environ_map = environ_map,
            .zig_exe = zig_exe,
            .session_dir_path = session_dir_path,
            .cache_dir_path = cache_dir_path,
            .cell_src_path = cell_src_path,
            .cell_bin_path = cell_bin_path,
            .emit_bin_arg = emit_bin_arg,
            .session_dir = session_dir,
            .exec_mutex = .init,
            .active = .{},
        };
    }

    pub fn deinit(self: *Executor) void {
        _ = self.interrupt();
        self.session_dir.close(self.io);
        Io.Dir.cwd().deleteTree(self.io, self.session_dir_path) catch {};
        self.gpa.free(self.emit_bin_arg);
        self.gpa.free(self.cell_bin_path);
        self.gpa.free(self.cell_src_path);
        self.gpa.free(self.cache_dir_path);
        self.gpa.free(self.session_dir_path);
        self.gpa.free(self.zig_exe);
    }

    /// Forcibly terminate any active compilation or running cell process.
    pub fn interrupt(self: *Executor) bool {
        return self.active.interrupt(self.io);
    }

    /// Wrap, compile (Debug), and execute a Zig cell, streaming stdout/stderr live.
    pub fn executeCell(
        self: *Executor,
        code: []const u8,
        sink: ?StreamSink,
    ) !ExecutionOutcome {
        self.exec_mutex.lockUncancelable(self.io);
        defer self.exec_mutex.unlock(self.io);

        self.active.beginExecution(self.io);
        defer self.active.endExecution(self.io);

        var wrapped = try wrapper.wrapCell(self.gpa, code);
        defer wrapped.deinit(self.gpa);

        // Empty cells succeed instantly without invoking the compiler.
        if (wrapped.mode == .empty) return .ok;

        try writeFileAtomic(self.session_dir, self.io, "cell.zig", wrapped.source);
        self.session_dir.deleteFile(self.io, "cell_bin") catch {};

        // Stage 1: Compile in Debug mode (warm local session cache + global cache).
        if (try self.compileCell(wrapped.header_lines)) |err_diag| {
            return .{ .err = err_diag };
        }
        defer self.session_dir.deleteFile(self.io, "cell_bin") catch {};

        if (self.active.interrupted.load(.acquire)) {
            return .{ .err = try makeInterruptedError(self.gpa) };
        }

        // Stage 2: Execute compiled binary with concurrent stdout/stderr streaming.
        return self.runCompiledBinary(wrapped.header_lines, sink);
    }

    fn compileCell(self: *Executor, header_lines: usize) !?wrapper.RemappedDiagnostics {
        var child = std.process.spawn(self.io, .{
            .argv = &.{
                self.zig_exe,
                "build-exe",
                self.cell_src_path,
                self.emit_bin_arg,
                "--cache-dir",
                self.cache_dir_path,
                "--color",
                "off",
            },
            .cwd = .{ .dir = self.session_dir },
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| {
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "Failed to spawn Zig compiler '{s}': {s}",
                .{ self.zig_exe, @errorName(err) },
            );
            errdefer self.gpa.free(msg);
            const tb = try self.gpa.alloc([]u8, 1);
            tb[0] = try self.gpa.dupe(u8, msg);
            return .{
                .ename = try self.gpa.dupe(u8, "ToolchainError"),
                .evalue = msg,
                .traceback = tb,
            };
        };
        errdefer {
            self.active.clearChild(self.io);
            child.kill(self.io);
        }

        if (child.id) |pid| {
            self.active.registerChild(self.io, pid);
        }

        var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(self.gpa, self.io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();

        while (mr.fill(4096, .none)) |_| {} else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        mr.checkAnyError() catch {};

        const term = try child.wait(self.io);
        self.active.clearChild(self.io);

        if (self.active.interrupted.load(.acquire)) {
            return try makeInterruptedError(self.gpa);
        }
        if (term.success()) return null;

        const stderr_bytes = try mr.toOwnedSlice(1);
        defer self.gpa.free(stderr_bytes);
        const stdout_bytes = try mr.toOwnedSlice(0);
        defer self.gpa.free(stdout_bytes);

        const diag_src = if (stderr_bytes.len > 0) stderr_bytes else stdout_bytes;
        return try wrapper.remapCompileDiagnostics(self.gpa, diag_src, self.cell_src_path, header_lines);
    }

    const StdoutPumpCtx = struct {
        io: Io,
        file: Io.File,
        sink: ?StreamSink,
    };

    fn pumpStdoutThread(ctx: StdoutPumpCtx) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = ctx.file.readStreaming(ctx.io, &.{&buf}) catch break;
            if (n == 0) break;
            if (ctx.sink) |s| {
                s.emit("stdout", buf[0..n]);
            }
        }
    }

    fn runCompiledBinary(
        self: *Executor,
        header_lines: usize,
        sink: ?StreamSink,
    ) !ExecutionOutcome {
        var child = try std.process.spawn(self.io, .{
            .argv = &.{self.cell_bin_path},
            .cwd = .inherit,
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer {
            self.active.clearChild(self.io);
            child.kill(self.io);
        }

        if (child.id) |pid| {
            self.active.registerChild(self.io, pid);
        }

        // Stream stdout on a dedicated OS thread while streaming stderr concurrently here
        // BEFORE calling child.wait(io), preventing any pipe deadlock and delivering live output.
        const stdout_thread = try std.Thread.spawn(.{}, pumpStdoutThread, .{StdoutPumpCtx{
            .io = self.io,
            .file = child.stdout.?,
            .sink = sink,
        }});

        var stderr_capture: std.ArrayList(u8) = .empty;
        defer stderr_capture.deinit(self.gpa);
        const max_capture_bytes: usize = 16 * 1024;

        var err_buf: [4096]u8 = undefined;
        while (true) {
            const n = child.stderr.?.readStreaming(self.io, &.{&err_buf}) catch break;
            if (n == 0) break;
            const chunk = err_buf[0..n];

            // Rewrite temporary session path -> clean `cell.zig:<mapped_line>` when present.
            if (std.mem.indexOf(u8, chunk, self.session_dir_path) != null or
                (header_lines > 0 and std.mem.indexOf(u8, chunk, "cell.zig:") != null))
            {
                const mapped = try remapStderrChunk(self.gpa, chunk, self.cell_src_path, header_lines);
                defer self.gpa.free(mapped);
                if (sink) |s| s.emit("stderr", mapped);
                appendRollingTail(self.gpa, &stderr_capture, mapped, max_capture_bytes);
            } else {
                if (sink) |s| s.emit("stderr", chunk);
                appendRollingTail(self.gpa, &stderr_capture, chunk, max_capture_bytes);
            }
        }

        stdout_thread.join();

        const term = try child.wait(self.io);
        self.active.clearChild(self.io);

        if (self.active.interrupted.load(.acquire)) {
            return .{ .err = try makeInterruptedError(self.gpa) };
        }
        if (term.success()) return .ok;

        return .{ .err = try buildRuntimeError(self.gpa, term, stderr_capture.items) };
    }
};

fn appendRollingTail(gpa: std.mem.Allocator, list: *std.ArrayList(u8), data: []const u8, max_bytes: usize) void {
    if (max_bytes == 0) return;
    if (data.len >= max_bytes) {
        list.clearRetainingCapacity();
        list.appendSlice(gpa, data[data.len - max_bytes ..]) catch {};
        return;
    }
    const total = list.items.len + data.len;
    if (total > max_bytes) {
        const drop = total - max_bytes;
        const keep = list.items.len - drop;
        @memmove(list.items[0..keep], list.items[drop..]);
        list.items.len = keep;
    }
    list.appendSlice(gpa, data) catch {};
}

fn remapStderrChunk(
    gpa: std.mem.Allocator,
    chunk: []const u8,
    cell_src_path: []const u8,
    header_lines: usize,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var it = std.mem.splitScalar(u8, chunk, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const mapped = try wrapper.remapLine(gpa, line, cell_src_path, header_lines);
        defer gpa.free(mapped);
        try out.writer.writeAll(mapped);
    }
    return out.toOwnedSlice();
}

fn makeInterruptedError(gpa: std.mem.Allocator) !wrapper.RemappedDiagnostics {
    const ename = try gpa.dupe(u8, "KeyboardInterrupt");
    errdefer gpa.free(ename);
    const evalue = try gpa.dupe(u8, "Execution interrupted");
    errdefer gpa.free(evalue);
    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try gpa.dupe(u8, "KeyboardInterrupt: Execution interrupted");
    return .{ .ename = ename, .evalue = evalue, .traceback = tb };
}

fn buildRuntimeError(
    gpa: std.mem.Allocator,
    term: std.process.Child.Term,
    stderr_text: []const u8,
) !wrapper.RemappedDiagnostics {
    var ename_lit: []const u8 = "RuntimeError";
    var extracted_value: ?[]const u8 = null;

    var it = std.mem.splitScalar(u8, stderr_text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (std.mem.indexOf(u8, line, "panic: ")) |idx| {
            ename_lit = "Panic";
            extracted_value = line[idx + "panic: ".len ..];
        } else if (std.mem.startsWith(u8, line, "error: ")) {
            ename_lit = "ZigError";
            extracted_value = line["error: ".len..];
        }
    }

    const evalue: []u8 = if (extracted_value) |ev|
        try gpa.dupe(u8, ev)
    else switch (term) {
        .exited => |code| try std.fmt.allocPrint(gpa, "Process exited with status {d}", .{code}),
        .signal => |sig| blk: {
            ename_lit = "Signal";
            break :blk try std.fmt.allocPrint(gpa, "Process terminated by signal {t}", .{sig});
        },
        .stopped => |sig| try std.fmt.allocPrint(gpa, "Process stopped by signal {t}", .{sig}),
        .unknown => |v| try std.fmt.allocPrint(gpa, "Process terminated abnormally ({d})", .{v}),
    };
    errdefer gpa.free(evalue);

    const ename = try gpa.dupe(u8, ename_lit);
    errdefer gpa.free(ename);

    // Keep traceback concise since full runtime stderr already streamed live to the cell.
    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });

    return .{
        .ename = ename,
        .evalue = evalue,
        .traceback = tb,
    };
}

fn writeFileAtomic(dir: Io.Dir, io: Io, sub_path: []const u8, contents: []const u8) !void {
    var atomic = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, contents);
    try atomic.replace(io);
}
