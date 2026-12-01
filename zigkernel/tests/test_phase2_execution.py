#!/usr/bin/env python3
"""Phase 2 end-to-end Zig execution test suite (Cells 1-9, wrapped cells, panics, interrupts)."""

from __future__ import annotations

import json
import os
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

CELL_1 = """\
const std = @import("std");

pub fn main() void {
    std.debug.print("Hello from a Zig cell!\\n", .{});
}
"""

CELL_2 = """\
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    try w.interface.print("2 + 3 = {d}\\n", .{2 + 3});
    try w.interface.flush();
}
"""

CELL_3 = """\
const std = @import("std");

const Point = struct {
    x: f32,
    y: f32,

    fn dist(self: Point) f32 {
        return @sqrt(self.x * self.x + self.y * self.y);
    }
};

const Color = enum { red, green, blue };

fn divide(a: i32, b: i32) !i32 {
    if (b == 0) return error.DivideByZero;
    return @divTrunc(a, b);
}

pub fn main() !void {
    const p = Point{ .x = 3, .y = 4 };
    std.debug.print("distance = {d}\\n", .{p.dist()});

    const c: Color = .green;
    switch (c) {
        .red => std.debug.print("red\\n", .{}),
        .green => std.debug.print("green\\n", .{}),
        .blue => std.debug.print("blue\\n", .{}),
    }

    std.debug.print("10 / 2 = {d}\\n", .{try divide(10, 2)});

    const r = divide(1, 0) catch |err| blk: {
        std.debug.print("caught: {s}\\n", .{@errorName(err)});
        break :blk -1;
    };
    std.debug.print("r = {d}\\n", .{r});

    var sum: usize = 0;
    for (1..11) |i| sum += i;
    std.debug.print("sum 1..10 = {d}\\n", .{sum});
}
"""

CELL_4 = """\
const std = @import("std");

pub fn main() void {
    const x: i32 = "not a number";
    std.debug.print("{d}\\n", .{x});
}
"""

CELL_5 = """\
const std = @import("std");

pub fn main() !void {
    std.debug.print("about to fail...\\n", .{});
    return error.SomethingWentWrong;
}
"""

CELL_6 = """\
const std = @import("std");

pub fn main() void {
    const data = [_]u8{ 1, 2, 3 };
    var i: usize = 5;
    _ = &i; // stops the compiler from catching this at compile time
    std.debug.print("value = {d}\\n", .{data[i]});
}
"""

CELL_7 = """\
const std = @import("std");

pub fn main() void {
    var n: u64 = 0;
    while (true) {
        n +%= 1;
        if (n % 1_000_000_000 == 0) std.debug.print("still running: {d}\\n", .{n});
    }
}
"""

CELL_8_TEMPLATE = """\
const std = @import("std");

pub fn main() void {{
    var count: u32 = 0;
    var n: u32 = 2;
    while (n < {limit}) : (n += 1) {{
        var is_prime = true;
        var d: u32 = 2;
        while (d * d <= n) : (d += 1) {{
            if (n % d == 0) {{
                is_prime = false;
                break;
            }}
        }}
        if (is_prime) count += 1;
    }}
    std.debug.print("primes below {limit_plain}: {{d}}\\n", .{{count}});
}}
"""

CELL_9 = """\
const std = @import("std");

fn fib(n: u32) u64 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

pub fn main() void {
    const early = comptime fib(10);
    std.debug.print("fib(10) at compile time = {d}\\n", .{early});
    std.debug.print("fib(30) at run time = {d}\\n", .{fib(30)});
}
"""

CELL_A = """\
const Point = struct { x: f32, y: f32 };

fn dist(p: Point) f32 {
    return @sqrt(p.x * p.x + p.y * p.y);
}
"""

CELL_C = "var counter: i32 = 0;\n"


