//! First-party watch information, HLS authorization and Japanese comment threads.
//! The caller supplies an arena for each playback and an HTTP client. All strings
//! and slices in a result live in that arena. Keep playback grants in memory.
const std = @import("std");
const c = @import("common.zig");
const Allocator = std.mem.Allocator;
const Json = c.Json;
const Text = []const u8;
const Strings = []const Text;
const max_json_bytes = 8 * 1024 * 1024;
const max_comments = 15_000;

pub const Quality = enum { auto, economy, high };

pub const Track = struct {
    id: Text,
    quality_level: i64,

    fn lowerQuality(_: void, lhs: Track, rhs: Track) bool {
        return lhs.quality_level < rhs.quality_level;
    }
};

pub const Publisher = struct {
    kind: enum { user, channel },
    id: Text,
    name: Text,
};

pub const CommentService = struct {
    server: Text,
    thread_key: Text,
    params: Json,
};

pub const Watch = struct {
    request_id: Text,
    id: Text,
    title: Text,
    description: Text,
    duration_seconds: ?u64,
    registered_at: Text,
    views: ?u64,
    comment_count: ?u64,
    publisher: ?Publisher,
    /// null means the service supplied no tag listing. An empty slice is a known empty listing.
    tags: ?Strings,
    signed: bool,
    watch_track_id: Text,
    access_key: Text,
    /// Available, unique tracks in ascending service quality order.
    videos: []const Track,
    audios: []const Track,
    comment_service: ?CommentService,
};

pub const Source = struct {
    playlist: Text,
    /// The delivery credential, scoped to the delivery host by the HTTP client.
    delivery_cookie: Text,
};

pub const Author = struct {
    id: Text,
    /// Anonymous IDs can only match comments on this one video.
    video_id: ?Text,

    pub fn eql(lhs: Author, rhs: Author) bool {
        if (!std.mem.eql(u8, lhs.id, rhs.id)) return false;
        if (lhs.video_id) |video| return rhs.video_id != null and std.mem.eql(u8, video, rhs.video_id.?);
        return rhs.video_id == null;
    }
};

pub const Comment = struct {
    position_ms: u32,
    body: Text,
    commands: Strings,
    author: ?Author,

    fn earlier(_: void, lhs: Comment, rhs: Comment) bool {
        return lhs.position_ms < rhs.position_ms;
    }
};

fn responseData(arena: Allocator, body: Text) !Json {
    const data = try c.envelope(try c.json(arena, body));
    if (data != .object) return error.InvalidResponse;
    return data;
}

/// A numeric watch URL can refer to a different canonical sm/nm/so ID.
pub fn watch(arena: Allocator, client: anytype, id: Text, action_ms: u64) !Watch {
    if (!c.validVideoId(id)) return error.InvalidVideoId;
    if (client.hasSession()) {
        return readWatch(arena, client, id, action_ms, true) catch |err| switch (err) {
            error.SignInRequired => readWatch(arena, client, id, action_ms, false),
            else => |other| return other,
        };
    }
    return readWatch(arena, client, id, action_ms, false);
}

fn readWatch(arena: Allocator, client: anytype, id: Text, action_ms: u64, signed: bool) !Watch {
    const route = if (signed) "v3" else "v3_guest";
    const url = try arena.print("https://www.nicovideo.jp/api/watch/{s}/{s}?actionTrackId=AAAAAAAAAA_{d}", .{ route, id, action_ms });
    return parseWatch(arena, id, signed, try client.get(arena, url, signed));
}

