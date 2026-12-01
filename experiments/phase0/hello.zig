const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var stdout_buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll("hello world\n");
    try stdout.flush();
}
