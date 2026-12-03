//! Phase 4 AST-Based Session State Engine.
//!
//! Uses Zig's standard library `std.zig.Tokenizer` and `std.zig.Ast` in-process to:
//!   - Classify each cell: magic (`%reset`, `%vars`), empty, `pub fn main` passthrough,
//!     declarations-only, statements, or mixed (declarations + statements).
//!   - Accumulate `fn`, type (`struct`/`enum`/`union`), and comptime `const` declarations in
//!     `prelude.zig` (redefining a name replaces the old definition in place).
//!   - Persist top-level `var` (and runtime `const`) variables across cells in the worker's
//!     `SlotStore`, generating single-line aliases + lazy bindings ONLY for variables actually
//!     referenced in the current cell while preserving fixed `header_lines = 2` line mapping.
//!   - Propagate transitive stale-variable invalidation whenever a referenced type/decl is
//!     redefined, surfacing clear `StaleVariableError` diagnostics before wasting a compile.
//!   - Detect trailing expressions without `;` via `std.zig.Ast` and wrap them in `rt.show(...)`.
//!   - Support transactional commit/rollback so compile errors never poison `prelude.zig`.

const std = @import("std");
const Io = std.Io;
const wrapper = @import("wrapper.zig");
const compiler = @import("compiler.zig");

pub const initial_prelude_source =
    \\pub const std = @import("std");
    \\pub const rt = @import("kernel_rt");
    \\
;

pub const DeclKind = enum {
    fn_decl,
    const_decl,
};

pub const DeclEntry = struct {
    name: []u8,
    kind: DeclKind,
    source: []u8,
    deps: [][]u8,
    version: u64,

    fn deinit(self: *DeclEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.source);
        for (self.deps) |d| gpa.free(d);
        gpa.free(self.deps);
    }

    fn clone(self: DeclEntry, gpa: std.mem.Allocator) !DeclEntry {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const source = try gpa.dupe(u8, self.source);
        errdefer gpa.free(source);
        const deps = try dupeStringList(gpa, self.deps);
        return .{
            .name = name,
            .kind = self.kind,
            .source = source,
            .deps = deps,
            .version = self.version,
        };
    }
};

pub const VarStatus = enum {
    live,
    stale,
    lost,
};

pub const VarEntry = struct {
    name: []u8,
    is_const: bool,
    type_expr: ?[]u8,
    init_expr: []u8,
    deps: [][]u8,
    status: VarStatus,
    stale_reason: ?[]u8,

    fn deinit(self: *VarEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        if (self.type_expr) |t| gpa.free(t);
        gpa.free(self.init_expr);
        for (self.deps) |d| gpa.free(d);
        gpa.free(self.deps);
        if (self.stale_reason) |r| gpa.free(r);
    }

    fn clone(self: VarEntry, gpa: std.mem.Allocator) !VarEntry {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const type_expr = if (self.type_expr) |t| try gpa.dupe(u8, t) else null;
        errdefer if (type_expr) |t| gpa.free(t);
        const init_expr = try gpa.dupe(u8, self.init_expr);
        errdefer gpa.free(init_expr);
        const deps = try dupeStringList(gpa, self.deps);
        errdefer freeStringList(gpa, deps);
        const stale_reason = if (self.stale_reason) |r| try gpa.dupe(u8, r) else null;
        return .{
            .name = name,
            .is_const = self.is_const,
            .type_expr = type_expr,
            .init_expr = init_expr,
            .deps = deps,
            .status = self.status,
            .stale_reason = stale_reason,
        };
    }
};

pub const CellKind = enum {
    empty,
    magic_reset,
    magic_vars,
    passthrough_main,
    declarations_only,
    statements,
    mixed,
};

pub const StagedTransaction = struct {
    decls: std.ArrayList(DeclEntry) = .empty,
    vars: std.ArrayList(VarEntry) = .empty,
    invalidated_slots: std.ArrayList([]u8) = .empty,
    active: bool = false,

    pub fn deinit(self: *StagedTransaction, gpa: std.mem.Allocator) void {
        for (self.decls.items) |*d| d.deinit(gpa);
        self.decls.deinit(gpa);
        for (self.vars.items) |*v| v.deinit(gpa);
        self.vars.deinit(gpa);
        for (self.invalidated_slots.items) |s| gpa.free(s);
        self.invalidated_slots.deinit(gpa);
        self.* = .{};
    }
};

pub const PreparedCell = union(enum) {
    empty,
    magic_reset,
    magic_vars: []u8,
    magic_time_last,
    magic_flags: []u8,
    magic_fmt: ?[]u8,
    magic_error: wrapper.RemappedDiagnostics,
    stale_error: wrapper.RemappedDiagnostics,
    compile: struct {
        kind: CellKind,
        cell_source: []u8,
        prelude_source: []u8,
        prelude_spans: []wrapper.PreludeLineSpan = &.{},
        header_lines: usize,
        staged: StagedTransaction,
        want_time: bool = false,
        release_mode: ?compiler.OptimizeMode = null,
    },

    pub fn deinit(self: *PreparedCell, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .empty, .magic_reset, .magic_time_last => {},
            .magic_vars => |s| gpa.free(s),
            .magic_flags => |s| gpa.free(s),
            .magic_fmt => |opt| if (opt) |s| gpa.free(s),
            .magic_error => |*d| d.deinit(gpa),
            .stale_error => |*d| d.deinit(gpa),
            .compile => |*c| {
                gpa.free(c.cell_source);
                gpa.free(c.prelude_source);
                if (c.prelude_spans.len > 0) gpa.free(c.prelude_spans);
                c.staged.deinit(gpa);
            },
        }
        self.* = .empty;
    }
};

