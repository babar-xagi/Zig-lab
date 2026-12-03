//! Phase 3 Isolated Hot-Reload Worker (`--worker`) and Supervisor.
//!
//! Architecture:
//! - `zigkernel` spawns `<self> --worker <port> <token>` with:
//!     * a dedicated authenticated loopback TCP control socket (`RUN`, `STREAM`, `DISPLAY`, `DONE`, `SHUTDOWN`)
//!     * dedicated `stdout` (fd 1) and `stderr` (fd 2) pipes exclusively for user cell output
//! - Worker loads each unique `.so` generation via `std.DynLib` (`DlDynLib` / `dlopen`) and NEVER calls `dlclose`.
//! - After each cell returns, the worker flushes stdio and writes a unique 28-byte per-cell fence token
//!   to both `stdout` and `stderr`, guaranteeing 100% deterministic stream ordering before `execute_reply`.
//! - If a cell panics, segfaults, exits, or is killed by `interrupt_request`, the worker dies cleanly while
//!   `zigkernel` stays alive, drains all panic output, reports the failure, and respawns a fresh worker.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const kernel_rt = @import("kernel_rt.zig");
const wrapper = @import("wrapper.zig");

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_chunk: *const fn (ctx: *anyopaque, stream_name: []const u8, bytes: []const u8) void,

    pub fn emit(self: StreamSink, stream_name: []const u8, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.on_chunk(self.ctx, stream_name, bytes);
    }
};

pub const DisplaySink = struct {
    ctx: *anyopaque,
    on_display: *const fn (ctx: *anyopaque, mime: []const u8, data: []const u8) void,

    pub fn emit(self: DisplaySink, mime: []const u8, data: []const u8) void {
        self.on_display(self.ctx, mime, data);
    }
};

pub const ResultSink = struct {
    ctx: *anyopaque,
    on_result: *const fn (ctx: *anyopaque, text_plain: []const u8) void,

    pub fn emit(self: ResultSink, text_plain: []const u8) void {
        self.on_result(self.ctx, text_plain);
    }
};

pub const InputReplyData = union(enum) {
    ok: []u8,
    not_allowed,
    interrupted,

    pub fn deinit(self: *InputReplyData, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |buf| gpa.free(buf),
            .not_allowed, .interrupted => {},
        }
        self.* = .not_allowed;
    }
};

pub const InputSink = struct {
    ctx: *anyopaque,
    on_input: *const fn (ctx: *anyopaque, prompt: []const u8, password: bool) InputReplyData,

    pub fn request(self: InputSink, prompt: []const u8, password: bool) InputReplyData {
        return self.on_input(self.ctx, prompt, password);
    }
};

const FrameTag = enum(u8) {
    hello = 1,
    run = 2,
    stream = 3,
    display = 4,
    done = 5,
    shutdown = 6,
    execute_result = 7,
    clear_slots = 8,
    delete_slot = 9,
    input_request = 10,
    input_reply = 11,

    fn fromByte(b: u8) ?FrameTag {
        return switch (b) {
            1 => .hello,
            2 => .run,
            3 => .stream,
            4 => .display,
            5 => .done,
            6 => .shutdown,
            7 => .execute_result,
            8 => .clear_slots,
            9 => .delete_slot,
            10 => .input_request,
            11 => .input_reply,
            else => null,
        };
    }
};

const DoneStatus = enum(u8) {
    ok = 0,
    zig_error = 1,
    load_error = 2,
    nonzero_exit = 3,

    fn fromByte(b: u8) ?DoneStatus {
        return switch (b) {
            0 => .ok,
            1 => .zig_error,
            2 => .load_error,
            3 => .nonzero_exit,
            else => null,
        };
    }
};

const fence_magic = "\x00\x1fZKFENCE!";
const fence_suffix = "\x1f\x00";
const fence_len: usize = fence_magic.len + 16 + fence_suffix.len; // 28 bytes

fn generateFence(io: Io) [fence_len]u8 {
    var rand_bytes: [8]u8 = undefined;
    io.randomSecure(&rand_bytes) catch {
        const ts = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
        const v: u64 = @truncate(@as(u96, @bitCast(ts)));
        std.mem.writeInt(u64, &rand_bytes, v, .little);
    };
    var out: [fence_len]u8 = undefined;
    @memcpy(out[0..fence_magic.len], fence_magic);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    @memcpy(out[fence_magic.len .. fence_magic.len + 16], &hex);
    @memcpy(out[fence_magic.len + 16 ..], fence_suffix);
    return out;
}

fn generateTokenHex(io: Io) [32]u8 {
    var raw: [16]u8 = undefined;
    io.randomSecure(&raw) catch {
        const ts = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
        std.mem.writeInt(u128, &raw, @as(u128, @as(u96, @bitCast(ts))), .little);
    };
    return std.fmt.bytesToHex(raw, .lower);
}

