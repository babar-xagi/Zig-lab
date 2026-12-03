//! Pure-Zig ZMTP 3.1 / 3.0 (NULL mechanism) transport for Jupyter ZeroMQ sockets.
//!
//! Implements the exact wire framing, greeting, READY handshake, PING/PONG keepalive,
//! and ROUTER / PUB / REP socket semantics required by JupyterLab and `jupyter_client`
//! (with zero external C dependencies). Also includes DEALER / SUB / REQ test clients
//! for self-contained wire-level integration tests.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;

pub const greeting_len: usize = 64;
pub const default_max_frame_bytes: usize = 64 * 1024 * 1024;
pub const default_queue_capacity: usize = 256;

const FLAG_MORE: u8 = 0x01;
const FLAG_LONG: u8 = 0x02;
const FLAG_COMMAND: u8 = 0x04;

pub const SocketType = enum {
    router,
    dealer,
    @"pub",
    xpub,
    sub,
    rep,
    req,

    pub fn wireName(self: SocketType) []const u8 {
        return switch (self) {
            .router => "ROUTER",
            .dealer => "DEALER",
            .@"pub" => "PUB",
            .xpub => "XPUB",
            .sub => "SUB",
            .rep => "REP",
            .req => "REQ",
        };
    }
};

pub const MultipartMessage = struct {
    frames: [][]u8,

    pub fn deinit(self: *MultipartMessage, gpa: std.mem.Allocator) void {
        for (self.frames) |frame| {
            gpa.free(frame);
        }
        gpa.free(self.frames);
        self.frames = &.{};
    }
};

const WireFrame = struct {
    is_command: bool,
    has_more: bool,
    data: []u8,

    fn deinit(self: *WireFrame, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
        self.data = &.{};
    }
};

pub const HandshakeInfo = struct {
    peer_socket_type: ?[]u8 = null,
    peer_identity: ?[]u8 = null,

    pub fn deinit(self: *HandshakeInfo, gpa: std.mem.Allocator) void {
        if (self.peer_socket_type) |s| gpa.free(s);
        if (self.peer_identity) |id| gpa.free(id);
        self.* = .{};
    }
};

/// Build a canonical 64-byte ZMTP 3.1 NULL greeting.
pub fn buildGreeting() [greeting_len]u8 {
    var g: [greeting_len]u8 = @splat(0);
    g[0] = 0xFF;
    g[9] = 0x7F;
    g[10] = 3; // ZMTP major version 3
    g[11] = 1; // ZMTP minor version 1 (compatible with 3.0 and 3.1 peers)
    @memcpy(g[12..16], "NULL");
    // g[32] = 0 (as-server MUST be 0 for NULL mechanism per RFC 23/37)
    return g;
}

/// Validate an incoming 64-byte ZMTP 3.x NULL greeting.
pub fn validateGreeting(g: *const [greeting_len]u8) !void {
    if (g[0] != 0xFF or g[9] != 0x7F) return error.InvalidZmtpSignature;
    if (g[10] < 3) return error.UnsupportedZmtpVersion;
    if (!std.mem.eql(u8, g[12..17], "NULL\x00")) return error.UnsupportedSecurityMechanism;
}

pub fn setTcpNoDelay(fd: net.Socket.Handle) void {
    if (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .freebsd) {
        const one: c_int = 1;
        std.posix.setsockopt(
            fd,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&one),
        ) catch {};
    }
}

fn shutdownSocketHandle(io: Io, handle: net.Socket.Handle) void {
    const stream: net.Stream = .{ .socket = .{
        .handle = handle,
        .address = .{ .ip4 = .loopback(0) },
    } };
    stream.shutdown(io, .both) catch {};
}

