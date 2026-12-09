# 🔬 Phase 0 Results: Measurement & Zig 0.17.1 `std` Exploration

> 📌 **Historical Baseline:** This document records the initial Phase 0 benchmarks and `tmpfs` discoveries that guided `zigkernel`'s architecture. For the shipped **`v1.0.0`** documentation, recipes, and full Phase 0 → `v1.0.0` benchmark progression, see [🏠 README](../../README.md), [📘 User Guide](../../doc/user.md), [👨‍🍳 Cookbook](../../doc/cookbook.md), and [🏗️ Architecture & Benchmarks](../../doc/architecture.md).

## 1. Environment Confirmed

| Item | Observed Value |
| :--- | :--- |
| **Zig binary** | `/home/xagi/.local/bin/zig` → `/home/xagi/.local/opt/zig-0.17.1/zig` |
| **Zig version** | `0.17.1` |
| **`std_dir`** | `/home/xagi/.local/opt/zig-0.17.1/lib/std` |
| **Target** | `x86_64-linux.5.10...7.2-gnu.2.43` |
| **OS / Kernel** | `Linux sandbox 6.18.58.1-microsoft-standard-WSL2 #1 SMP PREEMPT_DYNAMIC Tue Oct 27 00:24:11 UTC 2026 x86_64 GNU/Linux` |
| **Filesystems** | Workspace (`/home/xagi/projects/Zig-lab`) on `ext4` (`/dev/sdd`); `/tmp` and `/dev/shm` on `tmpfs` |
| **`uv` version** | `uv 0.13.10 (x86_64-unknown-linux-gnu)` |

---

## 2. Compiler Speed Benchmarks (`bench.py` & `watch_diag.py`)

Target speed budget for a small edit-to-result cycle in Phase 0: **< 300 ms**.

### 2.1 One-Shot Baseline Measurements (`bench.py`)

| Benchmark | Scenario | Observed Timings (ms) | Median (ms) |
| :--- | :--- | :--- | :--- |
| `zig run hello.zig` | Cold build & run | `4849.5` | — |
| `zig run hello.zig` | Warm cache runs (5x) | `10.42, 10.02, 10.57, 9.81, 10.65` | **`10.42`** |
| `zig run hello.zig` | After edit (warm global cache) | `513.14` | — |
| `zig build-lib -dynamic one_fn.zig` | Cold build | `4599.41` | — |
| `zig build-lib -dynamic one_fn.zig` | Warm no-op builds (5x) | `671.48, 443.38, 478.23, 530.69, 466.8` | **`478.23`** |
| `zig build-lib -dynamic one_fn.zig` | After edit (3x) | `461.95, 456.94, 493.1` | **`461.95`** |
| `zig build -fincremental` (`incr_proj`) | Cold all (empty global + local cache) | `119500.53` | — |
| `zig build -fincremental` (`incr_proj`) | Cold local, warm global cache | `1724.75` | — |
| `zig build -fincremental` (`incr_proj`) | Warm no-op builds (5x) | `518.18, 507.08, 564.01, 547.52, 544.26` | **`544.26`** |
| `zig build -fincremental` (`incr_proj`) | After edit, one-shot (3x) | `520.24, 532.54, 524.81` | **`524.81`** |

*Note:* The one-shot `incr_proj` shared library `zig-out/lib/libsession.so` was `13680640` bytes. One-shot compilation exceeds the 300 ms budget (~460–525 ms per edit), confirming that a **long-lived compiler daemon** is mandatory.

### 2.2 Daemon / Watch Mode Measurements (`watch_diag.py` & `bench.py`)

| Mode & Filesystem | Initial Build (ms) | Edit Rebuilds (ms) | Median (ms) | `zig-out/lib/libsession.so` Updated? |
| :--- | :--- | :--- | :--- | :--- |
| `--watch --debounce 50` on workspace (`ext4`) | — | `77.43, 75.68, 75.66, 78.9` | **`76.56`** | Yes |
| `--watch --debounce 1` on workspace (`ext4`) | — | `27.23, 33.28, 29.69, 25.89` | **`28.46`** | Yes |
| `--listen=-` (BSP watch) `--debounce 1` on workspace (`ext4`) | `2008.01` | `35.73, 26.13, 29.31, 28.46` | **`28.89`** | Yes (`4/4`) |
| `--watch` on `/dev/shm` (`tmpfs`) | — | Timed out polling `zig-out/lib/libsession.so` | — | No |
| `--listen=-` (BSP watch) `--debounce 1` on `/dev/shm` (`tmpfs`) | `1937.49` | `28.66, 20.53, 19.63, 18.83` | **`20.08`** | **No (`0/4` stale)** |
| `--listen=-` (BSP watch) `--debounce 1` on `/tmp` (`tmpfs`) | `2042.77` | `28.75, 21.3, 21.31, 20.2` | **`21.3`** | **No (`0/4` stale)** |

