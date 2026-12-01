#!/usr/bin/env python3
"""Diagnostic benchmark for --watch and --listen=- across /tmp, /dev/shm, and workspace ext4."""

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
INCR_PROJ_DIR = PHASE0_DIR / "incr_proj"


def ms(seconds: float) -> float:
    return round(seconds * 1000.0, 2)


def copy_incr_proj(dst: Path) -> None:
    for name in ("build.zig", "build.zig.zon", "session.zig", "prelude.zig", "cell.zig"):
        shutil.copy2(INCR_PROJ_DIR / name, dst / name)


def atomic_write(path: Path, content: str) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(content, encoding="utf-8")
    os.replace(tmp, path)


def drain_pipe(pipe, chunks: list[bytes]) -> None:
    while True:
        data = pipe.read(4096)
        if not data:
            break
        chunks.append(data)


def test_watch_cli(parent: Path, label: str, debounce_ms: int) -> dict:
    proj = parent / f"watch_{label}_{debounce_ms}"
    proj.mkdir(parents=True, exist_ok=True)
    copy_incr_proj(proj)

    env = os.environ.copy()
    env["ZIG_LOCAL_CACHE_DIR"] = str(proj / ".zig-cache")

    subprocess.run(
        [ZIG, "build", "-fincremental"],
        cwd=proj,
        env=env,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    lib_path = proj / "zig-out" / "lib" / "libsession.so"
    proc = subprocess.Popen(
        [ZIG, "build", "-fincremental", "--watch", "--debounce", str(debounce_ms), "--summary", "all"],
        cwd=proj,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    err_chunks: list[bytes] = []
    t_err = threading.Thread(target=drain_pipe, args=(proc.stderr, err_chunks), daemon=True)
    t_err.start()

    try:
        # Wait until initial summary appears on stderr (proof watch loop has completed initial build)
        start_wait = time.perf_counter()
        while time.perf_counter() - start_wait < 5.0:
            if b"Build Summary" in b"".join(err_chunks):
                break
            time.sleep(0.01)
        time.sleep(0.2)
        if proc.poll() is not None:
            t_err.join(timeout=0.5)
            return {"error": f"exited early rc={proc.returncode}", "stderr": b"".join(err_chunks).decode(errors="replace")}

        edit_times = []
        for idx in range(1, 5):
            before_st = lib_path.stat()
            before_sig = (before_st.st_mtime_ns, before_st.st_ino, before_st.st_size)
            t0 = time.perf_counter()
            atomic_write(
                proj / "cell.zig",
                f"pub fn run(x: i64) i64 {{\n    return x * 3 + {idx};\n}}\n",
            )
            deadline = t0 + 3.0
            while time.perf_counter() < deadline:
                if lib_path.exists():
                    st = lib_path.stat()
                    sig = (st.st_mtime_ns, st.st_ino, st.st_size)
                    if sig != before_sig:
                        break
                time.sleep(0.001)
            else:
                return {"error": f"timeout on edit {idx}", "stderr": b"".join(err_chunks).decode(errors="replace")}
            edit_times.append(ms(time.perf_counter() - t0))
            time.sleep(0.03)

        return {
            "debounce_ms": debounce_ms,
            "edit_ms": edit_times,
            "median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
        }
    finally:
        proc.kill()
        proc.wait(timeout=3)


def read_exact_timeout(fd: int, n: int, timeout_s: float, stage: str) -> bytes:
    buf = bytearray()
    deadline = time.perf_counter() + timeout_s
    while len(buf) < n:
        remaining = deadline - time.perf_counter()
        if remaining <= 0:
            raise TimeoutError(f"[{stage}] timed out reading {n} bytes (got {len(buf)})")
        rlist, _, _ = select.select([fd], [], [], remaining)
        if not rlist:
            raise TimeoutError(f"[{stage}] timed out waiting on fd (got {len(buf)}/{n} bytes)")
        chunk = os.read(fd, n - len(buf))
        if not chunk:
            raise EOFError(f"[{stage}] unexpected EOF")
        buf.extend(chunk)
    return bytes(buf)


def read_bsp_msg(fd: int, timeout_s: float, stage: str) -> tuple[int, bytes]:
    hdr = read_exact_timeout(fd, 8, timeout_s, stage)
    tag, length = struct.unpack("<II", hdr)
    body = read_exact_timeout(fd, length, timeout_s, stage) if length else b""
    return tag, body


def test_bsp(parent: Path, label: str, debounce_ms: int) -> dict:
    BSP_HANDSHAKE = 0x80000000
    BSP_CONFIGURATION = 0x80000001
    BSP_BUILD_COMPLETED = 0x80000004
    BSP_STEP_COMPLETED = 0x80000006
    CLIENT_EXIT = 0
    CLIENT_BSP_BUILD_STEPS = 0x80000000

    proj = parent / f"bsp_{label}_{debounce_ms}"
    proj.mkdir(parents=True, exist_ok=True)
    copy_incr_proj(proj)

    env = os.environ.copy()
    env["ZIG_LOCAL_CACHE_DIR"] = str(proj / ".zig-cache")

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
        tag1, _ = read_bsp_msg(fd, 10.0, "handshake")
        assert tag1 == BSP_HANDSHAKE
        tag2, cfg_body = read_bsp_msg(fd, 10.0, "config")
        assert tag2 == BSP_CONFIGURATION
        cfg_rel = cfg_body.decode("utf-8")
        cfg_file = Path(cfg_rel) if os.path.isabs(cfg_rel) else (proj / cfg_rel)
        cfg_bytes = cfg_file.read_bytes()
        default_step = struct.unpack("<I", cfg_bytes[32:36])[0]

        msg_body = struct.pack("<III", 1, 1, default_step)
        proc.stdin.write(struct.pack("<II", CLIENT_BSP_BUILD_STEPS, len(msg_body)) + msg_body)
        proc.stdin.flush()

        while True:
            tag, _ = read_bsp_msg(fd, 15.0, "initial_build")
            if tag == BSP_BUILD_COMPLETED:
                break
        init_ms = ms(time.perf_counter() - t_start)

        lib_path = proj / "zig-out" / "lib" / "libsession.so"
        edit_times = []
        lib_updated = []
        for idx in range(1, 5):
            before_st = lib_path.stat()
            before_sig = (before_st.st_mtime_ns, before_st.st_ino, before_st.st_size)
            t0 = time.perf_counter()
            atomic_write(
                proj / "cell.zig",
                f"pub fn run(x: i64) i64 {{\n    return x + {idx * 10};\n}}\n",
            )
            statuses = []
            while True:
                tag, body = read_bsp_msg(fd, 4.0, f"edit_{idx}")
                if tag == BSP_STEP_COMPLETED:
                    _, st, _, _ = struct.unpack("<IIII", body[:16])
                    statuses.append(st)
                elif tag == BSP_BUILD_COMPLETED:
                    break
            assert all(st == 0 for st in statuses), statuses
            edit_times.append(ms(time.perf_counter() - t0))
            after_st = lib_path.stat()
            after_sig = (after_st.st_mtime_ns, after_st.st_ino, after_st.st_size)
            lib_updated.append(after_sig != before_sig)

        proc.stdin.write(struct.pack("<II", CLIENT_EXIT, 0))
        proc.stdin.flush()
        proc.wait(timeout=3)
        return {
            "initial_ms": init_ms,
            "debounce_ms": debounce_ms,
            "edit_ms": edit_times,
            "median_ms": ms(statistics.median(x / 1000.0 for x in edit_times)),
            "lib_updated": lib_updated,
        }
    except Exception as exc:
        t_err.join(timeout=0.3)
        return {"error": repr(exc), "stderr": b"".join(err_chunks).decode(errors="replace")}
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def main() -> None:
    ext4_tmp = PHASE0_DIR / ".tmp_watch_test"
    ext4_tmp.mkdir(exist_ok=True)
    try:
        with tempfile.TemporaryDirectory(prefix="zig-diag-shm-", dir="/dev/shm") as shm_dir:
            shm = Path(shm_dir)
            print("== /dev/shm (tmpfs) ==", flush=True)
            print("watch_cli debounce=50:", test_watch_cli(shm, "shm", 50), flush=True)
            print("watch_cli debounce=1:", test_watch_cli(shm, "shm", 1), flush=True)
            print("bsp_watch debounce=1:", test_bsp(shm, "shm", 1), flush=True)

        print("\n== workspace (ext4) ==", flush=True)
        print("watch_cli debounce=50:", test_watch_cli(ext4_tmp, "ext4", 50), flush=True)
        print("watch_cli debounce=1:", test_watch_cli(ext4_tmp, "ext4", 1), flush=True)
        print("bsp_watch debounce=1:", test_bsp(ext4_tmp, "ext4", 1), flush=True)

        with tempfile.TemporaryDirectory(prefix="zig-diag-tmp-", dir="/tmp") as tmp_dir:
            tmp = Path(tmp_dir)
            print("\n== /tmp ==", flush=True)
            print("bsp_watch debounce=1:", test_bsp(tmp, "tmp", 1), flush=True)
    finally:
        shutil.rmtree(ext4_tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
