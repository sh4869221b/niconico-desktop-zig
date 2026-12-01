//! Maps public service data to immutable desktop snapshots. Response bodies and
//! watch grants live in a separate, short-lived arena for each operation.
const std = @import("std");
const model = @import("ui/model.zig");
const danmaku = @import("ui/danmaku.zig");
const nico = @import("nico/root.zig");
const common = @import("nico/common.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const unsupported_playback = "映像・音声の再生は未対応です。デコーダーは接続されていません。";

pub fn errorText(err: anyerror) Text {
    return switch (err) {
        error.InvalidUrl, error.UnapprovedEndpoint => "このリンクは開けません。",
        error.InvalidVideoId, error.InvalidIdentifier => "動画または一覧のIDを確認してください。",
        error.InvalidPage => "指定したページは開けません。",
        error.InvalidSearch => "検索語を確認してください。",
        error.SignInRequired => "閲覧にはログインが必要です。",
        error.AccessDenied => "ニコニコが閲覧を拒否しました。",
        error.NotFound => "この項目は見つかりませんでした。",
        error.VideoUnavailable => "現在、この動画は表示できません。",
        error.RateLimited => "リクエストの上限に達しました。しばらく待ってから再度開いてください。",
        error.NetworkFailure, error.TimedOut => "ニコニコに接続できませんでした。",
        error.ProxyRefused => "ネットワークのプロキシが接続を拒否しました。",
        error.CommentsUnavailable => "公開コメントの取得先がありません。",
        error.InvalidResponse, error.ResponseTooLarge, error.UnsupportedEncoding, error.VideoMismatch => "ニコニコからの応答を読み取れませんでした。",
        error.Canceled => "読み込みを中止しました。",
        error.OutOfMemory => "メモリが不足しています。",
        else => "読み込めませんでした。",
    };
}

fn equal(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

// Author-provided text can itself contain a URL. Keep its neighboring words
// and line breaks, without handing transport URLs or credential assignments to the UI.
fn privateStart(token: Text) ?usize {
    var first = token.len;
    if (std.mem.find(u8, token, "://")) |sep| {
        var start = sep;
        while (start > 0 and (std.ascii.isAlphanumeric(token[start - 1]) or
            std.mem.findScalar(u8, "+-.", token[start - 1]) != null)) start -= 1;
        first = start;
    }
    if (std.mem.startsWith(u8, token, "//") and token.len > 2 and std.ascii.isAlphanumeric(token[2])) return 0;
    if (std.mem.findScalar(u8, token, '=') != null) {
        if (std.mem.findAny(u8, token, "?#")) |query| first = @min(first, query);
        for ([_]Text{ "user_session=", "domand_bid=", "threadkey=", "accessrightkey=", "watchtrackid=", "token=", "signature=" }) |name| {
            if (std.ascii.findIgnoreCase(token, name)) |start| first = @min(first, start);
        }
    }
    return if (first == token.len) null else first;
}

fn appendDisplayToken(out: *std.ArrayList(u8), arena: Allocator, token: Text) !void {
    if (privateStart(token)) |start| {
        try out.appendSlice(arena, token[0..start]);
        try out.appendSlice(arena, "［非表示］");
    } else try out.appendSlice(arena, token);
}

fn displayText(arena: Allocator, input: Text) !Text {
    if (std.mem.findAny(u8, input, "/=") == null) return arena.dupe(u8, input);
    var out: std.ArrayList(u8) = .empty;
    const view = std.unicode.Utf8View.init(input) catch return "［非表示］";
    var it = view.iterator();
    var start: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        if (!common.isSpace(std.unicode.utf8Decode(bytes) catch unreachable)) continue;
        const token = input[start .. it.i - bytes.len];
        try appendDisplayToken(&out, arena, token);
        try out.appendSlice(arena, bytes);
        start = it.i;
    }
    try appendDisplayToken(&out, arena, input[start..]);
    return out.items;
}

fn videoId(arena: Allocator, raw: Text) !Text {
    if (raw.len > 22) return error.InvalidVideoId;
    var buffer: [22]u8 = undefined;
    const id = std.ascii.lowerString(buffer[0..raw.len], raw);
    if (!common.validVideoId(id)) return error.InvalidVideoId;
    return arena.dupe(u8, id);
}

fn idLimit(kind: model.Kind) usize {
    return switch (kind) {
        .uploads, .public_mylists, .author_series => 9,
        .mylist, .series => 12,
        else => unreachable,
    };
}

fn numberedRoute(arena: Allocator, kind: model.Kind, id: Text) !model.Route {
    if (!common.digits(id, idLimit(kind))) return error.InvalidUrl;
    return .{ .kind = kind, .key = try arena.dupe(u8, id) };
}

pub fn validSearchTerm(term: Text) bool {
    if (term.len == 0 or term.len > 2000 or equal(term, ".") or equal(term, "..")) return false;
    const view = std.unicode.Utf8View.init(term) catch return false;
    var it = view.iterator();
    var count: usize = 0;
    var visible = false;
    var start: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch unreachable;
        count += 1;
        if (count > 500 or cp < 32 or (cp >= 0x7f and cp <= 0x9f)) return false;
        if (common.isSpace(cp)) {
            if (privateStart(term[start .. it.i - bytes.len]) != null) return false;
            start = it.i;
        } else visible = true;
    }
    return visible and privateStart(term[start..]) == null;
}

