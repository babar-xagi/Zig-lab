//! Phase 4 Stateful Hot-Reload Cell Executor (with Phase 2 stateless fallback).
//!
//! Default fast path (`hot_reload = true` on Linux):
//!   1. Classifies and prepares each cell in-process (`session.zig`) via `std.zig.Ast`:
//!      magics (`%reset`, `%vars`), declarations (`prelude.zig`), live variables (`SlotStore`),
//!      stale-variable invalidation, and trailing expression echoing (`rt.show(...)`).
//!   2. Rebuilds `libsession.so` via the long-lived compiler daemon (`compiler.zig`)
//!      running `zig build-lib -fincremental --listen=-` in a tmpfs session folder.
//!   3. Sparse-copies `(local_cache)` `.so` to a unique generation path (`session_gen_<N>.so`).
//!   4. Loads (`dlopen`, never `dlclose`) and executes inside the isolated persistent worker
//!      process (`worker.zig`), streaming `stdout`, `stderr`, `display_data`, and `execute_result`
//!      live and automatically restarting the worker after any panic, segfault, or interrupt.
//!
//! Fallback path (`--no-hotreload`):
//!   Stateless `zig build-exe` compilation & execution (Phase 2).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const protocol = @import("protocol.zig");
const wrapper = @import("wrapper.zig");
const session = @import("session.zig");
const intellisense = @import("intellisense.zig");
const compiler = @import("compiler.zig");
const worker = @import("worker.zig");

pub const StreamSink = worker.StreamSink;
pub const DisplaySink = worker.DisplaySink;
pub const ResultSink = worker.ResultSink;
pub const InputSink = worker.InputSink;
pub const InputReplyData = worker.InputReplyData;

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

pub const ExecutionTimings = struct {
    wrap_ns: i96 = 0,
    build_ns: i96 = 0,
    copy_ns: i96 = 0,
    run_ns: i96 = 0,
    cached_hit: bool = false,
    hot_reload: bool = true,
    optimize_mode: compiler.OptimizeMode = .debug,
    valid: bool = false,

    pub fn formatReport(self: ExecutionTimings, gpa: std.mem.Allocator) ![]u8 {
        const toMs = struct {
            fn f(ns: i96) f64 {
                if (ns <= 0) return 0.0;
                return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
            }
        }.f;
        const wrap_ms = toMs(self.wrap_ns);
        const build_ms = toMs(self.build_ns);
        const copy_ms = toMs(self.copy_ns);
        const run_ms = toMs(self.run_ns);
        const total_ms = wrap_ms + build_ms + copy_ms + run_ms;
        const cache_str = if (self.cached_hit) "hit" else "miss";
        return std.fmt.allocPrint(
            gpa,
            "[timing] mode={s} cache={s} | parse: {d:.2} ms | compile: {d:.2} ms | copy: {d:.2} ms | run: {d:.2} ms | total: {d:.2} ms\n",
            .{ self.optimize_mode.displayName(), cache_str, wrap_ms, build_ms, copy_ms, run_ms, total_ms },
        );
    }
};

