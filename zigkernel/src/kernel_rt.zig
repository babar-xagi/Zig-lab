//! Shared runtime ABI and cell helper module (`kernel_rt`).
//!
//! Imported directly by `zigkernel --worker` (host side) AND embedded into each
//! hot-reload session workspace via `@embedFile("kernel_rt.zig")` (guest `.so` side),
//! guaranteeing a single source of truth for the C-ABI `Host` table across every reload.

const std = @import("std");

pub const abi_version: u32 = 3;

pub const StreamKind = enum(u8) {
    stdout = 0,
    stderr = 1,
};

pub const InputStatus = enum(u8) {
    ok = 0,
    not_allowed = 1,
    interrupted = 2,
    buffer_too_small = 3,
};

pub const SlotMode = enum(u8) {
    get_or_create = 0,
    reset = 1,
    get_existing = 2,
};

pub const SlotStatus = enum(u8) {
    existing = 0,
    created = 1,
    missing = 2,
    type_mismatch = 3,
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
    show_result: *const fn (
        ctx: ?*anyopaque,
        ptr: [*]const u8,
        len: usize,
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
        mode: u8,
        status_out: *u8,
    ) callconv(.c) ?*anyopaque,
    read_input: *const fn (
        ctx: ?*anyopaque,
        prompt_ptr: [*]const u8,
        prompt_len: usize,
        password: u8,
        out_buf: [*]u8,
        out_cap: usize,
        out_len: *usize,
    ) callconv(.c) u8,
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

/// Render an HTML snippet in the notebook (`text/html`).
pub fn displayHtml(html: []const u8) void {
    display("text/html", html);
}

/// Format and render an HTML snippet in the notebook (`text/html`).
pub fn displayHtmlFmt(comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [2048]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |slice| {
        displayHtml(slice);
        return;
    } else |_| {}

    const alloc = std.heap.page_allocator;
    const heap_slice = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(heap_slice);
    displayHtml(heap_slice);
}

/// Render Markdown in the notebook (`text/markdown`).
pub fn displayMarkdown(md: []const u8) void {
    display("text/markdown", md);
}

/// Format and render Markdown in the notebook (`text/markdown`).
pub fn displayMarkdownFmt(comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [2048]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |slice| {
        displayMarkdown(slice);
        return;
    } else |_| {}

    const alloc = std.heap.page_allocator;
    const heap_slice = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(heap_slice);
    displayMarkdown(heap_slice);
}

/// Render inline SVG vector graphics (`image/svg+xml`).
pub fn displaySvg(svg: []const u8) void {
    display("image/svg+xml", svg);
}

/// Render a JSON payload in Jupyter's interactive JSON viewer (`application/json`).
pub fn displayJson(json_bytes: []const u8) void {
    display("application/json", json_bytes);
}

/// Render LaTeX math (`text/latex`).
pub fn displayLatex(tex: []const u8) void {
    display("text/latex", tex);
}

/// Render plain text as a rich display block (`text/plain`).
pub fn displayText(text: []const u8) void {
    display("text/plain", text);
}

/// Render a base64-encoded PNG image (`image/png`).
pub fn displayPngBase64(b64: []const u8) void {
    display("image/png", b64);
}

/// Base64-encode raw PNG bytes and display them inline (`image/png`).
pub fn displayPng(raw_png_bytes: []const u8) void {
    const encoder = std.base64.standard.Encoder;
    const encoded_len = encoder.calcSize(raw_png_bytes.len);

    var stack_buf: [8192]u8 = undefined;
    if (encoded_len <= stack_buf.len) {
        const encoded = encoder.encode(stack_buf[0..encoded_len], raw_png_bytes);
        display("image/png", encoded);
        return;
    }

    const alloc = std.heap.page_allocator;
    const heap_buf = alloc.alloc(u8, encoded_len) catch return;
    defer alloc.free(heap_buf);
    const encoded = encoder.encode(heap_buf, raw_png_bytes);
    display("image/png", encoded);
}

pub const InputError = error{
    NoHost,
    StdinNotAllowed,
    Interrupted,
    BufferTooSmall,
};

fn readInputImpl(buf: []u8, prompt: []const u8, password: bool) InputError![]const u8 {
    flush();
    const h = host orelse return error.NoHost;
    var out_len: usize = 0;
    const rc = h.read_input(
        h.ctx,
        prompt.ptr,
        prompt.len,
        @intFromBool(password),
        buf.ptr,
        buf.len,
        &out_len,
    );
    return switch (rc) {
        @intFromEnum(InputStatus.ok) => buf[0..@min(out_len, buf.len)],
        @intFromEnum(InputStatus.interrupted) => error.Interrupted,
        @intFromEnum(InputStatus.buffer_too_small) => error.BufferTooSmall,
        else => error.StdinNotAllowed,
    };
}

/// Prompt the Jupyter user for a line of text over the `stdin` channel (`input_request`).
pub fn input(buf: []u8, prompt: []const u8) InputError![]const u8 {
    return readInputImpl(buf, prompt, false);
}

/// Prompt the Jupyter user for a masked password over the `stdin` channel (`input_request`).
pub fn inputPassword(buf: []u8, prompt: []const u8) InputError![]const u8 {
    return readInputImpl(buf, prompt, true);
}

/// Emit raw `text/plain` as a Jupyter `execute_result` (`Out[N]: ...`).
pub fn showText(text: []const u8) void {
    flush();
    const h = host orelse return;
    h.show_result(h.ctx, text.ptr, text.len);
}

/// Format and emit any Zig expression value as a Jupyter `execute_result` (`Out[N]: ...`).
/// `void` values are silently ignored.
pub fn show(value: anytype) void {
    const T = @TypeOf(value);
    if (T == void) return;

    var stack_buf: [2048]u8 = undefined;
    if (formatValueBuf(&stack_buf, value)) |text| {
        showText(text);
        return;
    } else |_| {}

    const alloc = std.heap.page_allocator;
    const heap_text = formatValueAlloc(alloc, value) catch return;
    defer alloc.free(heap_text);
    showText(heap_text);
}

fn isStringType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const ptr = info.pointer;
    if (ptr.size == .slice and ptr.child == u8) return true;
    if (ptr.size == .one) {
        const child_info = @typeInfo(ptr.child);
        if (child_info == .array and child_info.array.child == u8) return true;
    }
    return false;
}

