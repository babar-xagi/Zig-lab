#!/usr/bin/env python3
"""Phase 3 hot-reload test suite: speed budget, rt.print/display/slots, external worker kill recovery, fallback."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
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


class Phase3HotReloadTests(unittest.TestCase):
    exe_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")

    def _start_kernel(self, extra_args: list[str] | None = None):
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "phase3-hotreload-secret-key"
        key = key_str.encode("utf-8")
        tmpdir = tempfile.TemporaryDirectory(prefix="zigkernel-p3-")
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

        cmd = [str(self.exe_path)] + (extra_args or []) + [str(conn_path)]
        t_spawn = time.perf_counter()
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        peers: list[ZmtpPeer] = []

        def connect_retry(port: int, sock_type: bytes, identity: bytes | None = None) -> ZmtpPeer:
            deadline = time.monotonic() + 5.0
            while True:
                try:
                    peer = ZmtpPeer(port, sock_type, identity, timeout=30.0)
                    peers.append(peer)
                    return peer
                except OSError:
                    if time.monotonic() > deadline or proc.poll() is not None:
                        raise
                    time.sleep(0.01)

        hb = connect_retry(ports["hb"], b"REQ")
        iopub = connect_retry(ports["iopub"], b"SUB")
        iopub.subscribe(b"")
        shell = connect_retry(ports["shell"], b"DEALER", b"p3-shell")
        control = connect_retry(ports["control"], b"DEALER", b"p3-ctrl")
        time.sleep(0.05)

        return tmpdir, proc, key, t_spawn, peers, hb, iopub, shell, control

    def _run_cell(self, key: bytes, shell: ZmtpPeer, iopub: ZmtpPeer, code: str):
        t0 = time.perf_counter()
        hdr_bytes, frames = make_jupyter_frames(
            key,
            "p3-sess",
            "execute_request",
            {"code": code, "silent": False, "store_history": True},
        )
        req_msg_id = json.loads(hdr_bytes)["msg_id"]
        shell.send_multipart(frames)

        _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
        self.assertEqual(rep_hdr["msg_type"], "execute_reply")

        stdout_parts: list[str] = []
        stderr_parts: list[str] = []
        displays: list[dict] = []
        errors: list[dict] = []

        while True:
            _, ihdr, iparent, icont = parse_jupyter_frames(key, iopub.recv_multipart())
            if iparent.get("msg_id") != req_msg_id:
                continue
            mtype = ihdr["msg_type"]
            if mtype == "stream":
                if icont["name"] == "stdout":
                    stdout_parts.append(icont["text"])
                else:
                    stderr_parts.append(icont["text"])
            elif mtype == "display_data":
                displays.append(icont)
            elif mtype == "error":
                errors.append(icont)
            elif mtype == "status" and icont["execution_state"] == "idle":
                break

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return rep_content, "".join(stdout_parts), "".join(stderr_parts), displays, errors, elapsed_ms

    def test_hotreload_speed_budget_slots_display_and_worker_kill_recovery(self) -> None:
        tmpdir, proc, key, t_spawn, peers, hb, iopub, shell, control = self._start_kernel()
        try:
            # 1. Fast startup: kernel_info_request replies before background pre-warm even completes
            _, ki_frames = make_jupyter_frames(key, "p3-sess", "kernel_info_request", {})
            shell.send_multipart(ki_frames)
            _, ki_hdr, _, ki_cont = parse_jupyter_frames(key, shell.recv_multipart())
            ki_ms = (time.perf_counter() - t_spawn) * 1000.0
            self.assertEqual(ki_hdr["msg_type"], "kernel_info_reply")
            self.assertEqual(ki_cont["implementation_version"], "0.4.0")
            self.assertLess(ki_ms, 500.0, f"kernel_info took too long ({ki_ms:.1f} ms)")
            for _ in range(2):
                iopub.recv_multipart()
            print(f"\n[Startup] kernel_info_reply ready in {ki_ms:.1f} ms (daemon warming in background)")

            # 2. First cell waits for pre-warm and establishes steady-state hot-reload
            rep, out, err, displays, errs, dt_first = self._run_cell(
                key,
                shell,
                iopub,
                'rt.print("buffered-no-nl", .{});',
            )
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(out, "buffered-no-nl")
            self.assertEqual(err, "")
            self.assertEqual(errs, [])
            print(f"[Warmup + Cell 1] buffered flush ok ({dt_first:.1f} ms)")

            # 3. Edit-to-result speed budget: 4 consecutive real edits MUST stay well under 300 ms!
            edit_timings: list[float] = []
            last_edit_code = ""
            for idx, mult in enumerate((3, 5, 7, 11), start=1):
                code = f'rt.print("edit {{d}} = {{d}}\\n", .{{ {idx}, 10 * {mult} }});'
                last_edit_code = code
                rep, out, err, _, _, dt = self._run_cell(key, shell, iopub, code)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(out, f"edit {idx} = {10 * mult}\n")
                self.assertEqual(err, "")
                edit_timings.append(dt)
                self.assertLess(dt, 300.0, f"Edit {idx} exceeded 300 ms budget: {dt:.1f} ms")
            print(f"[Speed Budget] 4 live edits: {[round(t, 1) for t in edit_timings]} ms (all < 300 ms!)")

            # 4. Identical cell fast path (zero recompile -> sparse copy + dlopen + run only!)
            rep, out, _, _, _, dt_cached = self._run_cell(key, shell, iopub, last_edit_code)
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(out, "edit 4 = 110\n")
            self.assertLess(dt_cached, 30.0, f"Cached re-run too slow: {dt_cached:.1f} ms")
            print(f"[Cached Re-run] identical cell ok ({dt_cached:.1f} ms)")

            # 5. Rich display_data via rt.display
            rep, out, _, displays, _, dt_disp = self._run_cell(
                key,
                shell,
                iopub,
                'rt.display("text/html", "<b>Zig 0.17.1</b>");',
            )
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(len(displays), 1)
            self.assertEqual(displays[0]["data"]["text/html"], "<b>Zig 0.17.1</b>")
            print(f"[Display] rt.display text/html ok ({dt_disp:.1f} ms)")

            # 6. Persistent worker slots across multiple reloaded .so generations
            rep, out, _, _, _, dt_s1 = self._run_cell(
                key,
                shell,
                iopub,
                'const p = try rt.slotInit(i64, "acc", 10); p.* += 5; rt.print("{d}", .{p.*});',
            )
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(out, "15")

            rep, out, _, _, _, dt_s2 = self._run_cell(
                key,
                shell,
                iopub,
                'const p = try rt.slotInit(i64, "acc", 999); p.* += 27; rt.print("{d}", .{p.*});',
            )
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(out, "42")

            # Slot type mismatch returns ZigError without killing the worker!
            rep, _, _, _, _, dt_s3 = self._run_cell(
                key,
                shell,
                iopub,
                '_ = try rt.slot(f64, "acc");',
            )
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "ZigError")
            self.assertEqual(rep["evalue"], "SlotTypeMismatch")
            print(f"[Slots] persist 15 -> 42 + type-mismatch error ok ({dt_s1:.1f}, {dt_s2:.1f}, {dt_s3:.1f} ms)")

            # 7. External worker SIGKILL recovery!
            pid_code = 'rt.print("{d}", .{std.os.linux.getpid()});'
            rep, out_pid1, _, _, _, _ = self._run_cell(key, shell, iopub, pid_code)
            self.assertEqual(rep["status"], "ok")
            worker_pid1 = int(out_pid1.strip())

            # Kill worker directly from outside while idle!
            os.kill(worker_pid1, signal.SIGKILL)
            time.sleep(0.05)

            # Supervisor detects idle worker death via pipe EOF and transparently respawns on FIRST run!
            rep_k, out_k, _, _, _, dt_respawn = self._run_cell(key, shell, iopub, pid_code)
            self.assertEqual(rep_k["status"], "ok")
            worker_pid2 = int(out_k.strip())
            self.assertNotEqual(worker_pid1, worker_pid2)
            print(f"[Worker Kill Recovery] old worker pid={worker_pid1} killed -> auto-respawned pid={worker_pid2} ({dt_respawn:.1f} ms)")

            # 8. Compile error recovery keeps worker alive (same PID!)
            rep_bad, _, _, _, _, dt_err = self._run_cell(
                key,
                shell,
                iopub,
                '// line 1\nconst broken: u32 = "abc";\n_ = broken;\n',
            )
            self.assertEqual(rep_bad["status"], "error")
            self.assertEqual(rep_bad["ename"], "CompileError")
            self.assertIn("cell.zig:2:", rep_bad["evalue"])
            self.assertLess(dt_err, 300.0)

            rep_after, out_pid3, _, _, _, dt_rec = self._run_cell(key, shell, iopub, pid_code)
            self.assertEqual(rep_after["status"], "ok")
            self.assertEqual(int(out_pid3.strip()), worker_pid2)
            self.assertLess(dt_rec, 300.0)
            print(f"[Compile Error + Recovery] line 2 err ({dt_err:.1f} ms) -> recovered ({dt_rec:.1f} ms, same pid={worker_pid2})")

            # Clean shutdown
            _, sd_frames = make_jupyter_frames(key, "p3-sess", "shutdown_request", {"restart": False})
            control.send_multipart(sd_frames)
            _, sd_hdr, _, sd_cont = parse_jupyter_frames(key, control.recv_multipart())
            self.assertEqual(sd_hdr["msg_type"], "shutdown_reply")
            self.assertEqual(sd_cont["status"], "ok")

            rc = proc.wait(timeout=5.0)
            stderr_out = proc.stderr.read().decode(errors="replace") if proc.stderr else ""
            self.assertEqual(rc, 0, f"zigkernel stderr: {stderr_out}")
        finally:
            for p in peers:
                try:
                    p.close()
                except OSError:
                    pass
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3.0)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            tmpdir.cleanup()

    def test_no_hotreload_fallback_mode(self) -> None:
        tmpdir, proc, key, _, peers, _, iopub, shell, control = self._start_kernel(extra_args=["--no-hotreload"])
        try:
            rep, _, err, _, _, dt = self._run_cell(
                key,
                shell,
                iopub,
                'std.debug.print("fallback-ok\\n", .{});',
            )
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(err, "fallback-ok\n")
            print(f"\n[Fallback --no-hotreload] ok ({dt:.1f} ms)")

            _, sd_frames = make_jupyter_frames(key, "p3-sess", "shutdown_request", {"restart": False})
            control.send_multipart(sd_frames)
            _, sd_hdr, _, _ = parse_jupyter_frames(key, control.recv_multipart())
            self.assertEqual(sd_hdr["msg_type"], "shutdown_reply")
            rc = proc.wait(timeout=5.0)
            self.assertEqual(rc, 0)
        finally:
            for p in peers:
                try:
                    p.close()
                except OSError:
                    pass
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3.0)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            tmpdir.cleanup()


if __name__ == "__main__":
    unittest.main(verbosity=2)
