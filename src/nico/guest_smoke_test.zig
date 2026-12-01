const std = @import("std");
const smoke = @import("guest_smoke.zig");
const http = @import("http.zig");
const Client = @import("client.zig").Client;

const Route = enum { search, details, listing, watch, comments, grant, manifest };
const workflow = [_]Route{ .search, .details, .listing, .watch, .comments, .grant, .manifest };
const playlist_url = "https://delivery.domand.nicovideo.jp/fixture-only/master";
const routes = std.StaticStringMap(Route).initComptime(.{
    .{ "https://nvapi.nicovideo.jp/v2/search/video", .search },
    .{ "https://ext.nicovideo.jp/api/getthumbinfo/sm101", .details },
    .{ "https://nvapi.nicovideo.jp/v2/mylists/20", .listing },
    .{ "https://www.nicovideo.jp/api/watch/v3_guest/sm101", .watch },
    .{ "https://nvcomment.nicovideo.jp/v1/threads", .comments },
    .{ "https://nvapi.nicovideo.jp/v1/watch/sm101/access-rights/hls", .grant },
    .{ playlist_url, .manifest },
});

const Override = struct {
    at: Route,
    result: union(enum) { status: u16, transport_error: anyerror, body: []const u8 },
};

/// In-process data for the developer smoke command and its tests.
pub const Fixture = struct {
    pub const options: smoke.Options = .{ .video_id = "sm101", .listing = .{ .kind = .mylist, .id = "20" } };

    requests: usize = 0,
    log: [workflow.len]?Route = @splat(null),
    change: ?Override = null,

    pub fn client(self: *Fixture, io: std.Io) Client {
        return .{ .io = io, .transport = .{ .context = self, .sendFn = send } };
    }

    fn send(context: *anyopaque, _: std.mem.Allocator, req: http.Request) !http.Response {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const address = if (std.mem.cutScalar(u8, req.url, '?')) |parts| parts[0] else req.url;
        const found = routes.get(address);
        if (self.requests < self.log.len) self.log[self.requests] = found;
        self.requests += 1;
        const route = found orelse return error.UnexpectedFixtureRequest;
        const method: std.http.Method = if (route == .comments or route == .grant) .POST else .GET;
        if (req.method != method or req.capture_delivery_cookie != (route == .grant))
            return error.UnexpectedFixtureRequest;
        if (route == .search and std.mem.find(u8, req.url, "tag=%E9%9F%B3%E6%A5%BD") == null)
            return error.UnexpectedFixtureRequest;
        var response: http.Response = .{ .status = 200, .body = switch (route) {
            .search =>
            \\{"meta":{"status":200},"data":{"items":[{"id":"sm101","title":"fixture-only-video-title","tags":[],"duration":2}],"totalCount":1}}
            ,
            .details =>
            \\<nicovideo_thumb_response status="ok"><thumb><video_id>sm101</video_id><title>fixture-only-video-title</title>
            \\<description>fixture-only-description</description><length>0:02</length><view_counter>0</view_counter></thumb></nicovideo_thumb_response>
            ,
            .listing =>
            \\{"meta":{"status":200},"data":{"mylist":{"name":"fixture-only-list-title","totalItemCount":1,
            \\"items":[{"watchId":"sm101","video":{"id":"sm101","title":"fixture-only-video-title","tags":["fixture-only-tag"]}}]}}}
            ,
            .watch =>
            \\{"meta":{"status":200},"data":{"video":{"id":"sm101","title":"fixture-only-video-title"},"client":{"watchTrackId":"fixture-only-track"},
            \\"media":{"domand":{"accessRightKey":"fixture-only-access","videos":[{"id":"fixture-only-video","isAvailable":true}],
            \\"audios":[{"id":"fixture-only-audio","isAvailable":true}]}},
            \\"comment":{"nvComment":{"server":"https://nvcomment.nicovideo.jp","threadKey":"fixture-only-thread","params":{"targets":[]}}}}}
            ,
            .comments =>
            \\{"meta":{"status":200},"data":{"threads":[{"comments":[{"vposMs":10,"body":"fixture-only-comment","userId":"fixture-only-author","commands":["fixture-only-style"]}]}]}}
            ,
            .grant => "{\"meta\":{\"status\":201},\"data\":{\"contentUrl\":\"" ++ playlist_url ++ "?fixture-only-ticket\"}}",
            .manifest =>
            \\#EXTM3U
            \\#EXT-X-VERSION:7
            \\#EXT-X-SESSION-KEY:METHOD=AES-128,URI="fixture-only-key"
            \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g",NAME="JA",URI="fixture-only-audio.m3u8"
            \\#EXT-X-STREAM-INF:BANDWIDTH=128000,AUDIO="g"
            \\fixture-only-video.m3u8
            ,
        } };
        if (route == .grant) {
            response.status = 201;
            response.set_cookies = &.{"domand_bid=fixture-only-delivery; Domain=.nicovideo.jp; Path=/; Secure; HttpOnly"};
        }
        if (self.change) |change| {
            if (route == change.at) switch (change.result) {
                .body => |body| response.body = body,
                .transport_error => |err| return err,
                .status => |status| return .{ .status = status, .body = "fixture-only-refusal-body" },
            };
        }
        return response;
    }
};