fn writeRawAll(stream: net.Stream, io: Io, bytes: []const u8) !void {
    var w_buf: [256]u8 = undefined;
    var w = stream.writer(io, &w_buf);
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

fn wireFrameSize(payload_len: usize) usize {
    return (if (payload_len <= 255) @as(usize, 2) else @as(usize, 9)) + payload_len;
}

fn appendWireFrame(dst: []u8, pos: *usize, is_command: bool, has_more: bool, payload: []const u8) void {
    var flags: u8 = 0;
    if (has_more) flags |= FLAG_MORE;
    if (is_command) flags |= FLAG_COMMAND;

    if (payload.len <= 255) {
        dst[pos.*] = flags;
        dst[pos.* + 1] = @intCast(payload.len);
        pos.* += 2;
    } else {
        dst[pos.*] = flags | FLAG_LONG;
        std.mem.writeInt(u64, dst[pos.* + 1 ..][0..8], payload.len, .big);
        pos.* += 9;
    }
    if (payload.len > 0) {
        @memcpy(dst[pos.*..][0..payload.len], payload);
        pos.* += payload.len;
    }
}

/// Encode a multipart ZMTP message into a single contiguous buffer for single-syscall transmission.
pub fn encodeMultipartAlloc(gpa: std.mem.Allocator, frames: []const []const u8) ![]u8 {
    var total_len: usize = 0;
    for (frames) |f| total_len += wireFrameSize(f.len);
    const buf = try gpa.alloc(u8, total_len);
    var pos: usize = 0;
    for (frames, 0..) |f, idx| {
        appendWireFrame(buf, &pos, false, idx + 1 < frames.len, f);
    }
    std.debug.assert(pos == total_len);
    return buf;
}

/// Send a multipart message using a 4 KiB stack fast path to avoid heap allocation on small frames.
pub fn sendMultipartStream(stream: net.Stream, io: Io, gpa: std.mem.Allocator, frames: []const []const u8) !void {
    if (frames.len == 0) return;
    var total_len: usize = 0;
    for (frames) |f| total_len += wireFrameSize(f.len);

    if (total_len <= 4096) {
        var stack_buf: [4096]u8 = undefined;
        var pos: usize = 0;
        for (frames, 0..) |f, idx| {
            appendWireFrame(&stack_buf, &pos, false, idx + 1 < frames.len, f);
        }
        try writeRawAll(stream, io, stack_buf[0..pos]);
    } else {
        const heap_buf = try encodeMultipartAlloc(gpa, frames);
        defer gpa.free(heap_buf);
        try writeRawAll(stream, io, heap_buf);
    }
}

fn sendCommandStream(stream: net.Stream, io: Io, cmd_name: []const u8, body: []const u8) !void {
    std.debug.assert(cmd_name.len <= 255);
    const payload_len = 1 + cmd_name.len + body.len;
    var stack_buf: [512]u8 = undefined;
    if (wireFrameSize(payload_len) <= stack_buf.len) {
        var pos: usize = 0;
        var flags: u8 = FLAG_COMMAND;
        if (payload_len <= 255) {
            stack_buf[0] = flags;
            stack_buf[1] = @intCast(payload_len);
            pos = 2;
        } else {
            flags |= FLAG_LONG;
            stack_buf[0] = flags;
            std.mem.writeInt(u64, stack_buf[1..9], payload_len, .big);
            pos = 9;
        }
        stack_buf[pos] = @intCast(cmd_name.len);
        pos += 1;
        @memcpy(stack_buf[pos..][0..cmd_name.len], cmd_name);
        pos += cmd_name.len;
        if (body.len > 0) {
            @memcpy(stack_buf[pos..][0..body.len], body);
            pos += body.len;
        }
        try writeRawAll(stream, io, stack_buf[0..pos]);
        return;
    }

    // Large command fallback (rare)
    var header_buf: [266]u8 = undefined;
    var pos: usize = 0;
    header_buf[0] = FLAG_COMMAND | FLAG_LONG;
    std.mem.writeInt(u64, header_buf[1..9], payload_len, .big);
    pos = 9;
    header_buf[pos] = @intCast(cmd_name.len);
    pos += 1;
    @memcpy(header_buf[pos..][0..cmd_name.len], cmd_name);
    pos += cmd_name.len;

    var w_buf: [512]u8 = undefined;
    var w = stream.writer(io, &w_buf);
    try w.interface.writeAll(header_buf[0..pos]);
    try w.interface.writeAll(body);
    try w.interface.flush();
}

fn readWireFrame(gpa: std.mem.Allocator, r: *Io.Reader, max_frame_bytes: usize) !WireFrame {
    const flags = try r.takeByte();
    const payload_len: u64 = if ((flags & FLAG_LONG) != 0)
        try r.takeInt(u64, .big)
    else
        try r.takeByte();

    if (payload_len > max_frame_bytes) return error.FrameTooLarge;
    const len_usize: usize = @intCast(payload_len);
    const data = try r.readAllocAll(gpa, len_usize);
    return .{
        .is_command = (flags & FLAG_COMMAND) != 0,
        .has_more = (flags & FLAG_MORE) != 0,
        .data = data,
    };
}

fn writeReadyCommand(stream: net.Stream, io: Io, socket_type: SocketType, identity: ?[]const u8) !void {
    var prop_buf: [384]u8 = undefined;
    var pos: usize = 0;

    // Property: Socket-Type
    const st_key = "Socket-Type";
    const st_val = socket_type.wireName();
    prop_buf[pos] = @intCast(st_key.len);
    pos += 1;
    @memcpy(prop_buf[pos..][0..st_key.len], st_key);
    pos += st_key.len;
    std.mem.writeInt(u32, prop_buf[pos..][0..4], @intCast(st_val.len), .big);
    pos += 4;
    @memcpy(prop_buf[pos..][0..st_val.len], st_val);
    pos += st_val.len;

    // Optional Property: Identity
    if (identity) |id| {
        if (id.len > 0 and pos + 1 + "Identity".len + 4 + id.len <= prop_buf.len) {
            const id_key = "Identity";
            prop_buf[pos] = @intCast(id_key.len);
            pos += 1;
            @memcpy(prop_buf[pos..][0..id_key.len], id_key);
            pos += id_key.len;
            std.mem.writeInt(u32, prop_buf[pos..][0..4], @intCast(id.len), .big);
            pos += 4;
            @memcpy(prop_buf[pos..][0..id.len], id);
            pos += id.len;
        }
    }

    try sendCommandStream(stream, io, "READY", prop_buf[0..pos]);
}

fn parseReadyCommand(gpa: std.mem.Allocator, data: []const u8) !HandshakeInfo {
    if (data.len < 1) return error.InvalidReadyCommand;
    const cmd_len = data[0];
    if (1 + cmd_len > data.len) return error.InvalidReadyCommand;
    const cmd_name = data[1..][0..cmd_len];
    if (!std.mem.eql(u8, cmd_name, "READY")) return error.ExpectedReadyCommand;

    var info: HandshakeInfo = .{};
    errdefer info.deinit(gpa);

    var pos: usize = 1 + cmd_len;
    while (pos < data.len) {
        const key_len = data[pos];
        pos += 1;
        if (pos + key_len + 4 > data.len) return error.InvalidReadyProperty;
        const key = data[pos..][0..key_len];
        pos += key_len;
        const val_len = std.mem.readInt(u32, data[pos..][0..4], .big);
        pos += 4;
        if (pos + val_len > data.len) return error.InvalidReadyProperty;
        const val = data[pos..][0..val_len];
        pos += val_len;

        if (std.ascii.eqlIgnoreCase(key, "Socket-Type")) {
            if (info.peer_socket_type) |old| gpa.free(old);
            info.peer_socket_type = try gpa.dupe(u8, val);
        } else if (std.ascii.eqlIgnoreCase(key, "Identity")) {
            if (val.len > 0) {
                if (info.peer_identity) |old| gpa.free(old);
                info.peer_identity = try gpa.dupe(u8, val);
            }
        }
    }

    return info;
}

/// Perform full ZMTP 3.1 NULL greeting + READY handshake over a connected TCP stream.
pub fn performHandshake(
    gpa: std.mem.Allocator,
    stream: net.Stream,
    io: Io,
    reader: *Io.Reader,
    local_type: SocketType,
    local_identity: ?[]const u8,
) !HandshakeInfo {
    // 1. Send our 64-byte greeting immediately (avoids deadlock with peers awaiting signature)
    const our_greeting = buildGreeting();
    try writeRawAll(stream, io, &our_greeting);

    // 2. Read and validate peer's 64-byte greeting
    var peer_greeting: [greeting_len]u8 = undefined;
    try reader.readSliceAll(&peer_greeting);
    try validateGreeting(&peer_greeting);

    // 3. Send READY command
    try writeReadyCommand(stream, io, local_type, local_identity);

    // 4. Receive READY command
    var ready_frame = try readWireFrame(gpa, reader, 64 * 1024);
    defer ready_frame.deinit(gpa);
    if (!ready_frame.is_command) return error.ExpectedReadyCommand;

    return try parseReadyCommand(gpa, ready_frame.data);
}

fn handlePingIfApplicable(
    stream: net.Stream,
    io: Io,
    write_mutex: ?*Io.Mutex,
    cmd_data: []const u8,
) !bool {
    if (cmd_data.len < 1) return false;
    const name_len = cmd_data[0];
    if (1 + name_len > cmd_data.len) return false;
    const name = cmd_data[1..][0..name_len];
    if (std.mem.eql(u8, name, "PING")) {
        const rest = cmd_data[1 + name_len ..];
        const ctx = if (rest.len >= 2) rest[2..] else rest;
        if (write_mutex) |m| {
            m.lockUncancelable(io);
            defer m.unlock(io);
            try sendCommandStream(stream, io, "PONG", ctx);
        } else {
            try sendCommandStream(stream, io, "PONG", ctx);
        }
        return true;
    }
    if (std.mem.eql(u8, name, "PONG")) {
        return true;
    }
    return false;
}

/// Read one complete multipart data message, transparently replying to PING commands.
fn readMultipartMessage(
    gpa: std.mem.Allocator,
    stream: net.Stream,
    io: Io,
    reader: *Io.Reader,
    write_mutex: ?*Io.Mutex,
    prepend_frame: ?[]const u8,
) !MultipartMessage {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |f| gpa.free(f);
        list.deinit(gpa);
    }

    if (prepend_frame) |pf| {
        try list.append(gpa, try gpa.dupe(u8, pf));
    }

    while (true) {
        var frame = try readWireFrame(gpa, reader, default_max_frame_bytes);
        if (frame.is_command) {
            defer frame.deinit(gpa);
            _ = try handlePingIfApplicable(stream, io, write_mutex, frame.data);
            continue;
        }

        const more = frame.has_more;
        list.append(gpa, frame.data) catch |err| {
            frame.deinit(gpa);
            return err;
        };
        if (!more) break;
    }

    return .{ .frames = try list.toOwnedSlice(gpa) };
}

