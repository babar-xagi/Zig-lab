const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_mod.addAnonymousImport("zig_version", .{
        .root_source_file = b.path(".zig-version"),
    });

    const exe = b.addExecutable(.{
        .name = "zigkernel",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run zigkernel");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    run_unit_tests.step.dependOn(b.getInstallStep());
    run_unit_tests.setCwd(b.path("."));
    run_unit_tests.setEnvironmentVariable("ZIGKERNEL_WORKER_EXE", b.pathJoin(&.{ "zig-out", "bin", exe.out_filename }));
    const test_step = b.step("test", "Run zigkernel unit and integration tests");
    test_step.dependOn(&run_unit_tests.step);
}