pub const SessionState = struct {
    gpa: std.mem.Allocator,
    decls: std.ArrayList(DeclEntry) = .empty,
    vars: std.ArrayList(VarEntry) = .empty,

    pub fn init(gpa: std.mem.Allocator) SessionState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *SessionState) void {
        self.clear();
        self.decls.deinit(self.gpa);
        self.vars.deinit(self.gpa);
    }

    pub fn clear(self: *SessionState) void {
        for (self.decls.items) |*d| d.deinit(self.gpa);
        self.decls.clearRetainingCapacity();
        for (self.vars.items) |*v| v.deinit(self.gpa);
        self.vars.clearRetainingCapacity();
    }

    /// Called when the worker crashes or is killed: declarations survive in source,
    /// while live worker variable values are marked `.lost` so uses get a clear message.
    pub fn markLiveVarsLost(self: *SessionState) void {
        for (self.vars.items) |*v| {
            if (v.status == .live) {
                v.status = .lost;
                if (v.stale_reason) |old| self.gpa.free(old);
                v.stale_reason = self.gpa.dupe(u8, "worker restarted") catch null;
            }
        }
    }

    /// Commit a staged transaction after a cell compiles and runs cleanly.
    pub fn commit(self: *SessionState, staged: *StagedTransaction) void {
        if (!staged.active) return;

        for (self.decls.items) |*d| d.deinit(self.gpa);
        self.decls.deinit(self.gpa);
        for (self.vars.items) |*v| v.deinit(self.gpa);
        self.vars.deinit(self.gpa);

        self.decls = staged.decls;
        self.vars = staged.vars;
        staged.decls = .empty;
        staged.vars = .empty;
        staged.active = false;
    }

    /// Format a human-readable summary of all persisted declarations and variables (`%vars`).
    pub fn formatVarsReport(self: *const SessionState, gpa: std.mem.Allocator) ![]u8 {
        if (self.decls.items.len == 0 and self.vars.items.len == 0) {
            return gpa.dupe(u8, "No persisted declarations or variables in session.\n");
        }

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        if (self.decls.items.len > 0) {
            try out.writer.writeAll("Declarations (prelude.zig):\n");
            for (self.decls.items) |d| {
                const kind_str = if (d.kind == .fn_decl) "fn" else "const";
                try out.writer.print("  {s} {s} (v{d})\n", .{ kind_str, d.name, d.version });
            }
        }
        if (self.vars.items.len > 0) {
            try out.writer.writeAll("Variables (worker slots):\n");
            for (self.vars.items) |v| {
                const kw = if (v.is_const) "const" else "var";
                const tstr = v.type_expr orelse "<inferred>";
                switch (v.status) {
                    .live => try out.writer.print("  {s} {s}: {s} [live]\n", .{ kw, v.name, tstr }),
                    .stale => try out.writer.print("  {s} {s}: {s} [stale: '{s}' redefined]\n", .{
                        kw,
                        v.name,
                        tstr,
                        v.stale_reason orelse "type changed",
                    }),
                    .lost => try out.writer.print("  {s} {s}: {s} [lost: {s}]\n", .{
                        kw,
                        v.name,
                        tstr,
                        v.stale_reason orelse "worker restarted",
                    }),
                }
            }
        }
        return out.toOwnedSlice();
    }

    /// Render the current committed `prelude.zig` source.
    pub fn renderCurrentPrelude(self: *const SessionState, gpa: std.mem.Allocator) ![]u8 {
        return renderPrelude(gpa, self.decls.items, self.vars.items);
    }

    /// Render only user-authored declarations in `prelude.zig` for `%fmt`.
    pub fn renderUserDeclsForFormat(self: *const SessionState, gpa: std.mem.Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (self.decls.items) |d| {
            try out.writer.writeAll(d.source);
            if (d.source.len == 0 or d.source[d.source.len - 1] != '\n') {
                try out.writer.writeByte('\n');
            }
        }
        return out.toOwnedSlice();
    }

    /// Analyze, classify, and prepare a Jupyter cell against the current session state.
    pub fn prepareCell(self: *const SessionState, code: []const u8) !PreparedCell {
        const gpa = self.gpa;
        const trimmed = std.mem.trim(u8, code, " \t\r\n");
        if (trimmed.len == 0) return .empty;

        // 1. Parse line & cell magics (`%reset`, `%vars`, `%time`, `%%time`, `%%release`, `%flags`, `%fmt`, `%%fmt`)
        var dir = try parseCellDirectives(gpa, code);
        defer dir.deinit(gpa);

        switch (dir) {
            .magic_reset => return .magic_reset,
            .magic_vars => return .{ .magic_vars = try self.formatVarsReport(gpa) },
            .magic_time_last => return .magic_time_last,
            .magic_flags => |args| {
                const moved = args;
                dir = .none;
                return .{ .magic_flags = moved };
            },
            .magic_fmt => |opt_src| {
                const moved = opt_src;
                dir = .none;
                return .{ .magic_fmt = moved };
            },
            .magic_error => |msg| {
                return .{ .magic_error = try makeMagicError(gpa, msg) };
            },
            .none, .compile_code => {},
        }

        const effective_code: []const u8 = switch (dir) {
            .compile_code => |cc| cc.inner_code,
            else => code,
        };
        const want_time: bool = switch (dir) {
            .compile_code => |cc| cc.want_time,
            else => false,
        };
        const release_mode: ?compiler.OptimizeMode = switch (dir) {
            .compile_code => |cc| cc.release_mode,
            else => null,
        };

        var prepared = try self.prepareZigCode(effective_code);
        switch (prepared) {
            .compile => |*c| {
                c.want_time = want_time;
                c.release_mode = release_mode;
            },
            else => {},
        }
        return prepared;
    }

    fn prepareZigCode(self: *const SessionState, code: []const u8) !PreparedCell {
        const gpa = self.gpa;
        const trimmed = std.mem.trim(u8, code, " \t\r\n");
        if (trimmed.len == 0) return .empty;

        const code_z = try gpa.dupeSentinel(u8, code, 0);
        defer gpa.free(code_z);

        const lex = scanCellTokens(code_z);
        if (!lex.has_tokens) return .empty;

        // 2. Standalone `pub fn main` cell (Cells 1-9): run verbatim, header_lines = 0, prelude untouched!
        if (lex.has_pub_main) {
            return .{
                .compile = .{
                    .kind = .passthrough_main,
                    .cell_source = try gpa.dupe(u8, code),
                    .prelude_source = try self.renderCurrentPrelude(gpa),
                    .header_lines = 0,
                    .staged = .{},
                },
            };
        }

        // Clone current session state into a staged transaction (rolled back automatically on compile failure).
        var staged: StagedTransaction = .{ .active = true };
        errdefer staged.deinit(gpa);
        for (self.decls.items) |d| try staged.decls.append(gpa, try d.clone(gpa));
        for (self.vars.items) |v| try staged.vars.append(gpa, try v.clone(gpa));

        var newly_defined_decls: std.ArrayList([]const u8) = .empty;
        defer newly_defined_decls.deinit(gpa);
        var newly_defined_vars: std.ArrayList([]const u8) = .empty;
        defer newly_defined_vars.deinit(gpa);
        var changed_decl_names: std.ArrayList([]const u8) = .empty;
        defer changed_decl_names.deinit(gpa);

        // 3. Try parsing as pure top-level container declarations (`Ast.parse` with 0 errors).
        // Must verify every root node is a real declaration (fn/const/var/test), NOT a bare
        // expression parsed as an anonymous tuple struct field (`p.x`, `dist(p)`, `2 + 3`)!
        if (!lex.has_invalid_token and !lex.unbalanced_close and lex.brace_depth == 0) {
            var tree = try std.zig.Ast.parse(gpa, code_z, .{});
            defer tree.deinit(gpa);

            if (tree.errors.len == 0 and isPureDeclarationsTree(&tree)) {
                return self.prepareContainerCell(
                    code_z,
                    &tree,
                    &staged,
                    &newly_defined_decls,
                    &newly_defined_vars,
                    &changed_decl_names,
                );
            }
        }

        // 4. Statements or mixed (declarations + statements / trailing expression) cell.
        return self.prepareStatementOrMixedCell(
            code,
            code_z,
            &staged,
            &newly_defined_decls,
            &newly_defined_vars,
            &changed_decl_names,
        );
    }

    fn prepareContainerCell(
        self: *const SessionState,
        code_z: [:0]const u8,
        tree: *const std.zig.Ast,
        staged: *StagedTransaction,
        newly_defined_decls: *std.ArrayList([]const u8),
        newly_defined_vars: *std.ArrayList([]const u8),
        changed_decl_names: *std.ArrayList([]const u8),
    ) !PreparedCell {
        const gpa = self.gpa;

        const RuntimeInit = struct {
            name: []const u8,
            is_const: bool,
            has_type: bool,
            type_slice: []const u8,
            init_slice: []const u8,
        };
        var runtime_inits: std.ArrayList(RuntimeInit) = .empty;
        defer runtime_inits.deinit(gpa);
        var decl_origins: std.ArrayList(DeclOrigin) = .empty;
        defer decl_origins.deinit(gpa);
        var var_origins: std.ArrayList(VarOrigin) = .empty;
        defer var_origins.deinit(gpa);

        const root_decls = tree.rootDecls();
        for (root_decls) |node| {
            const tag = tree.nodeTag(node);
            const node_cell_line = lineNumberAtOffset(code_z, tree.tokenStart(tree.firstToken(node)));
            switch (tag) {
                .fn_decl => {
                    var proto_buf: [1]std.zig.Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&proto_buf, node) orelse continue;
                    const name_tok = proto.name_token orelse continue;
                    const name = tree.tokenSlice(name_tok);
                    const raw_slice = nodeSourceSlice(tree, code_z, node);
                    const trimmed_raw = std.mem.trim(u8, raw_slice, " \t\r\n");
                    const pub_src = try ensurePubPrefix(gpa, raw_slice);
                    errdefer gpa.free(pub_src);
                    const added_pub = pub_src.len == trimmed_raw.len + 4 and std.mem.startsWith(u8, pub_src, "pub ");

                    const changed = try upsertDecl(gpa, &staged.decls, name, .fn_decl, pub_src);
                    gpa.free(pub_src);
                    try newly_defined_decls.append(gpa, name);
                    try decl_origins.append(gpa, .{ .name = name, .cell_line = node_cell_line, .added_pub = added_pub });
                    if (changed) try changed_decl_names.append(gpa, name);
                },
                .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
                    const vd = tree.fullVarDecl(node) orelse continue;
                    const name_tok = vd.ast.mut_token + 1;
                    const name = tree.tokenSlice(name_tok);
                    const is_const = tree.tokenTag(vd.ast.mut_token) == .keyword_const;

                    const type_slice: ?[]const u8 = if (vd.ast.type_node.unwrap()) |tn|
                        std.mem.trim(u8, nodeSourceSlice(tree, code_z, tn), " \t\r\n")
                    else
                        null;
                    const init_slice: []const u8 = if (vd.ast.init_node.unwrap()) |in_node|
                        std.mem.trim(u8, nodeSourceSlice(tree, code_z, in_node), " \t\r\n")
                    else
                        "undefined";

                    // Check if a stale/lost variable is referenced inside this initializer!
                    if (try checkStaleVarUsage(gpa, init_slice, staged.vars.items, newly_defined_vars.items)) |err_diag| {
                        staged.deinit(gpa);
                        return .{ .stale_error = err_diag };
                    }

                    const is_runtime_const = is_const and exprNeedsRuntime(init_slice, staged.vars.items);

                    if (is_const and !is_runtime_const) {
                        const raw_slice = nodeSourceSliceWithSemi(tree, code_z, node);
                        const trimmed_raw = std.mem.trim(u8, raw_slice, " \t\r\n");
                        const pub_src = try ensurePubPrefix(gpa, raw_slice);
                        errdefer gpa.free(pub_src);
                        const added_pub = pub_src.len == trimmed_raw.len + 4 and std.mem.startsWith(u8, pub_src, "pub ");

                        const changed = try upsertDecl(gpa, &staged.decls, name, .const_decl, pub_src);
                        gpa.free(pub_src);
                        try newly_defined_decls.append(gpa, name);
                        try decl_origins.append(gpa, .{ .name = name, .cell_line = node_cell_line, .added_pub = added_pub });
                        if (changed) try changed_decl_names.append(gpa, name);
                    } else {
                        try upsertVar(gpa, &staged.vars, name, is_const, type_slice, init_slice);
                        try newly_defined_vars.append(gpa, name);
                        try var_origins.append(gpa, .{ .name = name, .cell_line = node_cell_line });
                        try runtime_inits.append(gpa, .{
                            .name = name,
                            .is_const = is_const,
                            .has_type = type_slice != null,
                            .type_slice = type_slice orelse "",
                            .init_slice = init_slice,
                        });
                    }
                },
                else => {},
            }
        }

        // Propagate transitive stale-variable invalidation if any declaration was modified.
        if (changed_decl_names.items.len > 0) {
            try propagateStaleVars(gpa, staged, changed_decl_names.items, newly_defined_vars.items);
        }

        const rendered = try renderPreludeWithSpans(gpa, staged.decls.items, staged.vars.items, decl_origins.items, var_origins.items);
        const prelude_source = rendered.source;
        const prelude_spans = rendered.spans;
        errdefer {
            gpa.free(prelude_source);
            if (prelude_spans.len > 0) gpa.free(prelude_spans);
        }

        // Build cell.zig:
        // - For declarations-only with no runtime vars: verify newly defined decls exist & type-check!
        // - For top-level `var` / runtime `const` cells (like Cell C): initialize worker slots!
        var cell_out: Io.Writer.Allocating = .init(gpa);
        defer cell_out.deinit();

        try writePreludeAliasLine(&cell_out.writer, staged.decls.items, &.{}, false);
        try cell_out.writer.writeAll("pub fn main() !void {");

        // Load any existing live vars referenced by runtime_inits (and not being redeclared before use).
        if (runtime_inits.items.len > 0) {
            try writeReferencedVarLoads(&cell_out.writer, code_z, staged.vars.items, newly_defined_vars.items);
        }
        try cell_out.writer.writeByte('\n');

        // Force Zig semantic analysis of newly added non-generic declarations immediately in this cell!
        for (newly_defined_decls.items) |dname| {
            if (std.mem.eql(u8, dname, "std") or std.mem.eql(u8, dname, "rt")) continue;
            try cell_out.writer.print(
                "    comptime {{ const __T = @TypeOf(__zk_p.{s}); if (__T == type) _ = @typeInfo(__zk_p.{s}) else if (@typeInfo(__T) == .@\"fn\" and !@typeInfo(__T).@\"fn\".is_generic and @typeInfo(__T).@\"fn\".return_type != type) _ = &__zk_p.{s} else _ = __zk_p.{s}; }}\n",
                .{ dname, dname, dname, dname },
            );
        }

        for (runtime_inits.items) |ri| {
            if (ri.is_const) {
                try cell_out.writer.print(
                    "    const {s}: __zk_p.__zk_var_T_{s} = {s}; _ = try rt.slotReset(__zk_p.__zk_var_T_{s}, \"{s}\", {s}); _ = &{s};\n",
                    .{ ri.name, ri.name, ri.init_slice, ri.name, ri.name, ri.name, ri.name },
                );
            } else {
                try cell_out.writer.print(
                    "    var {s}: __zk_p.__zk_var_T_{s} = {s}; const __zk_slot_{s} = try rt.slotReset(__zk_p.__zk_var_T_{s}, \"{s}\", {s}); _ = &{s}; defer __zk_slot_{s}.* = {s};\n",
                    .{ ri.name, ri.name, ri.init_slice, ri.name, ri.name, ri.name, ri.name, ri.name, ri.name, ri.name },
                );
            }
        }
        try cell_out.writer.writeAll("}\n");

        const kind: CellKind = if (runtime_inits.items.len > 0 and newly_defined_decls.items.len > 0)
            .mixed
        else if (runtime_inits.items.len > 0)
            .statements
        else
            .declarations_only;

        const moved_staged = staged.*;
        staged.* = .{};
        return .{
            .compile = .{
                .kind = kind,
                .cell_source = try cell_out.toOwnedSlice(),
                .prelude_source = prelude_source,
                .prelude_spans = prelude_spans,
                .header_lines = wrapper.wrapped_header_lines,
                .staged = moved_staged,
            },
        };
    }

    fn prepareStatementOrMixedCell(
        self: *const SessionState,
        code: []const u8,
        code_z: [:0]const u8,
        staged: *StagedTransaction,
        newly_defined_decls: *std.ArrayList([]const u8),
        newly_defined_vars: *std.ArrayList([]const u8),
        changed_decl_names: *std.ArrayList([]const u8),
    ) !PreparedCell {
        const gpa = self.gpa;

        // Pass 1: Segment top-level items (fn decls, type const decls, top-level var statements, regular statements).
        var body_buf: Io.Writer.Allocating = .init(gpa);
        defer body_buf.deinit();

        var local_const_names: std.ArrayList([]const u8) = .empty;
        defer local_const_names.deinit(gpa);

        var has_extracted_decl = false;
        var tok = std.zig.Tokenizer.init(code_z);
        var tokens: std.ArrayList(std.zig.Token) = .empty;
        defer tokens.deinit(gpa);
        while (true) {
            const t = tok.next();
            try tokens.append(gpa, t);
            if (t.tag == .eof) break;
        }

        // First collect all top-level var names declared in this cell so stale-var checks allow re-init.
        {
            var idx: usize = 0;
            var brace: i32 = 0;
            var paren: i32 = 0;
            var bracket: i32 = 0;
            while (idx < tokens.items.len and tokens.items[idx].tag != .eof) : (idx += 1) {
                const t = tokens.items[idx];
                if (brace == 0 and paren == 0 and bracket == 0) {
                    if (t.tag == .keyword_var and idx + 1 < tokens.items.len and tokens.items[idx + 1].tag == .identifier) {
                        try newly_defined_vars.append(gpa, tokenSlice(code_z, tokens.items[idx + 1]));
                    } else if (t.tag == .keyword_const and idx + 1 < tokens.items.len and tokens.items[idx + 1].tag == .identifier) {
                        try local_const_names.append(gpa, tokenSlice(code_z, tokens.items[idx + 1]));
                    }
                }
                updateDepth(t.tag, &brace, &paren, &bracket);
            }
        }

        // Check for references to stale/lost session vars BEFORE doing any codegen or compile!
        if (try checkStaleVarUsage(gpa, code, staged.vars.items, newly_defined_vars.items)) |err_diag| {
            staged.deinit(gpa);
            return .{ .stale_error = err_diag };
        }

        // Pass 2: Walk top-level statements/declarations, preserving exact line counts!
        var decl_origins: std.ArrayList(DeclOrigin) = .empty;
        defer decl_origins.deinit(gpa);
        var var_origins: std.ArrayList(VarOrigin) = .empty;
        defer var_origins.deinit(gpa);
        var cursor: usize = 0;
        var ti: usize = 0;
        var brace_d: i32 = 0;
        var paren_d: i32 = 0;
        var bracket_d: i32 = 0;
        var at_stmt_start = true;

        while (ti < tokens.items.len and tokens.items[ti].tag != .eof) {
            const t = tokens.items[ti];
            if (t.tag == .doc_comment or t.tag == .container_doc_comment) {
                ti += 1;
                continue;
            }

            if (brace_d == 0 and paren_d == 0 and bracket_d == 0 and at_stmt_start) {
                // Case 2a: Top-level `[pub] fn <name>(...) ... { ... }`
                const fn_idx: ?usize = if (t.tag == .keyword_fn)
                    ti
                else if (t.tag == .keyword_pub and ti + 1 < tokens.items.len and tokens.items[ti + 1].tag == .keyword_fn)
                    ti + 1
                else
                    null;

                if (fn_idx) |fi| {
                    if (findFnEndToken(tokens.items, fi)) |end_ti| {
                        const start_off = t.loc.start;
                        const end_off = tokens.items[end_ti].loc.end;
                        if (start_off > cursor) try body_buf.writer.writeAll(code[cursor..start_off]);

                        if (fi + 1 < tokens.items.len and tokens.items[fi + 1].tag == .identifier) {
                            const fn_name = tokenSlice(code_z, tokens.items[fi + 1]);
                            const raw_fn = code[start_off..end_off];
                            const trimmed_raw = std.mem.trim(u8, raw_fn, " \t\r\n");
                            const pub_src = try ensurePubPrefix(gpa, raw_fn);
                            errdefer gpa.free(pub_src);
                            const added_pub = pub_src.len == trimmed_raw.len + 4 and std.mem.startsWith(u8, pub_src, "pub ");
                            const changed = try upsertDecl(gpa, &staged.decls, fn_name, .fn_decl, pub_src);
                            gpa.free(pub_src);
                            try newly_defined_decls.append(gpa, fn_name);
                            try decl_origins.append(gpa, .{
                                .name = fn_name,
                                .cell_line = lineNumberAtOffset(code, start_off),
                                .added_pub = added_pub,
                            });
                            if (changed) try changed_decl_names.append(gpa, fn_name);
                            has_extracted_decl = true;
                        }

                        // Emit exact same number of newlines so line numbers below never drift!
                        try writeNewlinePlaceholders(&body_buf.writer, code[start_off..end_off]);
                        cursor = end_off;
                        ti = end_ti + 1;
                        at_stmt_start = true;
                        continue;
                    }
                }

                // Case 2b: Top-level `[pub] const <name> = [packed|extern] (struct|enum|union|error) ... ;`
                const const_idx: ?usize = if (t.tag == .keyword_const)
                    ti
                else if (t.tag == .keyword_pub and ti + 1 < tokens.items.len and tokens.items[ti + 1].tag == .keyword_const)
                    ti + 1
                else
                    null;

                if (const_idx) |ci| {
                    if (isTopLevelTypeConst(tokens.items, ci)) {
                        if (findSemiEndToken(tokens.items, ci)) |end_ti| {
                            const start_off = t.loc.start;
                            const end_off = tokens.items[end_ti].loc.end;
                            if (start_off > cursor) try body_buf.writer.writeAll(code[cursor..start_off]);

                            const cname = tokenSlice(code_z, tokens.items[ci + 1]);
                            const raw_const = code[start_off..end_off];
                            const trimmed_raw = std.mem.trim(u8, raw_const, " \t\r\n");
                            const pub_src = try ensurePubPrefix(gpa, raw_const);
                            errdefer gpa.free(pub_src);
                            const added_pub = pub_src.len == trimmed_raw.len + 4 and std.mem.startsWith(u8, pub_src, "pub ");
                            const changed = try upsertDecl(gpa, &staged.decls, cname, .const_decl, pub_src);
                            gpa.free(pub_src);
                            try newly_defined_decls.append(gpa, cname);
                            try decl_origins.append(gpa, .{
                                .name = cname,
                                .cell_line = lineNumberAtOffset(code, start_off),
                                .added_pub = added_pub,
                            });
                            if (changed) try changed_decl_names.append(gpa, cname);
                            has_extracted_decl = true;

                            try writeNewlinePlaceholders(&body_buf.writer, code[start_off..end_off]);
                            cursor = end_off;
                            ti = end_ti + 1;
                            at_stmt_start = true;
                            continue;
                        }
                    }
                }

                // Case 2c: Top-level `var <name>[: Type] = <init>;` -> persist in worker slot!
                if (t.tag == .keyword_var and ti + 1 < tokens.items.len and tokens.items[ti + 1].tag == .identifier) {
                    if (findSemiEndToken(tokens.items, ti)) |end_ti| {
                        const start_off = t.loc.start;
                        const end_off = tokens.items[end_ti].loc.end;
                        const vname = tokenSlice(code_z, tokens.items[ti + 1]);
                        if (parseTopLevelVarPieces(code, tokens.items, ti, end_ti)) |vp| {
                            if (start_off > cursor) try body_buf.writer.writeAll(code[cursor..start_off]);

                            try upsertVar(gpa, &staged.vars, vname, false, vp.type_slice, vp.init_slice);
                            try var_origins.append(gpa, .{
                                .name = vname,
                                .cell_line = lineNumberAtOffset(code, start_off),
                            });

                            // Keep exact same line count: emit `var name: __zk_p.__zk_var_T_name = <init>; const __zk_slot_...`
                            try body_buf.writer.print(
                                "var {s}: __zk_p.__zk_var_T_{s} = {s}; const __zk_slot_{s} = try rt.slotReset(__zk_p.__zk_var_T_{s}, \"{s}\", {s}); _ = &{s}; defer __zk_slot_{s}.* = {s};",
                                .{ vname, vname, vp.init_slice, vname, vname, vname, vname, vname, vname, vname },
                            );
                            cursor = end_off;
                            ti = end_ti + 1;
                            at_stmt_start = true;
                            continue;
                        }
                    }
                }
            }

            updateDepth(t.tag, &brace_d, &paren_d, &bracket_d);
            if (brace_d == 0 and paren_d == 0 and bracket_d == 0) {
                at_stmt_start = (t.tag == .semicolon or t.tag == .r_brace);
            } else {
                at_stmt_start = false;
            }
            ti += 1;
        }

        if (cursor < code.len) {
            try body_buf.writer.writeAll(code[cursor..]);
        }

        const raw_body = try body_buf.toOwnedSlice();
        defer gpa.free(raw_body);

        // Pass 3: Check for trailing expression without `;` -> wrap in `rt.show(<expr>);`!
        const final_body = try maybeWrapTrailingExpression(gpa, raw_body);
        defer gpa.free(final_body);

        // Propagate stale invalidation if any extracted declaration changed.
        if (changed_decl_names.items.len > 0) {
            try propagateStaleVars(gpa, staged, changed_decl_names.items, newly_defined_vars.items);
        }

        const rendered = try renderPreludeWithSpans(gpa, staged.decls.items, staged.vars.items, decl_origins.items, var_origins.items);
        const prelude_source = rendered.source;
        const prelude_spans = rendered.spans;
        errdefer {
            gpa.free(prelude_source);
            if (prelude_spans.len > 0) gpa.free(prelude_spans);
        }

        // Assemble cell.zig with FIXED 2-line header (`header_lines = 2`)!
        var cell_out: Io.Writer.Allocating = .init(gpa);
        defer cell_out.deinit();

        // Exclude any names declared locally in this cell from line 1's prelude aliases so Zig never reports shadowing!
        // Skip names that were extracted into prelude.zig (`newly_defined_decls`) so the cell still aliases them.
        var shadowed: std.ArrayList([]const u8) = .empty;
        defer shadowed.deinit(gpa);
        for (newly_defined_vars.items) |n| try shadowed.append(gpa, n);
        for (local_const_names.items) |n| {
            if (!containsConstStr(newly_defined_decls.items, n)) {
                try shadowed.append(gpa, n);
            }
        }

        const uses_init = std.mem.indexOf(u8, final_body, "init.") != null;

        // Line 1: fixed single-line imports + prelude symbol aliases
        try writePreludeAliasLine(&cell_out.writer, staged.decls.items, shadowed.items, true);

        // Line 2: `pub fn main(...) !void {` + lazy slot loads ONLY for persisted vars referenced in this cell!
        if (uses_init) {
            try cell_out.writer.writeAll("pub fn main(init: std.process.Init) !void {");
        } else {
            try cell_out.writer.writeAll("pub fn main() !void {");
        }
        try writeReferencedVarLoads(&cell_out.writer, final_body, staged.vars.items, shadowed.items);
        try cell_out.writer.writeByte('\n');

        // Line 3..N: user cell body verbatim (exact line mapping: raw_line - 2 == user_line!)
        try cell_out.writer.writeAll(final_body);
        if (final_body.len == 0 or final_body[final_body.len - 1] != '\n') {
            try cell_out.writer.writeByte('\n');
        }
        try cell_out.writer.writeAll("}\n");

        const moved_staged = staged.*;
        staged.* = .{};
        return .{
            .compile = .{
                .kind = if (has_extracted_decl) .mixed else .statements,
                .cell_source = try cell_out.toOwnedSlice(),
                .prelude_source = prelude_source,
                .prelude_spans = prelude_spans,
                .header_lines = wrapper.wrapped_header_lines,
                .staged = moved_staged,
            },
        };
    }
};