pub fn parseWatch(arena: Allocator, request_id: Text, signed: bool, body: Text) !Watch {
    if (!c.validVideoId(request_id)) return error.InvalidVideoId;
    const data = try responseData(arena, body);
    const video = c.field(data, "video");
    if (video != .object) return error.InvalidResponse;
    const id = c.string(c.field(video, "id"));
    if (!c.validVideoId(id)) return error.InvalidResponse;
    if (!c.digits(request_id, 20) and !std.mem.eql(u8, request_id, id)) return error.VideoMismatch;

    const count = c.field(video, "count");
    const domand = c.field(c.field(data, "media"), "domand");
    const service = c.field(c.field(data, "comment"), "nvComment");
    const server = c.string(c.field(service, "server"));
    const thread_key = c.string(c.field(service, "threadKey"));
    const params = c.field(service, "params");
    const channel = try publisher(arena, c.field(data, "channel"), .channel);
    const tags = c.list(c.field(c.field(data, "tag"), "items")) orelse c.list(c.field(c.field(data, "tags"), "items"));

    return .{
        .request_id = try arena.dupe(u8, request_id),
        .id = id,
        .title = c.string(c.field(video, "title")),
        .description = c.string(c.field(video, "description")),
        .duration_seconds = c.natural(c.field(video, "duration")),
        .registered_at = c.string(c.field(video, "registeredAt")),
        .views = c.natural(c.field(count, "view")),
        .comment_count = c.natural(c.field(count, "comment")),
        .publisher = channel orelse try publisher(arena, c.field(data, "owner"), .user),
        .tags = if (tags) |items| try videoTags(arena, items) else null,
        .signed = signed,
        .watch_track_id = c.string(c.field(c.field(data, "client"), "watchTrackId")),
        .access_key = c.string(c.field(domand, "accessRightKey")),
        .videos = try availableTracks(arena, c.field(domand, "videos")),
        .audios = try availableTracks(arena, c.field(domand, "audios")),
        .comment_service = if (c.commentBase(server) and thread_key.len != 0 and params == .object)
            .{ .server = server, .thread_key = thread_key, .params = params }
        else
            null,
    };
}

fn publisher(arena: Allocator, item: Json, kind: @FieldType(Publisher, "kind")) !?Publisher {
    if (item != .object) return null;
    const raw_id = try c.idString(arena, c.field(item, "id"));
    const id = if (kind == .channel) std.mem.cutPrefix(u8, raw_id, "ch") orelse raw_id else raw_id;
    const limit: usize = if (kind == .channel) 12 else 9;
    const name = c.trimSpace(c.string(c.field(item, "name")));
    const label = if (name.len == 0) c.trimSpace(c.string(c.field(item, "nickname"))) else name;
    if (label.len == 0 and !c.digits(id, limit)) return null;
    return .{ .kind = kind, .name = label, .id = if (c.digits(id, limit)) id else "" };
}

fn control(cp: u21) bool {
    return cp < 32 or (cp >= 0x7f and cp <= 0x9f);
}