fn setTcpNoDelay(handle: net.Socket.Handle) void {
    if (builtin.os.tag == .linux or builtin.os.tag.isDarwin()) {
        const one: i32 = 1;
        _ = std.posix.setsockopt(handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
}

fn writeRawAll(stream: net.Stream, io: Io, bytes: []const u8) !void {
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

fn writeFrame(stream: net.Stream, io: Io, tag: FrameTag, payload: []const u8) !void {
    var hdr: [5]u8 = undefined;
    hdr[0] = @intFromEnum(tag);
    std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .little);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(&hdr);
    if (payload.len > 0) {
        try w.interface.writeAll(payload);
    }
    try w.interface.flush();
}

const ReceivedFrame = struct {
    tag: FrameTag,
    payload: []u8,

    fn deinit(self: *ReceivedFrame, gpa: std.mem.Allocator) void {
        gpa.free(self.payload);
        self.payload = &.{};
    }
};

fn readFrame(gpa: std.mem.Allocator, reader: *Io.Reader, max_bytes: usize) !ReceivedFrame {
    var hdr: [5]u8 = undefined;
    try reader.readSliceAll(&hdr);
    const tag = FrameTag.fromByte(hdr[0]) orelse return error.InvalidWorkerFrame;
    const len = std.mem.readInt(u32, hdr[1..5], .little);
    if (len > max_bytes) return error.WorkerFrameTooLarge;

    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    if (len > 0) {
        try reader.readSliceAll(payload);
    }
    return .{ .tag = tag, .payload = payload };
}

// ============================================================================
// Persistent Named Slot Store (lives in Worker Process across reloads)
// ============================================================================

pub const SlotStore = struct {
    const Entry = struct {
        bytes: []u8,
        alignment: usize,
        size: usize,
        type_hash: u64,
    };

    gpa: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn init(gpa: std.mem.Allocator) SlotStore {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *SlotStore) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            freeAligned(self.gpa, kv.value_ptr.bytes, kv.value_ptr.alignment);
        }
        self.map.deinit(self.gpa);
    }

    pub fn clearAll(self: *SlotStore) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            freeAligned(self.gpa, kv.value_ptr.bytes, kv.value_ptr.alignment);
        }
        self.map.clearRetainingCapacity();
    }

    pub fn delete(self: *SlotStore, name: []const u8) bool {
        if (self.map.fetchRemove(name)) |kv| {
            self.gpa.free(kv.key);
            freeAligned(self.gpa, kv.value.bytes, kv.value.alignment);
            return true;
        }
        return false;
    }

    pub fn getOrCreateWithMode(
        self: *SlotStore,
        name: []const u8,
        size: usize,
        alignment: usize,
        type_hash: u64,
        mode: kernel_rt.SlotMode,
        status_out: *u8,
    ) ?*anyopaque {
        const eff_size = @max(size, 1);
        const eff_align = std.math.ceilPowerOfTwo(usize, @max(alignment, 1)) catch {
            status_out.* = @intFromEnum(kernel_rt.SlotStatus.missing);
            return null;
        };

        if (self.map.getPtr(name)) |entry| {
            if (mode == .reset) {
                if (entry.size == eff_size and entry.alignment == eff_align) {
                    @memset(entry.bytes, 0);
                    entry.type_hash = type_hash;
                } else {
                    const new_buf = allocAlignedZeroed(self.gpa, eff_size, eff_align) catch {
                        status_out.* = @intFromEnum(kernel_rt.SlotStatus.missing);
                        return null;
                    };
                    freeAligned(self.gpa, entry.bytes, entry.alignment);
                    entry.* = .{
                        .bytes = new_buf,
                        .alignment = eff_align,
                        .size = eff_size,
                        .type_hash = type_hash,
                    };
                }
                status_out.* = @intFromEnum(kernel_rt.SlotStatus.created);
                return @ptrCast(entry.bytes.ptr);
            }

            if (entry.size != eff_size or entry.alignment != eff_align or entry.type_hash != type_hash) {
                status_out.* = @intFromEnum(kernel_rt.SlotStatus.type_mismatch);
                return null;
            }
            status_out.* = @intFromEnum(kernel_rt.SlotStatus.existing);
            return @ptrCast(entry.bytes.ptr);
        }

        if (mode == .get_existing) {
            status_out.* = @intFromEnum(kernel_rt.SlotStatus.missing);
            return null;
        }

        const key_copy = self.gpa.dupe(u8, name) catch return null;
        errdefer self.gpa.free(key_copy);

        const mem_buf = allocAlignedZeroed(self.gpa, eff_size, eff_align) catch return null;
        errdefer freeAligned(self.gpa, mem_buf, eff_align);

        self.map.put(self.gpa, key_copy, .{
            .bytes = mem_buf,
            .alignment = eff_align,
            .size = eff_size,
            .type_hash = type_hash,
        }) catch return null;

        status_out.* = @intFromEnum(kernel_rt.SlotStatus.created);
        return @ptrCast(mem_buf.ptr);
    }

    pub fn getOrCreate(
        self: *SlotStore,
        name: []const u8,
        size: usize,
        alignment: usize,
        type_hash: u64,
        created_out: *u8,
    ) ?*anyopaque {
        return self.getOrCreateWithMode(name, size, alignment, type_hash, .get_or_create, created_out);
    }

    fn allocAlignedZeroed(gpa: std.mem.Allocator, size: usize, alignment: usize) ![]u8 {
        const al: std.mem.Alignment = .fromByteUnits(alignment);
        const raw = gpa.rawAlloc(size, al, @returnAddress()) orelse return error.OutOfMemory;
        const slice = raw[0..size];
        @memset(slice, 0);
        return slice;
    }

    fn freeAligned(gpa: std.mem.Allocator, slice: []u8, alignment: usize) void {
        const al: std.mem.Alignment = .fromByteUnits(alignment);
        gpa.rawFree(slice, al, @returnAddress());
    }
};

// ============================================================================
// Worker Child Process Entry (`zigkernel --worker <port> <token>`)
// ============================================================================

const ZkRunFn = *const fn (*const kernel_rt.Host) callconv(.c) c_int;

const WorkerContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    stream_reader: *Io.Reader,
    slots: SlotStore,
    reported_error: std.ArrayList(u8) = .empty,

    fn onWriteStream(ctx_ptr: ?*anyopaque, kind: u8, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return));
        if (len == 0) return;

        var stack_buf: [4096]u8 = undefined;
        if (1 + len <= stack_buf.len) {
            stack_buf[0] = kind;
            @memcpy(stack_buf[1 .. 1 + len], ptr[0..len]);
            writeFrame(self.stream, self.io, .stream, stack_buf[0 .. 1 + len]) catch {};
            return;
        }
        const heap = self.gpa.alloc(u8, 1 + len) catch return;
        defer self.gpa.free(heap);
        heap[0] = kind;
        @memcpy(heap[1..], ptr[0..len]);
        writeFrame(self.stream, self.io, .stream, heap) catch {};
    }

    fn onDisplayData(
        ctx_ptr: ?*anyopaque,
        mime_ptr: [*]const u8,
        mime_len: usize,
        data_ptr: [*]const u8,
        data_len: usize,
    ) callconv(.c) void {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return));
        const total = 4 + mime_len + data_len;
        const buf = self.gpa.alloc(u8, total) catch return;
        defer self.gpa.free(buf);
        std.mem.writeInt(u32, buf[0..4], @intCast(mime_len), .little);
        @memcpy(buf[4 .. 4 + mime_len], mime_ptr[0..mime_len]);
        @memcpy(buf[4 + mime_len ..], data_ptr[0..data_len]);
        writeFrame(self.stream, self.io, .display, buf) catch {};
    }

    fn onShowResult(ctx_ptr: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return));
        writeFrame(self.stream, self.io, .execute_result, ptr[0..len]) catch {};
    }

    fn onReportError(ctx_ptr: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return));
        self.reported_error.clearRetainingCapacity();
        self.reported_error.appendSlice(self.gpa, ptr[0..len]) catch {};
    }

    fn onGetSlot(
        ctx_ptr: ?*anyopaque,
        name_ptr: [*]const u8,
        name_len: usize,
        size: usize,
        alignment: usize,
        type_hash: u64,
        mode_raw: u8,
        status_out: *u8,
    ) callconv(.c) ?*anyopaque {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return null));
        const mode: kernel_rt.SlotMode = switch (mode_raw) {
            1 => .reset,
            2 => .get_existing,
            else => .get_or_create,
        };
        return self.slots.getOrCreateWithMode(name_ptr[0..name_len], size, alignment, type_hash, mode, status_out);
    }

    fn onReadInput(
        ctx_ptr: ?*anyopaque,
        prompt_ptr: [*]const u8,
        prompt_len: usize,
        password: u8,
        out_buf: [*]u8,
        out_cap: usize,
        out_len: *usize,
    ) callconv(.c) u8 {
        const self: *WorkerContext = @ptrCast(@alignCast(ctx_ptr orelse return @intFromEnum(kernel_rt.InputStatus.not_allowed)));
        const req_buf = self.gpa.alloc(u8, 1 + prompt_len) catch return @intFromEnum(kernel_rt.InputStatus.not_allowed);
        defer self.gpa.free(req_buf);
        req_buf[0] = password;
        if (prompt_len > 0) @memcpy(req_buf[1..], prompt_ptr[0..prompt_len]);

        writeFrame(self.stream, self.io, .input_request, req_buf) catch {
            return @intFromEnum(kernel_rt.InputStatus.interrupted);
        };

        var reply = readFrame(self.gpa, self.stream_reader, 1024 * 1024) catch {
            return @intFromEnum(kernel_rt.InputStatus.interrupted);
        };
        defer reply.deinit(self.gpa);

        if (reply.tag != .input_reply or reply.payload.len < 1) {
            return @intFromEnum(kernel_rt.InputStatus.not_allowed);
        }
        const status = reply.payload[0];
        if (status != @intFromEnum(kernel_rt.InputStatus.ok)) {
            return status;
        }
        const val = reply.payload[1..];
        if (val.len > out_cap) {
            out_len.* = val.len;
            return @intFromEnum(kernel_rt.InputStatus.buffer_too_small);
        }
        if (val.len > 0) @memcpy(out_buf[0..val.len], val);
        out_len.* = val.len;
        return @intFromEnum(kernel_rt.InputStatus.ok);
    }
};

