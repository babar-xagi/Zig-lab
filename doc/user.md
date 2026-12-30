# 📘 Zig-Lab User Guide (`zigkernel v1.0.0`)

> ⚡ **A native, pure-Zig, stateful hot-reload Jupyter kernel for Zig `0.17.x` — zero `libzmq` or Python runtime dependencies.**

📚 **Documentation Suite**
- [🏠 Project README](../README.md) — Overview, highlights & quickstart
- [📘 User Guide](user.md) *(you are here)* — Installation, setup, JupyterLab workflow & testing
- [👨‍🍳 ZigKernel Cookbook](cookbook.md) — 11 chapters of copy-paste notebook recipes (state, rich MIME, PNG, `%%release`, stdin, mini-project)
- [📖 CLI & API Reference](cli-and-reference.md) — Complete CLI flags, env vars, magics, `rt.*` API, errors & troubleshooting
- [🏗️ Architecture & Benchmarks](architecture.md) — Internals, optimizations & Phase 0 → `v1.0.0` performance table
- [🗺️ Roadmap](../roadmap.md) — Full Phase 0–7 engineering history

---

## 🎯 Project Status Overview

| Milestone | Status | Highlights |
| :--- | :---: | :--- |
| **Phase 0** — Measure & Prototype | ✅ Complete | Zig `0.17.1` benchmarks & sparse-copy `.so` hot-reload prototype (`26.5–37.4 ms` post-edit). |
| **Phase 1 & 6** — Pure-Zig ZMTP Protocol | ✅ Complete | Native ZMTP 3.1/3.0 transport (`zmq.zig`, zero `libzmq` C dep), Jupyter Protocol `5.5`, HMAC-SHA256, `--install`. |
| **Phase 2** — Execution & Line Mapping | ✅ Complete | AST wrapping & `is_complete_request`, live concurrent `stdout`/`stderr`, exact error line maps, `--no-hotreload`. |
| **Phase 3** — Hot-Reload Core | ✅ Complete | Long-lived incremental daemon (`--listen=-`), sparse `.so` copy, isolated `--worker`, auto-respawn on crash/SIGKILL. |
| **Phase 4** — AST Session State | ✅ Complete | Persistent `prelude.zig` declarations & worker `var`/runtime-`const` slots, transitive `StaleVariableError`, `Out[N]` echo, `%vars`/`%reset`. |
| **Phase 5** — Jupyter Polish | ✅ Complete | Rich MIME (HTML/MD/SVG/JSON/LaTeX/PNG), ~1.2 ms AST Tab completion & hover docs, `%%release`, `%%time`, `%flags`, `%fmt`/`%%fmt`, live `stdin`. |
| **Phase 7** — Ship & Maintain (`v1.0.0`) | ✅ Complete | Pinned `.zig-version` (`0.17.1`) guard, `--check-zig`/`--doctor`, upstream `jupyter_kernel_test`, golden/ship & CI benchmarks, 5-OS release automation. |

---

## 1. ✅ Prerequisites

> [!IMPORTANT]
> **Toolchain requirement:** `zigkernel v1.0.0` **needs Zig `0.17.x`** (pinned in [`zigkernel/.zig-version`](../zigkernel/.zig-version): `0.17.1`).  
> Unsupported Zig versions (e.g. `0.16.x` or `0.18.x`) are refused cleanly at startup with an actionable error message. Pass `--allow-unknown-zig` or set `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` only if you intentionally want to test an unverified Zig release.

| Tool | Required For | Recommended Version |
| :--- | :--- | :--- |
| **Zig** | Building & running `zigkernel` (compiling notebook cells) | **`0.17.1`** (`0.17.x`) |
| **JupyterLab** (or `uv`) | Interactive notebook UI & upstream conformance tests | JupyterLab 4 + `uv 0.13+` |
| **Python 3** | Running the zero-dep verification & benchmark suites | Python `3.10+` (tested on `3.15.2`) |

Ensure your local bin folder is on `PATH`:

