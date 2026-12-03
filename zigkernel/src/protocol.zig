//! Jupyter Messaging Protocol v5.5 wire framing, HMAC-SHA256 signing,
//! connection file parsing, and message payload schemas.

const std = @import("std");
const Io = std.Io;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const pinned_zig_version = std.mem.trim(u8, @embedFile("zig_version"), " \t\r\n");

pub const protocol_version = "5.5";
pub const delimiter = "<IDS|MSG>";
pub const empty_json_object = "{}";

pub const ConnectionConfig = struct {
    ip: []const u8,
    transport: []const u8 = "tcp",
    signature_scheme: []const u8 = "hmac-sha256",
    key: []const u8 = "",
    shell_port: u16,
    iopub_port: u16,
    stdin_port: u16,
    control_port: u16,
    hb_port: u16,
    kernel_name: ?[]const u8 = null,

    pub fn validate(self: ConnectionConfig) !void {
        if (!std.mem.eql(u8, self.transport, "tcp")) {
            return error.UnsupportedTransport;
        }
        if (self.key.len > 0 and !std.mem.eql(u8, self.signature_scheme, "hmac-sha256")) {
            return error.UnsupportedSignatureScheme;
        }
    }
};

pub fn parseConnectionJson(gpa: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(ConnectionConfig) {
    var parsed = try std.json.parseFromSlice(ConnectionConfig, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();
    try parsed.value.validate();
    return parsed;
}

pub fn parseConnectionFile(
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
) !std.json.Parsed(ConnectionConfig) {
    const file = if (std.fs.path.isAbsolute(path))
        try Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only })
    else
        try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    const len = try file.length(io);
    if (len > 1024 * 1024) return error.ConnectionFileTooLarge;
    const raw = try gpa.alloc(u8, @intCast(len));
    defer gpa.free(raw);

    const read_len = try file.readPositionalAll(io, raw, 0);
    return parseConnectionJson(gpa, raw[0..read_len]);
}

pub const Header = struct {
    msg_id: []const u8,
    session: []const u8,
    username: []const u8 = "zigkernel",
    date: []const u8 = "",
    msg_type: []const u8,
    version: []const u8 = protocol_version,
};

pub const ExecuteRequest = struct {
    code: []const u8 = "",
    silent: bool = false,
    store_history: bool = true,
    allow_stdin: bool = true,
    stop_on_error: bool = true,
};

pub const ShutdownRequest = struct {
    restart: bool = false,
};

pub const IsCompleteRequest = struct {
    code: []const u8 = "",
};

pub const CompleteRequest = struct {
    code: []const u8 = "",
    cursor_pos: usize = 0,
};

pub const InspectRequest = struct {
    code: []const u8 = "",
    cursor_pos: usize = 0,
    detail_level: u8 = 0,
};

pub const InputRequest = struct {
    prompt: []const u8 = "",
    password: bool = false,
};

pub const InputReply = struct {
    value: []const u8 = "",
};

pub const LanguageInfo = struct {
    name: []const u8 = "zig",
    version: []const u8 = pinned_zig_version,
    mimetype: []const u8 = "text/x-zig",
    file_extension: []const u8 = ".zig",
    pygments_lexer: []const u8 = "zig",
    codemirror_mode: []const u8 = "clike",
};

pub const HelpLink = struct {
    text: []const u8,
    url: []const u8,
};

pub const KernelInfoReply = struct {
    status: []const u8 = "ok",
    protocol_version: []const u8 = protocol_version,
    implementation: []const u8 = "zigkernel",
    implementation_version: []const u8 = "1.0.0",
    language_info: LanguageInfo = .{},
    banner: []const u8 = "ZigKernel 1.0.0 — Native Zig " ++ pinned_zig_version ++ " Hot-Reload Stateful Jupyter Kernel",
    debugger: bool = false,
    help_links: []const HelpLink = &.{
        .{ .text = "Zig Documentation", .url = "https://ziglang.org/documentation/master/" },
        .{ .text = "Zig Standard Library", .url = "https://ziglang.org/documentation/master/std/" },
    },
};

pub const EmptyObject = struct {};

pub const ExecuteReplyOk = struct {
    status: []const u8 = "ok",
    execution_count: u64,
    payload: []const EmptyObject = &.{},
    user_expressions: EmptyObject = .{},
};

pub const ErrorContent = struct {
    ename: []const u8,
    evalue: []const u8,
    traceback: []const []const u8,
};

