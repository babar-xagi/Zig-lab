//! Shared runtime ABI and cell helper module (`kernel_rt`).
//!
//! Imported directly by `zigkernel --worker` (host side) AND embedded into each
//! hot-reload session workspace via `@embedFile("kernel_rt.zig")` (guest `.so` side),
//! guaranteeing a single source of truth for the C-ABI `Host` table across every reload.

const std = @import("std");

pub const abi_version: u32 = 1;

pub const StreamKind = enum(u8) {
    stdout = 0,
    stderr = 1,
};

/// Strict C-ABI callback table passed from `zigkernel --worker` into `libsession.so`'s `zk_run`.
pub const Host = extern struct {
    abi_version: u32 = abi_version,
    ctx: ?*anyopaque = null,
    write_stream: *const fn (
        ctx: ?*anyopaque,
        stream_kind: u8,
        ptr: [*]const u8,
        len: usize,
    ) callconv(.c) void,
    display_data: *const fn (
        ctx: ?*anyopaque,
        mime_ptr: [*]const u8,
        mime_len: usize,
        data_ptr: [*]const u8,
        data_len: usize,
    ) callconv(.c) void,
    report_error: *const fn (
        ctx: ?*anyopaque,
        ptr: [*]const u8,
        len: usize,
    ) callconv(.c) void,
    get_slot: *const fn (
        ctx: ?*anyopaque,
        name_ptr: [*]const u8,
        name_len: usize,
        size: usize,
        alignment: usize,
        type_hash: u64,
        created_out: *u8,
    ) callconv(.c) ?*anyopaque,
    argc: usize = 0,
    argv: ?[*]const [*:0]const u8 = null,
    envp: ?[*:null]const ?[*:0]const u8 = null,
};

/// Active host pointer installed for the duration of a single `zk_run` cell call.
pub var host: ?*const Host = null;

var stdout_buf: [4096]u8 = undefined;
var stdout_len: usize = 0;

/// Called by `session.zig` at the beginning of each cell invocation.
pub fn beginCell(h: *const Host) void {
    host = h;
    stdout_len = 0;
}

/// Called by `session.zig` via `defer` when a cell returns (normally or with an error).
/// Always flushes buffered `rt` writers so no trailing output is lost.
pub fn endCell() void {
    flush();
    host = null;
}

/// Flush any buffered `rt.print` / `rt.writeStdout` bytes to the worker host.
pub fn flush() void {
    if (stdout_len == 0) return;
    if (host) |h| {
        h.write_stream(h.ctx, @intFromEnum(StreamKind.stdout), &stdout_buf, stdout_len);
    }
    stdout_len = 0;
}

/// Write bytes to the cell's Jupyter `stdout` stream (buffered, auto-flushed on newline/full/endCell).
pub fn writeStdout(bytes: []const u8) void {
    if (bytes.len == 0) return;
    const h = host orelse return;

    if (bytes.len >= stdout_buf.len) {
        flush();
        h.write_stream(h.ctx, @intFromEnum(StreamKind.stdout), bytes.ptr, bytes.len);
        return;
    }

    if (stdout_len + bytes.len > stdout_buf.len) {
        flush();
    }
    @memcpy(stdout_buf[stdout_len .. stdout_len + bytes.len], bytes);
    stdout_len += bytes.len;

    if (std.mem.indexOfScalar(u8, bytes, '\n') != null) {
        flush();
    }
}

/// Write bytes directly to the cell's Jupyter `stderr` stream.
pub fn writeStderr(bytes: []const u8) void {
    if (bytes.len == 0) return;
    const h = host orelse return;
    h.write_stream(h.ctx, @intFromEnum(StreamKind.stderr), bytes.ptr, bytes.len);
}

/// Format and write text to Jupyter `stdout` (convenience alternative to `std.Io.File.stdout()`).
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |slice| {
        writeStdout(slice);
        return;
    } else |_| {}

    const alloc = std.heap.page_allocator;
    const heap_slice = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(heap_slice);
    writeStdout(heap_slice);
}

/// Format and write text to Jupyter `stderr`.
pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |slice| {
        writeStderr(slice);
        return;
    } else |_| {}

    const alloc = std.heap.page_allocator;
    const heap_slice = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(heap_slice);
    writeStderr(heap_slice);
}

/// Emit a Jupyter `display_data` MIME bundle (e.g. `"text/html"`, `"application/json"`).
pub fn display(mime: []const u8, data: []const u8) void {
    flush();
    const h = host orelse return;
    h.display_data(h.ctx, mime.ptr, mime.len, data.ptr, data.len);
}

