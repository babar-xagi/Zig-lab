#!/usr/bin/env python3
"""Phase 4 Session State end-to-end verification suite for `zigkernel`.

Verifies over live ZMTP 3.1 + Jupyter v5.5 sockets:
  - User's exact Cells A-D verbatim (persisted struct/fn declarations + live mutable `var`s)
  - Roadmap "Done when": struct in cell 1, variable in cell 2, used in cell 3,
    redefining struct invalidates dependent variables with a clear StaleVariableError,
    and re-initializing recovers cleanly
  - Transitive stale-variable invalidation & same-size struct field type change
  - Mixed cells (struct + fn + var + trailing expression), type-inferred `var`, runtime `const`
  - Expression echoing (`execute_result` / `Out[N]`) and `is_complete_request` on expressions/magics
  - Transactional rollback on broken declaration cells (never poisons `prelude.zig`)
  - Exact `cell.zig:2:` line mapping even with large accumulated `prelude.zig` + live vars
  - `%vars` and `%reset` session magics (zero-restart in-place slot clearing)
  - Worker crash recovery: `prelude.zig` declarations survive panic, live vars report lost cleanly,
    and panic traces strip internal `session.zig`/`worker.zig`/`start.zig` clutter
  - Steady-state edit-to-result speed budget (< 300 ms) with active session state
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from test_phase1_protocol import (
    DEFAULT_EXE,
    ZmtpPeer,
    free_tcp_port,
    make_jupyter_frames,
    parse_jupyter_frames,
)


class Phase4SessionStateTests(unittest.TestCase):
    exe_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")

    def _start_kernel(self):
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "phase4-session-secret-key"
        key = key_str.encode("utf-8")

        tmpdir = tempfile.TemporaryDirectory(prefix="zigkernel-p4-")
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
        shell = connect_retry(ports["shell"], b"DEALER", b"p4-shell")
        control = connect_retry(ports["control"], b"DEALER", b"p4-ctrl")
        time.sleep(0.05)

        return tmpdir, proc, key, peers, hb, iopub, shell, control

    def _stop_kernel(self, tmpdir, proc, key, peers, control) -> None:
        try:
            _, sd_frames = make_jupyter_frames(key, "p4-sess", "shutdown_request", {"restart": False})
            control.send_multipart(sd_frames)
            control.recv_multipart()
            rc = proc.wait(timeout=5.0)
            stderr_out = proc.stderr.read().decode(errors="replace") if proc.stderr else ""
            self.assertEqual(rc, 0, f"zigkernel exited {rc}, stderr: {stderr_out}")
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

    def _run_cell(
        self,
        key: bytes,
        shell: ZmtpPeer,
        iopub: ZmtpPeer,
        code: str,
    ) -> tuple[dict, str, str, list[dict], list[dict], float]:
        t0 = time.perf_counter()
        _, frames = make_jupyter_frames(
            key,
            "p4-sess",
            "execute_request",
            {"code": code, "silent": False, "store_history": True},
        )
        shell.send_multipart(frames)

        _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
        self.assertEqual(rep_hdr["msg_type"], "execute_reply")

        stdout_parts: list[str] = []
        stderr_parts: list[str] = []
        results: list[dict] = []
        errors: list[dict] = []
        while True:
            _, ihdr, _, icont = parse_jupyter_frames(key, iopub.recv_multipart())
            mtype = ihdr["msg_type"]
            if mtype == "stream":
                if icont["name"] == "stdout":
                    stdout_parts.append(icont["text"])
                else:
                    stderr_parts.append(icont["text"])
            elif mtype == "execute_result":
                results.append(icont)
            elif mtype == "error":
                errors.append(icont)
            elif mtype == "status" and icont["execution_state"] == "idle":
                break

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return rep_content, "".join(stdout_parts), "".join(stderr_parts), results, errors, elapsed_ms

    def _check_complete(self, key: bytes, shell: ZmtpPeer, iopub: ZmtpPeer, code: str) -> str:
        _, frames = make_jupyter_frames(key, "p4-sess", "is_complete_request", {"code": code})
        shell.send_multipart(frames)
        _, hdr, _, cont = parse_jupyter_frames(key, shell.recv_multipart())
        self.assertEqual(hdr["msg_type"], "is_complete_reply")
        for _ in range(2):
            iopub.recv_multipart()
        return cont["status"]

    def test_phase4_session_state_full_workflow(self) -> None:
        tmpdir, proc, key, peers, hb, iopub, shell, control = self._start_kernel()
        try:
            # 0. Completeness on Phase 4 magics & bare expressions
            self.assertEqual(self._check_complete(key, shell, iopub, "%vars"), "complete")
            self.assertEqual(self._check_complete(key, shell, iopub, "%reset"), "complete")
            self.assertEqual(self._check_complete(key, shell, iopub, "2 + 3"), "complete")
            self.assertEqual(self._check_complete(key, shell, iopub, "const x ="), "incomplete")

            # 1. User's exact Cell A (declarations only)
            cell_a = (
                "const Point = struct { x: f32, y: f32 };\n\n"
                "fn dist(p: Point) f32 {\n"
                "    return @sqrt(p.x * p.x + p.y * p.y);\n"
                "}"
            )
            rep, out, err, res, errs, dt_a = self._run_cell(key, shell, iopub, cell_a)
            self.assertEqual(rep["status"], "ok", f"Cell A failed: {rep}")
            self.assertEqual(res, [])
            self.assertEqual(errs, [])
            print(f"\n[Cell A] Point + dist persisted ({dt_a:.1f} ms)")

            # 2. User's exact Cell B (uses Cell A)
            cell_b = 'std.debug.print("dist = {d}\\n", .{dist(.{ .x = 3, .y = 4 })});'
            rep, out, err, res, errs, dt_b = self._run_cell(key, shell, iopub, cell_b)
            self.assertEqual(rep["status"], "ok", f"Cell B failed: {rep}")
            self.assertEqual(err, "dist = 5\n")
            self.assertEqual(res, [])
            print(f"[Cell B] dist = 5 ok ({dt_b:.1f} ms)")

            # 3. User's exact Cell C (variable) + Cell D run 3 times!
            cell_c = "var counter: i32 = 0;"
            rep, out, err, res, errs, dt_c = self._run_cell(key, shell, iopub, cell_c)
            self.assertEqual(rep["status"], "ok", f"Cell C failed: {rep}")
            print(f"[Cell C] var counter: i32 = 0 ok ({dt_c:.1f} ms)")

            cell_d = 'counter += 1;\nstd.debug.print("counter = {d}\\n", .{counter});'
            d_times: list[float] = []
            for expected in (1, 2, 3):
                rep, out, err, res, errs, dt_d = self._run_cell(key, shell, iopub, cell_d)
                self.assertEqual(rep["status"], "ok", f"Cell D run {expected} failed: {rep}")
                self.assertEqual(err, f"counter = {expected}\n")
                d_times.append(dt_d)
            print(f"[Cell D x3] counter 1->2->3 ok ({[round(t, 1) for t in d_times]} ms)")

            # 4. Roadmap "Done when": struct + var + expression echo + redefine -> stale error -> recovery
            rep, _, _, _, _, dt_p1 = self._run_cell(key, shell, iopub, "var p = Point{ .x = 3, .y = 4 };")
            self.assertEqual(rep["status"], "ok", f"var p failed: {rep}")

            rep, _, _, res, _, dt_p2 = self._run_cell(key, shell, iopub, "dist(p)")
            self.assertEqual(rep["status"], "ok", f"dist(p) failed: {rep}")
            self.assertEqual(len(res), 1)
            self.assertEqual(res[0]["data"]["text/plain"], "5")
            self.assertEqual(res[0]["execution_count"], rep["execution_count"])

            # Redefine Point with an extra field z!
            rep, _, _, _, _, dt_redef = self._run_cell(
                key,
                shell,
                iopub,
                "const Point = struct { x: f32, y: f32, z: f32 };",
            )
            self.assertEqual(rep["status"], "ok", f"redefine Point failed: {rep}")

            # Using old variable p must now fail cleanly with StaleVariableError!
            rep, _, _, _, errs, dt_stale = self._run_cell(key, shell, iopub, "p.x")
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "StaleVariableError")
            self.assertIn("p", rep["evalue"])
            self.assertIn("Point", rep["evalue"])
            self.assertEqual(len(errs), 1)

            # Re-initializing p with the new 3D Point recovers cleanly!
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "var p = Point{ .x = 1, .y = 2, .z = 3 };")
            self.assertEqual(rep["status"], "ok", f"re-init p failed: {rep}")
            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "p.z")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "3")
            print(
                f"[Struct Redefine + Stale] init={dt_p1:.1f}ms, echo={dt_p2:.1f}ms, "
                f"redef={dt_redef:.1f}ms, stale_check={dt_stale:.1f}ms -> recovered ok"
            )

            # 5. Transitive stale invalidation + same-size struct field type change (f32 -> i32)
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "const Segment = struct { a: Point, b: Point };")
            self.assertEqual(rep["status"], "ok")
            rep, _, _, _, _, _ = self._run_cell(
                key,
                shell,
                iopub,
                "var seg = Segment{ .a = p, .b = Point{ .x = 4, .y = 5, .z = 6 } };",
            )
            self.assertEqual(rep["status"], "ok")
            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "seg.b.z")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "6")

            # Change Point field types from f32 to i32 (exact same 12-byte size!)
            rep, _, _, _, _, _ = self._run_cell(
                key,
                shell,
                iopub,
                "const Point = struct { x: i32, y: i32, z: i32 };",
            )
            self.assertEqual(rep["status"], "ok")
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "seg.a.x")
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "StaleVariableError")
            self.assertIn("seg", rep["evalue"])
            print(f"[Transitive + Same-Size Stale] ok: {rep['evalue']}")

            # 6. Type-inferred var (`comptime_int -> i64`), runtime `const`, mixed cell, and expression echoing
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "var n = 10;")
            self.assertEqual(rep["status"], "ok", f"var n = 10 failed: {rep}")
            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "n += 5;\nn")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "15")

            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "const doubled = n * 2;")
            self.assertEqual(rep["status"], "ok", f"runtime const failed: {rep}")
            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "doubled")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "30")

            mixed_cell = (
                "const Box = struct { val: i64 };\n"
                "fn unbox(b: Box) i64 { return b.val * 3; }\n"
                "var b = Box{ .val = 7 };\n"
                "unbox(b)"
            )
            rep, _, _, res, _, dt_mix = self._run_cell(key, shell, iopub, mixed_cell)
            self.assertEqual(rep["status"], "ok", f"mixed cell failed: {rep}")
            self.assertEqual(res[0]["data"]["text/plain"], "21")

            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "b.val += 3;\nunbox(b)")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "30")

            # Expression echo formats: integer, string, multi-line local const + expr, struct literal
            for expr, expected in (
                ("2 + 3", "5"),
                ('"hello"', '"hello"'),
                ("const tmp = 6;\ntmp * 7", "42"),
            ):
                rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, expr)
                self.assertEqual(rep["status"], "ok", f"expr {expr!r} failed: {rep}")
                self.assertEqual(len(res), 1)
                self.assertEqual(res[0]["data"]["text/plain"], expected)

            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "Point{ .x = 1, .y = 2, .z = 3 }")
            self.assertEqual(rep["status"], "ok", f"struct literal echo failed: {rep}")
            self.assertEqual(len(res), 1)
            self.assertIn(".x = 1", res[0]["data"]["text/plain"])
            print(f"[Mixed + Inferred + RuntimeConst + Echo] ok (mixed={dt_mix:.1f} ms)")

            # 7. Transactional rollback on compile error + exact line mapping with active prelude
            rep, _, _, _, _, dt_bad_decl = self._run_cell(
                key,
                shell,
                iopub,
                'fn broken() i32 { return "not-an-int"; }',
            )
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "CompileError")

            # Subsequent cell MUST succeed cleanly (broken decl rolled back!)
            rep, _, _, res, _, dt_after_bad = self._run_cell(key, shell, iopub, "doubled + 1")
            self.assertEqual(rep["status"], "ok", f"rollback failed: {rep}")
            self.assertEqual(res[0]["data"]["text/plain"], "31")

            # Wrapped compile error on user line 2 with full prelude & live vars
            rep, _, _, _, _, dt_lmap = self._run_cell(
                key,
                shell,
                iopub,
                '// user line 1\nconst bad_line: i32 = "wrong";\n_ = bad_line;\n',
            )
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "CompileError")
            self.assertIn("cell.zig:2:", rep["evalue"])
            print(
                f"[Rollback + LineMap] bad_decl={dt_bad_decl:.1f}ms, recovered={dt_after_bad:.1f}ms, "
                f"line2={dt_lmap:.1f}ms ({rep['evalue']})"
            )

            # 8. Steady-state edit speed budget with active prelude & live session variables
            edit_times: list[float] = []
            for k in (100, 200, 300):
                rep, _, _, res, _, dt_edit = self._run_cell(key, shell, iopub, f"n + doubled + {k}")
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(res[0]["data"]["text/plain"], str(15 + 30 + k))
                self.assertLess(dt_edit, 300.0, f"Stateful edit took {dt_edit:.1f} ms (> 300 ms budget)")
                edit_times.append(dt_edit)
            print(f"[Stateful Edit Budget] 3 edits: {[round(t, 1) for t in edit_times]} ms (all < 300 ms!)")

            # 9. %vars and %reset magics (including leading `//` comments referencing stale vars!)
            rep, out, _, _, _, dt_vars = self._run_cell(
                key,
                shell,
                iopub,
                "// Inspect session state (`seg` is stale)\n%vars",
            )
            self.assertEqual(rep["status"], "ok", f"commented %vars failed: {rep}")
            for sym in ("Point", "dist", "Box", "unbox", "counter", "n", "doubled", "b", "[stale:"):
                self.assertIn(sym, out, f"%vars output missing {sym!r}:\n{out}")

            rep, out, _, _, _, dt_reset = self._run_cell(
                key,
                shell,
                iopub,
                "// Reset all session state\n%reset",
            )
            self.assertEqual(rep["status"], "ok", f"commented %reset failed: {rep}")
            self.assertIn("Session reset", out)
            self.assertLess(dt_reset, 50.0, f"%reset should be instant, took {dt_reset:.1f} ms")

            rep, out, _, _, _, _ = self._run_cell(key, shell, iopub, "%vars")
            self.assertIn("No persisted declarations or variables", out)

            # Referencing old `counter` after %reset must now fail with CompileError
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "counter + 1")
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "CompileError")
            print(f"[Magics %vars / %reset] ok (vars={dt_vars:.1f}ms, reset={dt_reset:.1f}ms)")

            # 10. Worker panic preserves prelude.zig decls, marks live vars lost, and produces clean trace
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "fn triple(x: i32) i32 { return x * 3; }")
            self.assertEqual(rep["status"], "ok")
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "var alive: i32 = 9;")
            self.assertEqual(rep["status"], "ok")

            panic_cell = (
                "const arr = [_]u8{ 1, 2, 3 };\n"
                "var idx: usize = 5;\n"
                "_ = &idx;\n"
                'std.debug.print("{d}\\n", .{arr[idx]});\n'
            )
            rep, _, err, _, _, dt_panic = self._run_cell(key, shell, iopub, panic_cell)
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "Panic")
            self.assertIn("index out of bounds", rep["evalue"])
            # Clean panic trace: no internal harness noise or /dev/shm paths!
            self.assertNotIn("/dev/shm/", err)
            self.assertNotIn("session.zig:", err)
            self.assertNotIn("worker.zig:", err)
            self.assertNotIn("start.zig:", err)

            # prelude.zig declaration `triple` MUST still work right after panic!
            rep, _, _, res, _, dt_post_decl = self._run_cell(key, shell, iopub, "triple(4)")
            self.assertEqual(rep["status"], "ok", f"decl lost after panic: {rep}")
            self.assertEqual(res[0]["data"]["text/plain"], "12")

            # Live var `alive` must give clear StaleVariableError ("worker restarted")!
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "alive + 1")
            self.assertEqual(rep["status"], "error")
            self.assertEqual(rep["ename"], "StaleVariableError")
            self.assertIn("worker restarted", rep["evalue"])

            # Re-initializing `alive` works cleanly!
            rep, _, _, _, _, _ = self._run_cell(key, shell, iopub, "var alive: i32 = 100;")
            self.assertEqual(rep["status"], "ok")
            rep, _, _, res, _, _ = self._run_cell(key, shell, iopub, "alive + triple(1)")
            self.assertEqual(rep["status"], "ok")
            self.assertEqual(res[0]["data"]["text/plain"], "103")
            print(f"[Panic + Decl Survival + Clean Trace] panic={dt_panic:.1f}ms, post-decl={dt_post_decl:.1f}ms ok")
        finally:
            self._stop_kernel(tmpdir, proc, key, peers, control)


if __name__ == "__main__":
    unittest.main(verbosity=2)