const c_stdio = struct {
    extern "c" fn fflush(stream: ?*anyopaque) c_int;
};

fn flushStdioAndEmitFence(io: Io, fence: []const u8) void {
    if (builtin.link_libc) {
        _ = c_stdio.fflush(null);
    }
    if (fence.len > 0) {
        Io.File.stdout().writeStreamingAll(io, fence) catch {};
        Io.File.stderr().writeStreamingAll(io, fence) catch {};
    }
}

fn sendDoneFrame(
    gpa: std.mem.Allocator,
    stream: net.Stream,
    io: Io,
    status: DoneStatus,
    exit_code: i32,
    err_msg: []const u8,
) !void {
    const payload = try gpa.alloc(u8, 1 + 4 + err_msg.len);
    defer gpa.free(payload);
    payload[0] = @intFromEnum(status);
    std.mem.writeInt(i32, payload[1..5], exit_code, .little);
    if (err_msg.len > 0) {
        @memcpy(payload[5..], err_msg);
    }
    try writeFrame(stream, io, .done, payload);
}

/// Entry point when invoked as `zigkernel --worker <port> <token>`.
pub fn runWorkerMain(init: std.process.Init, port: u16, token: []const u8) !void {
    const io = init.io;
    const gpa = init.gpa;

    const addr = try net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    setTcpNoDelay(stream.socket.handle);

    try writeFrame(stream, io, .hello, token);

    var r_buf: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &r_buf);

    var ctx: WorkerContext = .{
        .gpa = gpa,
        .io = io,
        .stream = stream,
        .stream_reader = &stream_reader.interface,
        .slots = SlotStore.init(gpa),
    };
    defer {
        ctx.reported_error.deinit(gpa);
        ctx.slots.deinit();
    }

    // Never call dlclose during the worker's lifetime: keep all loaded handles alive.
    var loaded_libs: std.ArrayList(std.DynLib) = .empty;
    defer loaded_libs.deinit(gpa);
    var last_so_path: std.ArrayList(u8) = .empty;
    defer last_so_path.deinit(gpa);
    var last_zk_run: ?ZkRunFn = null;

    const posix_argc: usize = if (builtin.os.tag != .windows) init.minimal.args.vector.len else 0;
    const posix_argv: ?[*]const [*:0]const u8 = if (builtin.os.tag != .windows and init.minimal.args.vector.len > 0)
        init.minimal.args.vector.ptr
    else
        null;
    const posix_envp: ?[*:null]const ?[*:0]const u8 = if (builtin.os.tag != .windows)
        init.minimal.environ.block.slice.ptr
    else
        null;

    var host: kernel_rt.Host = .{
        .abi_version = kernel_rt.abi_version,
        .ctx = &ctx,
        .write_stream = WorkerContext.onWriteStream,
        .display_data = WorkerContext.onDisplayData,
        .show_result = WorkerContext.onShowResult,
        .report_error = WorkerContext.onReportError,
        .get_slot = WorkerContext.onGetSlot,
        .read_input = WorkerContext.onReadInput,
        .argc = posix_argc,
        .argv = posix_argv,
        .envp = posix_envp,
    };

    while (true) {
        var frame = readFrame(gpa, &stream_reader.interface, 16 * 1024 * 1024) catch break;
        defer frame.deinit(gpa);

        switch (frame.tag) {
            .shutdown => break,
            .clear_slots => {
                ctx.slots.clearAll();
                try sendDoneFrame(gpa, stream, io, .ok, 0, "");
            },
            .delete_slot => {
                _ = ctx.slots.delete(frame.payload);
                try sendDoneFrame(gpa, stream, io, .ok, 0, "");
            },
            .run => {
                if (frame.payload.len < 6) {
                    try sendDoneFrame(gpa, stream, io, .load_error, 1, "Malformed RUN command");
                    continue;
                }
                const f_len = std.mem.readInt(u16, frame.payload[0..2], .little);
                if (2 + f_len + 4 > frame.payload.len) {
                    try sendDoneFrame(gpa, stream, io, .load_error, 1, "Truncated RUN fence");
                    continue;
                }
                const fence = frame.payload[2 .. 2 + f_len];
                const path_off = 2 + f_len;
                const p_len = std.mem.readInt(u32, frame.payload[path_off..][0..4], .little);
                if (path_off + 4 + p_len > frame.payload.len) {
                    flushStdioAndEmitFence(io, fence);
                    try sendDoneFrame(gpa, stream, io, .load_error, 1, "Truncated RUN path");
                    continue;
                }
                const so_path = frame.payload[path_off + 4 .. path_off + 4 + p_len];

                ctx.reported_error.clearRetainingCapacity();

                const zk_run: ZkRunFn = if (last_zk_run != null and std.mem.eql(u8, last_so_path.items, so_path))
                    last_zk_run.?
                else blk: {
                    if (comptime builtin.os.tag == .windows) {
                        flushStdioAndEmitFence(io, fence);
                        try sendDoneFrame(gpa, stream, io, .load_error, 1, "Hot-reload worker requires POSIX dlopen; use stateless mode on Windows");
                        continue;
                    }
                    var lib = std.DynLib.open(so_path) catch |err| {
                        flushStdioAndEmitFence(io, fence);
                        const dl_err: []const u8 = if (builtin.link_libc and builtin.os.tag != .windows)
                            if (std.mem.span(std.c.dlerror())) |e| e else @errorName(err)
                        else
                            @errorName(err);
                        const msg = std.fmt.allocPrint(gpa, "dlopen('{s}') failed: {s}", .{ so_path, dl_err }) catch "dlopen failed";
                        defer if (msg.ptr != "dlopen failed".ptr) gpa.free(msg);
                        try sendDoneFrame(gpa, stream, io, .load_error, 1, msg);
                        continue;
                    };

                    // Retain handle for worker lifetime (never dlclose).
                    loaded_libs.append(gpa, lib) catch {
                        lib.close();
                        flushStdioAndEmitFence(io, fence);
                        try sendDoneFrame(gpa, stream, io, .load_error, 1, "OutOfMemory retaining DynLib");
                        continue;
                    };
                    const stored = &loaded_libs.items[loaded_libs.items.len - 1];

                    const sym = stored.lookup(ZkRunFn, "zk_run") orelse {
                        flushStdioAndEmitFence(io, fence);
                        try sendDoneFrame(gpa, stream, io, .load_error, 1, "Symbol 'zk_run' not found in session library");
                        continue;
                    };
                    last_so_path.clearRetainingCapacity();
                    last_so_path.appendSlice(gpa, so_path) catch {};
                    last_zk_run = sym;
                    break :blk sym;
                };

                const rc = zk_run(&host);
                flushStdioAndEmitFence(io, fence);

                if (rc == 0) {
                    try sendDoneFrame(gpa, stream, io, .ok, 0, "");
                } else if (ctx.reported_error.items.len > 0) {
                    try sendDoneFrame(gpa, stream, io, .zig_error, rc, ctx.reported_error.items);
                } else {
                    try sendDoneFrame(gpa, stream, io, .nonzero_exit, rc, "");
                }
            },
            else => {},
        }
    }
}