pub const ExecuteReplyError = struct {
    status: []const u8 = "error",
    execution_count: u64,
    ename: []const u8,
    evalue: []const u8,
    traceback: []const []const u8,
};

pub const ExecuteInput = struct {
    code: []const u8,
    execution_count: u64,
};

pub const StreamOutput = struct {
    name: []const u8,
    text: []const u8,
};

pub const StatusContent = struct {
    execution_state: []const u8,
};

pub const ShutdownReply = struct {
    status: []const u8 = "ok",
    restart: bool,
};

pub const InterruptReply = struct {
    status: []const u8 = "ok",
};

pub const CommInfoReply = struct {
    status: []const u8 = "ok",
    comms: EmptyObject = .{},
};

pub const IsCompleteReply = struct {
    status: []const u8,
    indent: []const u8 = "",
};

pub const CompleteReply = struct {
    status: []const u8 = "ok",
    matches: []const []const u8,
    cursor_start: usize,
    cursor_end: usize,
    metadata: EmptyObject = .{},
};

/// Build a Jupyter `inspect_reply` content JSON object.
pub fn buildInspectReplyJson(
    gpa: std.mem.Allocator,
    found: bool,
    text_plain: ?[]const u8,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("status");
    try jw.write("ok");
    try jw.objectField("found");
    try jw.write(found);
    try jw.objectField("data");
    try jw.beginObject();
    if (found) {
        if (text_plain) |txt| {
            try jw.objectField("text/plain");
            try jw.write(txt);
        }
    }
    try jw.endObject();
    try jw.objectField("metadata");
    try jw.beginObject();
    try jw.endObject();
    try jw.endObject();

    return out.toOwnedSlice();
}

/// Build a Jupyter `display_data` content JSON object `{ "data": { <mime>: <data> }, "metadata": {}, "transient": {} }`.
/// For JSON MIME types (`application/json`, `*+json`), valid JSON payloads are emitted as native JSON values
/// so JupyterLab's interactive JSON viewer renders a collapsible tree instead of an escaped string.
pub fn buildDisplayDataJson(gpa: std.mem.Allocator, mime: []const u8, data: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const is_json_mime = std.mem.eql(u8, mime, "application/json") or std.mem.endsWith(u8, mime, "+json");

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("data");
    try jw.beginObject();
    try jw.objectField(mime);
    if (is_json_mime) {
        if (std.json.parseFromSlice(std.json.Value, gpa, data, .{})) |parsed_val| {
            var p = parsed_val;
            defer p.deinit();
            try jw.write(p.value);
        } else |_| {
            try jw.write(data);
        }
    } else {
        try jw.write(data);
    }
    try jw.endObject();
    try jw.objectField("metadata");
    try jw.beginObject();
    try jw.endObject();
    try jw.objectField("transient");
    try jw.beginObject();
    try jw.endObject();
    try jw.endObject();

    return out.toOwnedSlice();
}

/// Build a Jupyter `execute_result` content JSON object `{ "execution_count": N, "data": { "text/plain": <text> }, "metadata": {} }`.
pub fn buildExecuteResultJson(gpa: std.mem.Allocator, execution_count: u64, text_plain: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("execution_count");
    try jw.write(execution_count);
    try jw.objectField("data");
    try jw.beginObject();
    try jw.objectField("text/plain");
    try jw.write(text_plain);
    try jw.endObject();
    try jw.objectField("metadata");
    try jw.beginObject();
    try jw.endObject();
    try jw.endObject();

    return out.toOwnedSlice();
}

/// Zero-copy view over a received multipart wire message.
pub const WireMessageView = struct {
    identities: []const []const u8,
    signature: []const u8,
    header_json: []const u8,
    parent_header_json: []const u8,
    metadata_json: []const u8,
    content_json: []const u8,
    buffers: []const []const u8,

    pub fn parseAndVerify(frames: []const []const u8, key: []const u8) !WireMessageView {
        var delim_idx: ?usize = null;
        for (frames, 0..) |f, i| {
            if (std.mem.eql(u8, f, delimiter)) {
                delim_idx = i;
                break;
            }
        }
        const idx = delim_idx orelse return error.MissingDelimiter;
        if (idx + 6 > frames.len) return error.TruncatedWireMessage;

        const view: WireMessageView = .{
            .identities = frames[0..idx],
            .signature = frames[idx + 1],
            .header_json = frames[idx + 2],
            .parent_header_json = frames[idx + 3],
            .metadata_json = frames[idx + 4],
            .content_json = frames[idx + 5],
            .buffers = frames[idx + 6 ..],
        };

        if (!verifySignature(
            key,
            view.signature,
            view.header_json,
            view.parent_header_json,
            view.metadata_json,
            view.content_json,
        )) {
            return error.InvalidSignature;
        }
        return view;
    }
};