fn validTag(name: Text) bool {
    if (name.len == 0 or name.len > 2000 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    var count: usize = 0;
    var visible = false;
    while (it.nextCodepoint()) |cp| {
        count += 1;
        if (count > 500 or control(cp)) return false;
        visible = visible or !c.isSpace(cp);
    }
    return visible;
}

fn videoTags(arena: Allocator, items: []const Json) !Strings {
    var tags: std.ArrayList(Text) = .empty;
    for (items) |item| {
        const name = c.string(c.field(item, "name"));
        if (!validTag(name)) continue;
        for (tags.items) |tag| {
            if (std.mem.eql(u8, tag, name)) break;
        } else {
            try tags.append(arena, name);
            if (tags.items.len == 24) break;
        }
    }
    return tags.items;
}

fn availableTracks(arena: Allocator, value: Json) ![]const Track {
    const items = c.list(value) orelse return &.{};
    var tracks: std.ArrayList(Track) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    for (items) |item| {
        if (!(c.flag(c.field(item, "isAvailable")) orelse false)) continue;
        const id = c.string(c.field(item, "id"));
        if (id.len == 0 or (try seen.getOrPut(arena, id)).found_existing) continue;
        const level = c.field(item, "qualityLevel");
        try tracks.append(arena, .{ .id = id, .quality_level = if (level == .integer) level.integer else 0 });
    }
    std.mem.sort(Track, tracks.items, {}, Track.lowerQuality);
    return tracks.items;
}

fn select(tracks: []const Track, quality: Quality) []const Track {
    return switch (quality) {
        .auto => tracks,
        .economy => tracks[0..1],
        .high => tracks[tracks.len - 1 ..],
    };
}

fn accessPayload(arena: Allocator, w: Watch, quality: Quality) !Text {
    if (w.videos.len == 0 or w.audios.len == 0) return error.NoPlayableTracks;
    const videos = select(w.videos, quality);
    const audios = select(w.audios, quality);
    var body: std.Io.Writer.Allocating = .init(arena);
    defer body.deinit();
    var writer: std.json.Stringify = .{ .writer = &body.writer };
    try writer.beginObject();
    try writer.objectField("outputs");
    try writer.beginArray();
    for (videos) |v| {
        for (audios) |a| {
            try writer.write([2]Text{ v.id, a.id });
            if (body.written().len > max_json_bytes - 2) return error.ResponseTooLarge;
        }
    }
    try writer.endArray();
    try writer.endObject();
    return try body.toOwnedSlice();
}

/// Request a playback grant only for tracks that the watch API made available.
pub fn open(arena: Allocator, client: anytype, w: Watch, quality: Quality) !Source {
    if (!c.validVideoId(w.request_id)) return error.InvalidVideoId;
    if (w.watch_track_id.len == 0 or w.access_key.len == 0) return error.NoPlayableTracks;
    for (w.access_key) |byte| if (byte < 0x20 or byte >= 0x7f) return error.InvalidResponse;
    const query = try c.encode(arena, w.watch_track_id);
    const url = try arena.print("https://nvapi.nicovideo.jp/v1/watch/{s}/access-rights/hls?actionTrackId={s}", .{ w.request_id, query });
    const response = try client.access(arena, url, w.signed, w.access_key, try accessPayload(arena, w, quality));
    const data = try responseData(arena, response.body);
    const playlist = c.string(c.field(data, "contentUrl"));
    if (!c.deliveryUrl(playlist, true)) return error.UnsupportedDeliveryUrl;
    const cookie = response.delivery_cookie orelse return error.MissingDeliveryGrant;
    if (cookie.len == 0) return error.MissingDeliveryGrant;
    return .{ .playlist = playlist, .delivery_cookie = cookie };
}

/// Use the bounded thread params from watch(), preserving optional server fields.
pub fn comments(arena: Allocator, client: anytype, w: Watch) ![]const Comment {
    const service = w.comment_service orelse return error.CommentsUnavailable;
    if (!c.commentBase(service.server) or service.thread_key.len == 0 or service.params != .object) return error.CommentsUnavailable;
    var params: Json = .{ .object = try service.params.object.clone(arena) };
    try params.object.put(arena, "language", .{ .string = "ja-jp" });
    const payload = try std.json.Stringify.valueAlloc(arena, .{
        .params = params,
        .threadKey = service.thread_key,
        .additionals = Json{ .object = .empty },
    }, .{});
    if (payload.len > max_json_bytes) return error.ResponseTooLarge;
    const url = try arena.print("{s}/v1/threads", .{std.mem.trimEnd(u8, service.server, "/")});
    return parseComments(arena, w.id, try client.threads(arena, url, payload));
}

pub const CommentView = enum { list, overlay };

/// Preserve art spacing and newlines. The scrolling overlay and reading panel
/// have separate limits, measured in Unicode scalars and lines.
pub fn formatComment(arena: Allocator, raw: Text, mode: CommentView) !Text {
    const view = std.unicode.Utf8View.init(raw) catch return error.InvalidResponse;
    const max_chars: usize = if (mode == .list) 4096 else 240;
    const max_lines: usize = if (mode == .list) 64 else 12;
    var text: std.ArrayList(u8) = .empty;
    try text.ensureTotalCapacity(arena, @min(raw.len, max_chars * 4));
    var it = view.iterator();
    var count: usize = 0;
    var lines: usize = 1;
    var visible = false;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        const part: Text = switch (cp) {
            '\r' => blk: {
                if (it.i < raw.len and raw[it.i] == '\n') it.i += 1;
                break :blk "\n";
            },
            '\n' => "\n",
            '\t' => "　",
            else => if (control(cp)) continue else slice,
        };
        const newline = part[0] == '\n';
        if (count == max_chars or (newline and lines == max_lines)) {
            if (mode == .list) {
                if (!visible and c.isSpace(cp)) {
                    while (it.nextCodepoint()) |tail| {
                        if (!c.isSpace(tail) and !control(tail)) break;
                    } else return "";
                }
                text.shrinkRetainingCapacity(std.mem.trimEnd(u8, text.items, "\n").len);
                try text.appendSlice(arena, "…");
                visible = true;
            }
            break;
        }
        if (newline) lines += 1;
        visible = visible or !c.isSpace(cp);
        try text.appendSlice(arena, part);
        count += 1;
    }
    return if (visible) text.items else "";
}