// ============================================================================
// Worker Supervisor (lives in parent `zigkernel`)
// ============================================================================

pub const WorkerOutcome = union(enum) {
    ok: struct {
        run_ns: i96,
    },
    err: wrapper.RemappedDiagnostics,
    interrupted,

    pub fn deinit(self: *WorkerOutcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok, .interrupted => {},
            .err => |*d| d.deinit(gpa),
        }
        self.* = .interrupted;
    }
};

const PipeSyncState = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,

    active: bool = false,
    fence: [fence_len]u8 = @splat(0),
    sink: ?StreamSink = null,
    header_lines: usize = 0,
    session_dir_path: []const u8 = "",
    cell_src_path: []const u8 = "",

    stdout_fence_seen: bool = false,
    stderr_fence_seen: bool = false,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    stderr_skip_internal: bool = false,

    stderr_tail: std.ArrayList(u8) = .empty,

    fn beginCell(
        self: *PipeSyncState,
        io: Io,
        fence: [fence_len]u8,
        sink: ?StreamSink,
        header_lines: usize,
        session_dir_path: []const u8,
        cell_src_path: []const u8,
    ) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.active = true;
        self.fence = fence;
        self.sink = sink;
        self.header_lines = header_lines;
        self.session_dir_path = session_dir_path;
        self.cell_src_path = cell_src_path;
        self.stdout_fence_seen = false;
        self.stderr_fence_seen = false;
        self.stderr_skip_internal = false;
        self.stderr_tail.clearRetainingCapacity();
    }

    fn waitDrained(self: *PipeSyncState, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while ((!self.stdout_fence_seen and !self.stdout_eof) or
            (!self.stderr_fence_seen and !self.stderr_eof))
        {
            self.cond.waitUncancelable(io, &self.mutex);
        }
    }

    fn endCell(self: *PipeSyncState, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.active = false;
        self.sink = null;
    }

    fn copyStderrTail(self: *PipeSyncState, gpa: std.mem.Allocator, io: Io) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return gpa.dupe(u8, self.stderr_tail.items);
    }
};