fn expectCalls(fixture: Fixture, report: smoke.Report, expected: []const Route) !void {
    try std.testing.expectEqual(expected.len, fixture.requests);
    try std.testing.expectEqual(expected.len, report.requests);
    for (expected, fixture.log[0..expected.len]) |route, logged| try std.testing.expectEqual(@as(?Route, route), logged);
}

fn expectCheck(check: anytype, status: smoke.Status, reason: ?smoke.Reason) !void {
    try std.testing.expectEqual(status, check.status);
    try std.testing.expectEqual(reason, check.reason);
    try std.testing.expectEqual(status == .passed, check.facts != null);
}

fn expectRedacted(arena: std.mem.Allocator, report: smoke.Report) !void {
    const json = try std.json.Stringify.valueAlloc(arena, report, .{});
    for ([_][]const u8{
        "fixture-only", "sm101",     "\"20\"",         "fixture-only-author", "https:", "nicovideo.jp", "domand_bid",
        "userId",       "threadKey", "accessRightKey", "ConnectionRefused",
    }) |sample| try std.testing.expect(std.mem.find(u8, json, sample) == null);
    inline for (.{ "id", "video_id", "listing_id", "title", "body", "url", "user_id", "delivery_cookie" }) |key|
        try std.testing.expect(std.mem.find(u8, json, "\"" ++ key ++ "\":") == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    try std.testing.expectEqual(@as(i64, @intCast(report.requests)), parsed.object.get("requests").?.integer);
}

test "guest smoke validates five public APIs with seven requests and no subsequent media reads" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var fixture: Fixture = .{};
    const report = try smoke.run(memory.allocator(), fixture.client(std.testing.io), Fixture.options);
    try expectCalls(fixture, report, &workflow);
    try std.testing.expect(report.passed());
    try std.testing.expectEqual(null, report.stopped_http_status);
    inline for (.{ report.search, report.details, report.public_list, report.comments, report.hls_manifest }) |check|
        try expectCheck(check, .passed, null);
    try std.testing.expectEqual(.public, report.search.facts.?.source);
    try std.testing.expectEqual(1, report.search.facts.?.parsed_items);
    try std.testing.expectEqual(1, report.search.facts.?.items_with_known_tags);
    try std.testing.expectEqual(0, report.search.facts.?.items_with_nonempty_tags);
    try std.testing.expectEqual(1, report.search.facts.?.items_with_duration);
    try std.testing.expect(report.details.facts.?.parsed_title_nonempty and report.details.facts.?.duration_available);
    try std.testing.expectEqual(1, report.public_list.facts.?.video_items);
    try std.testing.expectEqual(1, report.public_list.facts.?.items_with_nonempty_tags);
    try std.testing.expectEqual(1, report.comments.facts.?.parsed_comments);
    try std.testing.expectEqual(1, report.comments.facts.?.comments_with_commands);
    try std.testing.expectEqual(.master, report.hls_manifest.facts.?.playlist_kind);
    try std.testing.expectEqual(1, report.hls_manifest.facts.?.variants.?);
    try std.testing.expectEqual(1, report.hls_manifest.facts.?.audio_renditions.?);
    try std.testing.expect(report.hls_manifest.facts.?.segments == null);
    try expectRedacted(memory.allocator(), report);
}

test "guest smoke counts a root media playlist and stops before its init, key and segment" {
    const media =
        \\#EXTM3U
        \\#EXT-X-VERSION:7
        \\#EXT-X-TARGETDURATION:1
        \\#EXT-X-KEY:METHOD=AES-128,URI="fixture-only-key",IV=0x1
        \\#EXT-X-MAP:URI="fixture-only-init"
        \\#EXTINF:1,
        \\fixture-only-segment
        \\#EXT-X-ENDLIST
    ;
    var fixture: Fixture = .{ .change = .{ .at = .manifest, .result = .{ .body = media } } };
    const report = try smoke.run(std.testing.allocator, fixture.client(std.testing.io), Fixture.options);
    try expectCalls(fixture, report, &workflow);
    try std.testing.expect(report.passed());
    try std.testing.expectEqual(.media, report.hls_manifest.facts.?.playlist_kind);
    try std.testing.expectEqual(1, report.hls_manifest.facts.?.segments.?);
    try std.testing.expect(report.hls_manifest.facts.?.variants == null);
    try std.testing.expect(report.hls_manifest.facts.?.ended.? and report.hls_manifest.facts.?.has_segment_init_map.?);
}