// ============================================================================
// Internal Helpers: AST Scanning, Prelude Rendering, Trailing Expr Wrapping
// ============================================================================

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

const CellLexScan = struct {
    has_pub_main: bool = false,
    has_tokens: bool = false,
    has_invalid_token: bool = false,
    unbalanced_close: bool = false,
    brace_depth: i32 = 0,
};

fn scanCellTokens(source_z: [:0]const u8) CellLexScan {
    var scan: CellLexScan = .{};
    var tok = std.zig.Tokenizer.init(source_z);
    var prev2: std.zig.Token.Tag = .eof;
    var prev1: std.zig.Token.Tag = .eof;

    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        if (t.tag != .doc_comment and t.tag != .container_doc_comment) {
            scan.has_tokens = true;
        }
        if (t.tag == .invalid) scan.has_invalid_token = true;

        if (scan.brace_depth == 0 and prev2 == .keyword_pub and prev1 == .keyword_fn and t.tag == .identifier) {
            if (std.mem.eql(u8, source_z[t.loc.start..t.loc.end], "main")) {
                scan.has_pub_main = true;
            }
        }
        switch (t.tag) {
            .l_brace => scan.brace_depth += 1,
            .r_brace => {
                scan.brace_depth -= 1;
                if (scan.brace_depth < 0) scan.unbalanced_close = true;
            },
            else => {},
        }
        if (t.tag != .doc_comment and t.tag != .container_doc_comment) {
            prev2 = prev1;
            prev1 = t.tag;
        }
    }
    return scan;
}