// ============================================================================
// REP Socket (Jupyter Heartbeat Echo)
// ============================================================================

pub const RepSocket = struct {
    gpa: std.mem.Allocator,
    io: Io,
    server: net.Server,
    stopping: std.atomic.Value(bool),
    accept_thread: ?std.Thread,
    peers_mutex: Io.Mutex,
    peers: std.ArrayList(*RepPeer),

    const RepPeer = struct {
        parent: *RepSocket,
        stream: net.Stream,
        thread: ?std.Thread = null,
        finished: std.atomic.Value(bool) = .init(false),
    };

    pub fn bind(gpa: std.mem.Allocator, io: Io, ip: []const u8, port: u16) !*RepSocket {
        const addr = try net.IpAddress.parse(ip, port);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);

        const self = try gpa.create(RepSocket);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .server = server,
            .stopping = .init(false),
            .accept_thread = null,
            .peers_mutex = .init,
            .peers = .empty,
        };
        errdefer gpa.destroy(self);

        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    pub fn boundPort(self: *const RepSocket) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn deinit(self: *RepSocket) void {
        const gpa = self.gpa;
        self.stopping.store(true, .release);
        shutdownSocketHandle(self.io, self.server.socket.handle);

        self.peers_mutex.lockUncancelable(self.io);
        for (self.peers.items) |peer| {
            peer.stream.shutdown(self.io, .both) catch {};
        }
        self.peers_mutex.unlock(self.io);

        if (self.accept_thread) |t| t.join();

        for (self.peers.items) |peer| {
            if (peer.thread) |pt| pt.join();
            peer.stream.close(self.io);
            gpa.destroy(peer);
        }
        self.peers.deinit(gpa);
        self.server.deinit(self.io);
        gpa.destroy(self);
    }

    fn reapFinishedPeers(self: *RepSocket) void {
        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);

        var i: usize = 0;
        while (i < self.peers.items.len) {
            const peer = self.peers.items[i];
            if (peer.finished.load(.acquire)) {
                _ = self.peers.swapRemove(i);
                if (peer.thread) |pt| pt.join();
                peer.stream.close(self.io);
                self.gpa.destroy(peer);
            } else {
                i += 1;
            }
        }
    }

    fn acceptLoop(self: *RepSocket) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            setTcpNoDelay(stream.socket.handle);
            self.reapFinishedPeers();

            const peer = self.gpa.create(RepPeer) catch {
                stream.close(self.io);
                continue;
            };
            peer.* = .{ .parent = self, .stream = stream };

            self.peers_mutex.lockUncancelable(self.io);
            self.peers.append(self.gpa, peer) catch {
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            peer.thread = std.Thread.spawn(.{}, peerLoop, .{peer}) catch {
                _ = self.peers.pop();
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            self.peers_mutex.unlock(self.io);
        }
    }

    fn peerLoop(peer: *RepPeer) void {
        defer peer.finished.store(true, .release);
        const self = peer.parent;

        var r_buf: [4096]u8 = undefined;
        var stream_reader = peer.stream.reader(self.io, &r_buf);

        var hs = performHandshake(self.gpa, peer.stream, self.io, &stream_reader.interface, .rep, null) catch return;
        hs.deinit(self.gpa);

        while (!self.stopping.load(.acquire)) {
            var msg = readMultipartMessage(
                self.gpa,
                peer.stream,
                self.io,
                &stream_reader.interface,
                null,
                null,
            ) catch break;
            defer msg.deinit(self.gpa);

            // Echo the exact multipart sequence (e.g. ["", payload] for REQ) back to the peer.
            sendMultipartStream(peer.stream, self.io, self.gpa, msg.frames) catch break;
        }
    }
};

