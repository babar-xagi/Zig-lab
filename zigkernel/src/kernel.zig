//! Phase 3 Native Zig Hot-Reload Jupyter Kernel runtime.
//!
//! Supervises the 5 Jupyter ZMTP sockets (`shell`, `control`, `stdin`, `iopub`, `hb`),
//! authenticates wire frames with HMAC-SHA256, drives the incremental BSP compiler daemon
//! and isolated hot-reload worker (`executor.zig`), streams `stdout`/`stderr`/`display_data`
//! live over `iopub`, maps compile/runtime error line numbers, checks completeness via
//! `std.zig.Ast`, and terminates active work immediately upon `interrupt_request`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const zmq = @import("zmq.zig");
const protocol = @import("protocol.zig");
const wrapper = @import("wrapper.zig");
const executor = @import("executor.zig");

pub const BoundPorts = struct {
    shell_port: u16,
    iopub_port: u16,
    stdin_port: u16,
    control_port: u16,
    hb_port: u16,
};

pub const KernelOptions = struct {
    environ_map: *const std.process.Environ.Map,
    zig_exe_override: ?[]const u8 = null,
    worker_exe_override: ?[]const u8 = null,
    hot_reload: bool = (builtin.os.tag == .linux),
};

pub const Kernel = struct {
    gpa: std.mem.Allocator,
    io: Io,
    key: []u8,
    session_id: [36]u8,
    username: []const u8,
    execution_count: std.atomic.Value(u64),
    shutdown_requested: std.atomic.Value(bool),
    restart_requested: std.atomic.Value(bool),
    interrupt_count: std.atomic.Value(u64),

    exec: executor.Executor,

    hb: *zmq.RepSocket,
    iopub: *zmq.PubSocket,
    shell: *zmq.RouterSocket,
    control: *zmq.RouterSocket,
    stdin: *zmq.RouterSocket,

    pub fn start(
        gpa: std.mem.Allocator,
        io: Io,
        cfg: protocol.ConnectionConfig,
        opts: KernelOptions,
    ) !*Kernel {
        try cfg.validate();

        const key_copy = try gpa.dupe(u8, cfg.key);
        errdefer gpa.free(key_copy);

        var exec = try executor.Executor.init(gpa, io, opts.environ_map, .{
            .zig_override = opts.zig_exe_override,
            .worker_exe_override = opts.worker_exe_override,
            .hot_reload = opts.hot_reload,
        });
        errdefer exec.deinit();

        const iopub = try zmq.PubSocket.bind(gpa, io, cfg.ip, cfg.iopub_port);
        errdefer iopub.deinit();

        const shell = try zmq.RouterSocket.bind(gpa, io, cfg.ip, cfg.shell_port);
        errdefer shell.deinit();

        const control = try zmq.RouterSocket.bind(gpa, io, cfg.ip, cfg.control_port);
        errdefer control.deinit();

        const stdin = try zmq.RouterSocket.bind(gpa, io, cfg.ip, cfg.stdin_port);
        errdefer stdin.deinit();

        // Bind heartbeat last so once hb accepts, all 4 other sockets are already listening.
        const hb = try zmq.RepSocket.bind(gpa, io, cfg.ip, cfg.hb_port);
        errdefer hb.deinit();

        const self = try gpa.create(Kernel);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .key = key_copy,
            .session_id = protocol.generateUuidV4(io),
            .username = "zigkernel",
            .execution_count = .init(0),
            .shutdown_requested = .init(false),
            .restart_requested = .init(false),
            .interrupt_count = .init(0),
            .exec = exec,
            .hb = hb,
            .iopub = iopub,
            .shell = shell,
            .control = control,
            .stdin = stdin,
        };
        return self;
    }

    pub fn boundPorts(self: *const Kernel) BoundPorts {
        return .{
            .shell_port = self.shell.boundPort(),
            .iopub_port = self.iopub.boundPort(),
            .stdin_port = self.stdin.boundPort(),
            .control_port = self.control.boundPort(),
            .hb_port = self.hb.boundPort(),
        };
    }

    pub fn requestShutdown(self: *Kernel, restart: bool) void {
        self.restart_requested.store(restart, .release);
        self.shutdown_requested.store(true, .release);
        _ = self.exec.interrupt();
        self.shell.close();
        self.control.close();
        self.stdin.close();
    }

    pub fn deinit(self: *Kernel) void {
        const gpa = self.gpa;
        self.requestShutdown(false);
        self.stdin.deinit();
        self.control.deinit();
        self.shell.deinit();
        self.iopub.deinit();
        self.hb.deinit();
        self.exec.deinit();
        gpa.free(self.key);
        gpa.destroy(self);
    }

    /// Run `control` on its own OS thread and `shell` on the current thread until shutdown.
    pub fn run(self: *Kernel) !void {
        const control_thread = try std.Thread.spawn(.{}, controlLoop, .{self});
        defer control_thread.join();

        self.shellLoop();
    }

    fn controlLoop(self: *Kernel) void {
        while (!self.shutdown_requested.load(.acquire)) {
            var msg = self.control.recv() catch break;
            defer msg.deinit(self.gpa);
            self.handleIncoming(self.control, msg.frames) catch {};
        }
    }

    fn shellLoop(self: *Kernel) void {
        while (!self.shutdown_requested.load(.acquire)) {
            var msg = self.shell.recv() catch break;
            defer msg.deinit(self.gpa);
            self.handleIncoming(self.shell, msg.frames) catch {};
        }
    }

    fn publishIopub(
        self: *Kernel,
        msg_type: []const u8,
        parent_header_json: []const u8,
        content_json: []const u8,
    ) !void {
        var topic_buf: [128]u8 = undefined;
        const topic = try std.fmt.bufPrint(&topic_buf, "kernel.{s}.{s}", .{ &self.session_id, msg_type });

        const header_json = try protocol.buildHeaderJson(
            self.gpa,
            self.io,
            &self.session_id,
            self.username,
            msg_type,
        );
        defer self.gpa.free(header_json);

        var signed: protocol.SignedWireFrames = .{};
        try signed.init(
            self.gpa,
            &.{topic},
            self.key,
            header_json,
            parent_header_json,
            protocol.empty_json_object,
            content_json,
        );
        defer signed.deinit(self.gpa);

        try self.iopub.publish(signed.frames);
    }

    fn publishStatus(self: *Kernel, state: []const u8, parent_header_json: []const u8) !void {
        const content_json = try protocol.stringifyJson(self.gpa, protocol.StatusContent{
            .execution_state = state,
        });
        defer self.gpa.free(content_json);
        try self.publishIopub("status", parent_header_json, content_json);
    }

    fn publishStream(
        self: *Kernel,
        parent_header_json: []const u8,
        stream_name: []const u8,
        text: []const u8,
    ) !void {
        const content_json = try protocol.stringifyJson(self.gpa, protocol.StreamOutput{
            .name = stream_name,
            .text = text,
        });
        defer self.gpa.free(content_json);
        try self.publishIopub("stream", parent_header_json, content_json);
    }

    fn publishDisplayData(
        self: *Kernel,
        parent_header_json: []const u8,
        mime: []const u8,
        data: []const u8,
    ) !void {
        const content_json = try protocol.buildDisplayDataJson(self.gpa, mime, data);
        defer self.gpa.free(content_json);
        try self.publishIopub("display_data", parent_header_json, content_json);
    }

    fn publishExecuteResult(
        self: *Kernel,
        parent_header_json: []const u8,
        exec_count: u64,
        text_plain: []const u8,
    ) !void {
        const content_json = try protocol.buildExecuteResultJson(self.gpa, exec_count, text_plain);
        defer self.gpa.free(content_json);
        try self.publishIopub("execute_result", parent_header_json, content_json);
    }

    fn sendRouterReply(
        self: *Kernel,
        socket: *zmq.RouterSocket,
        identities: []const []const u8,
        msg_type: []const u8,
        parent_header_json: []const u8,
        content_json: []const u8,
    ) !void {
        const header_json = try protocol.buildHeaderJson(
            self.gpa,
            self.io,
            &self.session_id,
            self.username,
            msg_type,
        );
        defer self.gpa.free(header_json);

        var signed: protocol.SignedWireFrames = .{};
        try signed.init(
            self.gpa,
            identities,
            self.key,
            header_json,
            parent_header_json,
            protocol.empty_json_object,
            content_json,
        );
        defer signed.deinit(self.gpa);

        try socket.send(signed.frames);
    }

    fn handleIncoming(self: *Kernel, socket: *zmq.RouterSocket, raw_frames: [][]u8) !void {
        var stack_views: [16][]const u8 = undefined;
        var heap_views: ?[][]const u8 = null;
        defer if (heap_views) |hv| self.gpa.free(hv);

        const const_frames: []const []const u8 = if (raw_frames.len <= stack_views.len) blk: {
            for (raw_frames, 0..) |f, i| stack_views[i] = f;
            break :blk stack_views[0..raw_frames.len];
        } else blk: {
            const hv = try self.gpa.alloc([]const u8, raw_frames.len);
            for (raw_frames, 0..) |f, i| hv[i] = f;
            heap_views = hv;
            break :blk hv;
        };

        const view = try protocol.WireMessageView.parseAndVerify(const_frames, self.key);

        var parsed_header = try std.json.parseFromSlice(protocol.Header, self.gpa, view.header_json, .{
            .ignore_unknown_fields = true,
        });
        defer parsed_header.deinit();
        const msg_type = parsed_header.value.msg_type;

        var idle_published = false;
        try self.publishStatus("busy", view.header_json);
        defer if (!idle_published) {
            self.publishStatus("idle", view.header_json) catch {};
        };

        if (std.mem.eql(u8, msg_type, "kernel_info_request")) {
            const reply_json = try protocol.stringifyJson(self.gpa, protocol.KernelInfoReply{});
            defer self.gpa.free(reply_json);
            try self.sendRouterReply(socket, view.identities, "kernel_info_reply", view.header_json, reply_json);
        } else if (std.mem.eql(u8, msg_type, "execute_request")) {
            try self.handleExecute(socket, view);
        } else if (std.mem.eql(u8, msg_type, "comm_info_request")) {
            const reply_json = try protocol.stringifyJson(self.gpa, protocol.CommInfoReply{});
            defer self.gpa.free(reply_json);
            try self.sendRouterReply(socket, view.identities, "comm_info_reply", view.header_json, reply_json);
        } else if (std.mem.eql(u8, msg_type, "is_complete_request")) {
            try self.handleIsComplete(socket, view);
        } else if (std.mem.eql(u8, msg_type, "interrupt_request")) {
            _ = self.interrupt_count.fetchAdd(1, .monotonic);
            _ = self.exec.interrupt();
            const reply_json = try protocol.stringifyJson(self.gpa, protocol.InterruptReply{});
            defer self.gpa.free(reply_json);
            try self.sendRouterReply(socket, view.identities, "interrupt_reply", view.header_json, reply_json);
        } else if (std.mem.eql(u8, msg_type, "shutdown_request")) {
            var parsed_req = std.json.parseFromSlice(protocol.ShutdownRequest, self.gpa, view.content_json, .{
                .ignore_unknown_fields = true,
            }) catch null;
            defer if (parsed_req) |*p| p.deinit();
            const restart = if (parsed_req) |p| p.value.restart else false;

            const reply_json = try protocol.stringifyJson(self.gpa, protocol.ShutdownReply{
                .restart = restart,
            });
            defer self.gpa.free(reply_json);
            self.restart_requested.store(restart, .release);
            self.shutdown_requested.store(true, .release);
            try self.sendRouterReply(socket, view.identities, "shutdown_reply", view.header_json, reply_json);
            self.publishStatus("idle", view.header_json) catch {};
            idle_published = true;
            self.requestShutdown(restart);
            return;
        }
    }

    const IopubStreamCtx = struct {
        kernel: *Kernel,
        parent_header_json: []const u8,
        exec_count: u64,
    };

    fn onStreamChunk(ctx_ptr: *anyopaque, stream_name: []const u8, bytes: []const u8) void {
        const ctx: *IopubStreamCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.kernel.publishStream(ctx.parent_header_json, stream_name, bytes) catch {};
    }

    fn onDisplayData(ctx_ptr: *anyopaque, mime: []const u8, data: []const u8) void {
        const ctx: *IopubStreamCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.kernel.publishDisplayData(ctx.parent_header_json, mime, data) catch {};
    }

    fn onExecuteResult(ctx_ptr: *anyopaque, text_plain: []const u8) void {
        const ctx: *IopubStreamCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.kernel.publishExecuteResult(ctx.parent_header_json, ctx.exec_count, text_plain) catch {};
    }

    fn handleExecute(self: *Kernel, socket: *zmq.RouterSocket, view: protocol.WireMessageView) !void {
        var parsed = try std.json.parseFromSlice(protocol.ExecuteRequest, self.gpa, view.content_json, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const req = parsed.value;

        // Per Jupyter Messaging Spec v5.5: silent=true forces store_history=false.
        const store_history = req.store_history and !req.silent;
        const exec_count: u64 = if (store_history)
            self.execution_count.fetchAdd(1, .acq_rel) + 1
        else
            self.execution_count.load(.acquire);

        if (!req.silent) {
            const input_json = try protocol.stringifyJson(self.gpa, protocol.ExecuteInput{
                .code = req.code,
                .execution_count = exec_count,
            });
            defer self.gpa.free(input_json);
            try self.publishIopub("execute_input", view.header_json, input_json);
        }

        var stream_ctx: IopubStreamCtx = .{
            .kernel = self,
            .parent_header_json = view.header_json,
            .exec_count = exec_count,
        };
        const sink: ?executor.StreamSink = if (req.silent) null else .{
            .ctx = &stream_ctx,
            .on_chunk = onStreamChunk,
        };
        const display_sink: ?executor.DisplaySink = if (req.silent) null else .{
            .ctx = &stream_ctx,
            .on_display = onDisplayData,
        };
        const result_sink: ?executor.ResultSink = if (req.silent) null else .{
            .ctx = &stream_ctx,
            .on_result = onExecuteResult,
        };

        var outcome = try self.exec.executeCell(req.code, sink, display_sink, result_sink);
        defer outcome.deinit(self.gpa);

        switch (outcome) {
            .ok => {
                const reply_json = try protocol.stringifyJson(self.gpa, protocol.ExecuteReplyOk{
                    .execution_count = exec_count,
                });
                defer self.gpa.free(reply_json);
                try self.sendRouterReply(socket, view.identities, "execute_reply", view.header_json, reply_json);
            },
            .err => |diag| {
                const tb_const = try self.gpa.alloc([]const u8, diag.traceback.len);
                defer self.gpa.free(tb_const);
                for (diag.traceback, 0..) |line, idx| tb_const[idx] = line;

                if (!req.silent) {
                    const err_json = try protocol.stringifyJson(self.gpa, protocol.ErrorContent{
                        .ename = diag.ename,
                        .evalue = diag.evalue,
                        .traceback = tb_const,
                    });
                    defer self.gpa.free(err_json);
                    try self.publishIopub("error", view.header_json, err_json);
                }

                const reply_json = try protocol.stringifyJson(self.gpa, protocol.ExecuteReplyError{
                    .execution_count = exec_count,
                    .ename = diag.ename,
                    .evalue = diag.evalue,
                    .traceback = tb_const,
                });
                defer self.gpa.free(reply_json);
                try self.sendRouterReply(socket, view.identities, "execute_reply", view.header_json, reply_json);
            },
        }
    }

    fn handleIsComplete(self: *Kernel, socket: *zmq.RouterSocket, view: protocol.WireMessageView) !void {
        var parsed = try std.json.parseFromSlice(protocol.IsCompleteRequest, self.gpa, view.content_json, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        const status = try wrapper.classifyCompletenessAst(self.gpa, parsed.value.code);
        const reply_json = try protocol.stringifyJson(self.gpa, protocol.IsCompleteReply{
            .status = status.status,
            .indent = status.indent,
        });
        defer self.gpa.free(reply_json);
        try self.sendRouterReply(socket, view.identities, "is_complete_reply", view.header_json, reply_json);
    }
};

// ============================================================================
// End-to-End Phase 2 Multi-Socket Integration Test
// ============================================================================

fn sendSignedClientRequest(
    gpa: std.mem.Allocator,
    io: Io,
    client: *zmq.ClientSocket,
    key: []const u8,
    session: []const u8,
    msg_type: []const u8,
    content_json: []const u8,
) !void {
    const hdr = try protocol.buildHeaderJson(gpa, io, session, "test-client", msg_type);
    defer gpa.free(hdr);

    var signed: protocol.SignedWireFrames = .{};
    try signed.init(gpa, &.{}, key, hdr, protocol.empty_json_object, protocol.empty_json_object, content_json);
    defer signed.deinit(gpa);

    try client.sendMultipart(signed.frames);
}

fn verifyClientWireReply(
    gpa: std.mem.Allocator,
    msg: *const zmq.MultipartMessage,
    key: []const u8,
) !struct { msg_type: []u8, content: []u8 } {
    const views = try gpa.alloc([]const u8, msg.frames.len);
    defer gpa.free(views);
    for (msg.frames, 0..) |f, i| views[i] = f;

    const parsed_view = try protocol.WireMessageView.parseAndVerify(views, key);
    var hdr = try std.json.parseFromSlice(protocol.Header, gpa, parsed_view.header_json, .{
        .ignore_unknown_fields = true,
    });
    defer hdr.deinit();

    return .{
        .msg_type = try gpa.dupe(u8, hdr.value.msg_type),
        .content = try gpa.dupe(u8, parsed_view.content_json),
    };
}

fn drainIopubUntilIdle(
    gpa: std.mem.Allocator,
    iopub: *zmq.ClientSocket,
    key: []const u8,
    stdout_acc: *std.ArrayList(u8),
    stderr_acc: *std.ArrayList(u8),
    error_acc: *std.ArrayList(u8),
    result_acc: ?*std.ArrayList(u8),
) !void {
    while (true) {
        var ev_raw = try iopub.recvMultipart();
        defer ev_raw.deinit(gpa);
        const ev = try verifyClientWireReply(gpa, &ev_raw, key);
        defer gpa.free(ev.msg_type);
        defer gpa.free(ev.content);

        if (std.mem.eql(u8, ev.msg_type, "stream")) {
            var parsed = try std.json.parseFromSlice(protocol.StreamOutput, gpa, ev.content, .{
                .ignore_unknown_fields = true,
            });
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.name, "stdout")) {
                try stdout_acc.appendSlice(gpa, parsed.value.text);
            } else {
                try stderr_acc.appendSlice(gpa, parsed.value.text);
            }
        } else if (std.mem.eql(u8, ev.msg_type, "execute_result")) {
            if (result_acc) |ra| try ra.appendSlice(gpa, ev.content);
        } else if (std.mem.eql(u8, ev.msg_type, "error")) {
            try error_acc.appendSlice(gpa, ev.content);
        } else if (std.mem.eql(u8, ev.msg_type, "status")) {
            if (std.mem.indexOf(u8, ev.content, "\"idle\"") != null) break;
        }
    }
}