Additional BSP watch probes in `bench.py` (`[5b]` on `/dev/shm`):
- **BSP edit rebuilds (5x):** `28.93, 18.81, 17.84, 18.29, 19.96` ms (median **`18.81` ms**)
- **Compile error detection latency:** **`18.4` ms** (`error_bundle_str_bytes: 87`)
- **Post-error recovery rebuild:** **`18.92` ms**

---

## 3. Build Daemon Protocol & Key Findings

### 3.1 `--watch` vs `--listen=-` (Build Server Protocol)

- **Incompatible together as CLI flags:** Running `zig build --watch --listen=-` immediately fails (`rc: 1`) with:
  `error: using '--watch' and '--listen' together is not supported`.
- **BSP includes built-in watch support:** Passing `--listen=-` starts `std.zig.Server` over stdio pipes (`std.zig.Client` on the parent side).
  1. `bsp_handshake` reports `version = 1`, `watch_supported = true`.
  2. `bsp_configuration` emits the config path (relative to `session_dir` when `.zig-cache` is relative).
  3. Sending `Client.Message.BuildSteps` with `.flags = .{ .watch = true }` enables `fanotify` watching inside `Maker`.
  4. The server streams `bsp_build_started`, `bsp_step_started`, `bsp_step_completed` (carrying `ErrorBundle` diagnostics and `GeneratedFile` artifact locations), and `bsp_build_completed` on startup and on every subsequent file edit.
- **Important `Maker.zig` constraint:** While `is_fs_watching == true`, sending another `bsp_build_steps` message triggers a panic in `Maker`. Instead, once `watch = true` is requested, atomic edits to `cell.zig` / `prelude.zig` (`createFileAtomic` + rename) trigger rebuilds automatically without further client requests.

### 3.2 Critical Pitfall on `tmpfs`: `InstallArtifact` Skipping Stale `.so`

- On `tmpfs` (`/dev/shm` and `/tmp`), incremental builds updated `.zig-cache/o/<digest>/libsession.so` (SHA-256 changed from `263165991fee...` to `6b7e8371789a...`), while keeping both **byte size** and **`st_mtime_ns` (`1796096823804169419`)** identical.
- `InstallArtifact` copies outputs using `Dir.updateFile`, which compares `(size, mtime.nanoseconds, permissions)`. Because none changed, `updateFile` returned `.fresh`, leaving `zig-out/lib/libsession.so` at the old hash (`263165991fee...`).
- **Fix verified in `hot_reload/host.zig`:** Bypass `zig-out/lib/libsession.so` completely and inspect `bsp_step_completed.generated_files` from the `Compile` step to get the `(local_cache)` path (`o/<digest>/libsession.so`) directly. This guarantees fresh `.so` loads on both `ext4` and `tmpfs` and removes one redundant copy.

---

## 4. Hot-Reload Loop Prototype (`hot_reload/host.zig`)

`experiments/phase0/hot_reload/host.zig` spawns `zig build -fincremental --listen=- --debounce 1` in `experiments/phase0/hot_reload/session`, waits for BSP events, copies the `(local_cache)` `.so` directly to a unique generation filename in `/dev/shm/ziglab-phase0-hotreload/session_gen_<N>.so` (never calling `dlclose`), opens it with `std.DynLib`, looks up `zk_eval`, and invokes it across edits, compile errors, and recovery.

Observed stage timings on workspace (`ext4`):

| Generation / Step | Build (ms) | Copy to `/dev/shm` (ms) | `dlopen` (ms) | Call `zk_eval` (ms) | Result / Diagnostic |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Initial build (gen 0) | `1906.68` | `24.88` | `0.07` | `0.0045` | `zk_eval(5) = 106` |
| Edit 1: multiply + helper (gen 1) | `29.67` | `27.39` | `0.15` | `0.0030` | `zk_eval(5) = 125` (~`57.2` ms total post-edit) |
| Edit 2: deliberate compile error | `17.71` | — | — | — | Caught `cell.zig:2:16: error: use of undeclared identifier 'undefined_identifier'` |
| Edit 3: error recovery (gen 2) | `24.14` | `23.65` | `0.12` | `0.0042` | `zk_eval(5) = 132` (~`47.9` ms total post-edit) |
| Edit 4: loop compute (gen 3) | `24.00` | `28.23` | `0.12` | `0.0053` | `zk_eval(10) = 155` (~`52.4` ms total post-edit) |

All post-edit rebuild + copy + load + execution cycles landed in **~48–57 ms**, clearing the **300 ms** Phase 0 budget by more than 5x.

