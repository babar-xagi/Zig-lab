//! In-process Zig AST cell wrapper, completeness checker, and diagnostic line remapper.
//!
//! Uses Zig's real standard library `std.zig.Tokenizer` and `std.zig.Ast` so comments,
//! string literals, and Zig grammar constructs are never misclassified.

const std = @import("std");
const Io = std.Io;

pub const wrapped_header_lines: usize = 2;

pub const WrapMode = enum {
    empty,
    passthrough_main,
    declarations_only,
    wrapped_body,
};

pub const WrappedCell = struct {
    source: []u8,
    header_lines: usize,
    mode: WrapMode,

    pub fn deinit(self: *WrappedCell, gpa: std.mem.Allocator) void {
        gpa.free(self.source);
        self.source = &.{};
    }
};

pub const CompletenessResult = struct {
    status: []const u8,
    indent: []const u8,
};

pub const PreludeLineSpan = struct {
    prelude_start: usize, // 1-based inclusive line in prelude.zig
    prelude_end: usize, // 1-based inclusive line in prelude.zig
    cell_start: usize, // 1-based line in user's cell.zig
    added_pub_prefix: bool = false, // true when `pub ` (4 bytes) was prepended to line 1
};

pub const RemappedDiagnostics = struct {
    ename: []u8,
    evalue: []u8,
    traceback: [][]u8,

    pub fn deinit(self: *RemappedDiagnostics, gpa: std.mem.Allocator) void {
        gpa.free(self.ename);
        gpa.free(self.evalue);
        for (self.traceback) |line| gpa.free(line);
        gpa.free(self.traceback);
        self.* = .{ .ename = &.{}, .evalue = &.{}, .traceback = &.{} };
    }
};

const LexicalScan = struct {
    has_pub_main: bool = false,
    has_std_decl: bool = false,
    has_rt_decl: bool = false,
    has_tokens: bool = false,
    has_invalid_token: bool = false,
    unbalanced_close: bool = false,
    brace_depth: i32 = 0,
    paren_depth: i32 = 0,
    bracket_depth: i32 = 0,
    last_non_eof_tag: std.zig.Token.Tag = .eof,
};

fn scanTokens(source_z: [:0]const u8) LexicalScan {
    var scan: LexicalScan = .{};
    var tok = std.zig.Tokenizer.init(source_z);

    var prev2_tag: std.zig.Token.Tag = .eof;
    var prev1_tag: std.zig.Token.Tag = .eof;

    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;

        if (t.tag != .doc_comment and t.tag != .container_doc_comment) {
            scan.has_tokens = true;
            scan.last_non_eof_tag = t.tag;
        }
        if (t.tag == .invalid) {
            scan.has_invalid_token = true;
        }

        if (scan.brace_depth == 0 and prev2_tag == .keyword_pub and prev1_tag == .keyword_fn and t.tag == .identifier) {
            const ident = source_z[t.loc.start..t.loc.end];
            if (std.mem.eql(u8, ident, "main")) {
                scan.has_pub_main = true;
            }
        }
        if (prev1_tag == .keyword_const and t.tag == .identifier) {
            const ident = source_z[t.loc.start..t.loc.end];
            if (std.mem.eql(u8, ident, "std")) {
                scan.has_std_decl = true;
            } else if (std.mem.eql(u8, ident, "rt")) {
                scan.has_rt_decl = true;
            }
        }

        switch (t.tag) {
            .l_brace => scan.brace_depth += 1,
            .r_brace => {
                scan.brace_depth -= 1;
                if (scan.brace_depth < 0) scan.unbalanced_close = true;
            },
            .l_paren => scan.paren_depth += 1,
            .r_paren => {
                scan.paren_depth -= 1;
                if (scan.paren_depth < 0) scan.unbalanced_close = true;
            },
            .l_bracket => scan.bracket_depth += 1,
            .r_bracket => {
                scan.bracket_depth -= 1;
                if (scan.bracket_depth < 0) scan.unbalanced_close = true;
            },
            else => {},
        }

        if (t.tag != .doc_comment and t.tag != .container_doc_comment) {
            prev2_tag = prev1_tag;
            prev1_tag = t.tag;
        }
    }
    return scan;
}

