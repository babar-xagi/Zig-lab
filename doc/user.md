# Zig-Lab User Guide: How to Run and Test

> **Current Project Status**
> - **Phase 0 (Complete & Optimized):** Zig `0.17.1` benchmarks, `std` primitives, and sparse-copy `.so` hot-reload prototype (`26.5–37.4 ms` post-edit end-to-end).
> - **Phase 1 (Complete):** Pure-Zig ZMTP 3.1/3.0 transport (zero `libzmq` C dependency), Jupyter Messaging Protocol `v5.5`, HMAC-SHA256 signing, `--install` CLI, and `busy`/`idle`/`interrupt`/`shutdown` handling.
> - **Phase 2 (Complete):** AST cell wrapping (`wrapper.zig`), `is_complete_request` via `std.zig.Ast`, live concurrent `stdout`/`stderr` streaming, exact error line remapping, and stateless fallback (`--no-hotreload`).
> - **Phase 3 (Complete):** Hot-Reload Core (`compiler.zig` + `worker.zig` + `kernel_rt.zig`) — long-lived BSP incremental compiler daemon (`zig build -fincremental --listen=-`), background pre-warming, sparse-copied `.so` generations, isolated persistent `--worker` process (`dlopen`, no `dlclose`), `rt.print`/`rt.display`/`rt.slotInit`, and automatic worker respawn after panics, interrupts, or external `SIGKILL`.
> - **Phase 4 (Complete):** AST-Based Session State (`session.zig`) — automatic cross-cell declarations in `prelude.zig`, automatic live `var` & runtime `const` persistence in worker `SlotStore`, transitive stale-variable invalidation (`StaleVariableError`), trailing expression echoing (`Out[N]`), `%vars` / `%reset`, **~45–50 ms** stateful live edits, and **~2.0–2.6 ms** cached re-runs.
> - **Phase 5 (`zigkernel/` v0.5.0 — Complete):** Jupyter Polish (`intellisense.zig` + `kernel_rt.zig` + `compiler.zig` + `session.zig`) — rich MIME helpers (`rt.displayHtml`/`HtmlFmt`, `displayMarkdown`, `displaySvg`, native `displayJson`, `displayLatex`, `displayPng` with base64 encoding), sub-3 ms in-process AST completion (`complete_request`) & hover inspection (`inspect_request`), isolated `%%release [fast|safe|small]` optimized builds while preserving the warm Debug daemon, stackable `%%time` / `%time` per-stage timings, `%flags`, `%fmt` / `%%fmt` via `zig fmt --stdin`, and interrupt-safe `stdin` (`rt.input` / `rt.inputPassword`).
> - **Phase 6 (Complete):** Pure-Zig ZMTP 3.1/3.0 transport (`zmq.zig`) with zero `libzmq` C dependency.
> - **Phase 7 (`zigkernel/` v1.0.0 — Complete & Verified):** Ship & Maintain — **needs Zig `0.17.x`** (pinned in `zigkernel/.zig-version` = `0.17.1`), startup version guard refusing unsupported Zig versions (`--check-zig` / `--doctor`, `--allow-unknown-zig` / `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1`), current-cell `prelude.zig` → `cell.zig` line/column diagnostic remapping, upstream `jupyter_kernel_test` conformance (`msgspec_v5`), golden error-line & recovery suite (`test_phase7_ship.py`), strict CI benchmark gate (`bench_ci.py`), and GitHub Actions CI + 5-platform `ReleaseSafe` release workflows (`.github/workflows/ci.yml`, `.github/workflows/release.yml`).
> - **Legacy Python Prototype (`v0.7.0`):** Still available under `src/zig_jupyter_kernel/` (targets bundled `ziglang==0.16.0` as `"ZigLab (Zig 0.16)"`).

---

## 1. Prerequisites

**Toolchain requirement:** `zigkernel` `v1.0.0` **needs Zig `0.17.x`** (pinned in `zigkernel/.zig-version`: `0.17.1`). Unknown or incompatible Zig versions are refused cleanly at startup with an actionable message; pass `--allow-unknown-zig` or set `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` only if intentionally testing an unverified Zig version.