// Decode the one search-term segment only. It is a value, never a network
// path: the catalog encodes it again as an API query parameter.
fn linkedTerm(arena: Allocator, kind: model.Kind, encoded: Text) !model.Route {
    var bytes: [2000]u8 = undefined;
    var i: usize = 0;
    var n: usize = 0;
    while (i < encoded.len) : (n += 1) {
        if (n == bytes.len) return error.InvalidUrl;
        if (encoded[i] == '%') {
            if (encoded.len - i < 3 or !std.ascii.isHex(encoded[i + 1]) or !std.ascii.isHex(encoded[i + 2]))
                return error.InvalidUrl;
            bytes[n] = std.fmt.parseInt(u8, encoded[i + 1 ..][0..2], 16) catch return error.InvalidUrl;
            i += 3;
        } else {
            bytes[n] = encoded[i];
            i += 1;
        }
    }
    const term = bytes[0..n];
    if (!validSearchTerm(term) or std.mem.findAny(u8, term, "\\?") != null) return error.InvalidUrl;
    return .{ .kind = kind, .key = try arena.dupe(u8, term) };
}

/// Canonicalize official navigation *before* adding a route to history. Only
/// the validated ID or decoded search term is copied into the caller's arena.
/// No pasted URL, query, fragment, domain or credentials survive this boundary.
pub fn resolveLink(arena: Allocator, raw: Text) anyerror!model.Route {
    if (raw.len > 8 * 1024 or !std.ascii.startsWithIgnoreCase(raw, "https://") or
        std.mem.findAny(u8, raw, "?#\\") != null) return error.InvalidUrl;
    for (raw) |b| if (b <= ' ' or b == 0x7f) return error.InvalidUrl;

    const rest = raw["https://".len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    const host = rest[0..slash];
    const short = std.ascii.eqlIgnoreCase(host, "nico.ms");
    if (!short and !std.ascii.eqlIgnoreCase(host, "www.nicovideo.jp") and
        !std.ascii.eqlIgnoreCase(host, "sp.nicovideo.jp") and !std.ascii.eqlIgnoreCase(host, "nicovideo.jp") and
        !std.ascii.eqlIgnoreCase(host, "video.nicovideo.jp"))
        return error.InvalidUrl;
    var path = rest[slash..];
    if (path.len == 0 or equal(path, "/")) return if (short) error.InvalidUrl else .{};
    path = path[1..];
    if (path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    var segments = std.mem.splitScalar(u8, path, '/');
    const first = segments.next().?;
    const second = segments.next();
    const third = segments.next();
    const fourth = segments.next();
    if (segments.next() != null) return error.InvalidUrl;
    if (short and second == null)
        return .{ .kind = .video, .key = videoId(arena, first) catch |err| return if (err == error.InvalidVideoId) error.InvalidUrl else err };
    const id = second orelse return error.InvalidUrl;
    if (third == null and equal(first, "series")) return numberedRoute(arena, .series, id);
    if (short) return error.InvalidUrl;
    if (third == null) {
        if (equal(first, "watch"))
            return .{ .kind = .video, .key = videoId(arena, id) catch |err| return if (err == error.InvalidVideoId) error.InvalidUrl else err };
        if (equal(first, "mylist")) return numberedRoute(arena, .mylist, id);
        if (equal(first, "search")) return linkedTerm(arena, .keyword, id);
        if (equal(first, "tag")) return linkedTerm(arena, .tag, id);
    }
    if (!equal(first, "user") or !common.digits(id, 9)) return error.InvalidUrl;
    const group = third orelse return numberedRoute(arena, .uploads, id);
    if (fourth) |item| {
        if (equal(group, "mylist")) return numberedRoute(arena, .mylist, item);
        if (equal(group, "series")) return numberedRoute(arena, .series, item);
        return error.InvalidUrl;
    }
    if (equal(group, "video")) return numberedRoute(arena, .uploads, id);
    if (equal(group, "mylist")) return numberedRoute(arena, .public_mylists, id);
    if (equal(group, "series")) return numberedRoute(arena, .author_series, id);
    return error.InvalidUrl;
}

fn sortFor(sort: model.Sort) nico.catalog.Sort {
    return switch (sort) {
        .personalized => .recommended,
        inline else => |s| @field(nico.catalog.Sort, @tagName(s)),
    };
}

/// The Windows view copies the accepted route immediately. Public numeric IDs
/// and search terms may therefore borrow the caller's input until that copy.
pub fn routeForHistory(arena: Allocator, route: model.Route) anyerror!model.Route {
    switch (route.kind) {
        .home, .own_mylists, .saved, .history => return .{ .kind = route.kind },
        .link => return resolveLink(arena, route.key),
        .video => return .{ .kind = .video, .key = try videoId(arena, route.key) },
        .keyword, .tag => if (!validSearchTerm(route.key)) return error.InvalidSearch,
        .mylist, .series, .uploads, .author_series, .public_mylists => if (!common.digits(route.key, idLimit(route.kind))) return error.InvalidIdentifier,
    }
    if (route.page == 0 or route.page > nico.catalog.max_page) return error.InvalidPage;
    return route;
}

fn catalogView(arena: Allocator, result: nico.catalog.Page, title: Text) !model.Page {
    const source: Text = switch (result.source) {
        .public => "公開情報",
        .snapshot => "スナップショット検索",
        .account => return error.AccessDenied,
    };
    const items = try arena.alloc(model.Card, result.items.len);
    for (result.items, items) |card, *out| {
        out.* = .{
            .title = try displayText(arena, card.title),
            .masked = card.masked,
            .target = switch (card.kind) {
                .video => .{ .kind = .video, .key = try arena.dupe(u8, card.id) },
                .mylist => try numberedRoute(arena, .mylist, card.id),
                .series => try numberedRoute(arena, .series, card.id),
                .unavailable, .own_mylist => null,
            },
        };
        if (card.publisher) |p| out.subtitle = try displayText(arena, p.name);
        if (card.item_count) |count| out.subtitle = try arena.print("{d} 件", .{count});
    }
    return .{
        .state = .ready,
        .title = try displayText(arena, title),
        .summary = try displayText(arena, result.description),
        .status = try arena.print("{s} · {d} ページ目 · このページに {d} 件", .{ source, result.page, items.len }),
        .items = items,
        .next_page = result.more,
    };
}

fn detailsView(arena: Allocator, detail: nico.details.Details) !model.Page {
    var items: std.ArrayList(model.Card) = .empty;
    if (detail.publisher) |publisher| {
        const name = try displayText(arena, publisher.name);
        if (publisher.kind == .user and common.digits(publisher.id orelse "", 9)) {
            const key = try arena.dupe(u8, publisher.id.?);
            for ([_]model.Kind{ .uploads, .public_mylists, .author_series }, [_]Text{ "投稿動画", "公開マイリスト", "シリーズ一覧" }) |kind, label| {
                try items.append(arena, .{ .title = label, .subtitle = name, .target = .{ .kind = kind, .key = key } });
            }
        } else if (name.len != 0) {
            try items.append(arena, .{ .title = if (publisher.kind == .channel) "チャンネル" else "投稿者", .subtitle = name });
        }
    }
    for (detail.tags orelse &.{}) |tag| {
        if (!validSearchTerm(tag)) continue;
        const term = try arena.dupe(u8, tag);
        try items.append(arena, .{ .title = term, .subtitle = "タグ", .target = .{ .kind = .tag, .key = term } });
    }
    var status: std.ArrayList(u8) = .empty;
    try status.appendSlice(arena, "公開動画の詳細");
    if (detail.duration_seconds) |seconds| try status.print(arena, " · 長さ {d}:{d:0>2}", .{ seconds / 60, seconds % 60 });
    if (detail.views) |count| try status.print(arena, " · 再生 {d} 回", .{count});
    if (detail.posted_at) |posted| try status.print(arena, " · 投稿 {s}", .{posted[0..10]});
    return .{
        .state = .ready,
        .video_id = try arena.dupe(u8, detail.id),
        .title = try displayText(arena, detail.title),
        .summary = try displayText(arena, detail.description),
        .status = status.items,
        .items = items.items,
    };
}

pub fn page(arena: Allocator, client: nico.Client, route: model.Route) !model.Page {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const r = try routeForHistory(tmp, route);
    switch (r.kind) {
        .home => return .{ .state = .ready, .title = "ニコニコ動画", .summary = "キーワード、タグ、動画IDから公開動画を探せます。" },
        .saved => return .{ .state = .failed, .title = "保存項目", .status = "保存項目は未対応です。" },
        .history => return .{ .state = .failed, .title = "履歴", .status = "履歴の一覧表示は未対応です。" },
        .own_mylists => return .{ .state = .failed, .title = "自分のマイリスト", .status = "アカウントのマイリストはゲストでは開けません。" },
        .video => return detailsView(arena, try nico.details.load(tmp, client, r.key)),
        .link => unreachable,
        else => {},
    }
    const number: u16 = @intCast(r.page);
    if (r.isSearch()) {
        const found = try nico.catalog.search(tmp, client, .{
            .term = r.key,
            .mode = if (r.kind == .tag) .tag else .keyword,
            .page = number,
            .sort = sortFor(r.sort),
            .ascending = r.ascending,
        });
        return catalogView(arena, found, if (r.kind == .tag) "タグ検索" else "キーワード検索");
    }
    const kind: nico.catalog.ListingKind = switch (r.kind) {
        .uploads => .user_videos,
        .public_mylists => .user_mylists,
        .author_series => .user_series,
        .mylist => .mylist,
        .series => .series,
        else => unreachable,
    };
    const list = try nico.catalog.list(tmp, client, .{ .kind = kind, .id = r.key, .page = number });
    return catalogView(arena, list, list.title);
}

fn visibleCommand(raw: Text) ?Text {
    const command = std.mem.trim(u8, raw, " \t\r\n");
    if (command.len == 0 or command.len > 16) return null;
    // Keep only commands understood by the actual renderer. The explicit
    // default values are indistinguishable from ignored commands in Style.
    const style = danmaku.Style.parse(&.{command});
    if (!std.meta.eql(style, danmaku.Style{})) return command;
    for ([_]Text{ "naka", "medium", "white", "#ffffff", "184" }) |name| {
        if (std.ascii.eqlIgnoreCase(command, name)) return command;
    }
    return null;
}

fn playerComments(arena: Allocator, rows: []const nico.playback.Comment) ![]const model.Comment {
    const items = try arena.alloc(model.Comment, rows.len);
    for (rows, items) |row, *item| {
        var commands: std.ArrayList(Text) = .empty;
        for (row.commands) |raw| if (visibleCommand(raw)) |c| {
            try commands.append(arena, try arena.dupe(u8, c));
        };
        item.* = .{
            .position_ms = row.position_ms,
            .text = try displayText(arena, row.body),
            .commands = commands.items,
            .author = if (row.author) |author| .{
                .id = try arena.dupe(u8, author.id),
                .video = if (author.video_id) |id| try arena.dupe(u8, id) else "",
            } else .{},
        };
    }
    return items;
}

pub fn player(arena: Allocator, client: nico.Client, id: Text) !model.Player {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const canonical = try videoId(tmp, id);
    const now = std.math.cast(u64, std.Io.Clock.real.now(client.io).toMilliseconds()) orelse return error.InvalidClock;
    var result: model.Player = .{
        .state = .failed,
        .paused = true,
        .status = unsupported_playback,
    };
    const watch = nico.playback.watch(tmp, client, canonical, now) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            result.status = try arena.print(unsupported_playback ++ " 動画情報を表示できません。{s}", .{errorText(err)});
            return result;
        },
    };
    result.title = try displayText(arena, watch.title);
    result.summary = try displayText(arena, try nico.details.plainDescription(tmp, watch.description));
    result.duration_ms = std.math.mul(u64, watch.duration_seconds orelse 0, 1000) catch 0;
    const rows = nico.playback.comments(tmp, client, watch) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            result.status = try arena.print(unsupported_playback ++ " コメントを表示できません。{s}", .{errorText(err)});
            return result;
        },
    };
    result.comments = try playerComments(arena, rows);
    return result;
}