test "guest smoke isolates a mismatched video response and accepts an empty comment list" {
    const wrong =
        \\<nicovideo_thumb_response status="ok"><thumb><video_id>sm102</video_id><title>fixture-only-other</title></thumb></nicovideo_thumb_response>
    ;
    var mismatch: Fixture = .{ .change = .{ .at = .details, .result = .{ .body = wrong } } };
    const report = try smoke.run(std.testing.allocator, mismatch.client(std.testing.io), Fixture.options);
    try expectCalls(mismatch, report, &workflow);
    try std.testing.expect(!report.passed());
    try expectCheck(report.details, .failed, .invalid_response);
    inline for (.{ report.search, report.public_list, report.comments, report.hls_manifest }) |check|
        try expectCheck(check, .passed, null);

    var empty: Fixture = .{ .change = .{ .at = .comments, .result = .{ .body =
        \\{"meta":{"status":200},"data":{"threads":[]}}
    } } };
    const empty_report = try smoke.run(std.testing.allocator, empty.client(std.testing.io), Fixture.options);
    try expectCalls(empty, empty_report, &workflow);
    try std.testing.expect(empty_report.passed());
    try std.testing.expectEqual(0, empty_report.comments.facts.?.parsed_comments);
}

test "guest smoke preserves previous results and stops on refusal, rate limit, cancellation or a transport error" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const cases = [_]struct { @FieldType(Override, "result"), smoke.Reason }{
        .{ .{ .status = 403 }, .access_denied },
        .{ .{ .status = 429 }, .rate_limited },
        .{ .{ .transport_error = error.Canceled }, .canceled },
        .{ .{ .transport_error = error.ConnectionRefused }, .transport_error },
        .{ .{ .transport_error = error.InvalidResponse }, .invalid_response },
        .{ .{ .transport_error = error.ResponseTooLarge }, .resource_limit },
    };
    for (cases) |case| {
        var fixture: Fixture = .{ .change = .{ .at = .details, .result = case[0] } };
        const report = try smoke.run(memory.allocator(), fixture.client(std.testing.io), Fixture.options);
        try expectCalls(fixture, report, workflow[0..2]);
        try std.testing.expect(!report.passed());
        try expectCheck(report.search, .passed, null);
        try expectCheck(report.details, .failed, case[1]);
        const expected_status: ?u16 = switch (case[0]) {
            .status => |code| code,
            else => null,
        };
        try std.testing.expectEqual(expected_status, report.stopped_http_status);
        inline for (.{ report.public_list, report.comments, report.hls_manifest }) |check|
            try expectCheck(check, .skipped, .stopped);
        try expectRedacted(memory.allocator(), report);
    }
}

test "guest smoke shares a failed watch dependency and honors a refusal inside the API envelope" {
    var fixture: Fixture = .{ .change = .{ .at = .watch, .result = .{ .body =
        \\{"meta":{"status":403},"data":{"reason":"fixture-only-denial"}}
    } } };
    const report = try smoke.run(std.testing.allocator, fixture.client(std.testing.io), Fixture.options);
    try expectCalls(fixture, report, workflow[0..4]);
    try std.testing.expect(!report.passed());
    try std.testing.expectEqual(null, report.stopped_http_status);
    inline for (.{ report.search, report.details, report.public_list }) |check| try expectCheck(check, .passed, null);
    inline for (.{ report.comments, report.hls_manifest }) |check| try expectCheck(check, .failed, .access_denied);
}

test "guest smoke rejects invalid identifiers, pages and private listings before contacting a service" {
    var fixture: Fixture = .{};
    const cases = [_]struct { smoke.Options, anyerror }{
        .{ .{ .video_id = "unknown", .listing = Fixture.options.listing }, error.InvalidVideoId },
        .{ .{ .video_id = "sm101", .listing = .{ .kind = .mylist, .id = "bad" } }, error.InvalidIdentifier },
        .{ .{ .video_id = "sm101", .listing = .{ .kind = .mylist, .id = "20", .page = 0 } }, error.InvalidPage },
        .{ .{ .video_id = "sm101", .listing = .{ .kind = .own_mylists } }, error.InvalidListingKind },
        .{ .{ .video_id = "sm101", .listing = .{ .kind = .own_mylist, .id = "20" } }, error.InvalidListingKind },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], smoke.run(std.testing.allocator, fixture.client(std.testing.io), case[0]));
        try std.testing.expectEqual(0, fixture.requests);
    }
}