fn tokenSlice(src: []const u8, t: std.zig.Token) []const u8 {
    return src[t.loc.start..t.loc.end];
}

fn updateDepth(tag: std.zig.Token.Tag, brace: *i32, paren: *i32, bracket: *i32) void {
    switch (tag) {
        .l_brace => brace.* += 1,
        .r_brace => brace.* -= 1,
        .l_paren => paren.* += 1,
        .r_paren => paren.* -= 1,
        .l_bracket => bracket.* += 1,
        .r_bracket => bracket.* -= 1,
        else => {},
    }
}

fn findFnEndToken(tokens: []const std.zig.Token, fn_idx: usize) ?usize {
    var i = fn_idx + 1;
    var brace: i32 = 0;
    var saw_lbrace = false;
    while (i < tokens.len and tokens[i].tag != .eof) : (i += 1) {
        switch (tokens[i].tag) {
            .l_brace => {
                brace += 1;
                saw_lbrace = true;
            },
            .r_brace => {
                brace -= 1;
                if (saw_lbrace and brace == 0) return i;
            },
            .semicolon => if (!saw_lbrace) return null, // extern fn prototype without body
            else => {},
        }
    }
    return null;
}

fn findSemiEndToken(tokens: []const std.zig.Token, start_idx: usize) ?usize {
    var i = start_idx + 1;
    var brace: i32 = 0;
    var paren: i32 = 0;
    var bracket: i32 = 0;
    while (i < tokens.len and tokens[i].tag != .eof) : (i += 1) {
        const tag = tokens[i].tag;
        if (brace == 0 and paren == 0 and bracket == 0 and tag == .semicolon) {
            return i;
        }
        updateDepth(tag, &brace, &paren, &bracket);
    }
    return null;
}

fn isTopLevelTypeConst(tokens: []const std.zig.Token, const_idx: usize) bool {
    if (const_idx + 3 >= tokens.len) return false;
    if (tokens[const_idx + 1].tag != .identifier) return false;
    // Skip optional `: type` before `=`
    const eq_idx: usize = const_idx + 2;
    if (tokens[eq_idx].tag != .equal) return false;
    var rhs = eq_idx + 1;
    if (rhs >= tokens.len) return false;
    if (tokens[rhs].tag == .keyword_packed or tokens[rhs].tag == .keyword_extern) {
        rhs += 1;
        if (rhs >= tokens.len) return false;
    }
    return switch (tokens[rhs].tag) {
        .keyword_struct, .keyword_enum, .keyword_union, .keyword_error => true,
        else => false,
    };
}

const VarPieces = struct {
    type_slice: ?[]const u8,
    init_slice: []const u8,
};

fn parseTopLevelVarPieces(code: []const u8, tokens: []const std.zig.Token, var_idx: usize, semi_idx: usize) ?VarPieces {
    // Expect: var <ident> [: <type>] = <init> ;
    if (var_idx + 3 > semi_idx) return null;
    if (tokens[var_idx + 1].tag != .identifier) return null;

    var eq_idx: ?usize = null;
    var colon_idx: ?usize = null;
    var i = var_idx + 2;
    var brace: i32 = 0;
    var paren: i32 = 0;
    var bracket: i32 = 0;

    while (i < semi_idx) : (i += 1) {
        const tag = tokens[i].tag;
        if (brace == 0 and paren == 0 and bracket == 0) {
            if (tag == .colon and colon_idx == null and eq_idx == null) {
                colon_idx = i;
            } else if (tag == .equal and eq_idx == null) {
                eq_idx = i;
                break;
            }
        }
        updateDepth(tag, &brace, &paren, &bracket);
    }

    const eq = eq_idx orelse return null;
    if (eq + 1 >= semi_idx) return null;

    const type_slice: ?[]const u8 = if (colon_idx) |ci| blk: {
        const ts = std.mem.trim(u8, code[tokens[ci].loc.end..tokens[eq].loc.start], " \t\r\n");
        break :blk if (ts.len > 0) ts else null;
    } else null;

    const init_slice = std.mem.trim(u8, code[tokens[eq].loc.end..tokens[semi_idx].loc.start], " \t\r\n");
    if (init_slice.len == 0) return null;
    return .{
        .type_slice = type_slice,
        .init_slice = init_slice,
    };
}

fn writeNewlinePlaceholders(w: *Io.Writer, slice: []const u8) !void {
    for (slice) |ch| {
        if (ch == '\n') try w.writeByte('\n');
    }
}

fn nodeSourceSlice(tree: *const std.zig.Ast, code_z: [:0]const u8, node: std.zig.Ast.Node.Index) []const u8 {
    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    const start = tree.tokenStart(first_tok);
    const end = tree.tokenStart(last_tok) + tree.tokenSlice(last_tok).len;
    return code_z[start..end];
}

fn nodeSourceSliceWithSemi(tree: *const std.zig.Ast, code_z: [:0]const u8, node: std.zig.Ast.Node.Index) []const u8 {
    const first_tok = tree.firstToken(node);
    var last_tok = tree.lastToken(node);
    if (last_tok + 1 < tree.tokens.len and tree.tokenTag(last_tok + 1) == .semicolon) {
        last_tok += 1;
    }
    const start = tree.tokenStart(first_tok);
    const end = tree.tokenStart(last_tok) + tree.tokenSlice(last_tok).len;
    return code_z[start..end];
}

fn ensurePubPrefix(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "pub ") or std.mem.startsWith(u8, trimmed, "pub\t")) {
        return gpa.dupe(u8, trimmed);
    }
    return std.fmt.allocPrint(gpa, "pub {s}", .{trimmed});
}

