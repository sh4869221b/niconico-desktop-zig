//! Shared vocabulary between the Windows view and the application controller.
const std = @import("std");

pub const Kind = enum { home, keyword, tag, video, uploads, public_mylists, author_series, series, mylist, own_mylists, saved, history, link };

pub const Sort = enum { popular, personalized, posted, views, last_comment, likes, comments, mylists, duration };
pub const sorts = [_]Sort{ .popular, .personalized, .posted, .views, .last_comment, .likes, .comments, .mylists, .duration };
pub const sort_labels = [_][]const u8{ "ニコニコで人気", "あなたへのおすすめ", "投稿日時", "再生数", "コメント日時", "いいね！数", "コメント数", "マイリスト登録数", "再生時間" };

pub const Route = struct {
    kind: Kind = .home,
    key: []const u8 = "",
    page: u32 = 1,
    sort: Sort = .popular,
    ascending: bool = false,

    pub fn isSearch(r: Route) bool {
        return r.kind == .keyword or r.kind == .tag;
    }

    pub fn eql(a: Route, b: Route) bool {
        return a.kind == b.kind and a.page == b.page and a.sort == b.sort and
            a.ascending == b.ascending and (if (a.kind == .video) std.ascii.eqlIgnoreCase(a.key, b.key) else std.mem.eql(u8, a.key, b.key));
    }
};