const ActiveWorker = struct {
    child: std.process.Child,
    stream: net.Stream,
    r_buf: []u8,
    reader: net.Stream.Reader,
    sync: PipeSyncState = .{},
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    pidfd: ?std.posix.fd_t = null,

    fn destroy(self: *ActiveWorker, gpa: std.mem.Allocator, io: Io, polite: bool) std.process.Child.Term {
        if (polite) {
            writeFrame(self.stream, io, .shutdown, &.{}) catch {};
        }
        self.stream.shutdown(io, .both) catch {};

        if (!polite) {
            killPid(self.child.id, self.pidfd);
        }

        if (self.stdout_thread) |t| {
            t.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |t| {
            t.join();
            self.stderr_thread = null;
        }

        const term = self.child.wait(io) catch blk: {
            self.child.kill(io);
            break :blk std.process.Child.Term{ .unknown = 1 };
        };

        if (builtin.os.tag == .linux) {
            if (self.pidfd) |fd| {
                _ = std.os.linux.close(fd);
                self.pidfd = null;
            }
        }
        self.stream.close(io);
        self.sync.stderr_tail.deinit(gpa);
        gpa.free(self.r_buf);
        gpa.destroy(self);
        return term;
    }
};

pub const WorkerSupervisor = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    worker_exe: [:0]u8,
    session_dir_path: []const u8,
    cell_src_path: []const u8,
    server: net.Server,
    port: u16,

    ctrl_mutex: Io.Mutex = .init,
    interrupted: std.atomic.Value(bool) = .init(false),
    active_pid: ?std.process.Child.Id = null,
    active_pidfd: ?std.posix.fd_t = null,

    worker: ?*ActiveWorker = null,
    restart_count: std.atomic.Value(u64) = .init(0),

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        environ_map: *const std.process.Environ.Map,
        worker_exe_override: ?[]const u8,
        session_dir_path: []const u8,
        cell_src_path: []const u8,
    ) !*WorkerSupervisor {
        const worker_exe: [:0]u8 = if (worker_exe_override) |p|
            try gpa.dupeSentinel(u8, p, 0)
        else
            try std.process.executablePathAlloc(io, gpa);
        errdefer gpa.free(worker_exe);

        const addr = try net.IpAddress.parse("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);
        const port = server.socket.address.getPort();

        const self = try gpa.create(WorkerSupervisor);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ_map = environ_map,
            .worker_exe = worker_exe,
            .session_dir_path = session_dir_path,
            .cell_src_path = cell_src_path,
            .server = server,
            .port = port,
        };
        return self;
    }

    pub fn deinit(self: *WorkerSupervisor) void {
        const gpa = self.gpa;
        const io = self.io;

        self.clearActivePid();
        if (self.worker) |w| {
            _ = w.destroy(gpa, io, true);
            self.worker = null;
        }
        self.server.deinit(io);
        gpa.free(self.worker_exe);
        gpa.destroy(self);
    }

    /// Immediately terminate the running worker process (called from `control` on `interrupt_request`).
    pub fn interrupt(self: *WorkerSupervisor) bool {
        self.ctrl_mutex.lockUncancelable(self.io);
        defer self.ctrl_mutex.unlock(self.io);
        self.interrupted.store(true, .release);
        if (self.active_pid) |pid| {
            killPid(pid, self.active_pidfd);
            return true;
        }
        return false;
    }

    pub fn clearInterrupt(self: *WorkerSupervisor) void {
        self.interrupted.store(false, .release);
    }

    pub fn workerRestarts(self: *const WorkerSupervisor) u64 {
        return self.restart_count.load(.acquire);
    }

    fn registerActivePid(self: *WorkerSupervisor, pid: ?std.process.Child.Id, pidfd: ?std.posix.fd_t) void {
        self.ctrl_mutex.lockUncancelable(self.io);
        defer self.ctrl_mutex.unlock(self.io);
        self.active_pid = pid;
        self.active_pidfd = pidfd;
        if (self.interrupted.load(.acquire)) {
            killPid(pid, pidfd);
        }
    }

    fn clearActivePid(self: *WorkerSupervisor) void {
        self.ctrl_mutex.lockUncancelable(self.io);
        defer self.ctrl_mutex.unlock(self.io);
        self.active_pid = null;
        self.active_pidfd = null;
    }

    /// Ensure a live worker child is running (automatically reaping & respawning if an idle worker died).
    pub fn ensureWorker(self: *WorkerSupervisor) !*ActiveWorker {
        if (self.worker) |w| {
            w.sync.mutex.lockUncancelable(self.io);
            const dead = w.sync.stdout_eof or w.sync.stderr_eof;
            w.sync.mutex.unlock(self.io);
            if (!dead) return w;

            self.clearActivePid();
            _ = w.destroy(self.gpa, self.io, false);
            self.worker = null;
            _ = self.restart_count.fetchAdd(1, .acq_rel);
        }
        const spawned = try self.spawnWorker();
        self.worker = spawned;
        return spawned;
    }

    fn spawnWorker(self: *WorkerSupervisor) !*ActiveWorker {
        var port_buf: [16]u8 = undefined;
        const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{self.port});
        const token = generateTokenHex(self.io);

        var child = try std.process.spawn(self.io, .{
            .argv = &.{ self.worker_exe, "--worker", port_str, &token },
            .cwd = .inherit,
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer child.kill(self.io);

        var pidfd: ?std.posix.fd_t = null;
        if (builtin.os.tag == .linux) {
            if (child.id) |pid| {
                const linux = std.os.linux;
                const rc = linux.syscall2(.pidfd_open, @as(u32, @bitCast(pid)), 0);
                if (linux.errno(rc) == .SUCCESS) {
                    pidfd = @intCast(rc);
                }
            }
        }
        errdefer if (builtin.os.tag == .linux) {
            if (pidfd) |fd| _ = std.os.linux.close(fd);
        };

        // Accept and authenticate the worker's loopback IPC connection.
        var accepted: ?net.Stream = null;
        errdefer if (accepted) |s| s.close(self.io);

        var attempts: usize = 0;
        while (attempts < 8) : (attempts += 1) {
            const stream = try self.server.accept(self.io);
            setTcpNoDelay(stream.socket.handle);

            var tmp_buf: [256]u8 = undefined;
            var tmp_r = stream.reader(self.io, &tmp_buf);
            var hello = readFrame(self.gpa, &tmp_r.interface, 256) catch {
                stream.close(self.io);
                continue;
            };
            defer hello.deinit(self.gpa);

            if (hello.tag == .hello and hello.payload.len == token.len and
                std.crypto.timing_safe.eql([32]u8, hello.payload[0..32].*, token))
            {
                accepted = stream;
                break;
            }
            stream.close(self.io);
        }

        const stream = accepted orelse return error.WorkerHandshakeFailed;

        const r_buf = try self.gpa.alloc(u8, 4096);
        errdefer self.gpa.free(r_buf);

        const w = try self.gpa.create(ActiveWorker);
        w.* = .{
            .child = child,
            .stream = stream,
            .r_buf = r_buf,
            .reader = stream.reader(self.io, r_buf),
            .pidfd = pidfd,
        };
        w.stdout_thread = try std.Thread.spawn(.{}, pipePumpThread, .{ self.gpa, self.io, child.stdout.?, &w.sync, false });
        w.stderr_thread = try std.Thread.spawn(.{}, pipePumpThread, .{ self.gpa, self.io, child.stderr.?, &w.sync, true });

        self.registerActivePid(child.id, pidfd);
        return w;
    }

    /// Clear all persistent worker slots in place without restarting the worker (`%reset`).
    pub fn clearSlots(self: *WorkerSupervisor) void {
        const w = self.worker orelse return;
        w.sync.mutex.lockUncancelable(self.io);
        const dead = w.sync.stdout_eof or w.sync.stderr_eof;
        w.sync.mutex.unlock(self.io);
        if (dead) return;

        writeFrame(w.stream, self.io, .clear_slots, &.{}) catch return;
        var reply = readFrame(self.gpa, &w.reader.interface, 4096) catch return;
        reply.deinit(self.gpa);
    }

    /// Delete a single named persistent worker slot in place (stale slot invalidation).
    pub fn deleteSlot(self: *WorkerSupervisor, name: []const u8) void {
        if (name.len == 0) return;
        const w = self.worker orelse return;
        w.sync.mutex.lockUncancelable(self.io);
        const dead = w.sync.stdout_eof or w.sync.stderr_eof;
        w.sync.mutex.unlock(self.io);
        if (dead) return;

        writeFrame(w.stream, self.io, .delete_slot, name) catch return;
        var reply = readFrame(self.gpa, &w.reader.interface, 4096) catch return;
        reply.deinit(self.gpa);
    }

    /// Execute `so_abs_path` in the persistent isolated worker, streaming live stdout/stderr/display/result.
    /// Automatically restarts the worker after any crash or kill so subsequent cells run cleanly.
    pub fn runSharedLibrary(
        self: *WorkerSupervisor,
        so_abs_path: []const u8,
        header_lines: usize,
        sink: ?StreamSink,
        display_sink: ?DisplaySink,
        result_sink: ?ResultSink,
        input_sink: ?InputSink,
    ) !WorkerOutcome {
        const w = self.ensureWorker() catch |err| {
            return .{ .err = try makeSimpleError(self.gpa, "WorkerError", "Failed to start worker process", err) };
        };

        const fence = generateFence(self.io);
        w.sync.beginCell(self.io, fence, sink, header_lines, self.session_dir_path, self.cell_src_path);
        defer if (self.worker) |live| live.sync.endCell(self.io);

        // Build RUN payload: [fence_len: u16][fence][path_len: u32][path]
        const payload = try self.gpa.alloc(u8, 2 + fence.len + 4 + so_abs_path.len);
        defer self.gpa.free(payload);
        std.mem.writeInt(u16, payload[0..2], @intCast(fence.len), .little);
        @memcpy(payload[2 .. 2 + fence.len], &fence);
        const path_off = 2 + fence.len;
        std.mem.writeInt(u32, payload[path_off..][0..4], @intCast(so_abs_path.len), .little);
        @memcpy(payload[path_off + 4 ..], so_abs_path);

        const t_run0 = Io.Clock.Timestamp.now(self.io, .awake);

        writeFrame(w.stream, self.io, .run, payload) catch {
            return self.handleWorkerCrash(w);
        };

        while (true) {
            var frame = readFrame(self.gpa, &w.reader.interface, 16 * 1024 * 1024) catch {
                return self.handleWorkerCrash(w);
            };
            defer frame.deinit(self.gpa);

            switch (frame.tag) {
                .stream => {
                    if (frame.payload.len >= 1) {
                        const name = if (frame.payload[0] == 0) "stdout" else "stderr";
                        if (sink) |s| s.emit(name, frame.payload[1..]);
                    }
                },
                .display => {
                    if (frame.payload.len >= 4) {
                        const mlen = std.mem.readInt(u32, frame.payload[0..4], .little);
                        if (4 + mlen <= frame.payload.len) {
                            const mime = frame.payload[4 .. 4 + mlen];
                            const data = frame.payload[4 + mlen ..];
                            if (display_sink) |ds| ds.emit(mime, data);
                        }
                    }
                },
                .execute_result => {
                    if (result_sink) |rs| rs.emit(frame.payload);
                },
                .input_request => {
                    const password = frame.payload.len >= 1 and frame.payload[0] != 0;
                    const prompt = if (frame.payload.len > 1) frame.payload[1..] else "";
                    if (input_sink) |isink| {
                        var resp = isink.request(prompt, password);
                        defer resp.deinit(self.gpa);
                        switch (resp) {
                            .ok => |val| {
                                const reply_buf = try self.gpa.alloc(u8, 1 + val.len);
                                defer self.gpa.free(reply_buf);
                                reply_buf[0] = @intFromEnum(kernel_rt.InputStatus.ok);
                                if (val.len > 0) @memcpy(reply_buf[1..], val);
                                writeFrame(w.stream, self.io, .input_reply, reply_buf) catch {
                                    return self.handleWorkerCrash(w);
                                };
                            },
                            .not_allowed => {
                                const r = [_]u8{@intFromEnum(kernel_rt.InputStatus.not_allowed)};
                                writeFrame(w.stream, self.io, .input_reply, &r) catch {
                                    return self.handleWorkerCrash(w);
                                };
                            },
                            .interrupted => {
                                const r = [_]u8{@intFromEnum(kernel_rt.InputStatus.interrupted)};
                                writeFrame(w.stream, self.io, .input_reply, &r) catch {
                                    return self.handleWorkerCrash(w);
                                };
                            },
                        }
                    } else {
                        const r = [_]u8{@intFromEnum(kernel_rt.InputStatus.not_allowed)};
                        writeFrame(w.stream, self.io, .input_reply, &r) catch {
                            return self.handleWorkerCrash(w);
                        };
                    }
                },
                .done => {
                    // Wait until both stdout and stderr pipe pumps observe this cell's fence!
                    w.sync.waitDrained(self.io);
                    const run_ns = t_run0.untilNow(self.io).raw.nanoseconds;

                    if (self.interrupted.load(.acquire)) {
                        return .interrupted;
                    }
                    if (frame.payload.len < 5) {
                        return .{ .ok = .{ .run_ns = run_ns } };
                    }
                    const status = DoneStatus.fromByte(frame.payload[0]) orelse .ok;
                    const exit_code = std.mem.readInt(i32, frame.payload[1..5], .little);
                    const msg = frame.payload[5..];

                    switch (status) {
                        .ok => return .{ .ok = .{ .run_ns = run_ns } },
                        .zig_error => {
                            const err_name = if (msg.len > 0) msg else "Error";
                            if (std.mem.eql(u8, err_name, "StaleVariable")) {
                                const diag = try makeErrorDiag(
                                    self.gpa,
                                    "StaleVariableError",
                                    "Stale variable: its type layout changed after a redefinition. Re-initialize it with 'var <name> = ...'.",
                                );
                                return .{ .err = diag };
                            }
                            if (std.mem.eql(u8, err_name, "MissingVariable")) {
                                const diag = try makeErrorDiag(
                                    self.gpa,
                                    "StaleVariableError",
                                    "Variable value was lost (e.g. after a worker crash or reset). Re-initialize it with 'var <name> = ...'.",
                                );
                                return .{ .err = diag };
                            }
                            const diag = try makeErrorDiag(self.gpa, "ZigError", err_name);
                            return .{ .err = diag };
                        },
                        .load_error => {
                            const err_msg = if (msg.len > 0) msg else "Failed to load cell shared library";
                            const diag = try makeErrorDiag(self.gpa, "LoadError", err_msg);
                            return .{ .err = diag };
                        },
                        .nonzero_exit => {
                            const ev = try std.fmt.allocPrint(self.gpa, "Cell exited with status {d}", .{exit_code});
                            defer self.gpa.free(ev);
                            const diag = try makeErrorDiag(self.gpa, "RuntimeError", ev);
                            return .{ .err = diag };
                        },
                    }
                },
                else => {},
            }
        }
    }

    fn handleWorkerCrash(self: *WorkerSupervisor, dead: *ActiveWorker) !WorkerOutcome {
        self.clearActivePid();
        self.worker = null;

        // Destroy joins both pipe pump threads (guaranteeing all panic bytes were streamed & captured)
        // and reaps the worker exit Term.
        const was_interrupted = self.interrupted.load(.acquire);
        const stderr_tail_before = dead.sync.copyStderrTail(self.gpa, self.io) catch try self.gpa.dupe(u8, "");
        defer self.gpa.free(stderr_tail_before);

        // Wait for pipe EOF & reap child first so we get 100% of panic stderr!
        dead.stream.shutdown(self.io, .both) catch {};
        if (dead.stdout_thread) |t| {
            t.join();
            dead.stdout_thread = null;
        }
        if (dead.stderr_thread) |t| {
            t.join();
            dead.stderr_thread = null;
        }
        const final_stderr = dead.sync.copyStderrTail(self.gpa, self.io) catch try self.gpa.dupe(u8, stderr_tail_before);
        defer self.gpa.free(final_stderr);

        const term = dead.destroy(self.gpa, self.io, false);

        // Immediately respawn a fresh warm worker so the next cell has zero cold-spawn penalty.
        self.interrupted.store(false, .release);
        _ = self.restart_count.fetchAdd(1, .acq_rel);
        if (self.spawnWorker()) |fresh| {
            self.worker = fresh;
        } else |_| {}

        if (was_interrupted) {
            return .interrupted;
        }

        return .{ .err = try buildCrashDiagnostics(self.gpa, term, final_stderr) };
    }
};