Ensure `~/.local/bin` is on your `PATH`:

```bash
export PATH="$HOME/.local/bin:$PATH"
zig version      # 0.17.1 (needs Zig 0.17.x)
uv --version     # 0.13.10
python3 --version # 3.14.4
```

All commands below assume you start in the repository root (`/home/xagi/projects/Zig-lab`).

---

## 2. Build, Install & Test `zigkernel` (`v1.0.0` — Native Stateful Hot-Reload Zig Kernel)

### Step 1: Build the Native Binary

```bash
cd zigkernel
zig build --summary all
```

Produces `zigkernel/zig-out/bin/zigkernel` (`v1.0.0`, zero external C library installs required). For a `ReleaseSafe` distribution binary: `zig build -Doptimize=safe`.

Check CLI version, verify your Zig `0.17.x` toolchain, & view help:
```bash
./zig-out/bin/zigkernel --version
./zig-out/bin/zigkernel --check-zig
./zig-out/bin/zigkernel --help
```

*(Optional flags: `--zig /path/to/zig` or `ZIG=/path/to/zig` to override Zig compiler discovery; `--allow-unknown-zig` or `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` to bypass the `0.17.x` version guard; `--no-hotreload` to use Phase 2 stateless `zig build-exe` fallback.)*

### Step 2: Run the Zig Unit & Multi-Socket Integration Tests

```bash
cd zigkernel
zig build test --summary all
```

Runs `31/31` tests (ZMTP 3.1/3.0 framing, `REP`/`PUB`/`ROUTER`, HMAC-SHA256, UUIDv4, ISO-8601, `--install`, pinned `.zig-version` compatibility guard, `kernel_rt` rich MIME/PNG/stdin/slots, `SlotStore` & fence scanner, AST cell wrapping & completeness, `SessionState` declarations/vars/stale-invalidation/Phase 5 magics, in-process `intellisense` completion & hover inspection, `OptimizeMode` flag parsing, `cell.zig` & `prelude.zig` compile diagnostic line remapping, and a live 5-socket end-to-end integration test) under `std.testing.allocator` leak checking.

### Step 3: Run the Independent Python Verification, Benchmark & Conformance Suites

From the repository root, test the compiled `zigkernel` binary using Python's standard library (`socket`, `hmac`, `json`, `unittest`):

```bash
python3 -W error zigkernel/tests/test_phase1_protocol.py
python3 -W error zigkernel/tests/test_phase2_execution.py
python3 -W error zigkernel/tests/test_phase3_hotreload.py
python3 -W error zigkernel/tests/test_phase4_session.py
python3 -W error zigkernel/tests/test_phase5_polish.py
python3 -W error zigkernel/tests/test_phase7_ship.py
python3 -W error zigkernel/tests/bench_ci.py --strict
```