// ============================================================================
// PUB / XPUB Socket (Jupyter IOPub Broadcast)
// ============================================================================

pub const PubSocket = struct {
    gpa: std.mem.Allocator,
    io: Io,
    server: net.Server,
    stopping: std.atomic.Value(bool),
    accept_thread: ?std.Thread,
    peers_mutex: Io.Mutex,
    peers: std.ArrayList(*SubPeer),

    const SubPeer = struct {
        parent: *PubSocket,
        stream: net.Stream,
        write_mutex: Io.Mutex = .init,
        sub_mutex: Io.Mutex = .init,
        subscriptions: std.ArrayList([]u8) = .empty,
        closed: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn addSubscription(self: *SubPeer, gpa: std.mem.Allocator, io: Io, topic: []const u8) !void {
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            for (self.subscriptions.items) |existing| {
                if (std.mem.eql(u8, existing, topic)) return;
            }
            try self.subscriptions.append(gpa, try gpa.dupe(u8, topic));
        }

        fn removeSubscription(self: *SubPeer, gpa: std.mem.Allocator, io: Io, topic: []const u8) void {
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            for (self.subscriptions.items, 0..) |existing, idx| {
                if (std.mem.eql(u8, existing, topic)) {
                    gpa.free(existing);
                    _ = self.subscriptions.swapRemove(idx);
                    return;
                }
            }
        }

        fn matchesTopic(self: *SubPeer, io: Io, first_frame: []const u8) bool {
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            for (self.subscriptions.items) |prefix| {
                if (std.mem.startsWith(u8, first_frame, prefix)) return true;
            }
            return false;
        }

        fn deinitSubscriptions(self: *SubPeer, gpa: std.mem.Allocator) void {
            for (self.subscriptions.items) |s| gpa.free(s);
            self.subscriptions.deinit(gpa);
        }
    };

    pub fn bind(gpa: std.mem.Allocator, io: Io, ip: []const u8, port: u16) !*PubSocket {
        const addr = try net.IpAddress.parse(ip, port);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);

        const self = try gpa.create(PubSocket);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .server = server,
            .stopping = .init(false),
            .accept_thread = null,
            .peers_mutex = .init,
            .peers = .empty,
        };
        errdefer gpa.destroy(self);

        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    pub fn boundPort(self: *const PubSocket) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn activeSubscriptionCount(self: *PubSocket) usize {
        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);
        var count: usize = 0;
        for (self.peers.items) |peer| {
            if (peer.closed.load(.acquire)) continue;
            peer.sub_mutex.lockUncancelable(self.io);
            if (peer.subscriptions.items.len > 0) count += 1;
            peer.sub_mutex.unlock(self.io);
        }
        return count;
    }

    /// Encode the multipart payload ONCE (zero-alloc <= 4 KiB) and broadcast to matching subscribers.
    pub fn publish(self: *PubSocket, frames: []const []const u8) !void {
        if (frames.len == 0) return;
        const first_frame = frames[0];

        var total_len: usize = 0;
        for (frames) |f| total_len += wireFrameSize(f.len);

        var stack_buf: [4096]u8 = undefined;
        var heap_buf: ?[]u8 = null;
        defer if (heap_buf) |hb| self.gpa.free(hb);

        const encoded: []const u8 = if (total_len <= stack_buf.len) blk: {
            var pos: usize = 0;
            for (frames, 0..) |f, idx| {
                appendWireFrame(&stack_buf, &pos, false, idx + 1 < frames.len, f);
            }
            break :blk stack_buf[0..pos];
        } else blk: {
            const hb = try encodeMultipartAlloc(self.gpa, frames);
            heap_buf = hb;
            break :blk hb;
        };

        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);

        for (self.peers.items) |peer| {
            if (peer.closed.load(.acquire)) continue;
            if (!peer.matchesTopic(self.io, first_frame)) continue;

            peer.write_mutex.lockUncancelable(self.io);
            defer peer.write_mutex.unlock(self.io);
            writeRawAll(peer.stream, self.io, encoded) catch {
                peer.closed.store(true, .release);
                peer.stream.shutdown(self.io, .both) catch {};
            };
        }
    }

    pub fn deinit(self: *PubSocket) void {
        const gpa = self.gpa;
        self.stopping.store(true, .release);
        shutdownSocketHandle(self.io, self.server.socket.handle);

        self.peers_mutex.lockUncancelable(self.io);
        for (self.peers.items) |peer| {
            peer.closed.store(true, .release);
            peer.stream.shutdown(self.io, .both) catch {};
        }
        self.peers_mutex.unlock(self.io);

        if (self.accept_thread) |t| t.join();

        for (self.peers.items) |peer| {
            if (peer.thread) |pt| pt.join();
            peer.stream.close(self.io);
            peer.deinitSubscriptions(gpa);
            gpa.destroy(peer);
        }
        self.peers.deinit(gpa);
        self.server.deinit(self.io);
        gpa.destroy(self);
    }

    fn reapFinishedPeers(self: *PubSocket) void {
        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);

        var i: usize = 0;
        while (i < self.peers.items.len) {
            const peer = self.peers.items[i];
            if (peer.finished.load(.acquire)) {
                _ = self.peers.swapRemove(i);
                if (peer.thread) |pt| pt.join();
                peer.stream.close(self.io);
                peer.deinitSubscriptions(self.gpa);
                self.gpa.destroy(peer);
            } else {
                i += 1;
            }
        }
    }

    fn acceptLoop(self: *PubSocket) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            setTcpNoDelay(stream.socket.handle);
            self.reapFinishedPeers();

            const peer = self.gpa.create(SubPeer) catch {
                stream.close(self.io);
                continue;
            };
            peer.* = .{ .parent = self, .stream = stream };

            self.peers_mutex.lockUncancelable(self.io);
            self.peers.append(self.gpa, peer) catch {
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            peer.thread = std.Thread.spawn(.{}, peerLoop, .{peer}) catch {
                _ = self.peers.pop();
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            self.peers_mutex.unlock(self.io);
        }
    }

    fn peerLoop(peer: *SubPeer) void {
        defer {
            peer.closed.store(true, .release);
            peer.finished.store(true, .release);
        }
        const self = peer.parent;

        var r_buf: [4096]u8 = undefined;
        var stream_reader = peer.stream.reader(self.io, &r_buf);

        var hs = performHandshake(self.gpa, peer.stream, self.io, &stream_reader.interface, .@"pub", null) catch return;
        hs.deinit(self.gpa);

        while (!self.stopping.load(.acquire) and !peer.closed.load(.acquire)) {
            var frame = readWireFrame(self.gpa, &stream_reader.interface, 64 * 1024) catch break;
            defer frame.deinit(self.gpa);

            if (frame.is_command) {
                if (handlePingIfApplicable(peer.stream, self.io, &peer.write_mutex, frame.data) catch false) {
                    continue;
                }
                if (frame.data.len >= 1) {
                    const name_len = frame.data[0];
                    if (1 + name_len <= frame.data.len) {
                        const cmd_name = frame.data[1..][0..name_len];
                        const topic = frame.data[1 + name_len ..];
                        if (std.mem.eql(u8, cmd_name, "SUBSCRIBE")) {
                            peer.addSubscription(self.gpa, self.io, topic) catch break;
                        } else if (std.mem.eql(u8, cmd_name, "CANCEL")) {
                            peer.removeSubscription(self.gpa, self.io, topic);
                        }
                    }
                }
            } else if (!frame.has_more and frame.data.len >= 1) {
                // ZMTP 3.0 subscription framing: 0x01 + topic (subscribe), 0x00 + topic (unsubscribe)
                if (frame.data[0] == 1) {
                    peer.addSubscription(self.gpa, self.io, frame.data[1..]) catch break;
                } else if (frame.data[0] == 0) {
                    peer.removeSubscription(self.gpa, self.io, frame.data[1..]);
                }
            }
        }
    }
};