fn isPureDeclarationsTree(tree: *const std.zig.Ast) bool {
    const decls = tree.rootDecls();
    if (decls.len == 0) return false;
    for (decls) |node| {
        switch (tree.nodeTag(node)) {
            .fn_decl,
            .simple_var_decl,
            .global_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .test_decl,
            => {},
            else => return false,
        }
    }
    return true;
}

/// Wrap a Jupyter cell into a standalone compilable Zig program with a fixed header line offset.
///
/// Rules:
/// - Cells with top-level `pub fn main` run verbatim (`header_lines = 0`).
/// - Cells that parse cleanly as top-level container declarations get `pub fn main() void {}`
///   appended at the bottom (`header_lines = 0`).
/// - Body-only statement cells get a fixed 2-line header (`const std = @import("std");` +
///   `pub fn main() !void {`), keeping `header_lines = 2` for exact error line mapping.
pub fn wrapCell(gpa: std.mem.Allocator, code: []const u8) !WrappedCell {
    return wrapCellForMode(gpa, code, false);
}

pub fn wrapCellForMode(gpa: std.mem.Allocator, code: []const u8, include_rt: bool) !WrappedCell {
    const code_z = try gpa.dupeSentinel(u8, code, 0);
    defer gpa.free(code_z);

    const scan = scanTokens(code_z);
    if (!scan.has_tokens) {
        return .{
            .source = try gpa.dupe(u8, "pub fn main() void {}\n"),
            .header_lines = 0,
            .mode = .empty,
        };
    }

    if (scan.has_pub_main) {
        return .{
            .source = try gpa.dupe(u8, code),
            .header_lines = 0,
            .mode = .passthrough_main,
        };
    }

    // Check if the cell parses cleanly as top-level container declarations (e.g. struct/fn/const/var).
    if (!scan.has_invalid_token and !scan.unbalanced_close and scan.brace_depth == 0) {
        var tree = try std.zig.Ast.parse(gpa, code_z, .{});
        defer tree.deinit(gpa);
        if (tree.errors.len == 0 and isPureDeclarationsTree(&tree)) {
            const sep = if (code.len > 0 and code[code.len - 1] == '\n') "" else "\n";
            const src = try std.fmt.allocPrint(gpa, "{s}{s}pub fn main() void {{}}\n", .{ code, sep });
            return .{
                .source = src,
                .header_lines = 0,
                .mode = .declarations_only,
            };
        }
    }

    // Body-only cell: fixed 2-line header so compiler error line numbers subtract exactly 2.
    const line1: []const u8 = if (include_rt) blk: {
        if (!scan.has_std_decl and !scan.has_rt_decl)
            break :blk "const std = @import(\"std\"); const rt = @import(\"kernel_rt\");\n";
        if (!scan.has_std_decl)
            break :blk "const std = @import(\"std\");\n";
        if (!scan.has_rt_decl)
            break :blk "const rt = @import(\"kernel_rt\");\n";
        break :blk "// zigkernel wrapper\n";
    } else if (scan.has_std_decl)
        "// zigkernel wrapper\n"
    else
        "const std = @import(\"std\");\n";

    const uses_init = std.mem.indexOf(u8, code, "init.") != null;
    const line2 = if (uses_init)
        "pub fn main(init: std.process.Init) !void {\n"
    else
        "pub fn main() !void {\n";
    const trailer = if (code.len > 0 and code[code.len - 1] == '\n') "}\n" else "\n}\n";

    const src = try std.fmt.allocPrint(gpa, "{s}{s}{s}{s}", .{ line1, line2, code, trailer });
    return .{
        .source = src,
        .header_lines = wrapped_header_lines,
        .mode = .wrapped_body,
    };
}