fn videoId(s: []const u8) bool {
    if (s.len < 3 or s.len > 22) return false;
    const prefix = s[0..2];
    if (!(std.ascii.eqlIgnoreCase(prefix, "sm") or std.ascii.eqlIgnoreCase(prefix, "nm") or std.ascii.eqlIgnoreCase(prefix, "so"))) return false;
    for (s[2..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A keyword/tag string stays UTF-8. Absolute URLs are sent to the controller's
/// route resolver. This view never opens an arbitrary address in a web control.
pub fn input(raw: []const u8, by_tag: bool, sort: Sort, asc: bool) ?Route {
    const key = std.mem.trim(u8, raw, " \r\n\t");
    if (key.len == 0 or std.mem.eql(u8, key, ".") or std.mem.eql(u8, key, "..")) return null;
    const count = std.unicode.utf8CountCodepoints(key) catch return null;
    if (count > 500) return null;
    for (key) |byte| if (std.ascii.isControl(byte)) return null;
    const looks_like_url = std.mem.indexOf(u8, key, "://") != null or std.mem.startsWith(u8, key, "//");
    if (by_tag) {
        if (looks_like_url) return null;
        return .{ .kind = .tag, .key = key, .sort = sort, .ascending = asc };
    }
    if (videoId(key)) return .{ .kind = .video, .key = key };
    if (looks_like_url) return .{ .kind = .link, .key = key };
    return .{ .kind = .keyword, .key = key, .sort = sort, .ascending = asc };
}

pub const Visit = struct { route: Route, selected: i32 = -1, top: i32 = 0 };
pub const History = struct {
    visits: std.ArrayList(Visit) = .empty,
    index: usize = 0,

    pub fn deinit(h: *History, a: std.mem.Allocator) void {
        for (h.visits.items) |v| a.free(v.route.key);
        h.visits.deinit(a);
    }

    pub fn current(h: *History) *Visit {
        return &h.visits.items[h.index];
    }

    pub fn canBack(h: History) bool {
        return h.index > 0;
    }

    pub fn canForward(h: History) bool {
        return h.index + 1 < h.visits.items.len;
    }

    pub fn go(h: *History, a: std.mem.Allocator, r: Route) !void {
        if (h.visits.items.len != 0 and h.current().route.eql(r)) return;
        // Allocate before dropping forward history. Handles aliases of old routes.
        const owned = try a.dupe(u8, r.key);
        errdefer a.free(owned);
        if (r.kind == .video) _ = std.ascii.lowerString(owned, owned);
        try h.visits.ensureUnusedCapacity(a, 1);
        if (h.visits.items.len != 0) {
            for (h.visits.items[h.index + 1 ..]) |v| a.free(v.route.key);
            h.visits.shrinkRetainingCapacity(h.index + 1);
        }
        if (h.visits.items.len == 128) a.free(h.visits.orderedRemove(0).route.key);
        var copy = r;
        copy.key = owned;
        h.visits.appendAssumeCapacity(.{ .route = copy });
        h.index = h.visits.items.len - 1;
    }
};

pub const Frame = struct {
    /// Top-down B,G,R,X bytes. Padded scanlines are supported.
    pixels: []const u8,
    width: u32,
    height: u32,
    stride: u32,

    pub fn valid(f: Frame) bool {
        return f.width != 0 and f.height != 0 and f.height <= std.math.maxInt(i32) and
            f.stride % 4 == 0 and f.stride / 4 >= f.width and
            @as(u64, f.stride) * f.height <= f.pixels.len;
    }
};

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32,
    h: i32,

    pub fn fit(r: Rect, w: u32, h: u32) Rect {
        if (r.w <= 0 or r.h <= 0 or w == 0 or h == 0) return .{ .w = 0, .h = 0 };
        const rw: u32 = @intCast(r.w);
        const rh: u32 = @intCast(r.h);
        const fw: i32 = @intCast(@min(rw, @as(u64, rh) * w / h));
        const fh: i32 = @intCast(@min(rh, @as(u64, rw) * h / w));
        return .{ .x = r.x + @divTrunc(r.w - fw, 2), .y = r.y + @divTrunc(r.h - fh, 2), .w = fw, .h = fh };
    }

    pub fn overlay(r: Rect, picture: Rect) Rect {
        const width: i32 = @intCast(@min(@as(i64, r.w), @divTrunc(@as(i64, picture.h) * 16, 9)));
        return .{ .x = r.x + @divTrunc(r.w - width, 2), .y = picture.y, .w = width, .h = picture.h };
    }
};

pub fn seekRelative(position: u64, duration: u64, delta: i32) u64 {
    return @min(duration, if (delta < 0) position -| @as(u64, @abs(delta)) else position +| @as(u64, @intCast(delta)));
}

pub const Author = struct {
    id: []const u8 = "",
    /// Empty for an account ID. Anonymous identities are scoped to one video.
    video: []const u8 = "",

    pub fn eql(a: Author, b: Author) bool {
        return a.id.len != 0 and std.mem.eql(u8, a.id, b.id) and std.mem.eql(u8, a.video, b.video);
    }
};

pub const Comment = struct {
    position_ms: u64,
    text: []const u8,
    commands: []const []const u8 = &.{},
    author: Author = .{},
};

pub const Card = struct {
    title: []const u8,
    subtitle: []const u8 = "",
    /// Unavailable rows retain their title and list position, with no action.
    target: ?Route = null,
    thumbnail: ?Frame = null,
    masked: bool = false,

    pub fn visibleThumbnail(card: Card) ?Frame {
        if (card.masked) return null;
        const image = card.thumbnail orelse return null;
        return if (image.valid()) image else null;
    }
};

pub const Load = enum { idle, loading, ready, failed };
pub const Page = struct {
    ticket: u64 = 0,
    revision: u64 = 0,
    state: Load = .idle,
    title: []const u8 = "",
    summary: []const u8 = "",
    status: []const u8 = "",
    items: []const Card = &.{},
    next_page: bool = false,
    /// A canonical video target when the user opened an official URL.
    video_id: []const u8 = "",
};

pub const Player = struct {
    ticket: u64 = 0,
    /// Increment for a change to title, summary, status, comments or blocked authors.
    revision: u64 = 0,
    /// Increment on each new decoded frame, even while paused after a seek.
    frame_revision: u64 = 0,
    state: Load = .idle,
    title: []const u8 = "",
    summary: []const u8 = "",
    status: []const u8 = "",
    comments: []const Comment = &.{},
    /// The controller persists NG and returns its complete list here.
    blocked: []const Author = &.{},
    frame: ?Frame = null,
    duration_ms: u64 = 0,
    position_ms: u64 = 0,
    paused: bool = false,
    muted: bool = false,
    volume: u8 = 80,
};

pub const Preferences = struct {
    danmaku: bool = true,
    comments: bool = true,
    follow: bool = true,
    overview: bool = false,
    sort: Sort = .popular,
    ascending: bool = false,
};

pub const Snapshot = struct {
    page: Page = .{},
    player: Player = .{},
    login_status: []const u8 = "",
};

pub const Resume = struct { position_ms: u64, paused: bool };

pub const Action = union(enum) {
    browse: struct { ticket: u64, route: Route },
    open_player: struct {
        ticket: u64,
        video_id: []const u8,
        /// The last confirmed playback state when retrying a failed stream.
        resume_from: ?Resume = null,
    },
    close_player,
    pause: bool,
    seek_ms: u64,
    mute: bool,
    volume: u8,
    block: struct { author: Author, blocked: bool },
    save: Route,
    login,
    recheck_login,
    preferences: Preferences,
};

/// Callbacks on context run serially on the UI thread, including when a callback
/// causes synchronous Win32 messages. dispatch must copy any strings it keeps
/// after returning and queue slow work. A poll result and its nested slices
/// remain immutable until entry into the next poll, including across dispatch.
/// The controller discards obsolete worker completions and echoes request tickets.
pub const Host = struct {
    context: *anyopaque,
    dispatch: *const fn (*anyopaque, Action) void,
    poll: *const fn (*anyopaque) Snapshot,
    initial_preferences: Preferences = .{},
    /// A host without media playback can still open public comments and metadata.
    can_play_media: bool = true,
    /// Pure navigation policy, evaluated before history during window input.
    /// It may run during a nested message and must not enter the host or UI.
    /// History copies the returned key immediately.
    prepare_route: ?*const fn (std.mem.Allocator, Route) anyerror!Route = null,
    /// Called once per frame revision after a visible stage blit and EndPaint.
    on_presented: ?*const fn (context: *anyopaque, ticket: u64, frame_revision: u64) void = null,
};

test "navigation owns query text, keeps return focus and prunes forward history" {
    var h: History = .{};
    defer h.deinit(std.testing.allocator);
    try h.go(std.testing.allocator, .{});
    var query = "ab".*;
    try h.go(std.testing.allocator, input(&query, true, .views, false).?);
    query[0] = 'z';
    h.current().selected = 8;
    try h.go(std.testing.allocator, .{ .kind = .video, .key = "sm9" });
    h.index -= 1;
    try std.testing.expectEqualStrings("ab", h.current().route.key);
    try std.testing.expectEqual(@as(i32, 8), h.current().selected);
    try h.go(std.testing.allocator, .{ .kind = .saved });
    try std.testing.expect(!h.canForward());
    try std.testing.expect(h.canBack());
}

test "input and seek boundaries" {
    try std.testing.expect(input(" \t ", false, .popular, false) == null);
    try std.testing.expectEqual(Kind.tag, input(" SM9 ", true, .posted, true).?.kind);
    try std.testing.expectEqual(Kind.video, input(" SM9 ", false, .posted, true).?.kind);
    try std.testing.expect(input("https://nico.ms/sm9", true, .popular, false) == null);
    try std.testing.expectEqual(Kind.keyword, input("sm9x", false, .posted, true).?.kind);
    try std.testing.expectEqual(Kind.link, input("https://nico.ms/sm9", false, .popular, false).?.kind);
    try std.testing.expectEqual(@as(u64, 6234), seekRelative(1234, 8000, 5000));
    try std.testing.expectEqual(@as(u64, 0), seekRelative(1234, 8000, -5000));
    try std.testing.expectEqual(@as(u64, 8000), seekRelative(8000, 8000, 5000));
}

test "typed video identifiers have a canonical route while tag casing is retained" {
    var h: History = .{};
    defer h.deinit(std.testing.allocator);
    try h.go(std.testing.allocator, input("NM12", false, .popular, false).?);
    try h.go(std.testing.allocator, input("nm12", false, .popular, false).?);
    try std.testing.expectEqual(@as(usize, 1), h.visits.items.len);
    try std.testing.expectEqualStrings("nm12", h.current().route.key);
    try h.go(std.testing.allocator, input("NM12", true, .popular, false).?);
    try std.testing.expectEqualStrings("NM12", h.current().route.key);
}

test "BGRA stride and letterboxing" {
    const bytes: [24]u8 = @splat(0);
    const valid: Frame = .{ .pixels = &bytes, .width = 2, .height = 2, .stride = 12 };
    try std.testing.expect(valid.valid());
    var invalid = valid;
    invalid.height = 3;
    try std.testing.expect(!invalid.valid());
    invalid = valid;
    invalid.stride = 4;
    try std.testing.expect(!invalid.valid());
    const view: Rect = .{ .w = 700, .h = 360 };
    const picture = view.fit(320, 240);
    try std.testing.expectEqual(Rect{ .x = 110, .w = 480, .h = 360 }, picture);
    try std.testing.expectEqual(Rect{ .x = 30, .w = 640, .h = 360 }, view.overlay(picture));
}