pub const ExecutorOptions = struct {
    zig_override: ?[]const u8 = null,
    worker_exe_override: ?[]const u8 = null,
    hot_reload: bool = (builtin.os.tag == .linux),
    allow_unknown_zig: bool = false,
    skip_version_check: bool = false,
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

pub const resolveZigExecutable = compiler.resolveZigExecutable;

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

    hot_reload: bool,
    session_state: session.SessionState,
    compiler_daemon: ?*compiler.CompilerDaemon,
    worker_sup: ?*worker.WorkerSupervisor,
    executing: std.atomic.Value(bool),
    compiling: std.atomic.Value(bool),
    cancel_requested: std.atomic.Value(bool) = .init(false),
    last_timings: ExecutionTimings,

    // Phase 2 stateless fallback state
    active: ActiveChild,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        environ_map: *const std.process.Environ.Map,
        opts: ExecutorOptions,
    ) !Executor {
        const zig_exe = try compiler.resolveZigExecutable(gpa, io, environ_map, opts.zig_override);
        errdefer gpa.free(zig_exe);

        if (!opts.skip_version_check) {
            const env_allow = if (environ_map.get("ZIGKERNEL_ALLOW_UNKNOWN_ZIG")) |v|
                (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true"))
            else
                false;
            var vchk = try compiler.verifyZigVersion(gpa, io, environ_map, zig_exe, opts.allow_unknown_zig or env_allow);
            defer vchk.deinit(gpa);
            switch (vchk) {
                .ok => {},
                .incompatible => return error.UnsupportedZigVersion,
                .spawn_error => return error.ZigNotFound,
            }
        }

        const uuid = protocol.generateUuidV4(io);
        const dir_name = uuid[0..13];

        // Prefer tmpfs (/dev/shm) for fast incremental workspaces; fall back cleanly to /tmp.
        const session_dir_path = blk: {
            if (builtin.os.tag == .linux) {
                const shm_path = try std.fmt.allocPrint(gpa, "/dev/shm/zigkernel-{s}", .{dir_name});
                if (Io.Dir.cwd().createDirPath(io, shm_path)) {
                    break :blk shm_path;
                } else |_| {
                    gpa.free(shm_path);
                }
            }
            const tmp_root: []const u8 = if (builtin.os.tag == .windows)
                (environ_map.get("TEMP") orelse environ_map.get("TMP") orelse ".")
            else
                "/tmp";
            const tmp_dir_name = try std.fmt.allocPrint(gpa, "zigkernel-{s}", .{dir_name});
            defer gpa.free(tmp_dir_name);
            const tmp_path = try std.fs.path.join(gpa, &.{ tmp_root, tmp_dir_name });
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

        var compiler_daemon: ?*compiler.CompilerDaemon = null;
        errdefer if (compiler_daemon) |cd| cd.deinit();

        var worker_sup: ?*worker.WorkerSupervisor = null;
        errdefer if (worker_sup) |ws| ws.deinit();

        if (opts.hot_reload) {
            const worker_override = opts.worker_exe_override orelse environ_map.get("ZIGKERNEL_WORKER_EXE");
            compiler_daemon = try compiler.CompilerDaemon.init(
                gpa,
                io,
                environ_map,
                zig_exe,
                session_dir,
                session_dir_path,
                cell_src_path,
                true, // pre-warm asynchronously in background at startup
            );
            worker_sup = try worker.WorkerSupervisor.init(
                gpa,
                io,
                environ_map,
                worker_override,
                session_dir_path,
                cell_src_path,
            );
            // Pre-spawn the persistent worker right away (~2 ms) so it is warm before cell 1.
            _ = worker_sup.?.ensureWorker() catch {};
        }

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
            .hot_reload = opts.hot_reload,
            .session_state = session.SessionState.init(gpa),
            .compiler_daemon = compiler_daemon,
            .worker_sup = worker_sup,
            .executing = .init(false),
            .compiling = .init(false),
            .last_timings = .{ .hot_reload = opts.hot_reload },
            .active = .{},
        };
    }

    pub fn deinit(self: *Executor) void {
        _ = self.interrupt();
        self.session_state.deinit();
        if (self.worker_sup) |ws| {
            ws.deinit();
            self.worker_sup = null;
        }
        if (self.compiler_daemon) |cd| {
            cd.deinit();
            self.compiler_daemon = null;
        }
        self.session_dir.close(self.io);
        Io.Dir.cwd().deleteTree(self.io, self.session_dir_path) catch {};
        self.gpa.free(self.emit_bin_arg);
        self.gpa.free(self.cell_bin_path);
        self.gpa.free(self.cell_src_path);
        self.gpa.free(self.cache_dir_path);
        self.gpa.free(self.session_dir_path);
        self.gpa.free(self.zig_exe);
    }

    pub fn workerRestarts(self: *const Executor) u64 {
        if (self.worker_sup) |ws| return ws.workerRestarts();
        return 0;
    }

    /// Forcibly terminate any active compilation or running cell process.
    pub fn interrupt(self: *Executor) bool {
        if (!self.hot_reload) {
            return self.active.interrupt(self.io);
        }
        if (!self.executing.load(.acquire)) return false;

        var hit = false;
        // Pair with the stage transition below. If control observes compilation,
        // the executor must see cancellation before dispatching the library.
        self.cancel_requested.store(true, .seq_cst);
        if (self.compiling.load(.seq_cst)) {
            if (self.compiler_daemon) |cd| {
                cd.interrupt();
                hit = true;
            }
        } else {
            if (self.worker_sup) |ws| {
                if (ws.interrupt()) hit = true;
            }
        }
        return hit;
    }

    /// Compute code completions against live session declarations, variables, and Zig std/rt symbols.
    pub fn completeCode(
        self: *Executor,
        code: []const u8,
        cursor_pos: usize,
    ) !intellisense.CompleteResult {
        self.exec_mutex.lockUncancelable(self.io);
        defer self.exec_mutex.unlock(self.io);
        return intellisense.complete(self.gpa, &self.session_state, code, cursor_pos);
    }

    /// Compute hover inspection info for the symbol at `cursor_pos`.
    pub fn inspectCode(
        self: *Executor,
        code: []const u8,
        cursor_pos: usize,
        detail_level: u8,
    ) !intellisense.InspectResult {
        self.exec_mutex.lockUncancelable(self.io);
        defer self.exec_mutex.unlock(self.io);
        return intellisense.inspect(self.gpa, &self.session_state, code, cursor_pos, detail_level);
    }

    /// Wrap, build, and execute a Zig cell, streaming stdout/stderr/display_data/execute_result live.
    pub fn executeCell(
        self: *Executor,
        code: []const u8,
        sink: ?StreamSink,
        display_sink: ?DisplaySink,
        result_sink: ?ResultSink,
        input_sink: ?InputSink,
    ) !ExecutionOutcome {
        if (self.hot_reload) {
            return self.executeHotReload(code, sink, display_sink, result_sink, input_sink);
        }
        return self.executeStateless(code, sink);
    }

    fn executeHotReload(
        self: *Executor,
        code: []const u8,
        sink: ?StreamSink,
        display_sink: ?DisplaySink,
        result_sink: ?ResultSink,
        input_sink: ?InputSink,
    ) !ExecutionOutcome {
        self.exec_mutex.lockUncancelable(self.io);
        defer self.exec_mutex.unlock(self.io);

        const cd = self.compiler_daemon.?;
        const ws = self.worker_sup.?;

        cd.clearInterrupt();
        ws.clearInterrupt();
        self.cancel_requested.store(false, .release);
        self.executing.store(true, .release);
        defer self.executing.store(false, .release);

        const t_wrap0 = Io.Clock.Timestamp.now(self.io, .awake);
        var prep = try self.session_state.prepareCell(code);
        defer prep.deinit(self.gpa);
        const wrap_ns = t_wrap0.untilNow(self.io).raw.nanoseconds;

        switch (prep) {
            .empty => {
                return .ok;
            },
            .magic_reset => {
                self.session_state.clear();
                ws.clearSlots();
                if (sink) |s| s.emit("stdout", "Session reset: cleared declarations and variables.\n");
                return .ok;
            },
            .magic_vars => |report| {
                if (sink) |s| s.emit("stdout", report);
                return .ok;
            },
            .magic_time_last => {
                if (self.last_timings.valid) {
                    const rep = try self.last_timings.formatReport(self.gpa);
                    defer self.gpa.free(rep);
                    if (sink) |s| s.emit("stdout", rep);
                } else {
                    if (sink) |s| s.emit("stdout", "No cell execution timed yet.\n");
                }
                return .ok;
            },
            .magic_flags => |args| {
                var res = try cd.reconfigureFlags(args);
                defer res.deinit(self.gpa);
                switch (res) {
                    .ok => |report| {
                        if (sink) |s| s.emit("stdout", report);
                        return .ok;
                    },
                    .err => |msg| {
                        return .{ .err = try makeSimpleNamedError(self.gpa, "MagicError", msg) };
                    },
                }
            },
            .magic_fmt => |opt_src| {
                const owned_prelude: ?[]u8 = if (opt_src == null)
                    try self.session_state.renderUserDeclsForFormat(self.gpa)
                else
                    null;
                defer if (owned_prelude) |p| self.gpa.free(p);

                const src_to_fmt = opt_src orelse owned_prelude.?;
                if (std.mem.trim(u8, src_to_fmt, " \t\r\n").len == 0) {
                    if (sink) |s| s.emit("stdout", "No Zig code to format.\n");
                    return .ok;
                }

                var fmt_res = try self.formatZigSource(src_to_fmt);
                defer fmt_res.deinit(self.gpa);
                switch (fmt_res) {
                    .ok => |formatted| {
                        if (sink) |s| s.emit("stdout", formatted);
                        return .ok;
                    },
                    .err => |msg| {
                        return .{ .err = try makeSimpleNamedError(self.gpa, "FormatError", msg) };
                    },
                }
            },
            .magic_error => |*diag| {
                const moved = diag.*;
                diag.* = .{ .ename = &.{}, .evalue = &.{}, .traceback = &.{} };
                return .{ .err = moved };
            },
            .stale_error => |*diag| {
                const moved = diag.*;
                diag.* = .{ .ename = &.{}, .evalue = &.{}, .traceback = &.{} };
                return .{ .err = moved };
            },
            .compile => |*c| {
                const effective_opt = c.release_mode orelse cd.config.optimize;

                // Stage 1: Build shared library (incremental Debug compiler daemon OR isolated release build-lib)
                self.compiling.store(true, .release);
                var build_res = blk: {
                    defer self.compiling.store(false, .seq_cst);
                    if (effective_opt == .debug) {
                        break :blk try cd.buildCellWithPrelude(c.cell_source, c.prelude_source, c.header_lines, c.prelude_spans);
                    } else {
                        break :blk try cd.buildOptimizedCell(c.cell_source, c.prelude_source, c.header_lines, effective_opt, c.prelude_spans);
                    }
                };
                defer build_res.deinit(self.gpa);
                if (self.cancel_requested.load(.seq_cst)) {
                    return .{ .err = try makeInterruptedError(self.gpa) };
                }

                switch (build_res) {
                    .compile_error => |*diag| {
                        // Transactional rollback: discard c.staged without writing prelude.zig to disk!
                        const moved = diag.*;
                        diag.* = .{ .ename = &.{}, .evalue = &.{}, .traceback = &.{} };
                        return .{ .err = moved };
                    },
                    .interrupted => return .{ .err = try makeInterruptedError(self.gpa) },
                    .daemon_error => |msg| {
                        return .{ .err = try makeSimpleNamedError(self.gpa, "ToolchainError", msg) };
                    },
                    .ok => |built| {
                        // Evict worker slots invalidated by redefined declarations before running.
                        for (c.staged.invalidated_slots.items) |slot_name| {
                            ws.deleteSlot(slot_name);
                        }

                        const restarts_before = ws.workerRestarts();

                        // Stage 2: Load & execute inside persistent isolated worker process
                        var run_res = try ws.runSharedLibrary(
                            built.so_abs_path,
                            c.header_lines,
                            sink,
                            display_sink,
                            result_sink,
                            input_sink,
                        );
                        defer run_res.deinit(self.gpa);

                        if (ws.workerRestarts() != restarts_before) {
                            // Worker crashed or was killed: declarations survive, live worker vars are lost.
                            self.session_state.markLiveVarsLost();
                        }

                        switch (run_res) {
                            .ok => |ok_info| {
                                self.session_state.commit(&c.staged);
                                self.last_timings = .{
                                    .wrap_ns = wrap_ns,
                                    .build_ns = built.build_ns,
                                    .copy_ns = built.copy_ns,
                                    .run_ns = ok_info.run_ns,
                                    .cached_hit = built.cached_hit,
                                    .hot_reload = true,
                                    .optimize_mode = effective_opt,
                                    .valid = true,
                                };
                                if (c.want_time) {
                                    const timing_report = try self.last_timings.formatReport(self.gpa);
                                    defer self.gpa.free(timing_report);
                                    if (sink) |s| s.emit("stdout", timing_report);
                                }
                                return .ok;
                            },
                            .interrupted => return .{ .err = try makeInterruptedError(self.gpa) },
                            .err => |*diag| {
                                const moved = diag.*;
                                diag.* = .{ .ename = &.{}, .evalue = &.{}, .traceback = &.{} };
                                return .{ .err = moved };
                            },
                        }
                    },
                }
            },
        }
    }

    const FormatResult = union(enum) {
        ok: []u8,
        err: []u8,

        fn deinit(self: *FormatResult, gpa: std.mem.Allocator) void {
            switch (self.*) {
                .ok => |s| gpa.free(s),
                .err => |s| gpa.free(s),
            }
            self.* = .{ .ok = &.{} };
        }
    };

    fn runZigFmtStdin(self: *Executor, input_src: []const u8) !FormatResult {
        var child = std.process.spawn(self.io, .{
            .argv = &.{ self.zig_exe, "fmt", "--stdin" },
            .cwd = .{ .dir = self.session_dir },
            .environ_map = self.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| {
            return .{ .err = try std.fmt.allocPrint(self.gpa, "Failed to spawn '{s} fmt --stdin': {s}", .{
                self.zig_exe,
                @errorName(err),
            }) };
        };
        errdefer child.kill(self.io);

        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(self.io, input_src) catch {};
            stdin_file.close(self.io);
            child.stdin = null;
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
        const stdout_bytes = try mr.toOwnedSlice(0);
        errdefer self.gpa.free(stdout_bytes);
        const stderr_bytes = try mr.toOwnedSlice(1);
        defer self.gpa.free(stderr_bytes);

        if (term.success()) {
            return .{ .ok = stdout_bytes };
        }
        self.gpa.free(stdout_bytes);
        const msg = if (stderr_bytes.len > 0)
            try self.gpa.dupe(u8, std.mem.trim(u8, stderr_bytes, " \t\r\n"))
        else
            try self.gpa.dupe(u8, "zig fmt failed to parse Zig source");
        return .{ .err = msg };
    }

    /// Format Zig source via `zig fmt --stdin`, automatically supporting both top-level declarations
    /// and bare notebook statement blocks (by temporarily wrapping inside a function if needed).
    fn formatZigSource(self: *Executor, src: []const u8) !FormatResult {
        var direct = try self.runZigFmtStdin(src);
        if (direct == .ok) return direct;

        // Fallback: try formatting as a statement block inside a temporary wrapper function!
        const wrapped = try std.fmt.allocPrint(self.gpa, "pub fn __zk_fmt() void {{\n{s}\n}}\n", .{src});
        defer self.gpa.free(wrapped);

        var wrapped_res = try self.runZigFmtStdin(wrapped);
        if (wrapped_res != .ok) {
            wrapped_res.deinit(self.gpa);
            return direct;
        }
        direct.deinit(self.gpa);
        defer wrapped_res.deinit(self.gpa);

        const formatted_full = wrapped_res.ok;
        const header = "pub fn __zk_fmt() void {\n";
        if (!std.mem.startsWith(u8, formatted_full, header)) {
            return .{ .ok = try self.gpa.dupe(u8, formatted_full) };
        }
        var inner = formatted_full[header.len..];
        if (std.mem.endsWith(u8, inner, "}\n")) {
            inner = inner[0 .. inner.len - 2];
        } else if (std.mem.endsWith(u8, inner, "}")) {
            inner = inner[0 .. inner.len - 1];
        }

        // Unindent one 4-space level cleanly
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        var it = std.mem.splitScalar(u8, inner, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try out.writer.writeByte('\n');
            first = false;
            if (std.mem.startsWith(u8, line, "    ")) {
                try out.writer.writeAll(line[4..]);
            } else {
                try out.writer.writeAll(line);
            }
        }
        return .{ .ok = try out.toOwnedSlice() };
    }

    // ========================================================================
    // Phase 2 Stateless Fallback (`--no-hotreload`)
    // ========================================================================

    fn executeStateless(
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

        if (wrapped.mode == .empty) return .ok;

        try compiler.atomicWriteFile(self.session_dir, self.io, "cell.zig", wrapped.source);
        self.session_dir.deleteFile(self.io, "cell_bin") catch {};

        if (try self.compileStateless(wrapped.header_lines)) |err_diag| {
            return .{ .err = err_diag };
        }
        defer self.session_dir.deleteFile(self.io, "cell_bin") catch {};

        if (self.active.interrupted.load(.acquire)) {
            return .{ .err = try makeInterruptedError(self.gpa) };
        }

        return self.runCompiledBinary(wrapped.header_lines, sink);
    }

    fn compileStateless(self: *Executor, header_lines: usize) !?wrapper.RemappedDiagnostics {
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

fn makeSimpleNamedError(gpa: std.mem.Allocator, ename_lit: []const u8, msg: []const u8) !wrapper.RemappedDiagnostics {
    const ename = try gpa.dupe(u8, ename_lit);
    errdefer gpa.free(ename);
    const evalue = try gpa.dupe(u8, msg);
    errdefer gpa.free(evalue);
    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });
    return .{ .ename = ename, .evalue = evalue, .traceback = tb };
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

    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });

    return .{
        .ename = ename,
        .evalue = evalue,
        .traceback = tb,
    };
}