/// Compute lowercase 64-byte hex HMAC-SHA256 digest over Jupyter's 4 signed JSON frames.
pub fn computeSignatureHex(
    key: []const u8,
    header_json: []const u8,
    parent_header_json: []const u8,
    metadata_json: []const u8,
    content_json: []const u8,
) [64]u8 {
    var ctx = HmacSha256.init(key);
    ctx.update(header_json);
    ctx.update(parent_header_json);
    ctx.update(metadata_json);
    ctx.update(content_json);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    ctx.final(&mac);

    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&mac}) catch unreachable;
    return hex;
}

/// Constant-time HMAC-SHA256 signature verification.
/// Per Jupyter spec, an empty `key` disables signing and accepts any signature.
pub fn verifySignature(
    key: []const u8,
    provided_sig: []const u8,
    header_json: []const u8,
    parent_header_json: []const u8,
    metadata_json: []const u8,
    content_json: []const u8,
) bool {
    if (key.len == 0) return true;
    if (provided_sig.len != 64) return false;
    const expected = computeSignatureHex(key, header_json, parent_header_json, metadata_json, content_json);
    return std.crypto.timing_safe.eql([64]u8, expected, provided_sig[0..64].*);
}

/// Generate a cryptographically random RFC 4122 UUIDv4 string without heap allocation.
pub fn generateUuidV4(io: Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    io.randomSecure(&bytes) catch {
        io.random(&bytes);
    };
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122 variant

    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(
        &out,
        "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
        .{
            bytes[0],  bytes[1],  bytes[2],  bytes[3],
            bytes[4],  bytes[5],  bytes[6],  bytes[7],
            bytes[8],  bytes[9],  bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
        },
    ) catch unreachable;
    return out;
}

