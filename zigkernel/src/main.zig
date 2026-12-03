//! `zigkernel` — Native Zig Hot-Reload Stateful Jupyter Kernel (v1.0.0).
//!
//! Usage:
//!   zigkernel <connection_file>
//!   zigkernel -f <connection_file>
//!   zigkernel --zig <zig_path> <connection_file>
//!   zigkernel --allow-unknown-zig <connection_file>
//!   zigkernel --no-hotreload <connection_file>
//!   zigkernel --worker <port> <token>
//!   zigkernel --check-zig [--zig <zig_path>]
//!   zigkernel --install [--dir <kernels_dir>]
//!   zigkernel --version
//!   zigkernel --help

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const zmq = @import("zmq.zig");
pub const protocol = @import("protocol.zig");
pub const kernel_rt = @import("kernel_rt.zig");
pub const wrapper = @import("wrapper.zig");
pub const session = @import("session.zig");
pub const intellisense = @import("intellisense.zig");
pub const compiler = @import("compiler.zig");
pub const worker = @import("worker.zig");
pub const executor = @import("executor.zig");
pub const kernel = @import("kernel.zig");
pub const install = @import("install.zig");

pub const version_string = "1.0.0";

fn printUsage(w: *Io.Writer) !void {
    try w.print(
        \\zigkernel {s} — Native Zig Hot-Reload Stateful Jupyter Kernel (needs Zig {s} / 0.17.x)
        \\
        \\Usage:
        \\  zigkernel <connection_file>              Start kernel using Jupyter connection JSON
        \\  zigkernel -f <connection_file>           Start kernel (ipykernel-compatible flag)
        \\  zigkernel --zig <path> <connection_file> Start kernel using an explicit zig binary
        \\  zigkernel --allow-unknown-zig <conn>     Bypass pinned Zig version check (use with caution)
        \\  zigkernel --no-hotreload <conn_file>     Disable incremental hot-reload (Phase 2 fallback)
        \\  zigkernel --check-zig [--zig <path>]     Verify installed Zig matches pinned .zig-version
        \\  zigkernel --install [--dir <path>]       Write Jupyter kernelspec (zig/kernel.json)
        \\  zigkernel --version                      Show kernel and protocol version
        \\  zigkernel --help                         Show this help message
        \\
    , .{ version_string, compiler.pinned_zig_version });
    try w.flush();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);

    // Fast path: isolated worker subprocess mode (`zigkernel --worker <port> <token>`).
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--worker")) {
        const port = std.fmt.parseInt(u16, args[2], 10) catch std.process.exit(2);
        try worker.runWorkerMain(init, port, args[3]);
        return;
    }

    var stdout_buf: [2048]u8 = undefined;
    var stdout_w = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const stdout = &stdout_w.interface;

    var stderr_buf: [2048]u8 = undefined;
    var stderr_w = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const stderr = &stderr_w.interface;

    if (args.len <= 1) {
        try printUsage(stderr);
        std.process.exit(2);
    }

    var do_install = false;
    var do_check_zig = false;
    var allow_unknown_zig = false;
    var custom_install_dir: ?[]const u8 = null;
    var zig_override: ?[]const u8 = null;
    var hot_reload = (builtin.os.tag == .linux);
    var conn_file_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printUsage(stdout);
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            try stdout.print(
                "zigkernel {s} (Jupyter protocol {s}, Zig {s})\n",
                .{ version_string, protocol.protocol_version, compiler.pinned_zig_version },
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--install")) {
            do_install = true;
        } else if (std.mem.eql(u8, arg, "--check-zig") or std.mem.eql(u8, arg, "--doctor")) {
            do_check_zig = true;
        } else if (std.mem.eql(u8, arg, "--allow-unknown-zig")) {
            allow_unknown_zig = true;
        } else if (std.mem.eql(u8, arg, "--no-hotreload")) {
            hot_reload = false;
        } else if (std.mem.eql(u8, arg, "--dir")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --dir requires a path argument\n");
                try stderr.flush();
                std.process.exit(2);
            }
            custom_install_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--zig")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --zig requires a path argument\n");
                try stderr.flush();
                std.process.exit(2);
            }
            zig_override = args[i];
        } else if (std.mem.eql(u8, arg, "-f")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: -f requires a connection file path\n");
                try stderr.flush();
                std.process.exit(2);
            }
            conn_file_path = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-") and conn_file_path == null) {
            conn_file_path = arg;
        } else {
            try stderr.print("error: unrecognized argument '{s}'\n", .{arg});
            try stderr.flush();
            std.process.exit(2);
        }
    }

    if (do_install) {
        const exe_path = try std.process.executablePathAlloc(io, gpa);
        defer gpa.free(exe_path);

        const default_dir: ?[]u8 = if (custom_install_dir == null)
            try install.resolveDefaultKernelsDir(gpa, init.environ_map)
        else
            null;
        defer if (default_dir) |d| gpa.free(d);

        const kernels_dir = custom_install_dir orelse default_dir.?;
        const installed_json = try install.installKernelSpec(gpa, io, exe_path, kernels_dir);
        defer gpa.free(installed_json);

        try stdout.print("Installed Zig Jupyter kernelspec: {s}\n", .{installed_json});
        try stdout.print("  executable: {s}\n", .{exe_path});
        try stdout.flush();
        return;
    }

    if (do_check_zig) {
        const env_allow = if (init.environ_map.get("ZIGKERNEL_ALLOW_UNKNOWN_ZIG")) |v|
            (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true"))
        else
            false;
        const resolved_zig = try compiler.resolveZigExecutable(gpa, io, init.environ_map, zig_override);
        defer gpa.free(resolved_zig);

        var chk = try compiler.verifyZigVersion(gpa, io, init.environ_map, resolved_zig, allow_unknown_zig or env_allow);
        defer chk.deinit(gpa);
        switch (chk) {
            .ok => |ver| {
                const expected_mm = compiler.majorMinorPrefix(compiler.pinned_zig_version) orelse compiler.pinned_zig_version;
                try stdout.print(
                    "zigkernel {s} toolchain check OK\n  zig executable: {s}\n  zig version:    {s} (pinned: {s} / {s}.x)\n  hot-reload:     {s}\n",
                    .{
                        version_string,
                        resolved_zig,
                        ver,
                        compiler.pinned_zig_version,
                        expected_mm,
                        if (hot_reload) "enabled" else "disabled (--no-hotreload / non-linux)",
                    },
                );
                try stdout.flush();
                return;
            },
            .incompatible => |info| {
                try stderr.print("error: {s}\n", .{info.message});
                try stderr.flush();
                std.process.exit(1);
            },
            .spawn_error => |msg| {
                try stderr.print("error: {s}\n", .{msg});
                try stderr.flush();
                std.process.exit(1);
            },
        }
    }

    const cf_path = conn_file_path orelse {
        try stderr.writeAll("error: missing connection file path\n");
        try printUsage(stderr);
        std.process.exit(2);
    };

    // Enforce pinned Zig 0.17.x toolchain version up-front with a clear message before binding sockets.
    const env_allow_start = if (init.environ_map.get("ZIGKERNEL_ALLOW_UNKNOWN_ZIG")) |v|
        (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true"))
    else
        false;
    const resolved_zig = try compiler.resolveZigExecutable(gpa, io, init.environ_map, zig_override);
    defer gpa.free(resolved_zig);
    {
        var chk = try compiler.verifyZigVersion(gpa, io, init.environ_map, resolved_zig, allow_unknown_zig or env_allow_start);
        defer chk.deinit(gpa);
        switch (chk) {
            .ok => {},
            .incompatible => |info| {
                try stderr.print("error: {s}\n", .{info.message});
                try stderr.flush();
                std.process.exit(1);
            },
            .spawn_error => |msg| {
                try stderr.print("error: {s}\n", .{msg});
                try stderr.flush();
                std.process.exit(1);
            },
        }
    }

    var parsed_cfg = protocol.parseConnectionFile(gpa, io, cf_path) catch |err| {
        try stderr.print("error: failed to load connection file '{s}': {s}\n", .{ cf_path, @errorName(err) });
        try stderr.flush();
        std.process.exit(1);
    };
    defer parsed_cfg.deinit();

    const k = kernel.Kernel.start(
        gpa,
        io,
        parsed_cfg.value,
        .{
            .environ_map = init.environ_map,
            .zig_exe_override = resolved_zig,
            .hot_reload = hot_reload,
            .allow_unknown_zig = allow_unknown_zig or env_allow_start,
            .skip_version_check = true,
        },
    ) catch |err| {
        try stderr.print("error: failed to start kernel: {s}\n", .{@errorName(err)});
        try stderr.flush();
        std.process.exit(1);
    };
    defer k.deinit();

    try k.run();
}

test {
    _ = zmq;
    _ = protocol;
    _ = kernel_rt;
    _ = wrapper;
    _ = session;
    _ = intellisense;
    _ = compiler;
    _ = worker;
    _ = executor;
    _ = kernel;
    _ = install;
}
