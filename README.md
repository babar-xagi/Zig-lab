# ⚡ Zig-Lab (`zigkernel`) — Native Stateful Hot-Reload Jupyter Kernel for Zig

[![Version](https://img.shields.io/badge/zigkernel-v1.0.0-f7a41d?style=flat-square&logo=zig&logoColor=white)](zigkernel/build.zig.zon)
[![Zig](https://img.shields.io/badge/Zig-0.17.x%20(pinned%200.17.1)-f7a41d?style=flat-square&logo=zig&logoColor=white)](zigkernel/.zig-version)
[![Jupyter Protocol](https://img.shields.io/badge/Jupyter%20Protocol-v5.5%20(Pure--Zig%20ZMTP)-F37626?style=flat-square&logo=jupyter&logoColor=white)](zigkernel/src/zmq.zig)
[![Platforms](https://img.shields.io/badge/Platforms-Linux%20%7C%20WSL2%20%7C%20macOS%20%7C%20Windows-2ea44f?style=flat-square)](.github/workflows/release.yml)

**`zigkernel` is a native, pure-Zig Jupyter kernel with ~45 ms incremental hot-reload, automatic cross-cell session state, rich MIME rendering, sub-2 ms AST completion, `%%release` compute bursts, and zero `libzmq` or Python runtime dependencies.**

📚 **Documentation:** [📘 User Guide](doc/user.md) · [👨‍🍳 Cookbook (11 Chapters)](doc/cookbook.md) · [📖 CLI & API Reference](doc/cli-and-reference.md) · [🏗️ Architecture & Benchmarks](doc/architecture.md) · [🗺️ Roadmap](roadmap.md)

---

## ✨ Key Features

- ⚡ **Sub-50 ms Hot-Reload Loop:** Long-lived incremental compiler daemon (`zig build-lib -fincremental --listen=-`) on tmpfs (`/dev/shm`) + Linux sparse-aware `.so` copying + **~2.1 ms** zero-copy cached re-runs.
- 🧱 **Truly Pure-Zig Transport (Zero `libzmq`):** Built-in ZMTP 3.1/3.0 (`ROUTER`, `PUB`, `REP`) + constant-time HMAC-SHA256 Jupyter Messaging Protocol `v5.5` compiled into a single native executable.
- 🧠 **Automatic Cross-Cell Session State:** `struct`, `enum`, `union`, `fn`, and comptime `const` persist across cells in `prelude.zig`; top-level `var` and runtime `const` persist in an isolated worker `SlotStore`, with trailing expression echoing (`Out[N]`).
- 🛡️ **Memory-Safe Type Redefinition & Crash Isolation:** Redefining a struct transitively invalidates dependent variables (`StaleVariableError`, even for same-size structs) before compilation; runtime panics and `KeyboardInterrupt` kill only the isolated worker — `zigkernel` and your declarations survive.
- 🎨 **Rich Jupyter MIME Output:** `rt.displayHtml` / `displayHtmlFmt`, `rt.displayMarkdown`, `rt.displaySvg`, native collapsible `rt.displayJson`, `rt.displayLatex`, and `rt.displayPng` (automatic base64 encoding for pure-Zig PNGs).
- 🔍 **Sub-2 ms In-Process IDE Support:** `std.zig.Ast`-powered `Tab` completion (`v.`, `Vec2.`, `rt.`, `std.*`, `@builtins`, `%`/`%%` magics) and `Shift+Tab` hover documentation with UTF-8 cursor support.
- 🚀 **Power Magics & Interactive `stdin`:** `%vars`, `%reset`, `%time`, `%%time`, `%%release [fast|safe|small]` (**up to 11× faster** without disturbing the warm Debug daemon), `%flags`, `%fmt`/`%%fmt`, plus `rt.input` / `rt.inputPassword`.
- 🔒 **Pinned Toolchain Guard:** Embeds [`zigkernel/.zig-version`](zigkernel/.zig-version) (`0.17.1`), verifies `0.17.x` compatibility via `--check-zig` / `--doctor`, and refuses incompatible Zig versions cleanly at startup.

---

## 🚀 Quick Start

> **Requirement:** Needs **Zig `0.17.x`** (pinned in [`zigkernel/.zig-version`](zigkernel/.zig-version): `0.17.1`).

### Option 1: Prebuilt Release Binary

Download a `v1.0.0` archive from GitHub Releases (`linux-x86_64`, `linux-aarch64`, `macos-aarch64`, `macos-x86_64`, or `windows-x86_64`), extract, and register:

```bash
tar -xzf zigkernel-v1.0.0-linux-x86_64.tar.gz
cd zigkernel-v1.0.0-linux-x86_64
./zigkernel --check-zig
./zigkernel --install
```

### Option 2: Build from Source

```bash
git clone https://github.com/babar-xagi/Zig-lab.git
cd Zig-lab/zigkernel

zig build --summary all                 # or: zig build -Doptimize=safe
./zig-out/bin/zigkernel --check-zig     # verify Zig 0.17.x toolchain
./zig-out/bin/zigkernel --install       # register "Zig" kernel in Jupyter
```

### Linux development with uv

From the repository root, use the pinned Python 3.15.2 and Zig 0.17.1 together. The Linux kernel drives the incremental compiler directly, so stateful cells also work when the host disables filesystem notifications.

```bash
uv sync --frozen
. .venv/bin/activate
export PATH="$(python -c 'import ziglang; print(ziglang.__path__[0])'):$PATH"
(cd zigkernel && zig build && zig build test && zig-out/bin/zigkernel --install)
python -m unittest discover -s tests
python zigkernel/tests/test_jupyter_conformance.py
```

Keep this shell active when launching JupyterLab. On slower machines, set `ZIGKERNEL_TEST_TIMEOUT=240` for the Phase 5 suite and CI benchmark to allow cold release builds to finish. This changes the shell socket timeout only. The latency budgets are unchanged.

### Launch JupyterLab

```bash
uv run --with jupyterlab jupyter lab
```

Select the **"Zig"** kernel in the launcher and start running cells!

---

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
// Cell 2: Mutate state across cells & display formatted HTML (~45 ms edit!)
v.x += 2.0;
rt.displayHtmlFmt("<h3>⚡ norm({d:.0}, {d:.0}) = <code>{d:.2}</code></h3>", .{ v.x, v.y, v.norm() });
```

```zig
// Cell 3: Heavy compute in ReleaseFast (~11x faster!) while keeping Debug edits warm
%%time
%%release fast
var acc: u64 = 0;
var i: u64 = 1;
while (i <= 25_000_000) : (i += 1) acc +%= (i *% 2654435761) ^ (i >> 3);
std.mem.doNotOptimizeAway(&acc);
acc
```

➡️ **Explore 11 chapters of ready-to-run recipes (including pure-Zig PNG rendering, SVG charts, JSON trees, LaTeX, struct redefinition recovery, and `stdin`) in the [👨‍🍳 ZigKernel Cookbook](doc/cookbook.md).**

---

## 📊 Performance Benchmarks (`v1.0.0`)

Measured end-to-end over the live Jupyter ZMTP wire via [`zigkernel/tests/bench_ci.py --strict`](zigkernel/tests/bench_ci.py) on Linux x86_64 (WSL2) with Zig `0.17.1`:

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
├── doc/                      # 📚 Complete user documentation & cookbook
│   ├── user.md               # Installation, setup, JupyterLab workflow & testing handbook
│   ├── cookbook.md           # 11-chapter interactive Zig notebook cookbook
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
