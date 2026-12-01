#!/usr/bin/env python3
"""Phase 0 compilation speed & incremental watch/BSP benchmarks for Zig 0.17.1."""

from __future__ import annotations

import os
import select
import shutil
import statistics
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path

ZIG = os.environ.get("ZIG") or shutil.which("zig") or "/home/xagi/.local/bin/zig"
PHASE0_DIR = Path(__file__).resolve().parent
HELLO_ZIG = PHASE0_DIR / "hello.zig"
ONE_FN_ZIG = PHASE0_DIR / "one_fn.zig"
INCR_PROJ_DIR = PHASE0_DIR / "incr_proj"


def ms(seconds: float) -> float:
    return round(seconds * 1000.0, 2)


def time_cmd(
    cmd: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None
) -> tuple[float, int, str, str]:
    t0 = time.perf_counter()
    proc = subprocess.run(
        cmd,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    dt = time.perf_counter() - t0
    return dt, proc.returncode, proc.stdout, proc.stderr


def copy_incr_proj(dst: Path) -> None:
    for name in ("build.zig", "build.zig.zon", "session.zig", "prelude.zig", "cell.zig"):
        shutil.copy2(INCR_PROJ_DIR / name, dst / name)


def atomic_write(path: Path, content: str) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(content, encoding="utf-8")
    os.replace(tmp, path)


def bench_zig_run() -> dict:
    with tempfile.TemporaryDirectory(prefix="zig-p0-run-") as tmp:
        tmp_path = Path(tmp)
        env = os.environ.copy()
        env["ZIG_GLOBAL_CACHE_DIR"] = str(tmp_path / "global-cache")
        env["ZIG_LOCAL_CACHE_DIR"] = str(tmp_path / "local-cache")

        src = tmp_path / "hello.zig"
        shutil.copy2(HELLO_ZIG, src)

        cold_dt, rc, _, err = time_cmd([ZIG, "run", str(src)], cwd=tmp_path, env=env)
        assert rc == 0, f"zig run cold failed: {err}"

        warm_times = []
        for _ in range(5):
            dt, rc, _, err = time_cmd([ZIG, "run", str(src)], cwd=tmp_path, env=env)
            assert rc == 0, f"zig run warm failed: {err}"
            warm_times.append(ms(dt))

        src.write_text(
            HELLO_ZIG.read_text(encoding="utf-8").replace("hello world", "hello edit 1"),
            encoding="utf-8",
        )
        edit_dt, rc, _, err = time_cmd([ZIG, "run", str(src)], cwd=tmp_path, env=env)
        assert rc == 0, f"zig run edit failed: {err}"

        return {
            "cold_ms": ms(cold_dt),
            "warm_ms": warm_times,
            "warm_median_ms": ms(statistics.median(x / 1000.0 for x in warm_times)),
            "edit_warm_global_ms": ms(edit_dt),
        }


def bench_build_lib_dynamic() -> dict:
    with tempfile.TemporaryDirectory(prefix="zig-p0-lib-") as tmp:
        tmp_path = Path(tmp)
        env = os.environ.copy()
        env["ZIG_GLOBAL_CACHE_DIR"] = str(tmp_path / "global-cache")
        env["ZIG_LOCAL_CACHE_DIR"] = str(tmp_path / "local-cache")

        src = tmp_path / "one_fn.zig"
        shutil.copy2(ONE_FN_ZIG, src)

        cold_dt, rc, _, err = time_cmd([ZIG, "build-lib", "-dynamic", str(src)], cwd=tmp_path, env=env)
        assert rc == 0, f"build-lib cold failed: {err}"

        warm_times = []
        for _ in range(5):
            dt, rc, _, err = time_cmd([ZIG, "build-lib", "-dynamic", str(src)], cwd=tmp_path, env=env)
            assert rc == 0, f"build-lib warm failed: {err}"
            warm_times.append(ms(dt))

        edit_times = []
        for idx in range(1, 4):
            src.write_text(
                f"export fn add_one(x: i64) callconv(.c) i64 {{\n    return x + {idx + 10};\n}}\n",
                encoding="utf-8",
            )
            dt, rc, _, err = time_cmd([ZIG, "build-lib", "-dynamic", str(src)], cwd=tmp_path, env=env)
            assert rc == 0, f"build-lib edit failed: {err}"
            edit_times.append(ms(dt))

        return {
            "cold_ms": ms(cold_dt),
            "warm_noop_ms": warm_times,
            "warm_noop_median_ms": ms(statistics.median(x / 1000.0 for x in warm_times)),
            "edit_ms": edit_times,
            "edit_median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
        }


def bench_zig_build_oneshot() -> dict:
    with tempfile.TemporaryDirectory(prefix="zig-p0-build-") as tmp:
        tmp_path = Path(tmp)
        proj = tmp_path / "proj"
        proj.mkdir()
        copy_incr_proj(proj)

        env = os.environ.copy()
        env["ZIG_GLOBAL_CACHE_DIR"] = str(tmp_path / "global-cache")
        env["ZIG_LOCAL_CACHE_DIR"] = str(tmp_path / "local-cache")

        print("  -> running cold zig build -fincremental (empty global+local cache)...", flush=True)
        cold_dt, rc, _, err = time_cmd([ZIG, "build", "-fincremental"], cwd=proj, env=env)
        assert rc == 0, f"zig build cold failed: {err}"
        print(f"     cold={ms(cold_dt)}ms", flush=True)

        # Also measure cold local cache when global cache (Maker + std) is already warm!
        env_warm_global = os.environ.copy()
        env_warm_global["ZIG_LOCAL_CACHE_DIR"] = str(tmp_path / "local-cache-warmglobal")
        proj2 = tmp_path / "proj2"
        proj2.mkdir()
        copy_incr_proj(proj2)
        cold_local_dt, rc, _, err = time_cmd([ZIG, "build", "-fincremental"], cwd=proj2, env=env_warm_global)
        assert rc == 0, f"zig build cold-local failed: {err}"
        print(f"     cold_local_warm_global={ms(cold_local_dt)}ms", flush=True)

        warm_times = []
        for _ in range(5):
            dt, rc, _, err = time_cmd([ZIG, "build", "-fincremental"], cwd=proj, env=env)
            assert rc == 0, f"zig build warm failed: {err}"
            warm_times.append(ms(dt))
        print(f"     warm_noop={warm_times}", flush=True)

        edit_times = []
        for idx in range(1, 4):
            atomic_write(
                proj / "cell.zig",
                f"pub fn run(x: i64) i64 {{\n    return x + {idx * 7};\n}}\n",
            )
            dt, rc, _, err = time_cmd([ZIG, "build", "-fincremental"], cwd=proj, env=env)
            assert rc == 0, f"zig build edit failed: {err}"
            edit_times.append(ms(dt))
        print(f"     edit_oneshot={edit_times}", flush=True)

        return {
            "cold_all_ms": ms(cold_dt),
            "cold_local_warm_global_ms": ms(cold_local_dt),
            "warm_noop_ms": warm_times,
            "warm_noop_median_ms": ms(statistics.median(x / 1000.0 for x in warm_times)),
            "edit_oneshot_ms": edit_times,
            "edit_oneshot_median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
        }


def drain_pipe(pipe, chunks: list[bytes]) -> None:
    while True:
        data = pipe.read(4096)
        if not data:
            break
        chunks.append(data)


def bench_watch_cli(base_dir: Path, label: str, debounce_ms: int) -> dict:
    proj = base_dir / f"proj_{label}"
    proj.mkdir(parents=True, exist_ok=True)
    copy_incr_proj(proj)

    env = os.environ.copy()
    env["ZIG_LOCAL_CACHE_DIR"] = str(base_dir / f"local-cache-{label}")

    warm_dt, rc, _, err = time_cmd([ZIG, "build", "-fincremental"], cwd=proj, env=env)
    assert rc == 0, f"prewarm failed: {err}"

    lib_path = proj / "zig-out" / "lib" / "libsession.so"
    proc = subprocess.Popen(
        [ZIG, "build", "-fincremental", "--watch", "--debounce", str(debounce_ms)],
        cwd=proj,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    out_chunks: list[bytes] = []
    err_chunks: list[bytes] = []
    t_out = threading.Thread(target=drain_pipe, args=(proc.stdout, out_chunks), daemon=True)
    t_err = threading.Thread(target=drain_pipe, args=(proc.stderr, err_chunks), daemon=True)
    t_out.start()
    t_err.start()

    try:
        time.sleep(0.7)
        if proc.poll() is not None:
            t_err.join(timeout=1)
            return {
                "error": f"watch exited early rc={proc.returncode}: {b''.join(err_chunks).decode(errors='replace').strip()}"
            }

        edit_times = []
        for idx in range(1, 6):
            before_ns = lib_path.stat().st_mtime_ns
            t0 = time.perf_counter()
            atomic_write(
                proj / "cell.zig",
                f"pub fn run(x: i64) i64 {{\n    return x * 2 + {idx};\n}}\n",
            )
            deadline = t0 + 5.0
            while time.perf_counter() < deadline:
                if proc.poll() is not None:
                    t_err.join(timeout=1)
                    return {
                        "error": f"watch died during edit {idx} rc={proc.returncode}: {b''.join(err_chunks).decode(errors='replace').strip()}"
                    }
                if lib_path.exists() and lib_path.stat().st_mtime_ns != before_ns:
                    break
                time.sleep(0.001)
            else:
                t_err.join(timeout=0.5)
                return {
                    "error": f"timeout waiting for rebuild on edit {idx}",
                    "stderr_so_far": b"".join(err_chunks).decode(errors="replace"),
                }
            edit_times.append(ms(time.perf_counter() - t0))
            time.sleep(0.05)

        return {
            "prewarm_ms": ms(warm_dt),
            "debounce_ms": debounce_ms,
            "watch_edit_ms": edit_times,
            "watch_edit_median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
        }
    finally:
        proc.kill()
        proc.wait(timeout=3)


def read_exact_timeout(fd: int, n: int, timeout_s: float = 10.0) -> bytes:
    buf = bytearray()
    deadline = time.perf_counter() + timeout_s
    while len(buf) < n:
        remaining = deadline - time.perf_counter()
        if remaining <= 0:
            raise TimeoutError(f"Timed out reading {n} bytes from BSP (got {len(buf)})")
        rlist, _, _ = select.select([fd], [], [], remaining)
        if not rlist:
            raise TimeoutError(f"Timed out waiting for BSP fd (got {len(buf)}/{n} bytes)")
        chunk = os.read(fd, n - len(buf))
        if not chunk:
            raise EOFError("Unexpected EOF from zig build --listen=-")
        buf.extend(chunk)
    return bytes(buf)


def read_bsp_msg(fd: int, timeout_s: float = 10.0) -> tuple[int, bytes]:
    hdr = read_exact_timeout(fd, 8, timeout_s)
    tag, length = struct.unpack("<II", hdr)
    body = read_exact_timeout(fd, length, timeout_s) if length else b""
    return tag, body


def bench_bsp_listen(base_dir: Path, label: str, debounce_ms: int) -> dict:
    BSP_HANDSHAKE = 0x80000000
    BSP_CONFIGURATION = 0x80000001
    BSP_BUILD_STARTED = 0x80000003
    BSP_BUILD_COMPLETED = 0x80000004
    BSP_STEP_COMPLETED = 0x80000006

    CLIENT_EXIT = 0
    CLIENT_BSP_BUILD_STEPS = 0x80000000

    proj = base_dir / f"bsp_{label}"
    proj.mkdir(parents=True, exist_ok=True)
    copy_incr_proj(proj)

    env = os.environ.copy()
    env["ZIG_LOCAL_CACHE_DIR"] = str(base_dir / f"local-cache-bsp-{label}")

    _, combo_rc, _, combo_err = time_cmd(
        [ZIG, "build", "-fincremental", "--watch", "--listen=-"],
        cwd=proj,
        env=env,
    )

    t_start = time.perf_counter()
    proc = subprocess.Popen(
        [ZIG, "build", "-fincremental", "--listen=-", "--debounce", str(debounce_ms)],
        cwd=proj,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    err_chunks: list[bytes] = []
    t_err = threading.Thread(target=drain_pipe, args=(proc.stderr, err_chunks), daemon=True)
    t_err.start()
    fd = proc.stdout.fileno()

    try:
        tag1, hs_body = read_bsp_msg(fd, 15.0)
        assert tag1 == BSP_HANDSHAKE, f"Expected handshake, got {hex(tag1)}"
        proto_ver, hs_flags = struct.unpack("<II", hs_body[:8])
        watch_supported = bool(hs_flags & 1)

        tag2, cfg_body = read_bsp_msg(fd, 15.0)
        assert tag2 == BSP_CONFIGURATION, f"Expected config, got {hex(tag2)}"
        cfg_path = cfg_body.decode("utf-8")

        cfg_bytes = Path(cfg_path).read_bytes()
        default_step = struct.unpack("<I", cfg_bytes[32:36])[0]

        # Watch=1 (daemon watches filesystem automatically)
        msg_body = struct.pack("<III", 1, 1, default_step)
        proc.stdin.write(struct.pack("<II", CLIENT_BSP_BUILD_STEPS, len(msg_body)) + msg_body)
        proc.stdin.flush()

        step_statuses = []
        while True:
            tag, body = read_bsp_msg(fd, 20.0)
            if tag == BSP_STEP_COMPLETED:
                s_idx, st, _, _ = struct.unpack("<IIII", body[:16])
                step_statuses.append((s_idx, st))
            elif tag == BSP_BUILD_COMPLETED:
                break
        initial_build_ms = ms(time.perf_counter() - t_start)

        edit_times = []
        for idx in range(1, 6):
            t0 = time.perf_counter()
            atomic_write(
                proj / "cell.zig",
                f"pub fn run(x: i64) i64 {{\n    return x + {idx * 100};\n}}\n",
            )
            seen_started = False
            statuses = []
            while True:
                tag, body = read_bsp_msg(fd, 10.0)
                if tag == BSP_BUILD_STARTED:
                    seen_started = True
                elif tag == BSP_STEP_COMPLETED:
                    s_idx, st, _, _ = struct.unpack("<IIII", body[:16])
                    statuses.append((s_idx, st))
                elif tag == BSP_BUILD_COMPLETED:
                    break
            dt = time.perf_counter() - t0
            assert seen_started and all(st == 0 for _, st in statuses), f"Unexpected statuses: {statuses}"
            edit_times.append(ms(dt))

        # Deliberate compile error
        t0 = time.perf_counter()
        atomic_write(
            proj / "cell.zig",
            "pub fn run(x: i64) i64 {\n    return x + missing_symbol;\n}\n",
        )
        err_statuses = []
        err_len = 0
        while True:
            tag, body = read_bsp_msg(fd, 10.0)
            if tag == BSP_STEP_COMPLETED:
                s_idx, st, _, str_len = struct.unpack("<IIII", body[:16])
                err_statuses.append((s_idx, st))
                if str_len > err_len:
                    err_len = str_len
            elif tag == BSP_BUILD_COMPLETED:
                break
        error_detect_ms = ms(time.perf_counter() - t0)

        # Recover from compile error
        t0 = time.perf_counter()
        atomic_write(
            proj / "cell.zig",
            "pub fn run(x: i64) i64 {\n    return x + 42;\n}\n",
        )
        rec_statuses = []
        while True:
            tag, body = read_bsp_msg(fd, 10.0)
            if tag == BSP_STEP_COMPLETED:
                s_idx, st, _, _ = struct.unpack("<IIII", body[:16])
                rec_statuses.append((s_idx, st))
            elif tag == BSP_BUILD_COMPLETED:
                break
        recover_ms = ms(time.perf_counter() - t0)

        proc.stdin.write(struct.pack("<II", CLIENT_EXIT, 0))
        proc.stdin.flush()
        proc.wait(timeout=3)

        return {
            "cli_watch_plus_listen_rc": combo_rc,
            "cli_watch_plus_listen_err": combo_err.strip(),
            "bsp_version": proto_ver,
            "watch_supported": watch_supported,
            "initial_cold_ms": initial_build_ms,
            "initial_statuses": step_statuses,
            "debounce_ms": debounce_ms,
            "bsp_edit_ms": edit_times,
            "bsp_edit_median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
            "error_statuses": err_statuses,
            "error_bundle_str_bytes": err_len,
            "error_detect_ms": error_detect_ms,
            "recover_statuses": rec_statuses,
            "recover_ms": recover_ms,
        }
    except Exception as exc:
        t_err.join(timeout=0.5)
        return {
            "error": repr(exc),
            "stderr": b"".join(err_chunks).decode(errors="replace"),
        }
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def main() -> None:
    print("== Zig 0.17.1 Phase 0 Benchmarks ==", flush=True)
    print("\n[1] zig run hello.zig", flush=True)
    print(bench_zig_run(), flush=True)

    print("\n[2] zig build-lib -dynamic one_fn.zig", flush=True)
    print(bench_build_lib_dynamic(), flush=True)

    print("\n[3] zig build -fincremental (one-shot)", flush=True)
    print(bench_zig_build_oneshot(), flush=True)

    with tempfile.TemporaryDirectory(prefix="zig-p0-watch-disk-") as disk_tmp:
        disk_path = Path(disk_tmp)
        print("\n[4a] zig build -fincremental --watch (disk /tmp, debounce=50ms)", flush=True)
        print(bench_watch_cli(disk_path, "disk50", 50), flush=True)
        print("\n[4b] zig build -fincremental --watch (disk /tmp, debounce=1ms)", flush=True)
        print(bench_watch_cli(disk_path, "disk1", 1), flush=True)
        print("\n[5a] zig build -fincremental --listen=- BSP watch (disk /tmp, debounce=1ms)", flush=True)
        print(bench_bsp_listen(disk_path, "disk1", 1), flush=True)

    shm_root = Path("/dev/shm")
    if shm_root.exists():
        with tempfile.TemporaryDirectory(prefix="zig-p0-shm-", dir=shm_root) as shm_tmp:
            shm_path = Path(shm_tmp)
            print("\n[5b] zig build -fincremental --listen=- BSP watch (tmpfs /dev/shm, debounce=1ms)", flush=True)
            print(bench_bsp_listen(shm_path, "shm1", 1), flush=True)


if __name__ == "__main__":
    main()