fn commentAuthor(video: Text, user: Json, commands: Strings) ?Author {
    const id = c.string(user);
    if (id.len == 0) return null;
    const prefixed = std.mem.cutPrefix(u8, id, "nvc:");
    const anonymous = prefixed != null or for (commands) |command| {
        if (std.mem.eql(u8, command, "184")) break true;
    } else false;
    if (anonymous) {
        const token = prefixed orelse id;
        if (token.len != 27 or !c.validVideoId(video) or c.digits(video, 20)) return null;
        for (token) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return null;
        return .{ .id = id, .video_id = video };
    }
    if (!c.digits(id, 20) or id[0] == '0') return null;
    return .{ .id = id, .video_id = null };
}

fn commentCommands(arena: Allocator, value: Json) !Strings {
    const items = c.list(value) orelse return &.{};
    var commands: std.ArrayList(Text) = .empty;
    for (items) |item| {
        if (item == .string) try commands.append(arena, item.string);
    }
    return commands.items;
}

pub fn parseComments(arena: Allocator, video_id: Text, body: Text) ![]const Comment {
    const data = try responseData(arena, body);
    const threads = c.list(c.field(data, "threads")) orelse return error.InvalidResponse;
    const scope = if (c.validVideoId(video_id)) try arena.dupe(u8, video_id) else "";
    var result: std.ArrayList(Comment) = .empty;
    outer: for (threads) |thread| {
        const rows = c.list(c.field(thread, "comments")) orelse return error.InvalidResponse;
        for (rows) |row| {
            const ms_value = c.field(row, "vposMs");
            const ms = if (ms_value == .null) 0 else c.natural(ms_value) orelse continue;
            if (ms > 86_400_000) continue;
            const text = try formatComment(arena, c.string(c.field(row, "body")), .list);
            if (text.len == 0) continue;
            const commands = try commentCommands(arena, c.field(row, "commands"));
            try result.append(arena, .{
                .position_ms = @intCast(ms),
                .body = text,
                .commands = commands,
                .author = commentAuthor(scope, c.field(row, "userId"), commands),
            });
            if (result.items.len == max_comments) break :outer;
        }
    }
    std.mem.sort(Comment, result.items, {}, Comment.earlier);
    return result.items;
}

