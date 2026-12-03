//! Phase 5 In-Process Zig 0.17.1 Completion & Hover Inspection Engine.
//!
//! Provides sub-millisecond `complete_request` and `inspect_request` responses directly
//! from Zig's in-process `std.zig.Tokenizer` / `std.zig.Ast` and the live `SessionState`
//! without requiring external language servers (ZLS does not yet support Zig 0.17.1's
//! build-system split).
//!
//! Capabilities:
//!   - Session declarations (`struct`, `enum`, `union`, `fn`, `const`) & live/stale variables
//!   - AST-powered dot completion on structs, enums, unions, and typed/inferred variables (`p.`, `Point.`)
//!   - `rt.` kernel runtime helpers, `std.` / `std.mem.` / `std.math.` / `std.fmt.` / `std.debug.` / `std.Io.`
//!   - Zig 0.17.1 `@builtins`, keywords, primitive types, local cell symbols, and `%`/`%%` magics
//!   - Proper UTF-8 <-> Unicode codepoint cursor conversion per Jupyter Messaging Spec v5.5

const std = @import("std");
const Io = std.Io;
const session = @import("session.zig");

pub const CompleteResult = struct {
    matches: [][]u8,
    cursor_start: usize, // Unicode codepoint index
    cursor_end: usize, // Unicode codepoint index

    pub fn deinit(self: *CompleteResult, gpa: std.mem.Allocator) void {
        for (self.matches) |m| gpa.free(m);
        gpa.free(self.matches);
        self.matches = &.{};
    }
};

pub const InspectResult = struct {
    found: bool,
    text_plain: ?[]u8,

    pub fn deinit(self: *InspectResult, gpa: std.mem.Allocator) void {
        if (self.text_plain) |t| gpa.free(t);
        self.text_plain = null;
        self.found = false;
    }
};

const DocEntry = struct {
    name: []const u8,
    sig: []const u8,
    doc: []const u8,
};

const magic_docs = [_]DocEntry{
    .{ .name = "%vars", .sig = "%vars", .doc = "List all persisted prelude declarations and worker variable slots (live/stale/lost)." },
    .{ .name = "%reset", .sig = "%reset", .doc = "Clear all persisted session declarations and worker variable slots in place." },
    .{ .name = "%time", .sig = "%time [expr_or_code]", .doc = "Show last cell's per-stage timings, or time inline Zig code (parse/compile/copy/run/total)." },
    .{ .name = "%flags", .sig = "%flags [--reset | -Doptimize=fast|safe|small|debug | -freference-trace[=N] | -fno-reference-trace | -Dcpu=<cpu>]", .doc = "Inspect or configure compiler optimization mode and extra build flags for the session." },
    .{ .name = "%fmt", .sig = "%fmt [zig_code]", .doc = "Format inline Zig code (or persisted prelude declarations when called with no args) via `zig fmt`." },
    .{ .name = "%%time", .sig = "%%time", .doc = "Cell magic: execute this cell and print per-stage timing breakdown (parse, compile, copy, run, total)." },
    .{ .name = "%%release", .sig = "%%release [fast|safe|small]", .doc = "Cell magic: compile & run this cell optimized (`-O fast` by default) in an isolated build without disturbing the warm Debug daemon." },
    .{ .name = "%%fmt", .sig = "%%fmt", .doc = "Cell magic: format the Zig source below using `zig fmt --stdin`." },
};

const rt_docs = [_]DocEntry{
    .{ .name = "print", .sig = "pub fn print(comptime fmt: []const u8, args: anytype) void", .doc = "Format and write text to Jupyter stdout (buffered; auto-flushed on newline and cell exit)." },
    .{ .name = "eprint", .sig = "pub fn eprint(comptime fmt: []const u8, args: anytype) void", .doc = "Format and write text to Jupyter stderr." },
    .{ .name = "writeStdout", .sig = "pub fn writeStdout(bytes: []const u8) void", .doc = "Write raw bytes to Jupyter stdout." },
    .{ .name = "writeStderr", .sig = "pub fn writeStderr(bytes: []const u8) void", .doc = "Write raw bytes to Jupyter stderr." },
    .{ .name = "flush", .sig = "pub fn flush() void", .doc = "Immediately flush buffered stdout bytes to the notebook frontend." },
    .{ .name = "display", .sig = "pub fn display(mime: []const u8, data: []const u8) void", .doc = "Publish a Jupyter display_data message with an arbitrary MIME type." },
    .{ .name = "displayHtml", .sig = "pub fn displayHtml(html: []const u8) void", .doc = "Render an HTML snippet inline (`text/html`)." },
    .{ .name = "displayHtmlFmt", .sig = "pub fn displayHtmlFmt(comptime fmt: []const u8, args: anytype) void", .doc = "Format and render an HTML snippet inline (`text/html`)." },
    .{ .name = "displayMarkdown", .sig = "pub fn displayMarkdown(md: []const u8) void", .doc = "Render Markdown inline (`text/markdown`)." },
    .{ .name = "displayMarkdownFmt", .sig = "pub fn displayMarkdownFmt(comptime fmt: []const u8, args: anytype) void", .doc = "Format and render Markdown inline (`text/markdown`)." },
    .{ .name = "displaySvg", .sig = "pub fn displaySvg(svg: []const u8) void", .doc = "Render inline SVG vector graphics (`image/svg+xml`)." },
    .{ .name = "displayJson", .sig = "pub fn displayJson(json_bytes: []const u8) void", .doc = "Render a JSON value in Jupyter's interactive JSON tree viewer (`application/json`)." },
    .{ .name = "displayLatex", .sig = "pub fn displayLatex(tex: []const u8) void", .doc = "Render LaTeX math inline (`text/latex`)." },
    .{ .name = "displayText", .sig = "pub fn displayText(text: []const u8) void", .doc = "Render plain text as a display_data block (`text/plain`)." },
    .{ .name = "displayPng", .sig = "pub fn displayPng(raw_png_bytes: []const u8) void", .doc = "Base64-encode raw PNG bytes and display the image inline (`image/png`)." },
    .{ .name = "displayPngBase64", .sig = "pub fn displayPngBase64(b64: []const u8) void", .doc = "Display pre-encoded base64 PNG data inline (`image/png`)." },
    .{ .name = "show", .sig = "pub fn show(value: anytype) void", .doc = "Format any Zig value and publish it as Jupyter Out[N] (`execute_result`)." },
    .{ .name = "showText", .sig = "pub fn showText(text: []const u8) void", .doc = "Publish raw text/plain as Jupyter Out[N] (`execute_result`)." },
    .{ .name = "slot", .sig = "pub fn slot(comptime T: type, name: []const u8) SlotError!SlotHandle(T)", .doc = "Look up or allocate a persistent named value slot in the isolated worker process." },
    .{ .name = "slotInit", .sig = "pub fn slotInit(comptime T: type, name: []const u8, default_value: T) SlotError!*T", .doc = "Look up a persistent worker slot, initializing it only on first creation." },
    .{ .name = "slotReset", .sig = "pub fn slotReset(comptime T: type, name: []const u8, value: T) SlotError!*T", .doc = "Create or overwrite a persistent worker slot with a new value and type." },
    .{ .name = "slotExisting", .sig = "pub fn slotExisting(comptime T: type, name: []const u8) SlotError!*T", .doc = "Look up an existing persistent worker slot without creating it." },
    .{ .name = "typeHash", .sig = "pub fn typeHash(comptime T: type) u64", .doc = "Compute a deep comptime structural layout hash for any Zig type." },
    .{ .name = "input", .sig = "pub fn input(buf: []u8, prompt: []const u8) InputError![]const u8", .doc = "Prompt the Jupyter user for a line of text over the stdin channel." },
    .{ .name = "inputPassword", .sig = "pub fn inputPassword(buf: []u8, prompt: []const u8) InputError![]const u8", .doc = "Prompt the Jupyter user for masked password input over the stdin channel." },
};

