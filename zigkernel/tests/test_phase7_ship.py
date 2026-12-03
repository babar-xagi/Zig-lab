#!/usr/bin/env python3
"""Phase 7 Ship & Maintain test suite:
1. Zig version pinning & runtime refusal guard:
   - Reads pinned version from `zigkernel/.zig-version` (single source of truth)
   - `--check-zig` / `--doctor` accepts pinned `0.17.x`
   - Refuses unsupported Zig versions (`0.16.0`, `0.18.0`) on BOTH `--check-zig`
     AND full kernel startup with a clear actionable error message
   - Honors `--allow-unknown-zig` / `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` opt-out
   - Reports missing compiler binary cleanly
2. Golden error-line mapping table across ALL 8 cell execution shapes:
   - Standalone `pub fn main()` (line 4)
   - Wrapped single-line (line 1)
   - Wrapped multi-line (line 2 and line 5)
   - Active `prelude.zig` with 3 structs/fns + 2 live worker vars (line 3)
   - `%%time` cell magic (line 3)
   - `%%release safe` cell magic (line 3, zero `release/` prefix leak)
   - Stacked `%%time` + `%%release fast` (line 4)
3. Crash, external SIGKILL, and live interrupt recovery:
   - Worker panic preserves prelude declarations, marks live vars `.lost`, recovers
   - External SIGKILL of worker child auto-respawns transparently on next cell
   - Live infinite loop interrupted via `interrupt_request` recovers cleanly
"""

from __future__ import annotations

import json
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
ZIGKERNEL_DIR = TESTS_DIR.parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from test_phase1_protocol import (  # noqa: E402
    DEFAULT_EXE,
    ZmtpPeer,
    free_tcp_port,
    make_jupyter_frames,
    parse_jupyter_frames,
)