test "guest view resolves only typed, public, query-free routes" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const a = store.allocator();
    const official = "https://www.nicovideo.jp/";
    const Case = struct { url: Text, kind: model.Kind, key: Text };
    for ([_]Case{
        .{ .url = official, .kind = .home, .key = "" },
        .{ .url = "https://nico.ms/SM101", .kind = .video, .key = "sm101" },
        .{ .url = "https://nico.ms/series/12", .kind = .series, .key = "12" },
        .{ .url = "https://sp.nicovideo.jp/watch/101", .kind = .video, .key = "101" },
        .{ .url = official ++ "search/音楽", .kind = .keyword, .key = "音楽" },
        .{ .url = official ++ "tag/%E7%8C%AB%20%2F%20C%23", .kind = .tag, .key = "猫 / C#" },
        .{ .url = official ++ "user/42", .kind = .uploads, .key = "42" },
        .{ .url = official ++ "user/42/video/", .kind = .uploads, .key = "42" },
        .{ .url = official ++ "user/42/mylist", .kind = .public_mylists, .key = "42" },
        .{ .url = official ++ "user/42/series", .kind = .author_series, .key = "42" },
        .{ .url = official ++ "user/42/mylist/12", .kind = .mylist, .key = "12" },
        .{ .url = official ++ "user/42/series/12", .kind = .series, .key = "12" },
    }) |case| {
        const resolved = try resolveLink(a, case.url);
        try std.testing.expectEqual(case.kind, resolved.kind);
        try std.testing.expectEqualStrings(case.key, resolved.key);
    }
    for ([_]Text{
        official ++ "watch/sm101?ref=test",             official ++ "watch/sm101#marker",
        official ++ "my/mylist",                        official ++ "user/me/series",
        official ++ "user/42/mylist/12/extra",          official ++ "tag/%ZZ",
        official ++ "tag/%C0%AF",                       official ++ "tag/%3Ftoken%3Dexample",
        official ++ "tag/.",                            official ++ "tag/..",
        official ++ "tag/%00",                          official ++ "tag/topic/extra",
        "https://www.nicovideo.jp.invalid/watch/sm101", "https://www.nicovideo.jp:443/watch/sm101",
        "https://guest@www.nicovideo.jp/watch/sm101",   "https://nvapi.nicovideo.jp/v2/search/video",
        "https://nico.ms/user/42",                      "http://www.nicovideo.jp/watch/sm101",
    }) |url| try std.testing.expectError(error.InvalidUrl, resolveLink(a, url));
}

