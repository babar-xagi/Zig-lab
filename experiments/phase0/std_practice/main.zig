const std = @import("std");
const Io = std.Io;

const ConnectionFile = struct {
    ip: []const u8,
    transport: []const u8,
    signature_scheme: []const u8,
    key: []const u8,
    shell_port: u16,
    iopub_port: u16,
    stdin_port: u16,
    control_port: u16,
    hb_port: u16,
    kernel_name: ?[]const u8 = null,
};

fn formatUuidV4(io: Io, out: *[36]u8) void {
    var bytes: [16]u8 = undefined;
    io.randomSecure(&bytes) catch {
        io.random(&bytes);
    };
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant RFC 4122

    _ = std.fmt.bufPrint(
        out,
        "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
        .{
            bytes[0],  bytes[1],  bytes[2],  bytes[3],
            bytes[4],  bytes[5],  bytes[6],  bytes[7],
            bytes[8],  bytes[9],  bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
        },
    ) catch unreachable;
}

fn spawnAndReadBothPipes(
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) !struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
} {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    // Read stdout and stderr concurrently via Io.File.MultiReader BEFORE wait()
    // so large output on either pipe never deadlocks and pipes aren't closed early.
    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    while (mr.fill(4096, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try mr.checkAnyError();

    const term = try child.wait(io);
    const stdout_slice = try mr.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try mr.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);

    return .{
        .term = term,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
    };
}

fn computeJupyterHmacHex(
    key: []const u8,
    header: []const u8,
    parent_header: []const u8,
    metadata: []const u8,
    content: []const u8,
) [64]u8 {
    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var ctx = HmacSha256.init(key);
    ctx.update(header);
    ctx.update(parent_header);
    ctx.update(metadata);
    ctx.update(content);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    ctx.final(&mac);

    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&mac}) catch unreachable;
    return hex;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const out = &stdout_writer.interface;

    // 1. Practice spawning a child process and reading stdout + stderr without deadlock.
    // Generate >100 KB on both stdout and stderr concurrently to stress pipe buffers (>64 KB).
    const res = try spawnAndReadBothPipes(gpa, io, init.environ_map, &.{
        "/bin/sh",
        "-c",
        "python3 -c \"import sys; sys.stdout.write('O'*80000); sys.stderr.write('E'*80000)\"",
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    std.debug.assert(res.stdout.len == 80000);
    std.debug.assert(res.stderr.len == 80000);
    std.debug.assert(res.stdout[0] == 'O' and res.stdout[res.stdout.len - 1] == 'O');
    std.debug.assert(res.stderr[0] == 'E' and res.stderr[res.stderr.len - 1] == 'E');

    try out.print(
        "[1] spawn+MultiReader: term={f}, stdout_len={d}, stderr_len={d}\n",
        .{ res.term, res.stdout.len, res.stderr.len },
    );

    // Also spawn zig version if zig path was passed via argv[1].
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        const zig_res = try spawnAndReadBothPipes(gpa, io, init.environ_map, &.{
            args[1],
            "version",
        });
        defer gpa.free(zig_res.stdout);
        defer gpa.free(zig_res.stderr);
        const trimmed = std.mem.trimEnd(u8, zig_res.stdout, "\r\n");
        try out.print("[1b] spawned zig version: {s} ({f})\n", .{ trimmed, zig_res.term });
    }

    // 2. Practice parsing Jupyter connection JSON with std.json.
    const sample_conn_json =
        \\{
        \\  "shell_port": 55501,
        \\  "iopub_port": 55502,
        \\  "stdin_port": 55503,
        \\  "control_port": 55504,
        \\  "hb_port": 55505,
        \\  "ip": "127.0.0.1",
        \\  "key": "a0436f6c-1916-498b-8eb9-e81ab9368e84",
        \\  "transport": "tcp",
        \\  "signature_scheme": "hmac-sha256",
        \\  "kernel_name": "zig"
        \\}
    ;
    var parsed = try std.json.parseFromSlice(ConnectionFile, gpa, sample_conn_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const conn = parsed.value;
    try out.print(
        "[2] std.json parsed: {s}://{s} shell={d} iopub={d} hb={d} scheme={s}\n",
        .{ conn.transport, conn.ip, conn.shell_port, conn.iopub_port, conn.hb_port, conn.signature_scheme },
    );

    // 3. Practice HMAC-SHA256 + randomSecure UUIDv4.
    var uuid: [36]u8 = undefined;
    formatUuidV4(io, &uuid);

    const header_json = "{\"msg_id\":\"1\",\"username\":\"zig\",\"session\":\"s\",\"msg_type\":\"execute_request\",\"version\":\"5.5\"}";
    const parent_json = "{}";
    const meta_json = "{}";
    const content_json = "{\"code\":\"1 + 1\"}";
    const sig = computeJupyterHmacHex(conn.key, header_json, parent_json, meta_json, content_json);

    // Verify RFC 4231 test vector #2 ("Jefe" / "what do ya want for nothing?")
    const rfc_sig = computeJupyterHmacHex("Jefe", "what do ya ", "want for ", "nothing", "?");
    const expected_rfc = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843";
    std.debug.assert(std.mem.eql(u8, &rfc_sig, expected_rfc));

    try out.print("[3] HMAC-SHA256 sig={s}\n", .{&sig});
    try out.print("[3b] RFC4231 vector verified, randomSecure UUIDv4={s}\n", .{&uuid});
    try out.flush();
}
