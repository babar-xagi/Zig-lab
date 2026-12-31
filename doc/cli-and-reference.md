# 📖 ZigKernel CLI, Magics & Runtime API Reference

> **Complete technical reference for `zigkernel v1.0.0` (Jupyter Protocol `5.5`, Zig `0.17.x`).**

📚 **Docs Navigation:** [🏠 README](../README.md) · [📘 User Guide](user.md) · [👨‍🍳 Cookbook](cookbook.md) · [📖 CLI & API Reference](cli-and-reference.md) · [🏗️ Architecture & Benchmarks](architecture.md)

---

## 🧭 Where to type each command

| Location | Example | What it tells you |
| --- | --- | --- |
| Terminal, from the project root | `./zigkernel/zig-out/bin/zigkernel --check-zig` | Which compiler the kernel will use |
| Notebook, one command per cell | `%vars` | Which declarations and variables are available |
| Notebook, first line above Zig code | `%%time` | How long compilation and execution took |
| Notebook, inside Zig code | `rt.displayMarkdown("**Ready**");` | Whether rich output reaches the frontend |

The commands below assume that `zigkernel` is on your shell path. For a local build, substitute `./zigkernel/zig-out/bin/zigkernel` from the project root.

## 1. 💻 Command-Line Interface (`zigkernel`)

```bash
zigkernel [OPTIONS] <connection_file>
```

| Flag / Command | Arguments | Description |
| :--- | :--- | :--- |
| `<connection_file>` | path | Start the Jupyter kernel using a Jupyter connection JSON file. |
| `-f <connection_file>` | path | Start kernel (`ipykernel`-compatible flag alias). |
| `--check-zig` / `--doctor` | `[--zig <path>]` | Preflight check: verify the discovered `zig` binary matches the pinned `0.17.x` series in `.zig-version`, and report hot-reload status. Exits `0` if OK, `1` if missing/incompatible. |
| `--install` | `[--dir <path>]` | Atomically write `zig/kernel.json` pointing to the running `zigkernel` binary so JupyterLab discovers `"Zig"`. |
| `--dir <path>` | path | Custom Jupyter kernels directory used with `--install` (e.g. `--install --dir /tmp/test-kernels`). |
| `--zig <path>` | path | Override automatic Zig compiler discovery with an explicit `zig` binary path. |
| `--allow-unknown-zig` | — | Bypass the startup `0.17.x` version guard (use only when intentionally testing an unverified Zig release). |
| `--no-hotreload` | — | Disable the incremental compiler daemon & worker; fall back to Phase 2 stateless `zig build-exe` mode. |
| `--version` / `-v` | — | Print `zigkernel 1.0.0 (Jupyter protocol 5.5, Zig 0.17.1)`. |
| `--help` / `-h` | — | Display CLI usage help. |
| `--worker <port> <token>` | internal | Internal flag used by `zigkernel` when spawning its isolated worker subprocess (not invoked manually). |

### 🔍 Zig Compiler Discovery Order

`compiler.resolveZigExecutable` resolves the Zig binary in the following strict priority order:

1. Explicit `--zig <path>` CLI argument
2. `ZIG` environment variable
3. `zig` (or `zig.exe` on Windows) found on `PATH`
4. `$HOME/.local/bin/zig`
5. Literal `"zig"` / `"zig.exe"` fallback

---

## 2. 🌍 Environment Variables

| Variable | Effect |
| :--- | :--- |
| `ZIG` | Path to the Zig compiler binary (overridden by `--zig`). |
| `ZIGKERNEL_ALLOW_UNKNOWN_ZIG` | Set to `1` or `true` to bypass the pinned `0.17.x` version guard (equivalent to `--allow-unknown-zig`). |
| `JUPYTER_DATA_DIR` | Highest-priority override for `--install` target (`$JUPYTER_DATA_DIR/kernels/zig/kernel.json`). |
| `XDG_DATA_HOME` | Linux/Unix override for `--install` target (`$XDG_DATA_HOME/jupyter/kernels/zig/kernel.json`). |
| `ZIGKERNEL_EXE` | Path override used by the Python test & benchmark suites (`zigkernel/tests/*.py`). |
| `ZIGKERNEL_WORKER_EXE` | Override worker executable path (set automatically by `zig build test`). |

