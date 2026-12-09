# ⚡ ZigKernel — Zig-First Native Jupyter Kernel Roadmap

> 🧭 **Zig-First Architecture Plan — Shipped (`v1.0.0`, Phases 0–7 Complete)**  
> Target Toolchain: **Zig `0.17.1`** (`0.17.x`, pinned in [`zigkernel/.zig-version`](zigkernel/.zig-version))  
> Fast-Path Platform: **Linux x86_64** (or **WSL2** on Windows); cross-compiled for `linux-aarch64`, `macos-aarch64`, `macos-x86_64`, and `windows-x86_64`

📚 **Documentation:** [🏠 README](README.md) · [📘 User Guide](doc/user.md) · [👨‍🍳 Cookbook](doc/cookbook.md) · [📖 CLI & API Reference](doc/cli-and-reference.md) · [🏗️ Architecture & Benchmarks](doc/architecture.md)

---

## 🔥 Your Hot-Reload Idea: Right, with Corrections

- 🧩 **You need two long-lived processes.** A *compiler daemon* keeps Zig's incremental state warm, which gives you speed. A *worker* keeps your variables alive, which gives you state. Together they are your **"live server"**.
- ⏱️ **"Instant" will not be 0 ms.** Zig is compiled, with no interpreter or JIT. A Zig core developer says a rebuild with no code changes usually takes single-digit milliseconds. Real edits cost more, so aim for a fraction of a second and measure.
- ⚙️ **Incremental compilation is still narrow.** Most `x86_64` Linux projects can use it through `zig build -fincremental --watch`. Using it without `--watch`, a Mach-O linker, and a self-hosted `aarch64` backend are listed as future work. It speeds up Debug builds, not optimized ones. So Linux `x86_64` (or WSL2 on Windows) is your fast path.
- 🔁 **Zig has no built-in hot swap.** Live code swapping is not in the 0.17 release notes, so your kernel loads each rebuilt shared library into the worker itself.
- 💾 **Reloading erases state** unless you design for it (see **Phase 4**).

> 💡 *"Fastest"* here means **fastest edit-to-result time**. If heavy cells must also *run* fast, add a release-mode magic later (`%%release`).

---

## 🏗️ What "Built with Zig" Means

```text
JupyterLab
   │ ZeroMQ (JSON messages)
   ▼
zigkernel (Zig binary)
   protocol · cell parser · session
   │
   ├─► compiler daemon (child process)
   │     zig build -fincremental --watch
   │
   └─► zigkernel-worker (Zig, child)
         loads a copy of session.so,
         runs the cell, keeps variables
```

- 🧠 **`zigkernel`** speaks the Jupyter protocol and supervises the other two processes. It parses cells in-process with `std.zig.Ast`, which is a real Zig parser in the standard library.
- 🛡️ **`zigkernel-worker`** loads each rebuilt cell library and calls it. It is a separate process, so a crashing cell can't kill the kernel.
- 📦 **`kernel_rt.zig`** is a tiny module every cell imports (`print`, `display`, variable slots).
- 🐍 **Python's job shrinks to dev tooling.** `uv` runs JupyterLab and the conformance tests. Jupyter just launches your binary from `kernel.json`.

---

## 📚 Learn These Zig 0.16 / 0.17 Changes First

Older tutorials will mislead you here:

- 🔌 **I/O as an Interface (`std.Io`)**: Introduced in Zig 0.16. Files, sockets, processes, clocks, randomness, and concurrency now take an `io` value.
- 🚀 **"Juicy Main" (`std.process.Init`)**: `main` can accept a `std.process.Init` providing your allocator, `io`, args, and environment. The environment is no longer a global, and `argv[0]` is looked up in the `PATH` of the map you pass.
- 🔧 **`@cImport` Removed**: C code now comes in through the official `translate-c` package. You need that for `libzmq`.
- 🏷️ **Module & Naming Updates**: `std.builtin` is deprecated in favor of `std.lang`, and optimize-mode names changed.
- 📖 **Source of Truth**: Prefer the official release notes and `zig std` docs for your exact version over older posts.