test "end-to-end Phase 4 kernel: hot-reload, session state, expression echo, stale vars, panic & interrupt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    const secret = "phase3-test-hmac-key";
    const kernel = try Kernel.start(
        gpa,
        io,
        .{
            .ip = "127.0.0.1",
            .transport = "tcp",
            .signature_scheme = "hmac-sha256",
            .key = secret,
            .shell_port = 0,
            .iopub_port = 0,
            .stdin_port = 0,
            .control_port = 0,
            .hb_port = 0,
        },
        .{ .environ_map = &env_map },
    );
    defer kernel.deinit();

    const ports = kernel.boundPorts();
    const run_thread = try std.Thread.spawn(.{}, Kernel.run, .{kernel});
    defer run_thread.join();
    defer kernel.requestShutdown(false);

    // 1. Connect HB, IOPub, Shell, Control
    const hb = try zmq.ClientSocket.connect(gpa, io, "127.0.0.1", ports.hb_port, .req, null);
    defer hb.deinit();

    const iopub = try zmq.ClientSocket.connect(gpa, io, "127.0.0.1", ports.iopub_port, .sub, null);
    defer iopub.deinit();
    try iopub.subscribeV31("");
    var spins: usize = 0;
    while (kernel.iopub.activeSubscriptionCount() < 1 and spins < 500) : (spins += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), kernel.iopub.activeSubscriptionCount());

    const shell = try zmq.ClientSocket.connect(gpa, io, "127.0.0.1", ports.shell_port, .dealer, "shell-p3");
    defer shell.deinit();

    const control = try zmq.ClientSocket.connect(gpa, io, "127.0.0.1", ports.control_port, .dealer, "ctrl-p3");
    defer control.deinit();

    // 2. Heartbeat
    try hb.sendMultipart(&.{ "", "hb-ping" });
    var hb_rep = try hb.recvMultipart();
    defer hb_rep.deinit(gpa);
    try std.testing.expectEqualStrings("hb-ping", hb_rep.frames[1]);

    // 3. Execute wrapped cell 1: initialize persistent worker slot + rt.print (stdout) + std.debug.print (stderr)
    {
        const body_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{
            .code =
            \\const c = try rt.slotInit(i64, "hits", 10);
            \\c.* += 2;
            \\rt.print("slot={d}", .{c.*});
            \\std.debug.print("wrapped = {d}\n", .{2 + 3});
            ,
        });
        defer gpa.free(body_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", body_req);

        var rep_raw = try shell.recvMultipart();
        defer rep_raw.deinit(gpa);
        const rep = try verifyClientWireReply(gpa, &rep_raw, secret);
        defer gpa.free(rep.msg_type);
        defer gpa.free(rep.content);
        try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"status\":\"ok\"") != null);

        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(gpa);
        var jerr_buf: std.ArrayList(u8) = .empty;
        defer jerr_buf.deinit(gpa);
        try drainIopubUntilIdle(gpa, iopub, secret, &out_buf, &err_buf, &jerr_buf, null);
        try std.testing.expectEqualStrings("slot=12", out_buf.items);
        try std.testing.expectEqualStrings("wrapped = 5\n", err_buf.items);
    }

    // 4. Execute cell 2 (reloaded .so in SAME persistent worker): slot value persists across reloads!
    {
        const body_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{
            .code =
            \\const c = try rt.slotInit(i64, "hits", 999);
            \\c.* += 3;
            \\rt.print("slot={d}\n", .{c.*});
            ,
        });
        defer gpa.free(body_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", body_req);

        var rep_raw = try shell.recvMultipart();
        defer rep_raw.deinit(gpa);
        const rep = try verifyClientWireReply(gpa, &rep_raw, secret);
        defer gpa.free(rep.msg_type);
        defer gpa.free(rep.content);
        try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"status\":\"ok\"") != null);

        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(gpa);
        var jerr_buf: std.ArrayList(u8) = .empty;
        defer jerr_buf.deinit(gpa);
        try drainIopubUntilIdle(gpa, iopub, secret, &out_buf, &err_buf, &jerr_buf, null);
        try std.testing.expectEqualStrings("slot=15\n", out_buf.items);
    }

    // 4b. Phase 4 Session State: Cells A->B (declarations), C->D (auto-persisted var), expression echo, stale invalidation, %vars, %reset
    {
        const runPhase4Cell = struct {
            fn call(
                g: std.mem.Allocator,
                io_ctx: Io,
                sh: *zmq.ClientSocket,
                io_sub: *zmq.ClientSocket,
                sec: []const u8,
                code_str: []const u8,
                out_a: *std.ArrayList(u8),
                err_a: *std.ArrayList(u8),
                jerr_a: *std.ArrayList(u8),
                res_a: *std.ArrayList(u8),
            ) ![]u8 {
                out_a.clearRetainingCapacity();
                err_a.clearRetainingCapacity();
                jerr_a.clearRetainingCapacity();
                res_a.clearRetainingCapacity();
                const req_json = try protocol.stringifyJson(g, protocol.ExecuteRequest{ .code = code_str });
                defer g.free(req_json);
                try sendSignedClientRequest(g, io_ctx, sh, sec, "sess-4", "execute_request", req_json);
                var rep_raw = try sh.recvMultipart();
                defer rep_raw.deinit(g);
                const rep = try verifyClientWireReply(g, &rep_raw, sec);
                defer g.free(rep.msg_type);
                try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
                try drainIopubUntilIdle(g, io_sub, sec, out_a, err_a, jerr_a, res_a);
                return rep.content;
            }
        }.call;

        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(gpa);
        var jerr_buf: std.ArrayList(u8) = .empty;
        defer jerr_buf.deinit(gpa);
        var res_buf: std.ArrayList(u8) = .empty;
        defer res_buf.deinit(gpa);

        // Cell A: struct + fn declaration
        const rep_a = try runPhase4Cell(
            gpa,
            io,
            shell,
            iopub,
            secret,
            "const Point = struct { x: f32, y: f32 };\nfn dist(p: Point) f32 { return @sqrt(p.x * p.x + p.y * p.y); }",
            &out_buf,
            &err_buf,
            &jerr_buf,
            &res_buf,
        );
        defer gpa.free(rep_a);
        try std.testing.expect(std.mem.indexOf(u8, rep_a, "\"status\":\"ok\"") != null);

        // Cell B: uses Point & dist + var p + expression echo
        const rep_b = try runPhase4Cell(
            gpa,
            io,
            shell,
            iopub,
            secret,
            "var p = Point{ .x = 3, .y = 4 };\ndist(p)",
            &out_buf,
            &err_buf,
            &jerr_buf,
            &res_buf,
        );
        defer gpa.free(rep_b);
        try std.testing.expect(std.mem.indexOf(u8, rep_b, "\"status\":\"ok\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res_buf.items, "\"text/plain\":\"5\"") != null);

        // Redefine Point -> marks p stale -> p.x yields StaleVariableError!
        const rep_redef = try runPhase4Cell(
            gpa,
            io,
            shell,
            iopub,
            secret,
            "const Point = struct { x: f32, y: f32, z: f32 };",
            &out_buf,
            &err_buf,
            &jerr_buf,
            &res_buf,
        );
        defer gpa.free(rep_redef);
        try std.testing.expect(std.mem.indexOf(u8, rep_redef, "\"status\":\"ok\"") != null);

        const rep_stale = try runPhase4Cell(gpa, io, shell, iopub, secret, "p.x", &out_buf, &err_buf, &jerr_buf, &res_buf);
        defer gpa.free(rep_stale);
        try std.testing.expect(std.mem.indexOf(u8, rep_stale, "\"ename\":\"StaleVariableError\"") != null);

        // %vars lists Point + stale p; %reset clears everything cleanly!
        const rep_vars = try runPhase4Cell(gpa, io, shell, iopub, secret, "%vars", &out_buf, &err_buf, &jerr_buf, &res_buf);
        defer gpa.free(rep_vars);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "Point") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "[stale:") != null);

        const rep_reset = try runPhase4Cell(gpa, io, shell, iopub, secret, "%reset", &out_buf, &err_buf, &jerr_buf, &res_buf);
        defer gpa.free(rep_reset);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "Session reset") != null);
    }

    // 5. Execute wrapped compile error on user line 2 -> verifies exact `cell.zig:2:` line mapping
    {
        const bad_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{
            .code = "// user line 1\nconst x: i32 = \"nope\";\n_ = x;\n",
        });
        defer gpa.free(bad_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", bad_req);

        var rep_raw = try shell.recvMultipart();
        defer rep_raw.deinit(gpa);
        const rep = try verifyClientWireReply(gpa, &rep_raw, secret);
        defer gpa.free(rep.msg_type);
        defer gpa.free(rep.content);
        try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"status\":\"error\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"ename\":\"CompileError\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "cell.zig:2:") != null);

        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(gpa);
        var jerr_buf: std.ArrayList(u8) = .empty;
        defer jerr_buf.deinit(gpa);
        try drainIopubUntilIdle(gpa, iopub, secret, &out_buf, &err_buf, &jerr_buf, null);
        try std.testing.expect(std.mem.indexOf(u8, jerr_buf.items, "cell.zig:2:") != null);
    }

    // 6. Runtime panic kills worker -> supervisor auto-restarts fresh worker and next cell succeeds!
    {
        const panic_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{
            .code =
            \\const data = [_]u8{ 1, 2, 3 };
            \\var idx: usize = 5;
            \\_ = &idx;
            \\std.debug.print("{d}\n", .{data[idx]});
            ,
        });
        defer gpa.free(panic_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", panic_req);

        var rep_raw = try shell.recvMultipart();
        defer rep_raw.deinit(gpa);
        const rep = try verifyClientWireReply(gpa, &rep_raw, secret);
        defer gpa.free(rep.msg_type);
        defer gpa.free(rep.content);
        try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"ename\":\"Panic\"") != null);

        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(gpa);
        var jerr_buf: std.ArrayList(u8) = .empty;
        defer jerr_buf.deinit(gpa);
        try drainIopubUntilIdle(gpa, iopub, secret, &out_buf, &err_buf, &jerr_buf, null);
        try std.testing.expect(kernel.exec.workerRestarts() >= 1);

        // Next cell runs cleanly in the restarted worker!
        const ok_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{
            .code = "rt.print(\"after-panic-ok\\n\", .{});",
        });
        defer gpa.free(ok_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", ok_req);
        var rep2_raw = try shell.recvMultipart();
        defer rep2_raw.deinit(gpa);
        const rep2 = try verifyClientWireReply(gpa, &rep2_raw, secret);
        defer gpa.free(rep2.msg_type);
        defer gpa.free(rep2.content);
        try std.testing.expect(std.mem.indexOf(u8, rep2.content, "\"status\":\"ok\"") != null);

        out_buf.clearRetainingCapacity();
        err_buf.clearRetainingCapacity();
        jerr_buf.clearRetainingCapacity();
        try drainIopubUntilIdle(gpa, iopub, secret, &out_buf, &err_buf, &jerr_buf, null);
        try std.testing.expectEqualStrings("after-panic-ok\n", out_buf.items);
    }

    // 7. Execute infinite loop and kill via interrupt_request on control socket
    {
        const loop_code =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    std.debug.print("loop-started\n", .{});
            \\    var n: u64 = 0;
            \\    while (true) {
            \\        n +%= 1;
            \\        std.mem.doNotOptimizeAway(&n);
            \\    }
            \\}
        ;
        const loop_req = try protocol.stringifyJson(gpa, protocol.ExecuteRequest{ .code = loop_code });
        defer gpa.free(loop_req);
        try sendSignedClientRequest(gpa, io, shell, secret, "sess-3", "execute_request", loop_req);

        // Wait until live stderr stream confirms the worker is actively running!
        while (true) {
            var ev_raw = try iopub.recvMultipart();
            defer ev_raw.deinit(gpa);
            const ev = try verifyClientWireReply(gpa, &ev_raw, secret);
            defer gpa.free(ev.msg_type);
            defer gpa.free(ev.content);
            if (std.mem.eql(u8, ev.msg_type, "stream") and std.mem.indexOf(u8, ev.content, "loop-started") != null) {
                break;
            }
        }

        // Send interrupt_request on control channel -> kills worker immediately & auto-respawns
        try sendSignedClientRequest(gpa, io, control, secret, "sess-3", "interrupt_request", "{}");
        var intr_raw = try control.recvMultipart();
        defer intr_raw.deinit(gpa);
        const intr = try verifyClientWireReply(gpa, &intr_raw, secret);
        defer gpa.free(intr.msg_type);
        defer gpa.free(intr.content);
        try std.testing.expectEqualStrings("interrupt_reply", intr.msg_type);

        // Shell execute_reply must return KeyboardInterrupt cleanly
        var rep_raw = try shell.recvMultipart();
        defer rep_raw.deinit(gpa);
        const rep = try verifyClientWireReply(gpa, &rep_raw, secret);
        defer gpa.free(rep.msg_type);
        defer gpa.free(rep.content);
        try std.testing.expectEqualStrings("execute_reply", rep.msg_type);
        try std.testing.expect(std.mem.indexOf(u8, rep.content, "\"ename\":\"KeyboardInterrupt\"") != null);
    }

    // 8. Clean shutdown_request on control channel
    try sendSignedClientRequest(gpa, io, control, secret, "sess-3", "shutdown_request", "{\"restart\":false}");
    var sd_raw = try control.recvMultipart();
    defer sd_raw.deinit(gpa);
    const sd = try verifyClientWireReply(gpa, &sd_raw, secret);
    defer gpa.free(sd.msg_type);
    defer gpa.free(sd.content);
    try std.testing.expectEqualStrings("shutdown_reply", sd.msg_type);
    try std.testing.expect(kernel.shutdown_requested.load(.acquire));
}