/// Format current UTC wall-clock time as ISO-8601 (`YYYY-MM-DDTHH:MM:SS.ffffffZ`).
pub fn formatUtcIso8601(io: Io) [27]u8 {
    const raw_ns = Io.Clock.real.now(io).nanoseconds;
    const clamped_ns: u128 = if (raw_ns < 0) 0 else @intCast(raw_ns);
    const total_secs: u64 = @intCast(clamped_ns / std.time.ns_per_s);
    const micros: u32 = @intCast((clamped_ns % std.time.ns_per_s) / std.time.ns_per_us);

    const es: std.time.epoch.EpochSeconds = .{ .secs = total_secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    var out: [27]u8 = undefined;
    _ = std.fmt.bufPrint(
        &out,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z",
        .{
            yd.year,
            md.month.numeric(),
            @as(u8, md.day_index) + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
            micros,
        },
    ) catch unreachable;
    return out;
}

pub fn stringifyJson(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return out.toOwnedSlice();
}

pub fn buildHeaderJson(
    gpa: std.mem.Allocator,
    io: Io,
    session: []const u8,
    username: []const u8,
    msg_type: []const u8,
) ![]u8 {
    const msg_id = generateUuidV4(io);
    const date = formatUtcIso8601(io);
    return stringifyJson(gpa, Header{
        .msg_id = &msg_id,
        .session = session,
        .username = username,
        .date = &date,
        .msg_type = msg_type,
        .version = protocol_version,
    });
}

/// Pre-assembled wire frame slice vector referencing borrowed payloads + in-place signature.
/// Must be initialized via `init` at its final memory address so `frames` can safely borrow `sig_buf`.
pub const SignedWireFrames = struct {
    sig_buf: [64]u8 = undefined,
    frames: [][]const u8 = &.{},

    pub fn init(
        self: *SignedWireFrames,
        gpa: std.mem.Allocator,
        identities: []const []const u8,
        key: []const u8,
        header_json: []const u8,
        parent_header_json: []const u8,
        metadata_json: []const u8,
        content_json: []const u8,
    ) !void {
        self.frames = try gpa.alloc([]const u8, identities.len + 6);
        for (identities, 0..) |id, i| {
            self.frames[i] = id;
        }
        const base = identities.len;
        self.frames[base] = delimiter;
        if (key.len > 0) {
            self.sig_buf = computeSignatureHex(key, header_json, parent_header_json, metadata_json, content_json);
            self.frames[base + 1] = &self.sig_buf;
        } else {
            self.frames[base + 1] = "";
        }
        self.frames[base + 2] = header_json;
        self.frames[base + 3] = parent_header_json;
        self.frames[base + 4] = metadata_json;
        self.frames[base + 5] = content_json;
    }

    pub fn deinit(self: *SignedWireFrames, gpa: std.mem.Allocator) void {
        gpa.free(self.frames);
        self.frames = &.{};
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "parseConnectionJson validates ports and transport" {
    const gpa = std.testing.allocator;
    const raw =
        \\{
        \\  "shell_port": 55501,
        \\  "iopub_port": 55502,
        \\  "stdin_port": 55503,
        \\  "control_port": 55504,
        \\  "hb_port": 55505,
        \\  "ip": "127.0.0.1",
        \\  "key": "secret-key",
        \\  "transport": "tcp",
        \\  "signature_scheme": "hmac-sha256",
        \\  "kernel_name": "zig"
        \\}
    ;
    var parsed = try parseConnectionJson(gpa, raw);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("127.0.0.1", parsed.value.ip);
    try std.testing.expectEqual(@as(u16, 55501), parsed.value.shell_port);
    try std.testing.expectEqual(@as(u16, 55505), parsed.value.hb_port);
}

test "HMAC-SHA256 matches RFC 4231 and rejects tampered frames" {
    const rfc = computeSignatureHex("Jefe", "what do ya ", "want for ", "nothing", "?");
    try std.testing.expectEqualStrings(
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
        &rfc,
    );

    const gpa = std.testing.allocator;
    const key = "test-secret-key";
    var signed: SignedWireFrames = .{};
    try signed.init(
        gpa,
        &.{"id-1"},
        key,
        "{\"msg_type\":\"execute_request\"}",
        "{}",
        "{}",
        "{\"code\":\"1+1\"}",
    );
    defer signed.deinit(gpa);

    const view = try WireMessageView.parseAndVerify(signed.frames, key);
    try std.testing.expectEqual(@as(usize, 1), view.identities.len);
    try std.testing.expectEqualStrings("id-1", view.identities[0]);
    try std.testing.expectEqualStrings("{\"code\":\"1+1\"}", view.content_json);

    // Tamper signature -> must reject
    signed.sig_buf[0] = if (signed.sig_buf[0] == 'a') 'b' else 'a';
    try std.testing.expectError(error.InvalidSignature, WireMessageView.parseAndVerify(signed.frames, key));

    // Empty key disables signature check per Jupyter spec
    _ = try WireMessageView.parseAndVerify(signed.frames, "");
}

test "UUIDv4 and UTC ISO-8601 formatters" {
    const io = std.testing.io;
    const uuid1 = generateUuidV4(io);
    const uuid2 = generateUuidV4(io);
    try std.testing.expectEqual(@as(u8, '-'), uuid1[8]);
    try std.testing.expectEqual(@as(u8, '4'), uuid1[14]);
    try std.testing.expect(!std.mem.eql(u8, &uuid1, &uuid2));

    const ts = formatUtcIso8601(io);
    try std.testing.expectEqual(@as(u8, '-'), ts[4]);
    try std.testing.expectEqual(@as(u8, 'T'), ts[10]);
    try std.testing.expectEqual(@as(u8, 'Z'), ts[26]);
}

test "buildDisplayDataJson emits native JSON for application/json and strings for text/html" {
    const gpa = std.testing.allocator;

    const html_json = try buildDisplayDataJson(gpa, "text/html", "<b>hi</b>");
    defer gpa.free(html_json);
    try std.testing.expect(std.mem.indexOf(u8, html_json, "\"text/html\":\"<b>hi</b>\"") != null);

    const obj_json = try buildDisplayDataJson(gpa, "application/json", "{\"a\":1,\"b\":[true,false]}");
    defer gpa.free(obj_json);
    try std.testing.expect(std.mem.indexOf(u8, obj_json, "\"application/json\":{\"a\":1,\"b\":[true,false]}") != null);

    const insp_found = try buildInspectReplyJson(gpa, true, "Point: struct");
    defer gpa.free(insp_found);
    try std.testing.expect(std.mem.indexOf(u8, insp_found, "\"found\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, insp_found, "\"text/plain\":\"Point: struct\"") != null);

    const insp_miss = try buildInspectReplyJson(gpa, false, null);
    defer gpa.free(insp_miss);
    try std.testing.expect(std.mem.indexOf(u8, insp_miss, "\"found\":false") != null);
}