// These service responses are synthetic. The tests have no network or profile access.
const fixture_watch =
    \\{"meta":{"status":200},"data":{
    \\ "video":{"id":"sm101","title":"テスト映像","description":"サンプル","duration":76,"count":{"view":0,"comment":3}},
    \\ "owner":{"id":42,"nickname":"投稿者の例"},"tag":{"items":[{"name":"一"},{"name":"一"},{"name":"　"},{"name":"二"}]},
    \\ "media":{"domand":{"accessRightKey":"example-grant",
    \\   "videos":[{"id":"large","qualityLevel":8,"isAvailable":true},{"id":"unused","qualityLevel":100,"isAvailable":false},
    \\             {"id":"small","qualityLevel":0,"isAvailable":true},{"id":"small","qualityLevel":1,"isAvailable":true}],
    \\   "audios":[{"id":"full","qualityLevel":2,"isAvailable":true},{"id":"light","qualityLevel":1,"isAvailable":true}]}},
    \\ "client":{"watchTrackId":"sample+ /"},
    \\ "comment":{"nvComment":{"server":"https://public.nvcomment.nicovideo.jp/","threadKey":"example-thread",
    \\ "params":{"language":"en-us","targets":[{"id":"1","fork":"main"}],"futureField":true}}}
    \\}}
;

const fixture_access =
    \\{"meta":{"status":201},"data":{"contentUrl":"https://delivery.domand.nicovideo.jp/example/master?variant=1"}}
;

const fixture_comments =
    \\{"meta":{"status":200},"data":{"threads":[
    \\ {"comments":[
    \\   {"body":"次","vposMs":300},
    \\   {"body":"　A\r\n B\tあ\u0002","vposMs":42,"userId":"123","commands":["ue","green"]},
    \\   {"body":"早過ぎる","vposMs":-1},
    \\   {"body":"　\r\n","vposMs":0},
    \\   {"body":"遅過ぎる","vposMs":86400001}]},
    \\ {"comments":[
    \\   {"body":"同時刻","vposMs":42,"commands":["184"],"userId":"nvc:aaaaaaaaaaaaaaaaaaaaaaaaaaa"},
    \\   {"body":"先頭","vposMs":0,"userId":{"invalid":true}}]}
    \\]}}
;

const FixtureClient = struct {
    signed: bool = false,
    signed_get_error: ?anyerror = null,
    signed_get_response: ?Text = null,
    watch_response: Text = fixture_watch,
    access_response: Text = fixture_access,
    comments_response: Text = fixture_comments,
    cookie: ?Text = "in-memory-example",
    get_calls: usize = 0,
    access_calls: usize = 0,
    comment_calls: usize = 0,
    last_url: Text = "",
    last_signed: bool = false,
    last_key: Text = "",
    last_body: Text = "",

    pub fn hasSession(self: *FixtureClient) bool {
        return self.signed;
    }

    pub fn get(self: *FixtureClient, _: Allocator, url: Text, signed: bool) !Text {
        self.get_calls += 1;
        self.last_url = url;
        self.last_signed = signed;
        if (signed) {
            if (self.signed_get_error) |err| return err;
            if (self.signed_get_response) |response| return response;
        }
        return self.watch_response;
    }

    pub fn access(self: *FixtureClient, _: Allocator, url: Text, signed: bool, key: Text, payload: Text) !struct { body: Text, delivery_cookie: ?Text } {
        self.access_calls += 1;
        self.last_url = url;
        self.last_signed = signed;
        self.last_key = key;
        self.last_body = payload;
        return .{ .body = self.access_response, .delivery_cookie = self.cookie };
    }

    pub fn threads(self: *FixtureClient, _: Allocator, url: Text, payload: Text) !Text {
        self.comment_calls += 1;
        self.last_url = url;
        self.last_body = payload;
        return self.comments_response;
    }
};

