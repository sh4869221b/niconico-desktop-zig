const std = @import("std");
const Reader = @import("decoder_input.zig").Reader;
const Event = @import("encoded.zig").Event;
const Client = @import("client.zig").Client;
const session = @import("session.zig");
const http = @import("http.zig");
const Fixture = @import("integration_test.zig").Fixture;
const ms = std.time.ns_per_ms;

fn expectNext(reader: *Reader, arena: std.mem.Allocator, limit: usize, expected: Event) !void {
    try std.testing.expectEqualDeep(expected, try reader.next(arena, limit));
}

test "reader seeks on one track without fetching or moving the alternate track" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = .{};
    const client = fixture.client();
    const opened = try session.open(arena, client, "sm101", 1, .{});
    const after_open = fixture.requests;
    var primary = Reader.init(client, opened, .primary).?;
    var audio = Reader.init(client, opened, .alternate_audio).?;

    primary.seek(500 * ms);
    primary.seek(750 * ms);
    try expectNext(&primary, arena, 16, .{ .seek = 750 * ms });
    try std.testing.expectEqual(after_open, fixture.requests);
    try expectNext(&primary, arena, 16, .{ .segment = .{
        .position_ns = 0,
        .duration_ns = 2000 * ms,
        .reset_decoder = true,
        .init_bytes = "VINI",
        .bytes = "VID0",
    } });

    const after_video = fixture.requests;
    const beyond_end = std.math.maxInt(u64);
    primary.seek(beyond_end);
    try expectNext(&primary, arena, 16, .{ .seek = beyond_end });
    try expectNext(&primary, arena, 16, .end);
    try std.testing.expectEqual(after_video, fixture.requests);

    try expectNext(&audio, arena, 16, .{ .segment = .{
        .position_ns = 0,
        .duration_ns = 2000 * ms,
        .reset_decoder = true,
        .init_bytes = "AINI",
        .bytes = "AUD0",
    } });
    try expectNext(&audio, arena, 16, .end);
}

const LiveFixture = struct {
    // These opaque bytes exercise delivery and never enter a codec.
    const init_bytes = "I\x00";
    const first_bytes = "\x7f\x00\x11\x22\x33\x44";
    const initial = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:10\n" ++
        "#EXT-X-MAP:URI=\"map\"\n#EXTINF:1,\nfirst\n";
    const extended = initial ++ "#EXTINF:0.5,\nsecond\n#EXT-X-GAP\n#EXTINF:0.25,\nmissing\n" ++
        "#EXTINF:1.25,\nresumed\n#EXTINF:1,\nlast\n";

    guest: Fixture = .{},
    requests: usize = 0,
    first_attempts: usize = 0,
    snapshot: enum { initial, extended, ended } = .initial,

    fn client(self: *LiveFixture) Client {
        return .{ .io = std.testing.io, .transport = .{ .context = self, .sendFn = send } };
    }

    fn send(context: *anyopaque, arena: std.mem.Allocator, req: http.Request) !http.Response {
        const self: *LiveFixture = @ptrCast(@alignCast(context));
        self.requests += 1;
        const path = std.mem.cutPrefix(u8, req.url, "https://delivery.domand.nicovideo.jp/test/") orelse
            return self.guest.client().transport.send(arena, req);
        const resource = std.meta.stringToEnum(enum { master, map, first, second, resumed, last }, path) orelse
            return error.UnexpectedFixtureRequest;
        if (resource == .first) self.first_attempts += 1;
        const bytes: []const u8 = switch (resource) {
            .master => switch (self.snapshot) {
                .initial => initial,
                .extended => extended,
                .ended => extended ++ "#EXT-X-ENDLIST\n",
            },
            .map => init_bytes,
            .first => first_bytes,
            .second => "two",
            .resumed => "resume",
            .last => "last",
        };
        if (bytes.len > req.limit) return error.ResponseTooLarge;
        return .{ .status = 200, .body = try arena.dupe(u8, bytes) };
    }
};

const first_event: Event = .{ .segment = .{
    .position_ns = 0,
    .duration_ns = 1000 * ms,
    .reset_decoder = true,
    .init_bytes = LiveFixture.init_bytes,
    .bytes = LiveFixture.first_bytes,
} };

test "reader retries the same segment after the init fits but the payload exceeds its limit" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var segment_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer segment_memory.deinit();
    var fixture: LiveFixture = .{};
    const client = fixture.client();
    const opened = try session.open(memory.allocator(), client, "sm101", 1, .{});
    const after_open = fixture.requests;
    try std.testing.expect(Reader.init(client, opened, .alternate_audio) == null);
    var reader = Reader.init(client, opened, .primary).?;
    try std.testing.expectEqual(after_open, fixture.requests);

    try std.testing.expectError(error.ResponseTooLarge, reader.next(segment_memory.allocator(), 3));
    try std.testing.expectEqual(1, fixture.first_attempts);
    _ = segment_memory.reset(.free_all);
    try expectNext(&reader, segment_memory.allocator(), LiveFixture.first_bytes.len, first_event);
    try std.testing.expectEqual(2, fixture.first_attempts);
}

test "reader waits at the live edge, resets once after a gap, and reports end on an endlist update" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var snapshots = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snapshots.deinit();
    const arena = memory.allocator();
    var fixture: LiveFixture = .{};
    const client = fixture.client();
    const opened = try session.open(arena, client, "sm101", 1, .{});
    var reader = Reader.init(client, opened, .primary).?;

    try expectNext(&reader, arena, 16, first_event);
    const at_edge = fixture.requests;
    try expectNext(&reader, arena, 16, .waiting);
    try std.testing.expectEqual(at_edge, fixture.requests);

    fixture.snapshot = .extended;
    try std.testing.expect(try reader.refresh(snapshots.allocator()));
    try expectNext(&reader, arena, 16, .{ .segment = .{
        .position_ns = 1000 * ms,
        .duration_ns = 500 * ms,
        .reset_decoder = false,
        .init_bytes = LiveFixture.init_bytes,
        .bytes = "two",
    } });
    const before_gap = fixture.requests;
    try expectNext(&reader, arena, 16, .{ .gap = .{ .position_ns = 1500 * ms, .duration_ns = 250 * ms } });
    try std.testing.expectEqual(before_gap, fixture.requests);
    try expectNext(&reader, arena, 16, .{ .segment = .{
        .position_ns = 1750 * ms,
        .duration_ns = 1250 * ms,
        .reset_decoder = true,
        .init_bytes = LiveFixture.init_bytes,
        .bytes = "resume",
    } });
    try expectNext(&reader, arena, 16, .{ .segment = .{
        .position_ns = 3000 * ms,
        .duration_ns = 1000 * ms,
        .reset_decoder = false,
        .init_bytes = null,
        .bytes = "last",
    } });
    try expectNext(&reader, arena, 16, .waiting);

    fixture.snapshot = .ended;
    try std.testing.expect(try reader.refresh(arena));
    _ = snapshots.reset(.free_all);
    const at_end = fixture.requests;
    try expectNext(&reader, arena, 16, .end);
    try std.testing.expect(!try reader.refresh(arena));
    try std.testing.expectEqual(at_end, fixture.requests);
}
