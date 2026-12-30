# 👨‍🍳 ZigKernel Cookbook — Interactive Zig Recipes for Jupyter

> **Practical, copy-paste-ready recipes for `zigkernel v1.0.0` (Zig `0.17.x`).**  
> Every code block below is designed to run directly inside a JupyterLab notebook using the **"Zig"** kernel.

📚 **Docs Navigation:** [🏠 README](../README.md) · [📘 User Guide](user.md) · [👨‍🍳 Cookbook](cookbook.md) · [📖 CLI & API Reference](cli-and-reference.md) · [🏗️ Architecture & Benchmarks](architecture.md)

---

## 📑 Table of Contents

1. [⚡ Chapter 1: Hello Zig, Streams & Expression Echoing](#-chapter-1-hello-zig-streams--expression-echoing)
2. [🧠 Chapter 2: Persistent Session State (Declarations & Live Variables)](#-chapter-2-persistent-session-state-declarations--live-variables)
3. [🛡️ Chapter 3: Safe Type Redefinition & Stale-Variable Recovery](#-chapter-3-safe-type-redefinition--stale-variable-recovery)
4. [🎨 Chapter 4: Rich MIME Display (HTML, Markdown, SVG, JSON, LaTeX & Pure-Zig PNG)](#-chapter-4-rich-mime-display-html-markdown-svg-json-latex--pure-zig-png)
5. [🚀 Chapter 5: Profiling, `%%release` Speedups & `%flags`](#-chapter-5-profiling-release-speedups--flags)
6. [✨ Chapter 6: Formatting, Tab Completion & Hover Docs](#-chapter-6-formatting-tab-completion--hover-docs)
7. [💬 Chapter 7: Interactive User Input (`stdin`)](#-chapter-7-interactive-user-input-stdin)
8. [🧱 Chapter 8: Low-Level Persistent Worker Slots (`rt.slot*`)](#-chapter-8-low-level-persistent-worker-slots-rtslot)
9. [📦 Chapter 9: Standalone Zig 0.17.1 Programs (`pub fn main`)](#-chapter-9-standalone-zig-0171-programs-pub-fn-main)
10. [🩺 Chapter 10: Diagnostics, Errors, Panics & Interrupt Recovery](#-chapter-10-diagnostics-errors-panics--interrupt-recovery)
11. [🏆 Chapter 11: End-to-End Mini-Project (Prime Sieve + HTML Table + SVG + PNG)](#-chapter-11-end-to-end-mini-project-prime-sieve--html-table--svg--png)

---

## ⚡ Chapter 1: Hello Zig, Streams & Expression Echoing

In wrapped cells (cells without `pub fn main`), `std` and `rt` (`kernel_rt`) are **pre-imported automatically** — no boilerplate required.

### 1.1 Printing to `stdout` and `stderr`

```zig
// Cell 1: Formatted stdout and stderr
rt.print("Hello from Zig {s}!\n", .{"0.17.1"});
rt.eprint("Warning: writing to stderr via rt.eprint\n", .{});
std.debug.print("Debug info: 6 * 7 = {d}\n", .{6 * 7});
```

**Output:**
```text
Hello from Zig 0.17.1!
```
*(and on `stderr`: `Warning: writing to stderr via rt.eprint` and `Debug info: 6 * 7 = 42`)*

> [!TIP]
> `rt.print` uses a 4 KiB internal buffer that flushes automatically on `\n`, when full, and when the cell finishes — so even `rt.print("no trailing newline", .{});` is guaranteed to appear.

### 1.2 Automatic Expression Echoing (`Out[N]`)

End any cell with a bare Zig expression (no trailing `;`) and `zigkernel` automatically wraps it in `rt.show(...)` to publish a Jupyter `execute_result` (`Out[N]`):

```zig
// Cell 2: Bare expression -> Out[2]: 42
6 * 7
```

```zig
// Cell 3: Works with strings, booleans, enums, floats, and structs
const Color = enum { amber, teal, coral };
const favorite = Color.amber;
favorite
```

**Expected `Out[3]`:** `.amber`

You can also emit `Out[N]` explicitly at any point with `rt.show(value)` or `rt.showText("raw text")`.

### 1.3 Live Streaming Progress with `rt.flush()`

When writing partial lines (without `\n`), call `rt.flush()` to push bytes to JupyterLab immediately:

```zig
// Cell 4: Live progress dots on a single line
rt.print("Loading", .{});
rt.flush();
var step: usize = 0;
while (step < 5) : (step += 1) {
    rt.print(".", .{});
    rt.flush();
}
rt.print(" done!\n", .{});
```

---

## 🧠 Chapter 2: Persistent Session State (Declarations & Live Variables)

`zigkernel` parses every cell in-process using `std.zig.Ast`:
- **Types, functions, and comptime constants** (`struct`, `enum`, `union`, `fn`, comptime `const`) are persisted in `prelude.zig` and aliased automatically into all subsequent cells.
- **Top-level `var` and runtime `const` variables** are stored in the isolated worker process's `SlotStore` and lazily bound **only** in cells that reference them (zero overhead for unused variables).

### 2.1 Persist Structs and Functions Across Cells

```zig
// Cell 1: Define a struct and helper function (persisted in prelude.zig)
const Point = struct {
    x: f64,
    y: f64,

    pub fn scale(self: Point, factor: f64) Point {
        return .{ .x = self.x * factor, .y = self.y * factor };
    }
};

fn dist(p: Point) f64 {
    return @sqrt(p.x * p.x + p.y * p.y);
}
```

```zig
// Cell 2: Use Point and dist directly in a later cell!
const p = Point{ .x = 3.0, .y = 4.0 };
rt.print("dist = {d:.1}, scaled = ({d:.1}, {d:.1})\n", .{
    dist(p),
    p.scale(2.0).x,
    p.scale(2.0).y,
});
dist(p)
```

**Output:**
```text
dist = 5.0, scaled = (6.0, 8.0)
Out[2]: 5
```

### 2.2 Persist Mutable Variables & Re-Run Cells (2 ms Cached Path!)

```zig
// Cell 3: Initialize a persistent mutable variable
var counter: i32 = 0;
```

```zig
// Cell 4: Run this cell 3 times -> counter increments 1 -> 2 -> 3!
counter += 1;
rt.print("counter = {d}\n", .{counter});
counter
```

> [!NOTE]
> The first run of Cell 4 compiles incrementally in ~45 ms. Re-running Cell 4 without editing hits the **zero-copy, zero-`dlopen` cache** and completes in **~2 ms** while mutating `counter` live in the worker!

### 2.3 Mixed Cells, Inferred `var`, and Runtime `const`

You can freely mix type declarations, functions, inferred variables, runtime constants, and a trailing expression in a single cell:

```zig
// Cell 5: Mixed declarations + inferred var + runtime const + expression echo
const Rect = struct { w: i64, h: i64 };
fn area(r: Rect) i64 { return r.w * r.h; }

var box = Rect{ .w = 6, .h = 7 };        // type inferred as Rect
const snapshot = area(box) + counter;     // runtime const persisted in worker slot
snapshot
```

### 2.4 Inspecting & Resetting Session State (`%vars` and `%reset`)

```zig
// Cell 6: Inspect every persisted declaration and worker slot (~1.5 ms)
%vars
```

**Sample Output:**
```text
Declarations (prelude.zig):
  const Point (v1)
  fn dist (v1)
  const Rect (v1)
  fn area (v1)
Variables (worker slots):
  var counter: i32 [live]
  var box: <inferred> [live]
  const snapshot: <inferred> [live]
```

To wipe all declarations and worker variable slots in place (without restarting the compiler daemon or worker):

```zig
// Cell 7: Instant in-place reset (~1.7 ms)
%reset
```

---

## 🛡️ Chapter 3: Safe Type Redefinition & Stale-Variable Recovery

Because Zig has raw memory layouts, loading an old struct's bytes as a newly redefined struct would be undefined behavior. `zigkernel` prevents this at **both** the AST dependency graph level and the worker's structural `rt.typeHash(T)` level.

### 3.1 Redefining a Struct & Recovering Cleanly

```zig
// Cell 1: Create a 2D Point and a live variable
const Point = struct { x: f64, y: f64 };
var origin = Point{ .x = 1.0, .y = 2.0 };
origin.x + origin.y
```

```zig
// Cell 2: Redefine Point as 3D -> automatically marks `origin` stale!
const Point = struct { x: f64, y: f64, z: f64 };
```

```zig
// Cell 3: Accessing stale `origin` fails immediately (~2 ms, before compilation!)
origin.x
```

**Output:**
```text
StaleVariableError: Stale variable 'origin': its type depends on 'Point' which was redefined. Re-initialize it with 'var origin = ...'.
```

```zig
// Cell 4: Re-initialize `origin` with the new 3D Point -> recovered cleanly!
var origin = Point{ .x = 10.0, .y = 20.0, .z = 30.0 };
origin.x + origin.y + origin.z
```

**Expected `Out[4]`:** `60`

### 3.2 Transitive & Same-Size Struct Invalidation

Even when a redefined struct keeps the **exact same byte size** (e.g., swapping `x: f32, y: f32` → `a: i32, b: i32`) or sits two levels deep (`Vec2` → `Segment` → `var seg`), `zigkernel` tracks transitive dependencies and invalidates `seg`:

```zig
// Cell 1
const Vec2 = struct { x: f32, y: f32 };
const Segment = struct { start: Vec2, end: Vec2 };
var seg = Segment{ .start = .{ .x = 0, .y = 0 }, .end = .{ .x = 3, .y = 4 } };
```

```zig
// Cell 2: Same 8-byte size, different field names/types!
const Vec2 = struct { u: i32, v: i32 };
```

```zig
// Cell 3: Caught immediately as StaleVariableError!
seg.start
```

### 3.3 Transactional Rollback on Compile Errors

If a cell defines a broken declaration, `zigkernel` rolls back the staged transaction completely — `prelude.zig` and existing live variables stay untouched:

```zig
// Cell 1: Broken declaration -> CompileError on cell.zig:1:16, rolled back cleanly
const broken: i32 = "not an integer";
```

Your previous structs, functions, and live variables continue working on the very next cell with zero damage.

---

## 🎨 Chapter 4: Rich MIME Display (HTML, Markdown, SVG, JSON, LaTeX & Pure-Zig PNG)

Every `rt.display*` helper flushes buffered `stdout` first so rich blocks always appear in exact execution order.

### 4.1 HTML Cards & Formatted Tables (`rt.displayHtml` / `rt.displayHtmlFmt`)

```zig
// Cell 1: Styled HTML card with dynamic Zig values
const score: f64 = 98.7;
const latency_ms: f64 = 42.3;
rt.displayHtmlFmt(
    \\<div style="border-left:4px solid #f7a41d;padding:10px 14px;background:#1e1e2e;color:#cdd6f4;border-radius:6px;">
    \\  <h3 style="margin:0 0 6px 0;color:#f7a41d;">⚡ ZigKernel Status</h3>
    \\  <p style="margin:0;">Accuracy: <b>{d:.1}%</b> · Edit latency: <code>{d:.1} ms</code></p>
    \\</div>
, .{ score, latency_ms });
```

### 4.2 Dynamic Markdown (`rt.displayMarkdown` / `rt.displayMarkdownFmt`)

```zig
// Cell 2: Render formatted Markdown tables inline
rt.displayMarkdownFmt(
    \\### 📊 Summary
    \\| Metric | Value |
    \\| :--- | ---: |
    \\| Items processed | **{d}** |
    \\| Mean score | **{d:.2}** |
, .{ 1024, 99.45 });
```

### 4.3 Inline SVG Vector Graphics (`rt.displaySvg`)

```zig
// Cell 3: Draw a crisp SVG badge / bar chart
rt.displaySvg(
    \\<svg width="260" height="70" xmlns="http://www.w3.org/2000/svg">
    \\  <rect width="260" height="70" rx="10" fill="#181825"/>
    \\  <rect x="16" y="42" width="180" height="14" rx="4" fill="#f7a41d"/>
    \\  <rect x="16" y="18" width="225" height="14" rx="4" fill="#89b4fa"/>
    \\  <text x="204" y="53" fill="#cdd6f4" font-size="11" font-family="monospace">80%</text>
    \\</svg>
);
```

### 4.4 Collapsible Interactive JSON Viewer (`rt.displayJson`)

`zigkernel` serializes `application/json` payloads as **native JSON values** (not escaped strings), so JupyterLab opens its interactive collapsible JSON tree viewer:

```zig
// Cell 4: Native JSON tree in JupyterLab
rt.displayJson(
    \\{
    \\  "kernel": "zigkernel",
    \\  "version": "1.0.0",
    \\  "zig": "0.17.1",
    \\  "features": ["hot-reload", "session-state", "rich-mime", "ast-completion"],
    \\  "metrics": { "edit_ms": 45.2, "cached_ms": 2.1 }
    \\}
);
```

### 4.5 LaTeX Math (`rt.displayLatex`)

```zig
// Cell 5: Render equations via JupyterLab's MathJax/KaTeX renderer
rt.displayLatex("$$\\sum_{k=1}^{n} k = \\frac{n(n+1)}{2}, \\quad e^{i\\pi} + 1 = 0$$");
```

### 4.6 Generate & Display a Real PNG Image in Pure Zig (`rt.displayPng`)

Zero C libraries, zero external packages — generate a valid 8-bit RGB PNG using Zig's standard library (`std.hash.Crc32` + `std.hash.Adler32.hash`) and pass raw PNG bytes directly to `rt.displayPng(...)` (which base64-encodes automatically!):

```zig
// Cell 6: Pure-Zig PNG encoder + 64x64 color gradient rendered inline!
fn writeU32Be(list: *std.ArrayList(u8), gpa: std.mem.Allocator, val: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, val, .big);
    try list.appendSlice(gpa, &b);
}

fn writePngChunk(list: *std.ArrayList(u8), gpa: std.mem.Allocator, tag: *const [4]u8, payload: []const u8) !void {
    try writeU32Be(list, gpa, @intCast(payload.len));
    try list.appendSlice(gpa, tag);
    try list.appendSlice(gpa, payload);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(payload);
    try writeU32Be(list, gpa, crc.final());
}

fn makeGradientPng(gpa: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // 8-bit depth
    ihdr[9] = 2; // RGB color type
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try writePngChunk(&png, gpa, "IHDR", &ihdr);

    const row_bytes = 1 + width * 3;
    const raw = try gpa.alloc(u8, row_bytes * height);
    defer gpa.free(raw);
    for (0..height) |y| {
        const off = y * row_bytes;
        raw[off] = 0; // PNG filter: None
        for (0..width) |x| {
            raw[off + 1 + x * 3 + 0] = @intCast((x * 255) / @max(width - 1, 1));
            raw[off + 1 + x * 3 + 1] = @intCast((y * 255) / @max(height - 1, 1));
            raw[off + 1 + x * 3 + 2] = 180;
        }
    }

    // Valid zlib stream using uncompressed stored DEFLATE block (works up to 65,535 raw bytes)
    var zbuf: std.ArrayList(u8) = .empty;
    defer zbuf.deinit(gpa);
    try zbuf.appendSlice(gpa, &.{ 0x78, 0x01, 0x01 });
    const raw_len: u16 = @intCast(raw.len);
    var lb: [2]u8 = undefined;
    std.mem.writeInt(u16, &lb, raw_len, .little);
    try zbuf.appendSlice(gpa, &lb);
    std.mem.writeInt(u16, &lb, ~raw_len, .little);
    try zbuf.appendSlice(gpa, &lb);
    try zbuf.appendSlice(gpa, raw);
    try writeU32Be(&zbuf, gpa, std.hash.Adler32.hash(raw));

    try writePngChunk(&png, gpa, "IDAT", zbuf.items);
    try writePngChunk(&png, gpa, "IEND", &.{});
    return png.toOwnedSlice(gpa);
}

const img = try makeGradientPng(std.heap.page_allocator, 64, 64);
defer std.heap.page_allocator.free(img);
rt.displayPng(img);
```

### 4.7 Custom MIME Types & Pre-Encoded PNGs

```zig
// Cell 7: Any arbitrary Jupyter MIME type
rt.display("text/plain", "Explicit plain display block");
rt.displayText("Shorthand for text/plain display");

// If you already have base64-encoded PNG text:
// rt.displayPngBase64(existing_base64_str);
```

---

## 🚀 Chapter 5: Profiling, `%%release` Speedups & `%flags`

Normal cells compile in **Debug** mode via the warm incremental compiler daemon for **~45 ms** edit-to-result latency. When a single cell has heavy compute, use `%%release` without disturbing your warm Debug daemon!

### 5.1 Stage-by-Stage Timing (`%%time` & `%time`)

```zig
// Cell 1: Time a cell (parse, compile, copy, run, total)
%%time
var sum: u64 = 0;
var i: u64 = 1;
while (i <= 5_000_000) : (i += 1) {
    sum +%= i;
}
sum
```

**Sample Output:**
```text
[timing] mode=debug cache=miss | parse: 0.08 ms | compile: 38.40 ms | copy: 3.12 ms | run: 19.45 ms | total: 61.05 ms
Out[1]: 12500002500000
```

You can also use `%time` on one line or alone to replay the previous cell's timing report:

```zig
// Cell 2: Inline %time
%time 1024 * 1024
```

```zig
// Cell 3: Replay the last cell's timing breakdown
%time
```

### 5.2 Stack `%%time` + `%%release fast` for Heavy Compute (4×–11× Faster!)

`%%release` accepts `fast` (default), `safe`, `small`, or `debug`. It compiles in an isolated `<session_dir>/release/` folder while keeping your warm Debug daemon untouched — AND shares your session's live variables & `prelude.zig`!

```zig
// Cell 4: Baseline in Debug mode
%%time
var acc: u64 = 0;
var i: u64 = 1;
while (i <= 25_000_000) : (i += 1) {
    acc +%= (i *% 2654435761) ^ (i >> 3);
}
std.mem.doNotOptimizeAway(&acc);
acc
```

```zig
// Cell 5: Same loop in ReleaseFast (~8-11x faster run time!)
%%time
%%release fast
var acc: u64 = 0;
var i: u64 = 1;
while (i <= 25_000_000) : (i += 1) {
    acc +%= (i *% 2654435761) ^ (i >> 3);
}
std.mem.doNotOptimizeAway(&acc);
acc
```

> [!TIP]
> - Re-running Cell 5 without changes hits the **release `.so` cache** (`cache=hit`, `compile: 0.00 ms`)!
> - Running a normal Debug cell right after Cell 5 stays at **~35–45 ms** because the Debug compiler daemon was never invalidated.

### 5.3 Configuring Session Compiler Flags (`%flags`)

```zig
// Cell 6: Inspect active compiler configuration
%flags
```

```zig
// Cell 7: Enable ReleaseSafe default + 4-frame reference traces
%flags -Doptimize=safe -freference-trace=4
```

```zig
// Cell 8: Reset back to default fast Debug mode
%flags --reset
```

Supported `%flags` options:
- `--reset` (or `reset`)
- `-Doptimize=debug|safe|fast|small` (also `-O debug|safe|fast|small`, `-Odebug`, `-Osafe`, `-Ofast`, `-Osmall`)
- `-freference-trace`, `-freference-trace=N`, `-fno-reference-trace`
- `--error-limit N` (or `--error-limit=N`)
- `-Dcpu=<cpu>` (or `-mcpu=<cpu>`)

---

## ✨ Chapter 6: Formatting, Tab Completion & Hover Docs

### 6.1 Formatting Code with `%%fmt` and `%fmt`

Powered by `zig fmt --stdin`, supporting both top-level declarations and bare statements:

```zig
// Cell 1: Format a messy cell
%%fmt
const   Pair=struct{a:i32,b:i32,};
fn add(p:Pair)i32{return p.a+p.b;}
```

```zig
// Cell 2: Format an inline snippet
%fmt var x:i32=1+2; rt.print("{d}\n",.{x});
```

```zig
// Cell 3: Format all currently persisted prelude.zig declarations
%fmt
```

### 6.2 Sub-2 ms Tab Completion (`Tab`)

Press **`Tab`** anywhere in JupyterLab — `zigkernel`'s in-process AST engine (`intellisense.zig`) resolves completions in **~1.2 ms** with full UTF-8 cursor support:

| Type this + press `Tab` | Completions offered |
| :--- | :--- |
| `p.` (where `var p = Point{ ... }`) | Struct fields & `pub fn` methods (`x`, `y`, `scale`) |
| `Point.` | Struct methods & declarations (`scale`) |
| `rt.` | All 25 `kernel_rt` helpers (`print`, `displayHtml`, `displayPng`, `input`, `slotInit`, ...) |
| `std.` / `std.math.` / `std.mem.` / `std.fmt.` / `std.Io.` | Standard library modules & functions (`sqrt`, `eql`, `allocPrint`, ...) |
| `@sq` | Zig `@builtins` (`@sqrt`, `@as`, `@intCast`, `@typeInfo`, ...) |
| `%` or `%%` | All session & cell magics (`%vars`, `%reset`, `%time`, `%%release`, `%%fmt`, ...) |

### 6.3 Hover Documentation (`Shift+Tab`)

Place your cursor on any user struct, struct field (`p.x`), function, `rt.*` helper (`rt.displayPng`), `@builtin` (`@intCast`), or magic (`%%release`) and press **`Shift+Tab`** to see its signature, source definition, and documentation in **~1 ms**.

---

## 💬 Chapter 7: Interactive User Input (`stdin`)

`zigkernel` implements Jupyter's `input_request` / `input_reply` protocol over the `stdin` ROUTER channel — safe against interrupts and respectful of `allow_stdin=false`.

### 7.1 Prompting for Text (`rt.input`)

```zig
// Cell 1: Interactive text prompt in JupyterLab
var name_buf: [128]u8 = undefined;
const name = try rt.input(&name_buf, "Enter your name: ");
rt.print("Welcome to ZigKernel, {s}!\n", .{name});
```

### 7.2 Masked Password Input (`rt.inputPassword`)

```zig
// Cell 2: Masked password prompt (characters hidden in JupyterLab)
var secret_buf: [128]u8 = undefined;
const token = try rt.inputPassword(&secret_buf, "API token: ");
rt.print("Received token of length {d} bytes.\n", .{token.len});
```

### 7.3 Graceful Error Handling for `InputError`

```zig
// Cell 3: Handle non-interactive execution (e.g. nbconvert / allow_stdin=false)
var buf: [64]u8 = undefined;
const answer = rt.input(&buf, "Mode [dev/prod]: ") catch |err| switch (err) {
    error.StdinNotAllowed => "dev",
    error.Interrupted => return err,
    error.BufferTooSmall => "dev",
    error.NoHost => "dev",
};
rt.print("Using mode: {s}\n", .{answer});
```

---

## 🧱 Chapter 8: Low-Level Persistent Worker Slots (`rt.slot*`)

For most notebooks, top-level `var x = ...;` handles persistence automatically. When you want **explicit manual control** over named persistent storage inside the worker process (or to inspect structural hashes directly), use `rt.slot*`:

### 8.1 Explicit Persistent Slot Counter (`rt.slotInit`)

```zig
// Cell 1: Creates slot "visits" on first run (default 10), reuses on every later run!
const visits = try rt.slotInit(i64, "visits", 10);
visits.* += 1;
rt.print("visits = {d}\n", .{visits.*});
visits.*
```

### 8.2 Checking First Creation (`rt.slot`) & Resetting (`rt.slotReset`)

```zig
// Cell 2: Know whether the slot was just allocated or already existed
const handle = try rt.slot(f64, "running_avg");
if (handle.created) {
    handle.ptr.* = 100.0;
    rt.print("Initialized running_avg = 100.0\n", .{});
} else {
    handle.ptr.* = (handle.ptr.* + 110.0) / 2.0;
    rt.print("Updated running_avg = {d:.2}\n", .{handle.ptr.*});
}
```

```zig
// Cell 3: Overwrite a slot with a brand-new value or type
const replaced = try rt.slotReset(u32, "running_avg", 42);
replaced.*
```

### 8.3 Deep Structural Type Hashing (`rt.typeHash`)

If you call `rt.slot(T, name)` with a different type than what is already stored in `name`, `rt.slot` returns `error.SlotTypeMismatch` (checked via `rt.typeHash(T)`, which hashes field names, offsets, alignment, and nested types):

```zig
// Cell 4: Compare deep structural type fingerprints
const A = struct { x: f32, y: f32 };
const B = struct { a: f32, b: f32 };
rt.print("typeHash(A) = 0x{x}\ntypeHash(B) = 0x{x}\ndifferent? {}\n", .{
    rt.typeHash(A),
    rt.typeHash(B),
    rt.typeHash(A) != rt.typeHash(B),
});
```

---

## 📦 Chapter 9: Standalone Zig 0.17.1 Programs (`pub fn main`)

Any cell defining `pub fn main` runs **verbatim** as a standalone Zig program — great for pasting code directly from Zig 0.17.1 projects or testing `std.process.Init` ("Juicy Main").

### 9.1 Zig 0.17.1 `std.process.Init` Stdout Writer & Allocator

```zig
// Cell 1: Verbatim Zig 0.17.1 standalone program
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);

    const msg = try std.fmt.allocPrint(init.gpa, "Hello from standalone Zig 0.17.1! argc={d}\n", .{
        init.minimal.args.vector.len,
    });
    defer init.gpa.free(msg);

    try w.interface.writeAll(msg);
    try w.interface.flush();
}
```

### 9.2 Compile-Time Evaluation (`comptime`)

```zig
// Cell 2: Pure comptime Fibonacci (computed at compile time, 0 ns at runtime)
fn fib(comptime n: u32) u64 {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

const fib35 = comptime fib(35);
rt.print("comptime fib(35) = {d}\n", .{fib35});
fib35
```

**Expected `Out[2]`:** `9227465`

---

## 🩺 Chapter 10: Diagnostics, Errors, Panics & Interrupt Recovery

### 10.1 Clean Line-Mapped Compiler Errors (`CompileError`)

Whether a cell is standalone, wrapped, has 20 structs in `prelude.zig`, or uses `%%time` / `%%release`, `zigkernel` strips internal temporary paths and remaps diagnostics back to your exact `cell.zig:<line>:<col>:`:

```zig
// Cell 1: Line 2 type mismatch -> reports `cell.zig:2:18: error: ...`
const ok: i32 = 10;
const bad: i32 = "oops";
_ = ok + bad;
```

### 10.2 Returning Zig Errors (`ZigError`)

Returning an error from a wrapped cell reports a clean `ZigError` without crashing the worker (all live variables remain intact!):

```zig
// Cell 2: Returns error.InvalidInput -> ZigError (worker stays alive!)
const MyErr = error{InvalidInput};
if (true) return MyErr.InvalidInput;
```

### 10.3 Panics & Isolated Worker Recovery (`Panic`)

A `@panic(...)`, bounds-check failure, or segfault kills **only** the isolated worker subprocess. `zigkernel` drains the panic trace, respawns a fresh worker automatically, **keeps all your `prelude.zig` declarations alive**, and marks lost live variables as `[lost]` in `%vars`:

```zig
// Cell 3: Trigger a safety-checked bounds panic
var arr = [_]i32{ 10, 20, 30 };
var idx: usize = 5;
_ = &idx;
rt.print("{d}\n", .{arr[idx]});
```

```zig
// Cell 4: Declarations from earlier cells still work immediately!
%vars
```

### 10.4 Interrupting Infinite Loops (`KeyboardInterrupt`)

Press the **Stop / Interrupt Kernel** button (`■`) in JupyterLab during a runaway loop — `zigkernel` kills the worker in **~14 ms** via Linux `pidfd_send_signal`, emits `KeyboardInterrupt`, and respawns cleanly for the next cell:

```zig
// Cell 5: Test interrupt (click Stop ■ in JupyterLab)
var spin: u64 = 0;
while (true) : (spin +%= 1) {
    std.mem.doNotOptimizeAway(&spin);
}
```

---

## 🏆 Chapter 11: End-to-End Mini-Project (Prime Sieve + HTML Table + SVG + PNG)

Run these 4 cells in order to combine persistent state, `%%release fast`, rich HTML/SVG reporting, and pure-Zig PNG rendering in one cohesive notebook!

```zig
// Cell 1: Define reusable PrimeStats struct and trial-division counter (persisted)
const PrimeStats = struct {
    limit: u64,
    count: u64,
    largest: u64,
};

fn countPrimesUpTo(limit: u64) PrimeStats {
    var count: u64 = 0;
    var largest: u64 = 0;
    var n: u64 = 2;
    while (n <= limit) : (n += 1) {
        var d: u64 = 2;
        var is_prime = true;
        while (d * d <= n) : (d += 1) {
            if (n % d == 0) {
                is_prime = false;
                break;
            }
        }
        if (is_prime) {
            count += 1;
            largest = n;
        }
    }
    return .{ .limit = limit, .count = count, .largest = largest };
}
```

```zig
// Cell 2: Run the heavy computation in %%release fast and store the result in a live var!
%%time
%%release fast
var stats = countPrimesUpTo(300_000);
stats
```

```zig
// Cell 3: Render a styled HTML report table + inline SVG density bar from `stats`!
const density_pct = (@as(f64, @floatFromInt(stats.count)) / @as(f64, @floatFromInt(stats.limit))) * 100.0;
rt.displayHtmlFmt(
    \\<div style="font-family:sans-serif;max-width:420px;border:1px solid #45475a;border-radius:8px;padding:12px;">
    \\  <h3 style="margin-top:0;color:#f7a41d;">🔢 Prime Sieve Report (ReleaseFast)</h3>
    \\  <table style="width:100%;border-collapse:collapse;">
    \\    <tr><td><b>Search Limit</b></td><td style="text-align:right;">{d}</td></tr>
    \\    <tr><td><b>Primes Found</b></td><td style="text-align:right;"><b>{d}</b></td></tr>
    \\    <tr><td><b>Largest Prime</b></td><td style="text-align:right;">{d}</td></tr>
    \\    <tr><td><b>Prime Density</b></td><td style="text-align:right;">{d:.2}%</td></tr>
    \\  </table>
    \\</div>
, .{ stats.limit, stats.count, stats.largest, density_pct });
```

```zig
// Cell 4: Render a 64x64 pure-Zig PNG prime-grid visualization (bright gold = prime, dark navy = composite)!
fn isPrimeSmall(n: u32) bool {
    if (n < 2) return false;
    var d: u32 = 2;
    while (d * d <= n) : (d += 1) {
        if (n % d == 0) return false;
    }
    return true;
}

fn pushU32Be(list: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn pushChunk(list: *std.ArrayList(u8), gpa: std.mem.Allocator, tag: *const [4]u8, data: []const u8) !void {
    try pushU32Be(list, gpa, @intCast(data.len));
    try list.appendSlice(gpa, tag);
    try list.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    try pushU32Be(list, gpa, crc.final());
}

const gpa = std.heap.page_allocator;
const w: u32 = 64;
const h: u32 = 64;
var png: std.ArrayList(u8) = .empty;
defer png.deinit(gpa);
try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

var ihdr = [13]u8{ 0, 0, 0, 64, 0, 0, 0, 64, 8, 2, 0, 0, 0 };
try pushChunk(&png, gpa, "IHDR", &ihdr);

const row_bytes = 1 + w * 3;
const raw = try gpa.alloc(u8, row_bytes * h);
defer gpa.free(raw);
for (0..h) |y| {
    const off = y * row_bytes;
    raw[off] = 0;
    for (0..w) |x| {
        const num: u32 = @intCast(y * w + x);
        if (isPrimeSmall(num)) {
            raw[off + 1 + x * 3 + 0] = 247; // Zig gold
            raw[off + 1 + x * 3 + 1] = 164;
            raw[off + 1 + x * 3 + 2] = 29;
        } else {
            raw[off + 1 + x * 3 + 0] = 24; // Dark slate
            raw[off + 1 + x * 3 + 1] = 24;
            raw[off + 1 + x * 3 + 2] = 37;
        }
    }
}

var zbuf: std.ArrayList(u8) = .empty;
defer zbuf.deinit(gpa);
try zbuf.appendSlice(gpa, &.{ 0x78, 0x01, 0x01 });
const rlen: u16 = @intCast(raw.len);
var lb: [2]u8 = undefined;
std.mem.writeInt(u16, &lb, rlen, .little);
try zbuf.appendSlice(gpa, &lb);
std.mem.writeInt(u16, &lb, ~rlen, .little);
try zbuf.appendSlice(gpa, &lb);
try zbuf.appendSlice(gpa, raw);
try pushU32Be(&zbuf, gpa, std.hash.Adler32.hash(raw));

try pushChunk(&png, gpa, "IDAT", zbuf.items);
try pushChunk(&png, gpa, "IEND", &.{});
rt.displayMarkdown("**Prime Map (`0..4095`, gold = prime, navy = composite):**");
rt.displayPng(png.items);
```

---

➡️ **Next:** See [📖 CLI & API Reference](cli-and-reference.md) for every flag, magic, and `rt.*` signature, or [🏗️ Architecture & Benchmarks](architecture.md) to look under the hood.
