const std = @import("std");
const builtin = @import("builtin");
const media = @import("playback_contract");
const nico = @import("nico/cli.zig");
const version = @import("build_options").version;

const usage =
    "Niconico Desktop Zig " ++ version ++ " (integration build)\n" ++
    "\n" ++
    "Usage: NiconicoDesktopZig [--ui | --help | --version | --self-test | nico <command>]\n" ++
    "  --ui          Open the guest browser (default on Windows).\n" ++
    "  --self-test   Check decoded video, PCM audio and presentation timestamps.\n" ++
    "  nico --help   List guest search, browsing and media information commands.\n";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const stdout = std.Io.File.stdout();
    if (args.len <= 1) {
        if (builtin.os.tag == .windows) return desktop(init);
        try stdout.writeStreamingAll(init.io, usage);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try stdout.writeStreamingAll(init.io, usage);
        return 0;
    }
    if (std.mem.eql(u8, args[1], "nico")) return nico.execute(init, args[2..]);
    if (args.len == 2) {
        if (std.mem.eql(u8, args[1], "--ui")) {
            if (builtin.os.tag == .windows) return desktop(init);
            try std.Io.File.stderr().writeStreamingAll(init.io, "The guest browser requires Windows.\n");
            return 2;
        }
        if (std.mem.eql(u8, args[1], "--version")) {
            try stdout.writeStreamingAll(init.io, version ++ "\n");
            return 0;
        }
        if (std.mem.eql(u8, args[1], "--self-test")) {
            try media.selfTest();
            try stdout.writeStreamingAll(init.io, "Media interface self-test passed.\n");
            return 0;
        }
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, usage);
    return 2;
}

fn desktop(init: std.process.Init) !u8 {
    const ui = @import("ui/root.zig");
    const Client = @import("nico/client.zig").Client;
    const Controller = @import("guest_host.zig").Controller;
    var http: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer http.deinit();
    http.initDefaultProxies(init.arena.allocator(), init.environ_map) catch {
        try std.Io.File.stderr().writeStreamingAll(init.io, "Could not initialize the configured network proxy.\n");
        return 1;
    };
    var controller: Controller = undefined;
    try controller.init(init.gpa, init.io, Client.init(&http));
    defer controller.deinit();
    try ui.run(controller.host());
    return 0;
}

test {
    _ = nico;
    _ = @import("guest_host_test.zig");
}
