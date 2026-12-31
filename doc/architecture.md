# 🏗️ ZigKernel Architecture, Internals & Benchmarks

> **How `zigkernel v1.0.0` achieves ~45 ms edit-to-result interactive Zig notebooks with zero `libzmq` or Python runtime dependencies.**

📚 **Docs Navigation:** [🏠 README](../README.md) · [📘 User Guide](user.md) · [👨‍🍳 Cookbook](cookbook.md) · [📖 CLI & API Reference](cli-and-reference.md) · [🏗️ Architecture & Benchmarks](architecture.md)

---

## 1. 🧭 High-Level System Architecture

`zigkernel` separates **protocol supervision**, **incremental compilation**, and **user code execution** into three cooperating OS processes (all launched from a single native Zig binary):

```text
┌─────────────────────────────────────────────────────────────────────────┐
│                    JupyterLab / jupyter_client                          │
│        5 TCP Sockets · Pure-Zig ZMTP 3.1/3.0 · HMAC-SHA256 v5.5         │
│   [shell ROUTER] [control ROUTER] [stdin ROUTER] [iopub PUB] [hb REP]   │
└───────────────────────────────────┬─────────────────────────────────────┘
                                    │
                                    ▼
┌─────────────────────────────────────────────────────────────────────────┐
│                      zigkernel (Supervisor Binary)                      │
│  • zmq.zig          Pure-Zig ZMTP 3.1/3.0 framing (zero libzmq C dep)   │
│  • protocol.zig     Jupyter Messaging Spec v5.5 JSON + HMAC-SHA256      │
│  • session.zig      In-process std.zig.Ast classifier, prelude & slots  │
│  • wrapper.zig      AST completeness + cell.zig/prelude.zig line maps   │
│  • intellisense.zig Sub-2 ms AST Tab completion & Shift+Tab hover docs  │
└──────────────────┬───────────────────────────────────┬──────────────────┘
                   │ stdio IPC (--listen=-)            │ authenticated loopback TCP
                   │ + atomic file renames on tmpfs    │ + stdout/stderr pipes
                   ▼                                   ▼
┌──────────────────────────────────────┐ ┌──────────────────────────────────────┐
│  Compiler Daemon (child process)     │ │  zigkernel --worker (child process)  │
│  zig build-lib -fincremental         │ │  • Loads unique session_gen_<N>.so   │
│    --listen=-                        │ │    via std.DynLib (never dlclose!)   │
│  • Pre-warms in background at boot   │ │  • Holds live SlotStore across cells │
│  • Rebuilds ONLY cell.zig/prelude    │ │  • Streams stdout/stderr/MIME/stdin  │
│  • Isolated release/ dir for         │ │  • 28-byte fence tokens guarantee    │
│    %%release [fast|safe|small]       │ │    deterministic stream ordering     │
│  • Sparse-copies (local_cache) .so   │ │  • Crashes/panics/SIGKILL never kill │
│    to loaded/session_gen_<N>.so      │ │    zigkernel — respawns in ~20 ms    │
└──────────────────────────────────────┘ └──────────────────────────────────────┘
```

---

## 2. 📦 Source Module Map (`zigkernel/src/`)

