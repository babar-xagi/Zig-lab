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

/// Single source of truth for the pinned Zig toolchain version (`zigkernel/.zig-version`).
pub const pinned_zig_version: []const u8 = std.mem.trim(u8, @embedFile("zig_version"), " \t\r\n");

pub const ZigVersionResult = union(enum) {
    ok: []u8,
    incompatible: struct {
        detected: []u8,
        message: []u8,
    },
    spawn_error: []u8,

    pub fn deinit(self: *ZigVersionResult, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |v| gpa.free(v),
            .incompatible => |info| {
                gpa.free(info.detected);
                gpa.free(info.message);
            },
            .spawn_error => |m| gpa.free(m),
        }
        self.* = .{ .ok = &.{} };
    }
};

fn pathExists(io: Io, abs_path: []const u8) bool {
    const f = Io.Dir.openFileAbsolute(io, abs_path, .{ .mode = .read_only }) catch return false;
    f.close(io);
    return true;
}

/// Resolve the Zig compiler executable (isolated here as the single compiler-facing module):
/// 1. Explicit `--zig` CLI override
/// 2. `ZIG` environment variable
/// 3. `zig` found on `PATH`
/// 4. `$HOME/.local/bin/zig` (common Linux/WSL2 user install path)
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
    const exe_name = if (builtin.os.tag == .windows) "zig.exe" else "zig";
    if (environ_map.get("PATH")) |path_val| {
        var it = std.mem.splitScalar(u8, path_val, std.fs.path.delimiter);
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const candidate = try std.fs.path.join(gpa, &.{ dir, exe_name });
            if (std.fs.path.isAbsolute(candidate) and pathExists(io, candidate)) {
                return candidate;
            }
            gpa.free(candidate);
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            const candidate = try std.fs.path.join(gpa, &.{ home, ".local", "bin", exe_name });
            if (pathExists(io, candidate)) {
                return candidate;
            }
            gpa.free(candidate);
        }
    }
    return gpa.dupe(u8, exe_name);
}

/// Extract `<major>.<minor>` prefix from a semantic version string (e.g. `"0.17.1-dev.4"` -> `"0.17"`).
pub fn majorMinorPrefix(ver: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, ver, " \t\r\n");
    if (trimmed.len < 3) return null;

    var i: usize = 0;
    const major_start = i;
    while (i < trimmed.len and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i == major_start or i >= trimmed.len or trimmed[i] != '.') return null;
    i += 1; // skip '.'

    const minor_start = i;
    while (i < trimmed.len and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i == minor_start) return null;

    // Must end here or be followed by '.' (patch) or '-' / '+' (prerelease/metadata)
    if (i < trimmed.len and trimmed[i] != '.' and trimmed[i] != '-' and trimmed[i] != '+') {
        return null;
    }
    return trimmed[0..i];
}

/// Check whether `detected` matches the pinned `major.minor` series (e.g. `0.17.x`).
pub fn isSupportedZigVersion(detected: []const u8, pinned: []const u8) bool {
    const det_mm = majorMinorPrefix(detected) orelse return false;
    const pin_mm = majorMinorPrefix(pinned) orelse return false;
    return std.mem.eql(u8, det_mm, pin_mm);
}

