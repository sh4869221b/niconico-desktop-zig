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
    if (target.result.os.tag == .windows) linkWindowsView(app);

    const exe = b.addExecutable(.{ .name = "NiconicoDesktopZig", .root_module = app });
    b.installArtifact(exe);
    b.installFile("src/nico/UNICODE-LICENSE.txt", "licenses/Unicode-3.0.txt");

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Niconico Desktop Zig").dependOn(&run.step);

    const guest_smoke = b.addExecutable(.{ .name = "guest-smoke", .root_module = b.createModule(.{
        .root_source_file = b.path("src/nico/guest_smoke_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const guest_check = b.addRunArtifact(guest_smoke);
    guest_check.has_side_effects = true;
    guest_check.addPassthruArgs();
    b.step("guest-smoke", "Check the guest client with fixtures or an explicit live request budget").dependOn(&guest_check.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = core }));
    const service_tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    const ui_fixture_module = b.createModule(.{
        .root_source_file = b.path("src/guest_ui_smoke.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "playback_contract", .module = core }},
    });
    if (target.result.os.tag == .windows) linkWindowsView(ui_fixture_module);
    const ui_fixture = b.addRunArtifact(b.addExecutable(.{ .name = "guest-ui-smoke", .root_module = ui_fixture_module }));
    ui_fixture.expectStdOutEqual("Guest UI integration passed.\n");
    b.step("guest-ui-smoke", "Test guest navigation with generated responses, using native controls on Windows").dependOn(&ui_fixture.step);
    const smoke = b.addRunArtifact(exe);
    smoke.addArg("--self-test");
    smoke.expectStdOutEqual("Media interface self-test passed.\n");
    const guest_help = b.addRunArtifact(exe);
    guest_help.addArgs(&.{ "nico", "--help" });
    guest_help.expectStdOutMatch("nico search");
    const guest_fixture = b.addRunArtifact(guest_smoke);
    guest_fixture.addArg("--fixture");
    guest_fixture.expectStdOutMatch("\"mode\":\"fixture\"");
    const test_step = b.step("test", "Test the media contract, guest service and application entry points");
    test_step.dependOn(&tests.step);
    test_step.dependOn(&service_tests.step);
    test_step.dependOn(&smoke.step);
    test_step.dependOn(&guest_help.step);
    test_step.dependOn(&guest_fixture.step);
    if (target.result.os.tag == .windows) test_step.dependOn(&ui_fixture.step);
}

fn linkWindowsView(module: *std.Build.Module) void {
    for ([_][]const u8{ "user32", "gdi32", "comctl32", "imm32" }) |name| module.linkSystemLibrary(name, .{});
}
