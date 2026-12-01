//! Developer entry point for checking the guest client without saving service data.
const std = @import("std");
const catalog = @import("catalog.zig");
const Client = @import("client.zig").Client;
const smoke = @import("guest_smoke.zig");
const Fixture = @import("guest_smoke_test.zig").Fixture;

const usage =
    \\zig build guest-smoke -- --fixture
    \\zig build guest-smoke -- --live <public-video-id> <list-kind> <public-list-or-user-id>
    \\  List kinds: mylist, series, user_videos, user_mylists, user_series.
    \\  --fixture uses only generated responses. --live permits up to seven first-party requests.
    \\  The JSON report contains feature outcomes and field summaries.
    \\
;

const Mode = union(enum) { help, fixture, live: smoke.Options };

fn parseArgs(args: []const []const u8) !Mode {
    if (args.len == 0) return .help;
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) return .help;
        if (std.mem.eql(u8, args[0], "--fixture")) return .fixture;
    }
    if (args.len != 4 or !std.mem.eql(u8, args[0], "--live")) return error.InvalidArguments;
    const kind = std.meta.stringToEnum(catalog.ListingKind, args[2]) orelse return error.InvalidArguments;
    return .{ .live = .{ .video_id = args[1], .listing = .{ .kind = kind, .id = args[3] } } };
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const mode = parseArgs(argv[1..]) catch {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    };
    const stdout = std.Io.File.stdout();
    const report = switch (mode) {
        .help => {
            try stdout.writeStreamingAll(init.io, usage);
            return 0;
        },
        .fixture => blk: {
            var fixture: Fixture = .{};
            break :blk try smoke.run(init.gpa, fixture.client(init.io), Fixture.options);
        },
        .live => |options| blk: {
            var transport: std.http.Client = .{ .io = init.io, .allocator = init.gpa };
            defer transport.deinit();
            transport.initDefaultProxies(arena, init.environ_map) catch {
                try std.Io.File.stderr().writeStreamingAll(init.io, "Could not initialize the configured proxy.\n");
                return 1;
            };
            break :blk smoke.run(init.gpa, Client.init(&transport), options) catch |err| switch (err) {
                error.InvalidVideoId, error.InvalidListingKind, error.InvalidIdentifier, error.InvalidPage => {
                    try std.Io.File.stderr().writeStreamingAll(init.io, usage);
                    return 2;
                },
                else => {
                    try std.Io.File.stderr().writeStreamingAll(init.io, "Could not complete the guest check.\n");
                    return 1;
                },
            };
        },
    };
    var buffer: [4096]u8 = undefined;
    var output = stdout.writer(init.io, &buffer);
    try std.json.Stringify.value(.{ .mode = std.meta.activeTag(mode), .result = report }, .{}, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    return if (report.passed()) 0 else 1;
}

test "network checks require the explicit live mode and all three inputs" {
    try std.testing.expect(try parseArgs(&.{}) == .help);
    try std.testing.expect(try parseArgs(&.{"--help"}) == .help);
    try std.testing.expect(try parseArgs(&.{"--fixture"}) == .fixture);
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "sm101", "mylist", "20" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--live", "sm101" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--fixture", "extra" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--live", "sm101", "unknown", "20" }));
    const selected = (try parseArgs(&.{ "--live", "sm101", "mylist", "20" })).live;
    try std.testing.expectEqual(.mylist, selected.listing.kind);
    try std.testing.expectEqualStrings("sm101", selected.video_id);
}