---

## 3. 📂 Platform Kernelspec & Session Temp Paths

| Platform | Default `--install` Kernelspec Path | Default Hot-Reload Mode | Session Temp Directory |
| :--- | :--- | :--- | :--- |
| **Linux / WSL2** | `$XDG_DATA_HOME/jupyter/kernels/zig/kernel.json` or `~/.local/share/jupyter/kernels/zig/kernel.json` | **Enabled** (incremental compiler daemon + worker) | `/dev/shm/zigkernel-<id>` (fallback `/tmp/zigkernel-<id>`) |
| **macOS** | `~/Library/Jupyter/kernels/zig/kernel.json` | Stateless (`--no-hotreload` default) | `/tmp/zigkernel-<id>` |
| **Windows** | `%APPDATA%\jupyter\kernels\zig\kernel.json` | Stateless (`--no-hotreload` default) | `%TEMP%\zigkernel-<id>` |

> [!NOTE]
> All session temporary directories are deleted automatically on clean kernel `shutdown_request`.

---

## 4. ✨ Line & Cell Magics Reference

Magics may be preceded by blank lines or `//` comments. Cell magics (`%%...`) can be stacked at the top of a cell (for example, `%%time` followed by `%%release fast`), and original line numbers are always preserved in compiler errors!

| Magic | Kind | Syntax & Behavior |
| :--- | :--- | :--- |
| `%vars` | Line | List all persisted declarations in `prelude.zig` (with version counter `vN`) and all worker variable slots with status (`[live]`, `[stale: '<Type>' redefined]`, or `[lost: worker restarted]`). |
| `%reset` | Line | Clear all persisted declarations and worker variable slots in place (~1.7 ms) without restarting the compiler daemon or worker. |
| `%time` | Line | With no args: reprint the last cell's per-stage timing report. With inline Zig code (`%time <expr_or_stmt>`): execute and print stage timings. |
| `%%time` | Cell | Execute the cell body and print `[timing] mode=<mode> cache=<hit|miss> \| parse: ... \| compile: ... \| copy: ... \| run: ... \| total: ...`. Stackable with `%%release`. |
| `%%release` | Cell | `%%release [fast\|safe\|small\|debug]` (defaults to `fast`). Compiles an isolated optimized `.so` in `<session_dir>/release/`, shares session state & live variables, caches identical runs, and leaves the warm Debug daemon untouched. |
| `%flags` | Line | With no args: display current optimize mode & extra build flags. Accepts `--reset`, `-Doptimize=debug\|safe\|fast\|small`, `-O <mode>`, `-O<mode>`, `-freference-trace[=N]`, `-fno-reference-trace`, `--error-limit <N>`, `-Dcpu=<cpu>` / `-mcpu=<cpu>`. |
| `%fmt` | Line | With inline Zig code: format via `zig fmt --stdin`. With no args: format all currently persisted user declarations in `prelude.zig`. |
| `%%fmt` | Cell | Format the Zig source below using `zig fmt --stdin` (handles both top-level declarations and bare statement blocks). |

---

## 5. 🧩 Runtime Helper API (`rt.*` / `kernel_rt.zig`)

Every wrapped cell automatically imports `const std = @import("std");` and `const rt = @import("kernel_rt");`.

### 📤 Output & Stream Control

| Function | Signature | Description |
| :--- | :--- | :--- |
| `rt.print` | `pub fn print(comptime fmt: []const u8, args: anytype) void` | Format and write to Jupyter `stdout` (4 KiB stack-buffered; auto-flushed on `\n`, buffer full, rich display, input, and cell exit). |
| `rt.eprint` | `pub fn eprint(comptime fmt: []const u8, args: anytype) void` | Format and write directly to Jupyter `stderr`. |
| `rt.writeStdout` | `pub fn writeStdout(bytes: []const u8) void` | Write raw bytes to buffered Jupyter `stdout`. |
| `rt.writeStderr` | `pub fn writeStderr(bytes: []const u8) void` | Write raw bytes directly to Jupyter `stderr`. |
| `rt.flush` | `pub fn flush() void` | Immediately flush any buffered `stdout` bytes to JupyterLab. |

