const std = @import("std");
const http = @import("http.zig");
const Client = @import("client.zig").Client;
const session = @import("session.zig");
const playback = @import("playback.zig");
const catalog = @import("catalog.zig");
const details = @import("details.zig");

pub const Fixture = struct {
    requests: usize = 0,
    media_reads: usize = 0,
    access_status: u16 = 201,

    pub fn client(self: *Fixture) Client {
        return .{ .io = std.testing.io, .transport = .{ .context = self, .sendFn = send } };
    }

    fn header(req: http.Request, name: []const u8) ?[]const u8 {
        for (req.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    fn send(context: *anyopaque, _: std.mem.Allocator, req: http.Request) !http.Response {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.requests += 1;
        const uri = try std.Uri.parse(req.url);
        const host = uri.host.?.percent_encoded;
        const path = uri.path.percent_encoded;
        const cred = header(req, "Cookie");
        const access = std.mem.eql(u8, host, "nvapi.nicovideo.jp") and std.mem.eql(u8, path, "/v1/watch/sm101/access-rights/hls");
        try std.testing.expectEqual(access, req.capture_delivery_cookie);
        if (std.mem.eql(u8, host, "nvapi.nicovideo.jp")) {
            try std.testing.expect(cred == null);
            if (std.mem.eql(u8, path, "/v2/search/video")) {
                try std.testing.expect(header(req, "X-Access-Right-Key") == null);
                try std.testing.expect(std.mem.indexOf(u8, req.url, "tag=%E7%8C%AB") != null);
                return .{ .status = 200, .body =
                \\{"meta":{"status":200},"data":{"items":[{"id":"sm101","title":"自作動画","tags":["猫"],
                \\"count":{"like":0,"mylist":3},"registeredAt":"2025-02-01T03:00:00Z","lastCommentTime":"2025-02-02T03:00:00Z"}],"totalCount":1}}
                };
            }
            if (std.mem.eql(u8, path, "/v2/mylists/20")) {
                try std.testing.expectEqual(.GET, req.method);
                try std.testing.expect(header(req, "X-Access-Right-Key") == null);
                return .{ .status = 200, .body =
                \\{"meta":{"status":200},"data":{"mylist":{"name":"公開リスト","totalItemCount":1,"items":[{"watchId":"sm101","video":{"title":"自作動画"}}]}}}
                };
            }
            try std.testing.expectEqualStrings("/v1/watch/sm101/access-rights/hls", path);
            try std.testing.expectEqual(.POST, req.method);
            try std.testing.expectEqualStrings("media-example", header(req, "X-Access-Right-Key").?);
            try std.testing.expectEqualStrings("{\"outputs\":[[\"v1\",\"a1\"]]}", req.body.?);
            return .{
                .status = self.access_status,
                .body = "{\"meta\":{\"status\":201},\"data\":{\"contentUrl\":\"https://delivery.domand.nicovideo.jp/test/master\"}}",
                .set_cookies = &.{ "other=irrelevant; Path=/", "domand_bid=delivery-example; Domain=.nicovideo.jp; Path=/; Secure; HttpOnly" },
            };
        }
        if (std.mem.eql(u8, host, "ext.nicovideo.jp")) {
            try std.testing.expectEqual(.GET, req.method);
            try std.testing.expectEqualStrings("/api/getthumbinfo/sm101", path);
            try std.testing.expect(cred == null and header(req, "X-Access-Right-Key") == null);
            return .{ .status = 200, .body =
            \\<nicovideo_thumb_response status="ok"><thumb><video_id>sm101</video_id><title>自作動画</title><length>0:02</length><view_counter>0</view_counter></thumb></nicovideo_thumb_response>
            };
        }
        if (std.mem.eql(u8, host, "www.nicovideo.jp")) {
            try std.testing.expectEqual(.GET, req.method);
            try std.testing.expectEqualStrings("/api/watch/v3_guest/sm101", path);
            try std.testing.expect(cred == null and header(req, "X-Access-Right-Key") == null);
            return .{ .status = 200, .body = "{\"meta\":{\"status\":200},\"data\":{\"video\":{\"id\":\"sm101\",\"title\":\"自作動画\"}," ++
                "\"client\":{\"watchTrackId\":\"local-track\"},\"media\":{\"domand\":{\"accessRightKey\":\"media-example\"," ++
                "\"videos\":[{\"id\":\"v1\",\"isAvailable\":true}],\"audios\":[{\"id\":\"a1\",\"isAvailable\":true}]}}," ++
                "\"comment\":{\"nvComment\":{\"server\":\"https://nvcomment.nicovideo.jp\",\"threadKey\":\"thread-example\"," ++
                "\"params\":{\"targets\":[]}}}}}" };
        }
        if (std.mem.eql(u8, host, "nvcomment.nicovideo.jp")) {
            try std.testing.expectEqual(.POST, req.method);
            try std.testing.expectEqualStrings("/v1/threads", path);
            try std.testing.expect(cred == null and header(req, "X-Access-Right-Key") == null);
            try std.testing.expect(std.mem.indexOf(u8, req.body.?, "thread-example") != null);
            return .{ .status = 200, .body = "{\"meta\":{\"status\":200},\"data\":{\"threads\":[{\"comments\":[{\"vposMs\":500,\"userId\":\"example-author\",\"body\":\"手作り\"}]}]}}" };
        }
        if (std.mem.eql(u8, host, "asset.domand.nicovideo.jp")) {
            try std.testing.expect(cred == null and header(req, "X-Access-Right-Key") == null);
            self.media_reads += 1;
            if (std.mem.eql(u8, path, "/test/video.cmfv")) {
                try std.testing.expectEqualStrings("bytes=12-15", header(req, "Range").?);
                return .{ .status = 206, .content_range = "bytes 12-15/48", .body = "VID0" };
            }
            try std.testing.expectEqualStrings("/test/audio.cmfa", path);
            try std.testing.expectEqualStrings("bytes=4-7", header(req, "Range").?);
            return .{ .status = 206, .content_range = "bytes 4-7/32", .body = "AUD0" };
        }
        try std.testing.expectEqualStrings("delivery.domand.nicovideo.jp", host);
        try std.testing.expectEqualStrings("domand_bid=delivery-example", cred.?);
        try std.testing.expect(header(req, "X-Access-Right-Key") == null);
        if (std.mem.eql(u8, path, "/test/master")) return .{ .status = 200, .body = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"j\",NAME=\"JA\",LANGUAGE=\"ja\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio\"\n" ++
            "#EXT-X-STREAM-INF:BANDWIDTH=100000,AUDIO=\"j\"\nvideo\n" };
        if (std.mem.eql(u8, path, "/test/video")) return .{ .status = 200, .body = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MAP:URI=\"video-init\"\n#EXTINF:2,\n" ++
            "#EXT-X-BYTERANGE:4@12\nhttps://asset.domand.nicovideo.jp/test/video.cmfv\n#EXT-X-ENDLIST\n" };
        if (std.mem.eql(u8, path, "/test/audio")) return .{ .status = 200, .body = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MAP:URI=\"audio-init\"\n#EXTINF:2,\n" ++
            "#EXT-X-BYTERANGE:4@4\nhttps://asset.domand.nicovideo.jp/test/audio.cmfa\n#EXT-X-ENDLIST\n" };
        if (std.mem.eql(u8, path, "/test/video-init")) return .{ .status = 200, .body = "VINI" };
        try std.testing.expectEqualStrings("/test/audio-init", path);
        return .{ .status = 200, .body = "AINI" };
    }
};

test "guest search, listing, details, media and comments traverse the production client" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const arena = store.allocator();
    var fixture: Fixture = .{};
    const client = fixture.client();
    try std.testing.expect(!client.hasSession());
    const results = try catalog.search(arena, client, .{ .term = "猫", .mode = .tag, .sort = .views });
    try std.testing.expectEqual(.public, results.source);
    try std.testing.expectEqualStrings("自作動画", results.items[0].title);
    const collection = try catalog.list(arena, client, .{ .kind = .mylist, .id = "20" });
    try std.testing.expectEqual(.public, collection.source);
    try std.testing.expectEqualStrings(results.items[0].id, collection.items[0].id);
    const record = try details.load(arena, client, collection.items[0].id);
    try std.testing.expectEqualStrings(results.items[0].title, record.title);
    try std.testing.expectEqual(2, record.duration_seconds.?);
    try std.testing.expectEqual(0, record.views.?);
    const opened = try session.open(arena, client, record.id, 1, .{});
    try std.testing.expect(!opened.watch.signed);
    try std.testing.expect(opened.audio != null);
    try std.testing.expectEqual(2000000000, opened.video.durationNs());
    var cursor = opened.video.cursor();
    const frame = (try cursor.next(arena, client, opened.source.delivery_cookie, 128)).?;
    try std.testing.expectEqualStrings("VINI", frame.init_bytes.?);
    try std.testing.expectEqualStrings("VID0", frame.bytes);
    try std.testing.expectEqual(null, try cursor.next(arena, client, opened.source.delivery_cookie, 128));
    var audio_cursor = opened.audio.?.cursor();
    const sound = (try audio_cursor.next(arena, client, opened.source.delivery_cookie, 128)).?;
    try std.testing.expectEqualStrings("AINI", sound.init_bytes.?);
    try std.testing.expectEqualStrings("AUD0", sound.bytes);
    try std.testing.expectEqual(null, try audio_cursor.next(arena, client, opened.source.delivery_cookie, 128));
    const comments = try playback.comments(arena, client, opened.watch);
    try std.testing.expectEqualStrings("手作り", comments[0].body);
    try std.testing.expectEqual(500, comments[0].position_ms);
    try std.testing.expectEqual(2, fixture.media_reads);
    try std.testing.expectEqual(13, fixture.requests);
}

test "unsuitable routes, service refusals and absent account grants stop without extra requests" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const arena = store.allocator();
    var fixture: Fixture = .{ .access_status = 403 };
    const guest = fixture.client();
    try std.testing.expectError(error.SignInRequired, guest.get(arena, "https://nvapi.nicovideo.jp/v1/users/me", false));
    try std.testing.expectError(error.SignInRequired, guest.get(arena, "https://www.nicovideo.jp/api/watch/v3/sm101", false));
    try std.testing.expectError(error.SignInRequired, guest.get(arena, "https://nvapi.nicovideo.jp/v2/search/video", true));
    try std.testing.expectError(error.SignInRequired, guest.access(arena, "https://nvapi.nicovideo.jp/v1/watch/sm101/access-rights/hls", true, "no", "{}"));
    try std.testing.expectError(error.UnapprovedEndpoint, guest.access(arena, "https://nvcomment.nicovideo.jp/v1/threads", false, "no", "{}"));
    try std.testing.expectError(error.UnapprovedEndpoint, guest.threads(arena, "https://nvcomment.nicovideo.jp/v1/threads?x=yes", "{}"));
    try std.testing.expectError(error.UnapprovedEndpoint, guest.delivery(arena, "https://nvcomment.nicovideo.jp/item", "delivery-example", null, 4));
    try std.testing.expectError(error.SignInRequired, catalog.list(arena, guest, .{ .kind = .own_mylists }));
    try std.testing.expectEqual(0, fixture.requests);
    try std.testing.expectError(error.AccessDenied, session.open(arena, guest, "sm101", 1, .{}));
    try std.testing.expectEqual(2, fixture.requests);
}