test "watch and access request grant only for the selected available tracks" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    for ([_]bool{ false, true }) |signed| {
        var client: FixtureClient = .{ .signed = signed };
        const w = try watch(arena, &client, "sm101", 1234);
        try std.testing.expectEqualStrings(if (signed) "https://www.nicovideo.jp/api/watch/v3/sm101?actionTrackId=AAAAAAAAAA_1234" else "https://www.nicovideo.jp/api/watch/v3_guest/sm101?actionTrackId=AAAAAAAAAA_1234", client.last_url);
        try std.testing.expectEqual(signed, client.last_signed);
        try std.testing.expectEqualStrings("テスト映像", w.title);
        try std.testing.expectEqual(@as(?u64, 76), w.duration_seconds);
        try std.testing.expectEqual(@as(?u64, 0), w.views);
        try std.testing.expectEqualStrings("42", w.publisher.?.id);
        try std.testing.expectEqualStrings("投稿者の例", w.publisher.?.name);
        try std.testing.expectEqual(@as(usize, 2), w.tags.?.len);
        try std.testing.expectEqualStrings("二", w.tags.?[1]);
        const cases = [_]struct { Quality, Text }{
            .{ .auto, "{\"outputs\":[[\"small\",\"light\"],[\"small\",\"full\"],[\"large\",\"light\"],[\"large\",\"full\"]]}" },
            .{ .economy, "{\"outputs\":[[\"small\",\"light\"]]}" },
            .{ .high, "{\"outputs\":[[\"large\",\"full\"]]}" },
        };
        for (cases) |case| {
            const source = try open(arena, &client, w, case[0]);
            try std.testing.expectEqualStrings("https://nvapi.nicovideo.jp/v1/watch/sm101/access-rights/hls?actionTrackId=sample%2B%20%2F", client.last_url);
            try std.testing.expectEqual(signed, client.last_signed);
            try std.testing.expectEqualStrings("example-grant", client.last_key);
            try std.testing.expectEqualStrings(case[1], client.last_body);
            try std.testing.expectEqualStrings("https://delivery.domand.nicovideo.jp/example/master?variant=1", source.playlist);
            try std.testing.expectEqualStrings("in-memory-example", source.delivery_cookie);
        }
        try std.testing.expectEqual(@as(usize, 1), client.get_calls);
        try std.testing.expectEqual(@as(usize, 3), client.access_calls);
        try std.testing.expectEqual(@as(usize, 0), client.comment_calls);
    }
}

test "metadata without playback, numeric watch aliases, channel ownership, empty tags" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const body =
        \\{"meta":{"status":200},"data":{"video":{"id":"so301","title":"作品"},"channel":{"id":"ch22","name":"制作例"},"tags":{"items":[]}}}
    ;
    const w = try parseWatch(arena, "107", false, body);
    try std.testing.expectEqualStrings("so301", w.id);
    try std.testing.expectEqualStrings("107", w.request_id);
    try std.testing.expectEqual(.channel, w.publisher.?.kind);
    try std.testing.expectEqualStrings("22", w.publisher.?.id);
    try std.testing.expect(w.duration_seconds == null);
    try std.testing.expect(w.tags.?.len == 0);
    var client: FixtureClient = .{};
    try std.testing.expectError(error.NoPlayableTracks, open(arena, &client, w, .auto));
    try std.testing.expectError(error.CommentsUnavailable, comments(arena, &client, w));
    try std.testing.expectEqual(@as(usize, 0), client.access_calls + client.comment_calls);
    try std.testing.expectError(error.VideoMismatch, parseWatch(arena, "sm102", false, body));
}

test "guest watch falls back from blank channel and display names to the publisher nickname" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var client: FixtureClient = .{ .watch_response =
        \\{"meta":{"status":200},"data":{"video":{"id":"sm101"},"channel":{"name":"　"},"owner":{"id":42,"name":"　","nickname":"　作者　"}}}
    };
    const w = try watch(memory.allocator(), &client, "sm101", 1);
    try std.testing.expectEqual(.user, w.publisher.?.kind);
    try std.testing.expectEqualStrings("42", w.publisher.?.id);
    try std.testing.expectEqualStrings("作者", w.publisher.?.name);
}

