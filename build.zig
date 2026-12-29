const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lib = b.addModule("solc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const command = b.addExecutable(.{
        .name = "solc-json",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "solc", .module = lib }},
        }),
    });
    b.installArtifact(command);
    const tests = b.addTest(.{ .root_module = lib });
    b.step("test", "Check requests, compiler diagnostics and resource use").dependOn(&b.addRunArtifact(tests).step);
}
