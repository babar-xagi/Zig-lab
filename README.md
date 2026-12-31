# ⚡ Zig-Lab (`zigkernel`) — Native Stateful Hot-Reload Jupyter Kernel for Zig

[![Version](https://img.shields.io/badge/zigkernel-v1.0.0-f7a41d?style=flat-square&logo=zig&logoColor=white)](zigkernel/build.zig.zon)
[![Zig](https://img.shields.io/badge/Zig-0.17.x%20(pinned%200.17.1)-f7a41d?style=flat-square&logo=zig&logoColor=white)](zigkernel/.zig-version)
[![Jupyter Protocol](https://img.shields.io/badge/Jupyter%20Protocol-v5.5%20(Pure--Zig%20ZMTP)-F37626?style=flat-square&logo=jupyter&logoColor=white)](zigkernel/src/zmq.zig)
[![Platforms](https://img.shields.io/badge/Platforms-Linux%20%7C%20WSL2%20%7C%20macOS%20%7C%20Windows-2ea44f?style=flat-square)](.github/workflows/release.yml)

Write Zig in a Jupyter notebook. Define a function in one cell, change its inputs in the next, and turn the results into a chart. On Linux and WSL2, the kernel keeps variables alive between cells and recompiles edits without a filesystem watcher.

| What would you like to do? | Start here |
| --- | --- |
| 📘 Install Zig and run your first notebook | [User guide](doc/user.md) |
| 🇵🇰 Roman Urdu mein seekhna hai | [Pehla notebook](doc/roman-urdu.md) |
| 📓 Run the examples in JupyterLab | [12 tested notebooks](notebooks/README.md) · [First notebook](notebooks/01-hello.ipynb) |
| 🍳 Learn by building something | [Cookbook](doc/cookbook.md) · [Budget tracker](doc/cookbook.md#budget) |
| 🔎 Look up commands or diagnose errors | [CLI and runtime reference](doc/cli-and-reference.md) |
| 🛠️ Explore the implementation | [Architecture](doc/architecture.md) · [Roadmap](roadmap.md) |

> [!IMPORTANT]
> Use **Linux or WSL2** for the stateful recipes. Native Windows and macOS default to stateless execution. Only run notebooks you trust. Cells execute native code with your account's permissions.

## 🚀 From a fresh checkout to JupyterLab

Install [Git](https://git-scm.com/downloads) and [uv](https://docs.astral.sh/uv/getting-started/installation/). Run these commands in a Linux or WSL2 terminal. If you already have the project, start inside its root and skip the first two lines.

```bash
git clone https://github.com/babar-xagi/Zig-lab.git
cd Zig-lab
uv sync --frozen
. .venv/bin/activate
export PATH="$(python -c 'import ziglang; print(ziglang.__path__[0])'):$PATH"
(cd zigkernel && zig build && zig-out/bin/zigkernel --check-zig && zig-out/bin/zigkernel --install)
python -m jupyterlab
```

Select **Zig** in the launcher. Paste each block into a separate code cell and press **Shift + Enter**.

```zig
var score: i32 = 40;
```

```zig
score += 2;
score
```

You should see **42**. Run just the second cell again to get **44**. The compiler can reuse the same code, but the worker still runs it each time.

The project pins Python 3.15.2 for JupyterLab and Zig 0.17.1 for compiling cells. The native kernel also works with an existing Jupyter installation. See the [setup options](doc/user.md#install) for that route and for reopening your notebook.

## 👨‍🍳 Interactive Notebook Preview

```zig
// Cell 1: Define a struct + method and create a persistent live variable
const Vec2 = struct {
    x: f64,
    y: f64,
    pub fn norm(self: Vec2) f64 { return @sqrt(self.x * self.x + self.y * self.y); }
};
var v = Vec2{ .x = 3.0, .y = 4.0 };
v.norm()
// Out[1]: 5
```

```zig
// Cell 2: Mutate state across cells & display formatted HTML
v.x += 2.0;
rt.displayHtmlFmt("<h3>⚡ norm({d:.0}, {d:.0}) = <code>{d:.2}</code></h3>", .{ v.x, v.y, v.norm() });
```

```zig
%%time
%%release fast
var acc: u64 = 0;
var i: u64 = 1;
while (i <= 25_000_000) : (i += 1) acc +%= (i *% 2654435761) ^ (i >> 3);
std.mem.doNotOptimizeAway(&acc);
acc
```

➡️ **Explore 12 chapters of ready-to-run recipes (including pure-Zig PNG rendering, SVG charts, JSON trees, LaTeX, struct redefinition recovery, and `stdin`) in the [👨‍🍳 ZigKernel Cookbook](doc/cookbook.md).**

---

## 📊 Performance Benchmarks (`v1.0.0`)

These historical measurements vary by machine and workload. Measured end-to-end over the live Jupyter ZMTP wire via [`zigkernel/tests/bench_ci.py --strict`](zigkernel/tests/bench_ci.py) on Linux x86_64 (WSL2) with Zig `0.17.1`:

| Operation | Measured (`v1.0.0`) | Strict CI Budget |
| :--- | ---: | ---: |
| **Cold startup (`kernel_info_reply`)** | **66.61 ms** | < 1000 ms |
| **First-cell warmup (daemon + `std`)** | **1816.11 ms** | < 15000 ms |
| **Warm Debug live edit (median of 5)** | **45.26 ms** *(max 46.78 ms)* | < 300 ms |
| **Cached identical cell re-run** | **2.15 ms** | < 30 ms |
| **AST Tab completion (`complete_request`)** | **1.25 ms** | < 25 ms |
| **Hover inspection (`inspect_request`)** | **1.27 ms** | < 25 ms |
| **`%vars` inspection** | **1.79 ms** | < 25 ms |
| **25M-iter compute loop (Debug → `%%release fast`)** | **95.92 ms → 8.56 ms (11.2× faster)** | Release < Debug |
| **Post-`%%release` Debug live edit** | **34.73 ms** | < 300 ms |

*(Full Phase 0 → `v1.0.0` comparison & deep optimization notes: [🏗️ Architecture & Benchmarks](doc/architecture.md).)*

---

## 🏗️ Architecture at a Glance

```text
JupyterLab / jupyter_client
  │  Pure-Zig ZMTP 3.1/3.0 + HMAC-SHA256 (5 TCP sockets, zero libzmq)
  ▼
zigkernel (Supervisor Binary)
  │  std.zig.Ast session engine · line remapper · in-process completion/hover
  ├─► Compiler Daemon  (zig build-lib -fincremental --listen=- on /dev/shm)
  │     └─► Sparse-copies (local_cache) .so -> loaded/session_gen_<N>.so
  │         + Isolated release/ build-lib for %%release [fast|safe|small]
  └─► zigkernel --worker (Isolated Subprocess)
        └─► std.DynLib load (never dlclose) · live SlotStore · 28-byte stream fences
            Panics / interrupts / SIGKILL respawn cleanly in ~20 ms
```

---

## ✅ Testing, Conformance & CI

Run the complete local verification matrix from the repository root:

```bash
# 1. Leak-checked Zig unit & live 5-socket integration tests (31/31)
zig build test --summary all --build-file zigkernel/build.zig

# 2. Zero-dependency Python protocol, execution, hot-reload, session, polish & ship suites
python3 -W error zigkernel/tests/test_phase1_protocol.py
python3 -W error zigkernel/tests/test_phase2_execution.py
python3 -W error zigkernel/tests/test_phase3_hotreload.py
python3 -W error zigkernel/tests/test_phase4_session.py
python3 -W error zigkernel/tests/test_phase5_polish.py
python3 -W error zigkernel/tests/test_phase7_ship.py

# 3. Strict CI performance benchmark gate
python3 -W error zigkernel/tests/bench_ci.py --strict

# 4. Official upstream jupyter_kernel_test conformance (msgspec_v5)
./zigkernel/zig-out/bin/zigkernel --install
uv run --with jupyter-kernel-test --with jupyter-client \
  python zigkernel/tests/test_jupyter_conformance.py
```

Every push and PR is validated by [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (all suites above + 4-target cross-compile check), and pushing a `v*` tag triggers [`.github/workflows/release.yml`](.github/workflows/release.yml) to publish 5-platform `ReleaseSafe` archives with `SHA256SUMS.txt`.

---

## 📂 Repository Layout

```text
Zig-lab/
├── zigkernel/                # ⚡ Native v1.0.0 Zig Jupyter kernel (Zig 0.17.1)
│   ├── .zig-version          # Pinned Zig toolchain version (0.17.1)
│   ├── build.zig             # Build & leak-checked test runner
│   ├── src/                  # Pure-Zig ZMTP, protocol, compiler daemon, worker, AST session, intellisense
│   └── tests/                # Phase 1-5 & 7 test suites, bench_ci.py, jupyter_kernel_test conformance
├── notebooks/                # Executable cookbook chapters with saved outputs
├── doc/                      # 📚 Complete user documentation & cookbook
│   ├── user.md               # Installation, setup, JupyterLab workflow & testing handbook
│   ├── roman-urdu.md         # First notebook in Roman Urdu
│   ├── cookbook.md           # 12-chapter interactive Zig notebook cookbook
│   ├── cli-and-reference.md  # CLI flags, env vars, magics, rt.* API & troubleshooting reference
│   └── architecture.md       # System design, optimizations & Phase 0 -> v1.0.0 benchmarks
├── .github/workflows/        # CI (ci.yml) & 5-platform ReleaseSafe distribution (release.yml)
├── experiments/phase0/       # Phase 0 compiler benchmarks & hot-reload prototype
├── roadmap.md                # Full Phase 0-7 engineering roadmap & milestone log
└── src/zig_jupyter_kernel/   # 🐍 Legacy Python prototype (v0.7.0, Zig 0.17.1)
```

---

## 📚 Documentation Index

| Document | Best For |
| :--- | :--- |
| [📘 User Guide (`doc/user.md`)](doc/user.md) | Installing `zigkernel`, verifying Zig `0.17.x`, launching JupyterLab, and running all test suites |
| [👨‍🍳 Cookbook (`doc/cookbook.md`)](doc/cookbook.md) | Copy-paste notebook recipes: session state, rich MIME, pure-Zig PNGs, `%%release`, `stdin`, and mini-project |
| [📖 CLI & API Reference (`doc/cli-and-reference.md`)](doc/cli-and-reference.md) | Every CLI flag, env var, magic, `rt.*` signature, error name, and troubleshooting fix |
| [🏗️ Architecture & Benchmarks (`doc/architecture.md`)](doc/architecture.md) | Deep dive into pure-Zig ZMTP, compiler daemon, sparse `.so` copy, worker fences, and benchmark tables |
| [🗺️ Roadmap (`roadmap.md`)](roadmap.md) | Full Phase 0–7 engineering checklist and Stretch Goals |
| [🔬 Phase 0 Results (`experiments/phase0/RESULTS.md`)](experiments/phase0/RESULTS.md) | Original Zig `0.17.1` compiler & `tmpfs` benchmark investigation |
