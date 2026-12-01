//! In-process guest UI exercise. All responses are generated here.
const std = @import("std");
const model = @import("ui/model.zig");
const nico = @import("nico/root.zig");
const Controller = @import("guest_host.zig").Controller;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Counter = std.atomic.Value(u32);
const eq = std.mem.eql;

fn timeout() Io.Timeout {
    return .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } };
}

// A canceled request can finish normally after producing a response. The
// first gate lets the test choose that instant without racing a sleep.
const Gate = struct {
    entered: Io.Event = .unset,
    canceled: Io.Event = .unset,
    release: Io.Event = .unset,
    finished: Io.Event = .unset,

    fn hold(g: *Gate, io: Io, finish_after_release: bool) !void {
        g.entered.set(io);
        defer g.finished.set(io);
        g.release.waitTimeout(io, timeout()) catch |err| switch (err) {
            error.Canceled => {
                g.canceled.set(io);
                if (finish_after_release) try g.release.waitTimeout(io, timeout());
            },
            error.Timeout => return error.FixtureWaitTimedOut,
        };
    }
};

const Endpoint = enum { search, details, uploads, lists, list, author_series, series, watch, closing_watch, comments };
const endpoints = std.StaticStringMap(Endpoint).initComptime(.{
    .{ "https://nvapi.nicovideo.jp/v2/search/video", .search },
    .{ "https://ext.nicovideo.jp/api/getthumbinfo/sm701", .details },
    .{ "https://nvapi.nicovideo.jp/v3/users/7/videos", .uploads },
    .{ "https://nvapi.nicovideo.jp/v1/users/7/mylists", .lists },
    .{ "https://nvapi.nicovideo.jp/v2/mylists/31", .list },
    .{ "https://nvapi.nicovideo.jp/v1/users/7/series", .author_series },
    .{ "https://nvapi.nicovideo.jp/v2/series/41", .series },
    .{ "https://www.nicovideo.jp/api/watch/v3_guest/sm701", .watch },
    .{ "https://www.nicovideo.jp/api/watch/v3_guest/sm702", .closing_watch },
    .{ "https://nvcomment.nicovideo.jp/v1/threads", .comments },
});

fn parameter(query: []const u8, key: []const u8) []const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const parts = std.mem.cutScalar(u8, pair, '=') orelse continue;
        if (eq(u8, parts[0], key)) return parts[1];
    }
    return "";
}

/// Opt-in first page with enough rows to exercise native list scrolling.
pub const HistorySearch = struct {
    pub const row_count = 32;
    pub const selected_index = 17;
    pub const top_index = 14;

    entered: Io.Event = .unset,
    release: Io.Event = .unset,
    requests: Counter = .init(0),

    pub fn calls(self: *const HistorySearch) u32 {
        return self.requests.load(.acquire);
    }

    fn response(self: *HistorySearch, arena: Allocator, io: Io) ![]const u8 {
        if (self.requests.fetchAdd(1, .monotonic) == 1) {
            self.entered.set(io);
            try self.release.waitTimeout(io, timeout());
        }

        var rows: [row_count]struct { id: []const u8, title: []const u8 } = undefined;
        for (&rows, 0..) |*row, i| {
            row.* = if (i == selected_index)
                .{ .id = Fixture.video_id, .title = Fixture.title }
            else
                .{ .id = try arena.print("sm{d}", .{1000 + i}), .title = try arena.print("紙の工作 {d}", .{i + 1}) };
        }
        return std.json.Stringify.valueAlloc(arena, .{
            .meta = .{ .status = 200 },
            .data = .{ .totalCount = rows.len, .items = rows },
        }, .{});
    }
};