### Starting Point (0.16-style API — confirm exact names in 0.17 docs)

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "zig", "version" },
        .environ_map = init.environ_map, // so PATH is found
        .stdout = .pipe,
    });
    // read child.stdout first, THEN wait: wait() closes the pipes
    _ = try child.wait(io);
}
```

> ⚠️ `Child.wait` closes the pipes, so always **read to the end of the stream before calling it**.

---

## 🗺️ Roadmap (Rough, Part-Time Estimates)

### 📏 Phase 0: Measure, and Learn the New `std` *(3–5 days — Completed)*

- [x] **Benchmark compilation speeds**:
  - Time `zig run` on hello world (cold and warm).
  - Time `zig build-lib -dynamic` on a one-function file.
  - Time a tiny `build.zig` project under `zig build -fincremental --watch` that you edit by hand.
  - These numbers establish your speed budget (a first target is **under ~300 ms** for a small edit; achieved **26.5–37.4 ms** end-to-end with sparse-aware copying — see `experiments/phase0/RESULTS.md`).
- [x] **Prove the hot-reload loop without Jupyter**:
  - Write a small Zig host that loads a rebuilt `.so` and calls an exported function in a loop (`std.DynLib` or libc `dlopen`; check `zig std`).
- [x] **Investigate build completion detection**:
  - Find out how the kernel learns *"build finished or failed"*.
  - Watch the daemon's output, or try the build server protocol (`--listen=-`), which reports when build steps start and finish and which files they generated.
  - Test whether `--listen=-` works together with `--watch`. *(Confirmed incompatible as CLI flags; `--listen=-` enables watching via BSP `BuildSteps{ .flags = .{ .watch = true } }`.)*
- [x] **Practice three core `std` primitives**:
  - Spawn a child process and read its pipes without deadlock.
  - Parse JSON with `std.json`.
  - Compute an HMAC-SHA256 with `std.crypto`.

> ✅ **Done when:** the timings are written down, the reload loop works, and you can spawn and read a child.

---

### 🔌 Phase 1: Native Protocol Skeleton *(1–2 weeks — Code & Wire Tests Complete)*

**Goal:** JupyterLab shows a **"Zig"** kernel that echoes your cell text.

- [x] **Connection file parsing**: Parse the Jupyter connection JSON (`ip`, `ports`, `key`, `transport`, `signature_scheme`) in `zigkernel/src/protocol.zig`.
- [x] **ZeroMQ transport**: Implemented pure-Zig ZMTP 3.1/3.0 (`NULL` security mechanism) directly in `zigkernel/src/zmq.zig` (zero C/`libzmq` dependencies; handles `ROUTER`, `PUB`, `REP`, ZMTP 3.0 & 3.1 subscriptions, `PING`/`PONG`, `TCP_NODELAY`, and 4 KiB stack-buffered single-write multipart batching).
- [x] **Wire format & sockets**:
  - Five sockets: `shell`, `control`, and `stdin` are `ROUTER`; `iopub` is `PUB`; `heartbeat` is a `REP` echo.
  - Messages are multipart frames with the `<IDS|MSG>` delimiter, constant-time HMAC-SHA256 signature verification/signing, then `header`, `parent_header`, `metadata`, and `content`.
- [x] **Minimum Jupyter Messaging Spec (v5.5)**:
  - Implemented `execute_request` / `execute_reply` (echo mode + `execute_input` + `stream`), `kernel_info_request` / `kernel_info_reply`, `comm_info_request`, `is_complete_request`, plus `status` (`busy` / `idle`).
  - Added `shutdown_request` and `interrupt_request` on `control` (and `shell`).
- [x] **Concurrency & IDs**:
  - Dedicated OS threads per socket/accept loop (`control` + `shell` + `hb` + `iopub` + `stdin`) with deterministic `shutdown()`-based teardown and zero memory leaks.
  - Cryptographically random UUIDv4 message IDs via `std.Io.randomSecure` and UTC ISO-8601 timestamps via `std.Io.Clock.real`.
- [x] **Installer CLI**: Added `zigkernel --install` (plus `--dir`, `--version`, `--help`, `-f`) in `zigkernel/src/install.zig` and `zigkernel/src/main.zig`.
- [x] **Live JupyterLab & `jupyter_kernel_test` verification**: Verified via 31 Zig unit/integration tests, independent Python ZMTP 3.1/Jupyter v5.5 protocol suite (`zigkernel/tests/test_phase1_protocol.py`), live JupyterLab interactive sessions (22+ cells), and upstream `jupyter_kernel_test` conformance (`9/9` active tests passing under `msgspec_v5` in `zigkernel/tests/test_jupyter_conformance.py`).

> ✅ **Done when:** `jupyter lab` lists `"Zig"`, a cell returns an echo with `busy`/`idle`, and the `jupyter_kernel_test` basics pass (run through `uv`).

---

### ▶️ Phase 2: Run Zig Code, Stateless *(3–5 days — Completed)*

- [x] **Source wrapping**: Turn each `execute_request` into a temporary `cell.zig` on tmpfs (`/dev/shm/zigkernel-<id>/`, fallback `/tmp`) via `zigkernel/src/wrapper.zig`. Cells with top-level `pub fn main` run verbatim (`header_lines = 0`), declaration-only cells append `pub fn main() void {}` (`header_lines = 0`), and body-only cells get a fixed 2-line header (`const std = @import("std");\npub fn main() !void {\n`).
- [x] **Concurrent output streaming**: Build in Debug (the default, reusing a persistent session `.zig-cache`) via `zigkernel/src/executor.zig` and run with piped `stdout`/`stderr`. Forward output live as Jupyter `stream` messages while running, reading `stdout` on a dedicated thread and `stderr` concurrently with a 16 KiB rolling tail for error/panic classification; Linux `pidfd_open` + `pidfd_send_signal` (fallback `kill`) terminates the child immediately on interrupt.
- [x] **Error line mapping**: Convert compile errors (`CompileError`) and runtime failures (`ZigError`, `Panic`, `KeyboardInterrupt`, `Signal`, `RuntimeError`) into Jupyter `error` messages, stripping temporary session paths to `cell.zig`, filtering `std/start.zig` reference-trace noise, and subtracting the fixed wrapper `header_lines` from error line numbers.
- [x] **Completeness & interrupts**: Implemented `is_complete_request` using `std.zig.Tokenizer` + `std.zig.Ast` in-process (handling `token_is_prev` for incomplete statements like `const x =` and `if (true)`), and implemented live `interrupt_request` child termination (`~2.9 ms` stop latency on an infinite loop).

> ✅ **Done when:** hello world, a compile error with the right line number, and an interrupted infinite loop all behave properly. *(Verified across 17 Zig tests + all 9 test cells, wrapped cells, panic recovery, and live interrupt in `zigkernel/tests/test_phase2_execution.py`; stateless edit-to-result baseline is ~540–710 ms before Phase 3's incremental hot-reload daemon.)*

---

### ♻️ Phase 3: The Hot-Reload Core *(1–2 weeks — Completed)*

- [x] **Session workspace layout**: `zigkernel/src/compiler.zig` spawns one long-lived BSP compiler daemon (`zig build -fincremental --listen=- --debounce 1`) per kernel in a tmpfs session folder (`/dev/shm/zigkernel-<id>/`, fallback `/tmp`) holding:
  - `build.zig` — builds `session.zig` as a dynamic library (`libsession.so`, `.link_libc = true`) with named `kernel_rt` import.
  - `kernel_rt.zig` — embedded via `@embedFile("kernel_rt.zig")` (single ABI source of truth).
  - `session.zig` — generated once and never changes; invokes `cell.main` (0-arg, `std.process.Init.Minimal`, or full `std.process.Init`), `cell.run`, or declaration-only cells.
  - `prelude.zig` — holds declarations accumulated so far (stub ready for Phase 4).
  - `cell.zig` — holds only the current cell (written atomically via `createFileAtomic` + rename).
- [x] **Generated root (`session.zig`)**:

```zig
// session.zig
const rt = @import("kernel_rt");
const cell = @import("cell.zig"); // rewritten for every run

export fn zk_run(host: *const rt.Host) callconv(.c) c_int {
    rt.beginCell(host); // Host: extern struct of callbacks (write, display, error, slot, argv/envp)
    defer rt.endCell(); // always flushes buffered writers
    // invokes cell.main (0-arg / Init.Minimal / Init) or cell.run
    ...
}
```

- [x] **Isolated worker process (`--worker`)**:
  - Same `zigkernel` binary invoked as `zigkernel --worker <port> <token>` in `zigkernel/src/worker.zig`.
  - Uses an authenticated loopback TCP control channel (`RUN`, `STREAM`, `DISPLAY`, `DONE`, `SHUTDOWN`) while reserving `fd 1`/`fd 2` strictly for user cell `stdout`/`stderr` with 28-byte per-cell fence synchronization.
  - Loads a sparse-copied (`SEEK_DATA`/`SEEK_HOLE` + `copy_file_range`) unique generation `.so` (`loaded/session_gen_<N>.so`) read directly from BSP `(local_cache)` via `DlDynLib` (`dlopen`) and **never calls `dlclose`**.
- [x] **Lifecycle & reliability**: Pre-warms the daemon asynchronously in the background at startup (`kernel_info_reply` ready in ~138 ms), flushes buffered `rt` and C stdio writers at cell end, preserves the warm compiler daemon on cell interrupts, and automatically respawns the worker after panics, interrupts, or external `SIGKILL` (`--no-hotreload` retains Phase 2 stateless fallback).

> ✅ **Done when:** the edit-to-output loop meets your Phase 0 budget, errors show correct lines, and killing the worker recovers cleanly. *(Verified across `20/20` Zig tests, `2/2` Phase 1 protocol tests, all 9 verbatim test cells in `test_phase2_execution.py`, and `2/2` Phase 3 tests in `zigkernel/tests/test_phase3_hotreload.py`: live edits in **46.0–48.3 ms**, compile errors in **20.3–20.9 ms**, cached re-runs in **24.3 ms**, and transparent first-try worker respawn in **58.8 ms**.)*

---

### 🧠 Phase 4: Session State *(2–3 weeks — Completed)*

- [x] **Cell AST classification**: `zigkernel/src/session.zig` uses Zig's in-process `std.zig.Tokenizer` and `std.zig.Ast` to classify each cell into empty, magics (`%reset`, `%vars`), standalone `pub fn main` passthrough, pure declarations, statements, or mixed (declarations + statements + trailing expression), guarding against Zig's anonymous tuple-struct file grammar (`isPureDeclarationsTree`).
- [x] **Source persistence for declarations**: Functions, types (`struct`/`enum`/`union`/`error`), and comptime `const`s accumulate in `prelude.zig`, aliased onto Line 1 of `cell.zig` (`header_lines = 2` fixed, no removed `usingnamespace`). Redefining a name replaces the old definition cleanly, and transactional rollback discards failed declarations without touching disk (`atomicWriteTwoFiles` syncs `prelude.zig` + `cell.zig` lockstep under `--debounce 2`).
- [x] **Value persistence in worker**:
  - Explicit `rt.slot(T, "name")` / `rt.slotInit` / `rt.slotReset` / `rt.slotExisting` remain supported.
  - Top-level `var` declarations (explicitly typed or type-inferred via `rt.runtimeVal` + `rt.RuntimeType`, e.g., `comptime_int -> i64`) and runtime `const`s automatically persist in the worker's `SlotStore`, with lazy bindings emitted on Line 2 **only** for variables actually referenced in each cell and zero-copy/zero-`dlopen` cached re-runs (`~2.0–2.6 ms`).
- [x] **Stale slot invalidation**: Redefining a type or declaration transitively invalidates dependent variables (`Point -> Segment -> seg`), evicts their worker slots, omits their `__zk_var_T_*` aliases from `prelude.zig`, and raises a clear `StaleVariableError` before compiling (backed by recursive structural `rt.typeHash` checks in the worker); worker panics preserve `prelude.zig` declarations while marking live variables `.lost` and filtering internal trace frames.
- [x] **Expression echoing**: Bare trailing expressions without `;` (including struct/array literals) are AST-validated and wrapped in `rt.show(...)`, publishing Jupyter `execute_result` (`Out[N]`) on `iopub`.
- [x] **Session magics**: Added `%vars` (`~1.5 ms`) and `%reset` (`~1.6 ms`, clearing declarations and worker slots in-place without restarting the worker).

> ✅ **Done when:** a struct from cell 1 and a variable from cell 2 both work in cell 3, and redefining the struct gives a clear *"stale variable"* message. *(Verified across `25/25` Zig tests and all 4 Python suites including `zigkernel/tests/test_phase4_session.py`: Cells A–D pass verbatim with `[46.4, 2.0, 1.9] ms` on Cell D ×3, stateful live edits run in **44.2–46.2 ms**, cached re-runs in **1.9–2.3 ms**, `%vars`/`%reset` in **1.5–1.7 ms**, and compile-error line mapping stays exact on `cell.zig:2:` even with active session state.)*

---

### ✨ Phase 5: Jupyter Polish *(1–2 weeks — Completed)*

- [x] **Rich MIME display**: `rt.display(mime, bytes)` plus ergonomic `kernel_rt` helpers (`rt.displayHtml`, `rt.displayHtmlFmt`, `rt.displayMarkdown`, `rt.displayMarkdownFmt`, `rt.displaySvg`, `rt.displayJson`, `rt.displayLatex`, `rt.displayText`, `rt.displayPng` with built-in base64 encoding, and `rt.displayPngBase64`); `protocol.buildDisplayDataJson` emits native JSON values for `application/json` (`*+json`) so JupyterLab renders collapsible JSON trees.
- [x] **Completion & hover (`complete_request` / `inspect_request`)**: Native in-process Zig `0.17.1` AST & tokenizer symbol engine (`zigkernel/src/intellisense.zig`, ~1.5–2.6 ms over live ZMTP) with Unicode codepoint cursor conversion, completing & inspecting session declarations, live/stale variables, AST-parsed struct/enum/union fields & methods (`v.`, `Vec2.`), `rt.*`, `std.*` / `std.mem.*` / `std.math.*` / `std.fmt.*` / `std.debug.*` / `std.Io.*`, `@builtins`, local cell symbols, and `%`/`%%` magics (`zig-analyzer` not installed; ZLS incompatible with 0.17.1).
- [x] **Additional magics & formatting**:
  - `%%release [fast|safe|small]` — builds an isolated optimized `.so` (`zig build-lib -dynamic -fPIC -lc -O <mode>`) in `<session_dir>/release/` directly into `loaded/session_gen_<N>.so`, sharing the live persistent worker & session state while keeping the warm Debug BSP daemon 100% untouched (post-release Debug edits stay ~39 ms; identical `%%release` re-runs hit the `.so` cache with 0 ms recompile).
  - `%time` / `%%time` — per-stage timings (`parse`, `compile`, `copy`, `run`, `total`, optimize mode, cache hit/miss); stackable with `%%release`.
  - `%flags [--reset | -Doptimize=debug|safe|fast|small | -O <mode> | -freference-trace[=N] | -fno-reference-trace | --error-limit <N> | -Dcpu=<cpu>]` — validates & configures session build flags.
  - `%fmt` / `%%fmt` — formats Zig declarations, bare statement cells, or persisted `prelude.zig` declarations via `zig fmt --stdin`.
- [x] **Kernel metadata & stdin**: Updated `v0.5.0` `language_info` (`.zig`, `text/x-zig`, `0.17.1`) and `help_links`, plus interrupt-safe Jupyter `stdin` (`input_request` / `input_reply` via `rt.input` / `rt.inputPassword`, respecting `allow_stdin`).

> ✅ **Done when:** a realistic notebook (compute something, show an HTML table or image) runs entirely in your kernel. *(Verified across `29/29` leak-checked Zig tests and all 5 Python suites including `zigkernel/tests/test_phase5_polish.py`: live `complete_request` in **1.56–2.63 ms**, `inspect_request` in **1.16–2.06 ms**, rich HTML/Markdown/SVG/native-JSON/LaTeX/pure-Zig 16×16 PNG display, `%%release fast` running **4.2× faster** than Debug with post-release Debug edit in **38.6 ms**, `%flags`, `%%fmt`, and live `stdin` `input_request`/`input_reply`.)*

---

### 🧱 Phase 6: Truly from Scratch, Without `libzmq` *(Completed in Phase 1)*

- [x] **Pure-Zig ZMTP**: Implemented ZMTP 3.1/3.0 (`NULL` security, `READY`, `PING`/`PONG`, `SUBSCRIBE`/`CANCEL`, short & 64-bit `LONG` frames) directly in [zigkernel/src/zmq.zig](zigkernel/src/zmq.zig) for `ROUTER`, `PUB`, `REP`, and test `DEALER`/`SUB`/`REQ` clients with zero `libzmq` C dependency.
- [x] **Self-contained native binary**: Single native `zigkernel` executable built directly by `zig build` (linking only platform libc for `dlopen` worker loading) with zero external ZeroMQ runtime installs.
- [x] **Client verification**: Verified end-to-end against both independent Python stdlib ZMTP 3.1 suites and live JupyterLab (`jupyter_client` / `pyzmq`) across 22+ interactive notebook cells including live `stdin` prompts, `complete_request`, `inspect_request`, and rich MIME display.

---

### 🚢 Phase 7: Ship and Maintain *(Completed — `v1.0.0`)*

- [x] **CI test suite**: Added [.github/workflows/ci.yml](.github/workflows/ci.yml) running `zig build` (Debug + `ReleaseSafe`), `zig build test` (`31/31` leak-checked tests), Phase 1–5 suites, golden error-line mapping + version-guard + crash/SIGKILL/interrupt recovery ([zigkernel/tests/test_phase7_ship.py](zigkernel/tests/test_phase7_ship.py)), strict CI performance budget gate ([zigkernel/tests/bench_ci.py](zigkernel/tests/bench_ci.py)), upstream `jupyter_kernel_test` conformance under `msgspec_v5` ([zigkernel/tests/test_jupyter_conformance.py](zigkernel/tests/test_jupyter_conformance.py)), and a 4-target cross-compile check (`aarch64-linux-gnu`, `aarch64-macos`, `x86_64-macos`, `x86_64-windows-gnu`).
- [x] **Version pinning**: Embedded [zigkernel/.zig-version](zigkernel/.zig-version) (`0.17.1`) as the single source of truth; centralized compiler-facing discovery/version checking/invocation in [zigkernel/src/compiler.zig](zigkernel/src/compiler.zig); refuse unsupported Zig versions outside `0.17.x` at startup with a clear actionable error (`--allow-unknown-zig` / `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` opt-out); added `--check-zig` / `--doctor` preflight command.
- [x] **Distribution**: Added [.github/workflows/release.yml](.github/workflows/release.yml) publishing tag-triggered `ReleaseSafe` binaries for `linux-x86_64`, `linux-aarch64`, `macos-aarch64`, `macos-x86_64`, and `windows-x86_64` with `SHA256SUMS.txt` and `"Needs Zig 0.17.x"` documentation in [doc/user.md](doc/user.md).

---

### 🌟 Stretch Goals

- 🔌 **Compiler abstraction**: Hide the compiler behind an interface so you can swap in incremental-without-`--watch` or native hot-swapping when Zig ships them.
- 🕸️ **WebAssembly sandbox mode**: Zig's self-hosted WebAssembly backend now passes all behavior tests compared with LLVM (though it isn't the Debug default yet), offering strong isolation and trivial state snapshots at the cost of slower runtime execution.
- 🪲 **Subshells & debugger**: Add Jupyter kernel subshells and debugging adapter support.

---

## ⚡ Speed Rules

1. 🛠️ Use **Debug** mode for normal cells.
2. 🔥 Run **one compiler daemon per kernel**, and never respawn it.
3. ✂️ Change **only `cell.zig`** (plus `prelude.zig` for declaration cells), so the incremental compiler has minimal work to redo — verify this in Phase 0.
4. 💨 Put the session folder and cache on **tmpfs** (`/dev/shm` on Linux).
5. 🌡️ **Pre-warm once at startup** (`std` can't be cached across projects, so measure first — the steady-state cost may already be small).
6. 📊 **Time every stage** (`parse`, `compile`, `copy`, `load`, `run`) and fix the real bottleneck.
7. 🚫 **Don't tune message formats** — Jupyter's JSON is not your bottleneck.

---

## ⚠️ Sharp Edges

- 🧱 **No stable ABI**: Use `extern struct` for anything the host touches, and keep layout hashes.
- 💥 **Crashes lose values**: A panic or segfault kills the worker. Declarations replay from source, but live variable values don't.
- 🛑 **Interrupt means kill & restart worker**: A tight native loop can't be stopped politely.
- 🔓 **No sandbox**: Cells are native code running with your user permissions.
- 🪟 **Windows & WSL2**: Loaded DLLs are locked on Windows, so use unique filenames. In WSL2, keep the project on the Linux filesystem, **not** `/mnt/c`.
- 🔄 **Version churn**: `std` changed significantly from `0.15` → `0.16` → `0.17`, so pin your Zig version.

---

## 📁 Target Layout and Commands

```text
zigkernel/
  build.zig  build.zig.zon  .zig-version
  src/
    main.zig
    protocol.zig
    zmq.zig
    session.zig
    compiler.zig
    worker.zig
    kernel_rt.zig
  tests/        (Python dev tools via uv)
```

```bash
zig init                         # then adapt build.zig
zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x
zig build && ./zig-out/bin/zigkernel --install
cd tests && uv init && uv add --dev jupyterlab jupyter-kernel-test pytest
uv run jupyter lab
```

`--install` should write a `kernel.json` like this:

```json
{
  "argv": ["/abs/path/zigkernel", "{connection_file}"],
  "display_name": "Zig",
  "language": "zig"
}
```

---

## 📌 Current Environment Notes

- **OS**: Linux `x86_64` on **WSL2** (`x86_64 GNU/Linux`), running on the Linux filesystem (`/home/xagi/projects/Zig-lab`) — optimal fast path for `-fincremental --watch`.
- **Zig**: `0.17.1` confirmed via `zig version`.
