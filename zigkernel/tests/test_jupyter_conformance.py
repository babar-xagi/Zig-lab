#!/usr/bin/env python3
"""Official upstream Jupyter kernel conformance suite via `jupyter_kernel_test`.

Validates every wire message against `jupyter_kernel_test`'s strict `msgspec_v5`
schema validator across kernel_info, stdout/stderr execution, completion,
is_complete, error handling, execute_result, display_data, and inspect.

Run via:
    uv run --with jupyter-kernel-test --with jupyter-client \
        python zigkernel/tests/test_jupyter_conformance.py
"""

from __future__ import annotations

import unittest

try:
    import jupyter_kernel_test as jkt
except ImportError as exc:  # pragma: no cover
    raise SystemExit(
        "jupyter_kernel_test is required; run with:\n"
        "  uv run --with jupyter-kernel-test --with jupyter-client "
        "python zigkernel/tests/test_jupyter_conformance.py"
    ) from exc


class ZigKernelConformanceTests(jkt.KernelTests):
    kernel_name = "zig"
    language_name = "zig"
    file_extension = ".zig"

    code_hello_world = 'rt.print("hello, world\\n", .{});'
    code_stderr = 'std.debug.print("hello stderr\\n", .{});'

    completion_samples = [
        {"text": "rt.displayP", "matches": {"displayPng", "displayPngBase64"}},
        {"text": "std.math.sq", "matches": {"sqrt"}},
        {"text": "@sq", "matches": {"@sqrt"}},
    ]

    complete_code_samples = [
        "const x = 1;",
        "pub fn main() void {}",
        "const Point = struct { x: f64, y: f64 };",
    ]
    incomplete_code_samples = [
        "pub fn main() void {",
        "const x =",
    ]
    invalid_code_samples = [
        "}",
        "const x == 1;",
    ]

    code_generate_error = 'const bad_num: i32 = "not an integer";'

    code_execute_result = [
        {"code": "2 + 3", "result": "5", "mime": "text/plain"},
    ]

    code_display_data = [
        {"code": 'rt.displayHtml("<b>hello</b>");', "mime": "text/html"},
        {"code": 'rt.displayMarkdown("# Heading");', "mime": "text/markdown"},
        {"code": 'rt.displaySvg("<svg width=\\"10\\" height=\\"10\\"></svg>");', "mime": "image/svg+xml"},
    ]

    def test_stateful_updates(self):
        """Verify consecutive edits through the registered Jupyter kernel."""
        self.flush_channels()
        for code, expected in [
            ("var notebook_count: i32 = 39;", None),
            ("notebook_count += 1;\nnotebook_count", "40"),
            ("notebook_count += 2;\nnotebook_count", "42"),
        ]:
            reply, outputs = self.execute_helper(code=code)
            self.assertEqual(reply["content"]["status"], "ok", reply["content"])
            if expected is not None:
                results = [m["content"]["data"]["text/plain"] for m in outputs
                           if m["msg_type"] == "execute_result"]
                self.assertEqual(results, [expected])

    code_inspect_sample = "rt.displayPng"


if __name__ == "__main__":
    unittest.main(verbosity=2)