| Module | Responsibility |
| :--- | :--- |
| [`main.zig`](../zigkernel/src/main.zig) | CLI entrypoint (`--install`, `--check-zig`/`--doctor`, `--allow-unknown-zig`, `--no-hotreload`, `--zig`, `--worker`), startup Zig `0.17.x` version guard. |
| [`zmq.zig`](../zigkernel/src/zmq.zig) | Pure-Zig ZMTP 3.1/3.0 transport (`NULL` security, `READY`, `PING`/`PONG`, `SUBSCRIBE`/`CANCEL`, short & 64-bit `LONG` frames, `ROUTER`/`PUB`/`REP` + test clients, `TCP_NODELAY`, stack-buffered multipart batching). |
| [`protocol.zig`](../zigkernel/src/protocol.zig) | Jupyter Messaging Protocol `v5.5` wire framing (`<IDS|MSG>`), constant-time HMAC-SHA256 signing/verification, UUIDv4 (`io.randomSecure`), UTC ISO-8601 timestamps, JSON schemas including native `application/json` display bundles. |
| [`kernel.zig`](../zigkernel/src/kernel.zig) | Multi-threaded 5-socket event server (`shell`, `control`, `stdin`, `iopub`, `hb`), execution counter, `busy`/`idle` lifecycle, live `interrupt_request` & `stdin` coordination, clean `shutdown_request` teardown. |
| [`executor.zig`](../zigkernel/src/executor.zig) | Top-level cell orchestration: invokes `SessionState`, routes Debug vs `%%release` builds to `CompilerDaemon`, executes `.so` in `WorkerSupervisor`, handles `%fmt`/`%%fmt`, and provides `--no-hotreload` Phase 2 stateless fallback. |
| [`compiler.zig`](../zigkernel/src/compiler.zig) | **Single compiler-facing module:** pinned `.zig-version` embed & `0.17.x` version check, `resolveZigExecutable`, long-lived compiler daemon (`std.zig.Client` / `--listen=-`), Linux sparse `.so` copying, `%flags` reconfiguration, and isolated `%%release` `zig build-lib` builds. |
| [`session.zig`](../zigkernel/src/session.zig) | In-process `std.zig.Ast` & `std.zig.Tokenizer` engine: classifies magics/declarations/statements/mixed cells, renders `prelude.zig` + `PreludeLineSpan` origins, tracks transitive stale variables, wraps trailing expressions in `rt.show(...)`, and commits/rolls back transactions. |
| [`wrapper.zig`](../zigkernel/src/wrapper.zig) | Standalone/wrapped cell framing (`header_lines = 2`), AST-based `is_complete_request`, and exact `cell.zig:<line>:<col>:` + current-cell `prelude.zig` diagnostic remapping (with `-4` column adjustment for auto-prepended `pub `). |
| [`worker.zig`](../zigkernel/src/worker.zig) | Isolated `--worker` process & `WorkerSupervisor`: authenticated loopback TCP control frames, `SlotStore`, `std.DynLib` loading (never `dlclose`), 28-byte stdout/stderr fence scanning, Linux `pidfd_send_signal` interrupts, and auto-respawn. |
| [`kernel_rt.zig`](../zigkernel/src/kernel_rt.zig) | Shared C-ABI v3 `Host` callback table & cell helper library (`rt.print`, `rt.display*`, `rt.show`, `rt.input*`, `rt.slot*`, `rt.typeHash`), imported directly by `--worker` and embedded via `@embedFile` into every session workspace. |
| [`intellisense.zig`](../zigkernel/src/intellisense.zig) | Sub-2 ms in-process AST completion (`complete_request`) and hover docs (`inspect_request`) with UTF-8 ↔ Unicode codepoint cursor conversion. |
| [`install.zig`](../zigkernel/src/install.zig) | Cross-platform atomic `kernel.json` installer (`JUPYTER_DATA_DIR`, Linux XDG, macOS `~/Library/Jupyter`, Windows `%APPDATA%\jupyter`). |

---

## 3. ⚡ Deep Engineering Optimizations Behind the Speed

### 3.1 Persistent incremental compiler

Each Linux kernel session starts one `zig build-lib -dynamic -fincremental --listen=-` process in the background. After writing the cell and any changed declarations, the kernel sends one `update` message over stdin. The compiler retains its incremental state between requests. This works in containers that deny `fanotify_init` and avoids waiting for filesystem notifications.

### 3.2 Loading the current artifact

The compiler reports an `emit_digest` identifying `.zig-cache/o/<digest>/libsession.so`. An empty `error_bundle` completes a successful update. The kernel copies the library to a unique generation before loading it. On compilation failure it remaps diagnostics to the notebook cell and keeps the previous session declarations.

### 3.3 Sparse-Aware `.so` Copy (`SEEK_DATA` / `SEEK_HOLE` + `copy_file_range`)
Incremental Zig ELF shared libraries on Linux are heavily sparse (**~13.0 MiB** apparent size, only **~5.1 MiB** allocated data blocks). Copying with Linux `lseek(SEEK_DATA / SEEK_HOLE)` + `copy_file_range` cuts `.so` generation copy time by **~8×** (from ~27 ms down to **~3 ms**).

### 3.4 Zero-Copy / Zero-`dlopen` Cache Hit Path
When a cell's SHA-256 `(prelude_source, cell_source)` matches the previous successful build, `compiler.zig` skips compilation AND skips copying, and `worker.zig` reuses the already-resolved `zk_run` function pointer directly — cutting identical re-runs to **~2.1 ms** end-to-end over the live Jupyter wire!