/// Report a returned Zig error name back to the worker supervisor.
pub fn reportError(err_name: []const u8) void {
    flush();
    const h = host orelse return;
    h.report_error(h.ctx, err_name.ptr, err_name.len);
}

/// Compute a stable comptime structural fingerprint for a Zig type (used for persistent worker slots).
pub fn typeHash(comptime T: type) u64 {
    var h: u64 = 0xcbf29ce484222325;
    const prime: u64 = 0x100000001b3;
    for (@typeName(T)) |b| {
        h ^= b;
        h *%= prime;
    }
    h ^= @as(u64, @sizeOf(T));
    h *%= prime;
    h ^= @as(u64, @alignOf(T));
    h *%= prime;
    return h;
}

pub const SlotError = error{
    NoHost,
    SlotTypeMismatch,
};

pub fn SlotHandle(comptime T: type) type {
    return struct {
        ptr: *T,
        created: bool,
    };
}

/// Look up or allocate a persistent named value slot living in the worker process.
/// Returns `error.SlotTypeMismatch` if an existing slot has a different size, alignment, or type hash.
pub fn slot(comptime T: type, name: []const u8) SlotError!SlotHandle(T) {
    const h = host orelse return error.NoHost;
    var created: u8 = 0;
    const raw = h.get_slot(
        h.ctx,
        name.ptr,
        name.len,
        @max(@sizeOf(T), 1),
        @max(@alignOf(T), 1),
        typeHash(T),
        &created,
    ) orelse return error.SlotTypeMismatch;
    return .{
        .ptr = @ptrCast(@alignCast(raw)),
        .created = created != 0,
    };
}

/// Look up a persistent named slot, initializing it to `default_value` only the first time it is created.
pub fn slotInit(comptime T: type, name: []const u8, default_value: T) SlotError!*T {
    const handle = try slot(T, name);
    if (handle.created) {
        handle.ptr.* = default_value;
    }
    return handle.ptr;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "kernel_rt buffers stdout, flushes on newline and endCell, and handles slots" {
    const MockHost = struct {
        out: [256]u8 = undefined,
        out_len: usize = 0,
        err_name: [64]u8 = undefined,
        err_len: usize = 0,
        slot_storage: i64 align(@alignOf(i64)) = 0,
        slot_exists: bool = false,
        slot_hash: u64 = 0,

        fn onStream(ctx: ?*anyopaque, kind: u8, ptr: [*]const u8, len: usize) callconv(.c) void {
            _ = kind;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(self.out[self.out_len .. self.out_len + len], ptr[0..len]);
            self.out_len += len;
        }

        fn onDisplay(_: ?*anyopaque, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(.c) void {}

        fn onError(ctx: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(self.err_name[0..len], ptr[0..len]);
            self.err_len = len;
        }

        fn onSlot(
            ctx: ?*anyopaque,
            _: [*]const u8,
            _: usize,
            size: usize,
            _: usize,
            th: u64,
            created_out: *u8,
        ) callconv(.c) ?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (size > @sizeOf(i64)) return null;
            if (!self.slot_exists) {
                self.slot_exists = true;
                self.slot_hash = th;
                created_out.* = 1;
                return @ptrCast(&self.slot_storage);
            }
            if (self.slot_hash != th) return null;
            created_out.* = 0;
            return @ptrCast(&self.slot_storage);
        }
    };

    var mock: MockHost = .{};
    const h: Host = .{
        .ctx = &mock,
        .write_stream = MockHost.onStream,
        .display_data = MockHost.onDisplay,
        .report_error = MockHost.onError,
        .get_slot = MockHost.onSlot,
    };

    beginCell(&h);
    print("val={d}", .{42});
    // Buffered until newline or endCell
    try std.testing.expectEqual(@as(usize, 0), mock.out_len);
    const p1 = try slotInit(i64, "counter", 10);
    p1.* += 5;
    const p2 = try slotInit(i64, "counter", 999);
    try std.testing.expectEqual(@as(i64, 15), p2.*);
    try std.testing.expectError(error.SlotTypeMismatch, slot(f64, "counter"));
    reportError("Boom");
    endCell();

    try std.testing.expectEqualStrings("val=42", mock.out[0..mock.out_len]);
    try std.testing.expectEqualStrings("Boom", mock.err_name[0..mock.err_len]);
}