// ============================================================================
// ROUTER Socket (Jupyter Shell, Control, Stdin)
// ============================================================================

pub const RouterSocket = struct {
    gpa: std.mem.Allocator,
    io: Io,
    server: net.Server,
    stopping: std.atomic.Value(bool),
    next_identity: std.atomic.Value(u32),
    accept_thread: ?std.Thread,
    peers_mutex: Io.Mutex,
    peers: std.ArrayList(*RouterPeer),
    queue_storage: [default_queue_capacity]MultipartMessage,
    incoming: Io.Queue(MultipartMessage),

    const RouterPeer = struct {
        parent: *RouterSocket,
        stream: net.Stream,
        identity: ?[]u8 = null,
        write_mutex: Io.Mutex = .init,
        closed: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
    };

    pub fn bind(gpa: std.mem.Allocator, io: Io, ip: []const u8, port: u16) !*RouterSocket {
        const addr = try net.IpAddress.parse(ip, port);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);

        const self = try gpa.create(RouterSocket);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .server = server,
            .stopping = .init(false),
            .next_identity = .init(1),
            .accept_thread = null,
            .peers_mutex = .init,
            .peers = .empty,
            .queue_storage = undefined,
            .incoming = undefined,
        };
        errdefer gpa.destroy(self);

        self.incoming = .init(&self.queue_storage);
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    pub fn boundPort(self: *const RouterSocket) u16 {
        return self.server.socket.address.getPort();
    }

    /// Block until the next multipart message arrives. `msg.frames[0]` is always
    /// the peer's ZMTP routing identity. Returns `error.Closed` on shutdown.
    pub fn recv(self: *RouterSocket) !MultipartMessage {
        return self.incoming.getOne(self.io);
    }

    /// Route a multipart reply where `frames[0]` is the peer's routing identity.
    /// `frames[1..]` are written verbatim to the matching peer stream (zero-alloc <= 4 KiB).
    pub fn send(self: *RouterSocket, frames: []const []const u8) !void {
        if (frames.len < 2) return error.MissingRoutingIdentity;
        const target_id = frames[0];
        const payload_frames = frames[1..];

        var total_len: usize = 0;
        for (payload_frames) |f| total_len += wireFrameSize(f.len);

        var stack_buf: [4096]u8 = undefined;
        var heap_buf: ?[]u8 = null;
        defer if (heap_buf) |hb| self.gpa.free(hb);

        const encoded: []const u8 = if (total_len <= stack_buf.len) blk: {
            var pos: usize = 0;
            for (payload_frames, 0..) |f, idx| {
                appendWireFrame(&stack_buf, &pos, false, idx + 1 < payload_frames.len, f);
            }
            break :blk stack_buf[0..pos];
        } else blk: {
            const hb = try encodeMultipartAlloc(self.gpa, payload_frames);
            heap_buf = hb;
            break :blk hb;
        };

        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);

        for (self.peers.items) |peer| {
            if (peer.closed.load(.acquire)) continue;
            const id = peer.identity orelse continue;
            if (!std.mem.eql(u8, id, target_id)) continue;

            peer.write_mutex.lockUncancelable(self.io);
            defer peer.write_mutex.unlock(self.io);
            writeRawAll(peer.stream, self.io, encoded) catch |err| {
                peer.closed.store(true, .release);
                peer.stream.shutdown(self.io, .both) catch {};
                return err;
            };
            return;
        }
        return error.PeerNotFound;
    }

    /// Close incoming queue and unblock any thread waiting in `recv()`.
    pub fn close(self: *RouterSocket) void {
        self.stopping.store(true, .release);
        self.incoming.close(self.io);
        shutdownSocketHandle(self.io, self.server.socket.handle);

        self.peers_mutex.lockUncancelable(self.io);
        for (self.peers.items) |peer| {
            peer.closed.store(true, .release);
            peer.stream.shutdown(self.io, .both) catch {};
        }
        self.peers_mutex.unlock(self.io);
    }

    pub fn deinit(self: *RouterSocket) void {
        const gpa = self.gpa;
        self.close();

        if (self.accept_thread) |t| t.join();

        for (self.peers.items) |peer| {
            if (peer.thread) |pt| pt.join();
            peer.stream.close(self.io);
            if (peer.identity) |id| gpa.free(id);
            gpa.destroy(peer);
        }
        self.peers.deinit(gpa);

        // Drain any unread messages remaining in the closed queue so nothing leaks.
        while (self.incoming.getOneUncancelable(self.io)) |msg_val| {
            var msg = msg_val;
            msg.deinit(gpa);
        } else |_| {}

        self.server.deinit(self.io);
        gpa.destroy(self);
    }

    fn reapFinishedPeers(self: *RouterSocket) void {
        self.peers_mutex.lockUncancelable(self.io);
        defer self.peers_mutex.unlock(self.io);

        var i: usize = 0;
        while (i < self.peers.items.len) {
            const peer = self.peers.items[i];
            if (peer.finished.load(.acquire)) {
                _ = self.peers.swapRemove(i);
                if (peer.thread) |pt| pt.join();
                peer.stream.close(self.io);
                if (peer.identity) |id| self.gpa.free(id);
                self.gpa.destroy(peer);
            } else {
                i += 1;
            }
        }
    }

    fn acceptLoop(self: *RouterSocket) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            setTcpNoDelay(stream.socket.handle);
            self.reapFinishedPeers();

            const peer = self.gpa.create(RouterPeer) catch {
                stream.close(self.io);
                continue;
            };
            peer.* = .{ .parent = self, .stream = stream };

            self.peers_mutex.lockUncancelable(self.io);
            self.peers.append(self.gpa, peer) catch {
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            peer.thread = std.Thread.spawn(.{}, peerLoop, .{peer}) catch {
                _ = self.peers.pop();
                self.peers_mutex.unlock(self.io);
                stream.close(self.io);
                self.gpa.destroy(peer);
                continue;
            };
            self.peers_mutex.unlock(self.io);
        }
    }

    fn peerLoop(peer: *RouterPeer) void {
        defer {
            peer.closed.store(true, .release);
            peer.finished.store(true, .release);
        }
        const self = peer.parent;

        var r_buf: [8192]u8 = undefined;
        var stream_reader = peer.stream.reader(self.io, &r_buf);

        var hs = performHandshake(self.gpa, peer.stream, self.io, &stream_reader.interface, .router, null) catch return;
        defer {
            if (hs.peer_socket_type) |s| self.gpa.free(s);
        }

        // Assign routing identity: prefer client's READY Identity, else libzmq-style 5-byte auto-id.
        const assigned_id: []u8 = hs.peer_identity orelse blk: {
            const id_buf = self.gpa.alloc(u8, 5) catch return;
            id_buf[0] = 0x00;
            const n = self.next_identity.fetchAdd(1, .monotonic);
            std.mem.writeInt(u32, id_buf[1..5], n, .big);
            break :blk id_buf;
        };
        hs.peer_identity = null;

        self.peers_mutex.lockUncancelable(self.io);
        peer.identity = assigned_id;
        self.peers_mutex.unlock(self.io);

        while (!self.stopping.load(.acquire) and !peer.closed.load(.acquire)) {
            var msg = readMultipartMessage(
                self.gpa,
                peer.stream,
                self.io,
                &stream_reader.interface,
                &peer.write_mutex,
                assigned_id,
            ) catch break;

            self.incoming.putOne(self.io, msg) catch {
                msg.deinit(self.gpa);
                break;
            };
        }
    }
};