- `test_phase1_protocol.py` verifies CLI `--version` & `--install`, heartbeat echo, `kernel_info_request` (protocol `5.5`, `.zig`), real `execute_request` streaming + `busy`/`execute_input`/`stream`/`idle`, `silent=true`, >255-byte ZMTP `LONG` frames, tampered HMAC rejection, `is_complete_request`, `interrupt_request`, and clean `shutdown_request` process exit (`rc == 0`).
- `test_phase2_execution.py` runs all 9 test cells verbatim (stderr, Zig 0.16/0.17 `std.Io.File.stdout().writer`, structs/enums/error unions, line-4 compile error mapping, returned `ZigError`, `Panic` + worker restart, live infinite-loop `KeyboardInterrupt` + worker restart, `200_000` → `300_000` prime benchmark, and `comptime fib`), plus wrapped line-2 error remapping and declaration-only cells.
- `test_phase3_hotreload.py` verifies fast non-blocking startup during background daemon warmup, sub-300 ms edit-to-result speed budget (`~50 ms` observed), zero-copy/zero-`dlopen` identical-cell cached fast path (`~2.0 ms`), buffered `rt.print` flush without newline, `rt.display("text/html", ...)`, persistent worker `rt.slotInit` values + `SlotTypeMismatch`, transparent worker auto-respawn after external `SIGKILL` (`~18 ms`), compile-error recovery keeping the same worker alive, and `--no-hotreload` fallback.
- `test_phase4_session.py` verifies Cells A–D verbatim (persisted `Point`/`dist` across cells + auto-persisted `var counter: i32 = 0` incrementing `1 → 2 → 3` with `2.0–2.6 ms` cached re-runs), struct redefinition → transitive & same-size `StaleVariableError` → re-initialization recovery, mixed cells + type-inferred `var` + runtime `const`, trailing expression echoing (`execute_result` / `Out[N]`), transactional rollback on broken declarations, exact `cell.zig:2:` line mapping with active prelude, stateful edit speed budget (`~45–49 ms`), `%vars` / `%reset` magics (`~1.5–1.6 ms`), and worker panic declaration survival with clean stack traces.
- `test_phase5_polish.py` verifies `complete_request` (struct fields/methods, UTF-8 codepoint cursor, `rt.*`, `std.*`, `@builtins`, `%%` magics), `inspect_request` (structs, fields, `rt.*`, unknown symbols), rich MIME helpers (HTML, Markdown, SVG, native JSON object, LaTeX, pure-Zig 16×16 PNG via `rt.displayPng`), `%%time` + `%%release fast` benchmark vs Debug, `%flags` / `%flags --reset`, `%%fmt` / `%fmt` via `zig fmt --stdin`, and interactive `stdin` (`input_request`/`input_reply` + `allow_stdin=False`).
- `test_phase7_ship.py` verifies `.zig-version` pinning, `--check-zig`/`--doctor`, refusal of incompatible Zig versions (`0.16.0`, `0.18.0`) on both `--check-zig` and kernel launch, `--allow-unknown-zig`/`ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` opt-out, an 8-case golden error-line mapping matrix (standalone, wrapped single/multi-line, current-cell `prelude.zig` → `cell.zig` remapping, `%%time`, `%%release safe`, and stacked magics), and panic + external `SIGKILL` + live `KeyboardInterrupt` recovery.
- `bench_ci.py --strict` measures startup, warmup, 5 warm Debug edits, cached re-run, AST completion, hover inspection, `%vars`, Debug vs `%%release fast` speedup, and post-release Debug edit latency against strict CI budgets.

### Step 4: Register `"Zig"` Kernel & Run Conformance / JupyterLab

Install `kernel.json` to your platform's user Jupyter kernelspec directory (`$JUPYTER_DATA_DIR/kernels`, Linux `$XDG_DATA_HOME/jupyter/kernels` or `~/.local/share/jupyter/kernels`, macOS `~/Library/Jupyter/kernels`, Windows `%APPDATA%\jupyter\kernels`):

```bash
./zigkernel/zig-out/bin/zigkernel --install
```

*(To test writing into a custom directory without touching your home folder: `./zigkernel/zig-out/bin/zigkernel --install --dir /tmp/test-kernels`.)*

Run the official upstream `jupyter_kernel_test` conformance suite (`msgspec_v5` wire validation):
```bash
uv run --with jupyter-kernel-test --with jupyter-client python zigkernel/tests/test_jupyter_conformance.py
```

Then launch JupyterLab:

```bash
uv run --with jupyterlab jupyter lab
```
Select the **"Zig"** kernel (not the legacy `"ZigLab (Zig 0.16)"` kernel):
- **Cross-cell declarations & variables**: `struct`, `enum`, `union`, `fn`, comptime `const`, top-level `var`, and runtime `const` automatically persist across cells; redefining a type marks dependent variables stale with `StaleVariableError` until re-initialized.
- **Expression echoing & rich display**: End a cell with a bare expression for `Out[N]`, or call `rt.displayHtml` / `rt.displayHtmlFmt` / `rt.displayMarkdown` / `rt.displaySvg` / `rt.displayJson` / `rt.displayLatex` / `rt.displayPng(raw_png_bytes)`.
- **Tab completion & Shift+Tab hover**: Instant in-process completions & docs for your structs/fields/methods, live variables, `rt.*`, `std.*`, `@builtins`, and magics.
- **Magics & interactive input**: `%vars`, `%reset`, `%time`, `%%time`, `%%release [fast|safe|small]`, `%flags [--reset | -Doptimize=... | -freference-trace[=N] | -Dcpu=...]`, `%fmt`, `%%fmt`, and `rt.input(&buf, "Prompt: ")`.
- **Standalone programs**: Cells with `pub fn main` (including `pub fn main(init: std.process.Init) !void`) still run verbatim.

