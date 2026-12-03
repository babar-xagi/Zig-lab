//! `zigkernel` — Native Zig Hot-Reload Stateful Jupyter Kernel (Phase 5).
//!
//! Usage:
//!   zigkernel <connection_file>
//!   zigkernel -f <connection_file>
//!   zigkernel --zig <zig_path> <connection_file>
//!   zigkernel --no-hotreload <connection_file>
//!   zigkernel --worker <port> <token>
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

pub const version_string = "0.5.0";

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\zigkernel — Native Zig Hot-Reload Stateful Jupyter Kernel (Phase 5)
        \\
        \\Usage:
        \\  zigkernel <connection_file>              Start kernel using Jupyter connection JSON
        \\  zigkernel -f <connection_file>           Start kernel (ipykernel-compatible flag)
        \\  zigkernel --zig <path> <connection_file> Start kernel using an explicit zig binary
        \\  zigkernel --no-hotreload <conn_file>     Disable incremental hot-reload (Phase 2 fallback)
        \\  zigkernel --install [--dir <path>]       Write Jupyter kernelspec (zig/kernel.json)
        \\  zigkernel --version                      Show kernel and protocol version
        \\  zigkernel --help                         Show this help message
        \\
    );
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
                "zigkernel {s} (Jupyter protocol {s}, Zig 0.17.1)\n",
                .{ version_string, protocol.protocol_version },
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--install")) {
            do_install = true;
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

    const cf_path = conn_file_path orelse {
        try stderr.writeAll("error: missing connection file path\n");
        try printUsage(stderr);
        std.process.exit(2);
    };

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
            .zig_exe_override = zig_override,
            .hot_reload = hot_reload,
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
