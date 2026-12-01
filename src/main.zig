const std = @import("std");
const media = @import("playback_contract");
const nico = @import("nico/cli.zig");
const version = @import("build_options").version;

const usage =
    "Niconico Desktop Zig " ++ version ++ " (integration build)\n" ++
    "\n" ++
    "Usage: NiconicoDesktopZig [--help | --version | --self-test | nico <command>]\n" ++
    "  --self-test   Check decoded video, PCM audio and presentation timestamps.\n" ++
    "  nico --help   List guest search, browsing and media information commands.\n";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const stdout = std.Io.File.stdout();
    if (args.len <= 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        try stdout.writeStreamingAll(init.io, usage);
        return 0;
    }
    if (std.mem.eql(u8, args[1], "nico")) return nico.execute(init, args[2..]);
    if (args.len == 2) {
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