def _make_fake_zig(directory: Path, name: str, reported_version: str) -> Path:
    script = directory / name
    script.write_text(
        "#!/bin/sh\n"
        f'if [ "$1" = "version" ]; then echo "{reported_version}"; exit 0; fi\n'
        'echo "fake zig invoked unexpectedly: $*" >&2\n'
        "exit 1\n",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return script


class Phase7ShipTests(unittest.TestCase):
    exe_path: Path
    pinned_version: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")
        cls.pinned_version = (ZIGKERNEL_DIR / ".zig-version").read_text(encoding="utf-8").strip()

    def _start_kernel(self):
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "phase7-ship-secret-key"
        key = key_str.encode("utf-8")
        tmpdir = tempfile.TemporaryDirectory(prefix="zigkernel-p7-")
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

        proc = subprocess.Popen(
            [str(self.exe_path), str(conn_path)],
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
                    time.sleep(0.01)

        try:
            hb = connect_retry(ports["hb"], b"REQ")
            iopub = connect_retry(ports["iopub"], b"SUB")
            iopub.subscribe(b"")
            shell = connect_retry(ports["shell"], b"DEALER", b"p7-client")
            control = connect_retry(ports["control"], b"DEALER", b"p7-ctrl")
            time.sleep(0.05)
        except Exception:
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
            raise

        return tmpdir, proc, key, peers, hb, iopub, shell, control

    def _run_cell(self, key: bytes, shell: ZmtpPeer, iopub: ZmtpPeer, code: str):
        t0 = time.perf_counter()
        hdr_bytes, frames = make_jupyter_frames(
            key,
            "p7-sess",
            "execute_request",
            {"code": code, "silent": False, "store_history": True, "allow_stdin": False},
        )
        req_msg_id = json.loads(hdr_bytes)["msg_id"]
        shell.send_multipart(frames)

        _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
        self.assertEqual(rep_hdr["msg_type"], "execute_reply")

        stdout_parts: list[str] = []
        stderr_parts: list[str] = []
        results: list[dict] = []
        errors: list[dict] = []

        while True:
            _, hdr, parent, content = parse_jupyter_frames(key, iopub.recv_multipart())
            if parent.get("msg_id") != req_msg_id:
                continue
            mtype = hdr["msg_type"]
            if mtype == "stream":
                if content["name"] == "stdout":
                    stdout_parts.append(content["text"])
                else:
                    stderr_parts.append(content["text"])
            elif mtype == "execute_result":
                results.append(content)
            elif mtype == "error":
                errors.append(content)
            elif mtype == "status" and content.get("execution_state") == "idle":
                break

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return {
            "reply": rep_content,
            "stdout": "".join(stdout_parts),
            "stderr": "".join(stderr_parts),
            "results": results,
            "errors": errors,
            "elapsed_ms": elapsed_ms,
        }

    def _shutdown(self, key: bytes, control: ZmtpPeer, proc: subprocess.Popen, peers: list[ZmtpPeer], tmpdir):
        try:
            _, shut_frames = make_jupyter_frames(key, "p7-sess", "shutdown_request", {"restart": False})
            control.send_multipart(shut_frames)
            control.recv_multipart()
            proc.wait(timeout=5.0)
        finally:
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

    def test_1_version_pinning_and_runtime_guard(self) -> None:
        """Verify `.zig-version` pinning, `--check-zig`, and incompatible-version refusal."""
        # 1. `--version` matches 1.0.0 and `.zig-version`
        ver_out = subprocess.check_output([str(self.exe_path), "--version"], text=True)
        self.assertIn("zigkernel 1.0.0", ver_out)
        self.assertIn(f"Zig {self.pinned_version}", ver_out)

        # 2. `--check-zig` and `--doctor` succeed with real Zig 0.17.1
        for flag in ("--check-zig", "--doctor"):
            res = subprocess.run([str(self.exe_path), flag], capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, f"{flag} failed: {res.stderr}")
            self.assertIn("toolchain check OK", res.stdout)
            self.assertIn(self.pinned_version, res.stdout)

        with tempfile.TemporaryDirectory(prefix="zigkernel-verguard-") as td:
            td_path = Path(td)
            fake_old = _make_fake_zig(td_path, "zig-016", "0.16.0")
            fake_new = _make_fake_zig(td_path, "zig-018", "0.18.0-dev.123")
            fake_patch = _make_fake_zig(td_path, "zig-0179", "0.17.9")

            # 3. Compatible 0.17.x patch release is accepted
            ok_patch = subprocess.run(
                [str(self.exe_path), "--check-zig", "--zig", str(fake_patch)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(ok_patch.returncode, 0, ok_patch.stderr)
            self.assertIn("0.17.9", ok_patch.stdout)

            # 4. Incompatible versions refused on `--check-zig`
            for fake_exe, ver_str in ((fake_old, "0.16.0"), (fake_new, "0.18.0-dev.123")):
                bad = subprocess.run(
                    [str(self.exe_path), "--check-zig", "--zig", str(fake_exe)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(bad.returncode, 0)
                self.assertIn(f"Unsupported Zig version '{ver_str}'", bad.stderr)
                self.assertIn("0.17.x", bad.stderr)

            # 5. Incompatible version ALSO refused at kernel launch before binding sockets
            conn = td_path / "conn.json"
            conn.write_text("{}", encoding="utf-8")
            bad_launch = subprocess.run(
                [str(self.exe_path), "--zig", str(fake_old), str(conn)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_launch.returncode, 0)
            self.assertIn("Unsupported Zig version '0.16.0'", bad_launch.stderr)

            # 6. `--allow-unknown-zig` and `ZIGKERNEL_ALLOW_UNKNOWN_ZIG=1` allow opt-out
            opt_cli = subprocess.run(
                [str(self.exe_path), "--check-zig", "--allow-unknown-zig", "--zig", str(fake_old)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(opt_cli.returncode, 0, opt_cli.stderr)
            self.assertIn("0.16.0", opt_cli.stdout)

            env_opt = os.environ.copy()
            env_opt["ZIGKERNEL_ALLOW_UNKNOWN_ZIG"] = "1"
            opt_env = subprocess.run(
                [str(self.exe_path), "--check-zig", "--zig", str(fake_new)],
                capture_output=True,
                text=True,
                env=env_opt,
                check=False,
            )
            self.assertEqual(opt_env.returncode, 0, opt_env.stderr)

            # 7. Missing binary prints clear error
            missing = subprocess.run(
                [str(self.exe_path), "--check-zig", "--zig", str(td_path / "does-not-exist")],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("Failed to execute Zig compiler", missing.stderr)

        print(f"\n[Version Guard] pinned={self.pinned_version}, 0.17.9 ok, 0.16/0.18 refused, opt-out ok")

    def test_2_golden_error_line_mapping_matrix(self) -> None:
        """Verify exact golden `cell.zig:<line>:<col>:` remapping across all 8 cell shapes."""
        tmpdir, proc, key, peers, _hb, iopub, shell, control = self._start_kernel()
        try:
            # Warm up session with persisted declarations + live variables so prelude.zig is non-empty!
            r_setup = self._run_cell(
                key,
                shell,
                iopub,
                (
                    "const Vec2 = struct { x: f64, y: f64 };\n"
                    "const Box = struct { w: i32, h: i32 };\n"
                    "fn area(b: Box) i32 { return b.w * b.h; }\n"
                    "var v = Vec2{ .x = 3.0, .y = 4.0 };\n"
                    "var hits: i32 = 7;\n"
                ),
            )
            self.assertEqual(r_setup["reply"]["status"], "ok", r_setup)

            golden_cases = [
                (
                    "standalone_main_line4",
                    (
                        'const std = @import("std");\n'
                        "pub fn main() void {\n"
                        "    const ok: i32 = 1;\n"
                        '    const bad: i32 = "wrong";\n'
                        "    _ = ok;\n"
                        "    _ = bad;\n"
                        "}\n"
                    ),
                    4,
                ),
                (
                    "wrapped_single_line1",
                    'const x: i32 = "nope";',
                    1,
                ),
                (
                    "wrapped_multiline_line2",
                    'const a: i32 = 1;\nconst b: i32 = "bad2";\n_ = a + b;',
                    2,
                ),
                (
                    "wrapped_multiline_line5",
                    (
                        "// comment line 1\n"
                        "const a: i32 = 10;\n"
                        "const b: i32 = 20;\n"
                        "const c: i32 = a + b;\n"
                        'const d: i32 = "bad5";\n'
                        "_ = c + d;\n"
                    ),
                    5,
                ),
                (
                    "prelude_and_live_vars_line3",
                    (
                        "const b = Box{ .w = 2, .h = 5 };\n"
                        "hits += area(b);\n"
                        'const broken: i32 = "bad_with_prelude";\n'
                        "_ = broken;\n"
                    ),
                    3,
                ),
                (
                    "cell_magic_time_line3",
                    (
                        "%%time\n"
                        "const x: i32 = 1;\n"
                        'const y: i32 = "bad_time";\n'
                        "_ = x + y;\n"
                    ),
                    3,
                ),
                (
                    "cell_magic_release_safe_line3",
                    (
                        "%%release safe\n"
                        "const x: i32 = 1;\n"
                        'const y: i32 = "bad_release";\n'
                        "_ = x + y;\n"
                    ),
                    3,
                ),
                (
                    "stacked_time_and_release_fast_line4",
                    (
                        "%%time\n"
                        "%%release fast\n"
                        "const x: i32 = 1;\n"
                        'const y: i32 = "bad_stacked";\n'
                        "_ = x + y;\n"
                    ),
                    4,
                ),
            ]

            for name, code, expected_line in golden_cases:
                res = self._run_cell(key, shell, iopub, code)
                self.assertEqual(res["reply"]["status"], "error", f"{name}: expected CompileError")
                self.assertEqual(res["reply"]["ename"], "CompileError", name)
                evalue = res["reply"]["evalue"]
                tb_joined = "\n".join(res["reply"]["traceback"])
                # Must never leak internal `release/cell.zig` or generated wrapper filenames!
                self.assertNotIn("release/cell.zig", evalue, name)
                self.assertNotIn("release/cell.zig", tb_joined, name)
                self.assertRegex(
                    evalue,
                    rf"cell\.zig:{expected_line}:\d+:\s*error:",
                    f"{name}: expected cell.zig:{expected_line}:<col>: error, got: {evalue!r}",
                )

            # Session must still be completely healthy after all 8 compile errors!
            r_ok = self._run_cell(key, shell, iopub, "hits + area(Box{ .w = 3, .h = 4 })")
            self.assertEqual(r_ok["reply"]["status"], "ok", r_ok)
            self.assertEqual(r_ok["results"][0]["data"]["text/plain"], "19")
            print(f"[Golden Error Lines] {len(golden_cases)}/{len(golden_cases)} exact cell.zig:<line> matches ok")
        finally:
            self._shutdown(key, control, proc, peers, tmpdir)

    def test_3_crash_sigkill_and_interrupt_recovery(self) -> None:
        """Verify worker panic recovery, external SIGKILL respawn, and live interrupt recovery."""
        tmpdir, proc, key, peers, _hb, iopub, shell, control = self._start_kernel()
        try:
            # 1. Seed a persisted declaration + live variable
            r_init = self._run_cell(
                key,
                shell,
                iopub,
                "fn triple(n: i64) i64 { return n * 3; }\nvar acc: i64 = 10;\nacc",
            )
            self.assertEqual(r_init["reply"]["status"], "ok", r_init)
            self.assertEqual(r_init["results"][0]["data"]["text/plain"], "10")

            # 2. Trigger runtime panic in worker -> prelude survives, live var marked `.lost`
            r_panic = self._run_cell(key, shell, iopub, '@panic("phase7 boom");')
            self.assertEqual(r_panic["reply"]["status"], "error")
            self.assertEqual(r_panic["reply"]["ename"], "Panic")
            self.assertIn("phase7 boom", r_panic["reply"]["evalue"] + r_panic["stderr"])

            r_vars = self._run_cell(key, shell, iopub, "%vars")
            self.assertEqual(r_vars["reply"]["status"], "ok")
            self.assertIn("triple", r_vars["stdout"])
            self.assertIn("lost", r_vars["stdout"])

            # Declaration `triple` still works in newly respawned worker!
            r_after_panic = self._run_cell(key, shell, iopub, "triple(14)")
            self.assertEqual(r_after_panic["reply"]["status"], "ok", r_after_panic)
            self.assertEqual(r_after_panic["results"][0]["data"]["text/plain"], "42")

            # 3. Find and externally SIGKILL the isolated worker child process
            child_pids: list[int] = []
            for entry in Path("/proc").iterdir():
                if not entry.name.isdigit():
                    continue
                try:
                    cmdline = (entry / "cmdline").read_bytes()
                    stat_txt = (entry / "stat").read_text(encoding="utf-8", errors="ignore")
                    ppid = int(stat_txt.rsplit(")", 1)[1].split()[1])
                except (OSError, ValueError, IndexError):
                    continue
                if ppid == proc.pid and b"--worker" in cmdline:
                    child_pids.append(int(entry.name))
            self.assertEqual(len(child_pids), 1, f"Expected 1 worker child, found {child_pids}")
            os.kill(child_pids[0], signal.SIGKILL)
            time.sleep(0.08)

            # Next cell must auto-respawn worker transparently and succeed!
            r_respawn = self._run_cell(key, shell, iopub, "triple(7)")
            self.assertEqual(r_respawn["reply"]["status"], "ok", r_respawn)
            self.assertEqual(r_respawn["results"][0]["data"]["text/plain"], "21")

            # 4. Live infinite loop interrupted cleanly via `interrupt_request` on control channel
            loop_code = (
                "var spin: u64 = 0;\n"
                "while (true) : (spin +%= 1) {\n"
                "    std.mem.doNotOptimizeAway(&spin);\n"
                "}\n"
            )
            hdr_bytes, exec_frames = make_jupyter_frames(
                key,
                "p7-sess",
                "execute_request",
                {"code": loop_code, "silent": False, "store_history": True, "allow_stdin": False},
            )
            req_msg_id = json.loads(hdr_bytes)["msg_id"]
            shell.send_multipart(exec_frames)

            def send_interrupt():
                time.sleep(0.25)
                _, intr_frames = make_jupyter_frames(key, "p7-sess", "interrupt_request", {})
                control.send_multipart(intr_frames)
                _, intr_hdr, _, intr_content = parse_jupyter_frames(key, control.recv_multipart())
                self.assertEqual(intr_hdr["msg_type"], "interrupt_reply")
                self.assertEqual(intr_content["status"], "ok")

            intr_t = threading.Thread(target=send_interrupt, daemon=True)
            intr_t.start()

            _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
            intr_t.join(timeout=5.0)
            self.assertEqual(rep_hdr["msg_type"], "execute_reply")
            self.assertEqual(rep_content["status"], "error")
            self.assertEqual(rep_content["ename"], "KeyboardInterrupt")

            while True:
                _, hdr, parent, content = parse_jupyter_frames(key, iopub.recv_multipart())
                if parent.get("msg_id") == req_msg_id and hdr["msg_type"] == "status" and content.get("execution_state") == "idle":
                    break

            # Kernel recovers cleanly immediately after interrupt!
            r_post_intr = self._run_cell(key, shell, iopub, "triple(33)")
            self.assertEqual(r_post_intr["reply"]["status"], "ok", r_post_intr)
            self.assertEqual(r_post_intr["results"][0]["data"]["text/plain"], "99")
            print("[Recovery] panic + external SIGKILL respawn + live interrupt all recovered cleanly")
        finally:
            self._shutdown(key, control, proc, peers, tmpdir)


if __name__ == "__main__":
    unittest.main(verbosity=2)