pub const Fixture = struct {
    pub const keyword = "paper-fixture";
    pub const tag = "工房タグ";
    pub const video_id = "sm701";
    pub const title = "合成の短編";
    pub const list_id = "31";
    pub const comment_text = "合成コメント";

    io: Io = undefined,
    unexpected: Counter = .init(0),
    counts: [std.enums.values(Endpoint).len]Counter = @splat(.init(0)),
    keyword_order: Io.Event = .unset,
    tag_order: Io.Event = .unset,
    old_search: Gate = .{},
    new_search: Gate = .{},
    closing_watch: Gate = .{},
    history_search: ?*HistorySearch = null,

    pub fn client(self: *Fixture, io: Io) nico.Client {
        self.io = io;
        return .{ .io = io, .transport = .{ .context = self, .sendFn = send } };
    }

    pub fn unexpectedRequests(self: *const Fixture) u32 {
        return self.unexpected.load(.acquire);
    }

    fn reject(self: *Fixture) error{UnexpectedFixtureRequest} {
        _ = self.unexpected.fetchAdd(1, .monotonic);
        return error.UnexpectedFixtureRequest;
    }

    fn send(raw: *anyopaque, arena: Allocator, req: nico.http.Request) !nico.http.Response {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        const parts = std.mem.cutScalar(u8, req.url, '?') orelse .{ req.url, "" };
        const route = endpoints.get(parts[0]) orelse return self.reject();
        const method: std.http.Method = if (route == .comments) .POST else .GET;
        if (req.method != method or req.capture_delivery_cookie or (route != .comments and req.body != null))
            return self.reject();
        for (req.headers) |header| {
            for ([_][]const u8{ "Cookie", "Authorization", "X-Access-Right-Key" }) |name|
                if (std.ascii.eqlIgnoreCase(header.name, name)) return self.reject();
        }
        _ = self.counts[@backingInt(route)].fetchAdd(1, .monotonic);
        const body: []const u8 = switch (route) {
            .search => blk: {
                const query = parts[1];
                if (self.history_search) |history| {
                    if (eq(u8, parameter(query, "keyword"), keyword) and parameter(query, "tag").len == 0 and
                        eq(u8, parameter(query, "page"), "1"))
                        return .{ .status = 200, .body = try history.response(arena, self.io) };
                }
                break :blk try self.search(query);
            },
            .details =>
            \\<nicovideo_thumb_response status="ok"><thumb><video_id>sm701</video_id><title>合成の短編</title>
            \\<description>紙でつくった町 https://example.invalid/fixture-private-address</description><length>0:04</length><user_id>7</user_id><user_nickname>合成投稿者</user_nickname>
            \\<tags domain="jp"><tag>工房タグ</tag><tag>domand_bid=fixture-private-tag</tag></tags></thumb></nicovideo_thumb_response>
            ,
            .uploads =>
            \\{"meta":{"status":200},"data":{"totalCount":1,"items":[{"essential":{"id":"sm701","title":"合成の短編","owner":{"id":"7","name":"合成投稿者"},"tags":[]}}]}}
            ,
            .lists =>
            \\{"meta":{"status":200},"data":{"totalCount":2,"mylists":[{"id":31,"isPublic":true,"name":"公開の工作集","itemsCount":1},{"id":32,"isPublic":false,"name":"fixture-private-list"}]}}
            ,
            .list =>
            \\{"meta":{"status":200},"data":{"mylist":{"name":"公開の工作集","description":"合成一覧の説明","totalItemCount":1,"items":[{"watchId":"sm701","video":{"id":"sm701","title":"合成の短編","tags":[]}}]}}}
            ,
            .author_series =>
            \\{"meta":{"status":200},"data":{"hasNext":false,"items":[{"id":41,"title":"紙の町を作る","isPublic":true},{"id":42,"title":"fixture-private-series","isPublic":false}]}}
            ,
            .series =>
            \\{"meta":{"status":200},"data":{"totalCount":1,"detail":{"title":"紙の町を作る","description":"工作を順番に紹介"},"items":[{"video":{"id":"sm701","title":"合成の短編","tags":[]}}]}}
            ,
            .watch =>
            \\{"meta":{"status":200},"data":{"video":{"id":"sm701","title":"合成の短編","description":"紙でつくった町","duration":4},"client":{"watchTrackId":"fixture-internal-track"},"media":{"domand":{"accessRightKey":"fixture-internal-access","videos":[{"id":"test-video","isAvailable":true}],"audios":[{"id":"test-audio","isAvailable":true}]}},"comment":{"nvComment":{"server":"https://nvcomment.nicovideo.jp","threadKey":"fixture-internal-thread","params":{"targets":[]}}}}}
            ,
            .closing_watch => blk: {
                try self.closing_watch.hold(self.io, false);
                break :blk
                \\{"meta":{"status":200},"data":{"video":{"id":"sm702","title":"終了済みの古い動画"}}}
                ;
            },
            .comments => blk: {
                if (req.body == null or std.mem.find(u8, req.body.?, "fixture-internal-thread") == null or
                    std.mem.find(u8, req.body.?, "fixture-internal-access") != null) return self.reject();
                break :blk
                \\{"meta":{"status":200},"data":{"threads":[{"comments":[{"vposMs":250,"body":"合成コメント","commands":["ue","fixture-private-command"],"userId":"fixture-unusable-author"}]}]}}
                ;
            },
        };
        return .{ .status = 200, .body = try arena.dupe(u8, body) };
    }

    fn search(self: *Fixture, query: []const u8) ![]const u8 {
        const word = parameter(query, "keyword");
        const exact_tag = parameter(query, "tag");
        if (eq(u8, word, "slow-fixture")) {
            try self.old_search.hold(self.io, true);
            return
            \\{"meta":{"status":200},"data":{"totalCount":1,"items":[{"id":"sm702","title":"古い検索","tags":[]}]}}
            ;
        }
        if (eq(u8, word, "next-fixture")) {
            try self.new_search.hold(self.io, false);
            return
            \\{"meta":{"status":200},"data":{"totalCount":1,"items":[{"id":"sm703","title":"新しい検索","tags":[]}]}}
            ;
        }
        if (eq(u8, word, keyword) and exact_tag.len == 0) {
            if (eq(u8, parameter(query, "sortKey"), "viewCount") and eq(u8, parameter(query, "sortOrder"), "asc") and
                eq(u8, parameter(query, "page"), "2")) self.keyword_order.set(self.io);
        } else if (word.len == 0 and eq(u8, exact_tag, "%E5%B7%A5%E6%88%BF%E3%82%BF%E3%82%B0")) {
            if (eq(u8, parameter(query, "sortKey"), "personalized") and eq(u8, parameter(query, "sortOrder"), "none"))
                self.tag_order.set(self.io);
        } else return self.reject();
        return
        \\{"meta":{"status":200},"data":{"totalCount":97,"hasNext":true,"items":[{"id":"sm701","title":"合成の短編","tags":["工房タグ"]},{},{"id":"sm704","title":"マスク対象の合成行","requireSensitiveMasking":true,"tags":[]}]}}
        ;
    }
};