### Step 5: CI & Prebuilt Release Binaries

- **CI (`.github/workflows/ci.yml`):** Automatically downloads the Zig version pinned in `zigkernel/.zig-version`, builds Debug & `ReleaseSafe`, runs `zig build test`, all Phase 1–5 & Phase 7 suites, `bench_ci.py --strict`, upstream `jupyter_kernel_test`, and cross-compiles all 4 additional targets (`aarch64-linux-gnu`, `aarch64-macos`, `x86_64-macos`, `x86_64-windows-gnu`).
- **Releases (`.github/workflows/release.yml`):** Pushing a `v*` tag (e.g. `v1.0.0`) builds `ReleaseSafe` archives for `linux-x86_64`, `linux-aarch64`, `macos-aarch64`, `macos-x86_64`, and `windows-x86_64` alongside `SHA256SUMS.txt`. Each release requires **Zig `0.17.x`** installed locally.

---

## 3. Run & Test Phase 0 (Benchmarks & Hot-Reload Prototype)

### Step 1: Test Zig `0.17.1` `std` Primitives (`std_practice`)

```bash
zig run experiments/phase0/std_practice/main.zig -- zig
```

*(Pass `/home/xagi/.local/bin/zig` instead of `zig` if `~/.local/bin` is not in `PATH`; omitting the argument after `--` skips check `[1b]`.)*

### Step 2: Test the Optimized Hot-Reload `.so` Loop (`hot_reload`)

```bash
zig run experiments/phase0/hot_reload/host.zig -- zig experiments/phase0/hot_reload/session
```

Runs BSP watch rebuilds + Linux sparse-aware `.so` copy (`~3–4 ms` for `5.1/13.0 MiB`) + `std.DynLib` load/execute/error/recovery (`~26.5–37.4 ms` total post-edit) and cleans up `/dev/shm/ziglab-phase0-hotreload/session_gen_*.so` automatically on exit (pass `--keep-shm` to retain copied `.so` files).

### Step 3: Minimal Builds & Full Benchmarks

```bash
zig run experiments/phase0/hello.zig
(cd experiments/phase0/incr_proj && zig build -fincremental)
python3 experiments/phase0/bench.py
python3 experiments/phase0/watch_diag.py
```

*(Both benchmark scripts auto-detect `ZIG` from `$ZIG`, `PATH`, or `/home/xagi/.local/bin/zig`. Recorded metrics are in [experiments/phase0/RESULTS.md](../experiments/phase0/RESULTS.md).)*

---

## 4. Run & Test the Legacy Python Prototype (`v0.7.0`, Zig `0.16.0`)

The legacy package in `src/zig_jupyter_kernel/` uses `pyproject.toml` (`ziglang==0.16.0`, `ipykernel`, `jupyterlab`):

```bash
uv sync                      # or: uv sync --python python3
uv run python -m unittest discover -s tests -v
uv run ziglab install
uv run ziglab doctor
uv run ziglab lab
```

> **Note:** `ziglab doctor` expects bundled `ziglang==0.16.0` and registers `"ZigLab (Zig 0.16)"`, whereas `zigkernel` registers `"Zig"` and targets Zig `0.17.1`.

---

## 5. Quick Troubleshooting

- **`zig: command not found` or `uv: command not found`:** Export `PATH="$HOME/.local/bin:$PATH"`.
- **`ModuleNotFoundError: No module named 'ipykernel'`:** Sync the legacy Python env via `uv sync` and invoke tests via `uv run python -m unittest discover -s tests -v`.
- **Stale `.so` on `tmpfs` (`/dev/shm` or `/tmp`) under `zig build`:** See Section 3.2 of [experiments/phase0/RESULTS.md](../experiments/phase0/RESULTS.md) — bypass `zig-out/` and read the `(local_cache)` `.so` directly from BSP `bsp_step_completed.generated_files`.