/// Determine Jupyter `is_complete_request` status using `std.zig.Tokenizer` and `std.zig.Ast`.
pub fn classifyCompletenessAst(gpa: std.mem.Allocator, code: []const u8) !CompletenessResult {
    // Magics (`%vars`, `%reset`, `%time`, `%flags`, `%fmt`, `%%release`, `%%time`, `%%fmt`)
    var pos: usize = 0;
    while (pos < code.len) {
        const nl = std.mem.indexOfScalarPos(u8, code, pos, '\n') orelse code.len;
        const next_pos = if (nl < code.len) nl + 1 else code.len;
        const line = std.mem.trim(u8, code[pos..nl], " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) {
            pos = next_pos;
            continue;
        }
        if (std.mem.startsWith(u8, line, "%%")) {
            // Skip any stacked `%%...` header lines; if no body yet, ask console for more lines.
            var body_pos = next_pos;
            while (body_pos < code.len) {
                const b_nl = std.mem.indexOfScalarPos(u8, code, body_pos, '\n') orelse code.len;
                const b_next = if (b_nl < code.len) b_nl + 1 else code.len;
                const b_line = std.mem.trim(u8, code[body_pos..b_nl], " \t\r");
                if (b_line.len == 0 or std.mem.startsWith(u8, b_line, "//") or std.mem.startsWith(u8, b_line, "%%")) {
                    body_pos = b_next;
                    continue;
                }
                return classifyCompletenessAst(gpa, code[body_pos..]);
            }
            return .{ .status = "incomplete", .indent = "" };
        }
        if (line[0] == '%') return .{ .status = "complete", .indent = "" };
        break;
    }

    const code_z = try gpa.dupeSentinel(u8, code, 0);
    defer gpa.free(code_z);

    const scan = scanTokens(code_z);
    if (!scan.has_tokens) {
        return .{ .status = "complete", .indent = "" };
    }
    if (scan.has_invalid_token or scan.unbalanced_close) {
        return .{ .status = "invalid", .indent = "" };
    }
    if (scan.brace_depth > 0 or scan.paren_depth > 0 or scan.bracket_depth > 0) {
        return .{ .status = "incomplete", .indent = "    " };
    }

    // Try parsing as top-level Zig source first.
    {
        var tree = try std.zig.Ast.parse(gpa, code_z, .{});
        defer tree.deinit(gpa);
        if (tree.errors.len == 0 and isPureDeclarationsTree(&tree)) {
            return .{ .status = "complete", .indent = "" };
        }
        if (scan.has_pub_main) {
            const first_err = tree.errors[0];
            const eff_tok = first_err.token + @intFromBool(first_err.token_is_prev);
            if (eff_tok + 1 >= tree.tokens.len or tree.tokenTag(eff_tok) == .eof) {
                return .{ .status = "incomplete", .indent = "    " };
            }
            return .{ .status = "invalid", .indent = "" };
        }
    }

    // Try parsing wrapped inside a `main` function body.
    const trailer = if (code.len > 0 and code[code.len - 1] == '\n') "}\n" else "\n}\n";
    const wrapped_z = try gpa.printSentinel(
        "pub fn main() !void {{\n{s}{s}",
        .{ code, trailer },
        0,
    );
    defer gpa.free(wrapped_z);

    var wrapped_tree = try std.zig.Ast.parse(gpa, wrapped_z, .{});
    defer wrapped_tree.deinit(gpa);

    if (wrapped_tree.errors.len == 0) {
        return .{ .status = "complete", .indent = "" };
    }

    // Also accept a complete bare expression without `;` (Phase 4 expression echoing, e.g. `2 + 3`, `dist(p)`).
    if (scan.last_non_eof_tag != .semicolon and scan.last_non_eof_tag != .equal) {
        const expr_z = try gpa.printSentinel(
            "pub fn main() !void {{\n_ = (\n{s}\n);\n}}\n",
            .{code},
            0,
        );
        defer gpa.free(expr_z);
        var expr_tree = try std.zig.Ast.parse(gpa, expr_z, .{});
        defer expr_tree.deinit(gpa);
        if (expr_tree.errors.len == 0) {
            return .{ .status = "complete", .indent = "" };
        }
    }

    // If the parser ran into our synthetic closing '}' (second-to-last token before EOF),
    // the user's code is structurally incomplete (e.g. `const x =` or `if (cond)`).
    // Note: when `token_is_prev` is set, the missing syntax is immediately AFTER `first_err.token`.
    const first_err = wrapped_tree.errors[0];
    const eff_tok = first_err.token + @intFromBool(first_err.token_is_prev);
    const tok_count = wrapped_tree.tokens.len;
    if (tok_count >= 2 and eff_tok >= tok_count - 2) {
        const indent: []const u8 = switch (scan.last_non_eof_tag) {
            .r_paren, .keyword_else, .equal_angle_bracket_right => "    ",
            else => "",
        };
        return .{ .status = "incomplete", .indent = indent };
    }

    return .{ .status = "invalid", .indent = "" };
}