const builtin_docs = [_]DocEntry{
    .{ .name = "@import", .sig = "@import(comptime target: []const u8) type", .doc = "Import a Zig module or file by name or path." },
    .{ .name = "@embedFile", .sig = "@embedFile(comptime path: []const u8) *const [N:0]u8", .doc = "Embed a file's contents at compile time." },
    .{ .name = "@as", .sig = "@as(comptime T: type, expression) T", .doc = "Perform explicit type coercion to type T." },
    .{ .name = "@intCast", .sig = "@intCast(int: anytype) anytype", .doc = "Convert an integer to another integer type, safety-checked in Debug/ReleaseSafe." },
    .{ .name = "@floatCast", .sig = "@floatCast(value: anytype) anytype", .doc = "Convert a floating-point value to another float type." },
    .{ .name = "@floatFromInt", .sig = "@floatFromInt(int: anytype) anytype", .doc = "Convert an integer to a floating-point number." },
    .{ .name = "@intFromFloat", .sig = "@intFromFloat(float: anytype) anytype", .doc = "Truncate a floating-point number toward zero into an integer." },
    .{ .name = "@ptrCast", .sig = "@ptrCast(value: anytype) anytype", .doc = "Convert a pointer from one type to another." },
    .{ .name = "@alignCast", .sig = "@alignCast(ptr: anytype) anytype", .doc = "Increase pointer alignment with a runtime safety check." },
    .{ .name = "@bitCast", .sig = "@bitCast(value: anytype) anytype", .doc = "Reinterpret the bits of a value as another type of equal bit size." },
    .{ .name = "@truncate", .sig = "@truncate(integer: anytype) anytype", .doc = "Truncate bits from an integer to a smaller integer type." },
    .{ .name = "@TypeOf", .sig = "@TypeOf(...) type", .doc = "Return the peer-resolved comptime type of one or more expressions." },
    .{ .name = "@typeInfo", .sig = "@typeInfo(comptime T: type) std.builtin.Type", .doc = "Reflect on a Zig type at compile time." },
    .{ .name = "@typeName", .sig = "@typeName(comptime T: type) *const [N:0]u8", .doc = "Return the comptime string name of type T." },
    .{ .name = "@sizeOf", .sig = "@sizeOf(comptime T: type) comptime_int", .doc = "Return the byte size of type T including trailing alignment padding." },
    .{ .name = "@alignOf", .sig = "@alignOf(comptime T: type) comptime_int", .doc = "Return the required alignment in bytes of type T." },
    .{ .name = "@bitSizeOf", .sig = "@bitSizeOf(comptime T: type) comptime_int", .doc = "Return the exact bit size of type T." },
    .{ .name = "@offsetOf", .sig = "@offsetOf(comptime T: type, comptime field_name: []const u8) comptime_int", .doc = "Return the byte offset of a struct field." },
    .{ .name = "@hasDecl", .sig = "@hasDecl(comptime Container: type, comptime name: []const u8) bool", .doc = "Check whether a container declares a symbol." },
    .{ .name = "@hasField", .sig = "@hasField(comptime Container: type, comptime name: []const u8) bool", .doc = "Check whether a struct/union/enum has a named field." },
    .{ .name = "@field", .sig = "@field(lhs: anytype, comptime field_name: []const u8) anytype", .doc = "Access a struct field or container declaration by comptime string name." },
    .{ .name = "@fieldParentPtr", .sig = "@fieldParentPtr(comptime field_name: []const u8, field_ptr: anytype) anytype", .doc = "Recover a pointer to the enclosing struct from a pointer to one of its fields." },
    .{ .name = "@errorName", .sig = "@errorName(err: anyerror) [:0]const u8", .doc = "Return the string name of an error value." },
    .{ .name = "@tagName", .sig = "@tagName(value: anytype) [:0]const u8", .doc = "Return the string name of an enum or tagged union's active tag." },
    .{ .name = "@intFromEnum", .sig = "@intFromEnum(enum_or_tagged_union: anytype) anytype", .doc = "Convert an enum value to its underlying integer tag." },
    .{ .name = "@enumFromInt", .sig = "@enumFromInt(integer: anytype) anytype", .doc = "Convert an integer tag to an enum value." },
    .{ .name = "@intFromBool", .sig = "@intFromBool(value: bool) u1", .doc = "Convert false -> 0 and true -> 1." },
    .{ .name = "@intFromPtr", .sig = "@intFromPtr(value: anytype) usize", .doc = "Convert a pointer to its numeric memory address." },
    .{ .name = "@ptrFromInt", .sig = "@ptrFromInt(address: usize) anytype", .doc = "Convert a numeric memory address to a pointer." },
    .{ .name = "@sqrt", .sig = "@sqrt(value: anytype) @TypeOf(value)", .doc = "Compute the square root of a floating-point scalar or vector." },
    .{ .name = "@sin", .sig = "@sin(value: anytype) @TypeOf(value)", .doc = "Compute the sine (radians) of a float scalar or vector." },
    .{ .name = "@cos", .sig = "@cos(value: anytype) @TypeOf(value)", .doc = "Compute the cosine (radians) of a float scalar or vector." },
    .{ .name = "@tan", .sig = "@tan(value: anytype) @TypeOf(value)", .doc = "Compute the tangent (radians) of a float scalar or vector." },
    .{ .name = "@exp", .sig = "@exp(value: anytype) @TypeOf(value)", .doc = "Compute e^x for a float scalar or vector." },
    .{ .name = "@log", .sig = "@log(value: anytype) @TypeOf(value)", .doc = "Compute the natural logarithm ln(x)." },
    .{ .name = "@abs", .sig = "@abs(value: anytype) anytype", .doc = "Compute the absolute value of an integer or float." },
    .{ .name = "@min", .sig = "@min(...) anytype", .doc = "Return the minimum of two or more values." },
    .{ .name = "@max", .sig = "@max(...) anytype", .doc = "Return the maximum of two or more values." },
    .{ .name = "@divTrunc", .sig = "@divTrunc(numerator, denominator)", .doc = "Integer division rounding toward zero." },
    .{ .name = "@divFloor", .sig = "@divFloor(numerator, denominator)", .doc = "Integer division rounding toward negative infinity." },
    .{ .name = "@divExact", .sig = "@divExact(numerator, denominator)", .doc = "Exact division asserting remainder is zero." },
    .{ .name = "@mod", .sig = "@mod(numerator, denominator)", .doc = "Euclidean modulus (always non-negative for positive denominator)." },
    .{ .name = "@rem", .sig = "@rem(numerator, denominator)", .doc = "Remainder matching @divTrunc." },
    .{ .name = "@splat", .sig = "@splat(scalar: anytype) anytype", .doc = "Create an array or vector filled with a single scalar value." },
    .{ .name = "@memcpy", .sig = "@memcpy(noalias dest, noalias source) void", .doc = "Copy bytes from source slice/pointer into non-overlapping dest." },
    .{ .name = "@memset", .sig = "@memset(dest, elem) void", .doc = "Fill every element of dest with elem." },
    .{ .name = "@memmove", .sig = "@memmove(dest, source) void", .doc = "Copy elements between potentially overlapping slices." },
    .{ .name = "@compileError", .sig = "@compileError(comptime msg: []const u8) noreturn", .doc = "Trigger a compile error with the given message." },
    .{ .name = "@compileLog", .sig = "@compileLog(...) void", .doc = "Print comptime values and fail compilation for debugging." },
    .{ .name = "@panic", .sig = "@panic(message: []const u8) noreturn", .doc = "Invoke the active panic handler immediately." },
    .{ .name = "@This", .sig = "@This() type", .doc = "Return the innermost enclosing struct, enum, or union type." },
    .{ .name = "@src", .sig = "@src() std.builtin.SourceLocation", .doc = "Return file, function, line, and column of the call site." },
    .{ .name = "@clz", .sig = "@clz(operand: anytype)", .doc = "Count leading zero bits." },
    .{ .name = "@ctz", .sig = "@ctz(operand: anytype)", .doc = "Count trailing zero bits." },
    .{ .name = "@popCount", .sig = "@popCount(operand: anytype)", .doc = "Count set (1) bits." },
    .{ .name = "@byteSwap", .sig = "@byteSwap(operand: anytype)", .doc = "Reverse byte order of an integer." },
    .{ .name = "@bitReverse", .sig = "@bitReverse(integer: anytype)", .doc = "Reverse bit order of an integer." },
    .{ .name = "@errorReturnTrace", .sig = "@errorReturnTrace() ?*std.builtin.StackTrace", .doc = "Return the active error return trace pointer, if available." },
};

