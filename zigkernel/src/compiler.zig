//! Phase 3 Long-Lived Incremental Compiler Daemon (`zig build -fincremental --listen=-`).
//!
//! Manages a persistent session workspace on tmpfs (`/dev/shm` or `/tmp`) containing:
//!   - `build.zig`     — builds `session.zig` as a dynamic library (`libsession.so`)
//!   - `kernel_rt.zig` — embedded directly via `@embedFile` (single ABI source of truth)
//!   - `session.zig`   — generated once and never changes; exports `zk_run(*const rt.Host)`
//!   - `prelude.zig`   — accumulated declarations (stub in Phase 3; expanded in Phase 4)
//!   - `cell.zig`      — atomically rewritten for each cell execution
//!   - `loaded/`       — unique sparse-copied `.so` generations (`session_gen_<N>.so`)
//!
//! Pre-warms in the background at startup so `Kernel.start()` binds Jupyter sockets in <5 ms
//! while the first `-fincremental` build finishes concurrently.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Client = std.zig.Client;
const Server = std.zig.Server;
const wrapper = @import("wrapper.zig");

const embedded_kernel_rt = @embedFile("kernel_rt.zig");

const generated_build_zig =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\
    \\    const rt_mod = b.createModule(.{
    \\        .root_source_file = b.path("kernel_rt.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\    });
    \\
    \\    const root_mod = b.createModule(.{
    \\        .root_source_file = b.path("session.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .link_libc = true,
    \\    });
    \\    root_mod.addImport("kernel_rt", rt_mod);
    \\
    \\    const lib = b.addLibrary(.{
    \\        .linkage = .dynamic,
    \\        .name = "session",
    \\        .root_module = root_mod,
    \\    });
    \\
    \\    b.installArtifact(lib);
    \\}
    \\
;

const generated_session_zig =
    \\const std = @import("std");
    \\const builtin = @import("builtin");
    \\const rt = @import("kernel_rt");
    \\const prelude = @import("prelude.zig");
    \\const cell = @import("cell.zig");
    \\
    \\comptime {
    \\    _ = prelude;
    \\    _ = cell;
    \\}
    \\
    \\export fn zk_run(host: *const rt.Host) callconv(.c) c_int {
    \\    rt.beginCell(host);
    \\    defer rt.endCell();
    \\
    \\    if (@hasDecl(cell, "main")) {
    \\        return invokeEntry(cell.main, host);
    \\    } else if (@hasDecl(cell, "run")) {
    \\        return invokeEntry(cell.run, host);
    \\    } else {
    \\        return 0;
    \\    }
    \\}
    \\
    \\fn invokeEntry(comptime entry: anytype, host: *const rt.Host) c_int {
    \\    const fn_info = @typeInfo(@TypeOf(entry)).@"fn";
    \\    if (fn_info.param_types.len == 0) {
    \\        return handleResult(entry());
    \\    }
    \\    const Param0 = fn_info.param_types[0] orelse @compileError("unsupported cell entry parameter");
    \\    if (Param0 == std.process.Init.Minimal) {
    \\        return handleResult(entry(buildMinimal(host)));
    \\    }
    \\    if (Param0 == std.process.Init) {
    \\        return invokeWithInit(entry, host);
    \\    }
    \\    @compileError("expected cell main() to take no args, std.process.Init, or std.process.Init.Minimal");
    \\}
    \\
    \\fn buildArgsVector(host: *const rt.Host) std.process.Args.Vector {
    \\    if (builtin.os.tag == .windows) return &.{};
    \\    if (host.argv) |argv| {
    \\        return argv[0..host.argc];
    \\    }
    \\    return &.{};
    \\}
    \\
    \\fn buildEnvironBlock(host: *const rt.Host) std.process.Environ.Block {
    \\    if (builtin.os.tag == .windows) return .global;
    \\    if (host.envp) |envp| {
    \\        var count: usize = 0;
    \\        while (envp[count] != null) : (count += 1) {}
    \\        return .{ .slice = envp[0..count :null] };
    \\    }
    \\    return .empty;
    \\}
    \\
    \\fn buildMinimal(host: *const rt.Host) std.process.Init.Minimal {
    \\    return .{
    \\        .args = .{ .vector = buildArgsVector(host) },
    \\        .environ = .{ .block = buildEnvironBlock(host) },
    \\    };
    \\}
    \\
    \\fn invokeWithInit(comptime entry: anytype, host: *const rt.Host) c_int {
    \\    const minimal = buildMinimal(host);
    \\    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    \\    defer _ = safe_alloc.deinit();
    \\    const gpa = safe_alloc.allocator();
    \\
    \\    var arena_alloc = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    \\    defer arena_alloc.deinit();
    \\
    \\    var threaded: std.Io.Threaded = .init(gpa, .{
    \\        .argv0 = .init(minimal.args),
    \\        .environ = minimal.environ,
    \\    });
    \\    defer threaded.deinit();
    \\
    \\    var environ_map = minimal.environ.createMap(gpa) catch |err| {
    \\        const name = @errorName(err);
    \\        std.debug.print("error: {s}\n", .{name});
    \\        rt.reportError(name);
    \\        return 1;
    \\    };
    \\    defer environ_map.deinit();
    \\
    \\    const cell_init: std.process.Init = .{
    \\        .minimal = minimal,
    \\        .arena = &arena_alloc,
    \\        .gpa = gpa,
    \\        .io = threaded.io(),
    \\        .environ_map = &environ_map,
    \\        .preopens = .empty,
    \\    };
    \\    return handleResult(entry(cell_init));
    \\}
    \\
    \\fn handleResult(result: anytype) c_int {
    \\    const ReturnType = @TypeOf(result);
    \\    switch (ReturnType) {
    \\        void => return 0,
    \\        noreturn => unreachable,
    \\        u8 => return @intCast(result),
    \\        c_int => return result,
    \\        else => {},
    \\    }
    \\    if (@typeInfo(ReturnType) != .error_union) {
    \\        @compileError("expected cell main() return type to be void, !void, u8, or !u8");
    \\    }
    \\    const unwrapped = result catch |err| {
    \\        const name = @errorName(err);
    \\        std.debug.print("error: {s}\n", .{name});
    \\        if (@errorReturnTrace()) |trace| {
    \\            std.debug.dumpErrorReturnTrace(trace);
    \\        }
    \\        rt.reportError(name);
    \\        return 1;
    \\    };
    \\    return switch (@TypeOf(unwrapped)) {
    \\        void => 0,
    \\        noreturn => unreachable,
    \\        u8 => @intCast(unwrapped),
    \\        c_int => unwrapped,
    \\        else => @compileError("expected cell main() return type to be void, !void, u8, or !u8"),
    \\    };
    \\}
    \\
;

const initial_prelude_zig =
    \\pub const std = @import("std");
    \\pub const rt = @import("kernel_rt");
    \\
;
const initial_cell_zig = "pub fn main() void {}\n";

pub const CopyStats = struct {
    apparent_bytes: u64,
    copied_bytes: u64,
    used_sparse: bool,
};

pub const BuildSuccess = struct {
    so_abs_path: []u8,
    generation: usize,
    build_ns: i96,
    copy_ns: i96,
    copy_stats: CopyStats,
    cached_hit: bool,

    pub fn deinit(self: *BuildSuccess, gpa: std.mem.Allocator) void {
        gpa.free(self.so_abs_path);
        self.so_abs_path = &.{};
    }
};

pub const BuildResult = union(enum) {
    ok: BuildSuccess,
    compile_error: wrapper.RemappedDiagnostics,
    interrupted,
    daemon_error: []u8,

    pub fn deinit(self: *BuildResult, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*s| s.deinit(gpa),
            .compile_error => |*d| d.deinit(gpa),
            .interrupted => {},
            .daemon_error => |m| gpa.free(m),
        }
        self.* = .interrupted;
    }
};

const RawBuildOutcome = struct {
    succeeded: bool,
    failed: bool,
    artifact_sub_path: ?[]u8,
    error_text: []u8,

    fn deinit(self: *RawBuildOutcome, gpa: std.mem.Allocator) void {
        if (self.artifact_sub_path) |p| gpa.free(p);
        gpa.free(self.error_text);
    }
};

const DaemonProcess = struct {
    child: std.process.Child,
    in_buf: []u8,
    out_buf: []u8,
    stdout_reader: Io.File.Reader,
    stdin_writer: Io.File.Writer,
    stderr_thread: ?std.Thread = null,
    stderr_capture_mutex: Io.Mutex = .init,
    stderr_tail: std.ArrayList(u8) = .empty,

    fn create(
        gpa: std.mem.Allocator,
        io: Io,
        zig_exe: []const u8,
        session_dir: Io.Dir,
        environ_map: *const std.process.Environ.Map,
    ) !*DaemonProcess {
        var child = try std.process.spawn(io, .{
            .argv = &.{ zig_exe, "build", "-fincremental", "--listen=-", "--debounce", "2" },
            .cwd = .{ .dir = session_dir },
            .environ_map = environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer child.kill(io);

        const in_buf = try gpa.alloc(u8, 8192);
        errdefer gpa.free(in_buf);
        const out_buf = try gpa.alloc(u8, 4096);
        errdefer gpa.free(out_buf);

        const self = try gpa.create(DaemonProcess);
        self.* = .{
            .child = child,
            .in_buf = in_buf,
            .out_buf = out_buf,
            .stdout_reader = child.stdout.?.readerStreaming(io, in_buf),
            .stdin_writer = child.stdin.?.writerStreaming(io, out_buf),
        };
        self.stderr_thread = std.Thread.spawn(.{}, drainStderrThread, .{ self, gpa, io }) catch null;
        return self;
    }

    fn client(self: *DaemonProcess) Client {
        return .{
            .in = &self.stdout_reader.interface,
            .out = &self.stdin_writer.interface,
        };
    }

    fn drainStderrThread(self: *DaemonProcess, gpa: std.mem.Allocator, io: Io) void {
        const stderr_file = self.child.stderr orelse return;
        var buf: [2048]u8 = undefined;
        while (true) {
            const n = stderr_file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            self.stderr_capture_mutex.lockUncancelable(io);
            appendTail(gpa, &self.stderr_tail, buf[0..n], 8192);
            self.stderr_capture_mutex.unlock(io);
        }
    }

    fn copyStderrTail(self: *DaemonProcess, gpa: std.mem.Allocator, io: Io) ![]u8 {
        self.stderr_capture_mutex.lockUncancelable(io);
        defer self.stderr_capture_mutex.unlock(io);
        return gpa.dupe(u8, self.stderr_tail.items);
    }

    fn destroy(self: *DaemonProcess, gpa: std.mem.Allocator, io: Io, polite: bool) void {
        if (polite) {
            var c = self.client();
            c.serveBodylessMessage(.exit) catch {
                self.child.kill(io);
            };
            _ = self.child.wait(io) catch {
                self.child.kill(io);
            };
        } else {
            self.child.kill(io);
        }
        if (self.stderr_thread) |t| t.join();
        self.stderr_tail.deinit(gpa);
        gpa.free(self.in_buf);
        gpa.free(self.out_buf);
        gpa.destroy(self);
    }
};

pub const CompilerDaemon = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    zig_exe: []const u8,
    session_dir: Io.Dir,
    session_dir_path: []const u8,
    cell_src_path: []const u8,
    loaded_dir: Io.Dir,
    loaded_dir_path: []u8,
    copy_scratch: []u8,

    state_mutex: Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    interrupted: std.atomic.Value(bool) = .init(false),
    active_pid: ?std.process.Child.Id = null,
    active_pidfd: ?std.posix.fd_t = null,

    proc: ?*DaemonProcess = null,
    warmup_thread: ?std.Thread = null,
    warmup_err: ?[]u8 = null,

    latest_artifact_rel: ?[]u8 = null,
    last_so_abs_path: ?[]u8 = null,
    last_so_gen: usize = 0,
    next_gen: usize = 0,

    has_last_build: bool = false,
    last_cell_hash: [32]u8 = @splat(0),
    last_prelude_hash: [32]u8 = @splat(0),
    last_build_ok: bool = false,
    last_error_text: ?[]u8 = null,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        environ_map: *const std.process.Environ.Map,
        zig_exe: []const u8,
        session_dir: Io.Dir,
        session_dir_path: []const u8,
        cell_src_path: []const u8,
        prewarm_async: bool,
    ) !*CompilerDaemon {
        const loaded_dir_path = try std.fs.path.join(gpa, &.{ session_dir_path, "loaded" });
        errdefer gpa.free(loaded_dir_path);

        try Io.Dir.cwd().createDirPath(io, loaded_dir_path);
        const loaded_dir = try Io.Dir.openDirAbsolute(io, loaded_dir_path, .{});
        errdefer loaded_dir.close(io);

        const copy_scratch = try gpa.alloc(u8, 256 * 1024);
        errdefer gpa.free(copy_scratch);

        // Scaffold the 5 fixed session workspace files once.
        try atomicWriteFile(session_dir, io, "build.zig", generated_build_zig);
        try atomicWriteFile(session_dir, io, "kernel_rt.zig", embedded_kernel_rt);
        try atomicWriteFile(session_dir, io, "session.zig", generated_session_zig);
        try atomicWriteFile(session_dir, io, "prelude.zig", initial_prelude_zig);
        try atomicWriteFile(session_dir, io, "cell.zig", initial_cell_zig);

        const self = try gpa.create(CompilerDaemon);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ_map = environ_map,
            .zig_exe = zig_exe,
            .session_dir = session_dir,
            .session_dir_path = session_dir_path,
            .cell_src_path = cell_src_path,
            .loaded_dir = loaded_dir,
            .loaded_dir_path = loaded_dir_path,
            .copy_scratch = copy_scratch,
            .last_prelude_hash = sha256(initial_prelude_zig),
        };

        if (prewarm_async) {
            self.warmup_thread = std.Thread.spawn(.{}, warmupThreadMain, .{self}) catch null;
        }
        return self;
    }

    pub fn deinit(self: *CompilerDaemon) void {
        const gpa = self.gpa;
        const io = self.io;

        self.stopping.store(true, .release);

        // If warmup is still running, kill the compiler child immediately so shutdown never stalls.
        if (self.warmup_thread != null) {
            self.killActiveProcess();
        }
        if (self.warmup_thread) |t| {
            t.join();
            self.warmup_thread = null;
        }

        if (self.proc) |p| {
            self.clearActivePid();
            p.destroy(gpa, io, !self.stopping.load(.acquire));
            self.proc = null;
        }
        self.clearActivePid();

        if (self.warmup_err) |m| gpa.free(m);
        if (self.latest_artifact_rel) |a| gpa.free(a);
        if (self.last_so_abs_path) |p| gpa.free(p);
        if (self.last_error_text) |e| gpa.free(e);

        self.loaded_dir.close(io);
        gpa.free(self.loaded_dir_path);
        gpa.free(self.copy_scratch);
        gpa.destroy(self);
    }

    /// Interrupt an in-progress compilation immediately by killing the daemon child.
    /// The next `buildCell` call automatically respawns a fresh daemon.
    pub fn interrupt(self: *CompilerDaemon) void {
        self.interrupted.store(true, .release);
        self.killActiveProcess();
    }

    pub fn clearInterrupt(self: *CompilerDaemon) void {
        self.interrupted.store(false, .release);
    }

    fn warmupThreadMain(self: *CompilerDaemon) void {
        self.startAndWarmup() catch |err| {
            if (self.stopping.load(.acquire)) return;
            const msg = std.fmt.allocPrint(self.gpa, "compiler daemon warmup failed: {s}", .{@errorName(err)}) catch return;
            self.state_mutex.lockUncancelable(self.io);
            if (self.warmup_err) |old| self.gpa.free(old);
            self.warmup_err = msg;
            self.state_mutex.unlock(self.io);
        };
    }

    fn joinWarmupIfRunning(self: *CompilerDaemon) void {
        if (self.warmup_thread) |t| {
            t.join();
            self.warmup_thread = null;
        }
    }

    fn registerActivePid(self: *CompilerDaemon, pid: std.process.Child.Id) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);

        self.closePidfdLocked();
        self.active_pid = pid;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.syscall2(.pidfd_open, @as(u32, @bitCast(pid)), 0);
            if (linux.errno(rc) == .SUCCESS) {
                self.active_pidfd = @intCast(rc);
            }
        }
        if (self.stopping.load(.acquire) or self.interrupted.load(.acquire)) {
            killPid(pid, self.active_pidfd);
        }
    }

    fn clearActivePid(self: *CompilerDaemon) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.closePidfdLocked();
        self.active_pid = null;
    }

    fn killActiveProcess(self: *CompilerDaemon) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.active_pid) |pid| {
            killPid(pid, self.active_pidfd);
        }
    }

    fn closePidfdLocked(self: *CompilerDaemon) void {
        if (builtin.os.tag == .linux) {
            if (self.active_pidfd) |fd| {
                _ = std.os.linux.close(fd);
                self.active_pidfd = null;
            }
        }
    }

    fn teardownProc(self: *CompilerDaemon, polite: bool) void {
        if (self.proc) |p| {
            self.clearActivePid();
            p.destroy(self.gpa, self.io, polite);
            self.proc = null;
        }
        if (self.last_so_abs_path) |old| {
            self.gpa.free(old);
            self.last_so_abs_path = null;
        }
        self.has_last_build = false;
    }

    fn startAndWarmup(self: *CompilerDaemon) !void {
        if (self.stopping.load(.acquire)) return error.Stopping;

        // Ensure prelude.zig and cell.zig start clean before initial watch build so respawn always warms up cleanly.
        try atomicWriteFile(self.session_dir, self.io, "prelude.zig", initial_prelude_zig);
        self.last_prelude_hash = sha256(initial_prelude_zig);
        try atomicWriteFile(self.session_dir, self.io, "cell.zig", initial_cell_zig);

        const p = try DaemonProcess.create(
            self.gpa,
            self.io,
            self.zig_exe,
            self.session_dir,
            self.environ_map,
        );
        errdefer {
            self.clearActivePid();
            p.destroy(self.gpa, self.io, false);
        }

        if (p.child.id) |pid| {
            self.registerActivePid(pid);
        }

        var c = p.client();

        // 1. BSP Handshake
        const hs_hdr = try c.receiveMessage();
        if (hs_hdr.tag != .bsp_handshake) return error.UnexpectedBspHandshake;
        const hs_body = try c.in.readAllocAll(self.gpa, hs_hdr.bytes_len);
        defer self.gpa.free(hs_body);
        var hs_r: Io.Reader = .fixed(hs_body);
        const hs = try hs_r.takeStruct(Server.Message.Handshake, .little);
        if (!hs.flags.file_system_watch_supported) return error.WatchNotSupported;

        // 2. BSP Configuration -> default step
        const cfg_hdr = try c.receiveMessage();
        if (cfg_hdr.tag != .bsp_configuration) return error.UnexpectedBspConfig;
        const cfg_path = try c.in.readAllocAll(self.gpa, cfg_hdr.bytes_len);
        defer self.gpa.free(cfg_path);
        const default_step = try readDefaultStep(self.io, self.session_dir, cfg_path);

        // 3. Trigger initial pre-warm build with filesystem watch enabled
        try c.serveBuildSteps(&.{default_step}, .{ .watch = true });
        var initial = try waitForBuildComplete(self.gpa, &c);
        defer initial.deinit(self.gpa);

        if (!initial.succeeded) {
            return error.WarmupBuildFailed;
        }

        if (initial.artifact_sub_path) |art| {
            const duped = try self.gpa.dupe(u8, art);
            if (self.latest_artifact_rel) |old| self.gpa.free(old);
            self.latest_artifact_rel = duped;
        }

        // Zig 0.17.1 `Maker.zig` emits the initial `bsp_build_completed` BEFORE calling
        // `Watch.init()` + `updateWatch()` (`fanotify_init`/`fanotify_mark`). Wait briefly
        // on this background warmup thread so the kernel fanotify watch is 100% armed before
        // the first user cell overwrites `cell.zig`. (Subsequent rebuilds keep fanotify armed.)
        if (!self.stopping.load(.acquire)) {
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }

        self.proc = p;
        self.has_last_build = true;
        self.last_cell_hash = sha256(initial_cell_zig);
        self.last_build_ok = true;
        if (self.last_error_text) |old| {
            self.gpa.free(old);
            self.last_error_text = null;
        }
    }

    fn ensureReady(self: *CompilerDaemon) !void {
        self.joinWarmupIfRunning();
        if (self.proc != null) return;

        if (self.warmup_err) |old| {
            self.gpa.free(old);
            self.warmup_err = null;
        }
        try self.startAndWarmup();
    }

    /// Incrementally build `cell_source` (and atomically sync `prelude_source` if modified)
    /// producing a unique sparse-copied `.so` path ready for `dlopen`.
    ///
    /// Writing `prelude.zig` ONLY inside this method (paired back-to-back with `cell.zig` under
    /// `--debounce 2`) guarantees a strict 1:1 lockstep with `bsp_build_completed` and zero
    /// spurious background rebuilds on rollback or `%reset`.
    pub fn buildCellWithPrelude(
        self: *CompilerDaemon,
        cell_source: []const u8,
        prelude_source: []const u8,
        header_lines: usize,
    ) !BuildResult {
        self.ensureReady() catch |err| {
            if (self.interrupted.load(.acquire)) return .interrupted;
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "Failed to start incremental Zig compiler daemon '{s}': {s}",
                .{ self.zig_exe, @errorName(err) },
            );
            return .{ .daemon_error = msg };
        };

        const cell_hash = sha256(cell_source);
        const prelude_hash = sha256(prelude_source);
        const prelude_changed = !std.mem.eql(u8, &prelude_hash, &self.last_prelude_hash);

        if (!prelude_changed and self.has_last_build and std.mem.eql(u8, &cell_hash, &self.last_cell_hash)) {
            if (self.last_build_ok) {
                if (self.last_so_abs_path) |cached_so| {
                    // Zero-copy & zero-dlopen fast path: reuse already-copied & loaded generation!
                    return .{
                        .ok = .{
                            .so_abs_path = try self.gpa.dupe(u8, cached_so),
                            .generation = self.last_so_gen,
                            .build_ns = 0,
                            .copy_ns = 0,
                            .copy_stats = .{ .apparent_bytes = 0, .copied_bytes = 0, .used_sparse = true },
                            .cached_hit = true,
                        },
                    };
                }
                if (self.latest_artifact_rel) |art_rel| {
                    return self.copyArtifactToUniqueGen(art_rel, 0, true);
                }
            } else if (self.last_error_text) |err_txt| {
                const diag = try wrapper.remapCompileDiagnostics(
                    self.gpa,
                    err_txt,
                    self.cell_src_path,
                    header_lines,
                );
                return .{ .compile_error = diag };
            }
        }

        // Write temp files first, then commit renames back-to-back (<5 us apart) inside the 2 ms debounce window.
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const t_build0 = Io.Clock.Timestamp.now(self.io, .awake);
            const need_prelude = !std.mem.eql(u8, &prelude_hash, &self.last_prelude_hash);
            if (need_prelude) {
                try atomicWriteTwoFiles(self.session_dir, self.io, "prelude.zig", prelude_source, "cell.zig", cell_source);
                self.last_prelude_hash = prelude_hash;
            } else {
                try atomicWriteFile(self.session_dir, self.io, "cell.zig", cell_source);
            }

            var c = self.proc.?.client();
            var outcome = waitForBuildComplete(self.gpa, &c) catch |err| {
                const tail = if (self.proc) |p| p.copyStderrTail(self.gpa, self.io) catch null else null;
                defer if (tail) |t| self.gpa.free(t);

                self.teardownProc(false);
                if (self.interrupted.load(.acquire)) return .interrupted;

                if (attempt == 0) {
                    self.startAndWarmup() catch |respawn_err| {
                        const msg = try std.fmt.allocPrint(
                            self.gpa,
                            "Compiler daemon respawn failed ({s})",
                            .{@errorName(respawn_err)},
                        );
                        return .{ .daemon_error = msg };
                    };
                    continue;
                }

                const msg = if (tail != null and tail.?.len > 0)
                    try std.fmt.allocPrint(self.gpa, "Compiler daemon disconnected ({s}): {s}", .{ @errorName(err), tail.? })
                else
                    try std.fmt.allocPrint(self.gpa, "Compiler daemon disconnected ({s})", .{@errorName(err)});
                return .{ .daemon_error = msg };
            };
            defer outcome.deinit(self.gpa);

            const build_ns = t_build0.untilNow(self.io).raw.nanoseconds;

            if (self.interrupted.load(.acquire)) {
                return .interrupted;
            }

            self.has_last_build = true;
            self.last_cell_hash = cell_hash;

            if (!outcome.succeeded) {
                self.last_build_ok = false;
                const err_copy = try self.gpa.dupe(u8, outcome.error_text);
                if (self.last_error_text) |old| self.gpa.free(old);
                self.last_error_text = err_copy;

                const diag = try wrapper.remapCompileDiagnostics(
                    self.gpa,
                    outcome.error_text,
                    self.cell_src_path,
                    header_lines,
                );
                return .{ .compile_error = diag };
            }

            self.last_build_ok = true;
            if (self.last_error_text) |old| {
                self.gpa.free(old);
                self.last_error_text = null;
            }

            if (outcome.artifact_sub_path) |art| {
                const duped = try self.gpa.dupe(u8, art);
                if (self.latest_artifact_rel) |old| self.gpa.free(old);
                self.latest_artifact_rel = duped;
            }

            const art_rel = self.latest_artifact_rel orelse "zig-out/lib/libsession.so";
            return self.copyArtifactToUniqueGen(art_rel, build_ns, false);
        }

        return .interrupted;
    }

    pub fn buildCell(
        self: *CompilerDaemon,
        cell_source: []const u8,
        header_lines: usize,
    ) !BuildResult {
        return self.buildCellWithPrelude(cell_source, initial_prelude_zig, header_lines);
    }

    fn copyArtifactToUniqueGen(
        self: *CompilerDaemon,
        artifact_rel: []const u8,
        build_ns: i96,
        cached_hit: bool,
    ) !BuildResult {
        const gen = self.next_gen;
        self.next_gen += 1;

        var name_buf: [64]u8 = undefined;
        const copy_name = try std.fmt.bufPrint(&name_buf, "session_gen_{d}.so", .{gen});

        const t_copy0 = Io.Clock.Timestamp.now(self.io, .awake);
        const stats = copyFileSparse(
            self.io,
            self.session_dir,
            artifact_rel,
            self.loaded_dir,
            copy_name,
            self.copy_scratch,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "Failed to copy rebuilt session library '{s}': {s}",
                .{ artifact_rel, @errorName(err) },
            );
            return .{ .daemon_error = msg };
        };
        const copy_ns = t_copy0.untilNow(self.io).raw.nanoseconds;

        const so_abs_path = try std.fs.path.join(self.gpa, &.{ self.loaded_dir_path, copy_name });
        errdefer self.gpa.free(so_abs_path);

        const cached_copy = try self.gpa.dupe(u8, so_abs_path);
        if (self.last_so_abs_path) |old| self.gpa.free(old);
        self.last_so_abs_path = cached_copy;
        self.last_so_gen = gen;

        return .{
            .ok = .{
                .so_abs_path = so_abs_path,
                .generation = gen,
                .build_ns = build_ns,
                .copy_ns = copy_ns,
                .copy_stats = stats,
                .cached_hit = cached_hit,
            },
        };
    }
};

fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn appendTail(gpa: std.mem.Allocator, list: *std.ArrayList(u8), data: []const u8, max_bytes: usize) void {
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

pub fn atomicWriteFile(dir: Io.Dir, io: Io, sub_path: []const u8, contents: []const u8) !void {
    var atomic = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, contents);
    try atomic.replace(io);
}

/// Write two files atomically with both temp writes finished BEFORE executing the two
/// `rename()` calls back-to-back (<5 us apart), guaranteeing a single coalesced `fanotify` rebuild.
pub fn atomicWriteTwoFiles(
    dir: Io.Dir,
    io: Io,
    path_a: []const u8,
    contents_a: []const u8,
    path_b: []const u8,
    contents_b: []const u8,
) !void {
    var atomic_a = try dir.createFileAtomic(io, path_a, .{ .replace = true });
    defer atomic_a.deinit(io);
    try atomic_a.file.writeStreamingAll(io, contents_a);

    var atomic_b = try dir.createFileAtomic(io, path_b, .{ .replace = true });
    defer atomic_b.deinit(io);
    try atomic_b.file.writeStreamingAll(io, contents_b);

    try atomic_a.replace(io);
    try atomic_b.replace(io);
}

fn readDefaultStep(io: Io, session_dir: Io.Dir, config_path: []const u8) !std.Build.Configuration.Step.Index {
    var file = try session_dir.openFile(io, config_path, .{});
    defer file.close(io);
    var buf: [256]u8 = undefined;
    var r = file.reader(io, &buf);
    const hdr = try r.interface.takeStruct(std.Build.Configuration.Header, .little);
    return hdr.default_step;
}

