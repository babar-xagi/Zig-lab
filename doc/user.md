# 📘 Zig-Lab user guide

[Home](../README.md) · [Roman Urdu](roman-urdu.md) · [Cookbook](cookbook.md) · [Command reference](cli-and-reference.md)

Start here to install the native **Zig** kernel, check that cells share state, and learn how to recover when something goes wrong.

[Install](#install) · [First notebook](#first) · [Resume work](#resume) · [Troubleshooting](#help)

## 🧭 Choose your setup

| Your machine | Recommended path |
| --- | --- |
| Linux or Windows with WSL2 | Follow the steps below. Run JupyterLab and Zig inside the same Linux environment. |
| Cloud Linux | Use the same steps in your checkout. The compiler sends updates directly and needs no `fanotify` permission. |
| Native Windows or macOS | The default kernel compiles standalone cells. For the full cookbook, connect to a Linux Jupyter server. |
| Existing JupyterLab and Zig 0.17.x | Skip the Python setup and build the kernel with your existing `zig` executable. |

> [!CAUTION]
> Notebook cells can read and write files as your user. Review unfamiliar code before choosing **Run All**. Worker isolation helps recover from crashes. It does not restrict file access.

<a id="install"></a>

## 1. 📦 Prepare the tools

Run **bash** blocks in a terminal. Later, run **zig** blocks inside JupyterLab. Start with [uv](https://docs.astral.sh/uv/getting-started/installation/) and Git installed.

```bash
git clone https://github.com/babar-xagi/Zig-lab.git
cd Zig-lab
```

Already cloned? Open a terminal in the folder containing `pyproject.toml` and `zigkernel/`. Run the following from that folder.

```bash
uv sync --frozen
. .venv/bin/activate
export PATH="$(python -c 'import ziglang; print(ziglang.__path__[0])'):$PATH"
python --version
zig version
```

Expect **Python 3.15.2** and **Zig 0.17.1**. The first command installs the locked packages. The next two commands select the Python environment and its bundled compiler for this shell.

## 2. 🔧 Build and register the kernel

```bash
(
  set -e
  cd zigkernel
  zig build --summary all
  zig-out/bin/zigkernel --check-zig
  zig-out/bin/zigkernel --install
)
jupyter kernelspec list
```

The parentheses keep the terminal in the project root. Look for a successful toolchain check and a **zig** entry in the kernel list. The first build can take several minutes. The registration stores the executable's absolute path, so repeat this step after moving the checkout.

<details>
<summary>Already have a native release binary?</summary>

Use a matching archive from [GitHub Releases](https://github.com/babar-xagi/Zig-lab/releases) if available. Verify it against the release checksums and extract it to a permanent directory. With Zig on your path, run `./zigkernel --check-zig` and `./zigkernel --install` from that directory. Build from current source for the latest cloud fixes.

</details>

<a id="first"></a>

## 3. 📓 Create a notebook

```bash
python -m jupyterlab
```

1. Keep the terminal running. Open JupyterLab and choose **File → New → Notebook**.
2. Select **Zig**. The similarly named **ZigLab (Zig 0.17)** belongs to the older Python prototype.
3. Rename the notebook to `vectors.ipynb`. Paste one block per **Code** cell and press **Shift + Enter** to run it.
4. Wait for the first compilation to finish. A number beside the cell shows execution order. Editing a cell changes the text immediately, but affects the session only after you run it.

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
Look for `mode=release-fast` in the timing report. The first optimized build can take considerably longer than a Debug edit. Compare `run` separately from compilation time.

**Cell 5 — Prompt interactively from the notebook:**
```zig
var buf: [64]u8 = undefined;
const who = try rt.input(&buf, "Your name: ");
rt.print("Happy hacking in Zig, {s}!\n", .{who});
```

➡️ **Want dozens more ready-to-run examples (PNG generation, SVG charts, JSON trees, LaTeX, struct redefinition recovery, worker slots, standalone `pub fn main`, and an end-to-end Prime Counting mini-project)?** Open the **[👨‍🍳 ZigKernel Cookbook](cookbook.md)**!

---

<a id="resume"></a>

### 💾 Save, close and come back

Press **Ctrl + S** to save the code and visible output. A saved notebook does not contain the worker's memory. To make it reproducible, put definitions and initial values above calculations, then choose **Restart Kernel and Run All Cells**. Answer the prompt in Cell 5 when it appears.

To reopen the project in a fresh Linux shell, start at the repository root.

```bash
. .venv/bin/activate
export PATH="$(python -c 'import ziglang; print(ziglang.__path__[0])'):$PATH"
python -m jupyterlab
```

| Action | What happens next |
| --- | --- |
| Rerun Cell 2 | `v.x` increases by another 2. Rerun Cell 1 to restore the initial vector. |
| Run `%vars` | Inspect the session before changing anything. |
| Redefine a type | Recreate variables that depended on its old layout. |
| Interrupt a running worker | Declarations survive. Reinitialize live values marked lost. |
| Run `%reset` | Session declarations and values are cleared. Notebook text remains. |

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

Recorded historical results are in [`experiments/phase0/RESULTS.md`](../experiments/phase0/RESULTS.md), and the full Phase 0 → `v1.0.0` comparison table is in [🏗️ Architecture & Benchmarks](architecture.md#benchmarks).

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

<a id="help"></a>

## 8. 🔧 Troubleshooting

| Symptom | First check | Recovery |
| --- | --- | --- |
| `uv` is missing | Run `uv --version` in a new terminal. | Follow the [uv installation guide](https://docs.astral.sh/uv/getting-started/installation/) for your shell. |
| `zig` is missing or incompatible | Run `command -v zig` and `zig version`. | Activate the environment and repeat the `export PATH` step from [installation](#install). Restart JupyterLab from that shell. |
| No **Zig** tile | Check `jupyter kernelspec list`. | Repeat the native registration in Step 2. Refresh the launcher. |
| A variable disappears between cells | Check the selected kernel and run `%vars`. | Use **Zig** on Linux or WSL2. Remove `--no-hotreload` by registering the native kernel again. Rerun the initialization cells. |
| `StaleVariableError` after a type edit | Identify the old instance in `%vars`. | Recreate that instance using the new type. See the [recovery recipe](cookbook.md#c3). |
| A cell runs indefinitely | Choose **Kernel → Interrupt Kernel**. | Inspect `%vars` and reinitialize lost values. A full kernel restart also clears declarations. |
| A release test times out on a shared host | Check that the compiler is still running. | Set `export ZIGKERNEL_TEST_TIMEOUT=240` before running Phase 5 or the benchmark. Run timing checks separately from other builds. |

For more detail, use the [error reference](cli-and-reference.md#errors) or the [troubleshooting matrix](cli-and-reference.md#troubleshooting).