### 4.1 Deep Optimization: Sparse-Aware `.so` Copy (`copyFileSparse`)

Inspecting the incremental `.zig-cache/o/<digest>/libsession.so` artifact with `ls -lh` vs `du -h` revealed that Zig's `-fincremental` ELF layout is heavily sparse: **`13.0 MiB` (`13680640` bytes) apparent size, but only `5.1 MiB` of allocated data blocks** (~`7.9 MiB` of zero holes). Replacing `Dir.copyFile` with `copyFileSparse` in `hot_reload/host.zig` (using Linux `lseek(SEEK_DATA / SEEK_HOLE)` + `copy_file_range` with positional fallback and `dst.setLength`) cut copy time by **~8x**:

| Generation / Step | Build (ms) | Sparse Copy (`5.1/13.0 MiB`) (ms) | `dlopen` (ms) | Call `zk_eval` (ms) | Total End-to-End (ms) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Initial warm build (gen 0) | `640.10` | `3.99` | `0.09` | `0.0023` | `644.19` |
| Edit 1: multiply + helper (gen 1) | `34.22` | `3.11` | `0.09` | `0.0021` | **`37.42`** |
| Edit 2: deliberate compile error | `17.26` | — | — | — | `17.26` (caught) |
| Edit 3: error recovery (gen 2) | `22.86` | `3.94` | `0.10` | `0.0021` | **`26.91`** |
| Edit 4: loop compute (gen 3) | `23.32` | `3.07` | `0.08` | `0.0023` | **`26.47`** |

Post-edit total latency dropped from **47.9–57.2 ms** down to **26.47–37.42 ms** (more than **8–11x faster** than the 300 ms budget), and `host.zig` cleans up its `/dev/shm/ziglab-phase0-hotreload/session_gen_*.so` files on exit unless `--keep-shm` is passed.

---

## 5. Verified Zig 0.17.1 Standard Library Patterns (`std_practice/main.zig`)

Verified by compiling and running `experiments/phase0/std_practice/main.zig`:

1. **Juicy Main & Child Process Pipe Reading (`std.process.Init`, `std.process.spawn`, `Io.File.MultiReader`)**
   - `main(init: std.process.Init)` passes `init.io`, `init.gpa`, `init.environ_map`, and `init.minimal.args`.
   - Using `Io.File.MultiReader` to drain both stdout and stderr concurrently before `child.wait(io)` avoided pipe buffer deadlocks on `80000` bytes of stdout + `80000` bytes of stderr (`exited with code 0`), and read `zig version` (`0.17.1`).
2. **Connection File JSON Parsing (`std.json.parseFromSlice`)**
   - Parsed a 5-socket Jupyter connection payload cleanly: `tcp://127.0.0.1 shell=55501 iopub=55502 hb=55505 scheme=hmac-sha256`.
3. **Wire Signatures & UUID Generation (`std.crypto.auth.hmac.sha2.HmacSha256`, `io.randomSecure`)**
   - `HmacSha256` passed the RFC 4231 test vector assertion and formatted hex digests (`{x}`): `385d66c68d1702595e2fd418bd307fd19bb359d3752667b4fdfc391db259844c`.
   - `io.randomSecure` generated a formatted UUIDv4 (`a1b4edc8-ef56-4326-a78c-9dc70677cc13`).
4. **Additional 0.17.1 `std` Notes Verified in Source**
   - `std.DynLib` (`open`, `close`, `lookup`) wraps `ElfDynLib` without libc or `DlDynLib` with libc.
   - `std.Io.Clock.Timestamp.now(io, .awake)` and `.untilNow(io)` (single argument).
   - `Io.Dir.createFileAtomic`, `Io.Dir.copyFile`, `Io.File.Reader` (`readAllocAll`; `readAlloc` deprecated), `Io.Writer.Allocating`.
   - `std.lang.Optimize` replaces `std.builtin` optimize enums (`debug`, `safe`, `fast`, `small`).

---

## 6. Phase 0 Completion Checklist

- [x] `zig version` (`0.17.1`) and host WSL2 `x86_64` environment confirmed
- [x] Cold, warm, one-shot, `--watch`, and `--listen=-` BSP timings recorded
- [x] BSP + watch behavior and `tmpfs` `InstallArtifact` pitfall diagnosed and solved
- [x] Standalone `std.DynLib` hot-reload loop verified end-to-end (~48–57 ms edit-to-call)
- [x] `std.process` pipe drainage, `std.json`, `HmacSha256`, and `randomSecure` verified cleanly
- [ ] Ready for **Phase 1: Native protocol skeleton** (`libzmq` via translate-c + Jupyter wire protocol)
