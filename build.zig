const std = @import("std");

const version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(usize, "crashes", 100);
    build_options.addOption(u64, "seed", 0);

    const mod = b.addModule("digres", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "digres",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "digres", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run digres");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run all tests");
    const mod_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    const soak_options = b.addOptions();
    soak_options.addOption([]const u8, "version", version);
    soak_options.addOption(usize, "crashes", b.option(usize, "crashes", "Number of crashes that `soak` simulates") orelse 10_000);
    soak_options.addOption(u64, "seed", b.option(u64, "seed", "First seed of `soak`") orelse 0);
    const soak_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    soak_mod.addOptions("build_options", soak_options);
    const soak_tests = b.addTest(.{ .name = "soak", .root_module = soak_mod, .filters = &.{"crashes and faults"} });
    const soak_step = b.step("soak", "Simulate many crashes and check that nothing is lost");
    soak_step.dependOn(&b.addRunArtifact(soak_tests).step);

    // Check the real binary too: arguments, output streams, and exit codes.
    const version_check = b.addRunArtifact(exe);
    version_check.addArg("--version");
    version_check.expectExitCode(0);
    version_check.expectStdOutEqual("digres " ++ version ++ "\n");
    test_step.dependOn(&version_check.step);

    const bad_option_check = b.addRunArtifact(exe);
    bad_option_check.addArg("--bogus");
    // The exit code comes first: output checks add an exit code of 0 if none is set.
    bad_option_check.expectExitCode(2);
    bad_option_check.expectStdOutEqual("");
    bad_option_check.expectStdErrMatch("unexpected argument '--bogus'");
    test_step.dependOn(&bad_option_check.step);
}