const std_modules = [_][]const u8{
    "ArrayList",       "ArrayListUnmanaged", "AutoHashMap",   "AutoHashMapUnmanaged",
    "Build",           "DynLib",             "Io",            "MultiArrayList",
    "PriorityQueue",   "Progress",           "Random",        "SegmentedList",
    "StaticBitSet",    "StringHashMap",      "Thread",        "ascii",
    "atomic",          "base64",             "bit_set",       "builtin",
    "c",               "compress",           "crypto",        "debug",
    "enums",           "fmt",                "fs",            "hash",
    "heap",            "http",               "json",          "leb",
    "log",             "math",               "mem",           "meta",
    "net",             "os",                 "posix",         "process",
    "rand",            "simd",               "sort",          "start",
    "tar",             "testing",            "time",          "unicode",
    "uri",             "zig",
};

const std_mem_members = [_][]const u8{
    "Allocator",      "Alignment",      "asBytes",           "bytesAsSlice",
    "copyBackwards",  "copyForwards",   "doNotOptimizeAway", "endsWith",
    "eql",            "indexOf",        "indexOfScalar",     "lastIndexOf",
    "lastIndexOfScalar", "readInt",     "reverse",           "sort",
    "splitScalar",    "splitSequence",  "startsWith",        "swap",
    "tokenizeAny",    "tokenizeScalar", "trim",              "trimEnd",
    "trimStart",      "writeInt",       "zeroes",
};

