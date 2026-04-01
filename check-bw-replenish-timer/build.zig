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
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the benchmark tool");
    run_step.dependOn(&run_cmd.step);

    const run_fast = b.addRunArtifact(exe_fast);
    run_fast.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_fast.addArgs(args);
    }

    const run_fast_step = b.step("run-fast", "Run the benchmark tool (ReleaseFast)");
    run_fast_step.dependOn(&run_fast.step);
}
