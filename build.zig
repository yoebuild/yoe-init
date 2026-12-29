const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .small });
    const version = b.option([]const u8, "version", "Version string reported by `yoe-init version`") orelse "dev";

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .single_threaded = true,
    });
    root.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "yoe-init", .root_module = root });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = root });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}