### 🎨 Rich MIME Display (`display_data`)

| Function | MIME Type | Signature | Description |
| :--- | :--- | :--- | :--- |
| `rt.display` | custom | `pub fn display(mime: []const u8, data: []const u8) void` | Publish a `display_data` message with any MIME type. |
| `rt.displayHtml` | `text/html` | `pub fn displayHtml(html: []const u8) void` | Render an HTML snippet inline. |
| `rt.displayHtmlFmt` | `text/html` | `pub fn displayHtmlFmt(comptime fmt: []const u8, args: anytype) void` | Format and render HTML inline. |
| `rt.displayMarkdown` | `text/markdown` | `pub fn displayMarkdown(md: []const u8) void` | Render Markdown inline. |
| `rt.displayMarkdownFmt` | `text/markdown` | `pub fn displayMarkdownFmt(comptime fmt: []const u8, args: anytype) void` | Format and render Markdown inline. |
| `rt.displaySvg` | `image/svg+xml` | `pub fn displaySvg(svg: []const u8) void` | Render inline SVG vector graphics. |
| `rt.displayJson` | `application/json` | `pub fn displayJson(json_bytes: []const u8) void` | Render native JSON inside Jupyter's interactive collapsible JSON viewer. |
| `rt.displayLatex` | `text/latex` | `pub fn displayLatex(tex: []const u8) void` | Render LaTeX math equations. |
| `rt.displayText` | `text/plain` | `pub fn displayText(text: []const u8) void` | Render plain text as a `display_data` block. |
| `rt.displayPng` | `image/png` | `pub fn displayPng(raw_png_bytes: []const u8) void` | Base64-encode raw PNG bytes and display the image inline. |
| `rt.displayPngBase64` | `image/png` | `pub fn displayPngBase64(b64: []const u8) void` | Display pre-encoded base64 PNG data inline. |

### 📊 Expression Results (`execute_result` / `Out[N]`)

| Function | Signature | Description |
| :--- | :--- | :--- |
| `rt.show` | `pub fn show(value: anytype) void` | Format any Zig value (`int`, `float`, `bool`, `enum`, string, struct/array/slice) and publish as `Out[N]`. Silently ignores `void`. |
| `rt.showText` | `pub fn showText(text: []const u8) void` | Publish raw `text/plain` directly as `Out[N]`. |

### 💬 Interactive Input (`stdin`)

| Function / Type | Signature | Description |
| :--- | :--- | :--- |
| `rt.input` | `pub fn input(buf: []u8, prompt: []const u8) InputError![]const u8` | Prompt the user for a line of text via Jupyter `input_request` / `input_reply`. |
| `rt.inputPassword` | `pub fn inputPassword(buf: []u8, prompt: []const u8) InputError![]const u8` | Prompt the user for masked password input (`password: true`). |
| `rt.InputError` | `error{ NoHost, StdinNotAllowed, Interrupted, BufferTooSmall }` | Returned when frontend disallows stdin, user interrupts, or buffer capacity is exceeded. |

### 💾 Persistent Worker Slots (`SlotStore`)

| Function / Type | Signature | Description |
| :--- | :--- | :--- |
| `rt.slot` | `pub fn slot(comptime T: type, name: []const u8) SlotError!SlotHandle(T)` | Look up or allocate a named slot; returns `.{ .ptr: *T, .created: bool }`. Fails with `error.SlotTypeMismatch` if layout/hash differs. |
| `rt.slotInit` | `pub fn slotInit(comptime T: type, name: []const u8, default_value: T) SlotError!*T` | Look up slot, writing `default_value` only when first created. |
| `rt.slotReset` | `pub fn slotReset(comptime T: type, name: []const u8, value: T) SlotError!*T` | Create or overwrite a named slot with a new value & type. |
| `rt.slotExisting` | `pub fn slotExisting(comptime T: type, name: []const u8) SlotError!*T` | Look up an existing slot without creating it (`error.MissingVariable` or `error.StaleVariable`). |
| `rt.typeHash` | `pub fn typeHash(comptime T: type) u64` | Compute a deep comptime structural fingerprint (fields, offsets, sizes, alignment, nested types). |
| `rt.SlotError` | `error{ NoHost, SlotTypeMismatch, StaleVariable, MissingVariable }` | Slot lookup/type-safety error set. |