```bash
export PATH="$HOME/.local/bin:$PATH"
zig version       # 0.17.1 (needs Zig 0.17.x)
uv --version      # 0.13.10
python3 --version # 3.15.2
```

### 🖥️ Platform Support

- **Linux (`x86_64` / `aarch64`) & Windows WSL2:** Full fast path — hot-reload incremental compiler daemon + isolated worker + `/dev/shm` sparse `.so` copy (**~45 ms** live edits, **~2.1 ms** cached re-runs).
- **macOS (`aarch64` / `x86_64`) & Windows (`x86_64`):** Native prebuilt binaries & source builds supported; defaults to stateless `zig build-exe` mode while Zig's incremental watch linker matures on non-Linux hosts.

---

## 2. 🚀 Installation

### Option A: Prebuilt Release Binary (Fastest)

Download the archive for your OS/arch from **GitHub Releases (`v1.0.0`)** (`linux-x86_64`, `linux-aarch64`, `macos-aarch64`, `macos-x86_64`, or `windows-x86_64`), verify `SHA256SUMS.txt`, and register the kernel:

```bash
tar -xzf zigkernel-v1.0.0-linux-x86_64.tar.gz
cd zigkernel-v1.0.0-linux-x86_64

# 1. Verify Zig 0.17.x toolchain compatibility
./zigkernel --check-zig

# 2. Register the "Zig" kernelspec for JupyterLab
./zigkernel --install
```

### Option B: Build from Source

From the repository root:

```bash
cd zigkernel
zig build --summary all                 # Debug build (~1 s)
# Optional ReleaseSafe optimized binary:
# zig build -Doptimize=safe --summary all

./zig-out/bin/zigkernel --version       # zigkernel 1.0.0 (Jupyter protocol 5.5, Zig 0.17.1)
./zig-out/bin/zigkernel --check-zig     # Verifies Zig 0.17.x & hot-reload support
./zig-out/bin/zigkernel --install       # Writes user Jupyter kernelspec
cd ..
```

### Option C: Clean Rebuild from Scratch

If you ever want to wipe all local Zig build caches, leftover tmpfs workspaces, and reinstall the kernelspec cleanly:

```bash
rm -rf zigkernel/.zig-cache zigkernel/zig-out
rm -rf /dev/shm/zigkernel-* /tmp/zigkernel-*
rm -rf ~/.local/share/jupyter/kernels/zig

cd zigkernel && zig build --summary all && ./zig-out/bin/zigkernel --check-zig && ./zig-out/bin/zigkernel --install && cd ..
```

> [!TIP]
> To test writing a kernelspec into a custom directory without modifying your user Jupyter config:
> ```bash
> ./zigkernel/zig-out/bin/zigkernel --install --dir /tmp/test-kernels
> ```

---

## 3. 🧪 Launching JupyterLab & Your First 5-Minute Notebook

Start JupyterLab with `uv` (or your existing Jupyter installation):

```bash
uv run --with jupyterlab jupyter lab
```

In the JupyterLab Launcher, select the **"Zig"** kernel *(not the legacy `"ZigLab (Zig 0.17)"` kernel)*.

Try these 5 quick cells to experience the core workflow immediately:

**Cell 1 — Define a reusable struct & function (persisted automatically):**
```zig
const Vec2 = struct {
    x: f64,
    y: f64,
    pub fn norm(self: Vec2) f64 {
        return @sqrt(self.x * self.x + self.y * self.y);
    }
};
var v = Vec2{ .x = 3.0, .y = 4.0 };
v.norm()
```
*Output:* `Out[1]: 5`

**Cell 2 — Mutate persistent state & test Tab completion (`v.` + `Tab`):**
```zig
v.x += 2.0;
rt.displayHtmlFmt("<b>Updated Vec2:</b> ({d:.1}, {d:.1}) &rarr; norm = <code>{d:.2}</code>", .{ v.x, v.y, v.norm() });
```
*Output:* Styled inline HTML displaying `(5.0, 4.0) → norm = 6.40`