const std_math_members = [_][]const u8{
    "abs",         "acos",          "approxEqAbs",   "approxEqRel",
    "asin",        "atan",          "atan2",         "ceil",
    "ceilPowerOfTwo", "clamp",      "cos",           "divCeil",
    "divFloor",    "e",             "exp",           "floor",
    "gcd",         "inf",           "isFinite",      "isInf",
    "isNan",       "isPowerOfTwo",  "lcm",           "lerp",
    "log",         "log10",         "log2",          "maxInt",
    "minInt",      "nan",           "order",         "pi",
    "pow",         "round",         "sin",           "sqrt",
    "tan",         "tau",           "trunc",
};

const std_fmt_members = [_][]const u8{
    "allocPrint",   "allocPrintZ", "bufPrint",      "bufPrintZ",
    "bytesToHex",   "comptimePrint", "count",       "hexToBytes",
    "parseFloat",   "parseInt",    "parseUnsigned",
};

const std_debug_members = [_][]const u8{
    "assert", "dumpCurrentStackTrace", "dumpErrorReturnTrace", "hexDump", "panic", "print",
};

const std_io_members = [_][]const u8{
    "Clock", "Condition", "Dir", "File", "Mutex", "Queue", "Reader", "Threaded", "Writer", "net",
};

const zig_keywords_and_types = [_][]const u8{
    "and",        "anyerror",   "anyopaque",  "bool",       "break",
    "c_char",     "c_int",      "c_uint",     "catch",      "comptime",
    "const",      "continue",   "defer",      "else",       "enum",
    "errdefer",   "error",      "export",     "extern",     "f128",
    "f16",        "f32",        "f64",        "false",      "fn",
    "for",        "i128",       "i16",        "i32",        "i64",
    "i8",         "if",         "inline",     "isize",      "noreturn",
    "null",       "or",         "orelse",     "packed",     "pub",
    "return",     "rt",         "std",        "struct",     "switch",
    "test",       "threadlocal","true",       "try",        "type",
    "u128",       "u16",        "u32",        "u64",        "u8",
    "undefined",  "union",      "unreachable","usize",      "var",
    "void",       "while",
};

/// Convert a Jupyter Unicode codepoint index into a UTF-8 byte offset (clamped to `utf8.len`).
pub fn codepointToByteOffset(utf8: []const u8, target_cp: usize) usize {
    var cp: usize = 0;
    var i: usize = 0;
    while (i < utf8.len and cp < target_cp) : (cp += 1) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
        i = @min(utf8.len, i + seq_len);
    }
    return i;
}

/// Convert a UTF-8 byte offset into a Jupyter Unicode codepoint index.
pub fn byteOffsetToCodepoint(utf8: []const u8, byte_off: usize) usize {
    const limit = @min(byte_off, utf8.len);
    var cp: usize = 0;
    var i: usize = 0;
    while (i < limit) : (cp += 1) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
        i = @min(limit, i + seq_len);
    }
    return cp;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn appendUniqueMatching(
    gpa: std.mem.Allocator,
    matches: *std.ArrayList([]u8),
    candidate: []const u8,
    prefix: []const u8,
) !void {
    if (!std.mem.startsWith(u8, candidate, prefix)) return;
    for (matches.items) |existing| {
        if (std.mem.eql(u8, existing, candidate)) return;
    }
    try matches.append(gpa, try gpa.dupe(u8, candidate));
}

fn sortStringSlices(items: [][]u8) void {
    std.mem.sort([]u8, items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

const ContainerMember = struct {
    name: []u8,
    signature: []u8,

    fn deinit(self: *ContainerMember, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.signature);
    }
};

/// Parse a container declaration (`pub const Point = struct { ... };`) with `std.zig.Ast`
/// and extract all field names/types and nested declarations (methods/constants).
fn extractContainerMembersFromSource(
    gpa: std.mem.Allocator,
    decl_source: []const u8,
) ![]ContainerMember {
    const src_z = try gpa.dupeSentinel(u8, decl_source, 0);
    defer gpa.free(src_z);

    var tree = try std.zig.Ast.parse(gpa, src_z, .{});
    defer tree.deinit(gpa);

    var members: std.ArrayList(ContainerMember) = .empty;
    errdefer {
        for (members.items) |*m| m.deinit(gpa);
        members.deinit(gpa);
    }

    const tags = tree.nodes.items(.tag);
    for (0..tags.len) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        switch (tags[raw_idx]) {
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            => {
                var cbuf: [2]std.zig.Ast.Node.Index = undefined;
                const cd = tree.fullContainerDecl(&cbuf, node) orelse continue;
                for (cd.ast.members) |member_node| {
                    switch (tree.nodeTag(member_node)) {
                        .container_field, .container_field_init, .container_field_align => {
                            const cf = tree.fullContainerField(member_node) orelse continue;
                            const fname = tree.tokenSlice(cf.ast.main_token);
                            const slice = nodeSourceSlice(&tree, src_z, member_node);
                            try appendMemberUnique(gpa, &members, fname, std.mem.trim(u8, slice, " \t\r\n,"));
                        },
                        .fn_decl => {
                            var pbuf: [1]std.zig.Ast.Node.Index = undefined;
                            const proto = tree.fullFnProto(&pbuf, member_node) orelse continue;
                            const name_tok = proto.name_token orelse continue;
                            const fname = tree.tokenSlice(name_tok);
                            const sig = extractFnSignature(&tree, src_z, member_node);
                            try appendMemberUnique(gpa, &members, fname, sig);
                        },
                        .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
                            const vd = tree.fullVarDecl(member_node) orelse continue;
                            const name_tok = vd.ast.mut_token + 1;
                            const vname = tree.tokenSlice(name_tok);
                            const slice = nodeSourceSlice(&tree, src_z, member_node);
                            try appendMemberUnique(gpa, &members, vname, std.mem.trim(u8, slice, " \t\r\n;"));
                        },
                        else => {},
                    }
                }
                break; // inspect outermost container of this declaration
            },
            else => {},
        }
    }

    return members.toOwnedSlice(gpa);
}