test "guest view search, collection and player return detached native fields on a guest fixture" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const a = store.allocator();
    var fixture: @import("nico/integration_test.zig").Fixture = .{};
    const client = fixture.client();
    const result = try page(a, client, .{ .kind = .tag, .key = "猫", .sort = .views });
    try std.testing.expectEqualStrings("自作動画", result.items[0].title);
    try std.testing.expectEqualStrings("sm101", result.items[0].target.?.key);
    const collection = try page(a, client, .{ .kind = .link, .key = "https://www.nicovideo.jp/mylist/20" });
    try std.testing.expectEqualStrings("公開リスト", collection.title);
    const detail = try page(a, client, collection.items[0].target.?);
    try std.testing.expectEqualStrings("sm101", detail.video_id);
    try std.testing.expect(std.mem.find(u8, detail.status, "0:02") != null);
    try std.testing.expect(std.mem.find(u8, detail.status, "再生 0 回") != null);
    const opened = try player(a, client, detail.video_id);
    try std.testing.expectEqual(.failed, opened.state);
    try std.testing.expectEqualStrings("自作動画", opened.title);
    try std.testing.expectEqualStrings(unsupported_playback, opened.status);
    try std.testing.expect(opened.paused and opened.frame == null);
    try std.testing.expectEqualStrings("手作り", opened.comments[0].text);
    try std.testing.expectEqual(500, opened.comments[0].position_ms);
    try std.testing.expectEqual(5, fixture.requests);
    try std.testing.expectEqual(0, fixture.media_reads);
    const json = try std.json.Stringify.valueAlloc(a, opened, .{});
    for ([_]Text{ "https:", "thread-example", "local-track", "media-example" }) |marker|
        try std.testing.expect(std.mem.find(u8, json, marker) == null);

    _ = try page(a, client, .{});
    for ([_]model.Kind{ .own_mylists, .saved, .history }) |kind|
        try std.testing.expectEqual(.failed, (try page(a, client, .{ .kind = kind })).state);
    try std.testing.expectError(error.InvalidPage, page(a, client, .{ .kind = .tag, .key = "猫", .page = 4168 }));
    try std.testing.expectError(error.InvalidSearch, page(a, client, .{ .kind = .keyword, .key = "?token=example" }));
    try std.testing.expectError(error.InvalidUrl, page(a, client, .{ .kind = .link, .key = "https://nico.ms/sm101#fragment" }));
    try std.testing.expectError(error.InvalidIdentifier, page(a, client, .{ .kind = .uploads, .key = "me" }));
    try std.testing.expectError(error.InvalidVideoId, player(a, client, "sm101?name=value"));
    try std.testing.expectEqual(5, fixture.requests);
}