// ============================================================================
// Client Sockets (DEALER / SUB / REQ) for Wire-Level Testing
// ============================================================================

pub const ClientSocket = struct {
    gpa: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    socket_type: SocketType,
    read_buf: [8192]u8,
    reader: net.Stream.Reader,

    pub fn connect(
        gpa: std.mem.Allocator,
        io: Io,
        ip: []const u8,
        port: u16,
        socket_type: SocketType,
        identity: ?[]const u8,
    ) !*ClientSocket {
        const addr = try net.IpAddress.parse(ip, port);
        const stream = try addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
        errdefer stream.close(io);
        setTcpNoDelay(stream.socket.handle);

        const self = try gpa.create(ClientSocket);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .socket_type = socket_type,
            .read_buf = undefined,
            .reader = undefined,
        };
        self.reader = self.stream.reader(io, &self.read_buf);

        var hs = try performHandshake(gpa, self.stream, io, &self.reader.interface, socket_type, identity);
        hs.deinit(gpa);
        return self;
    }

    pub fn deinit(self: *ClientSocket) void {
        self.stream.close(self.io);
        self.gpa.destroy(self);
    }

    pub fn sendMultipart(self: *ClientSocket, frames: []const []const u8) !void {
        try sendMultipartStream(self.stream, self.io, self.gpa, frames);
    }

    pub fn recvMultipart(self: *ClientSocket) !MultipartMessage {
        return readMultipartMessage(self.gpa, self.stream, self.io, &self.reader.interface, null, null);
    }

    pub fn subscribeV31(self: *ClientSocket, topic: []const u8) !void {
        try sendCommandStream(self.stream, self.io, "SUBSCRIBE", topic);
    }

    pub fn subscribeV30(self: *ClientSocket, topic: []const u8) !void {
        const buf = try self.gpa.alloc(u8, 1 + topic.len);
        defer self.gpa.free(buf);
        buf[0] = 1;
        @memcpy(buf[1..], topic);
        try self.sendMultipart(&.{buf});
    }

    pub fn sendPing(self: *ClientSocket, context: []const u8) !void {
        const buf = try self.gpa.alloc(u8, 2 + context.len);
        defer self.gpa.free(buf);
        std.mem.writeInt(u16, buf[0..2], 1000, .big);
        @memcpy(buf[2..], context);
        try sendCommandStream(self.stream, self.io, "PING", buf);
    }
};