/// Scan stream chunks for the 28-byte per-cell fence token while streaming non-fence bytes live.
fn pipePumpThread(
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    sync: *PipeSyncState,
    is_stderr: bool,
) void {
    var read_buf: [4096]u8 = undefined;
    var pending: [64]u8 = undefined;
    var pending_len: usize = 0;

    while (true) {
        const n = file.readStreaming(io, &.{&read_buf}) catch break;
        if (n == 0) break;

        // Snapshot current cell state once per read.
        sync.mutex.lockUncancelable(io);
        const active = sync.active;
        const fence = sync.fence;
        const sink = sync.sink;
        const header_lines = sync.header_lines;
        const session_dir_path = sync.session_dir_path;
        const cell_src_path = sync.cell_src_path;
        sync.mutex.unlock(io);

        var combined_buf: [4096 + 64]u8 = undefined;
        if (pending_len > 0) {
            @memcpy(combined_buf[0..pending_len], pending[0..pending_len]);
        }
        @memcpy(combined_buf[pending_len .. pending_len + n], read_buf[0..n]);
        var data: []const u8 = combined_buf[0 .. pending_len + n];
        pending_len = 0;

        if (!active) {
            continue;
        }

        while (data.len > 0) {
            if (std.mem.indexOf(u8, data, &fence)) |idx| {
                if (idx > 0) {
                    emitChunk(gpa, io, sync, is_stderr, sink, data[0..idx], session_dir_path, cell_src_path, header_lines);
                }
                sync.mutex.lockUncancelable(io);
                if (is_stderr) {
                    sync.stderr_fence_seen = true;
                } else {
                    sync.stdout_fence_seen = true;
                }
                sync.cond.broadcast(io);
                sync.mutex.unlock(io);
                data = data[idx + fence.len ..];
                continue;
            }

            // Check if the tail of `data` is a partial prefix of `fence`.
            const hold = trailingPrefixLen(data, &fence);
            const emit_len = data.len - hold;
            if (emit_len > 0) {
                emitChunk(gpa, io, sync, is_stderr, sink, data[0..emit_len], session_dir_path, cell_src_path, header_lines);
            }
            if (hold > 0) {
                @memcpy(pending[0..hold], data[emit_len..]);
                pending_len = hold;
            }
            break;
        }
    }

    // Pipe EOF: flush any trailing held bytes and wake supervisor!
    sync.mutex.lockUncancelable(io);
    const active = sync.active;
    const sink = sync.sink;
    const header_lines = sync.header_lines;
    const session_dir_path = sync.session_dir_path;
    const cell_src_path = sync.cell_src_path;
    sync.mutex.unlock(io);

    if (active and pending_len > 0) {
        emitChunk(gpa, io, sync, is_stderr, sink, pending[0..pending_len], session_dir_path, cell_src_path, header_lines);
    }

    sync.mutex.lockUncancelable(io);
    if (is_stderr) {
        sync.stderr_eof = true;
    } else {
        sync.stdout_eof = true;
    }
    sync.cond.broadcast(io);
    sync.mutex.unlock(io);
}