/// Rewrite `<cell_path>:<line>:<col>:` occurrences in a single diagnostic/runtime line,
/// stripping temporary directory paths to `cell.zig` and subtracting `header_lines`.
pub fn remapLine(
    gpa: std.mem.Allocator,
    line: []const u8,
    cell_file_path: []const u8,
    header_lines: usize,
) ![]u8 {
    return remapLineWithPrelude(gpa, line, cell_file_path, header_lines, &.{});
}

/// Rewrite `<cell_path>:<line>:<col>:` and current-cell `prelude.zig:<line>:<col>:` occurrences,
/// stripping temporary directory paths to `cell.zig` and mapping back to exact user cell line numbers.
pub fn remapLineWithPrelude(
    gpa: std.mem.Allocator,
    line: []const u8,
    cell_file_path: []const u8,
    header_lines: usize,
    prelude_spans: []const PreludeLineSpan,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var pos: usize = 0;
    while (pos < line.len) {
        // Look for either full `cell_file_path` or basename `cell.zig:`
        const full_match = if (cell_file_path.len > 0)
            std.mem.indexOfPos(u8, line, pos, cell_file_path)
        else
            null;
        const base_match = std.mem.indexOfPos(u8, line, pos, "cell.zig:");

        const match_start, const match_len, const has_colon = blk: {
            if (full_match) |fm| {
                if (base_match == null or fm <= base_match.?) {
                    const after = fm + cell_file_path.len;
                    const colon = after < line.len and line[after] == ':';
                    break :blk .{ fm, cell_file_path.len + @intFromBool(colon), colon };
                }
            }
            if (base_match) |bm| {
                // Only treat as standalone `cell.zig:` (or `release/cell.zig:`) if at token boundary
                if (bm == 0 or line[bm - 1] == ' ' or line[bm - 1] == '(' or line[bm - 1] == '\t') {
                    break :blk .{ bm, "cell.zig:".len, true };
                }
                if (bm >= 8 and std.mem.eql(u8, line[bm - 8 .. bm], "release/") and
                    (bm == 8 or line[bm - 9] == ' ' or line[bm - 9] == '(' or line[bm - 9] == '\t'))
                {
                    break :blk .{ bm - 8, "release/cell.zig:".len, true };
                }
                // Copy up past this occurrence to avoid infinite loop
                try out.writer.writeAll(line[pos .. bm + 1]);
                pos = bm + 1;
                continue;
            }
            try out.writer.writeAll(line[pos..]);
            break;
        };

        try out.writer.writeAll(line[pos..match_start]);
        try out.writer.writeAll("cell.zig");
        pos = match_start + match_len;

        if (!has_colon) continue;
        try out.writer.writeByte(':');

        // Parse optional `<line>:<col>` right after `cell.zig:`
        const num_start = pos;
        while (pos < line.len and std.ascii.isDigit(line[pos])) : (pos += 1) {}
        if (pos > num_start) {
            const raw_line = std.fmt.parseInt(usize, line[num_start..pos], 10) catch {
                try out.writer.writeAll(line[num_start..pos]);
                continue;
            };
            const mapped_line = if (raw_line > header_lines) raw_line - header_lines else 1;
            try out.writer.print("{d}", .{mapped_line});
        }
    }

    var remapped = try out.toOwnedSlice();
    if (std.fs.path.dirname(cell_file_path)) |dir| {
        const prelude_full = try std.fmt.allocPrint(gpa, "{s}/prelude.zig", .{dir});
        defer gpa.free(prelude_full);
        if (std.mem.indexOf(u8, remapped, prelude_full) != null) {
            const replaced = try std.mem.replaceOwned(u8, gpa, remapped, prelude_full, "prelude.zig");
            gpa.free(remapped);
            remapped = replaced;
        }
    }
    if (std.mem.indexOf(u8, remapped, "release/prelude.zig:") != null) {
        const replaced = try std.mem.replaceOwned(u8, gpa, remapped, "release/prelude.zig:", "prelude.zig:");
        gpa.free(remapped);
        remapped = replaced;
    }

    if (prelude_spans.len > 0 and std.mem.indexOf(u8, remapped, "prelude.zig:") != null) {
        const mapped_prelude = try remapPreludeOccurrences(gpa, remapped, prelude_spans);
        gpa.free(remapped);
        return mapped_prelude;
    }

    return remapped;
}