**Cell 3 — Inspect live session state:**
```zig
%vars
```

**Cell 4 — Run heavy compute at full native speed (`%%release fast`):**
```zig
%%time
%%release fast
var acc: u64 = 0;
var i: u64 = 1;
while (i <= 25_000_000) : (i += 1) acc +%= (i *% 2654435761) ^ (i >> 3);
std.mem.doNotOptimizeAway(&acc);
acc
```
*Output:* `[timing] mode=release-fast cache=miss | ... | run: ~8.6 ms ...` (~11× faster than Debug, while keeping your next Debug edit at ~35–45 ms!)

**Cell 5 — Prompt interactively from the notebook:**
```zig
var buf: [64]u8 = undefined;
const who = try rt.input(&buf, "Your name: ");
rt.print("Happy hacking in Zig, {s}!\n", .{who});
```

➡️ **Want dozens more ready-to-run examples (PNG generation, SVG charts, JSON trees, LaTeX, struct redefinition recovery, worker slots, standalone `pub fn main`, and an end-to-end Prime Sieve mini-project)?** Open the **[👨‍🍳 ZigKernel Cookbook](cookbook.md)**!

---

## 4. 🧰 Day-to-Day Features at a Glance

- **🧠 Automatic Cross-Cell State:** `struct`, `enum`, `union`, `fn`, and comptime `const` persist in `prelude.zig`; top-level `var` and runtime `const` persist in the isolated worker's `SlotStore`.
- **🛡️ Safe Redefinition:** Redefining a type transitively invalidates dependent variables (even same-size struct changes!) and raises a clear `StaleVariableError` pre-compile (~2 ms) until re-initialized.
- **📊 Expression Echoing (`Out[N]`):** End any cell with a bare Zig expression (no `;`) to display its formatted value automatically.
- **🎨 Rich MIME Display:** `rt.displayHtml`, `rt.displayHtmlFmt`, `rt.displayMarkdown`, `rt.displayMarkdownFmt`, `rt.displaySvg`, native `rt.displayJson`, `rt.displayLatex`, `rt.displayText`, `rt.displayPng` (auto-base64), `rt.displayPngBase64`, and `rt.display`.
- **✨ Instant IDE Features:** Sub-2 ms in-process AST Tab completion (`complete_request`) and `Shift+Tab` hover inspection (`inspect_request`) for your structs, fields, methods, `rt.*`, `std.*`, `@builtins`, and magics.
- **🚀 Magics:** `%vars`, `%reset`, `%time`, `%%time`, `%%release [fast|safe|small]`, `%flags`, `%fmt`, and `%%fmt`.
- **💬 Interactive `stdin`:** `rt.input(&buf, "Prompt: ")` and `rt.inputPassword(&buf, "Secret: ")` with interrupt support.
- **🩺 Exact Error Mapping & Crash Isolation:** Compiler errors in standalone cells, wrapped cells, current-cell `prelude.zig` declarations, and `%%release` cells map cleanly to `cell.zig:<line>:<col>:`. Runtime panics & interrupts kill only the isolated worker — `zigkernel` and your `prelude.zig` declarations survive.

*(Full signatures, CLI flags, and magic syntax are documented in [📖 CLI & API Reference](cli-and-reference.md).)*

---

## 5. ✅ Verification, Conformance & Benchmarking

### 5.1 Zig Unit & Live 5-Socket Integration Tests (`31/31`, leak-checked)

```bash
zig build test --summary all --build-file zigkernel/build.zig
```

Covers ZMTP 3.1/3.0 framing, `REP`/`PUB`/`ROUTER`, HMAC-SHA256, UUIDv4, ISO-8601, `--install`, `.zig-version` compatibility guard, `kernel_rt` MIME/PNG/stdin/slots, `SlotStore` & fence scanner, AST wrapping & completeness, `SessionState`, `intellisense` completion/hover, `OptimizeMode` flag parsing, `cell.zig` & `prelude.zig` line remapping, and a live 5-socket end-to-end integration test under `std.testing.allocator`.