/// Invoke `<zig_exe> version` and verify compatibility with `.zig-version` (`0.17.x`).
pub fn verifyZigVersion(
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    zig_exe: []const u8,
    allow_unknown: bool,
) !ZigVersionResult {
    var child = std.process.spawn(io, .{
        .argv = &.{ zig_exe, "version" },
        .cwd = .inherit,
        .environ_map = environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(
            gpa,
            "Failed to execute Zig compiler '{s}': {s}. Install Zig {s} (0.17.x) or specify --zig <path> / ZIG=<path>.",
            .{ zig_exe, @errorName(err), pinned_zig_version },
        );
        return .{ .spawn_error = msg };
    };
    errdefer child.kill(io);

    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    while (mr.fill(1024, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    mr.checkAnyError() catch {};

    const term = try child.wait(io);
    const stdout_bytes = try mr.toOwnedSlice(0);
    defer gpa.free(stdout_bytes);
    const stderr_bytes = try mr.toOwnedSlice(1);
    defer gpa.free(stderr_bytes);

    if (!term.success()) {
        const detail = std.mem.trim(u8, if (stderr_bytes.len > 0) stderr_bytes else stdout_bytes, " \t\r\n");
        const msg = try std.fmt.allocPrint(
            gpa,
            "'{s} version' exited unsuccessfully: {s}",
            .{ zig_exe, if (detail.len > 0) detail else "non-zero exit" },
        );
        return .{ .spawn_error = msg };
    }

    const detected = std.mem.trim(u8, stdout_bytes, " \t\r\n");
    if (allow_unknown or isSupportedZigVersion(detected, pinned_zig_version)) {
        return .{ .ok = try gpa.dupe(u8, detected) };
    }

    const expected_mm = majorMinorPrefix(pinned_zig_version) orelse pinned_zig_version;
    const msg = try std.fmt.allocPrint(
        gpa,
        "Unsupported Zig version '{s}' at '{s}'. zigkernel requires Zig {s}.x (pinned: {s}). Install Zig {s}, set --zig <path> / ZIG=<path>, or pass --allow-unknown-zig to override.",
        .{ detected, zig_exe, expected_mm, pinned_zig_version, pinned_zig_version },
    );
    errdefer gpa.free(msg);
    return .{
        .incompatible = .{
            .detected = try gpa.dupe(u8, detected),
            .message = msg,
        },
    };
}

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

pub const OptimizeMode = enum {
    debug,
    safe,
    fast,
    small,

    pub fn cliValue(self: OptimizeMode) []const u8 {
        return switch (self) {
            .debug => "debug",
            .safe => "safe",
            .fast => "fast",
            .small => "small",
        };
    }

    pub fn displayName(self: OptimizeMode) []const u8 {
        return switch (self) {
            .debug => "debug",
            .safe => "release-safe",
            .fast => "release-fast",
            .small => "release-small",
        };
    }

    pub fn parse(raw: []const u8) ?OptimizeMode {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "debug")) return .debug;
        if (std.ascii.eqlIgnoreCase(s, "safe") or std.ascii.eqlIgnoreCase(s, "releasesafe")) return .safe;
        if (std.ascii.eqlIgnoreCase(s, "fast") or std.ascii.eqlIgnoreCase(s, "releasefast")) return .fast;
        if (std.ascii.eqlIgnoreCase(s, "small") or std.ascii.eqlIgnoreCase(s, "releasesmall")) return .small;
        return null;
    }
};

pub const CompilerConfig = struct {
    optimize: OptimizeMode = .debug,
    reference_trace: ?[]u8 = null,
    error_limit: ?[]u8 = null,
    cpu: ?[]u8 = null,

    pub fn deinit(self: *CompilerConfig, gpa: std.mem.Allocator) void {
        self.reset(gpa);
    }

    pub fn reset(self: *CompilerConfig, gpa: std.mem.Allocator) void {
        if (self.reference_trace) |s| gpa.free(s);
        if (self.error_limit) |s| gpa.free(s);
        if (self.cpu) |s| gpa.free(s);
        self.* = .{};
    }

    pub fn clone(self: CompilerConfig, gpa: std.mem.Allocator) !CompilerConfig {
        const rt_copy = if (self.reference_trace) |s| try gpa.dupe(u8, s) else null;
        errdefer if (rt_copy) |s| gpa.free(s);
        const el_copy = if (self.error_limit) |s| try gpa.dupe(u8, s) else null;
        errdefer if (el_copy) |s| gpa.free(s);
        const cpu_copy = if (self.cpu) |s| try gpa.dupe(u8, s) else null;
        return .{
            .optimize = self.optimize,
            .reference_trace = rt_copy,
            .error_limit = el_copy,
            .cpu = cpu_copy,
        };
    }

    pub fn daemonFlagsEqual(a: CompilerConfig, b: CompilerConfig) bool {
        return optStrEql(a.reference_trace, b.reference_trace) and
            optStrEql(a.error_limit, b.error_limit) and
            optStrEql(a.cpu, b.cpu);
    }

    pub fn formatReport(self: CompilerConfig, gpa: std.mem.Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.print("Compiler flags:\n  optimize: {s} (-O {s})\n", .{
            self.optimize.displayName(),
            self.optimize.cliValue(),
        });
        var any_extra = false;
        try out.writer.writeAll("  extra:");
        if (self.reference_trace) |s| {
            try out.writer.print(" {s}", .{s});
            any_extra = true;
        }
        if (self.error_limit) |s| {
            try out.writer.print(" --error-limit {s}", .{s});
            any_extra = true;
        }
        if (self.cpu) |s| {
            try out.writer.print(" -Dcpu={s}", .{s});
            any_extra = true;
        }
        if (!any_extra) {
            try out.writer.writeAll(" (none)");
        }
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    }
};

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

pub const FlagUpdateResult = union(enum) {
    ok: []u8,
    err: []u8,

    pub fn deinit(self: *FlagUpdateResult, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |m| gpa.free(m),
            .err => |m| gpa.free(m),
        }
        self.* = .{ .ok = &.{} };
    }
};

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
        cfg: CompilerConfig,
    ) !*DaemonProcess {
        var argv_list: std.ArrayList([]const u8) = .empty;
        defer argv_list.deinit(gpa);
        var owned_args: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_args.items) |s| gpa.free(s);
            owned_args.deinit(gpa);
        }

        try argv_list.appendSlice(gpa, &.{ zig_exe, "build", "-fincremental", "--listen=-", "--debounce", "2" });
        if (cfg.reference_trace) |rt_flag| {
            try argv_list.append(gpa, rt_flag);
        }
        if (cfg.error_limit) |el| {
            try argv_list.append(gpa, "--error-limit");
            try argv_list.append(gpa, el);
        }
        if (cfg.cpu) |cpu| {
            const dcpu = try std.fmt.allocPrint(gpa, "-Dcpu={s}", .{cpu});
            try owned_args.append(gpa, dcpu);
            try argv_list.append(gpa, dcpu);
        }

        var child = try std.process.spawn(io, .{
            .argv = argv_list.items,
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
    release_dir_path: []u8,
    release_cell_path: []u8,
    release_cache_dir_path: []u8,
    release_initialized: bool = false,
    copy_scratch: []u8,
    config: CompilerConfig = .{},

    state_mutex: Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    interrupted: std.atomic.Value(bool) = .init(false),
    active_pid: ?std.process.Child.Id = null,
    active_pidfd: ?std.posix.fd_t = null,
    release_pid: ?std.process.Child.Id = null,
    release_pidfd: ?std.posix.fd_t = null,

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

    // Isolated optimized build (`%%release` / `%flags -Doptimize=fast|safe|small`) cache
    has_last_rel_build: bool = false,
    last_rel_hash: [32]u8 = @splat(0),
    last_rel_so_abs_path: ?[]u8 = null,
    last_rel_so_gen: usize = 0,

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

        const release_dir_path = try std.fs.path.join(gpa, &.{ session_dir_path, "release" });
        errdefer gpa.free(release_dir_path);

        const release_cell_path = try std.fs.path.join(gpa, &.{ release_dir_path, "cell.zig" });
        errdefer gpa.free(release_cell_path);

        const release_cache_dir_path = try std.fs.path.join(gpa, &.{ session_dir_path, ".zig-cache-rel" });
        errdefer gpa.free(release_cache_dir_path);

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
            .release_dir_path = release_dir_path,
            .release_cell_path = release_cell_path,
            .release_cache_dir_path = release_cache_dir_path,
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
        if (self.last_rel_so_abs_path) |p| gpa.free(p);
        if (self.last_error_text) |e| gpa.free(e);
        self.config.deinit(gpa);

        self.loaded_dir.close(io);
        gpa.free(self.loaded_dir_path);
        gpa.free(self.release_dir_path);
        gpa.free(self.release_cell_path);
        gpa.free(self.release_cache_dir_path);
        gpa.free(self.copy_scratch);
        gpa.destroy(self);
    }

    /// Interrupt an in-progress compilation immediately.
    /// If an isolated `%%release` compile is active, kills ONLY that subprocess so the warm Debug daemon survives!
    pub fn interrupt(self: *CompilerDaemon) void {
        self.interrupted.store(true, .release);
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.release_pid) |rpid| {
            killPid(rpid, self.release_pidfd);
            return;
        }
        if (self.active_pid) |pid| {
            killPid(pid, self.active_pidfd);
        }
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
        if (self.release_pid) |rpid| {
            killPid(rpid, self.release_pidfd);
        }
        if (self.active_pid) |pid| {
            killPid(pid, self.active_pidfd);
        }
    }

    fn registerReleasePid(self: *CompilerDaemon, pid: std.process.Child.Id) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.closeReleasePidfdLocked();
        self.release_pid = pid;
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.syscall2(.pidfd_open, @as(u32, @bitCast(pid)), 0);
            if (std.os.linux.errno(rc) == .SUCCESS) self.release_pidfd = @intCast(rc);
        }
        if (self.stopping.load(.acquire) or self.interrupted.load(.acquire)) {
            killPid(pid, self.release_pidfd);
        }
    }

    fn clearReleasePid(self: *CompilerDaemon) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.closeReleasePidfdLocked();
        self.release_pid = null;
    }

    fn closeReleasePidfdLocked(self: *CompilerDaemon) void {
        if (builtin.os.tag == .linux) {
            if (self.release_pidfd) |fd| {
                _ = std.os.linux.close(fd);
                self.release_pidfd = null;
            }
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
            self.config,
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
        prelude_spans: []const wrapper.PreludeLineSpan,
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
                const diag = try wrapper.remapCompileDiagnosticsWithPrelude(
                    self.gpa,
                    err_txt,
                    self.cell_src_path,
                    header_lines,
                    prelude_spans,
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

                const diag = try wrapper.remapCompileDiagnosticsWithPrelude(
                    self.gpa,
                    outcome.error_text,
                    self.cell_src_path,
                    header_lines,
                    prelude_spans,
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
        return self.buildCellWithPrelude(cell_source, initial_prelude_zig, header_lines, &.{});
    }

    /// Inspect or update session compiler flags (`%flags`).
    /// Only tears down the warm Debug BSP daemon if daemon-affecting flags actually changed!
    pub fn reconfigureFlags(self: *CompilerDaemon, args_str: []const u8) !FlagUpdateResult {
        const trimmed = std.mem.trim(u8, args_str, " \t\r\n");
        if (trimmed.len == 0) {
            return .{ .ok = try self.config.formatReport(self.gpa) };
        }

        var next_cfg = try self.config.clone(self.gpa);
        errdefer next_cfg.deinit(self.gpa);

        if (std.mem.eql(u8, trimmed, "--reset") or std.mem.eql(u8, trimmed, "reset")) {
            next_cfg.reset(self.gpa);
        } else {
            var it = std.mem.tokenizeAny(u8, trimmed, " \t");
            while (it.next()) |tok| {
                if (std.mem.eql(u8, tok, "--reset")) {
                    next_cfg.reset(self.gpa);
                } else if (std.mem.startsWith(u8, tok, "-Doptimize=")) {
                    const val = tok["-Doptimize=".len..];
                    next_cfg.optimize = OptimizeMode.parse(val) orelse {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try std.fmt.allocPrint(
                            self.gpa,
                            "Invalid optimize mode '{s}'. Expected one of: debug, safe, fast, small.",
                            .{val},
                        ) };
                    };
                } else if (std.mem.eql(u8, tok, "-O")) {
                    const val = it.next() orelse {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try self.gpa.dupe(u8, "Flag '-O' requires a value: debug, safe, fast, or small.") };
                    };
                    next_cfg.optimize = OptimizeMode.parse(val) orelse {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try std.fmt.allocPrint(
                            self.gpa,
                            "Invalid optimize mode '{s}'. Expected one of: debug, safe, fast, small.",
                            .{val},
                        ) };
                    };
                } else if (std.mem.startsWith(u8, tok, "-O") and tok.len > 2) {
                    const val = tok[2..];
                    next_cfg.optimize = OptimizeMode.parse(val) orelse {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try std.fmt.allocPrint(
                            self.gpa,
                            "Invalid optimize flag '{s}'. Expected -Odebug, -Osafe, -Ofast, or -Osmall.",
                            .{tok},
                        ) };
                    };
                } else if (std.mem.eql(u8, tok, "-freference-trace") or
                    std.mem.eql(u8, tok, "-fno-reference-trace") or
                    std.mem.startsWith(u8, tok, "-freference-trace="))
                {
                    if (std.mem.startsWith(u8, tok, "-freference-trace=")) {
                        const num = tok["-freference-trace=".len..];
                        _ = std.fmt.parseInt(u32, num, 10) catch {
                            next_cfg.deinit(self.gpa);
                            return .{ .err = try std.fmt.allocPrint(
                                self.gpa,
                                "Invalid reference trace count in '{s}'. Expected an integer.",
                                .{tok},
                            ) };
                        };
                    }
                    if (next_cfg.reference_trace) |old| self.gpa.free(old);
                    next_cfg.reference_trace = try self.gpa.dupe(u8, tok);
                } else if (std.mem.eql(u8, tok, "--error-limit")) {
                    const val = it.next() orelse {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try self.gpa.dupe(u8, "Flag '--error-limit' requires an integer value.") };
                    };
                    _ = std.fmt.parseInt(u32, val, 10) catch {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try std.fmt.allocPrint(
                            self.gpa,
                            "Invalid --error-limit value '{s}'. Expected an integer.",
                            .{val},
                        ) };
                    };
                    if (next_cfg.error_limit) |old| self.gpa.free(old);
                    next_cfg.error_limit = try self.gpa.dupe(u8, val);
                } else if (std.mem.startsWith(u8, tok, "--error-limit=")) {
                    const val = tok["--error-limit=".len..];
                    _ = std.fmt.parseInt(u32, val, 10) catch {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try std.fmt.allocPrint(
                            self.gpa,
                            "Invalid --error-limit value '{s}'. Expected an integer.",
                            .{val},
                        ) };
                    };
                    if (next_cfg.error_limit) |old| self.gpa.free(old);
                    next_cfg.error_limit = try self.gpa.dupe(u8, val);
                } else if (std.mem.startsWith(u8, tok, "-Dcpu=") or std.mem.startsWith(u8, tok, "-mcpu=")) {
                    const val = tok[6..];
                    if (val.len == 0) {
                        next_cfg.deinit(self.gpa);
                        return .{ .err = try self.gpa.dupe(u8, "CPU target flag cannot be empty.") };
                    }
                    if (next_cfg.cpu) |old| self.gpa.free(old);
                    next_cfg.cpu = try self.gpa.dupe(u8, val);
                } else {
                    next_cfg.deinit(self.gpa);
                    return .{ .err = try std.fmt.allocPrint(
                        self.gpa,
                        "Unsupported compiler flag '{s}'. Supported: --reset, -Doptimize=debug|safe|fast|small, -O <mode>, -freference-trace[=N], -fno-reference-trace, --error-limit <N>, -Dcpu=<cpu>.",
                        .{tok},
                    ) };
                }
            }
        }

        const daemon_changed = !CompilerConfig.daemonFlagsEqual(self.config, next_cfg);
        self.config.deinit(self.gpa);
        self.config = next_cfg;
        self.has_last_rel_build = false;

        if (daemon_changed) {
            self.joinWarmupIfRunning();
            self.teardownProc(true);
        }

        return .{ .ok = try self.config.formatReport(self.gpa) };
    }

    /// Build an isolated optimized shared library (`%%release [fast|safe|small]` or `%flags -Doptimize=...`)
    /// directly into `loaded/session_gen_<N>.so` without touching or invalidating the warm Debug BSP daemon!
    pub fn buildOptimizedCell(
        self: *CompilerDaemon,
        cell_source: []const u8,
        prelude_source: []const u8,
        header_lines: usize,
        opt_mode: OptimizeMode,
        prelude_spans: []const wrapper.PreludeLineSpan,
    ) !BuildResult {
        const rel_hash = computeOptimizedBuildHash(opt_mode, self.config, prelude_source, cell_source);
        if (self.has_last_rel_build and std.mem.eql(u8, &rel_hash, &self.last_rel_hash)) {
            if (self.last_rel_so_abs_path) |cached_so| {
                return .{
                    .ok = .{
                        .so_abs_path = try self.gpa.dupe(u8, cached_so),
                        .generation = self.last_rel_so_gen,
                        .build_ns = 0,
                        .copy_ns = 0,
                        .copy_stats = .{ .apparent_bytes = 0, .copied_bytes = 0, .used_sparse = true },
                        .cached_hit = true,
                    },
                };
            }
        }

        const t_build0 = Io.Clock.Timestamp.now(self.io, .awake);

        if (!self.release_initialized) {
            try Io.Dir.cwd().createDirPath(self.io, self.release_dir_path);
            var init_dir = try Io.Dir.openDirAbsolute(self.io, self.release_dir_path, .{});
            defer init_dir.close(self.io);
            try atomicWriteFile(init_dir, self.io, "kernel_rt.zig", embedded_kernel_rt);
            try atomicWriteFile(init_dir, self.io, "session.zig", generated_session_zig);
            self.release_initialized = true;
        }

        var rel_dir = try Io.Dir.openDirAbsolute(self.io, self.release_dir_path, .{});
        defer rel_dir.close(self.io);
        try atomicWriteFile(rel_dir, self.io, "prelude.zig", prelude_source);
        try atomicWriteFile(rel_dir, self.io, "cell.zig", cell_source);

        const gen = self.next_gen;
        self.next_gen += 1;
        var name_buf: [64]u8 = undefined;
        const so_name = try std.fmt.bufPrint(&name_buf, "session_gen_{d}.so", .{gen});
        const so_abs_path = try std.fs.path.join(self.gpa, &.{ self.loaded_dir_path, so_name });
        errdefer self.gpa.free(so_abs_path);

        const emit_arg = try std.fmt.allocPrint(self.gpa, "-femit-bin={s}", .{so_abs_path});
        defer self.gpa.free(emit_arg);
        const mroot_arg = try std.fmt.allocPrint(self.gpa, "-Mroot={s}/session.zig", .{self.release_dir_path});
        defer self.gpa.free(mroot_arg);
        const mrt_arg = try std.fmt.allocPrint(self.gpa, "-Mkernel_rt={s}/kernel_rt.zig", .{self.release_dir_path});
        defer self.gpa.free(mrt_arg);

        var argv_list: std.ArrayList([]const u8) = .empty;
        defer argv_list.deinit(self.gpa);
        var owned_extra: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_extra.items) |s| self.gpa.free(s);
            owned_extra.deinit(self.gpa);
        }

        try argv_list.appendSlice(self.gpa, &.{
            self.zig_exe,
            "build-lib",
            "-dynamic",
            "-fPIC",
            "-lc",
            "-O",
            opt_mode.cliValue(),
            "--cache-dir",
            self.release_cache_dir_path,
            emit_arg,
            "--color",
            "off",
        });
        if (self.config.reference_trace) |rt_flag| {
            try argv_list.append(self.gpa, rt_flag);
        }
        if (self.config.cpu) |cpu| {
            const mcpu = try std.fmt.allocPrint(self.gpa, "-mcpu={s}", .{cpu});
            try owned_extra.append(self.gpa, mcpu);
            try argv_list.append(self.gpa, mcpu);
        }
        try argv_list.appendSlice(self.gpa, &.{ "--dep", "kernel_rt", mroot_arg, mrt_arg });

        var child = std.process.spawn(self.io, .{
            .argv = argv_list.items,
            .cwd = .{ .dir = rel_dir },
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| {
            self.gpa.free(so_abs_path);
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "Failed to spawn Zig release compiler '{s}': {s}",
                .{ self.zig_exe, @errorName(err) },
            );
            return .{ .daemon_error = msg };
        };
        errdefer child.kill(self.io);

        if (child.id) |pid| {
            self.registerReleasePid(pid);
        }
        defer self.clearReleasePid();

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
        const build_ns = t_build0.untilNow(self.io).raw.nanoseconds;

        if (self.interrupted.load(.acquire)) {
            self.gpa.free(so_abs_path);
            return .interrupted;
        }

        if (!term.success()) {
            self.gpa.free(so_abs_path);
            const stderr_bytes = try mr.toOwnedSlice(1);
            defer self.gpa.free(stderr_bytes);
            const stdout_bytes = try mr.toOwnedSlice(0);
            defer self.gpa.free(stdout_bytes);
            const diag_src = if (stderr_bytes.len > 0) stderr_bytes else stdout_bytes;
            const diag = try wrapper.remapCompileDiagnosticsWithPrelude(
                self.gpa,
                diag_src,
                self.release_cell_path,
                header_lines,
                prelude_spans,
            );
            return .{ .compile_error = diag };
        }

        const cached_copy = try self.gpa.dupe(u8, so_abs_path);
        if (self.last_rel_so_abs_path) |old| self.gpa.free(old);
        self.last_rel_so_abs_path = cached_copy;
        self.last_rel_so_gen = gen;
        self.last_rel_hash = rel_hash;
        self.has_last_rel_build = true;

        return .{
            .ok = .{
                .so_abs_path = so_abs_path,
                .generation = gen,
                .build_ns = build_ns,
                .copy_ns = 0,
                .copy_stats = .{ .apparent_bytes = 0, .copied_bytes = 0, .used_sparse = true },
                .cached_hit = false,
            },
        };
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

fn computeOptimizedBuildHash(
    opt_mode: OptimizeMode,
    cfg: CompilerConfig,
    prelude_source: []const u8,
    cell_source: []const u8,
) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(opt_mode.cliValue());
    h.update(&.{0});
    if (cfg.reference_trace) |s| h.update(s);
    h.update(&.{0});
    if (cfg.cpu) |s| h.update(s);
    h.update(&.{0});
    h.update(prelude_source);
    h.update(&.{0});
    h.update(cell_source);
    var out: [32]u8 = undefined;
    h.final(&out);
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

test "OptimizeMode parses Zig 0.17.1 and legacy spellings cleanly" {
    try std.testing.expectEqual(OptimizeMode.debug, OptimizeMode.parse("debug").?);
    try std.testing.expectEqual(OptimizeMode.safe, OptimizeMode.parse("safe").?);
    try std.testing.expectEqual(OptimizeMode.safe, OptimizeMode.parse("ReleaseSafe").?);
    try std.testing.expectEqual(OptimizeMode.fast, OptimizeMode.parse("fast").?);
    try std.testing.expectEqual(OptimizeMode.fast, OptimizeMode.parse("ReleaseFast").?);
    try std.testing.expectEqual(OptimizeMode.small, OptimizeMode.parse("small").?);
    try std.testing.expectEqual(OptimizeMode.small, OptimizeMode.parse("ReleaseSmall").?);
    try std.testing.expect(OptimizeMode.parse("bogus") == null);
}

test "pinned .zig-version guard accepts 0.17.x and rejects unknown versions" {
    try std.testing.expectEqualStrings("0.17.1", pinned_zig_version);
    try std.testing.expect(isSupportedZigVersion("0.17.1", pinned_zig_version));
    try std.testing.expect(isSupportedZigVersion("0.17.0", pinned_zig_version));
    try std.testing.expect(isSupportedZigVersion("0.17.2-dev.123+abc", pinned_zig_version));
    try std.testing.expect(!isSupportedZigVersion("0.16.0", pinned_zig_version));
    try std.testing.expect(!isSupportedZigVersion("0.15.2", pinned_zig_version));
    try std.testing.expect(!isSupportedZigVersion("0.18.0", pinned_zig_version));
    try std.testing.expect(!isSupportedZigVersion("", pinned_zig_version));
    try std.testing.expect(!isSupportedZigVersion("unknown-zig", pinned_zig_version));
}