fn extractIdentifiers(gpa: std.mem.Allocator, src: []const u8, exclude_self: ?[]const u8) ![][]u8 {
    const src_z = try gpa.dupeSentinel(u8, src, 0);
    defer gpa.free(src_z);

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s);
        list.deinit(gpa);
    }

    var tok = std.zig.Tokenizer.init(src_z);
    var prev_tag: std.zig.Token.Tag = .eof;
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        if (t.tag == .identifier and prev_tag != .period) {
            const ident = src_z[t.loc.start..t.loc.end];
            if (!std.mem.eql(u8, ident, "std") and
                !std.mem.eql(u8, ident, "rt") and
                !std.mem.eql(u8, ident, "_") and
                (exclude_self == null or !std.mem.eql(u8, ident, exclude_self.?)))
            {
                if (!containsStr(list.items, ident)) {
                    try list.append(gpa, try gpa.dupe(u8, ident));
                }
            }
        }
        if (t.tag != .doc_comment and t.tag != .container_doc_comment) {
            prev_tag = t.tag;
        }
    }
    return list.toOwnedSlice(gpa);
}

fn upsertDecl(
    gpa: std.mem.Allocator,
    decls: *std.ArrayList(DeclEntry),
    name: []const u8,
    kind: DeclKind,
    pub_source: []const u8,
) !bool {
    const deps = try extractIdentifiers(gpa, pub_source, name);
    errdefer freeStringList(gpa, deps);

    for (decls.items) |*existing| {
        if (std.mem.eql(u8, existing.name, name)) {
            if (existing.kind == kind and std.mem.eql(u8, existing.source, pub_source)) {
                freeStringList(gpa, deps);
                return false; // identical declaration: zero change!
            }
            const new_src = try gpa.dupe(u8, pub_source);
            gpa.free(existing.source);
            freeStringList(gpa, existing.deps);
            existing.kind = kind;
            existing.source = new_src;
            existing.deps = deps;
            existing.version += 1;
            return true;
        }
    }

    const name_copy = try gpa.dupe(u8, name);
    errdefer gpa.free(name_copy);
    const src_copy = try gpa.dupe(u8, pub_source);
    errdefer gpa.free(src_copy);

    try decls.append(gpa, .{
        .name = name_copy,
        .kind = kind,
        .source = src_copy,
        .deps = deps,
        .version = 1,
    });
    return true;
}

fn upsertVar(
    gpa: std.mem.Allocator,
    vars: *std.ArrayList(VarEntry),
    name: []const u8,
    is_const: bool,
    type_slice: ?[]const u8,
    init_slice: []const u8,
) !void {
    const dep_src = if (type_slice) |ts|
        try std.fmt.allocPrint(gpa, "{s} {s}", .{ ts, init_slice })
    else
        try gpa.dupe(u8, init_slice);
    defer gpa.free(dep_src);

    const deps = try extractIdentifiers(gpa, dep_src, name);
    errdefer freeStringList(gpa, deps);

    const t_copy = if (type_slice) |ts| try gpa.dupe(u8, ts) else null;
    errdefer if (t_copy) |t| gpa.free(t);
    const i_copy = try gpa.dupe(u8, init_slice);
    errdefer gpa.free(i_copy);

    for (vars.items, 0..) |*existing, idx| {
        if (std.mem.eql(u8, existing.name, name)) {
            var moved = vars.orderedRemove(idx);
            if (moved.type_expr) |old| gpa.free(old);
            gpa.free(moved.init_expr);
            freeStringList(gpa, moved.deps);
            if (moved.stale_reason) |r| gpa.free(r);
            moved.is_const = is_const;
            moved.type_expr = t_copy;
            moved.init_expr = i_copy;
            moved.deps = deps;
            moved.status = .live;
            moved.stale_reason = null;
            // Move re-initialized var to the end so topological @TypeOf order in prelude.zig stays valid.
            try vars.append(gpa, moved);
            return;
        }
    }

    const name_copy = try gpa.dupe(u8, name);
    errdefer gpa.free(name_copy);

    try vars.append(gpa, .{
        .name = name_copy,
        .is_const = is_const,
        .type_expr = t_copy,
        .init_expr = i_copy,
        .deps = deps,
        .status = .live,
        .stale_reason = null,
    });
}

fn propagateStaleVars(
    gpa: std.mem.Allocator,
    staged: *StagedTransaction,
    changed_roots: []const []const u8,
    redeclared_vars: []const []const u8,
) !void {
    // Compute transitive closure of changed declarations (e.g. Point -> Line -> Segment).
    var affected: std.ArrayList([]const u8) = .empty;
    defer affected.deinit(gpa);
    for (changed_roots) |root| try affected.append(gpa, root);

    var grew = true;
    while (grew) {
        grew = false;
        for (staged.decls.items) |d| {
            if (containsConstStr(affected.items, d.name)) continue;
            for (d.deps) |dep| {
                if (containsConstStr(affected.items, dep)) {
                    try affected.append(gpa, d.name);
                    grew = true;
                    break;
                }
            }
        }
    }

    // Mark any persisted variable depending on an affected declaration (or another stale var) as `.stale`!
    var stale_grew = true;
    while (stale_grew) {
        stale_grew = false;
        for (staged.vars.items) |*v| {
            if (v.status == .stale) continue;
            if (containsConstStr(redeclared_vars, v.name)) continue;

            var cause: ?[]const u8 = null;
            for (v.deps) |dep| {
                if (containsConstStr(affected.items, dep)) {
                    cause = dep;
                    break;
                }
                for (staged.vars.items) |other| {
                    if (other.status == .stale and std.mem.eql(u8, other.name, dep)) {
                        cause = other.stale_reason orelse other.name;
                        break;
                    }
                }
                if (cause != null) break;
            }

            if (cause) |c| {
                v.status = .stale;
                if (v.stale_reason) |old| gpa.free(old);
                v.stale_reason = try gpa.dupe(u8, c);
                try staged.invalidated_slots.append(gpa, try gpa.dupe(u8, v.name));
                stale_grew = true;
            }
        }
    }
}

fn exprNeedsRuntime(init_expr: []const u8, existing_vars: []const VarEntry) bool {
    if (std.mem.indexOf(u8, init_expr, "try ") != null or
        std.mem.indexOf(u8, init_expr, "rt.") != null or
        std.mem.indexOf(u8, init_expr, "std.debug") != null or
        std.mem.indexOf(u8, init_expr, "init.") != null)
    {
        return true;
    }
    if (existing_vars.len == 0) return false;

    for (existing_vars) |v| {
        if (referencesIdentifier(init_expr, v.name)) return true;
    }
    return false;
}

fn checkStaleVarUsage(
    gpa: std.mem.Allocator,
    code: []const u8,
    vars: []const VarEntry,
    redeclared_vars: []const []const u8,
) !?wrapper.RemappedDiagnostics {
    for (vars) |v| {
        if (v.status == .live) continue;
        if (containsConstStr(redeclared_vars, v.name)) continue;
        if (!referencesIdentifier(code, v.name)) continue;

        const ename = try gpa.dupe(u8, "StaleVariableError");
        errdefer gpa.free(ename);

        const evalue = if (v.status == .stale)
            try std.fmt.allocPrint(
                gpa,
                "Stale variable '{s}': its type depends on '{s}' which was redefined. Re-initialize it with 'var {s} = ...'.",
                .{ v.name, v.stale_reason orelse "a redefined type", v.name },
            )
        else
            try std.fmt.allocPrint(
                gpa,
                "Stale variable '{s}': live value was lost ({s}). Re-initialize it with 'var {s} = ...'.",
                .{ v.name, v.stale_reason orelse "worker restarted", v.name },
            );
        errdefer gpa.free(evalue);

        const tb = try gpa.alloc([]u8, 1);
        errdefer gpa.free(tb);
        tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });
        return .{ .ename = ename, .evalue = evalue, .traceback = tb };
    }
    return null;
}

const CellDirective = union(enum) {
    none,
    magic_reset,
    magic_vars,
    magic_time_last,
    magic_flags: []u8,
    magic_fmt: ?[]u8,
    magic_error: []u8,
    compile_code: struct {
        inner_code: []u8,
        want_time: bool,
        release_mode: ?compiler.OptimizeMode,
    },

    fn deinit(self: *CellDirective, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .none, .magic_reset, .magic_vars, .magic_time_last => {},
            .magic_flags => |s| gpa.free(s),
            .magic_fmt => |opt| if (opt) |s| gpa.free(s),
            .magic_error => |s| gpa.free(s),
            .compile_code => |c| gpa.free(c.inner_code),
        }
        self.* = .none;
    }
};

fn makeMagicError(gpa: std.mem.Allocator, msg: []const u8) !wrapper.RemappedDiagnostics {
    const ename = try gpa.dupe(u8, "MagicError");
    errdefer gpa.free(ename);
    const evalue = try gpa.dupe(u8, msg);
    errdefer gpa.free(evalue);
    const tb = try gpa.alloc([]u8, 1);
    errdefer gpa.free(tb);
    tb[0] = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ ename, evalue });
    return .{ .ename = ename, .evalue = evalue, .traceback = tb };
}

fn stripInlineComment(s: []const u8) []const u8 {
    if (std.mem.indexOf(u8, s, "//")) |idx| {
        return std.mem.trim(u8, s[0..idx], " \t\r");
    }
    return std.mem.trim(u8, s, " \t\r");
}

fn hasNonCommentCode(slice: []const u8) bool {
    var it = std.mem.splitScalar(u8, slice, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and !std.mem.startsWith(u8, line, "//")) return true;
    }
    return false;
}

fn buildPreservedLineCode(gpa: std.mem.Allocator, leading_newlines: usize, tail: []const u8) ![]u8 {
    const buf = try gpa.alloc(u8, leading_newlines + tail.len);
    @memset(buf[0..leading_newlines], '\n');
    if (tail.len > 0) @memcpy(buf[leading_newlines..], tail);
    return buf;
}

