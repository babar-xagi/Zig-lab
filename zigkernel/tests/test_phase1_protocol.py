#!/usr/bin/env python3
"""Independent Python stdlib ZMTP 3.1 + Jupyter v5.5 protocol test suite for `zigkernel`."""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import socket
import struct
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_EXE = REPO_ROOT / "zig-out" / "bin" / "zigkernel"
DELIM = b"<IDS|MSG>"


def free_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"Expected {n} bytes, got EOF after {len(buf)}")
        buf.extend(chunk)
    return bytes(buf)


def encode_frame(payload: bytes, *, is_command: bool = False, more: bool = False) -> bytes:
    flags = (0x04 if is_command else 0) | (0x01 if more else 0)
    if len(payload) <= 255:
        return bytes([flags, len(payload)]) + payload
    return bytes([flags | 0x02]) + struct.pack(">Q", len(payload)) + payload


def encode_command(name: bytes, body: bytes) -> bytes:
    return encode_frame(bytes([len(name)]) + name + body, is_command=True, more=False)


def encode_ready(socket_type: bytes, identity: bytes | None = None) -> bytes:
    props = bytearray()
    for key, val in [(b"Socket-Type", socket_type)] + ([(b"Identity", identity)] if identity else []):
        props.append(len(key))
        props.extend(key)
        props.extend(struct.pack(">I", len(val)))
        props.extend(val)
    return encode_command(b"READY", bytes(props))


class ZmtpPeer:
    def __init__(self, port: int, socket_type: bytes, identity: bytes | None = None, timeout: float = 5.0):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        # Simulate libzmq's 10-byte signature first, then remainder of greeting
        greeting = bytearray(64)
        greeting[0] = 0xFF
        greeting[9] = 0x7F
        greeting[10] = 3
        greeting[11] = 1
        greeting[12:16] = b"NULL"
        self.sock.sendall(greeting[:11])
        peer_sig = recv_exact(self.sock, 11)
        assert peer_sig[0] == 0xFF and peer_sig[9] == 0x7F and peer_sig[10] == 3
        self.sock.sendall(greeting[11:])
        peer_rest = recv_exact(self.sock, 53)
        assert peer_rest[1:6] == b"NULL\x00"

        self.sock.sendall(encode_ready(socket_type, identity))
        is_cmd, more, data = self.recv_raw_frame()
        assert is_cmd and not more and data[:6] == b"\x05READY"

    def close(self) -> None:
        self.sock.close()

    def recv_raw_frame(self) -> tuple[bool, bool, bytes]:
        flags = recv_exact(self.sock, 1)[0]
        length = struct.unpack(">Q", recv_exact(self.sock, 8))[0] if (flags & 0x02) else recv_exact(self.sock, 1)[0]
        data = recv_exact(self.sock, length) if length else b""
        return bool(flags & 0x04), bool(flags & 0x01), data

    def send_multipart(self, frames: list[bytes]) -> None:
        wire = bytearray()
        for i, frame in enumerate(frames):
            wire.extend(encode_frame(frame, more=(i + 1 < len(frames))))
        self.sock.sendall(wire)

    def recv_multipart(self) -> list[bytes]:
        frames: list[bytes] = []
        while True:
            is_cmd, more, data = self.recv_raw_frame()
            if is_cmd:
                continue
            frames.append(data)
            if not more:
                return frames

    def subscribe(self, topic: bytes = b"") -> None:
        self.sock.sendall(encode_command(b"SUBSCRIBE", topic))


def sign_jupyter_msg(key: bytes, header: bytes, parent: bytes, meta: bytes, content: bytes) -> bytes:
    if not key:
        return b""
    mac = hmac.new(key, digestmod=hashlib.sha256)
    for part in (header, parent, meta, content):
        mac.update(part)
    return mac.hexdigest().encode("ascii")


