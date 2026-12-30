#!/usr/bin/env python3
"""CI Performance Benchmark & Latency Budget Gate for zigkernel.

Measures real end-to-end Jupyter wire timings for:
  - Cold kernel startup (`kernel_info_reply`)
  - First-cell daemon + worker warmup
  - Warm Debug incremental edits (5 distinct edits -> median / max)
  - Cached identical cell re-run
  - AST completion (`complete_request`) & hover inspection (`inspect_request`)
  - `%vars` inspection
  - Debug vs `%%release fast` compute speedup
  - Post-`%%release` Debug live edit (verifying warm Debug daemon was untouched)

Usage:
    python3 zigkernel/tests/bench_ci.py [--strict] [--json out.json]
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from test_phase1_protocol import (  # noqa: E402
    DEFAULT_EXE,
    ZmtpPeer,
    free_tcp_port,
    make_jupyter_frames,
    parse_jupyter_frames,
)


def run_cell(key: bytes, shell: ZmtpPeer, iopub: ZmtpPeer, code: str) -> tuple[float, dict, str, list[dict]]:
    t0 = time.perf_counter()
    hdr_bytes, frames = make_jupyter_frames(
        key,
        "bench-sess",
        "execute_request",
        {"code": code, "silent": False, "store_history": True, "allow_stdin": False},
    )
    req_msg_id = json.loads(hdr_bytes)["msg_id"]
    shell.send_multipart(frames)

    _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
    assert rep_hdr["msg_type"] == "execute_reply", rep_hdr

    stdout_parts: list[str] = []
    results: list[dict] = []
    while True:
        _, hdr, parent, content = parse_jupyter_frames(key, iopub.recv_multipart())
        if parent.get("msg_id") != req_msg_id:
            continue
        if hdr["msg_type"] == "stream" and content["name"] == "stdout":
            stdout_parts.append(content["text"])
        elif hdr["msg_type"] == "execute_result":
            results.append(content)
        elif hdr["msg_type"] == "status" and content.get("execution_state") == "idle":
            break

    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return elapsed_ms, rep_content, "".join(stdout_parts), results


def run_benchmarks(exe_path: Path) -> dict:
    ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
    key_str = "zigkernel-bench-key"
    key = key_str.encode("utf-8")
    tmpdir = tempfile.TemporaryDirectory(prefix="zigkernel-bench-")
    conn_path = Path(tmpdir.name) / "connection.json"
    conn_path.write_text(
        json.dumps(
            {
                "ip": "127.0.0.1",
                "transport": "tcp",
                "signature_scheme": "hmac-sha256",
                "key": key_str,
                "shell_port": ports["shell"],
                "iopub_port": ports["iopub"],
                "stdin_port": ports["stdin"],
                "control_port": ports["control"],
                "hb_port": ports["hb"],
            }
        ),
        encoding="utf-8",
    )

    t_spawn = time.perf_counter()
    proc = subprocess.Popen(
        [str(exe_path), str(conn_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    peers: list[ZmtpPeer] = []

    def connect_retry(port: int, sock_type: bytes, identity: bytes | None = None) -> ZmtpPeer:
        deadline = time.monotonic() + 5.0
        while True:
            try:
                peer = ZmtpPeer(port, sock_type, identity, timeout=45.0)
                peers.append(peer)
                return peer
            except OSError:
                if time.monotonic() > deadline or proc.poll() is not None:
                    raise
                time.sleep(0.005)

    try:
        iopub = connect_retry(ports["iopub"], b"SUB")
        iopub.subscribe(b"")
        shell = connect_retry(ports["shell"], b"DEALER", b"bench-client")
        # Cold LLVM release builds can exceed the socket default on shared runners.
        shell.sock.settimeout(float(os.environ.get("ZIGKERNEL_TEST_TIMEOUT", "45")))
        control = connect_retry(ports["control"], b"DEALER", b"bench-ctrl")
        time.sleep(0.03)

        # 1. Cold kernel_info_reply
        _, ki_frames = make_jupyter_frames(key, "bench-sess", "kernel_info_request", {})
        shell.send_multipart(ki_frames)
        _, ki_hdr, _, ki_content = parse_jupyter_frames(key, shell.recv_multipart())
        assert ki_hdr["msg_type"] == "kernel_info_reply"
        startup_ms = (time.perf_counter() - t_spawn) * 1000.0

        # 2. First cell warmup (daemon + worker + std)
        warmup_ms, rep, _, _ = run_cell(
            key,
            shell,
            iopub,
            "const Point = struct { x: f64, y: f64 };\nvar p = Point{ .x = 3.0, .y = 4.0 };\np.x + p.y",
        )
        assert rep["status"] == "ok", rep

        # 3. 5 warm live Debug edits
        edit_times: list[float] = []
        for i in range(1, 6):
            ms, rep, _, res = run_cell(key, shell, iopub, f"p.x + p.y + @as(f64, {i}.0)")
            assert rep["status"] == "ok", rep
            assert res, "expected execute_result"
            edit_times.append(ms)

        # 4. Cached identical re-run
        cached_ms, rep, _, _ = run_cell(key, shell, iopub, "p.x + p.y + @as(f64, 5.0)")
        assert rep["status"] == "ok", rep

        # 5. AST dot completion (`p.`)
        t0 = time.perf_counter()
        _, comp_frames = make_jupyter_frames(
            key, "bench-sess", "complete_request", {"code": "p.", "cursor_pos": 2}
        )
        shell.send_multipart(comp_frames)
        _, comp_hdr, _, comp_content = parse_jupyter_frames(key, shell.recv_multipart())
        complete_ms = (time.perf_counter() - t0) * 1000.0
        assert comp_hdr["msg_type"] == "complete_reply"
        assert "x" in comp_content["matches"] and "y" in comp_content["matches"]

        # 6. Hover inspection (`rt.displayPng`)
        t0 = time.perf_counter()
        _, insp_frames = make_jupyter_frames(
            key, "bench-sess", "inspect_request", {"code": "rt.displayPng", "cursor_pos": 13, "detail_level": 0}
        )
        shell.send_multipart(insp_frames)
        _, insp_hdr, _, insp_content = parse_jupyter_frames(key, shell.recv_multipart())
        inspect_ms = (time.perf_counter() - t0) * 1000.0
        assert insp_hdr["msg_type"] == "inspect_reply" and insp_content["found"]

        # 7. `%vars` magic
        vars_ms, rep, vars_out, _ = run_cell(key, shell, iopub, "%vars")
        assert rep["status"] == "ok" and "Point" in vars_out

        # 8. Debug vs %%release fast compute kernel (pure run time measured inside Zig)
        compute_body = (
            "var acc: u64 = 0;\n"
            "var i: u64 = 1;\n"
            "while (i <= 25_000_000) : (i += 1) {\n"
            "    acc +%= (i *% 2654435761) ^ (i >> 3);\n"
            "}\n"
            "std.mem.doNotOptimizeAway(&acc);\n"
            'rt.print("acc={d}\\n", .{acc});\n'
        )
        _, rep_dbg, dbg_out, _ = run_cell(key, shell, iopub, "%%time\n" + compute_body)
        assert rep_dbg["status"] == "ok", rep_dbg

        _, rep_rel, rel_out, _ = run_cell(key, shell, iopub, "%%time\n%%release fast\n" + compute_body)
        assert rep_rel["status"] == "ok", rep_rel

        def parse_run_ms(out: str) -> float:
            for line in out.splitlines():
                if "[timing]" in line and "run:" in line:
                    seg = line.split("run:", 1)[1].split("ms", 1)[0].strip()
                    return float(seg)
            raise AssertionError(f"Could not parse run ms from:\n{out}")

        debug_compute_run_ms = parse_run_ms(dbg_out)
        release_compute_run_ms = parse_run_ms(rel_out)

        # 9. Post-%%release Debug live edit (warm Debug daemon must remain hot!)
        post_release_edit_ms, rep_post, _, _ = run_cell(key, shell, iopub, "p.x * 2.0 + p.y")
        assert rep_post["status"] == "ok", rep_post

        return {
            "implementation_version": ki_content["implementation_version"],
            "zig_version": ki_content["language_info"]["version"],
            "startup_ms": round(startup_ms, 2),
            "warmup_ms": round(warmup_ms, 2),
            "live_edit_ms_samples": [round(x, 2) for x in edit_times],
            "live_edit_p50_ms": round(statistics.median(edit_times), 2),
            "live_edit_max_ms": round(max(edit_times), 2),
            "cached_rerun_ms": round(cached_ms, 2),
            "complete_ms": round(complete_ms, 2),
            "inspect_ms": round(inspect_ms, 2),
            "vars_magic_ms": round(vars_ms, 2),
            "debug_compute_run_ms": round(debug_compute_run_ms, 2),
            "release_fast_compute_run_ms": round(release_compute_run_ms, 2),
            "release_speedup_x": round(debug_compute_run_ms / max(release_compute_run_ms, 0.01), 1),
            "post_release_debug_edit_ms": round(post_release_edit_ms, 2),
        }
    finally:
        try:
            _, shut_frames = make_jupyter_frames(key, "bench-sess", "shutdown_request", {"restart": False})
            control.send_multipart(shut_frames)
            control.recv_multipart()
            proc.wait(timeout=5.0)
        except Exception:
            pass
        for p in peers:
            p.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)
        if proc.stdout:
            proc.stdout.close()
        if proc.stderr:
            proc.stderr.close()
        tmpdir.cleanup()


def main() -> int:
    parser = argparse.ArgumentParser(description="zigkernel CI performance benchmark & budget gate")
    parser.add_argument("--exe", default=os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
    parser.add_argument("--strict", action="store_true", help="Fail non-zero if any CI latency budget is exceeded")
    parser.add_argument("--json", dest="json_out", help="Write raw benchmark metrics to JSON path")
    args = parser.parse_args()

    exe_path = Path(args.exe)
    if not exe_path.exists():
        print(f"error: zigkernel binary not found at {exe_path}", file=sys.stderr)
        return 2

    m = run_benchmarks(exe_path)

    print(f"zigkernel {m['implementation_version']} (Zig {m['zig_version']}) Benchmark Summary")
    print("| Metric | Measured | Budget (`--strict`) |")
    print("| --- | ---: | ---: |")
    print(f"| Cold startup (`kernel_info`) | {m['startup_ms']:.2f} ms | < 1000 ms |")
    print(f"| First-cell warmup (daemon + worker) | {m['warmup_ms']:.2f} ms | < 15000 ms |")
    print(f"| Warm Debug live edit (p50 of 5) | {m['live_edit_p50_ms']:.2f} ms | < 300 ms |")
    print(f"| Warm Debug live edit (max of 5) | {m['live_edit_max_ms']:.2f} ms | < 500 ms |")
    print(f"| Cached identical cell re-run | {m['cached_rerun_ms']:.2f} ms | < 30 ms |")
    print(f"| AST completion (`complete_request`) | {m['complete_ms']:.2f} ms | < 25 ms |")
    print(f"| Hover inspection (`inspect_request`) | {m['inspect_ms']:.2f} ms | < 25 ms |")
    print(f"| `%vars` inspection | {m['vars_magic_ms']:.2f} ms | < 25 ms |")
    print(f"| 25M-iter loop (Debug run) | {m['debug_compute_run_ms']:.2f} ms | baseline |")
    print(f"| 25M-iter loop (`%%release fast` run) | {m['release_fast_compute_run_ms']:.2f} ms | {m['release_speedup_x']:.1f}x faster |")
    print(f"| Post-`%%release` Debug live edit | {m['post_release_debug_edit_ms']:.2f} ms | < 300 ms |")

    if args.json_out:
        Path(args.json_out).write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")

    if args.strict:
        failures: list[str] = []
        if m["startup_ms"] >= 1000.0:
            failures.append(f"startup_ms={m['startup_ms']} >= 1000")
        if m["live_edit_p50_ms"] >= 300.0:
            failures.append(f"live_edit_p50_ms={m['live_edit_p50_ms']} >= 300")
        if m["live_edit_max_ms"] >= 500.0:
            failures.append(f"live_edit_max_ms={m['live_edit_max_ms']} >= 500")
        if m["cached_rerun_ms"] >= 30.0:
            failures.append(f"cached_rerun_ms={m['cached_rerun_ms']} >= 30")
        if m["complete_ms"] >= 25.0:
            failures.append(f"complete_ms={m['complete_ms']} >= 25")
        if m["inspect_ms"] >= 25.0:
            failures.append(f"inspect_ms={m['inspect_ms']} >= 25")
        if m["vars_magic_ms"] >= 25.0:
            failures.append(f"vars_magic_ms={m['vars_magic_ms']} >= 25")
        if m["release_fast_compute_run_ms"] >= m["debug_compute_run_ms"]:
            failures.append(
                f"release_fast ({m['release_fast_compute_run_ms']}ms) not faster than debug ({m['debug_compute_run_ms']}ms)"
            )
        if m["post_release_debug_edit_ms"] >= 300.0:
            failures.append(f"post_release_debug_edit_ms={m['post_release_debug_edit_ms']} >= 300")

        if failures:
            print("BUDGET FAILURES: " + "; ".join(failures), file=sys.stderr)
            return 1
        print("All strict CI latency budgets PASSED.")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