test "guest view preserves unavailable and masked cards, public navigation and visible comment formatting" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const a = store.allocator();
    var cards = [_]nico.catalog.Card{
        .{ .title = "削除済み" },
        .{ .kind = .video, .id = "sm12", .title = "年齢確認", .masked = true, .url = "https://example.invalid/video" },
        .{ .kind = .mylist, .id = "21", .title = "音楽集", .item_count = 0 },
        .{ .kind = .series, .id = "22", .title = "特集" },
    };
    const list = try catalogView(a, .{ .source = .public, .page = 1, .page_size = 24, .raw_count = 4, .items = &cards, .more = true }, "公開一覧");
    try std.testing.expect(list.next_page);
    try std.testing.expectEqualStrings("削除済み", list.items[0].title);
    try std.testing.expect(list.items[0].target == null and list.items[1].masked);
    for (list.items[1..], [_]model.Kind{ .video, .mylist, .series }) |card, kind|
        try std.testing.expectEqual(kind, card.target.?.kind);

    const detail = try nico.details.parse(
        a,
        "sm12",
        "<nicovideo_thumb_response status='ok'><thumb><video_id>sm12</video_id><title>曲</title>" ++
            "<description>曲の紹介 https://example.invalid/sample?q=fixture 続き</description><user_id>7</user_id>" ++
            "<user_nickname>作曲者</user_nickname><tags domain='jp'><tag> 猫 </tag><tag>https://example.invalid/</tag></tags>" ++
            "</thumb></nicovideo_thumb_response>",
    );
    const info = try detailsView(a, detail);
    try std.testing.expectEqualStrings("曲の紹介 ［非表示］ 続き", info.summary);
    try std.testing.expectEqual(4, info.items.len);
    for (info.items[0..3], [_]model.Kind{ .uploads, .public_mylists, .author_series }) |card, kind| {
        try std.testing.expectEqual(kind, card.target.?.kind);
        try std.testing.expectEqualStrings("7", card.target.?.key);
        try std.testing.expectEqualStrings("作曲者", card.subtitle);
    }
    try std.testing.expectEqual(.tag, info.items[3].target.?.kind);
    try std.testing.expectEqualStrings(" 猫 ", info.items[3].target.?.key);
    const comments = try playerComments(a, &.{.{
        .position_ms = 456,
        .body = "公開　https://example.invalid/?q=fixture　コメント",
        .commands = &.{ "ue", "#123456", "white", "https://example.invalid/q" },
        .author = .{ .id = "7", .video_id = null },
    }});
    try std.testing.expectEqualStrings("公開　［非表示］　コメント", comments[0].text);
    try std.testing.expectEqual(3, comments[0].commands.len);
    try std.testing.expectEqualStrings("#123456", comments[0].commands[1]);
    try std.testing.expectEqualStrings("7", comments[0].author.id);
    try std.testing.expectEqualStrings("", comments[0].author.video);
}

