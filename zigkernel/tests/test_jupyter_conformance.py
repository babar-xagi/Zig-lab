"""Jupyter conformance tests using `jupyter_kernel_test` (run via `uv` once installed)."""

from __future__ import annotations

import unittest

try:
    import jupyter_kernel_test as jkt
except ImportError:
    jkt = None


if jkt is not None:

    class ZigKernelConformanceTests(jkt.KernelTests):
        kernel_name = "zig"
        language_name = "zig"
        file_extension = ".zig"
        code_hello_world = (
            'const std = @import("std");\n'
            "pub fn main(init: std.process.Init) !void {\n"
            "    var buf: [64]u8 = undefined;\n"
            "    var w = std.Io.File.stdout().writer(init.io, &buf);\n"
            '    try w.interface.writeAll("hello, world\\n");\n'
            "    try w.interface.flush();\n"
            "}\n"
        )
        code_stderr = 'std.debug.print("hello stderr\\n", .{});'
        completion_samples = []
        complete_code_samples = ["const x = 1;", "pub fn main() void {}"]
        incomplete_code_samples = ["pub fn main() void {", "const x ="]
        invalid_code_samples = ["}", "const x == 1;"]


if __name__ == "__main__":
    unittest.main(verbosity=2)