fn waitForBuildComplete(
    gpa: std.mem.Allocator,
    client: *const Client,
) !RawBuildOutcome {
    var any_failed = false;
    var artifact_sub_path: ?[]u8 = null;
    errdefer if (artifact_sub_path) |p| gpa.free(p);

    var err_buf: Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    while (true) {
        const hdr = try client.receiveMessage();
        const body = try client.in.readAllocAll(gpa, hdr.bytes_len);
        defer gpa.free(body);

        switch (hdr.tag) {
            .bsp_build_started, .bsp_step_started => {},
            .bsp_step_completed => {
                var r: Io.Reader = .fixed(body);
                const info = try r.takeStruct(Server.Message.BuildStepCompleted, .little);
                if (info.status == .failure) {
                    any_failed = true;
                }
                if (info.error_bundle.extra_len > 0 or info.error_bundle.string_bytes_len > 0) {
                    var eb = try std.zig.ErrorBundle.readAlloc(
                        &r,
                        gpa,
                        info.error_bundle.extra_len,
                        info.error_bundle.string_bytes_len,
                    );
                    defer eb.deinit(gpa);
                    try eb.renderToWriter(.{ .include_source_line = true }, &err_buf.writer);
                }
                if (info.generated_files_len > 0) {
                    const gfs = try gpa.alloc(Server.Message.GeneratedFile, info.generated_files_len);
                    defer gpa.free(gfs);
                    for (gfs) |*gf| {
                        gf.* = try r.takeStruct(Server.Message.GeneratedFile, .little);
                    }
                    for (gfs) |gf| {
                        const prefix_byte = try r.takeByte();
                        const sub_path = try r.readAllocAll(gpa, gf.path_len);
                        defer gpa.free(sub_path);
                        const prefix: Server.Message.PathPrefix = @enumFromInt(prefix_byte);
                        // Bypass zig-out/ (stale on tmpfs); read the local_cache .so directly!
                        if (prefix == .local_cache and std.mem.endsWith(u8, sub_path, ".so")) {
                            const new_path = try std.fmt.allocPrint(gpa, ".zig-cache/{s}", .{sub_path});
                            if (artifact_sub_path) |old| gpa.free(old);
                            artifact_sub_path = new_path;
                        }
                    }
                }
            },
            .bsp_build_completed => {
                return .{
                    .succeeded = !any_failed,
                    .failed = any_failed,
                    .artifact_sub_path = artifact_sub_path,
                    .error_text = try err_buf.toOwnedSlice(),
                };
            },
            else => {},
        }
    }
}

