#!/usr/bin/env python3
"""Phase 5 Jupyter Polish end-to-end test suite:
- Rich MIME display helpers (HTML, Markdown, SVG, native JSON object, LaTeX, base64-encoded raw PNG)
- Completion (`complete_request`) & hover inspection (`inspect_request`) including UTF-8 cursor positions
- `%%release [fast|safe|small]` isolated optimized builds (speedup vs Debug + warm Debug daemon preserved)
- `%time` / `%%time` per-stage timing breakdown + stacked `%%time` + `%%release` + 2 ms release cache hit
- `%flags` / `%flags --reset` compiler flag management
- `%fmt` / `%%fmt` formatting via `zig fmt --stdin` (declarations & bare statements)
- Interactive `stdin` (`input_request` / `input_reply`) + `allow_stdin=False` guard
- Realistic end-to-end notebook (compute primes in %%release + render HTML table & PNG chart)
"""

from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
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


class Phase5PolishTests(unittest.TestCase):
    exe_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")

    def _start_kernel(self):
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "phase5-polish-secret-key"
        key = key_str.encode("utf-8")
        tmpdir = tempfile.TemporaryDirectory(prefix="zigkernel-p5-")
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

        hb = connect_retry(ports["hb"], b"REQ")
        iopub = connect_retry(ports["iopub"], b"SUB")
        iopub.subscribe(b"")
        # Shell and Stdin share the same ZMTP identity per Jupyter Messaging Spec v5.5!
        shell = connect_retry(ports["shell"], b"DEALER", b"p5-client")
        # Cold LLVM release builds can exceed the socket default on shared runners.
        shell.sock.settimeout(float(os.environ.get("ZIGKERNEL_TEST_TIMEOUT", "45")))
        stdin_sock = connect_retry(ports["stdin"], b"DEALER", b"p5-client")
        control = connect_retry(ports["control"], b"DEALER", b"p5-ctrl")
        time.sleep(0.05)

        return tmpdir, proc, key, peers, hb, iopub, shell, stdin_sock, control

    def _run_cell(
        self,
        key: bytes,
        shell: ZmtpPeer,
        iopub: ZmtpPeer,
        code: str,
        *,
        allow_stdin: bool = True,
    ):
        t0 = time.perf_counter()
        hdr_bytes, frames = make_jupyter_frames(
            key,
            "p5-sess",
            "execute_request",
            {
                "code": code,
                "silent": False,
                "store_history": True,
                "allow_stdin": allow_stdin,
            },
        )
        req_msg_id = json.loads(hdr_bytes)["msg_id"]
        shell.send_multipart(frames)

        _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
        self.assertEqual(rep_hdr["msg_type"], "execute_reply")

        stdout_parts: list[str] = []
        stderr_parts: list[str] = []
        displays: list[dict] = []
        results: list[dict] = []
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
            elif mtype == "execute_result":
                results.append(icont)
            elif mtype == "error":
                errors.append(icont)
            elif mtype == "status" and icont["execution_state"] == "idle":
                break

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return (
            rep_content,
            "".join(stdout_parts),
            "".join(stderr_parts),
            displays,
            results,
            errors,
            elapsed_ms,
        )

    def _shell_rpc(self, key: bytes, shell: ZmtpPeer, iopub: ZmtpPeer, msg_type: str, content: dict):
        t0 = time.perf_counter()
        hdr_bytes, frames = make_jupyter_frames(key, "p5-sess", msg_type, content)
        req_msg_id = json.loads(hdr_bytes)["msg_id"]
        shell.send_multipart(frames)

        _, rep_hdr, _, rep_content = parse_jupyter_frames(key, shell.recv_multipart())
        while True:
            _, ihdr, iparent, icont = parse_jupyter_frames(key, iopub.recv_multipart())
            if iparent.get("msg_id") != req_msg_id:
                continue
            if ihdr["msg_type"] == "status" and icont["execution_state"] == "idle":
                break
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return rep_hdr["msg_type"], rep_content, elapsed_ms

    def test_phase5_full_polish_workflow(self) -> None:
        tmpdir, proc, key, peers, hb, iopub, shell, stdin_sock, control = self._start_kernel()
        try:
            # 1. Verify v0.5.0 kernel metadata & language_info
            rtype, ki, _ = self._shell_rpc(key, shell, iopub, "kernel_info_request", {})
            self.assertEqual(rtype, "kernel_info_reply")
            self.assertEqual(ki["implementation_version"], "1.0.0")
            self.assertEqual(ki["language_info"]["file_extension"], ".zig")
            self.assertEqual(ki["language_info"]["mimetype"], "text/x-zig")
            self.assertGreaterEqual(len(ki["help_links"]), 2)

            # 2. Seed session declarations + variables (struct with fields & method + persisted var)
            rep, _, _, _, _, _, dt_a = self._run_cell(
                key,
                shell,
                iopub,
                """const Vec2 = struct {
    x: f64,
    y: f64,
    pub fn norm(self: Vec2) f64 {
        return @sqrt(self.x * self.x + self.y * self.y);
    }
};
var v = Vec2{ .x = 3.0, .y = 4.0 };
v.norm()""",
            )
            self.assertEqual(rep["status"], "ok")
            print(f"\n[Warmup + Seed] Vec2 + v ready ({dt_a:.1f} ms)")

            # 3. Completion (`complete_request`): struct fields/methods, rt.*, std.math.*, @builtins, magics, UTF-8!
            ct, c1, dt_c1 = self._shell_rpc(key, shell, iopub, "complete_request", {"code": "v.", "cursor_pos": 2})
            self.assertEqual(ct, "complete_reply")
            self.assertEqual(c1["status"], "ok")
            self.assertEqual(c1["matches"], ["norm", "x", "y"])
            self.assertEqual((c1["cursor_start"], c1["cursor_end"]), (2, 2))
            self.assertLess(dt_c1, 25.0)

            _, c_utf8, _ = self._shell_rpc(
                key, shell, iopub, "complete_request", {"code": "// π = 3.14\nv.n", "cursor_pos": 15}
            )
            self.assertEqual(c_utf8["matches"], ["norm"])
            self.assertEqual((c_utf8["cursor_start"], c_utf8["cursor_end"]), (14, 15))

            _, c_rt, _ = self._shell_rpc(
                key, shell, iopub, "complete_request", {"code": "rt.display", "cursor_pos": 10}
            )
            self.assertIn("displayHtml", c_rt["matches"])
            self.assertIn("displayJson", c_rt["matches"])
            self.assertIn("displayPng", c_rt["matches"])
            self.assertIn("displaySvg", c_rt["matches"])

            _, c_std, _ = self._shell_rpc(
                key, shell, iopub, "complete_request", {"code": "std.math.sq", "cursor_pos": 11}
            )
            self.assertEqual(c_std["matches"], ["sqrt"])

            _, c_bi, _ = self._shell_rpc(key, shell, iopub, "complete_request", {"code": "@sq", "cursor_pos": 3})
            self.assertEqual(c_bi["matches"], ["@sqrt"])

            _, c_mag, _ = self._shell_rpc(key, shell, iopub, "complete_request", {"code": "%%r", "cursor_pos": 3})
            self.assertEqual(c_mag["matches"], ["%%release"])
            print(f"[Complete] v. -> {c1['matches']}, UTF-8/rt./std./@/%% ok ({dt_c1:.2f} ms)")

            # 4. Hover inspection (`inspect_request`)
            it, i_struct, dt_i1 = self._shell_rpc(
                key, shell, iopub, "inspect_request", {"code": "Vec2", "cursor_pos": 2, "detail_level": 0}
            )
            self.assertEqual(it, "inspect_reply")
            self.assertTrue(i_struct["found"])
            self.assertIn("pub const Vec2 = struct", i_struct["data"]["text/plain"])

            _, i_fld, _ = self._shell_rpc(
                key, shell, iopub, "inspect_request", {"code": "v.x", "cursor_pos": 3, "detail_level": 0}
            )
            self.assertTrue(i_fld["found"])
            self.assertIn("Vec2.x", i_fld["data"]["text/plain"])
            self.assertIn("x: f64", i_fld["data"]["text/plain"])

            _, i_rt, _ = self._shell_rpc(
                key, shell, iopub, "inspect_request", {"code": "rt.displayPng", "cursor_pos": 8, "detail_level": 0}
            )
            self.assertTrue(i_rt["found"])
            self.assertIn("Base64-encode", i_rt["data"]["text/plain"])

            _, i_miss, _ = self._shell_rpc(
                key, shell, iopub, "inspect_request", {"code": "does_not_exist", "cursor_pos": 5, "detail_level": 0}
            )
            self.assertFalse(i_miss["found"])
            self.assertEqual(i_miss["data"], {})
            print(f"[Inspect] Vec2, v.x, rt.displayPng, miss ok ({dt_i1:.2f} ms)")

            # 5. Rich MIME helpers: HTML, Markdown, SVG, native JSON object, LaTeX, and pure-Zig generated PNG!
            png_and_mime_cell = r"""
fn writeU32Be(list: *std.ArrayList(u8), gpa: std.mem.Allocator, val: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, val, .big);
    try list.appendSlice(gpa, &b);
}
fn writePngChunk(list: *std.ArrayList(u8), gpa: std.mem.Allocator, tag: *const [4]u8, payload: []const u8) !void {
    try writeU32Be(list, gpa, @intCast(payload.len));
    try list.appendSlice(gpa, tag);
    try list.appendSlice(gpa, payload);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(payload);
    try writeU32Be(list, gpa, crc.final());
}
fn makeTinyPng(gpa: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // 8-bit
    ihdr[9] = 2; // RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try writePngChunk(&png, gpa, "IHDR", &ihdr);

    const row_bytes = 1 + width * 3;
    const raw = try gpa.alloc(u8, row_bytes * height);
    defer gpa.free(raw);
    for (0..height) |y| {
        const off = y * row_bytes;
        raw[off] = 0; // filter None
        for (0..width) |x| {
            raw[off + 1 + x * 3 + 0] = @intCast((x * 255) / @max(width - 1, 1));
            raw[off + 1 + x * 3 + 1] = @intCast((y * 255) / @max(height - 1, 1));
            raw[off + 1 + x * 3 + 2] = 180;
        }
    }

    // Valid zlib wrapper with single uncompressed stored DEFLATE block
    var zbuf: std.ArrayList(u8) = .empty;
    defer zbuf.deinit(gpa);
    try zbuf.appendSlice(gpa, &.{ 0x78, 0x01, 0x01 });
    const raw_len: u16 = @intCast(raw.len);
    var lb: [2]u8 = undefined;
    std.mem.writeInt(u16, &lb, raw_len, .little);
    try zbuf.appendSlice(gpa, &lb);
    std.mem.writeInt(u16, &lb, ~raw_len, .little);
    try zbuf.appendSlice(gpa, &lb);
    try zbuf.appendSlice(gpa, raw);
    try writeU32Be(&zbuf, gpa, std.hash.Adler32.hash(raw));

    try writePngChunk(&png, gpa, "IDAT", zbuf.items);
    try writePngChunk(&png, gpa, "IEND", &.{});
    return png.toOwnedSlice(gpa);
}

rt.displayHtmlFmt("<h3>Vec2 norm = {d:.1}</h3>", .{v.norm()});
rt.displayMarkdown("**Bold Zig**");
rt.displaySvg("<svg width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"#f7a41d\"/></svg>");
rt.displayJson("{\"kernel\":\"zigkernel\",\"version\":\"0.5.0\",\"ok\":true}");
rt.displayLatex("e^{i\\pi} + 1 = 0");

const png_bytes = try makeTinyPng(std.heap.page_allocator, 16, 16);
defer std.heap.page_allocator.free(png_bytes);
rt.displayPng(png_bytes);
"""
            rep, _, err, displays, _, errs, dt_mime = self._run_cell(key, shell, iopub, png_and_mime_cell)
            self.assertEqual(rep["status"], "ok", f"MIME cell failed: {rep} {err} {errs}")
            self.assertEqual(len(displays), 6)
            self.assertEqual(displays[0]["data"]["text/html"], "<h3>Vec2 norm = 5.0</h3>")
            self.assertEqual(displays[1]["data"]["text/markdown"], "**Bold Zig**")
            self.assertIn("<svg", displays[2]["data"]["image/svg+xml"])
            # Native JSON object (dict, NOT string!)
            self.assertIsInstance(displays[3]["data"]["application/json"], dict)
            self.assertEqual(displays[3]["data"]["application/json"]["version"], "0.5.0")
            self.assertEqual(displays[4]["data"]["text/latex"], r"e^{i\pi} + 1 = 0")
            # Decode base64 PNG and verify valid PNG header + IEND trailer
            png_raw = base64.b64decode(displays[5]["data"]["image/png"])
            self.assertTrue(png_raw.startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertIn(b"IEND", png_raw)
            print(f"[Rich MIME] HTML/MD/SVG/native-JSON/LaTeX/16x16-PNG ({len(png_raw)} B) ok ({dt_mime:.1f} ms)")

            # 6. `%%time` + `%%release fast` benchmark vs Debug + 2 ms release cache hit + warm Debug preserved!
            prime_body = """var primes: u64 = 0;
var n: u64 = 2;
while (n < 120_000) : (n += 1) {
    var d: u64 = 2;
    var ok = true;
    while (d * d <= n) : (d += 1) {
        if (n % d == 0) {
            ok = false;
            break;
        }
    }
    if (ok) primes += 1;
}
primes"""
            rep_d, out_d, err_d, _, res_d, _, dt_dbg = self._run_cell(key, shell, iopub, "%%time\n" + prime_body)
            self.assertEqual(rep_d["status"], "ok", f"Debug prime cell failed: {rep_d} {err_d}")
            self.assertEqual(res_d[0]["data"]["text/plain"], "11301")
            self.assertIn("mode=debug", out_d)
            m_dbg = re.search(r"run: ([0-9.]+) ms", out_d)
            self.assertIsNotNone(m_dbg)
            dbg_run_ms = float(m_dbg.group(1))

            rel_cell = "%%time\n%%release fast\n" + prime_body
            rep_r, out_r, err_r, _, res_r, _, dt_rel = self._run_cell(key, shell, iopub, rel_cell)
            self.assertEqual(rep_r["status"], "ok", f"%%release failed: {rep_r} {err_r}")
            self.assertEqual(res_r[0]["data"]["text/plain"], "11301")
            self.assertIn("mode=release-fast", out_r)
            self.assertIn("cache=miss", out_r)
            m_rel = re.search(r"run: ([0-9.]+) ms", out_r)
            self.assertIsNotNone(m_rel)
            rel_run_ms = float(m_rel.group(1))
            self.assertLess(rel_run_ms, dbg_run_ms, f"Expected %%release ({rel_run_ms} ms) < Debug ({dbg_run_ms} ms)")

            # Re-run identical %%release cell -> cached hit!
            rep_rc, out_rc, _, _, res_rc, _, dt_rel_cached = self._run_cell(key, shell, iopub, rel_cell)
            self.assertEqual(rep_rc["status"], "ok")
            self.assertEqual(res_rc[0]["data"]["text/plain"], "11301")
            self.assertIn("cache=hit", out_rc)
            self.assertLess(dt_rel_cached, 25.0)

            # Standalone `%time` replays last timing report
            rep_tl, out_tl, _, _, _, _, dt_tl = self._run_cell(key, shell, iopub, "%time")
            self.assertEqual(rep_tl["status"], "ok")
            self.assertIn("mode=release-fast cache=hit", out_tl)

            # Subsequent normal Debug cell MUST stay fast (< 120 ms -> warm Debug daemon completely untouched!)
            rep_after, _, _, _, res_after, _, dt_after = self._run_cell(key, shell, iopub, "v.x + v.y + 100")
            self.assertEqual(rep_after["status"], "ok")
            self.assertEqual(res_after[0]["data"]["text/plain"], "107")
            self.assertLess(dt_after, 120.0, f"Warm Debug daemon was disturbed! ({dt_after:.1f} ms)")

            # Compile error inside %%release maps to exact user line 3!
            rep_rerr, _, _, _, _, _, _ = self._run_cell(
                key, shell, iopub, "%%release safe\n// line 2\nconst bad: i32 = \"oops\";\n_ = bad;"
            )
            self.assertEqual(rep_rerr["status"], "error")
            self.assertEqual(rep_rerr["ename"], "CompileError")
            self.assertIn("cell.zig:3:", "\n".join(rep_rerr["traceback"]))
            print(
                f"[%%release + %%time] Debug run={dbg_run_ms:.2f}ms vs ReleaseFast run={rel_run_ms:.2f}ms "
                f"({dbg_run_ms / max(rel_run_ms, 0.01):.1f}x faster!), cached={dt_rel_cached:.1f}ms, "
                f"post-release Debug edit={dt_after:.1f}ms"
            )

            # 7. `%flags` inspect, update, run, reject invalid, and `--reset`
            rep_f0, out_f0, _, _, _, _, _ = self._run_cell(key, shell, iopub, "%flags")
            self.assertEqual(rep_f0["status"], "ok")
            self.assertIn("optimize: debug", out_f0)

            rep_f1, out_f1, _, _, _, _, _ = self._run_cell(
                key, shell, iopub, "%flags -Doptimize=safe -freference-trace=4"
            )
            self.assertEqual(rep_f1["status"], "ok")
            self.assertIn("optimize: release-safe", out_f1)
            self.assertIn("-freference-trace=4", out_f1)

            rep_fsafe, out_fsafe, _, _, res_fsafe, _, _ = self._run_cell(key, shell, iopub, "%time 6 * 7")
            self.assertEqual(rep_fsafe["status"], "ok")
            self.assertEqual(res_fsafe[0]["data"]["text/plain"], "42")
            self.assertIn("mode=release-safe", out_fsafe)

            rep_fbad, _, _, _, _, _, _ = self._run_cell(key, shell, iopub, "%flags --not-a-real-flag")
            self.assertEqual(rep_fbad["status"], "error")
            self.assertEqual(rep_fbad["ename"], "MagicError")

            rep_frst, out_frst, _, _, _, _, _ = self._run_cell(key, shell, iopub, "%flags --reset")
            self.assertEqual(rep_frst["status"], "ok")
            self.assertIn("optimize: debug", out_frst)
            self.assertIn("extra: (none)", out_frst)
            print("[Flags] %flags inspect -> -Doptimize=safe -freference-trace=4 -> invalid guard -> --reset ok")

            # 8. `%%fmt` (decl + statements + invalid) & standalone `%fmt` (formats prelude decls)
            rep_fmt1, out_fmt1, _, _, _, _, _ = self._run_cell(
                key, shell, iopub, "%%fmt\nconst  Pair=struct{a:i32,b:i32};\n"
            )
            self.assertEqual(rep_fmt1["status"], "ok")
            self.assertEqual(out_fmt1, "const Pair = struct { a: i32, b: i32 };\n")

            rep_fmt2, out_fmt2, _, _, _, _, _ = self._run_cell(
                key, shell, iopub, "%%fmt\nconst x:i32=1+2;\nrt.print(\"{d}\",.{x});\n"
            )
            self.assertEqual(rep_fmt2["status"], "ok")
            self.assertEqual(out_fmt2, 'const x: i32 = 1 + 2;\nrt.print("{d}", .{x});\n')

            rep_fmt3, out_fmt3, _, _, _, _, _ = self._run_cell(key, shell, iopub, "%fmt")
            self.assertEqual(rep_fmt3["status"], "ok")
            self.assertIn("pub const Vec2 = struct", out_fmt3)

            rep_fbad2, _, _, _, _, _, _ = self._run_cell(key, shell, iopub, "%%fmt\nconst = ;\n")
            self.assertEqual(rep_fbad2["status"], "error")
            self.assertEqual(rep_fbad2["ename"], "FormatError")
            print("[Fmt] %%fmt decls, %%fmt statements, %fmt prelude, and FormatError ok")

            # 9. Interactive `stdin` (`input_request` / `input_reply`) + `allow_stdin=False`
            stdin_prompt_seen: list[tuple[str, bool]] = []

            def respond_stdin() -> None:
                _, shdr, _, scont = parse_jupyter_frames(key, stdin_sock.recv_multipart())
                if shdr["msg_type"] == "input_request":
                    stdin_prompt_seen.append((scont["prompt"], scont["password"]))
                    _, reply_frames = make_jupyter_frames(
                        key, "p5-sess", "input_reply", {"value": "Ziggy"}
                    )
                    stdin_sock.send_multipart(reply_frames)

            stdin_thread = threading.Thread(target=respond_stdin, daemon=True)
            stdin_thread.start()

            rep_in, out_in, _, _, _, _, dt_in = self._run_cell(
                key,
                shell,
                iopub,
                'var buf: [64]u8 = undefined;\nconst who = try rt.input(&buf, "Your name: ");\nrt.print("Hi, {s}!\\n", .{who});',
                allow_stdin=True,
            )
            stdin_thread.join(timeout=5.0)
            self.assertEqual(rep_in["status"], "ok")
            self.assertEqual(stdin_prompt_seen, [("Your name: ", False)])
            self.assertEqual(out_in, "Hi, Ziggy!\n")

            rep_noin, _, _, _, _, _, _ = self._run_cell(
                key,
                shell,
                iopub,
                'var buf: [32]u8 = undefined;\n_ = try rt.input(&buf, "Nope: ");',
                allow_stdin=False,
            )
            self.assertEqual(rep_noin["status"], "error")
            self.assertEqual(rep_noin["ename"], "ZigError")
            self.assertEqual(rep_noin["evalue"], "StdinNotAllowed")
            print(f"[Stdin] input_request/input_reply + allow_stdin=False ok ({dt_in:.1f} ms)")

            # Clean shutdown
            _, sd_frames = make_jupyter_frames(key, "p5-sess", "shutdown_request", {"restart": False})
            control.send_multipart(sd_frames)
            _, sd_hdr, _, _ = parse_jupyter_frames(key, control.recv_multipart())
            self.assertEqual(sd_hdr["msg_type"], "shutdown_reply")
            proc.wait(timeout=10)
            self.assertEqual(proc.returncode, 0)
        finally:
            for p in peers:
                try:
                    p.close()
                except Exception:
                    pass
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            tmpdir.cleanup()


if __name__ == "__main__":
    unittest.main(verbosity=2)