test "watch and HLS refusal and malformed grants terminate the request" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var client: FixtureClient = .{};
    try std.testing.expectError(error.InvalidVideoId, watch(arena, &client, "../sm101", 0));
    try std.testing.expectEqual(@as(usize, 0), client.get_calls);
    client.watch_response = "{\"meta\":{\"status\":403}}";
    try std.testing.expectError(error.AccessDenied, watch(arena, &client, "sm101", 0));
    try std.testing.expectEqual(@as(usize, 1), client.get_calls);
    const w = try parseWatch(arena, "sm101", false, fixture_watch);
    client.access_response = "{\"meta\":{\"status\":429}}";
    try std.testing.expectError(error.RateLimited, open(arena, &client, w, .high));
    client.access_response = "{\"meta\":{\"status\":200},\"data\":{\"contentUrl\":\"https://example.invalid/v\"}}";
    try std.testing.expectError(error.UnsupportedDeliveryUrl, open(arena, &client, w, .auto));
    client.access_response = fixture_access;
    client.cookie = null;
    try std.testing.expectError(error.MissingDeliveryGrant, open(arena, &client, w, .economy));
    var unavailable = w;
    unavailable.videos = &.{};
    try std.testing.expectError(error.NoPlayableTracks, open(arena, &client, unavailable, .auto));
    try std.testing.expectEqual(@as(usize, 3), client.access_calls);
}

test "an expired profile can watch public media as guest, denial and throttling stop immediately" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    for ([_]bool{ false, true }) |http_error| {
        var client: FixtureClient = .{ .signed = true };
        if (http_error) client.signed_get_error = error.SignInRequired else client.signed_get_response = "{\"meta\":{\"status\":401}}";
        const w = try watch(arena, &client, "sm101", 99);
        try std.testing.expect(!w.signed);
        try std.testing.expectEqual(@as(usize, 2), client.get_calls);
        try std.testing.expectEqualStrings("https://www.nicovideo.jp/api/watch/v3_guest/sm101?actionTrackId=AAAAAAAAAA_99", client.last_url);
        _ = try open(arena, &client, w, .high);
        try std.testing.expect(!client.last_signed);
    }
    for ([_]anyerror{ error.AccessDenied, error.RateLimited, error.Canceled }) |failure| {
        var client: FixtureClient = .{ .signed = true, .signed_get_error = failure };
        try std.testing.expectError(failure, watch(arena, &client, "sm101", 0));
        try std.testing.expectEqual(@as(usize, 1), client.get_calls);
        try std.testing.expectEqual(@as(usize, 0), client.access_calls);
    }
}

test "Japanese comment request preserves targets, ordering on ties, art, scoped authors" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var client: FixtureClient = .{ .signed = true };
    const w = try watch(arena, &client, "sm101", 0);
    const rows = try comments(arena, &client, w);
    try std.testing.expectEqualStrings("https://public.nvcomment.nicovideo.jp/v1/threads", client.last_url);
    const body = try c.json(arena, client.last_body);
    const params = c.field(body, "params");
    try std.testing.expectEqualStrings("example-thread", c.string(c.field(body, "threadKey")));
    try std.testing.expectEqualStrings("ja-jp", c.string(c.field(params, "language")));
    try std.testing.expectEqualStrings("en-us", c.string(c.field(w.comment_service.?.params, "language")));
    try std.testing.expectEqualStrings("main", c.string(c.field(c.list(c.field(params, "targets")).?[0], "fork")));
    try std.testing.expect(c.flag(c.field(params, "futureField")).?);
    try std.testing.expect(c.field(body, "additionals").object.count() == 0);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("先頭", rows[0].body);
    try std.testing.expect(rows[0].author == null);
    try std.testing.expectEqual(@as(u32, 42), rows[1].position_ms);
    try std.testing.expectEqualStrings("　A\n B　あ", rows[1].body);
    try std.testing.expectEqualStrings("green", rows[1].commands[1]);
    try std.testing.expect(rows[1].author.?.eql(.{ .id = "123", .video_id = null }));
    try std.testing.expectEqualStrings("同時刻", rows[2].body);
    try std.testing.expectEqualStrings("sm101", rows[2].author.?.video_id.?);
    try std.testing.expect(!rows[2].author.?.eql(.{ .id = rows[2].author.?.id, .video_id = "sm102" }));
    try std.testing.expectEqual(@as(u32, 300), rows[3].position_ms);
    try std.testing.expectEqual(@as(usize, 0), client.access_calls);
}