fn formatValueBuf(buf: []u8, value: anytype) ![]const u8 {
    const T = @TypeOf(value);
    if (comptime isStringType(T)) {
        const slice: []const u8 = value;
        return std.fmt.bufPrint(buf, "\"{s}\"", .{slice});
    }
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => std.fmt.bufPrint(buf, "{d}", .{value}),
        .bool => std.fmt.bufPrint(buf, "{}", .{value}),
        .@"enum" => std.fmt.bufPrint(buf, ".{s}", .{@tagName(value)}),
        else => std.fmt.bufPrint(buf, "{any}", .{value}),
    };
}

fn formatValueAlloc(alloc: std.mem.Allocator, value: anytype) ![]u8 {
    const T = @TypeOf(value);
    if (comptime isStringType(T)) {
        const slice: []const u8 = value;
        return std.fmt.allocPrint(alloc, "\"{s}\"", .{slice});
    }
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => std.fmt.allocPrint(alloc, "{d}", .{value}),
        .bool => std.fmt.allocPrint(alloc, "{}", .{value}),
        .@"enum" => std.fmt.allocPrint(alloc, ".{s}", .{@tagName(value)}),
        else => std.fmt.allocPrint(alloc, "{any}", .{value}),
    };
}

/// Report a returned Zig error name back to the worker supervisor.
pub fn reportError(err_name: []const u8) void {
    flush();
    const h = host orelse return;
    h.report_error(h.ctx, err_name.ptr, err_name.len);
}