fn remapPreludeOccurrences(
    gpa: std.mem.Allocator,
    line: []const u8,
    prelude_spans: []const PreludeLineSpan,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var pos: usize = 0;
    while (pos < line.len) {
        const match = std.mem.indexOfPos(u8, line, pos, "prelude.zig:") orelse {
            try out.writer.writeAll(line[pos..]);
            break;
        };
        if (match > 0 and line[match - 1] != ' ' and line[match - 1] != '(' and line[match - 1] != '\t') {
            try out.writer.writeAll(line[pos .. match + 1]);
            pos = match + 1;
            continue;
        }

        const after_tag = match + "prelude.zig:".len;
        var num_end = after_tag;
        while (num_end < line.len and std.ascii.isDigit(line[num_end])) : (num_end += 1) {}
        if (num_end == after_tag) {
            try out.writer.writeAll(line[pos..after_tag]);
            pos = after_tag;
            continue;
        }

        const raw_line = std.fmt.parseInt(usize, line[after_tag..num_end], 10) catch {
            try out.writer.writeAll(line[pos..num_end]);
            pos = num_end;
            continue;
        };

        var matched_span: ?PreludeLineSpan = null;
        for (prelude_spans) |sp| {
            if (raw_line >= sp.prelude_start and raw_line <= sp.prelude_end) {
                matched_span = sp;
                break;
            }
        }
        if (matched_span == null) {
            try out.writer.writeAll(line[pos..num_end]);
            pos = num_end;
            continue;
        }

        const sp = matched_span.?;
        const mapped_line = sp.cell_start + (raw_line - sp.prelude_start);
        try out.writer.writeAll(line[pos..match]);
        try out.writer.print("cell.zig:{d}", .{mapped_line});
        pos = num_end;

        // Adjust optional `:<col>` if `pub ` (4 bytes) was prepended on the first line of this declaration.
        if (sp.added_pub_prefix and raw_line == sp.prelude_start and pos < line.len and line[pos] == ':') {
            var col_end = pos + 1;
            while (col_end < line.len and std.ascii.isDigit(line[col_end])) : (col_end += 1) {}
            if (col_end > pos + 1) {
                if (std.fmt.parseInt(usize, line[pos + 1 .. col_end], 10)) |raw_col| {
                    const adj_col = if (raw_col > 4) raw_col - 4 else 1;
                    try out.writer.print(":{d}", .{adj_col});
                    pos = col_end;
                } else |_| {}
            }
        }
    }

    return out.toOwnedSlice();
}

/// Convert raw `zig build-exe` compiler stderr into clean, line-mapped Jupyter `error` fields.
pub fn remapCompileDiagnostics(
    gpa: std.mem.Allocator,
    raw_stderr: []const u8,
    cell_file_path: []const u8,
    header_lines: usize,
) !RemappedDiagnostics {
    return remapCompileDiagnosticsWithPrelude(gpa, raw_stderr, cell_file_path, header_lines, &.{});
}