fn trailingPrefixLen(data: []const u8, needle: []const u8) usize {
    const max_check = @min(data.len, needle.len - 1);
    var k: usize = max_check;
    while (k > 0) : (k -= 1) {
        if (std.mem.eql(u8, data[data.len - k ..], needle[0..k])) {
            return k;
        }
    }
    return 0;
}

fn emitChunk(
    gpa: std.mem.Allocator,
    io: Io,
    sync: *PipeSyncState,
    is_stderr: bool,
    sink: ?StreamSink,
    chunk: []const u8,
    session_dir_path: []const u8,
    cell_src_path: []const u8,
    header_lines: usize,
) void {
    if (!is_stderr) {
        if (sink) |s| s.emit("stdout", chunk);
        return;
    }

    sync.mutex.lockUncancelable(io);
    var skip_internal = sync.stderr_skip_internal;
    sync.mutex.unlock(io);

    const needs_remap = skip_internal or
        (session_dir_path.len > 0 and std.mem.indexOf(u8, chunk, session_dir_path) != null) or
        (header_lines > 0 and std.mem.indexOf(u8, chunk, "cell.zig:") != null) or
        std.mem.indexOf(u8, chunk, "Unwind error at address") != null or
        isInternalTraceFrame(chunk);

    if (needs_remap) {
        if (remapChunk(gpa, chunk, session_dir_path, cell_src_path, header_lines, &skip_internal)) |mapped| {
            defer gpa.free(mapped);
            sync.mutex.lockUncancelable(io);
            sync.stderr_skip_internal = skip_internal;
            appendRollingTail(gpa, &sync.stderr_tail, mapped, 16 * 1024);
            sync.mutex.unlock(io);
            if (mapped.len > 0) {
                if (sink) |s| s.emit("stderr", mapped);
            }
            return;
        } else |_| {}
    }

    if (sink) |s| s.emit("stderr", chunk);
    sync.mutex.lockUncancelable(io);
    appendRollingTail(gpa, &sync.stderr_tail, chunk, 16 * 1024);
    sync.mutex.unlock(io);
}