fn browse(host: model.Host, ticket: u64, route: model.Route) void {
    host.dispatch(host.context, .{ .browse = .{ .ticket = ticket, .route = route } });
}

fn settled(io: Io, host: model.Host, ticket: u64, pane: enum { page, player }) !model.Snapshot {
    const deadline = Io.Clock.awake.now(io).nanoseconds + 8 * std.time.ns_per_s;
    while (Io.Clock.awake.now(io).nanoseconds < deadline) {
        const s = host.poll(host.context);
        const actual_ticket = if (pane == .page) s.page.ticket else s.player.ticket;
        const state = if (pane == .page) s.page.state else s.player.state;
        if (actual_ticket == ticket and (state == .ready or state == .failed)) return s;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.GuestUiDidNotSettle;
}

fn target(page: model.Page, kind: model.Kind, key: []const u8) !model.Route {
    for (page.items) |card| {
        const route = card.target orelse continue;
        if (route.kind == kind and eq(u8, route.key, key)) return route;
    }
    return error.GuestUiMissingTarget;
}

fn publicOnly(allocator: Allocator, s: model.Snapshot) !void {
    const text = try std.json.Stringify.valueAlloc(allocator, s, .{});
    defer allocator.free(text);
    for ([_][]const u8{ "fixture-internal-", "fixture-private-", "fixture-unusable-author", "domand.nicovideo.jp", "nvcomment.nicovideo.jp" }) |marker|
        if (std.mem.find(u8, text, marker) != null) return error.GuestUiExposedInternalData;
}

/// Revisit a completed search while its second response is still pending.
pub fn historyScenario(allocator: Allocator, io: Io) !void {
    var search: HistorySearch = .{};
    var fixture: Fixture = .{ .history_search = &search };
    var ctl: Controller = undefined;
    try ctl.init(allocator, io, fixture.client(io));
    defer ctl.deinit();
    defer search.release.set(io);
    const host = ctl.host();
    var history: model.History = .{};
    defer history.deinit(allocator);
    try history.go(allocator, .{ .kind = .keyword, .key = Fixture.keyword });
    browse(host, 1, history.current().route);
    const first = (try settled(io, host, 1, .page)).page;
    if (first.state != .ready or first.items.len != HistorySearch.row_count or search.calls() != 1)
        return error.GuestUiHistoryResults;
    for (first.items, 0..) |card, i| {
        const item = card.target orelse return error.GuestUiMissingTarget;
        if (item.kind != .video) return error.GuestUiMissingTarget;
        for (first.items[0..i]) |previous| {
            if (eq(u8, item.key, previous.target.?.key) or eq(u8, card.title, previous.title))
                return error.GuestUiDuplicateHistoryRow;
        }
    }
    const picked = first.items[HistorySearch.selected_index];
    if (!eq(u8, picked.title, Fixture.title) or !eq(u8, picked.target.?.key, Fixture.video_id))
        return error.GuestUiHistoryTarget;
    history.current().selected = HistorySearch.selected_index;
    history.current().top = HistorySearch.top_index;
    try history.go(allocator, picked.target.?);
    browse(host, 2, history.current().route);
    const detail = (try settled(io, host, 2, .page)).page;
    if (!eq(u8, detail.video_id, Fixture.video_id) or !history.canBack()) return error.GuestUiMissingDetail;
    history.index -= 1;
    const visit = history.current();
    browse(host, 3, visit.route);
    try search.entered.waitTimeout(io, timeout());
    const pending = host.poll(host.context).page;
    if (pending.ticket != 3 or pending.state != .loading or pending.items.len != 0 or search.calls() != 2)
        return error.GuestUiHistoryLoading;
    search.release.set(io);
    const restored = (try settled(io, host, 3, .page)).page;
    if (restored.state != .ready or restored.items.len != HistorySearch.row_count or
        visit.selected != HistorySearch.selected_index or visit.top != HistorySearch.top_index)
        return error.GuestUiHistoryResults;
    const again = restored.items[@intCast(visit.selected)];
    const route = again.target orelse return error.GuestUiMissingTarget;
    if (!eq(u8, again.title, Fixture.title) or !route.eql(history.visits.items[history.index + 1].route))
        return error.GuestUiHistoryTarget;
    if (search.calls() != 2 or fixture.unexpectedRequests() != 0) return error.UnexpectedFixtureRequest;
}

test "guest host revisits the same selected result after a pending history search" {
    try historyScenario(std.testing.allocator, std.testing.io);
}

/// Exercise the product controller and service without opening a socket.
pub fn scenario(allocator: Allocator, io: Io) !void {
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(allocator, io, fixture.client(io));
    defer ctl.deinit();
    const host = ctl.host();

    var text = Fixture.keyword.*;
    var query = model.input(&text, false, .views, true) orelse return error.GuestUiMissingTarget;
    query.page = 2;
    browse(host, 1, query);
    @memset(&text, '_');
    const search = (try settled(io, host, 1, .page)).page;
    if (!fixture.keyword_order.isSet() or search.state != .ready or !search.next_page or search.items.len != 3)
        return error.GuestUiSearchResult;
    if (!eq(u8, search.items[0].title, Fixture.title) or search.items[1].target != null or !search.items[2].masked)
        return error.GuestUiSearchCards;
    const video = try target(search, .video, Fixture.video_id);
    browse(host, 2, video);
    // dispatch must preserve the published snapshot until the next poll.
    if (!eq(u8, search.items[0].title, Fixture.title) or !eq(u8, video.key, Fixture.video_id))
        return error.GuestUiSnapshotLifetime;
    const detail_snapshot = try settled(io, host, 2, .page);
    try publicOnly(allocator, detail_snapshot);
    const detail = detail_snapshot.page;
    if (detail.state != .ready or !eq(u8, detail.video_id, Fixture.video_id) or
        std.mem.find(u8, detail.summary, "紙でつくった町") == null) return error.GuestUiMissingDetail;
    _ = try target(detail, .uploads, "7");
    _ = try target(detail, .author_series, "7");
    _ = try target(detail, .tag, Fixture.tag);
    browse(host, 3, try target(detail, .public_mylists, "7"));
    const directories = try settled(io, host, 3, .page);
    if (directories.page.state != .ready or directories.page.items.len != 1) return error.GuestUiListDirectory;
    try publicOnly(allocator, directories);
    browse(host, 4, try target(directories.page, .mylist, Fixture.list_id));
    const list = (try settled(io, host, 4, .page)).page;
    if (list.state != .ready or list.items.len != 1 or !eq(u8, list.items[0].title, Fixture.title))
        return error.GuestUiListDetail;
    _ = try target(list, .video, Fixture.video_id);

    const tag_route = model.input(Fixture.tag, true, .personalized, false) orelse return error.GuestUiMissingTarget;
    browse(host, 5, tag_route);
    const tags = (try settled(io, host, 5, .page)).page;
    if (tags.state != .ready or !fixture.tag_order.isSet()) return error.GuestUiTagSearch;
    var id = Fixture.video_id.*;
    host.dispatch(host.context, .{ .open_player = .{ .ticket = 6, .video_id = &id } });
    @memset(&id, '_');
    const opened = try settled(io, host, 6, .player);
    const player = opened.player;
    if (player.state != .failed or !player.paused or player.frame != null or player.position_ms != 0 or
        player.duration_ms != 4000 or !eq(u8, player.title, Fixture.title) or std.mem.find(u8, player.status, "未対応") == null)
        return error.GuestUiPlaybackStatus;
    if (player.comments.len != 1 or player.comments[0].position_ms != 250 or
        !eq(u8, player.comments[0].text, Fixture.comment_text) or player.comments[0].author.id.len != 0 or
        player.comments[0].commands.len != 1 or !eq(u8, player.comments[0].commands[0], "ue"))
        return error.GuestUiPublicComments;
    if (fixture.counts[@backingInt(Endpoint.watch)].load(.acquire) != 1 or
        fixture.counts[@backingInt(Endpoint.comments)].load(.acquire) != 1) return error.GuestUiRepeatedWatch;
    try publicOnly(allocator, opened);

    host.dispatch(host.context, .close_player);
    if (!eq(u8, player.comments[0].text, Fixture.comment_text)) return error.GuestUiSnapshotLifetime;
    if (host.poll(host.context).player.state != .idle) return error.GuestUiPlayerDidNotClose;
    host.dispatch(host.context, .login);
    host.dispatch(host.context, .recheck_login);
    browse(host, 7, .{ .kind = .own_mylists });
    const account = try settled(io, host, 7, .page);
    if (account.page.state != .failed) return error.GuestUiAccountState;
    try publicOnly(allocator, account);
    if (fixture.unexpectedRequests() != 0) return error.UnexpectedFixtureRequest;
}

test "guest host product scenario uses only public guest calls" {
    try scenario(std.testing.allocator, std.testing.io);
}

test "guest host follows upload and public series cards back to their video" {
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(std.testing.allocator, io, fixture.client(io));
    defer ctl.deinit();
    const host = ctl.host();

    browse(host, 1, .{ .kind = .video, .key = Fixture.video_id });
    const first = (try settled(io, host, 1, .page)).page;
    browse(host, 2, try target(first, .uploads, "7"));
    const uploads = (try settled(io, host, 2, .page)).page;
    try std.testing.expectEqual(1, uploads.items.len);
    try std.testing.expectEqualStrings(Fixture.title, uploads.items[0].title);
    browse(host, 3, try target(uploads, .video, Fixture.video_id));
    const detail = (try settled(io, host, 3, .page)).page;
    browse(host, 4, try target(detail, .author_series, "7"));
    const directory = try settled(io, host, 4, .page);
    try std.testing.expectEqual(1, directory.page.items.len);
    try publicOnly(std.testing.allocator, directory);
    browse(host, 5, try target(directory.page, .series, "41"));
    const series = (try settled(io, host, 5, .page)).page;
    try std.testing.expectEqualStrings("紙の町を作る", series.title);
    try std.testing.expectEqualStrings("工作を順番に紹介", series.summary);
    browse(host, 6, try target(series, .video, Fixture.video_id));
    const last = (try settled(io, host, 6, .page)).page;
    try std.testing.expectEqualStrings(Fixture.video_id, last.video_id);
    for ([_]Endpoint{ .uploads, .author_series, .series }) |kind|
        try std.testing.expectEqual(1, fixture.counts[@backingInt(kind)].load(.acquire));
    try std.testing.expectEqual(0, fixture.unexpectedRequests());
}

test "guest host discards late results with a reused ticket and copies a queued input" {
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(std.testing.allocator, io, fixture.client(io));
    defer ctl.deinit();
    defer fixture.new_search.release.set(io);
    defer fixture.old_search.release.set(io);
    const host = ctl.host();
    const ticket = 14;
    browse(host, ticket, .{ .kind = .keyword, .key = "slow-fixture" });
    try fixture.old_search.entered.waitTimeout(io, timeout());
    browse(host, ticket, .{ .kind = .keyword, .key = "intermediate-one" });
    try fixture.old_search.canceled.waitTimeout(io, timeout());
    browse(host, ticket, .{ .kind = .keyword, .key = "intermediate-two" });
    var replacement = "next-fixture".*;
    browse(host, ticket, .{ .kind = .keyword, .key = &replacement });
    @memset(&replacement, '_');
    host.dispatch(host.context, .{ .open_player = .{ .ticket = 15, .video_id = Fixture.video_id } });
    const independent = (try settled(io, host, 15, .player)).player;
    try std.testing.expectEqualStrings(Fixture.title, independent.title);
    try std.testing.expect(!fixture.new_search.entered.isSet());
    fixture.old_search.release.set(io);
    try fixture.new_search.entered.waitTimeout(io, timeout());
    try std.testing.expect(fixture.old_search.finished.isSet());
    const pending = host.poll(host.context).page;
    try std.testing.expectEqual(ticket, pending.ticket);
    try std.testing.expectEqual(model.Load.loading, pending.state);
    fixture.new_search.release.set(io);
    const latest = (try settled(io, host, ticket, .page)).page;
    try std.testing.expectEqual(model.Load.ready, latest.state);
    try std.testing.expectEqual(1, latest.items.len);
    try std.testing.expectEqualStrings("新しい検索", latest.items[0].title);
    try std.testing.expectEqual(0, fixture.unexpectedRequests());
}

test "guest host closing a player cancels a pending watch and never restores it" {
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(std.testing.allocator, io, fixture.client(io));
    defer ctl.deinit();
    defer fixture.closing_watch.release.set(io);
    const host = ctl.host();
    host.dispatch(host.context, .{ .open_player = .{ .ticket = 20, .video_id = "sm702" } });
    try fixture.closing_watch.entered.waitTimeout(io, timeout());
    try std.testing.expectEqual(model.Load.loading, host.poll(host.context).player.state);
    host.dispatch(host.context, .close_player);
    try fixture.closing_watch.canceled.waitTimeout(io, timeout());
    try fixture.closing_watch.finished.waitTimeout(io, timeout());
    const closed = host.poll(host.context).player;
    try std.testing.expectEqual(model.Load.idle, closed.state);
    try std.testing.expectEqual(0, closed.ticket);
    try std.testing.expect(closed.frame == null and closed.comments.len == 0);
    // The page worker remains usable after the player closes.
    browse(host, 21, .{ .kind = .video, .key = Fixture.video_id });
    const detail = try settled(io, host, 21, .page);
    try std.testing.expectEqual(model.Load.ready, detail.page.state);
    try std.testing.expectEqual(model.Load.idle, detail.player.state);
    try std.testing.expectEqual(0, fixture.unexpectedRequests());
}

fn visitInput(allocator: Allocator, host: model.Host, history: *model.History, text: []const u8, ticket: u64) !void {
    var temporary = std.heap.ArenaAllocator.init(allocator);
    defer temporary.deinit();
    const typed = model.input(text, false, .popular, false) orelse return error.InvalidUrl;
    const prepare = host.prepare_route orelse return error.MissingGuestRoutePreparation;
    const route = try prepare(temporary.allocator(), typed);
    try history.go(allocator, route);
    browse(host, ticket, history.current().route);
}

test "guest host prepares typed routes before history and guest requests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(allocator, io, fixture.client(io));
    defer ctl.deinit();
    const host = ctl.host();
    var history: model.History = .{};
    defer history.deinit(allocator);
    try history.go(allocator, .{});
    for ([_][]const u8{
        "https://www.nicovideo.jp/watch/sm701?token=fixture-private-query",
        "https://outside.invalid/watch/sm701",
        "domand_bid=fixture-private-keyword",
    }) |text| {
        if (visitInput(allocator, host, &history, text, 24)) |_| return error.AcceptedPrivateInput else |err| switch (err) {
            error.InvalidUrl, error.InvalidSearch => {},
            else => return err,
        }
    }
    try std.testing.expect(!history.canBack());
    try std.testing.expectEqual(model.Kind.home, history.current().route.kind);
    for (&fixture.counts) |*count| try std.testing.expectEqual(0, count.load(.acquire));
    try std.testing.expectEqual(0, fixture.unexpectedRequests());
    try visitInput(allocator, host, &history, "https://www.nicovideo.jp/watch/SM701", 25);
    const canonical = history.current().route;
    try std.testing.expect(history.canBack());
    try std.testing.expectEqual(model.Kind.video, canonical.kind);
    try std.testing.expectEqualStrings(Fixture.video_id, canonical.key);
    const detail = try settled(io, host, 25, .page);
    try std.testing.expectEqualStrings(Fixture.video_id, detail.page.video_id);
    try publicOnly(allocator, detail);
}

test "guest host deinit cancels and joins both lanes before releasing the borrowed transport" {
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var ctl: Controller = undefined;
    try ctl.init(std.testing.allocator, io, fixture.client(io));
    var running = true;
    defer if (running) {
        fixture.new_search.release.set(io);
        fixture.closing_watch.release.set(io);
        ctl.deinit();
    };
    const host = ctl.host();
    browse(host, 30, .{ .kind = .keyword, .key = "next-fixture" });
    host.dispatch(host.context, .{ .open_player = .{ .ticket = 31, .video_id = "sm702" } });
    try fixture.new_search.entered.waitTimeout(io, timeout());
    try fixture.closing_watch.entered.waitTimeout(io, timeout());
    ctl.deinit();
    running = false;
    for ([_]*const Gate{ &fixture.new_search, &fixture.closing_watch }) |g| {
        try std.testing.expect(g.canceled.isSet());
        try std.testing.expect(g.finished.isSet());
    }
    try std.testing.expectEqual(0, fixture.unexpectedRequests());
}