/// Map comptime-only numeric types (`comptime_int`, `comptime_float`) to concrete runtime storage types.
pub fn RuntimeType(comptime T: type) type {
    return switch (T) {
        comptime_int => i64,
        comptime_float => f64,
        else => T,
    };
}

/// Never-executed runtime value placeholder used solely inside `@TypeOf(...)` for type inference
/// in `prelude.zig` without triggering comptime evaluation of `undefined`.
pub fn runtimeVal(comptime T: type) T {
    unreachable;
}

fn fnvMixBytes(h_in: u64, bytes: []const u8) u64 {
    var h = h_in;
    const prime: u64 = 0x100000001b3;
    for (bytes) |b| {
        h ^= b;
        h *%= prime;
    }
    return h;
}

fn fnvMixU64(h_in: u64, val: u64) u64 {
    const prime: u64 = 0x100000001b3;
    return (h_in ^ val) *% prime;
}

fn typeHashRec(comptime T: type, comptime depth: usize, h_in: u64) u64 {
    var h = fnvMixBytes(h_in, @typeName(T));
    const info = @typeInfo(T);
    h = fnvMixU64(h, @intFromEnum(info));

    if (depth == 0) return h;

    switch (info) {
        .int => |i| {
            h = fnvMixU64(h, @intFromEnum(i.signedness));
            h = fnvMixU64(h, i.bits);
        },
        .float => |f| {
            h = fnvMixU64(h, f.bits);
        },
        .array => |a| {
            h = fnvMixU64(h, a.len);
            h = typeHashRec(a.child, depth - 1, h);
        },
        .vector => |v| {
            h = fnvMixU64(h, v.len);
            h = typeHashRec(v.child, depth - 1, h);
        },
        .optional => |o| {
            h = typeHashRec(o.child, depth - 1, h);
        },
        .pointer => |p| {
            h = fnvMixU64(h, @intFromEnum(p.size));
            h = fnvMixU64(h, @intFromBool(p.attrs.@"const"));
            h = fnvMixU64(h, @intFromBool(p.attrs.@"volatile"));
            h = fnvMixU64(h, p.attrs.@"align" orelse 0);
            h = typeHashRec(p.child, depth - 1, h);
        },
        .@"struct" => |s| {
            h = fnvMixU64(h, @sizeOf(T));
            h = fnvMixU64(h, @alignOf(T));
            h = fnvMixU64(h, @intFromEnum(s.layout));
            h = fnvMixU64(h, s.field_names.len);
            inline for (s.field_names, s.field_types) |fname, FType| {
                h = fnvMixBytes(h, fname);
                h = fnvMixU64(h, @offsetOf(T, fname));
                h = typeHashRec(FType, depth - 1, h);
            }
        },
        .@"union" => |u| {
            h = fnvMixU64(h, @sizeOf(T));
            h = fnvMixU64(h, @alignOf(T));
            h = fnvMixU64(h, @intFromEnum(u.layout));
            h = fnvMixU64(h, u.field_names.len);
            if (u.tag_type) |tt| {
                h = typeHashRec(tt, depth - 1, h);
            }
            inline for (u.field_names, u.field_types) |fname, FType| {
                h = fnvMixBytes(h, fname);
                h = typeHashRec(FType, depth - 1, h);
            }
        },
        .@"enum" => |e| {
            h = typeHashRec(e.tag_type, depth - 1, h);
            h = fnvMixU64(h, e.field_names.len);
            inline for (e.field_names, e.field_values) |fname, fval| {
                h = fnvMixBytes(h, fname);
                h = fnvMixU64(h, @as(u64, @bitCast(@as(i64, @intCast(fval)))));
            }
        },
        .error_union => |eu| {
            h = typeHashRec(eu.payload, depth - 1, h);
            h = typeHashRec(eu.error_set, depth - 1, h);
        },
        else => {},
    }
    return h;
}