fn parseCellDirectives(gpa: std.mem.Allocator, code: []const u8) !CellDirective {
    // Locate first non-blank, non-`//` line while tracking exact line index and byte bounds.
    var pos: usize = 0;
    var line_idx: usize = 0;
    while (pos < code.len) {
        const nl = std.mem.indexOfScalarPos(u8, code, pos, '\n') orelse code.len;
        const next_pos = if (nl < code.len) nl + 1 else code.len;
        const trimmed = std.mem.trim(u8, code[pos..nl], " \t\r");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "//")) {
            pos = next_pos;
            line_idx += 1;
            continue;
        }
        if (trimmed[0] != '%') return .none;

        // Cell magic(s): `%%time`, `%%release [fast|safe|small]`, `%%fmt` (stackable!)
        if (std.mem.startsWith(u8, trimmed, "%%")) {
            var want_time = false;
            var want_fmt = false;
            var release_mode: ?compiler.OptimizeMode = null;

            var cur_pos = pos;
            var cur_line = line_idx;
            var body_start = next_pos;
            var body_line_idx = line_idx + 1;

            while (cur_pos < code.len) {
                const c_nl = std.mem.indexOfScalarPos(u8, code, cur_pos, '\n') orelse code.len;
                const c_next = if (c_nl < code.len) c_nl + 1 else code.len;
                const c_trim = std.mem.trim(u8, code[cur_pos..c_nl], " \t\r");

                if (c_trim.len == 0 or std.mem.startsWith(u8, c_trim, "//")) {
                    cur_pos = c_next;
                    cur_line += 1;
                    continue;
                }
                if (!std.mem.startsWith(u8, c_trim, "%%")) break;

                const clean = stripInlineComment(c_trim);
                var tok_it = std.mem.tokenizeAny(u8, clean, " \t");
                const cmd = tok_it.next() orelse break;

                if (std.mem.eql(u8, cmd, "%%time")) {
                    if (tok_it.next() != null) {
                        return .{ .magic_error = try gpa.dupe(u8, "Usage: %%time (takes no arguments on the directive line)") };
                    }
                    want_time = true;
                } else if (std.mem.eql(u8, cmd, "%%release")) {
                    const arg = tok_it.next();
                    if (tok_it.next() != null) {
                        return .{ .magic_error = try gpa.dupe(u8, "Usage: %%release [fast|safe|small]") };
                    }
                    if (arg) |mode_str| {
                        const mode = compiler.OptimizeMode.parse(mode_str) orelse {
                            return .{ .magic_error = try std.fmt.allocPrint(
                                gpa,
                                "Invalid %%release mode '{s}'. Expected: fast, safe, small, or debug.",
                                .{mode_str},
                            ) };
                        };
                        release_mode = mode;
                    } else {
                        release_mode = .fast;
                    }
                } else if (std.mem.eql(u8, cmd, "%%fmt")) {
                    if (tok_it.next() != null) {
                        return .{ .magic_error = try gpa.dupe(u8, "Usage: %%fmt (formats the Zig code in this cell)") };
                    }
                    want_fmt = true;
                } else {
                    return .{ .magic_error = try std.fmt.allocPrint(
                        gpa,
                        "Unknown cell magic '{s}'. Supported: %%time, %%release [fast|safe|small], %%fmt.",
                        .{cmd},
                    ) };
                }

                body_start = c_next;
                body_line_idx = cur_line + 1;
                cur_pos = c_next;
                cur_line += 1;
            }

            const tail = code[body_start..];
            if (want_fmt) {
                return .{ .magic_fmt = try gpa.dupe(u8, tail) };
            }
            return .{
                .compile_code = .{
                    .inner_code = try buildPreservedLineCode(gpa, body_line_idx, tail),
                    .want_time = want_time,
                    .release_mode = release_mode,
                },
            };
        }

        // Single-`%` line magic: `%reset`, `%vars`, `%time [code]`, `%flags [args]`, `%fmt [code]`
        const space_idx = std.mem.indexOfAny(u8, trimmed, " \t");
        const cmd = if (space_idx) |si| trimmed[0..si] else trimmed;
        const raw_rest = if (space_idx) |si| std.mem.trim(u8, trimmed[si..], " \t\r") else "";
        const clean_rest = stripInlineComment(raw_rest);
        const after_line = code[next_pos..];
        const more_code = hasNonCommentCode(after_line);

        if (std.mem.eql(u8, cmd, "%reset")) {
            if (clean_rest.len > 0 or more_code) {
                return .{ .magic_error = try gpa.dupe(u8, "Usage: %reset (must be the only statement in the cell)") };
            }
            return .magic_reset;
        }
        if (std.mem.eql(u8, cmd, "%vars")) {
            if (clean_rest.len > 0 or more_code) {
                return .{ .magic_error = try gpa.dupe(u8, "Usage: %vars (must be the only statement in the cell)") };
            }
            return .magic_vars;
        }
        if (std.mem.eql(u8, cmd, "%flags")) {
            if (more_code) {
                return .{ .magic_error = try gpa.dupe(u8, "Usage: %flags [--reset | -Doptimize=... | -freference-trace[=N] | -Dcpu=...]") };
            }
            return .{ .magic_flags = try gpa.dupe(u8, clean_rest) };
        }
        if (std.mem.eql(u8, cmd, "%time")) {
            if (clean_rest.len == 0 and !more_code) {
                return .magic_time_last;
            }
            if (raw_rest.len > 0) {
                var inner: Io.Writer.Allocating = .init(gpa);
                defer inner.deinit();
                for (0..line_idx) |_| try inner.writer.writeByte('\n');
                try inner.writer.writeAll(raw_rest);
                if (after_line.len > 0) {
                    try inner.writer.writeByte('\n');
                    try inner.writer.writeAll(after_line);
                }
                return .{
                    .compile_code = .{
                        .inner_code = try inner.toOwnedSlice(),
                        .want_time = true,
                        .release_mode = null,
                    },
                };
            }
            return .{
                .compile_code = .{
                    .inner_code = try buildPreservedLineCode(gpa, line_idx + 1, after_line),
                    .want_time = true,
                    .release_mode = null,
                },
            };
        }
        if (std.mem.eql(u8, cmd, "%fmt")) {
            if (clean_rest.len == 0 and !more_code) {
                return .{ .magic_fmt = null };
            }
            if (raw_rest.len > 0) {
                if (more_code) {
                    const combined = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ raw_rest, after_line });
                    return .{ .magic_fmt = combined };
                }
                return .{ .magic_fmt = try gpa.dupe(u8, raw_rest) };
            }
            return .{ .magic_fmt = try gpa.dupe(u8, after_line) };
        }

        return .{ .magic_error = try std.fmt.allocPrint(
            gpa,
            "Unknown magic '{s}'. Supported: %vars, %reset, %time, %%time, %%release [fast|safe|small], %flags, %fmt, %%fmt.",
            .{cmd},
        ) };
    }
    return .none;
}

/// Extract a single magic directive (`%reset`, `%vars`, ...) ignoring blank and `//` comment lines.
pub fn extractMagicCommand(code: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, code, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        if (found != null) return null; // multiple non-comment lines -> not a standalone magic cell
        if (line[0] != '%') return null;
        // Strip optional trailing inline `//` comment
        const cmd = if (std.mem.indexOf(u8, line, "//")) |cidx|
            std.mem.trim(u8, line[0..cidx], " \t")
        else
            line;
        found = cmd;
    }
    return found;
}