---

<a id="errors"></a>

## 6. 🚨 Jupyter Error Names (`ename`)

| `ename` | When It Happens | Recovery Behavior |
| :--- | :--- | :--- |
| `CompileError` | Zig syntax or type error in cell or new declaration. | Line & column remapped to `cell.zig:<line>:<col>:`; staged session changes rolled back; worker & live variables untouched. |
| `ZigError` | Cell returned a Zig error union (`return error.Foo;`). | Reported cleanly with error name; worker & live variables remain intact. |
| `StaleVariableError` | Cell references a variable whose type (or transitive dependency) was redefined, or whose value was lost after a worker crash. | Caught pre-compile in ~2 ms; re-initialize with `var name = ...;` or run `%reset`. |
| `Panic` | Runtime `@panic`, safety check failure, or crash inside worker. | Isolated worker restarts automatically; `prelude.zig` declarations survive; live vars marked `[lost]`. |
| `KeyboardInterrupt` | User interrupted execution (`interrupt_request` / JupyterLab Stop ■). | Active compile or worker killed promptly (~14 ms); worker respawns transparently on next cell. |
| `MagicError` | Unknown magic or invalid arguments to `%flags` / `%%release` / `%vars` / `%reset`. | No session state modified. |
| `FormatError` | `zig fmt --stdin` reported a syntax error in `%fmt` / `%%fmt`. | Shows exact `zig fmt` diagnostic; no session state modified. |

---

<a id="troubleshooting"></a>

## 7. 🔧 Troubleshooting Matrix

| Symptom | Likely Cause | Fix |
| :--- | :--- | :--- |
| `error: Unsupported Zig version '0.16.0'...` | Active `zig` on `PATH` is not `0.17.x`. | Install Zig `0.17.1`, add it to `PATH` (or pass `--zig /path/to/zig` / `ZIG=/path/to/zig`), then verify with `./zigkernel --check-zig`. |
| `error: Failed to execute Zig compiler 'zig': FileNotFound` | `~/.local/bin` is not in `PATH` when JupyterLab launches. | Add `export PATH="$HOME/.local/bin:$PATH"` to your shell profile, or verify `~/.local/bin/zig` exists (`zigkernel` also checks `$HOME/.local/bin/zig` automatically). |
| JupyterLab shows `"ZigLab (Zig 0.17)"` instead of `"Zig"` | Legacy Python kernelspec is selected instead of native `zigkernel`. | Run `./zigkernel/zig-out/bin/zigkernel --install` and choose **"Zig"** in the JupyterLab launcher. |
| `StaleVariableError: Stale variable 'p'...` | You redefined a `struct`/`enum`/`union` that `p` depends on (or the worker restarted after a panic/interrupt). | Re-initialize the variable (`var p = ...;`) or run `%reset` to start fresh. |
| `error.StdinNotAllowed` from `rt.input` | Cell executed in non-interactive mode (`allow_stdin=false`, e.g., `nbconvert` or headless test). | Handle `error.StdinNotAllowed` with a fallback default (see [Cookbook §7.3](cookbook.md#input-errors)). |
| First cell takes ~1.8 s | One-time Zig `std` + compiler daemon warmup for the new kernel session. | Normal! Subsequent edits run in **~35–50 ms** and identical re-runs in **~2 ms**. |
| Leftover `/dev/shm/zigkernel-*` after `SIGKILL` to Jupyter itself | Kernel was hard-killed without receiving `shutdown_request`. | Safe to clean anytime with `rm -rf /dev/shm/zigkernel-* /tmp/zigkernel-*`. |