class Phase2ExecutionTests(unittest.TestCase):
    exe_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")

    def test_all_9_cells_plus_wrapped_and_recovery(self) -> None:
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "phase2-python-secret-key"
        key = key_str.encode("utf-8")

        with tempfile.TemporaryDirectory(prefix="zigkernel-p2-") as tmp:
            conn_path = Path(tmp) / "connection.json"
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
            try:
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
                shell = connect_retry(ports["shell"], b"DEALER", b"p2-shell")
                control = connect_retry(ports["control"], b"DEALER", b"p2-ctrl")
                time.sleep(0.05)

                def run_cell(code: str) -> tuple[dict, str, str, list[dict], float]:
                    t0 = time.perf_counter()
                    hdr_bytes, frames = make_jupyter_frames(
                        key,
                        "p2-sess",
                        "execute_request",
                        {"code": code, "silent": False, "store_history": True},
                    )
                    req_msg_id = json.loads(hdr_bytes)["msg_id"]
                    shell.send_multipart(frames)

                    _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
                    self.assertEqual(rep_hdr["msg_type"], "execute_reply")

                    stdout_parts: list[str] = []
                    stderr_parts: list[str] = []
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
                        elif mtype == "error":
                            errors.append(icont)
                        elif mtype == "status" and icont["execution_state"] == "idle":
                            break

                    elapsed_ms = (time.perf_counter() - t0) * 1000.0
                    return rep_content, "".join(stdout_parts), "".join(stderr_parts), errors, elapsed_ms

                # Cell 1: hello via stderr
                rep, out, err, errs, dt = run_cell(CELL_1)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(out, "")
                self.assertEqual(err, "Hello from a Zig cell!\n")
                self.assertEqual(errs, [])
                print(f"\n[Cell 1] ok ({dt:.1f} ms)")

                # Cell 2: hello via stdout (Zig 0.16/0.17 std.Io.File.stdout().writer)
                rep, out, err, errs, dt = run_cell(CELL_2)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(out, "2 + 3 = 5\n")
                self.assertEqual(err, "")
                self.assertEqual(errs, [])
                print(f"[Cell 2] ok ({dt:.1f} ms)")

                # Cell 3: structs, enums, error unions, ranges
                rep, out, err, errs, dt = run_cell(CELL_3)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(
                    err,
                    "distance = 5\ngreen\n10 / 2 = 5\ncaught: DivideByZero\nr = -1\nsum 1..10 = 55\n",
                )
                print(f"[Cell 3] ok ({dt:.1f} ms)")

                # Cell 4: compile error mapped to line 4, no temp dir path leaked
                rep, out, err, errs, dt = run_cell(CELL_4)
                self.assertEqual(rep["status"], "error")
                self.assertEqual(rep["ename"], "CompileError")
                self.assertIn("cell.zig:4:", rep["evalue"])
                self.assertNotIn("/dev/shm/", rep["evalue"])
                self.assertNotIn("/tmp/", rep["evalue"])
                self.assertEqual(len(errs), 1)
                self.assertIn("cell.zig:4:", errs[0]["evalue"])
                print(f"[Cell 4] expected CompileError on line 4 ({dt:.1f} ms): {rep['evalue']}")

                # Cell 5: returned error
                rep, out, err, errs, dt = run_cell(CELL_5)
                self.assertEqual(rep["status"], "error")
                self.assertEqual(rep["ename"], "ZigError")
                self.assertIn("SomethingWentWrong", rep["evalue"])
                self.assertIn("about to fail...\n", err)
                self.assertIn("error: SomethingWentWrong", err)
                self.assertNotIn("/dev/shm/", err)
                print(f"[Cell 5] expected ZigError ({dt:.1f} ms): {rep['evalue']}")

                # Cell 6: runtime panic (kernel MUST survive!)
                rep, out, err, errs, dt = run_cell(CELL_6)
                self.assertEqual(rep["status"], "error")
                self.assertEqual(rep["ename"], "Panic")
                self.assertIn("index out of bounds", rep["evalue"])
                self.assertIn("index out of bounds", err)
                self.assertNotIn("/dev/shm/", err)
                print(f"[Cell 6] expected Panic ({dt:.1f} ms): {rep['evalue']}")

                # Verify kernel survived Cell 6 panic!
                hb.send_multipart([b"", b"post-panic-hb"])
                self.assertEqual(hb.recv_multipart(), [b"", b"post-panic-hb"])
                rep, out, err, errs, dt = run_cell('std.debug.print("survived-panic\\n", .{});')
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(err, "survived-panic\n")
                print(f"[Post-Cell 6] wrapped cell ok ({dt:.1f} ms)")

                # Cell 7: infinite loop interrupted live via control channel
                t0 = time.perf_counter()
                hdr7, frames7 = make_jupyter_frames(
                    key,
                    "p2-sess",
                    "execute_request",
                    {"code": CELL_7, "silent": False, "store_history": True},
                )
                msg7_id = json.loads(hdr7)["msg_id"]
                shell.send_multipart(frames7)

                saw_live_tick = False
                while True:
                    _, ihdr, iparent, icont = parse_jupyter_frames(key, iopub.recv_multipart())
                    if iparent.get("msg_id") == msg7_id and ihdr["msg_type"] == "stream":
                        if "still running:" in icont["text"]:
                            saw_live_tick = True
                            break
                self.assertTrue(saw_live_tick)

                t_intr = time.perf_counter()
                _, intr_frames = make_jupyter_frames(key, "p2-sess", "interrupt_request", {})
                control.send_multipart(intr_frames)
                _, ihdr_rep, _, icont_rep = parse_jupyter_frames(key, control.recv_multipart())
                self.assertEqual(ihdr_rep["msg_type"], "interrupt_reply")
                self.assertEqual(icont_rep["status"], "ok")

                _, rep7_hdr, _, rep7 = parse_jupyter_frames(key, shell.recv_multipart())
                intr_stop_ms = (time.perf_counter() - t_intr) * 1000.0
                self.assertEqual(rep7_hdr["msg_type"], "execute_reply")
                self.assertEqual(rep7["status"], "error")
                self.assertEqual(rep7["ename"], "KeyboardInterrupt")

                # Drain remaining IOPub messages until Cell 7 hits idle
                saw_intr_err = False
                while True:
                    _, ihdr, iparent, icont = parse_jupyter_frames(key, iopub.recv_multipart())
                    if iparent.get("msg_id") != msg7_id:
                        continue
                    if ihdr["msg_type"] == "error" and icont["ename"] == "KeyboardInterrupt":
                        saw_intr_err = True
                    elif ihdr["msg_type"] == "status" and icont["execution_state"] == "idle":
                        break
                self.assertTrue(saw_intr_err)
                print(
                    f"[Cell 7] interrupted cleanly (stop latency={intr_stop_ms:.1f} ms, total={(time.perf_counter() - t0) * 1000.0:.1f} ms)"
                )

                # Verify kernel survived interrupt!
                rep, out, err, errs, dt = run_cell('std.debug.print("survived-interrupt\\n", .{});')
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(err, "survived-interrupt\n")

                # Cell 8: speed test (200_000 -> edit -> 300_000)
                cell8_a = CELL_8_TEMPLATE.format(limit="200_000", limit_plain="200000")
                rep, out, err, errs, dt8a = run_cell(cell8_a)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(err, "primes below 200000: 17984\n")

                cell8_b = CELL_8_TEMPLATE.format(limit="300_000", limit_plain="300000")
                rep, out, err, errs, dt8b = run_cell(cell8_b)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(err, "primes below 300000: 25997\n")
                print(f"[Cell 8] 200k ok ({dt8a:.1f} ms), edited 300k ok ({dt8b:.1f} ms)")

                # Cell 9: comptime fib(10) and runtime fib(30)
                rep, out, err, errs, dt = run_cell(CELL_9)
                self.assertEqual(rep["status"], "ok")
                self.assertEqual(err, "fib(10) at compile time = 55\nfib(30) at run time = 832040\n")
                print(f"[Cell 9] ok ({dt:.1f} ms)")

                # Wrapped body compile error maps user line 2 accurately (header_lines = 2 subtracted)
                rep, out, err, errs, dt = run_cell('// line 1\nconst bad: i32 = "oops";\n_ = bad;\n')
                self.assertEqual(rep["status"], "error")
                self.assertEqual(rep["ename"], "CompileError")
                self.assertIn("cell.zig:2:", rep["evalue"])
                print(f"[Wrapped line map] ok ({dt:.1f} ms): {rep['evalue']}")

                # Declarations-only cells (Cell A & Cell C) compile cleanly without missing-main error
                rep_a, _, _, _, dt_a = run_cell(CELL_A)
                self.assertEqual(rep_a["status"], "ok")
                rep_c, _, _, _, dt_c = run_cell(CELL_C)
                self.assertEqual(rep_c["status"], "ok")
                print(f"[Declarations-only Cell A & C] ok ({dt_a:.1f} ms, {dt_c:.1f} ms)")

                # Clean shutdown
                _, sd_frames = make_jupyter_frames(key, "p2-sess", "shutdown_request", {"restart": False})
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
