const std = @import("std");
const builtin = @import("builtin");
const package = @import("build.zig.zon");

comptime {
    const required = std.mem.trimEnd(u8, @embedFile(".zigversion"), "\r\n");
    if (!std.mem.eql(u8, required, builtin.zig_version_string))
        @compileError("Use Zig " ++ required ++ " to build Niconico Desktop Zig.");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.addModule("playback_contract", .{
        .root_source_file = b.path("src/integration/media.zig"),
        .target = target,
        .optimize = optimize,
    });
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "playback_contract", .module = core }},
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", package.version);
    app.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "NiconicoDesktopZig", .root_module = app });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Niconico Desktop Zig").dependOn(&run.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = core }));
    const smoke = b.addRunArtifact(exe);
    smoke.addArg("--self-test");
    smoke.expectStdOutEqual("Media interface self-test passed.\n");
    const test_step = b.step("test", "Test the media contract and the application entry point");
    test_step.dependOn(&tests.step);
    test_step.dependOn(&smoke.step);
}