test "guest view history accepts safe typed routes and discards unrelated input" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const a = store.allocator();
    const exact: model.Route = .{ .kind = .tag, .key = " C# / C++ ", .sort = .posted, .ascending = true, .page = 3 };
    try std.testing.expect(exact.eql(try routeForHistory(a, exact)));
    try std.testing.expectEqualStrings("sm12", (try routeForHistory(a, .{ .kind = .video, .key = "SM12" })).key);
    try std.testing.expectEqualStrings("", (try routeForHistory(a, .{ .kind = .home, .key = "?token=example" })).key);
    try std.testing.expectError(error.InvalidSearch, routeForHistory(a, .{ .kind = .keyword, .key = "音楽　//example.invalid/track" }));
    try std.testing.expectError(error.InvalidSearch, routeForHistory(a, .{ .kind = .tag, .key = " user_session=sample " }));
    try std.testing.expectError(error.InvalidPage, routeForHistory(a, .{ .kind = .uploads, .key = "7", .page = 0 }));
    try std.testing.expectEqualStrings("曲紹介：［非表示］ つづき", try displayText(a, "曲紹介：https://example.invalid/sample つづき"));
    try std.testing.expectEqualStrings("C# / 音楽 // 合奏", try displayText(a, "C# / 音楽 // 合奏"));
    try std.testing.expectEqualStrings("架空：［非表示］", try displayText(a, "架空：token=sample&next=https://example.invalid/song"));
    try std.testing.expectEqualStrings("架空：［非表示］", try displayText(a, "架空：signature=sample&threadKey=second&user_session=third"));
}