def make_jupyter_frames(key: bytes, session: str, msg_type: str, content: dict) -> tuple[bytes, list[bytes]]:
    header = json.dumps(
        {
            "msg_id": str(uuid.uuid4()),
            "username": "py-test",
            "session": session,
            "date": "2026-12-01T10:00:00.000000Z",
            "msg_type": msg_type,
            "version": "5.5",
        }
    ).encode("utf-8")
    parent = b"{}"
    meta = b"{}"
    body = json.dumps(content).encode("utf-8")
    sig = sign_jupyter_msg(key, header, parent, meta, body)
    return header, [DELIM, sig, header, parent, meta, body]


def parse_jupyter_frames(key: bytes, frames: list[bytes]) -> tuple[list[bytes], dict, dict, dict]:
    idx = frames.index(DELIM)
    identities = frames[:idx]
    sig, header_b, parent_b, meta_b, content_b = frames[idx + 1 : idx + 6]
    expected = sign_jupyter_msg(key, header_b, parent_b, meta_b, content_b)
    assert hmac.compare_digest(sig, expected), f"HMAC mismatch: {sig!r} != {expected!r}"
    return identities, json.loads(header_b), json.loads(parent_b), json.loads(content_b)


class Phase1ZigKernelTests(unittest.TestCase):
    exe_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.exe_path = Path(os.environ.get("ZIGKERNEL_EXE", str(DEFAULT_EXE)))
        if not cls.exe_path.exists():
            raise unittest.SkipTest(f"zigkernel binary not built at {cls.exe_path}")

    def test_cli_version_and_install(self) -> None:
        res = subprocess.run([str(self.exe_path), "--version"], capture_output=True, text=True, check=True)
        self.assertIn("zigkernel", res.stdout)
        self.assertIn("5.5", res.stdout)

        with tempfile.TemporaryDirectory(prefix="zigkernel-install-") as tmp:
            res_inst = subprocess.run(
                [str(self.exe_path), "--install", "--dir", tmp],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("kernel.json", res_inst.stdout)
            spec = json.loads((Path(tmp) / "zig" / "kernel.json").read_text(encoding="utf-8"))
            self.assertEqual(spec["display_name"], "Zig")
            self.assertEqual(spec["language"], "zig")
            self.assertEqual(spec["argv"][1], "{connection_file}")
            self.assertEqual(Path(spec["argv"][0]).resolve(), self.exe_path.resolve())

    def test_live_kernel_protocol_v55(self) -> None:
        ports = {name: free_tcp_port() for name in ("shell", "iopub", "stdin", "control", "hb")}
        key_str = "python-integration-secret-key"
        key = key_str.encode("utf-8")

        with tempfile.TemporaryDirectory(prefix="zigkernel-conn-") as tmp:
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
                            peer = ZmtpPeer(port, sock_type, identity)
                            peers.append(peer)
                            return peer
                        except OSError:
                            if time.monotonic() > deadline or proc.poll() is not None:
                                raise
                            time.sleep(0.01)

                hb = connect_retry(ports["hb"], b"REQ")
                iopub = connect_retry(ports["iopub"], b"SUB")
                iopub.subscribe(b"")
                shell = connect_retry(ports["shell"], b"DEALER", b"py-shell")
                control = connect_retry(ports["control"], b"DEALER", b"py-ctrl")

                time.sleep(0.05)  # allow SUBSCRIBE frame to register

                # 1. Heartbeat REQ/REP echo
                hb.send_multipart([b"", b"alive?"])
                self.assertEqual(hb.recv_multipart(), [b"", b"alive?"])

                # 2. kernel_info_request
                _, frames = make_jupyter_frames(key, "py-sess", "kernel_info_request", {})
                shell.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, shell.recv_multipart())
                self.assertEqual(hdr["msg_type"], "kernel_info_reply")
                self.assertEqual(content["protocol_version"], "5.5")
                self.assertEqual(content["language_info"]["name"], "zig")
                self.assertEqual(content["language_info"]["file_extension"], ".zig")

                # Verify IOPub busy -> idle
                for state in ("busy", "idle"):
                    ids, shdr, _, scont = parse_jupyter_frames(key, iopub.recv_multipart())
                    self.assertTrue(ids[0].startswith(b"kernel."))
                    self.assertEqual(shdr["msg_type"], "status")
                    self.assertEqual(scont["execution_state"], state)

                # 3. execute_request (real Zig execution + execution_count increment)
                code = 'std.debug.print("hello zig\\n", .{});'
                _, frames = make_jupyter_frames(
                    key,
                    "py-sess",
                    "execute_request",
                    {"code": code, "silent": False, "store_history": True},
                )
                shell.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, shell.recv_multipart())
                self.assertEqual(hdr["msg_type"], "execute_reply")
                self.assertEqual(content["status"], "ok")
                self.assertEqual(content["execution_count"], 1)

                iopub_events = [parse_jupyter_frames(key, iopub.recv_multipart()) for _ in range(4)]
                self.assertEqual([h["msg_type"] for _, h, _, _ in iopub_events], ["status", "execute_input", "stream", "status"])
                self.assertEqual(iopub_events[0][3]["execution_state"], "busy")
                self.assertEqual(iopub_events[1][3]["code"], code)
                self.assertEqual(iopub_events[2][3]["name"], "stderr")
                self.assertEqual(iopub_events[2][3]["text"], "hello zig\n")
                self.assertEqual(iopub_events[3][3]["execution_state"], "idle")

                # 4. silent execute_request should NOT increment execution_count or emit stream
                _, frames = make_jupyter_frames(
                    key,
                    "py-sess",
                    "execute_request",
                    {"code": "const silent_val = 42; _ = silent_val;", "silent": True, "store_history": True},
                )
                shell.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, shell.recv_multipart())
                self.assertEqual(content["status"], "ok")
                self.assertEqual(content["execution_count"], 1)
                for state in ("busy", "idle"):
                    _, shdr, _, scont = parse_jupyter_frames(key, iopub.recv_multipart())
                    self.assertEqual(shdr["msg_type"], "status")
                    self.assertEqual(scont["execution_state"], state)

                # 5. Long payload (>255 bytes) tests ZMTP LONG frame encoding & decoding
                long_code = "// " + ("zig!" * 120) + '\nstd.debug.print("long-ok\\n", .{});'
                _, frames = make_jupyter_frames(
                    key,
                    "py-sess",
                    "execute_request",
                    {"code": long_code, "silent": False, "store_history": True},
                )
                shell.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, shell.recv_multipart())
                self.assertEqual(hdr["msg_type"], "execute_reply")
                self.assertEqual(content["status"], "ok")
                self.assertEqual(content["execution_count"], 2)
                long_events = [parse_jupyter_frames(key, iopub.recv_multipart()) for _ in range(4)]
                self.assertEqual(long_events[1][3]["code"], long_code)
                self.assertEqual(long_events[2][3]["text"], "long-ok\n")

                # 6. Tampered HMAC signature is rejected silently without executing or incrementing count
                _, bad_frames = make_jupyter_frames(
                    b"wrong-key",
                    "py-sess",
                    "execute_request",
                    {"code": "should_not_run()", "silent": False, "store_history": True},
                )
                shell.send_multipart(bad_frames)

                # 7. is_complete_request (comments with '{' must still be complete!)
                _, frames = make_jupyter_frames(
                    key,
                    "py-sess",
                    "is_complete_request",
                    {"code": "// comment with unmatched {\nconst a = 1;"},
                )
                shell.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, shell.recv_multipart())
                self.assertEqual(hdr["msg_type"], "is_complete_reply")
                self.assertEqual(content["status"], "complete")
                for _ in range(2):
                    iopub.recv_multipart()

                # 8. interrupt_request on control socket
                _, frames = make_jupyter_frames(key, "py-sess", "interrupt_request", {})
                control.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, control.recv_multipart())
                self.assertEqual(hdr["msg_type"], "interrupt_reply")
                self.assertEqual(content["status"], "ok")
                for _ in range(2):
                    iopub.recv_multipart()

                # 9. shutdown_request on control socket -> clean process exit (rc == 0)
                _, frames = make_jupyter_frames(key, "py-sess", "shutdown_request", {"restart": False})
                control.send_multipart(frames)
                _, hdr, _, content = parse_jupyter_frames(key, control.recv_multipart())
                self.assertEqual(hdr["msg_type"], "shutdown_reply")
                self.assertEqual(content["status"], "ok")
                self.assertFalse(content["restart"])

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
