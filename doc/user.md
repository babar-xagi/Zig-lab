# Zig-Lab User Guide: How to Run and Test

> **Current Project Status**
> - **Phase 0 (Complete & Optimized):** Zig `0.17.1` benchmarks, `std` primitives, and sparse-copy `.so` hot-reload prototype (`26.5–37.4 ms` post-edit end-to-end).
> - **Phase 1 (Complete):** Pure-Zig ZMTP 3.1/3.0 transport (zero `libzmq` C dependency), Jupyter Messaging Protocol `v5.5`, HMAC-SHA256 signing, `--install` CLI, and `busy`/`idle`/`interrupt`/`shutdown` handling.
> - **Phase 2 (`zigkernel/` v0.2.0 — Complete & Verified):** Real stateless Zig `0.17.1` compilation and execution (`wrapper.zig` + `executor.zig`) with AST wrapping, `is_complete_request` via `std.zig.Ast`, live concurrent `stdout`/`stderr` streaming, exact compile/runtime error line remapping, panic survival, and immediate child termination on `interrupt_request` (`~2.9 ms` stop latency).
> - **Legacy Python Prototype (`v0.7.0`):** Still available under `src/zig_jupyter_kernel/` (targets bundled `ziglang==0.16.0` as `"ZigLab (Zig 0.16)"`).

---

## 1. Prerequisites

Ensure `~/.local/bin` is on your `PATH`:

```bash
export PATH="$HOME/.local/bin:$PATH"
zig version      # 0.17.1
uv --version     # 0.13.10
python3 --version # 3.14.4
```

All commands below assume you start in the repository root (`/home/xagi/projects/Zig-lab`).

---

## 2. Build, Install & Test `zigkernel` (Phase 2 — Native Zig Kernel)

### Step 1: Build the Native Binary

```bash
cd zigkernel
zig build --summary all
```

Produces `zigkernel/zig-out/bin/zigkernel` (v0.2.0, zero external C libraries required).

Check CLI version & help:
```bash
./zig-out/bin/zigkernel --version
./zig-out/bin/zigkernel --help
```

*(Optionally pass `--zig /path/to/zig` or set `ZIG=/path/to/zig` to override Zig compiler discovery; by default `zigkernel` checks `--zig`, `$ZIG`, `PATH`, and `$HOME/.local/bin/zig`.)*

### Step 2: Run the Zig Unit & Multi-Socket Integration Tests

```bash
cd zigkernel
zig build test --summary all
```

Runs `17/17` tests (ZMTP 3.1/3.0 framing, `REP`/`PUB`/`ROUTER`, HMAC-SHA256, UUIDv4, ISO-8601, `--install`, AST cell wrapping, `std.zig.Ast` completeness classification, compile diagnostic line remapping, and a live 5-socket Phase 2 kernel test covering wrapped execution, wrapped error line mapping, live infinite-loop interrupt, and clean shutdown) under `std.testing.allocator` leak checking.

### Step 3: Run the Independent Python Verification Suites (Zero External Deps)

From the repository root, test the compiled `zigkernel` binary using Python's standard library (`socket`, `hmac`, `json`, `unittest`):

```bash
python3 -W error zigkernel/tests/test_phase1_protocol.py
python3 -W error zigkernel/tests/test_phase2_execution.py
```

- `test_phase1_protocol.py` verifies CLI `--version` & `--install`, heartbeat echo, `kernel_info_request` (protocol `5.5`, `.zig`), real `execute_request` streaming + `busy`/`execute_input`/`stream`/`idle`, `silent=true`, >255-byte ZMTP `LONG` frames, tampered HMAC rejection, `is_complete_request`, `interrupt_request`, and clean `shutdown_request` process exit (`rc == 0`).
- `test_phase2_execution.py` runs all 9 Phase 2 test cells verbatim (stderr, Zig 0.16/0.17 `std.Io.File.stdout().writer`, structs/enums/error unions, line-4 compile error mapping, returned `ZigError`, `Panic` + kernel survival, live infinite-loop `KeyboardInterrupt` + kernel survival, `200_000` → `300_000` prime benchmark, and `comptime fib`), plus wrapped body-only cells, wrapped line-2 error remapping, and declaration-only cells.

### Step 4: Register `"Zig"` Kernel & Run in JupyterLab

Install `kernel.json` to your user Jupyter kernelspec directory (`$XDG_DATA_HOME/jupyter/kernels/zig/kernel.json` or `~/.local/share/jupyter/kernels/zig/kernel.json`):

```bash
./zigkernel/zig-out/bin/zigkernel --install
```

*(To test writing into a custom directory without touching your home folder: `./zigkernel/zig-out/bin/zigkernel --install --dir /tmp/test-kernels`.)*

Then launch JupyterLab:

```bash
uv run --with jupyterlab jupyter lab
```
Select the **"Zig"** kernel (not the legacy `"ZigLab (Zig 0.16)"` kernel) — Phase 2 compiles and runs standalone `pub fn main` cells as well as wrapped body-only Zig snippets using Zig `0.17.1`, streams `stdout`/`stderr` live, maps error line numbers cleanly, survives panics, and stops infinite loops when you click Interrupt (■). *(Note: cross-cell variable/declaration persistence arrives in Phases 3–4.)*

Run the `jupyter_kernel_test` conformance suite (once `jupyter-kernel-test` is available via `uv`):
```bash
uv run --with jupyter-kernel-test --with jupyter-client python zigkernel/tests/test_jupyter_conformance.py
```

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