test "guest view labels the actual search fallback and does not echo the query" {
    const Fixture = struct {
        calls: usize = 0,

        fn send(ctx: *anyopaque, _: Allocator, request: nico.http.Request) !nico.http.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            try std.testing.expectEqual(.GET, request.method);
            if (self.calls == 1) {
                try std.testing.expect(std.mem.startsWith(u8, request.url, "https://nvapi.nicovideo.jp/v2/search/video?"));
                return .{ .status = 503, .body = "synthetic unavailable" };
            }
            try std.testing.expectEqual(2, self.calls);
            try std.testing.expect(std.mem.startsWith(u8, request.url, "https://snapshot.search.nicovideo.jp/api/v2/snapshot/video/contents/search?"));
            return .{ .status = 200, .body = "{\"meta\":{\"status\":200,\"totalCount\":1},\"data\":[{\"contentId\":\"nm7\",\"title\":\"春\"}]}" };
        }
    };
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    var fixture: Fixture = .{};
    const result = try page(store.allocator(), .{ .io = std.testing.io, .transport = .{ .context = &fixture, .sendFn = Fixture.send } }, .{
        .kind = .keyword,
        .key = "試験語",
        .sort = .posted,
    });
    try std.testing.expectEqual(2, fixture.calls);
    try std.testing.expectEqualStrings("nm7", result.items[0].target.?.key);
    try std.testing.expect(std.mem.find(u8, result.status, "スナップショット検索") != null);
    try std.testing.expect(std.mem.find(u8, result.title, "試験語") == null);
}

test "guest view discloses decoder state after a watch or comments refusal and preserves cancellation" {
    const Fixture = struct {
        good: @import("nico/integration_test.zig").Fixture = .{},
        fail_at: usize,
        cancel: bool,
        calls: usize = 0,

        fn send(ctx: *anyopaque, a: Allocator, request: nico.http.Request) !nico.http.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == self.fail_at) {
                if (self.cancel) return error.Canceled;
                return .{ .status = 403, .body = "synthetic-denial-body" };
            }
            return self.good.client().transport.send(a, request);
        }
    };
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    for ([_]usize{ 1, 2 }) |at| {
        for ([_]bool{ true, false }) |cancel| {
            var fixture: Fixture = .{ .fail_at = at, .cancel = cancel };
            const client: nico.Client = .{ .io = std.testing.io, .transport = .{ .context = &fixture, .sendFn = Fixture.send } };
            if (cancel) {
                try std.testing.expectError(error.Canceled, player(store.allocator(), client, "sm101"));
            } else {
                const view = try player(store.allocator(), client, "sm101");
                try std.testing.expectEqual(.failed, view.state);
                try std.testing.expect(view.paused and view.frame == null and view.comments.len == 0);
                try std.testing.expectEqualStrings(if (at == 1) "" else "自作動画", view.title);
                try std.testing.expect(std.mem.startsWith(u8, view.status, unsupported_playback));
                try std.testing.expect(std.mem.find(u8, view.status, errorText(error.AccessDenied)) != null);
                try std.testing.expect(std.mem.find(u8, view.status, "synthetic-denial-body") == null);
            }
            try std.testing.expectEqual(at, fixture.calls);
        }
    }
}