### 3.5 Deterministic Stream Ordering via Per-Cell Fence Tokens
User cells write directly to OS `stdout`/`stderr` pipes (via `std.debug.print` or `std.Io.File.stdout()`) AND via C-ABI control frames (`rt.print`, `rt.display*`). After every `zk_run` call returns, the worker flushes stdio and writes a random 28-byte per-cell fence token (`\x00\x1fZKFENCE!<16-hex>\x1f\x00`) to both `stdout` and `stderr`. The supervisor drains pipe readers until both fences arrive before sending `execute_reply`, eliminating race conditions where late output leaks into the next cell.

### 3.6 Isolated `%%release` Without Invalidating the Debug Daemon
`%%release [fast|safe|small]` compiles in a separate `<session_dir>/release/` directory using `zig build-lib -dynamic -fPIC -lc -O <mode>` directly into `loaded/session_gen_<N>.so`. The warm Debug compiler daemon never sees a file change, so returning to normal Debug editing immediately stays at **~35–45 ms**.

---

<a id="benchmarks"></a>

These historical results describe specific machines and compiler versions. For a local comparison, run the [verification and benchmark commands](../README.md) on an idle machine. Compare cold startup, edited cells and cached reruns separately.

## 4. 📊 Performance Benchmarks Across Phases

All numbers below were directly measured on Linux x86_64 (WSL2) with Zig `0.17.1` (final `v1.0.0` column from `zigkernel/tests/bench_ci.py --strict` and `test_phase*.py`):

| Metric | Phase 0 (Baseline / Proto) | Phase 2 (Stateless `build-exe`) | Phase 3 (Hot-Reload) | Phase 4 (Session State) | Phase 5 (`v0.5.0`) | Phase 7 (`v1.0.0` Ship) | CI `--strict` Budget |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Cold startup (`kernel_info`)** | — | — | 86.5 ms | 89.1 ms | 87.4 ms | **66.61 ms** | < 1000 ms |
| **First-cell warmup (daemon + `std`)** | 1906.7 ms | — | 1671.9 ms | 2034.8 ms | 1827.0 ms | **1816.11 ms** | < 15000 ms |
| **Warm Debug live edit (p50)** | 524.8 ms *(1-shot)* → 26.5–37.4 ms *(proto)* | ~450–565 ms | 46.6–48.7 ms | 45.3–46.2 ms | 46.2–51.4 ms | **45.26 ms** *(max 46.78 ms)* | < 300 ms |
| **Cached identical cell re-run** | 10.4 ms *(`zig run`)* | — | 2.3 ms | 1.9–2.4 ms | 2.5–2.8 ms | **2.15 ms** | < 30 ms |
| **Compile error detection** | 17.3–18.4 ms | — | 22.0 ms | 21.3–22.7 ms | 22.3–29.8 ms | **20.7–23.5 ms** | — |
| **AST completion (`complete_request`)** | — | — | — | — | 1.89 ms | **1.25 ms** | < 25 ms |
| **Hover inspection (`inspect_request`)** | — | — | — | — | 1.14 ms | **1.27 ms** | < 25 ms |
| **`%vars` inspection** | — | — | — | 1.6–1.9 ms | 1.7 ms | **1.79 ms** | < 25 ms |
| **25M-iter compute loop (Debug vs `%%release fast`)** | — | — | — | — | 3.9×–4.4× faster | **95.92 ms → 8.56 ms (11.2× faster)** | Release < Debug |
| **Post-`%%release` Debug live edit** | — | — | — | — | 32.8–51.9 ms | **34.73 ms** | < 300 ms |
| **Live interrupt stop latency** | — | 12.6–14.8 ms | — | — | 14.3 ms | **14.8 ms** | — |
| **Worker crash/SIGKILL respawn** | — | — | 15.8–46.4 ms | — | 34.8 ms | **21.6 ms** | — |

---

## 5. 📏 The 7 Speed Rules

1. 🛠️ Use **Debug** mode for normal cells (reserve `%%release` for heavy compute loops).
2. 🔥 Run **one compiler daemon per kernel**, and never respawn it unless daemon-level flags change.
3. ✂️ Modify **only `cell.zig`** (plus `prelude.zig` only when declarations actually change).
4. 💨 Place the session workspace and cache on **tmpfs** (`/dev/shm` on Linux).
5. 🌡️ **Pre-warm asynchronously at startup** so JupyterLab connects immediately.
6. 📊 **Measure every stage** (`%%time`: `parse`, `compile`, `copy`, `run`, `total`) and optimize the real bottleneck.
7. 🚫 **Keep wire framing simple & zero-copy** — compilation, not Jupyter JSON, dominates cell latency.