fn isInternalTraceFrame(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "session.zig:") != null or
        std.mem.indexOf(u8, line, "in invokeEntry") != null or
        std.mem.indexOf(u8, line, "in zk_run") != null or
        std.mem.indexOf(u8, line, "in runWorkerMain") != null or
        std.mem.indexOf(u8, line, "zigkernel/src/worker.zig:") != null or
        std.mem.indexOf(u8, line, "zigkernel/src/main.zig:") != null or
        std.mem.indexOf(u8, line, "/std/start.zig:") != null or
        std.mem.indexOf(u8, line, "libc.so.") != null or
        std.mem.indexOf(u8, line, "in _start (") != null;
}

fn remapChunk(
    gpa: std.mem.Allocator,
    chunk: []const u8,
    session_dir_path: []const u8,
    cell_src_path: []const u8,
    header_lines: usize,
    skip_internal_tail: *bool,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const dir_prefix = if (session_dir_path.len > 0)
        try std.fmt.allocPrint(gpa, "{s}/", .{session_dir_path})
    else
        null;
    defer if (dir_prefix) |dp| gpa.free(dp);

    const ends_with_nl = chunk.len > 0 and chunk[chunk.len - 1] == '\n';
    var wrote_any = false;

    var it = std.mem.splitScalar(u8, chunk, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "Unwind error at address ")) {
            continue;
        }
        if (isInternalTraceFrame(line)) {
            skip_internal_tail.* = true;
            continue;
        }
        if (skip_internal_tail.*) {
            if (std.mem.indexOf(u8, line, "cell.zig:") != null or
                std.mem.indexOf(u8, line, "prelude.zig:") != null or
                std.mem.startsWith(u8, line, "error: ") or
                std.mem.indexOf(u8, line, "panic: ") != null)
            {
                skip_internal_tail.* = false;
            } else {
                continue;
            }
        }

        if (wrote_any) try out.writer.writeByte('\n');
        wrote_any = true;

        const mapped = try wrapper.remapLine(gpa, line, cell_src_path, header_lines);
        defer gpa.free(mapped);
        if (dir_prefix) |dp| {
            const rel_prefix = try std.fmt.allocPrint(gpa, "{s}release/", .{dp});
            defer gpa.free(rel_prefix);
            var pos: usize = 0;
            while (pos < mapped.len) {
                const rel_idx = std.mem.indexOfPos(u8, mapped, pos, rel_prefix);
                const dir_idx = std.mem.indexOfPos(u8, mapped, pos, dp);
                if (rel_idx != null and (dir_idx == null or rel_idx.? <= dir_idx.?)) {
                    try out.writer.writeAll(mapped[pos..rel_idx.?]);
                    pos = rel_idx.? + rel_prefix.len;
                } else if (dir_idx) |idx| {
                    try out.writer.writeAll(mapped[pos..idx]);
                    pos = idx + dp.len;
                } else {
                    try out.writer.writeAll(mapped[pos..]);
                    break;
                }
            }
        } else {
            try out.writer.writeAll(mapped);
        }
    }
    if (wrote_any and ends_with_nl) {
        const cur = out.written();
        if (cur.len == 0 or cur[cur.len - 1] != '\n') {
            try out.writer.writeByte('\n');
        }
    }
    return out.toOwnedSlice();
}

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

fn killPid(maybe_pid: ?std.process.Child.Id, pidfd: ?std.posix.fd_t) void {
    const pid = maybe_pid orelse return;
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

fn makeErrorDiag(gpa: std.mem.Allocator, ename_lit: []const u8, evalue_lit: []const u8) !wrapper.RemappedDiagnostics {
    const ename = try gpa.dupe(u8, ename_lit);
    errdefer gpa.free(ename);
    const evalue = try gpa.dupe(u8, evalue_lit);
    errdefer gpa.free(evalue);
    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });
    return .{ .ename = ename, .evalue = evalue, .traceback = tb };
}

fn makeSimpleError(gpa: std.mem.Allocator, ename_lit: []const u8, prefix: []const u8, err: anyerror) !wrapper.RemappedDiagnostics {
    const msg = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ prefix, @errorName(err) });
    defer gpa.free(msg);
    return makeErrorDiag(gpa, ename_lit, msg);
}

fn buildCrashDiagnostics(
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
        .exited => |code| try std.fmt.allocPrint(gpa, "Worker exited with status {d}", .{code}),
        .signal => |sig| blk: {
            ename_lit = "Signal";
            break :blk try std.fmt.allocPrint(gpa, "Worker terminated by signal {t}", .{sig});
        },
        .stopped => |sig| try std.fmt.allocPrint(gpa, "Worker stopped by signal {t}", .{sig}),
        .unknown => |v| try std.fmt.allocPrint(gpa, "Worker terminated abnormally ({d})", .{v}),
    };
    defer gpa.free(evalue);

    return makeErrorDiag(gpa, ename_lit, evalue);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "SlotStore allocates aligned slots, preserves values, and rejects type mismatches" {
    const gpa = std.testing.allocator;
    var store = SlotStore.init(gpa);
    defer store.deinit();

    var created: u8 = 0;
    const h_i64 = kernel_rt.typeHash(i64);
    const p1_raw = store.getOrCreate("count", @sizeOf(i64), @alignOf(i64), h_i64, &created).?;
    try std.testing.expectEqual(@as(u8, 1), created);
    const p1: *i64 = @ptrCast(@alignCast(p1_raw));
    try std.testing.expectEqual(@as(i64, 0), p1.*);
    p1.* = 12345;

    const p2_raw = store.getOrCreate("count", @sizeOf(i64), @alignOf(i64), h_i64, &created).?;
    try std.testing.expectEqual(@as(u8, 0), created);
    const p2: *i64 = @ptrCast(@alignCast(p2_raw));
    try std.testing.expectEqual(@as(i64, 12345), p2.*);

    // Mismatched type hash returns null
    const bad = store.getOrCreate("count", @sizeOf(f64), @alignOf(f64), kernel_rt.typeHash(f64), &created);
    try std.testing.expect(bad == null);
}

test "trailingPrefixLen detects partial fence prefixes across chunk boundaries" {
    const needle = "\x00\x1fZKFENCE!0123456789abcdef\x1f\x00";
    try std.testing.expectEqual(@as(usize, 0), trailingPrefixLen("hello world\n", needle));
    try std.testing.expectEqual(@as(usize, 1), trailingPrefixLen("hello\x00", needle));
    try std.testing.expectEqual(@as(usize, 5), trailingPrefixLen("hello\x00\x1fZKF", needle));
    try std.testing.expectEqual(@as(usize, 0), trailingPrefixLen("hello\x00X", needle));
}