// ============================================================================
// Unit & Wire Integration Tests
// ============================================================================

test "greeting build and validation" {
    const g = buildGreeting();
    try validateGreeting(&g);

    var bad = g;
    bad[0] = 0x00;
    try std.testing.expectError(error.InvalidZmtpSignature, validateGreeting(&bad));

    var bad_ver = g;
    bad_ver[10] = 2;
    try std.testing.expectError(error.UnsupportedZmtpVersion, validateGreeting(&bad_ver));

    var bad_mech = g;
    @memcpy(bad_mech[12..17], "PLAIN");
    try std.testing.expectError(error.UnsupportedSecurityMechanism, validateGreeting(&bad_mech));
}

test "multipart wire encoding handles short and long frames" {
    const gpa = std.testing.allocator;
    const big = try gpa.alloc(u8, 300);
    defer gpa.free(big);
    @memset(big, 'Z');

    const encoded = try encodeMultipartAlloc(gpa, &.{ "abc", big, "" });
    defer gpa.free(encoded);

    var r: Io.Reader = .fixed(encoded);
    var f0 = try readWireFrame(gpa, &r, default_max_frame_bytes);
    defer f0.deinit(gpa);
    try std.testing.expect(!f0.is_command and f0.has_more);
    try std.testing.expectEqualStrings("abc", f0.data);

    var f1 = try readWireFrame(gpa, &r, default_max_frame_bytes);
    defer f1.deinit(gpa);
    try std.testing.expect(!f1.is_command and f1.has_more);
    try std.testing.expectEqual(@as(usize, 300), f1.data.len);

    var f2 = try readWireFrame(gpa, &r, default_max_frame_bytes);
    defer f2.deinit(gpa);
    try std.testing.expect(!f2.is_command and !f2.has_more);
    try std.testing.expectEqual(@as(usize, 0), f2.data.len);
}