test "comment host, authorization, and schema failures keep playback independent" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var client: FixtureClient = .{};
    var w = try watch(arena, &client, "sm101", 2);
    client.comments_response = "{\"meta\":{\"status\":401}}";
    try std.testing.expectError(error.SignInRequired, comments(arena, &client, w));
    client.comments_response = "{\"meta\":{\"status\":200},\"data\":{\"threads\":{}}}";
    try std.testing.expectError(error.InvalidResponse, comments(arena, &client, w));
    w.comment_service.?.server = "https://public.nvcomment.nicovideo.jp.example.invalid";
    try std.testing.expectError(error.CommentsUnavailable, comments(arena, &client, w));
    try std.testing.expectEqual(@as(usize, 2), client.comment_calls);
    _ = try open(arena, &client, w, .economy);
    try std.testing.expectEqual(@as(usize, 1), client.access_calls);
}

fn fixtureText(arena: Allocator, piece: Text, count: usize, tail: Text) !Text {
    var text: std.Io.Writer.Allocating = .init(arena);
    defer text.deinit();
    try text.writer.splatBytesAll(piece, count);
    try text.writer.writeAll(tail);
    return text.toOwnedSlice();
}

test "comment formatting counts Unicode scalars, newlines, controls and blank text" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const japanese = try fixtureText(arena, "字", 4096, "");
    try std.testing.expectEqualStrings(try fixtureText(arena, "字", 4096, "…"), try formatComment(arena, try fixtureText(arena, "字", 4096, "残"), .list));
    try std.testing.expectEqualStrings(japanese, try formatComment(arena, try fixtureText(arena, "字", 4096, "\x7f"), .list));
    try std.testing.expectEqualStrings(try fixtureText(arena, "字", 240, ""), try formatComment(arena, japanese, .overlay));
    try std.testing.expectEqualStrings(try fixtureText(arena, "a\n", 11, "a"), try formatComment(arena, try fixtureText(arena, "a\r\n", 14, ""), .overlay));
    try std.testing.expectEqualStrings(try fixtureText(arena, "a\n", 63, "z…"), try formatComment(arena, try fixtureText(arena, "a\r", 63, "z\nmore"), .list));
    try std.testing.expectEqualStrings("", try formatComment(arena, try fixtureText(arena, "　", 4097, ""), .list));
    try std.testing.expectEqualStrings("", try formatComment(arena, "\u{85}\t　\n", .list));
    try std.testing.expectError(error.InvalidResponse, formatComment(arena, "\xff", .list));
    try std.testing.expect(commentAuthor("sm101", .{ .string = "007" }, &.{}) == null);
    try std.testing.expect(commentAuthor("sm101", .{ .string = "9" }, &.{"184"}) == null);
    const anonymous = Json{ .string = try fixtureText(arena, "a", 27, "") };
    try std.testing.expect(commentAuthor("123", anonymous, &.{"184"}) == null);
    try std.testing.expect(commentAuthor("sm101", anonymous, &.{"184"}).?.video_id != null);
}

test "valid comments retain server order within the 15000 row limit" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var body: std.Io.Writer.Allocating = .init(arena);
    defer body.deinit();
    try body.writer.writeAll("{\"meta\":{\"status\":200},\"data\":{\"threads\":[{\"comments\":[");
    try body.writer.writeAll("{\"body\":\"empty time\",\"vposMs\":-1},");
    try body.writer.splatBytesAll("{\"body\":\"same\",\"vposMs\":100},", max_comments - 1);
    try body.writer.writeAll("{\"body\":\"last\",\"vposMs\":100},{\"body\":\"over limit\",\"vposMs\":0}]}]}}");
    const result = try parseComments(arena, "sm101", body.written());
    try std.testing.expectEqual(max_comments, result.len);
    try std.testing.expectEqualStrings("same", result[0].body);
    try std.testing.expectEqualStrings("last", result[result.len - 1].body);
}