/// Sparse-aware `.so` copy preserving zero-holes produced by Zig's `-fincremental` ELF linker.
/// On Linux uses `SEEK_DATA`/`SEEK_HOLE` + `copy_file_range` with 256 KiB positional fallback.
pub fn copyFileSparse(
    io: Io,
    src_dir: Io.Dir,
    src_sub_path: []const u8,
    dst_dir: Io.Dir,
    dst_sub_path: []const u8,
    scratch: []u8,
) !CopyStats {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const src = try src_dir.openFile(io, src_sub_path, .{ .mode = .read_only });
        defer src.close(io);

        const total_len = try src.length(io);
        const dst = try dst_dir.createFile(io, dst_sub_path, .{
            .truncate = true,
            .permissions = .executable_file,
        });
        defer dst.close(io);

        try dst.setLength(io, total_len);

        const SEEK_DATA: usize = 3;
        const SEEK_HOLE: usize = 4;

        var copied: u64 = 0;
        var off: u64 = 0;
        var can_copy_range = true;

        while (off < total_len) {
            const data_rc = linux.syscall3(
                .lseek,
                @as(u32, @bitCast(src.handle)),
                @as(usize, @intCast(off)),
                SEEK_DATA,
            );
            switch (linux.errno(data_rc)) {
                .SUCCESS => {},
                .NXIO => break, // remaining tail is a sparse hole
                else => {
                    try copyExtent(io, src, dst, off, total_len, scratch, &can_copy_range);
                    copied += total_len - off;
                    return .{
                        .apparent_bytes = total_len,
                        .copied_bytes = copied,
                        .used_sparse = false,
                    };
                },
            }
            const data_start: u64 = @intCast(data_rc);
            if (data_start >= total_len) break;

            const hole_rc = linux.syscall3(
                .lseek,
                @as(u32, @bitCast(src.handle)),
                @as(usize, @intCast(data_start)),
                SEEK_HOLE,
            );
            const data_end: u64 = switch (linux.errno(hole_rc)) {
                .SUCCESS => @min(@as(u64, @intCast(hole_rc)), total_len),
                else => total_len,
            };

            if (data_end > data_start) {
                try copyExtent(io, src, dst, data_start, data_end, scratch, &can_copy_range);
                copied += data_end - data_start;
            }
            off = data_end;
        }

        return .{
            .apparent_bytes = total_len,
            .copied_bytes = copied,
            .used_sparse = true,
        };
    }

    try src_dir.copyFile(src_sub_path, dst_dir, dst_sub_path, io, .{});
    const st = try dst_dir.statFile(io, dst_sub_path, .{});
    return .{
        .apparent_bytes = st.size,
        .copied_bytes = st.size,
        .used_sparse = false,
    };
}

fn copyExtent(
    io: Io,
    src: Io.File,
    dst: Io.File,
    start: u64,
    end: u64,
    scratch: []u8,
    can_copy_range: *bool,
) !void {
    var pos = start;
    if (builtin.os.tag == .linux and can_copy_range.*) {
        const linux = std.os.linux;
        while (pos < end) {
            var in_off: i64 = @intCast(pos);
            var out_off: i64 = @intCast(pos);
            const to_copy: usize = @intCast(end - pos);
            const rc = linux.syscall6(
                .copy_file_range,
                @as(u32, @bitCast(src.handle)),
                @intFromPtr(&in_off),
                @as(u32, @bitCast(dst.handle)),
                @intFromPtr(&out_off),
                to_copy,
                0,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    pos += rc;
                },
                .INTR => continue,
                else => {
                    can_copy_range.* = false;
                    break;
                },
            }
        }
    }

    while (pos < end) {
        const chunk_len: usize = @intCast(@min(@as(u64, scratch.len), end - pos));
        const n = try src.readPositionalAll(io, scratch[0..chunk_len], pos);
        if (n == 0) break;
        try dst.writePositionalAll(io, scratch[0..n], pos);
        pos += n;
    }
}
