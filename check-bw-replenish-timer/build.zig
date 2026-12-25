const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "check-bw-replenish-timer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(exe);

    // ReleaseFast build for maximum benchmark performance
    const exe_fast = b.addExecutable(.{
        .name = "check-bw-replenish-timer-fast",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });
    b.installArtifact(exe_fast);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the benchmark tool");
    run_step.dependOn(&run_cmd.step);

    const run_fast = b.addRunArtifact(exe_fast);
    run_fast.step.dependOn(b.getInstallStep());
    run_fast.addPassthruArgs();

    const run_fast_step = b.step("run-fast", "Run the benchmark tool (ReleaseFast)");
    run_fast_step.dependOn(&run_fast.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}
