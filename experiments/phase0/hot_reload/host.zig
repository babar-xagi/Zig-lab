const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Client = std.zig.Client;
const Server = std.zig.Server;

const EvalFn = *const fn (i64) callconv(.c) i64;

const BuildOutcome = struct {
    succeeded: bool,
    failed: bool,
    artifact_sub_path: ?[]u8,
    error_text: []u8,

    fn deinit(self: *BuildOutcome, gpa: std.mem.Allocator) void {
        if (self.artifact_sub_path) |p| gpa.free(p);
        gpa.free(self.error_text);
    }
};

const CopyStats = struct {
    apparent_bytes: u64,
    copied_bytes: u64,
    used_sparse: bool,
};

fn atomicWriteFile(dir: Io.Dir, io: Io, sub_path: []const u8, contents: []const u8) !void {
    var atomic = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, contents);
    try atomic.replace(io);
}

/// Copies a shared library while preserving sparse zero-holes produced by Zig's
/// `-fincremental` ELF linker. On Linux this uses `SEEK_DATA`/`SEEK_HOLE` plus
/// kernel-space `copy_file_range` (falling back to positional 256 KiB reads/writes),
/// avoiding copying ~9 MB of unallocated ELF padding on every hot-reload.
fn copyFileSparse(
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
                    // Filesystem does not support SEEK_DATA; copy remainder densely.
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
                .XDEV, .NOSYS, .OPNOTSUPP, .INVAL => {
                    can_copy_range.* = false;
                    break;
                },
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
    out_log: *Io.Writer,
) !BuildOutcome {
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
                        try out_log.print("    [bsp artifact] ({t}) {s}\n", .{ prefix, sub_path });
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

fn loadCopyAndRun(
    io: Io,
    session_dir: Io.Dir,
    artifact_rel_path: []const u8,
    copy_dir: Io.Dir,
    copy_dir_path: []const u8,
    copy_scratch: []u8,
    loaded_libs: *std.ArrayList(std.DynLib),
    gpa: std.mem.Allocator,
    gen: usize,
    input: i64,
    build_ms: f64,
    out: *Io.Writer,
) !struct { copy_ns: i96, open_ns: i96, call_ns: i96, value: i64 } {
    var name_buf: [64]u8 = undefined;
    const copy_name = try std.fmt.bufPrint(&name_buf, "session_gen_{d}.so", .{gen});

    const t_copy0 = Io.Clock.Timestamp.now(io, .awake);
    const stats = try copyFileSparse(io, session_dir, artifact_rel_path, copy_dir, copy_name, copy_scratch);
    const copy_ns = t_copy0.untilNow(io).raw.nanoseconds;

    var full_path_buf: [512]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/{s}", .{ copy_dir_path, copy_name });

    const t_open0 = Io.Clock.Timestamp.now(io, .awake);
    var lib = try std.DynLib.open(full_path);
    const open_ns = t_open0.untilNow(io).raw.nanoseconds;
    errdefer lib.close();

    // Never call dlclose during the reload loop: retain handle for host lifetime.
    try loaded_libs.append(gpa, lib);
    const stored_lib = &loaded_libs.items[loaded_libs.items.len - 1];

    const zk_eval = stored_lib.lookup(EvalFn, "zk_eval") orelse return error.SymbolNotFound;

    const t_call0 = Io.Clock.Timestamp.now(io, .awake);
    const value = zk_eval(input);
    const call_ns = t_call0.untilNow(io).raw.nanoseconds;

    const copy_ms = @as(f64, @floatFromInt(copy_ns)) / 1_000_000.0;
    const open_ms = @as(f64, @floatFromInt(open_ns)) / 1_000_000.0;
    const call_ms = @as(f64, @floatFromInt(call_ns)) / 1_000_000.0;

    try out.print(
        "  gen={d}: zk_eval({d}) = {d} | copy={d:.2}ms ({d:.1}/{d:.1} MiB sparse={}) dlopen={d:.2}ms call={d:.4}ms total={d:.2}ms\n",
        .{
            gen,
            input,
            value,
            copy_ms,
            @as(f64, @floatFromInt(stats.copied_bytes)) / (1024.0 * 1024.0),
            @as(f64, @floatFromInt(stats.apparent_bytes)) / (1024.0 * 1024.0),
            stats.used_sparse,
            open_ms,
            call_ms,
            build_ms + copy_ms + open_ms + call_ms,
        },
    );

    return .{
        .copy_ns = copy_ns,
        .open_ns = open_ns,
        .call_ns = call_ns,
        .value = value,
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    var zig_exe: []const u8 = "zig";
    var session_path: []const u8 = "experiments/phase0/hot_reload/session";
    var keep_shm = false;
    var pos_idx: usize = 0;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--keep-shm")) {
            keep_shm = true;
        } else if (pos_idx == 0) {
            zig_exe = arg;
            pos_idx += 1;
        } else if (pos_idx == 1) {
            session_path = arg;
            pos_idx += 1;
        }
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const out = &stdout_writer.interface;

    // Reset cell.zig to baseline before starting
    var session_dir = try Io.Dir.cwd().openDir(io, session_path, .{});
    defer session_dir.close(io);

    try atomicWriteFile(session_dir, io, "cell.zig",
        \\pub fn run(x: i64) i64 {
        \\    return x + 1;
        \\}
        \\
    );

    const copy_dir_path = "/dev/shm/ziglab-phase0-hotreload";
    try Io.Dir.cwd().createDirPath(io, copy_dir_path);
    var copy_dir = try Io.Dir.openDirAbsolute(io, copy_dir_path, .{});
    defer copy_dir.close(io);

    const copy_scratch = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(copy_scratch);

    try out.print("Starting BSP compiler daemon in '{s}'...\n", .{session_path});
    try out.flush();

    const t_boot0 = Io.Clock.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = &.{ zig_exe, "build", "-fincremental", "--listen=-", "--debounce", "1" },
        .cwd = .{ .dir = session_dir },
        .environ_map = init.environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);

    var bsp_in_buf: [8192]u8 = undefined;
    var bsp_out_buf: [4096]u8 = undefined;
    var bsp_stdout_reader = child.stdout.?.readerStreaming(io, &bsp_in_buf);
    var bsp_stdin_writer = child.stdin.?.writerStreaming(io, &bsp_out_buf);

    var client: Client = .{
        .in = &bsp_stdout_reader.interface,
        .out = &bsp_stdin_writer.interface,
    };

    // 1. Handshake
    const hs_hdr = try client.receiveMessage();
    if (hs_hdr.tag != .bsp_handshake) return error.UnexpectedHandshake;
    const hs_body = try client.in.readAllocAll(gpa, hs_hdr.bytes_len);
    defer gpa.free(hs_body);
    var hs_reader: Io.Reader = .fixed(hs_body);
    const hs = try hs_reader.takeStruct(Server.Message.Handshake, .little);
    try out.print(
        "BSP Handshake: version={d}, watch_supported={}\n",
        .{ hs.version, hs.flags.file_system_watch_supported },
    );

    // 2. Configuration
    const cfg_hdr = try client.receiveMessage();
    if (cfg_hdr.tag != .bsp_configuration) return error.UnexpectedConfig;
    const cfg_path = try client.in.readAllocAll(gpa, cfg_hdr.bytes_len);
    defer gpa.free(cfg_path);
    const default_step = try readDefaultStep(io, session_dir, cfg_path);
    try out.print("BSP Config: default_step={d} ({s})\n", .{ @intFromEnum(default_step), cfg_path });

    // 3. Request initial build with filesystem watch enabled
    try client.serveBuildSteps(&.{default_step}, .{ .watch = true });
    var initial = try waitForBuildComplete(gpa, &client, out);
    defer initial.deinit(gpa);
    const boot_ms = @as(f64, @floatFromInt(t_boot0.untilNow(io).raw.nanoseconds)) / 1_000_000.0;
    try out.print("Initial build ready in {d:.2}ms (ok={})\n", .{ boot_ms, initial.succeeded });
    if (!initial.succeeded) return error.InitialBuildFailed;

    var latest_artifact = try gpa.dupe(u8, initial.artifact_sub_path orelse "zig-out/lib/libsession.so");
    defer gpa.free(latest_artifact);

    var loaded_libs: std.ArrayList(std.DynLib) = .empty;
    defer {
        const count = loaded_libs.items.len;
        for (loaded_libs.items) |*l| l.close();
        loaded_libs.deinit(gpa);
        if (!keep_shm) {
            for (0..count) |g| {
                var del_buf: [64]u8 = undefined;
                if (std.fmt.bufPrint(&del_buf, "session_gen_{d}.so", .{g})) |del_name| {
                    copy_dir.deleteFile(io, del_name) catch {};
                } else |_| {}
            }
        }
    }

    const r0 = try loadCopyAndRun(
        io,
        session_dir,
        latest_artifact,
        copy_dir,
        copy_dir_path,
        copy_scratch,
        &loaded_libs,
        gpa,
        0,
        5,
        boot_ms,
        out,
    );
    std.debug.assert(r0.value == 106);
    try out.flush();

    const EditCase = struct {
        label: []const u8,
        code: []const u8,
        expect_ok: bool,
        input: i64,
        expected: i64,
    };

    const cases = [_]EditCase{
        .{
            .label = "edit 1: multiply + helper",
            .code =
            \\fn helper(v: i64) i64 {
            \\    return v * 3;
            \\}
            \\pub fn run(x: i64) i64 {
            \\    return helper(x) + 10;
            \\}
            \\
            ,
            .expect_ok = true,
            .input = 5,
            .expected = 100 + (5 * 3 + 10),
        },
        .{
            .label = "edit 2: deliberate compile error",
            .code =
            \\pub fn run(x: i64) i64 {
            \\    return x + undefined_identifier;
            \\}
            \\
            ,
            .expect_ok = false,
            .input = 5,
            .expected = 0,
        },
        .{
            .label = "edit 3: recover after error",
            .code =
            \\pub fn run(x: i64) i64 {
            \\    return x * x + 7;
            \\}
            \\
            ,
            .expect_ok = true,
            .input = 5,
            .expected = 100 + (5 * 5 + 7),
        },
        .{
            .label = "edit 4: loop compute",
            .code =
            \\pub fn run(x: i64) i64 {
            \\    var sum: i64 = 0;
            \\    var i: i64 = 1;
            \\    while (i <= x) : (i += 1) sum += i;
            \\    return sum;
            \\}
            \\
            ,
            .expect_ok = true,
            .input = 10,
            .expected = 100 + 55,
        },
    };

    var gen: usize = 1;
    for (cases) |c| {
        try out.print("\nApplying {s}...\n", .{c.label});
        const t_edit0 = Io.Clock.Timestamp.now(io, .awake);
        try atomicWriteFile(session_dir, io, "cell.zig", c.code);
        var outcome = try waitForBuildComplete(gpa, &client, out);
        defer outcome.deinit(gpa);
        const build_ms = @as(f64, @floatFromInt(t_edit0.untilNow(io).raw.nanoseconds)) / 1_000_000.0;

        if (c.expect_ok) {
            try out.print("  build succeeded in {d:.2}ms\n", .{build_ms});
            if (!outcome.succeeded) return error.UnexpectedBuildFailure;
            if (outcome.artifact_sub_path) |p| {
                const duped = try gpa.dupe(u8, p);
                gpa.free(latest_artifact);
                latest_artifact = duped;
            }
            const run_stats = try loadCopyAndRun(
                io,
                session_dir,
                latest_artifact,
                copy_dir,
                copy_dir_path,
                copy_scratch,
                &loaded_libs,
                gpa,
                gen,
                c.input,
                build_ms,
                out,
            );
            std.debug.assert(run_stats.value == c.expected);
            gen += 1;
        } else {
            try out.print("  expected failure caught in {d:.2}ms:\n{s}\n", .{ build_ms, outcome.error_text });
            if (!outcome.failed) return error.ExpectedBuildFailure;
        }
        try out.flush();
    }

    // Tell compiler daemon to exit cleanly
    try client.serveBodylessMessage(.exit);
    _ = try child.wait(io);
    try out.writeAll("\nHot-reload loop verified cleanly.\n");
    try out.flush();
}