pub fn remapCompileDiagnosticsWithPrelude(
    gpa: std.mem.Allocator,
    raw_stderr: []const u8,
    cell_file_path: []const u8,
    header_lines: usize,
    prelude_spans: []const PreludeLineSpan,
) !RemappedDiagnostics {
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }

    var first_error_value: ?[]u8 = null;
    errdefer if (first_error_value) |v| gpa.free(v);

    var seen_user_error = false;
    var skipping_start_ref_trace = false;

    var it = std.mem.splitScalar(u8, raw_stderr, '\n');
    while (it.next()) |raw_line| {
        const trimmed_cr = std.mem.trimEnd(u8, raw_line, "\r");
        if (skipping_start_ref_trace) {
            // Skip compiler boilerplate pointing at std/start.zig or generated session.zig after `referenced by:`
            if (std.mem.indexOf(u8, trimmed_cr, "start.zig") != null or
                std.mem.indexOf(u8, trimmed_cr, "session.zig") != null or
                std.mem.indexOf(u8, trimmed_cr, "reference(s) hidden") != null or
                trimmed_cr.len == 0)
            {
                continue;
            }
            skipping_start_ref_trace = false;
        }
        if (seen_user_error and std.mem.eql(u8, std.mem.trim(u8, trimmed_cr, " \t"), "referenced by:")) {
            skipping_start_ref_trace = true;
            continue;
        }
        if (seen_user_error and (std.mem.indexOf(u8, trimmed_cr, "session.zig:") != null or
            std.mem.indexOf(u8, trimmed_cr, "start.zig:") != null or
            std.mem.indexOf(u8, trimmed_cr, "reference(s) hidden") != null))
        {
            continue;
        }

        const mapped = try remapLineWithPrelude(gpa, trimmed_cr, cell_file_path, header_lines, prelude_spans);
        if ((std.mem.indexOf(u8, mapped, "cell.zig:") != null or std.mem.indexOf(u8, mapped, "prelude.zig:") != null) and
            std.mem.indexOf(u8, mapped, ": error:") != null)
        {
            seen_user_error = true;
            if (first_error_value == null) {
                first_error_value = try gpa.dupe(u8, mapped);
            }
        } else if (first_error_value == null and std.mem.indexOf(u8, mapped, "error:") != null) {
            first_error_value = try gpa.dupe(u8, mapped);
        }

        try lines.append(gpa, mapped);
    }

    // Trim trailing empty lines from traceback
    while (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
        const last = lines.pop().?;
        gpa.free(last);
    }

    const evalue = first_error_value orelse try gpa.dupe(u8, "Zig compilation failed");
    first_error_value = null;

    return .{
        .ename = try gpa.dupe(u8, "CompileError"),
        .evalue = evalue,
        .traceback = try lines.toOwnedSlice(gpa),
    };
}

// ============================================================================
// Unit Tests
// ============================================================================

test "wrapCell keeps pub fn main verbatim with zero offset" {
    const gpa = std.testing.allocator;
    const cell =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    std.debug.print("hi\n", .{});
        \\}
    ;
    var w = try wrapCell(gpa, cell);
    defer w.deinit(gpa);
    try std.testing.expectEqual(WrapMode.passthrough_main, w.mode);
    try std.testing.expectEqual(@as(usize, 0), w.header_lines);
    try std.testing.expectEqualStrings(cell, w.source);
}

test "wrapCell handles declarations-only cell without main error" {
    const gpa = std.testing.allocator;
    const cell =
        \\const Point = struct { x: f32, y: f32 };
        \\fn dist(p: Point) f32 { return p.x + p.y; }
    ;
    var w = try wrapCell(gpa, cell);
    defer w.deinit(gpa);
    try std.testing.expectEqual(WrapMode.declarations_only, w.mode);
    try std.testing.expectEqual(@as(usize, 0), w.header_lines);
    try std.testing.expect(std.mem.indexOf(u8, w.source, "pub fn main() void {}") != null);
}

test "wrapCell wraps bare statements with fixed 2-line header" {
    const gpa = std.testing.allocator;
    const cell = "std.debug.print(\"ok\\n\", .{}); // trailing comment";
    var w = try wrapCell(gpa, cell);
    defer w.deinit(gpa);
    try std.testing.expectEqual(WrapMode.wrapped_body, w.mode);
    try std.testing.expectEqual(@as(usize, 2), w.header_lines);
    try std.testing.expect(std.mem.startsWith(u8, w.source, "const std = @import(\"std\");\npub fn main() !void {\n"));
    try std.testing.expect(std.mem.endsWith(u8, w.source, "\n}\n"));
}