fn appendMemberUnique(
    gpa: std.mem.Allocator,
    members: *std.ArrayList(ContainerMember),
    name: []const u8,
    sig: []const u8,
) !void {
    for (members.items) |m| {
        if (std.mem.eql(u8, m.name, name)) return;
    }
    const n_copy = try gpa.dupe(u8, name);
    errdefer gpa.free(n_copy);
    const s_copy = try gpa.dupe(u8, sig);
    try members.append(gpa, .{ .name = n_copy, .signature = s_copy });
}

fn nodeSourceSlice(tree: *const std.zig.Ast, src_z: [:0]const u8, node: std.zig.Ast.Node.Index) []const u8 {
    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    const start = tree.tokenStart(first_tok);
    const end = tree.tokenStart(last_tok) + tree.tokenSlice(last_tok).len;
    return src_z[start..end];
}

fn extractFnSignature(tree: *const std.zig.Ast, src_z: [:0]const u8, fn_node: std.zig.Ast.Node.Index) []const u8 {
    const full = nodeSourceSlice(tree, src_z, fn_node);
    if (std.mem.indexOfScalar(u8, full, '{')) |brace_idx| {
        return std.mem.trim(u8, full[0..brace_idx], " \t\r\n");
    }
    return std.mem.trim(u8, full, " \t\r\n");
}

const LocalSym = struct {
    name: []const u8,
    type_hint: ?[]const u8,
    line_text: []const u8,
};