### 5.2 Independent Python Verification & Benchmark Suites (Zero External Deps)

From the repository root:

```bash
python3 -W error zigkernel/tests/test_phase1_protocol.py   # ZMTP 3.1, HMAC, LONG frames, silent, shutdown
python3 -W error zigkernel/tests/test_phase2_execution.py  # All 9 baseline Zig cells, wrapped lines, panic, interrupt
python3 -W error zigkernel/tests/test_phase3_hotreload.py  # <300 ms budget, ~2 ms cache, rt.*, SIGKILL, --no-hotreload
python3 -W error zigkernel/tests/test_phase4_session.py    # Cells A-D, stale vars, mixed cells, echo, rollback, %vars/%reset
python3 -W error zigkernel/tests/test_phase5_polish.py     # Rich MIME/PNG, complete/inspect, %%release/%%time/%flags/%fmt, stdin
python3 -W error zigkernel/tests/test_phase7_ship.py       # Version guard refusal, 8-case golden error lines, crash/SIGKILL/interrupt
python3 -W error zigkernel/tests/bench_ci.py --strict      # End-to-end latency & release speedup budget gate
```

### 5.3 Official Upstream `jupyter_kernel_test` Conformance (`msgspec_v5`)

Make sure `./zigkernel/zig-out/bin/zigkernel --install` has been run, then:

```bash
uv run --with jupyter-kernel-test --with jupyter-client \
  python zigkernel/tests/test_jupyter_conformance.py
```

Validates every message against upstream Jupyter `msgspec_v5` schemas across `kernel_info`, stdout, stderr, completion, `is_complete`, error, `execute_result`, `display_data`, and `inspect`.

### 5.4 Confirm Zero Leaked `tmpfs` Session Directories

```bash
ls -la /dev/shm/zigkernel-* 2>/dev/null || echo "shm clean"
```

---

## 6. 🔬 Phase 0 Benchmarks & Prototypes

The original Phase 0 measurement scripts and standalone hot-reload prototype live under `experiments/phase0/`:

```bash
zig run experiments/phase0/std_practice/main.zig -- zig
zig run experiments/phase0/hot_reload/host.zig -- zig experiments/phase0/hot_reload/session
zig run experiments/phase0/hello.zig
(cd experiments/phase0/incr_proj && zig build -fincremental)
python3 experiments/phase0/bench.py
python3 experiments/phase0/watch_diag.py
```

Recorded historical results are in [`experiments/phase0/RESULTS.md`](../experiments/phase0/RESULTS.md), and the full Phase 0 → `v1.0.0` comparison table is in [🏗️ Architecture & Benchmarks](architecture.md#4--performance-benchmarks-across-phases).

---

## 7. 🐍 Legacy Python Prototype (`v0.7.0`, Zig `0.17.1`)

The original Python-based prototype (`"ZigLab (Zig 0.17)"`) remains available under `src/zig_jupyter_kernel/` via `pyproject.toml` (`ziglang==0.17.1`, `ipykernel`, `jupyterlab`):

```bash
uv sync
uv run python -m unittest discover -s tests -v
uv run ziglab install
uv run ziglab doctor
uv run ziglab lab
```

> [!NOTE]
> Use **`zigkernel`** (`"Zig"` kernel, Zig `0.17.x`) for native performance, persistent session state, rich MIME, magics, and zero Python runtime dependencies.

---

## 8. 🔧 Quick Troubleshooting

- **`zig: command not found` or `uv: command not found`:** Export `PATH="$HOME/.local/bin:$PATH"`.
- **`Unsupported Zig version '...'`:** Run `./zigkernel/zig-out/bin/zigkernel --check-zig` and install Zig `0.17.1` (`0.17.x`), or pass `--zig /path/to/zig`.
- **`StaleVariableError`:** Re-initialize the stale variable with `var name = ...;` after redefining a struct, or run `%reset`.
- **More fixes & full error table:** See [📖 CLI & API Reference — Troubleshooting Matrix](cli-and-reference.md#7--troubleshooting-matrix).