/// Compute a deep comptime structural fingerprint for any Zig type (detects field additions,
/// renames, reorders, and type changes even when `@sizeOf(T)` and `@typeName(T)` stay equal).
pub fn typeHash(comptime T: type) u64 {
    return comptime typeHashRec(T, 6, 0xcbf29ce484222325);
}

pub const SlotError = error{
    NoHost,
    SlotTypeMismatch,
    StaleVariable,
    MissingVariable,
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
    var status_raw: u8 = 0;
    const raw = h.get_slot(
        h.ctx,
        name.ptr,
        name.len,
        @max(@sizeOf(T), 1),
        @max(@alignOf(T), 1),
        typeHash(T),
        @intFromEnum(SlotMode.get_or_create),
        &status_raw,
    ) orelse return error.SlotTypeMismatch;
    return .{
        .ptr = @ptrCast(@alignCast(raw)),
        .created = status_raw == @intFromEnum(SlotStatus.created),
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

/// Create or overwrite a persistent worker slot with a new value & type (used by automatic `var x = ...`).
pub fn slotReset(comptime T: type, name: []const u8, value: T) SlotError!*T {
    const h = host orelse return error.NoHost;
    var status_raw: u8 = 0;
    const raw = h.get_slot(
        h.ctx,
        name.ptr,
        name.len,
        @max(@sizeOf(T), 1),
        @max(@alignOf(T), 1),
        typeHash(T),
        @intFromEnum(SlotMode.reset),
        &status_raw,
    ) orelse return error.NoHost;
    const ptr: *T = @ptrCast(@alignCast(raw));
    ptr.* = value;
    return ptr;
}

/// Look up an existing persistent worker slot without creating it (used by automatic persisted var loads).
pub fn slotExisting(comptime T: type, name: []const u8) SlotError!*T {
    const h = host orelse return error.NoHost;
    var status_raw: u8 = 0;
    const raw = h.get_slot(
        h.ctx,
        name.ptr,
        name.len,
        @max(@sizeOf(T), 1),
        @max(@alignOf(T), 1),
        typeHash(T),
        @intFromEnum(SlotMode.get_existing),
        &status_raw,
    ) orelse {
        if (status_raw == @intFromEnum(SlotStatus.type_mismatch)) {
            return error.StaleVariable;
        }
        return error.MissingVariable;
    };
    return @ptrCast(@alignCast(raw));
}

// ============================================================================
// Unit Tests
// ============================================================================

test "structural typeHash distinguishes same-size structs with changed fields" {
    const A = struct { x: f32, y: f32 };
    const B = struct { x: i32, y: i32 };
    const C = struct { a: f32, b: f32 };
    const D = struct { x: f32, y: f32, z: f32 };

    try std.testing.expect(typeHash(A) != typeHash(B));
    try std.testing.expect(typeHash(A) != typeHash(C));
    try std.testing.expect(typeHash(A) != typeHash(D));
    try std.testing.expect(typeHash(B) != typeHash(C));
}

test "kernel_rt buffers stdout, formats show(), and handles slot modes" {
    const MockHost = struct {
        out: [256]u8 = undefined,
        out_len: usize = 0,
        last_mime: [64]u8 = undefined,
        last_mime_len: usize = 0,
        last_disp: [256]u8 = undefined,
        last_disp_len: usize = 0,
        shown: [256]u8 = undefined,
        shown_len: usize = 0,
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

        fn onDisplay(
            ctx: ?*anyopaque,
            mime_ptr: [*]const u8,
            mime_len: usize,
            data_ptr: [*]const u8,
            data_len: usize,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(self.last_mime[0..mime_len], mime_ptr[0..mime_len]);
            self.last_mime_len = mime_len;
            @memcpy(self.last_disp[0..data_len], data_ptr[0..data_len]);
            self.last_disp_len = data_len;
        }

        fn onReadInput(
            _: ?*anyopaque,
            _: [*]const u8,
            _: usize,
            password: u8,
            out_buf: [*]u8,
            out_cap: usize,
            out_len: *usize,
        ) callconv(.c) u8 {
            const reply = if (password != 0) "secret" else "Alice";
            if (reply.len > out_cap) return @intFromEnum(InputStatus.buffer_too_small);
            @memcpy(out_buf[0..reply.len], reply);
            out_len.* = reply.len;
            return @intFromEnum(InputStatus.ok);
        }

        fn onShow(ctx: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(self.shown[0..len], ptr[0..len]);
            self.shown_len = len;
        }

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
            mode: u8,
            status_out: *u8,
        ) callconv(.c) ?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (size > @sizeOf(i64)) {
                status_out.* = @intFromEnum(SlotStatus.type_mismatch);
                return null;
            }
            if (mode == @intFromEnum(SlotMode.reset)) {
                self.slot_exists = true;
                self.slot_hash = th;
                status_out.* = @intFromEnum(SlotStatus.created);
                return @ptrCast(&self.slot_storage);
            }
            if (!self.slot_exists) {
                if (mode == @intFromEnum(SlotMode.get_existing)) {
                    status_out.* = @intFromEnum(SlotStatus.missing);
                    return null;
                }
                self.slot_exists = true;
                self.slot_hash = th;
                status_out.* = @intFromEnum(SlotStatus.created);
                return @ptrCast(&self.slot_storage);
            }
            if (self.slot_hash != th) {
                status_out.* = @intFromEnum(SlotStatus.type_mismatch);
                return null;
            }
            status_out.* = @intFromEnum(SlotStatus.existing);
            return @ptrCast(&self.slot_storage);
        }
    };

    var mock: MockHost = .{};
    const h: Host = .{
        .ctx = &mock,
        .write_stream = MockHost.onStream,
        .display_data = MockHost.onDisplay,
        .show_result = MockHost.onShow,
        .report_error = MockHost.onError,
        .get_slot = MockHost.onSlot,
        .read_input = MockHost.onReadInput,
    };

    beginCell(&h);
    print("val={d}", .{42});
    try std.testing.expectEqual(@as(usize, 0), mock.out_len);

    try std.testing.expectError(error.MissingVariable, slotExisting(i64, "counter"));
    const p1 = try slotReset(i64, "counter", 10);
    p1.* += 5;
    const p2 = try slotExisting(i64, "counter");
    try std.testing.expectEqual(@as(i64, 15), p2.*);
    try std.testing.expectError(error.StaleVariable, slotExisting(f64, "counter"));

    show(@as(i32, 99));
    try std.testing.expectEqualStrings("99", mock.shown[0..mock.shown_len]);
    show("hi");
    try std.testing.expectEqualStrings("\"hi\"", mock.shown[0..mock.shown_len]);
    show({}); // void does not overwrite

    displayHtmlFmt("<b>{d}</b>", .{7});
    try std.testing.expectEqualStrings("text/html", mock.last_mime[0..mock.last_mime_len]);
    try std.testing.expectEqualStrings("<b>7</b>", mock.last_disp[0..mock.last_disp_len]);

    const png_magic = "\x89PNG\r\n\x1a\n";
    displayPng(png_magic);
    try std.testing.expectEqualStrings("image/png", mock.last_mime[0..mock.last_mime_len]);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", mock.last_disp[0..mock.last_disp_len]);

    var in_buf: [32]u8 = undefined;
    const name = try input(&in_buf, "Name: ");
    try std.testing.expectEqualStrings("Alice", name);
    const pw = try inputPassword(&in_buf, "Pass: ");
    try std.testing.expectEqualStrings("secret", pw);

    reportError("Boom");
    endCell();

    try std.testing.expectEqualStrings("val=42", mock.out[0..mock.out_len]);
    try std.testing.expectEqualStrings("Boom", mock.err_name[0..mock.err_len]);
}