/// Zero-allocation Zig-lexical identifier scanner that ignores `//` comments, `\\` multiline strings,
/// `"..."` string literals, `'...'` char literals, `@builtins`, and `.field` member accesses.
fn referencesIdentifier(code: []const u8, name: []const u8) bool {
    if (name.len == 0 or std.mem.indexOf(u8, code, name) == null) return false;

    var i: usize = 0;
    var prev_non_ws: u8 = 0;
    while (i < code.len) {
        const c = code[i];
        // Whitespace
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
            continue;
        }
        // Line comment `// ...`
        if (c == '/' and i + 1 < code.len and code[i + 1] == '/') {
            i += 2;
            while (i < code.len and code[i] != '\n') : (i += 1) {}
            continue;
        }
        // Multiline string literal `\\ ...`
        if (c == '\\' and i + 1 < code.len and code[i + 1] == '\\') {
            i += 2;
            while (i < code.len and code[i] != '\n') : (i += 1) {}
            prev_non_ws = '"';
            continue;
        }
        // Quoted string `"..."` or char `'...'`
        if (c == '"' or c == '\'') {
            const quote = c;
            i += 1;
            while (i < code.len) {
                if (code[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (code[i] == quote) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            prev_non_ws = quote;
            continue;
        }
        // Identifier token `[A-Za-z_][A-Za-z0-9_]*`
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < code.len and isIdentChar(code[i])) : (i += 1) {}
            if (prev_non_ws != '.' and prev_non_ws != '@' and std.mem.eql(u8, code[start..i], name)) {
                return true;
            }
            prev_non_ws = 'a';
            continue;
        }
        prev_non_ws = c;
        i += 1;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const DeclOrigin = struct {
    name: []const u8,
    cell_line: usize,
    added_pub: bool,
};

const VarOrigin = struct {
    name: []const u8,
    cell_line: usize,
};

const RenderedPrelude = struct {
    source: []u8,
    spans: []wrapper.PreludeLineSpan,
};

fn lineNumberAtOffset(src: []const u8, byte_off: usize) usize {
    const limit = @min(byte_off, src.len);
    var line: usize = 1;
    for (src[0..limit]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

fn countNewlines(slice: []const u8) usize {
    var n: usize = 0;
    for (slice) |ch| {
        if (ch == '\n') n += 1;
    }
    return n;
}

fn renderPrelude(gpa: std.mem.Allocator, decls: []const DeclEntry, vars: []const VarEntry) ![]u8 {
    const r = try renderPreludeWithSpans(gpa, decls, vars, &.{}, &.{});
    if (r.spans.len > 0) gpa.free(r.spans);
    return r.source;
}

fn renderPreludeWithSpans(
    gpa: std.mem.Allocator,
    decls: []const DeclEntry,
    vars: []const VarEntry,
    decl_origins: []const DeclOrigin,
    var_origins: []const VarOrigin,
) !RenderedPrelude {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var spans: std.ArrayList(wrapper.PreludeLineSpan) = .empty;
    errdefer spans.deinit(gpa);

    var cur_line: usize = 1;
    const has_std = hasDeclNamed(decls, "std");
    const has_rt = hasDeclNamed(decls, "rt");
    if (!has_std) {
        try out.writer.writeAll("pub const std = @import(\"std\");\n");
        cur_line += 1;
    }
    if (!has_rt) {
        try out.writer.writeAll("pub const rt = @import(\"kernel_rt\");\n");
        cur_line += 1;
    }

    for (decls) |d| {
        const start_line = cur_line;
        try out.writer.writeAll(d.source);
        var line_count = countNewlines(d.source);
        if (d.source.len == 0 or d.source[d.source.len - 1] != '\n') {
            try out.writer.writeByte('\n');
            line_count += 1;
        }
        const end_line = start_line + (if (line_count > 0) line_count - 1 else 0);
        cur_line += line_count;

        for (decl_origins) |orig| {
            if (std.mem.eql(u8, orig.name, d.name)) {
                try spans.append(gpa, .{
                    .prelude_start = start_line,
                    .prelude_end = end_line,
                    .cell_start = orig.cell_line,
                    .added_pub_prefix = orig.added_pub,
                });
                break;
            }
        }
    }

    // Emit zero-runtime-cost comptime type aliases for LIVE persisted variables only.
    // Stale/lost variables are intentionally excluded so redefined structs never break prelude.zig!
    for (vars, 0..) |v, idx| {
        if (v.status != .live) continue;
        const start_line = cur_line;
        const before_len = out.written().len;
        if (v.type_expr) |ts| {
            try out.writer.print("pub const __zk_var_T_{s} = {s};\n", .{ v.name, ts });
        } else {
            // Strip leading `try ` inside @TypeOf by converting to `(<expr>) catch unreachable`
            const trimmed_init = std.mem.trim(u8, v.init_expr, " \t\r\n");
            const is_try = std.mem.startsWith(u8, trimmed_init, "try ");
            const inner_expr = if (is_try)
                std.mem.trim(u8, trimmed_init["try ".len..], " \t\r\n")
            else
                trimmed_init;

            // Provide non-comptime typed placeholders via `rt.runtimeVal(T)` so `@TypeOf(...)`
            // infers exact result types without evaluating runtime operations or `undefined` at comptime!
            try out.writer.print("pub const __zk_var_T_{s} = rt.RuntimeType(@TypeOf(blk: {{ ", .{v.name});
            for (vars[0..idx]) |prev_v| {
                if (prev_v.status != .live) continue;
                if (referencesIdentifier(inner_expr, prev_v.name)) {
                    try out.writer.print("const {s} = rt.runtimeVal(__zk_var_T_{s}); _ = &{s}; ", .{
                        prev_v.name,
                        prev_v.name,
                        prev_v.name,
                    });
                }
            }
            if (is_try) {
                try out.writer.print("break :blk (({s}) catch unreachable); }}));\n", .{inner_expr});
            } else {
                try out.writer.print("break :blk ({s}); }}));\n", .{inner_expr});
            }
        }
        const added_newlines = countNewlines(out.written()[before_len..]);
        const end_line = start_line + (if (added_newlines > 0) added_newlines - 1 else 0);
        cur_line += added_newlines;

        for (var_origins) |vo| {
            if (std.mem.eql(u8, vo.name, v.name)) {
                try spans.append(gpa, .{
                    .prelude_start = start_line,
                    .prelude_end = end_line,
                    .cell_start = vo.cell_line,
                    .added_pub_prefix = false,
                });
                break;
            }
        }
    }

    const src = try out.toOwnedSlice();
    errdefer gpa.free(src);
    return .{
        .source = src,
        .spans = try spans.toOwnedSlice(gpa),
    };
}

/// Write Line 1 of `cell.zig` containing `std`, `rt`, `__zk_p`, and single-line aliases for all
/// non-shadowed prelude declarations (always EXACTLY 1 line, preserving fixed `header_lines = 2`).
fn writePreludeAliasLine(
    w: *Io.Writer,
    decls: []const DeclEntry,
    shadowed: []const []const u8,
    include_std_rt: bool,
) !void {
    if (include_std_rt) {
        if (!containsConstStr(shadowed, "std")) try w.writeAll("const std = @import(\"std\"); ");
        if (!containsConstStr(shadowed, "rt")) try w.writeAll("const rt = @import(\"kernel_rt\"); ");
    } else {
        try w.writeAll("const std = @import(\"std\"); const rt = @import(\"kernel_rt\"); ");
    }
    try w.writeAll("const __zk_p = @import(\"prelude.zig\");");

    for (decls) |d| {
        if (std.mem.eql(u8, d.name, "std") or std.mem.eql(u8, d.name, "rt")) continue;
        if (containsConstStr(shadowed, d.name)) continue;
        try w.print(" const {s} = __zk_p.{s};", .{ d.name, d.name });
    }
    try w.writeByte('\n');
}

/// Emit lazy worker slot bindings on Line 2 of `cell.zig` ONLY for live variables referenced in `code`.
fn writeReferencedVarLoads(
    w: *Io.Writer,
    code: []const u8,
    vars: []const VarEntry,
    redeclared_vars: []const []const u8,
) !void {
    for (vars) |v| {
        if (v.status != .live) continue;
        if (containsConstStr(redeclared_vars, v.name)) continue;
        if (!referencesIdentifier(code, v.name)) continue;

        if (v.is_const) {
            try w.print(
                " const __zk_slot_{s} = try rt.slotExisting(__zk_p.__zk_var_T_{s}, \"{s}\"); const {s} = __zk_slot_{s}.*; _ = &{s};",
                .{ v.name, v.name, v.name, v.name, v.name, v.name },
            );
        } else {
            try w.print(
                " const __zk_slot_{s} = try rt.slotExisting(__zk_p.__zk_var_T_{s}, \"{s}\"); var {s} = __zk_slot_{s}.*; _ = &{s}; defer __zk_slot_{s}.* = {s};",
                .{ v.name, v.name, v.name, v.name, v.name, v.name, v.name, v.name },
            );
        }
    }
}

/// If `body` ends with a bare expression without `;`, wrap that trailing expression in `rt.show(...)`
/// on the same line (validated by `std.zig.Ast.parse` so incomplete declarations still show real errors).
pub fn maybeWrapTrailingExpression(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    const body_z = try gpa.dupeSentinel(u8, body, 0);
    defer gpa.free(body_z);

    var tok = std.zig.Tokenizer.init(body_z);
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(gpa);
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        if (t.tag == .doc_comment or t.tag == .container_doc_comment) continue;
        try tokens.append(gpa, t);
    }
    if (tokens.items.len == 0) return gpa.dupe(u8, body);

    const last = tokens.items[tokens.items.len - 1];
    if (last.tag == .semicolon or last.tag == .invalid) {
        return gpa.dupe(u8, body);
    }
    if (last.tag == .r_brace) {
        // Allow aggregate/struct/array literal expressions (`Point{ .x = 3 }`, `.{ 1, 2 }`, `[_]i32{ 1, 2 }`)
        // while skipping control-flow blocks (`if (...) { ... }`, `while (...) { ... }`, `for (...) { ... }`).
        var depth: i32 = 0;
        var match_lbrace: ?usize = null;
        var k: usize = tokens.items.len;
        while (k > 0) {
            k -= 1;
            const tag = tokens.items[k].tag;
            if (tag == .r_brace) {
                depth += 1;
            } else if (tag == .l_brace) {
                depth -= 1;
                if (depth == 0) {
                    match_lbrace = k;
                    break;
                }
            }
        }
        const lb = match_lbrace orelse return gpa.dupe(u8, body);
        if (lb == 0) return gpa.dupe(u8, body);
        const before_tag = tokens.items[lb - 1].tag;
        if (before_tag != .period and before_tag != .identifier and before_tag != .r_bracket) {
            return gpa.dupe(u8, body);
        }
    }

    // Find first token of the final top-level expression (skipping leading `//` comments!).
    var expr_start_tok: usize = 0;
    var brace: i32 = 0;
    var paren: i32 = 0;
    var bracket: i32 = 0;
    for (tokens.items, 0..) |t, idx| {
        if (brace == 0 and paren == 0 and bracket == 0 and t.tag == .semicolon) {
            expr_start_tok = idx + 1;
        }
        updateDepth(t.tag, &brace, &paren, &bracket);
        if (t.tag == .r_brace and brace == 0 and paren == 0 and bracket == 0 and idx + 1 < tokens.items.len) {
            const next_tag = tokens.items[idx + 1].tag;
            // Only treat `}` as a statement boundary if NOT followed by an expression continuation
            // (e.g. `Point{ .x = 3 }`, `.field`, `+`, `else`, `catch`, `orelse`, `;`).
            const continues = switch (next_tag) {
                .period, .plus, .minus, .asterisk, .slash, .keyword_else, .keyword_catch, .keyword_orelse, .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_right, .r_paren, .r_bracket, .comma => true,
                else => false,
            };
            if (!continues) {
                expr_start_tok = idx + 1;
            }
        }
    }
    if (brace != 0 or paren != 0 or bracket != 0) return gpa.dupe(u8, body);
    if (expr_start_tok >= tokens.items.len) return gpa.dupe(u8, body);

    const trimmed_start = tokens.items[expr_start_tok].loc.start;
    const expr_end = last.loc.end;
    if (trimmed_start >= expr_end) return gpa.dupe(u8, body);

    const prefix = body[0..trimmed_start];
    const expr = body[trimmed_start..expr_end];
    const suffix = body[expr_end..];

    const candidate_z = try gpa.printSentinel(
        "pub fn main() !void {{\n{s}rt.show({s});{s}\n}}\n",
        .{ prefix, expr, suffix },
        0,
    );
    defer gpa.free(candidate_z);

    var check_tree = try std.zig.Ast.parse(gpa, candidate_z, .{});
    defer check_tree.deinit(gpa);
    if (check_tree.errors.len != 0) {
        return gpa.dupe(u8, body);
    }

    return std.fmt.allocPrint(gpa, "{s}rt.show({s});{s}", .{ prefix, expr, suffix });
}

fn hasDeclNamed(decls: []const DeclEntry, name: []const u8) bool {
    for (decls) |d| {
        if (std.mem.eql(u8, d.name, name)) return true;
    }
    return false;
}

fn containsStr(slice: []const []u8, needle: []const u8) bool {
    for (slice) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

fn containsConstStr(slice: []const []const u8, needle: []const u8) bool {
    for (slice) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

fn dupeStringList(gpa: std.mem.Allocator, list: []const []u8) ![][]u8 {
    const out = try gpa.alloc([]u8, list.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (list, 0..) |item, i| {
        out[i] = try gpa.dupe(u8, item);
        filled += 1;
    }
    return out;
}

fn freeStringList(gpa: std.mem.Allocator, list: [][]u8) void {
    for (list) |s| gpa.free(s);
    gpa.free(list);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "SessionState persists declarations (Cell A -> Cell B) and variables (Cell C -> Cell D)" {
    const gpa = std.testing.allocator;
    var sess = SessionState.init(gpa);
    defer sess.deinit();

    // Cell A: declarations only
    var p_a = try sess.prepareCell(
        \\const Point = struct { x: f32, y: f32 };
        \\fn dist(p: Point) f32 {
        \\    return @sqrt(p.x * p.x + p.y * p.y);
        \\}
    );
    defer p_a.deinit(gpa);
    try std.testing.expectEqual(CellKind.declarations_only, p_a.compile.kind);
    try std.testing.expect(std.mem.indexOf(u8, p_a.compile.prelude_source, "pub const Point") != null);
    try std.testing.expect(std.mem.indexOf(u8, p_a.compile.prelude_source, "pub fn dist") != null);
    sess.commit(&p_a.compile.staged);

    // Cell B: uses Point & dist
    var p_b = try sess.prepareCell("std.debug.print(\"dist = {d}\\n\", .{dist(.{ .x = 3, .y = 4 })});");
    defer p_b.deinit(gpa);
    try std.testing.expectEqual(CellKind.statements, p_b.compile.kind);
    try std.testing.expectEqual(@as(usize, 2), p_b.compile.header_lines);
    try std.testing.expect(std.mem.indexOf(u8, p_b.compile.cell_source, "const Point = __zk_p.Point;") != null);
    try std.testing.expect(std.mem.indexOf(u8, p_b.compile.cell_source, "const dist = __zk_p.dist;") != null);
    sess.commit(&p_b.compile.staged);

    // Cell C: var counter: i32 = 0;
    var p_c = try sess.prepareCell("var counter: i32 = 0;");
    defer p_c.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, p_c.compile.prelude_source, "pub const __zk_var_T_counter = i32;") != null);
    try std.testing.expect(std.mem.indexOf(u8, p_c.compile.cell_source, "rt.slotReset(__zk_p.__zk_var_T_counter, \"counter\"") != null);
    sess.commit(&p_c.compile.staged);

    // Cell D: mutates counter
    var p_d = try sess.prepareCell("counter += 1;\nstd.debug.print(\"counter = {d}\\n\", .{counter});");
    defer p_d.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, p_d.compile.cell_source, "rt.slotExisting(__zk_p.__zk_var_T_counter, \"counter\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, p_d.compile.cell_source, "defer __zk_slot_counter.* = counter;") != null);
}

test "SessionState invalidates dependent variables when struct is redefined" {
    const gpa = std.testing.allocator;
    var sess = SessionState.init(gpa);
    defer sess.deinit();

    // 1. Define Point
    var p1 = try sess.prepareCell("const Point = struct { x: f32, y: f32 };");
    defer p1.deinit(gpa);
    sess.commit(&p1.compile.staged);

    // 2. Define var p = Point{ ... }
    var p2 = try sess.prepareCell("var p = Point{ .x = 3, .y = 4 };");
    defer p2.deinit(gpa);
    sess.commit(&p2.compile.staged);

    // 3. Redefine Point with extra field z -> marks p stale & omits __zk_var_T_p from prelude!
    var p3 = try sess.prepareCell("const Point = struct { x: f32, y: f32, z: f32 };");
    defer p3.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), p3.compile.staged.invalidated_slots.items.len);
    try std.testing.expectEqualStrings("p", p3.compile.staged.invalidated_slots.items[0]);
    try std.testing.expect(std.mem.indexOf(u8, p3.compile.prelude_source, "__zk_var_T_p") == null);
    sess.commit(&p3.compile.staged);

    // 4. Using p now yields StaleVariableError cleanly before compile!
    var p4 = try sess.prepareCell("p.x");
    defer p4.deinit(gpa);
    try std.testing.expect(p4 == .stale_error);
    try std.testing.expectEqualStrings("StaleVariableError", p4.stale_error.ename);
    try std.testing.expect(std.mem.indexOf(u8, p4.stale_error.evalue, "Point") != null);

    // 5. Re-initializing p clears stale status!
    var p5 = try sess.prepareCell("var p = Point{ .x = 1, .y = 2, .z = 3 };");
    defer p5.deinit(gpa);
    try std.testing.expect(p5 == .compile);
    sess.commit(&p5.compile.staged);
    try std.testing.expectEqual(VarStatus.live, sess.vars.items[0].status);
}

test "maybeWrapTrailingExpression wraps bare expressions and leaves incomplete decls alone" {
    const gpa = std.testing.allocator;

    const e1 = try maybeWrapTrailingExpression(gpa, "2 + 3");
    defer gpa.free(e1);
    try std.testing.expectEqualStrings("rt.show(2 + 3);", e1);

    const e2 = try maybeWrapTrailingExpression(gpa, "const a = 10;\na * 4 + 2");
    defer gpa.free(e2);
    try std.testing.expectEqualStrings("const a = 10;\nrt.show(a * 4 + 2);", e2);

    const e3 = try maybeWrapTrailingExpression(gpa, "const x = 10");
    defer gpa.free(e3);
    try std.testing.expectEqualStrings("const x = 10", e3);

    const e4 = try maybeWrapTrailingExpression(gpa, "std.debug.print(\"hi\\n\", .{});");
    defer gpa.free(e4);
    try std.testing.expectEqualStrings("std.debug.print(\"hi\\n\", .{});", e4);

    const e5 = try maybeWrapTrailingExpression(gpa, "// leading comment\n2 + 3");
    defer gpa.free(e5);
    try std.testing.expectEqualStrings("// leading comment\nrt.show(2 + 3);", e5);

    const e6 = try maybeWrapTrailingExpression(gpa, "var s: u64 = 0;\nwhile (s < 3) : (s += 1) {}\ns");
    defer gpa.free(e6);
    try std.testing.expectEqualStrings("var s: u64 = 0;\nwhile (s < 3) : (s += 1) {}\nrt.show(s);", e6);
}

test "magics with leading comments and comment/string-safe referencesIdentifier" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings("%vars", extractMagicCommand("// inspect state (`p` stale)\n%vars").?);
    try std.testing.expectEqualStrings("%reset", extractMagicCommand("\n// reset\n%reset // inline\n").?);
    try std.testing.expect(extractMagicCommand("// comment\nconst x = 1;") == null);

    // Must ignore identifiers inside comments, strings, char literals, and `.field` accesses
    try std.testing.expect(!referencesIdentifier("// stale `p` mentioned in comment\nconst a = 1;", "p"));
    try std.testing.expect(!referencesIdentifier("const s = \"hello p world\";", "p"));
    try std.testing.expect(!referencesIdentifier("const x = obj.p;", "p"));
    try std.testing.expect(referencesIdentifier("// comment\np.x", "p"));

    // End-to-end check: commented %vars succeeds even while `p` is stale!
    var sess = SessionState.init(gpa);
    defer sess.deinit();
    var p1 = try sess.prepareCell("const Point = struct { x: f32 };");
    defer p1.deinit(gpa);
    sess.commit(&p1.compile.staged);
    var p2 = try sess.prepareCell("var p = Point{ .x = 1 };");
    defer p2.deinit(gpa);
    sess.commit(&p2.compile.staged);
    var p3 = try sess.prepareCell("const Point = struct { x: f64 };");
    defer p3.deinit(gpa);
    sess.commit(&p3.compile.staged);

    var p_vars = try sess.prepareCell("// Inspect session state (`p` is stale)\n%vars");
    defer p_vars.deinit(gpa);
    try std.testing.expect(p_vars == .magic_vars);

    var p_reset = try sess.prepareCell("// Reset session\n%reset");
    defer p_reset.deinit(gpa);
    try std.testing.expect(p_reset == .magic_reset);

    // Comment mentioning stale `p` in an unrelated cell must NOT raise StaleVariableError!
    var p_ok = try sess.prepareCell("// not using `p` here\n2 + 3");
    defer p_ok.deinit(gpa);
    try std.testing.expect(p_ok == .compile);
}

test "Phase 5 magics: %%release, %%time, %time, %flags, %%fmt, and preserved line numbers" {
    const gpa = std.testing.allocator;
    var sess = SessionState.init(gpa);
    defer sess.deinit();

    // Standalone %time -> magic_time_last
    {
        var p = try sess.prepareCell("// show last timings\n%time");
        defer p.deinit(gpa);
        try std.testing.expect(p == .magic_time_last);
    }

    // Inline %time -> compile with want_time=true and trailing expr echo
    {
        var p = try sess.prepareCell("%time 2 + 3");
        defer p.deinit(gpa);
        try std.testing.expect(p == .compile);
        try std.testing.expect(p.compile.want_time);
        try std.testing.expect(p.compile.release_mode == null);
        try std.testing.expect(std.mem.indexOf(u8, p.compile.cell_source, "rt.show(2 + 3);") != null);
    }

    // Stacked %%time + %%release safe preserves exact line numbers!
    {
        const code =
            \\// line 1 comment
            \\%%time
            \\%%release safe
            \\const x: i32 = 42;
            \\x + 1
        ;
        var p = try sess.prepareCell(code);
        defer p.deinit(gpa);
        try std.testing.expect(p == .compile);
        try std.testing.expect(p.compile.want_time);
        try std.testing.expectEqual(compiler.OptimizeMode.safe, p.compile.release_mode.?);
        // Header is 2 lines, then 3 blank lines for lines 1..3, so `const x: i32 = 42;` is on raw line 6 (6 - 2 = user line 4)!
        var line_num: usize = 1;
        var it = std.mem.splitScalar(u8, p.compile.cell_source, '\n');
        var found_line: usize = 0;
        while (it.next()) |ln| : (line_num += 1) {
            if (std.mem.indexOf(u8, ln, "const x: i32 = 42;") != null) {
                found_line = line_num;
                break;
            }
        }
        try std.testing.expectEqual(@as(usize, 6), found_line);
    }

    // %flags & %%fmt & %fmt
    {
        var pf = try sess.prepareCell("%flags -Doptimize=fast -freference-trace=4");
        defer pf.deinit(gpa);
        try std.testing.expect(pf == .magic_flags);
        try std.testing.expectEqualStrings("-Doptimize=fast -freference-trace=4", pf.magic_flags);

        var pfmt = try sess.prepareCell("%%fmt\nconst a:i32=1+2;\n");
        defer pfmt.deinit(gpa);
        try std.testing.expect(pfmt == .magic_fmt);
        try std.testing.expectEqualStrings("const a:i32=1+2;\n", pfmt.magic_fmt.?);

        var pfmt_prelude = try sess.prepareCell("%fmt");
        defer pfmt_prelude.deinit(gpa);
        try std.testing.expect(pfmt_prelude == .magic_fmt);
        try std.testing.expect(pfmt_prelude.magic_fmt == null);

        var pbad = try sess.prepareCell("%%release invalid_mode\n1 + 1");
        defer pbad.deinit(gpa);
        try std.testing.expect(pbad == .magic_error);
        try std.testing.expectEqualStrings("MagicError", pbad.magic_error.ename);
    }
}