test "wrapCell ignores pub fn main inside comments or strings" {
    const gpa = std.testing.allocator;
    const cell =
        \\// pub fn main() void {}
        \\std.debug.print("pub fn main() void {}\n", .{});
    ;
    var w = try wrapCell(gpa, cell);
    defer w.deinit(gpa);
    try std.testing.expectEqual(WrapMode.wrapped_body, w.mode);
    try std.testing.expectEqual(@as(usize, 2), w.header_lines);
}

test "remapCompileDiagnostics maps line numbers and strips start.zig noise" {
    const gpa = std.testing.allocator;
    const raw =
        \\/dev/shm/zigkernel-123/cell.zig:6:20: error: expected type 'i32', found '*const [3:0]u8'
        \\    const x: i32 = "bad";
        \\                   ^~~~~
        \\referenced by:
        \\    callMain [inlined]: /opt/zig/lib/std/start.zig:698:59
        \\    2 reference(s) hidden; use '-freference-trace=5' to see all references
        \\
    ;
    var diag = try remapCompileDiagnostics(gpa, raw, "/dev/shm/zigkernel-123/cell.zig", 2);
    defer diag.deinit(gpa);

    try std.testing.expectEqualStrings("CompileError", diag.ename);
    try std.testing.expectEqualStrings(
        "cell.zig:4:20: error: expected type 'i32', found '*const [3:0]u8'",
        diag.evalue,
    );
    try std.testing.expectEqual(@as(usize, 3), diag.traceback.len);
    try std.testing.expectEqualStrings(diag.evalue, diag.traceback[0]);
}

test "remapCompileDiagnosticsWithPrelude maps current-cell prelude declarations back to cell.zig" {
    const gpa = std.testing.allocator;
    const raw =
        \\/dev/shm/zigkernel-123/prelude.zig:6:20: error: expected type 'i32', found '*const [4:0]u8'
        \\pub const x: i32 = "nope";
        \\                   ^~~~~~
        \\
    ;
    const spans = [_]PreludeLineSpan{
        .{ .prelude_start = 6, .prelude_end = 6, .cell_start = 1, .added_pub_prefix = true },
    };
    var diag = try remapCompileDiagnosticsWithPrelude(gpa, raw, "/dev/shm/zigkernel-123/cell.zig", 2, &spans);
    defer diag.deinit(gpa);

    try std.testing.expectEqualStrings(
        "cell.zig:1:16: error: expected type 'i32', found '*const [4:0]u8'",
        diag.evalue,
    );
}

test "classifyCompletenessAst distinguishes complete, incomplete, and invalid Zig" {
    const gpa = std.testing.allocator;

    const c1 = try classifyCompletenessAst(gpa, "const x = 1;");
    try std.testing.expectEqualStrings("complete", c1.status);

    const c2 = try classifyCompletenessAst(gpa, "std.debug.print(\"hi\\n\", .{});");
    try std.testing.expectEqualStrings("complete", c2.status);

    const c3 = try classifyCompletenessAst(gpa, "pub fn main() void {");
    try std.testing.expectEqualStrings("incomplete", c3.status);

    const c4 = try classifyCompletenessAst(gpa, "const x =");
    try std.testing.expectEqualStrings("incomplete", c4.status);

    const c5 = try classifyCompletenessAst(gpa, "}");
    try std.testing.expectEqualStrings("invalid", c5.status);

    const c6 = try classifyCompletenessAst(gpa, "// comment with {\nconst a = 1;");
    try std.testing.expectEqualStrings("complete", c6.status);

    const c7 = try classifyCompletenessAst(gpa, "const x == 1;");
    try std.testing.expectEqualStrings("invalid", c7.status);

    const c8 = try classifyCompletenessAst(gpa, "if (true)");
    try std.testing.expectEqualStrings("incomplete", c8.status);
    try std.testing.expectEqualStrings("    ", c8.indent);
}
