//! Jupyter kernelspec installer (`zigkernel --install`).
//!
//! Writes `<kernels_dir>/zig/kernel.json` pointing to the absolute path of the
//! running `zigkernel` binary so JupyterLab and `jupyter_client` discover it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const KernelSpec = struct {
    argv: [2][]const u8,
    display_name: []const u8 = "Zig",
    language: []const u8 = "zig",
    interrupt_mode: []const u8 = "message",
};

pub fn resolveDefaultKernelsDir(
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) ![]u8 {
    if (environ_map.get("JUPYTER_DATA_DIR")) |jdir| {
        if (jdir.len > 0) {
            return std.fs.path.join(gpa, &.{ jdir, "kernels" });
        }
    }
    if (builtin.os.tag == .windows) {
        if (environ_map.get("APPDATA")) |appdata| {
            if (appdata.len > 0) {
                return std.fs.path.join(gpa, &.{ appdata, "jupyter", "kernels" });
            }
        }
    }
    if (builtin.os.tag.isDarwin()) {
        if (environ_map.get("HOME")) |home| {
            if (home.len > 0) {
                return std.fs.path.join(gpa, &.{ home, "Library", "Jupyter", "kernels" });
            }
        }
    }
    if (environ_map.get("XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0) {
            return std.fs.path.join(gpa, &.{ xdg, "jupyter", "kernels" });
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            return std.fs.path.join(gpa, &.{ home, ".local", "share", "jupyter", "kernels" });
        }
    }
    return error.HomeDirectoryUnavailable;
}

/// Atomically write `<kernels_dir>/zig/kernel.json` and return the created file path.
pub fn installKernelSpec(
    gpa: std.mem.Allocator,
    io: Io,
    exe_path: []const u8,
    kernels_dir: []const u8,
) ![]u8 {
    const zig_dir_path = try std.fs.path.join(gpa, &.{ kernels_dir, "zig" });
    defer gpa.free(zig_dir_path);

    if (std.fs.path.isAbsolute(zig_dir_path)) {
        try Io.Dir.cwd().createDirPath(io, zig_dir_path);
    } else {
        try Io.Dir.cwd().createDirPath(io, zig_dir_path);
    }

    var target_dir = if (std.fs.path.isAbsolute(zig_dir_path))
        try Io.Dir.openDirAbsolute(io, zig_dir_path, .{})
    else
        try Io.Dir.cwd().openDir(io, zig_dir_path, .{});
    defer target_dir.close(io);

    const spec: KernelSpec = .{
        .argv = .{ exe_path, "{connection_file}" },
    };

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(spec, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    const json_bytes = try out.toOwnedSlice();
    defer gpa.free(json_bytes);

    var atomic = try target_dir.createFileAtomic(io, "kernel.json", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, json_bytes);
    try atomic.replace(io);

    return std.fs.path.join(gpa, &.{ zig_dir_path, "kernel.json" });
}

test "installKernelSpec writes valid kernel.json into custom directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    const written_path = try installKernelSpec(gpa, io, "/opt/bin/zigkernel", tmp_path);
    defer gpa.free(written_path);

    var f = try Io.Dir.openFileAbsolute(io, written_path, .{ .mode = .read_only });
    defer f.close(io);
    const len = try f.length(io);
    const raw = try gpa.alloc(u8, @intCast(len));
    defer gpa.free(raw);
    _ = try f.readPositionalAll(io, raw, 0);

    const ParsedSpec = struct {
        argv: []const []const u8,
        display_name: []const u8,
        language: []const u8,
        interrupt_mode: []const u8,
    };
    var parsed = try std.json.parseFromSlice(ParsedSpec, gpa, raw, .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 2), parsed.value.argv.len);
    try std.testing.expectEqualStrings("/opt/bin/zigkernel", parsed.value.argv[0]);
    try std.testing.expectEqualStrings("{connection_file}", parsed.value.argv[1]);
    try std.testing.expectEqualStrings("Zig", parsed.value.display_name);
    try std.testing.expectEqualStrings("zig", parsed.value.language);
    try std.testing.expectEqualStrings("message", parsed.value.interrupt_mode);
}