test "REP heartbeat echoes multipart REQ frames" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const rep = try RepSocket.bind(gpa, io, "127.0.0.1", 0);
    defer rep.deinit();

    const client = try ClientSocket.connect(gpa, io, "127.0.0.1", rep.boundPort(), .req, null);
    defer client.deinit();

    try client.sendMultipart(&.{ "", "ping-payload" });
    var reply = try client.recvMultipart();
    defer reply.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), reply.frames.len);
    try std.testing.expectEqualStrings("", reply.frames[0]);
    try std.testing.expectEqualStrings("ping-payload", reply.frames[1]);
}

test "ROUTER and DEALER exchange identity-routed multipart messages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const router = try RouterSocket.bind(gpa, io, "127.0.0.1", 0);
    defer router.deinit();

    const dealer = try ClientSocket.connect(gpa, io, "127.0.0.1", router.boundPort(), .dealer, "client-42");
    defer dealer.deinit();

    try dealer.sendMultipart(&.{ "<IDS|MSG>", "sig", "hdr" });

    var req = try router.recv();
    defer req.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), req.frames.len);
    try std.testing.expectEqualStrings("client-42", req.frames[0]);
    try std.testing.expectEqualStrings("<IDS|MSG>", req.frames[1]);
    try std.testing.expectEqualStrings("hdr", req.frames[3]);

    try router.send(&.{ req.frames[0], "<IDS|MSG>", "reply-sig", "reply-body" });

    var rep = try dealer.recvMultipart();
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), rep.frames.len);
    try std.testing.expectEqualStrings("<IDS|MSG>", rep.frames[0]);
    try std.testing.expectEqualStrings("reply-body", rep.frames[2]);
}

test "PUB supports both ZMTP 3.1 SUBSCRIBE commands and ZMTP 3.0 subscription frames" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pub_sock = try PubSocket.bind(gpa, io, "127.0.0.1", 0);
    defer pub_sock.deinit();

    const sub31 = try ClientSocket.connect(gpa, io, "127.0.0.1", pub_sock.boundPort(), .sub, null);
    defer sub31.deinit();
    try sub31.subscribeV31("");

    const sub30 = try ClientSocket.connect(gpa, io, "127.0.0.1", pub_sock.boundPort(), .sub, null);
    defer sub30.deinit();
    try sub30.subscribeV30("kernel.");

    // Wait briefly for both subscription frames to register cleanly.
    var spins: usize = 0;
    while (pub_sock.activeSubscriptionCount() < 2 and spins < 500) : (spins += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), pub_sock.activeSubscriptionCount());

    try pub_sock.publish(&.{ "other.topic", "only-sub31" });
    try pub_sock.publish(&.{ "kernel.status", "both-subs" });

    var m1 = try sub31.recvMultipart();
    defer m1.deinit(gpa);
    try std.testing.expectEqualStrings("other.topic", m1.frames[0]);

    var m2 = try sub31.recvMultipart();
    defer m2.deinit(gpa);
    try std.testing.expectEqualStrings("kernel.status", m2.frames[0]);

    var m3 = try sub30.recvMultipart();
    defer m3.deinit(gpa);
    try std.testing.expectEqualStrings("kernel.status", m3.frames[0]);
    try std.testing.expectEqualStrings("both-subs", m3.frames[1]);
}