/// Scan `code` for local `var`, `const`, and `fn` declarations.
fn scanLocalSymbols(gpa: std.mem.Allocator, code: []const u8) ![]LocalSym {
    const code_z = try gpa.dupeSentinel(u8, code, 0);
    defer gpa.free(code_z);

    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(gpa);
    var tok = std.zig.Tokenizer.init(code_z);
    while (true) {
        const t = tok.next();
        try tokens.append(gpa, t);
        if (t.tag == .eof) break;
    }

    var out: std.ArrayList(LocalSym) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i + 1 < tokens.items.len and tokens.items[i].tag != .eof) : (i += 1) {
        const t = tokens.items[i];
        if ((t.tag == .keyword_const or t.tag == .keyword_var or t.tag == .keyword_fn) and
            tokens.items[i + 1].tag == .identifier)
        {
            const name_tok = tokens.items[i + 1];
            const name = code[name_tok.loc.start..name_tok.loc.end];

            // Extract containing line for hover display
            const line_start = if (std.mem.lastIndexOfScalar(u8, code[0..t.loc.start], '\n')) |nl| nl + 1 else 0;
            const line_end = if (std.mem.indexOfScalarPos(u8, code, name_tok.loc.end, '\n')) |nl| nl else code.len;
            const line_text = std.mem.trim(u8, code[line_start..line_end], " \t\r");

            var type_hint: ?[]const u8 = null;
            if (t.tag != .keyword_fn) {
                if (i + 3 < tokens.items.len and tokens.items[i + 2].tag == .colon and tokens.items[i + 3].tag == .identifier) {
                    const tt = tokens.items[i + 3];
                    type_hint = code[tt.loc.start..tt.loc.end];
                } else if (i + 3 < tokens.items.len and tokens.items[i + 2].tag == .equal and tokens.items[i + 3].tag == .identifier) {
                    const rhs = tokens.items[i + 3];
                    type_hint = code[rhs.loc.start..rhs.loc.end];
                }
            }

            try out.append(gpa, .{
                .name = name,
                .type_hint = type_hint,
                .line_text = line_text,
            });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Strip pointer/optional wrappers (`*Point`, `?Point`, `*const Point`) to find the base type identifier.
fn unwrapBaseTypeName(raw: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    while (s.len > 0) {
        if (s[0] == '*' or s[0] == '?') {
            s = std.mem.trimStart(u8, s[1..], " \t");
        } else if (std.mem.startsWith(u8, s, "const ") or std.mem.startsWith(u8, s, "const\t")) {
            s = std.mem.trimStart(u8, s["const".len..], " \t");
        } else {
            break;
        }
    }
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return null;
    var end: usize = 1;
    while (end < s.len and isIdentChar(s[end])) : (end += 1) {}
    return s[0..end];
}

/// Resolve the source declaration of a container type given a receiver name (`Point` or `p`).
fn resolveReceiverDecl(
    sess: *const session.SessionState,
    locals: []const LocalSym,
    receiver: []const u8,
) ?*const session.DeclEntry {
    // 1. Direct container declaration name (e.g. `Point.` or `Color.`)
    for (sess.decls.items) |*d| {
        if (std.mem.eql(u8, d.name, receiver)) return d;
    }

    // 2. Persisted session variable (`var p: Point = ...` or `var p = Point{ ... }`)
    for (sess.vars.items) |v| {
        if (!std.mem.eql(u8, v.name, receiver)) continue;
        if (v.type_expr) |te| {
            if (unwrapBaseTypeName(te)) |base| {
                for (sess.decls.items) |*d| {
                    if (std.mem.eql(u8, d.name, base)) return d;
                }
            }
        }
        if (unwrapBaseTypeName(v.init_expr)) |base| {
            for (sess.decls.items) |*d| {
                if (std.mem.eql(u8, d.name, base)) return d;
            }
        }
    }

    // 3. Local variable in current cell (`const pt = Point{ ... }`)
    for (locals) |loc| {
        if (!std.mem.eql(u8, loc.name, receiver)) continue;
        if (loc.type_hint) |th| {
            for (sess.decls.items) |*d| {
                if (std.mem.eql(u8, d.name, th)) return d;
            }
        }
    }

    return null;
}

/// Compute Jupyter `complete_reply` matches for `code` at Unicode codepoint `cursor_pos`.
pub fn complete(
    gpa: std.mem.Allocator,
    sess: *const session.SessionState,
    code: []const u8,
    cursor_pos: usize,
) !CompleteResult {
    const cursor_byte = codepointToByteOffset(code, cursor_pos);

    var matches: std.ArrayList([]u8) = .empty;
    errdefer {
        for (matches.items) |m| gpa.free(m);
        matches.deinit(gpa);
    }

    // Scan identifier fragment immediately left of cursor
    var tok_start = cursor_byte;
    while (tok_start > 0 and isIdentChar(code[tok_start - 1])) : (tok_start -= 1) {}

    // Case 1: Magic prefix (`%...` or `%%...`)
    if (tok_start > 0 and code[tok_start - 1] == '%') {
        var magic_start = tok_start - 1;
        if (magic_start > 0 and code[magic_start - 1] == '%') magic_start -= 1;
        const prefix = code[magic_start..cursor_byte];
        for (magic_docs) |md| {
            try appendUniqueMatching(gpa, &matches, md.name, prefix);
        }
        sortStringSlices(matches.items);
        return .{
            .matches = try matches.toOwnedSlice(gpa),
            .cursor_start = byteOffsetToCodepoint(code, magic_start),
            .cursor_end = byteOffsetToCodepoint(code, cursor_byte),
        };
    }

    // Case 2: Builtin prefix (`@...`)
    if (tok_start > 0 and code[tok_start - 1] == '@') {
        const b_start = tok_start - 1;
        const prefix = code[b_start..cursor_byte];
        for (builtin_docs) |bd| {
            try appendUniqueMatching(gpa, &matches, bd.name, prefix);
        }
        sortStringSlices(matches.items);
        return .{
            .matches = try matches.toOwnedSlice(gpa),
            .cursor_start = byteOffsetToCodepoint(code, b_start),
            .cursor_end = byteOffsetToCodepoint(code, cursor_byte),
        };
    }

    const prefix = code[tok_start..cursor_byte];
    const locals = try scanLocalSymbols(gpa, code);
    defer gpa.free(locals);

    // Case 3: Dot member completion (`<receiver>.<prefix>` or `std.<submod>.<prefix>`)
    if (tok_start > 0 and code[tok_start - 1] == '.') {
        const dot_idx = tok_start - 1;
        var recv_end = dot_idx;
        while (recv_end > 0 and (code[recv_end - 1] == ' ' or code[recv_end - 1] == '\t')) : (recv_end -= 1) {}
        var recv_start = recv_end;
        while (recv_start > 0 and isIdentChar(code[recv_start - 1])) : (recv_start -= 1) {}

        const recv = code[recv_start..recv_end];

        // Check chained `std.<mod>.`
        var outer_recv: ?[]const u8 = null;
        if (recv_start > 0 and code[recv_start - 1] == '.') {
            const o_end = recv_start - 1;
            var o_start = o_end;
            while (o_start > 0 and isIdentChar(code[o_start - 1])) : (o_start -= 1) {}
            if (o_start < o_end) outer_recv = code[o_start..o_end];
        }

        if (outer_recv != null and std.mem.eql(u8, outer_recv.?, "std")) {
            const list: []const []const u8 = if (std.mem.eql(u8, recv, "mem"))
                &std_mem_members
            else if (std.mem.eql(u8, recv, "math"))
                &std_math_members
            else if (std.mem.eql(u8, recv, "fmt"))
                &std_fmt_members
            else if (std.mem.eql(u8, recv, "debug"))
                &std_debug_members
            else if (std.mem.eql(u8, recv, "Io"))
                &std_io_members
            else
                &.{};
            for (list) |item| try appendUniqueMatching(gpa, &matches, item, prefix);
        } else if (std.mem.eql(u8, recv, "rt")) {
            for (rt_docs) |rd| try appendUniqueMatching(gpa, &matches, rd.name, prefix);
        } else if (std.mem.eql(u8, recv, "std")) {
            for (std_modules) |m| try appendUniqueMatching(gpa, &matches, m, prefix);
        } else if (recv.len > 0) {
            if (resolveReceiverDecl(sess, locals, recv)) |decl| {
                const members = try extractContainerMembersFromSource(gpa, decl.source);
                defer {
                    for (members) |*m| m.deinit(gpa);
                    gpa.free(members);
                }
                for (members) |m| try appendUniqueMatching(gpa, &matches, m.name, prefix);
            }
        }

        sortStringSlices(matches.items);
        return .{
            .matches = try matches.toOwnedSlice(gpa),
            .cursor_start = byteOffsetToCodepoint(code, tok_start),
            .cursor_end = byteOffsetToCodepoint(code, cursor_byte),
        };
    }

    // Case 4: General identifier completion (session decls, session vars, local symbols, keywords & types)
    for (sess.decls.items) |d| {
        try appendUniqueMatching(gpa, &matches, d.name, prefix);
    }
    for (sess.vars.items) |v| {
        try appendUniqueMatching(gpa, &matches, v.name, prefix);
    }
    for (locals) |loc| {
        try appendUniqueMatching(gpa, &matches, loc.name, prefix);
    }
    for (zig_keywords_and_types) |kw| {
        try appendUniqueMatching(gpa, &matches, kw, prefix);
    }

    sortStringSlices(matches.items);
    return .{
        .matches = try matches.toOwnedSlice(gpa),
        .cursor_start = byteOffsetToCodepoint(code, tok_start),
        .cursor_end = byteOffsetToCodepoint(code, cursor_byte),
    };
}

/// Compute Jupyter `inspect_reply` hover info for the symbol at Unicode codepoint `cursor_pos`.
pub fn inspect(
    gpa: std.mem.Allocator,
    sess: *const session.SessionState,
    code: []const u8,
    cursor_pos: usize,
    detail_level: u8,
) !InspectResult {
    const cursor_byte = codepointToByteOffset(code, cursor_pos);

    // Expand left & right around cursor to capture full identifier under cursor
    var start = cursor_byte;
    while (start > 0 and isIdentChar(code[start - 1])) : (start -= 1) {}
    var end = cursor_byte;
    while (end < code.len and isIdentChar(code[end])) : (end += 1) {}

    // 1. Magic inspection (`%vars`, `%%release`, ...)
    if (start > 0 and code[start - 1] == '%') {
        var m_start = start - 1;
        if (m_start > 0 and code[m_start - 1] == '%') m_start -= 1;
        const magic_name = code[m_start..end];
        for (magic_docs) |md| {
            if (std.mem.eql(u8, md.name, magic_name)) {
                const txt = try std.fmt.allocPrint(gpa, "{s}\n\n{s}", .{ md.sig, md.doc });
                return .{ .found = true, .text_plain = txt };
            }
        }
        return .{ .found = false, .text_plain = null };
    }

    // 2. Builtin inspection (`@sqrt`, `@import`, ...)
    if (start > 0 and code[start - 1] == '@') {
        const b_name = code[start - 1 .. end];
        for (builtin_docs) |bd| {
            if (std.mem.eql(u8, bd.name, b_name)) {
                const txt = try std.fmt.allocPrint(gpa, "{s}\n\n{s}", .{ bd.sig, bd.doc });
                return .{ .found = true, .text_plain = txt };
            }
        }
        return .{ .found = false, .text_plain = null };
    }

    if (start == end) {
        return .{ .found = false, .text_plain = null };
    }

    const ident = code[start..end];
    const locals = try scanLocalSymbols(gpa, code);
    defer gpa.free(locals);

    // 3. Member inspection (`rt.<fn>` or `<receiver>.<member>`)
    if (start > 0 and code[start - 1] == '.') {
        var recv_end = start - 1;
        while (recv_end > 0 and (code[recv_end - 1] == ' ' or code[recv_end - 1] == '\t')) : (recv_end -= 1) {}
        var recv_start = recv_end;
        while (recv_start > 0 and isIdentChar(code[recv_start - 1])) : (recv_start -= 1) {}
        const recv = code[recv_start..recv_end];

        if (std.mem.eql(u8, recv, "rt")) {
            for (rt_docs) |rd| {
                if (std.mem.eql(u8, rd.name, ident)) {
                    const txt = try std.fmt.allocPrint(gpa, "rt.{s}\n\n{s}\n\n{s}", .{ rd.name, rd.sig, rd.doc });
                    return .{ .found = true, .text_plain = txt };
                }
            }
        } else if (recv.len > 0) {
            if (resolveReceiverDecl(sess, locals, recv)) |decl| {
                const members = try extractContainerMembersFromSource(gpa, decl.source);
                defer {
                    for (members) |*m| m.deinit(gpa);
                    gpa.free(members);
                }
                for (members) |m| {
                    if (std.mem.eql(u8, m.name, ident)) {
                        const txt = try std.fmt.allocPrint(gpa, "{s}.{s}\n  {s}", .{ decl.name, m.name, m.signature });
                        return .{ .found = true, .text_plain = txt };
                    }
                }
            }
        }
    }

    // 4. Session declaration (`struct`, `enum`, `union`, `fn`, `const`)
    for (sess.decls.items) |d| {
        if (std.mem.eql(u8, d.name, ident)) {
            const kind_str = if (d.kind == .fn_decl) "function" else "declaration";
            if (detail_level >= 1 and d.deps.len > 0) {
                var out: Io.Writer.Allocating = .init(gpa);
                defer out.deinit();
                try out.writer.print("Session {s} `{s}` (v{d})\n\n{s}\n\nDepends on: ", .{
                    kind_str,
                    d.name,
                    d.version,
                    d.source,
                });
                for (d.deps, 0..) |dep, idx| {
                    if (idx > 0) try out.writer.writeAll(", ");
                    try out.writer.writeAll(dep);
                }
                return .{ .found = true, .text_plain = try out.toOwnedSlice() };
            }
            const txt = try std.fmt.allocPrint(gpa, "Session {s} `{s}` (v{d})\n\n{s}", .{
                kind_str,
                d.name,
                d.version,
                d.source,
            });
            return .{ .found = true, .text_plain = txt };
        }
    }

    // 5. Persisted session variable
    for (sess.vars.items) |v| {
        if (std.mem.eql(u8, v.name, ident)) {
            const kw = if (v.is_const) "const" else "var";
            const tstr = v.type_expr orelse "<inferred>";
            const status_str = switch (v.status) {
                .live => "live",
                .stale => "stale",
                .lost => "lost",
            };
            const txt = if (v.stale_reason) |reason|
                try std.fmt.allocPrint(
                    gpa,
                    "Session variable ({s}: {s})\n\n{s} {s}: {s} = {s}",
                    .{ status_str, reason, kw, v.name, tstr, v.init_expr },
                )
            else
                try std.fmt.allocPrint(
                    gpa,
                    "Session variable ({s})\n\n{s} {s}: {s} = {s}",
                    .{ status_str, kw, v.name, tstr, v.init_expr },
                );
            return .{ .found = true, .text_plain = txt };
        }
    }

    // 6. Special kernel namespaces (`rt`, `std`)
    if (std.mem.eql(u8, ident, "rt")) {
        const txt = try gpa.dupe(
            u8,
            "rt: kernel_rt (ZigKernel runtime module)\n\nProvides rt.print, rt.displayHtml, rt.displayPng, rt.displayJson, rt.show, rt.slot, rt.input, and more.",
        );
        return .{ .found = true, .text_plain = txt };
    }
    if (std.mem.eql(u8, ident, "std")) {
        const txt = try gpa.dupe(
            u8,
            "std: Zig 0.17.1 Standard Library (`@import(\"std\")`, auto-imported in wrapped cells).",
        );
        return .{ .found = true, .text_plain = txt };
    }

    // 7. Local declaration inside the current cell
    for (locals) |loc| {
        if (std.mem.eql(u8, loc.name, ident)) {
            const txt = try std.fmt.allocPrint(gpa, "Cell symbol `{s}`\n\n{s}", .{ loc.name, loc.line_text });
            return .{ .found = true, .text_plain = txt };
        }
    }

    return .{ .found = false, .text_plain = null };
}

// ============================================================================
// Unit Tests
// ============================================================================

test "intellisense completes session decls, struct fields/methods, rt.*, std.*, @builtins, and %magics" {
    const gpa = std.testing.allocator;
    var sess = session.SessionState.init(gpa);
    defer sess.deinit();

    var p1 = try sess.prepareCell(
        \\const Point = struct {
        \\    x: f32,
        \\    y: f32,
        \\    pub fn norm(self: Point) f32 { return @sqrt(self.x * self.x + self.y * self.y); }
        \\};
        \\fn distance(a: Point) f32 { return a.norm(); }
    );
    defer p1.deinit(gpa);
    sess.commit(&p1.compile.staged);

    var p2 = try sess.prepareCell("var origin = Point{ .x = 0, .y = 0 };");
    defer p2.deinit(gpa);
    sess.commit(&p2.compile.staged);

    // 1. Struct variable dot completion (`origin.` -> x, y, norm)
    {
        const code = "origin.";
        var res = try complete(gpa, &sess, code, code.len);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 7), res.cursor_start);
        try std.testing.expectEqual(@as(usize, 7), res.cursor_end);
        try std.testing.expectEqual(@as(usize, 3), res.matches.len);
        try std.testing.expectEqualStrings("norm", res.matches[0]);
        try std.testing.expectEqualStrings("x", res.matches[1]);
        try std.testing.expectEqualStrings("y", res.matches[2]);
    }

    // 2. UTF-8 multibyte comment before cursor (`// π\norigin.n`)
    {
        const code = "// \xcf\x80\norigin.n"; // 5 codepoints before `origin.n` ('/', '/', ' ', 'π', '\n')
        const cp_len = byteOffsetToCodepoint(code, code.len);
        var res = try complete(gpa, &sess, code, cp_len);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, cp_len - 1), res.cursor_start);
        try std.testing.expectEqual(@as(usize, cp_len), res.cursor_end);
        try std.testing.expectEqual(@as(usize, 1), res.matches.len);
        try std.testing.expectEqualStrings("norm", res.matches[0]);
    }

    // 3. `rt.disp` completion
    {
        const code = "rt.displayP";
        var res = try complete(gpa, &sess, code, code.len);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 3), res.cursor_start);
        try std.testing.expectEqual(@as(usize, 2), res.matches.len);
        try std.testing.expectEqualStrings("displayPng", res.matches[0]);
        try std.testing.expectEqualStrings("displayPngBase64", res.matches[1]);
    }

    // 4. `std.mem.e` completion
    {
        const code = "std.mem.e";
        var res = try complete(gpa, &sess, code, code.len);
        defer res.deinit(gpa);
        try std.testing.expect(res.matches.len >= 2);
        try std.testing.expectEqualStrings("endsWith", res.matches[0]);
        try std.testing.expectEqualStrings("eql", res.matches[1]);
    }

    // 5. Builtin `@sq` and magic `%%r`
    {
        var rb = try complete(gpa, &sess, "@sq", 3);
        defer rb.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), rb.cursor_start);
        try std.testing.expectEqualStrings("@sqrt", rb.matches[0]);

        var rm = try complete(gpa, &sess, "%%r", 3);
        defer rm.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), rm.cursor_start);
        try std.testing.expectEqualStrings("%%release", rm.matches[0]);
    }

    // 6. Inspect session struct, var, field, rt helper, and unknown symbol
    {
        var i_pt = try inspect(gpa, &sess, "Point", 3, 0);
        defer i_pt.deinit(gpa);
        try std.testing.expect(i_pt.found);
        try std.testing.expect(std.mem.indexOf(u8, i_pt.text_plain.?, "pub const Point = struct") != null);

        var i_var = try inspect(gpa, &sess, "origin", 6, 0);
        defer i_var.deinit(gpa);
        try std.testing.expect(i_var.found);
        try std.testing.expect(std.mem.indexOf(u8, i_var.text_plain.?, "Session variable (live)") != null);

        var i_fld = try inspect(gpa, &sess, "origin.x", 8, 0);
        defer i_fld.deinit(gpa);
        try std.testing.expect(i_fld.found);
        try std.testing.expect(std.mem.indexOf(u8, i_fld.text_plain.?, "Point.x") != null);
        try std.testing.expect(std.mem.indexOf(u8, i_fld.text_plain.?, "x: f32") != null);

        var i_rt = try inspect(gpa, &sess, "rt.displayPng", 10, 0);
        defer i_rt.deinit(gpa);
        try std.testing.expect(i_rt.found);
        try std.testing.expect(std.mem.indexOf(u8, i_rt.text_plain.?, "Base64-encode") != null);

        var i_none = try inspect(gpa, &sess, "nonexistent_xyz", 5, 0);
        defer i_none.deinit(gpa);
        try std.testing.expect(!i_none.found);
    }
}
