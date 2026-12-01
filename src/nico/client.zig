const std = @import("std");
const common = @import("common.zig");
const http = @import("http.zig");

pub const AccessResponse = struct { body: []const u8, delivery_cookie: ?[]const u8 };

/// Per-operation results are allocated from the caller's arena. The transport
/// must outlive the client. All service requests use public guest access.
pub const Client = struct {
    io: std.Io,
    transport: http.Transport,

    pub fn init(underlying: *std.http.Client) Client {
        return .{ .io = underlying.io, .transport = http.transport(underlying) };
    }

    pub fn hasSession(_: Client) bool {
        return false;
    }

    pub fn get(self: Client, arena: std.mem.Allocator, url: []const u8, signed: bool) ![]const u8 {
        const uri = try common.checkedUri(url);
        const host = common.component(uri.host.?);
        const path = common.component(uri.path);
        const kind = getKind(host, path) orelse return error.UnapprovedEndpoint;
        if (signed or kind == .account or kind == .watch_account) return error.SignInRequired;
        const playback = kind == .watch_guest;
        const api = std.mem.eql(u8, host, "nvapi.nicovideo.jp");
        var headers: Headers = .{};
        headers.add("User-Agent", "NiconicoDesktopZig");
        if (api or playback) headers.frontend();
        if (playback) headers.player();
        headers.add("Accept", if (kind == .details) "application/xml, text/xml" else "application/json");
        const response = try self.transport.send(arena, .{
            .method = .GET,
            .url = url,
            .headers = headers.slice(),
            .limit = if (playback) 8 << 20 else 4 << 20,
            .timeout_ms = if (playback) 15000 else 12000,
        });
        try common.status(response.status);
        if (response.status != 200) return error.InvalidResponse;
        return response.body;
    }

    pub fn access(self: Client, arena: std.mem.Allocator, url: []const u8, signed: bool, key: []const u8, payload: []const u8) !AccessResponse {
        const uri = try common.checkedUri(url);
        if (!std.mem.eql(u8, common.component(uri.host.?), "nvapi.nicovideo.jp") or
            !watchPath(common.component(uri.path), "/v1/watch/", "/access-rights/hls")) return error.UnapprovedEndpoint;
        if (signed) return error.SignInRequired;
        if (key.len == 0 or key.len > 4096 or payload.len == 0 or payload.len > 1 << 20) return error.InvalidResponse;
        for (key) |b| if (b < 0x21 or b > 0x7e) return error.InvalidResponse;
        var headers: Headers = .{};
        headers.add("User-Agent", "NiconicoDesktopZig");
        headers.frontend();
        headers.player();
        headers.add("Accept", "application/json");
        headers.add("Content-Type", "application/json");
        headers.add("X-Request-With", "https://www.nicovideo.jp");
        headers.add("X-Access-Right-Key", key);
        const response = try self.transport.send(arena, .{
            .method = .POST,
            .url = url,
            .body = payload,
            .headers = headers.slice(),
            .limit = 8 << 20,
            .capture_delivery_cookie = true,
        });
        try common.status(response.status);
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        return .{ .body = response.body, .delivery_cookie = deliveryCookie(response.set_cookies, now) };
    }

    pub fn threads(self: Client, arena: std.mem.Allocator, url: []const u8, payload: []const u8) ![]const u8 {
        const uri = try common.checkedUri(url);
        if (!common.commentHost(common.component(uri.host.?)) or uri.query != null or
            !std.mem.eql(u8, common.component(uri.path), "/v1/threads")) return error.UnapprovedEndpoint;
        if (payload.len == 0 or payload.len > 1 << 20) return error.InvalidResponse;
        var headers: Headers = .{};
        headers.add("User-Agent", "NiconicoDesktopZig");
        headers.frontend();
        headers.player();
        headers.add("Accept", "application/json");
        headers.add("Content-Type", "text/plain;charset=UTF-8");
        headers.add("X-Client-Os-Type", "others");
        const response = try self.transport.send(arena, .{
            .method = .POST,
            .url = url,
            .body = payload,
            .headers = headers.slice(),
            .limit = 8 << 20,
        });
        try common.status(response.status);
        return response.body;
    }

    pub fn delivery(self: Client, arena: std.mem.Allocator, url: []const u8, cookie: []const u8, range: ?common.ByteRange, limit: usize) ![]const u8 {
        if (!common.deliveryUrl(url, false)) return error.UnapprovedEndpoint;
        if (limit == 0) return error.ResponseTooLarge;
        var headers: Headers = .{};
        headers.add("User-Agent", "NiconicoDesktopZig");
        headers.add("Origin", "https://www.nicovideo.jp");
        headers.add("Referer", "https://www.nicovideo.jp/");
        var bid_buffer: [4120]u8 = undefined;
        defer std.crypto.secureZero(u8, &bid_buffer);
        if (common.deliveryUrl(url, true)) {
            if (!validDeliveryCookie(cookie)) return error.DeliveryPermissionRequired;
            headers.add("Cookie", std.mem.print(&bid_buffer, "domand_bid={s}", .{cookie}) catch return error.InvalidResponse);
        }
        var range_buffer: [64]u8 = undefined;
        const effective_limit = if (range) |part| blk: {
            if (part.length == 0 or part.length > limit) return error.InvalidRange;
            const end = std.math.add(u64, part.offset, part.length - 1) catch return error.InvalidRange;
            headers.add("Range", std.mem.print(&range_buffer, "bytes={d}-{d}", .{ part.offset, end }) catch return error.InvalidRange);
            break :blk @as(usize, @intCast(part.length));
        } else limit;
        const response = try self.transport.send(arena, .{
            .method = .GET,
            .url = url,
            .headers = headers.slice(),
            .limit = effective_limit,
            .timeout_ms = 20000,
        });
        try common.status(response.status);
        if (range) |part| {
            if (response.status != 206 or response.body.len != part.length or
                !rangeMatches(response.content_range orelse return error.InvalidRange, part)) return error.InvalidRange;
        } else if (response.status != 200) return error.InvalidResponse;
        return response.body;
    }

    pub fn thumbnail(self: Client, arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
        const url = try common.thumbnailUrl(arena, raw) orelse return error.UnapprovedEndpoint;
        const response = try self.transport.send(arena, .{
            .method = .GET,
            .url = url,
            .headers = &.{.{ .name = "User-Agent", .value = "NiconicoDesktopZig" }},
            .limit = 1 << 20,
            .timeout_ms = 8000,
        });
        try common.status(response.status);
        if (response.status != 200) return error.InvalidResponse;
        return response.body;
    }
};

fn validDeliveryCookie(value: []const u8) bool {
    if (value.len == 0 or value.len > 4096) return false;
    for (value) |b| switch (b) {
        0x21, 0x23...0x2b, 0x2d...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
        else => return false,
    };
    return true;
}

fn pathId(path: []const u8, prefix: []const u8, suffix: []const u8, max_len: usize) bool {
    const rest = std.mem.cutPrefix(u8, path, prefix) orelse return false;
    const id = std.mem.cutSuffix(u8, rest, suffix) orelse return false;
    return common.digits(id, max_len);
}

fn watchPath(path: []const u8, prefix: []const u8, suffix: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, prefix) orelse return false;
    return common.validVideoId(std.mem.cutSuffix(u8, rest, suffix) orelse return false);
}

const GetKind = enum { catalog, account, details, watch_account, watch_guest };

fn getKind(host: []const u8, path: []const u8) ?GetKind {
    const eq = std.mem.eql;
    if (eq(u8, host, "www.nicovideo.jp")) {
        if (watchPath(path, "/api/watch/v3/", "")) return .watch_account;
        if (watchPath(path, "/api/watch/v3_guest/", "")) return .watch_guest;
    } else if (eq(u8, host, "ext.nicovideo.jp") and watchPath(path, "/api/getthumbinfo/", "")) {
        return .details;
    } else if (eq(u8, host, "snapshot.search.nicovideo.jp") and eq(u8, path, "/api/v2/snapshot/video/contents/search")) {
        return .catalog;
    } else if (eq(u8, host, "nvapi.nicovideo.jp")) {
        if (eq(u8, path, "/v1/users/me") or eq(u8, path, "/v1/users/me/mylists") or
            pathId(path, "/v1/users/me/mylists/", "", 12)) return .account;
        if (eq(u8, path, "/v2/search/video") or pathId(path, "/v2/mylists/", "", 12) or
            pathId(path, "/v2/series/", "", 12) or pathId(path, "/v3/users/", "/videos", 9) or
            pathId(path, "/v1/users/", "/mylists", 9) or pathId(path, "/v1/users/", "/series", 9)) return .catalog;
    }
    return null;
}

const Headers = struct {
    items: [16]std.http.Header = undefined,
    len: usize = 0,

    fn add(self: *Headers, name: []const u8, value: []const u8) void {
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
    }

    fn frontend(self: *Headers) void {
        self.add("X-Frontend-Id", "6");
        self.add("X-Frontend-Version", "0");
    }

    fn player(self: *Headers) void {
        self.add("Accept-Language", "ja-JP,ja;q=0.9");
        self.add("X-Niconico-Language", "ja-jp");
        self.add("Origin", "https://www.nicovideo.jp");
        self.add("Referer", "https://www.nicovideo.jp/");
    }

    fn slice(self: *const Headers) []const std.http.Header {
        return self.items[0..self.len];
    }
};

fn rangeMatches(content_range: []const u8, r: common.ByteRange) bool {
    const raw = std.mem.cutPrefix(u8, content_range, "bytes ") orelse return false;
    const bounds = std.mem.cutScalar(u8, raw, '/') orelse return false;
    const ends = std.mem.cutScalar(u8, bounds[0], '-') orelse return false;
    if (!common.digits(ends[0], 20) or !common.digits(ends[1], 20)) return false;
    const first = std.fmt.parseInt(u64, ends[0], 10) catch return false;
    const last = std.fmt.parseInt(u64, ends[1], 10) catch return false;
    if (first != r.offset or last < first or r.length == 0 or last - first != r.length - 1) return false;
    if (std.mem.eql(u8, bounds[1], "*")) return true;
    return common.digits(bounds[1], 20) and (std.fmt.parseInt(u64, bounds[1], 10) catch return false) > last;
}

fn deliveryCookie(lines: []const []const u8, now: i64) ?[]const u8 {
    var bid: ?[]const u8 = null;
    for (lines) |line| {
        var attributes = std.mem.splitScalar(u8, line, ';');
        const pair = std.mem.trim(u8, attributes.first(), " \t");
        const raw = std.mem.cutPrefix(u8, pair, "domand_bid=") orelse continue;
        const value = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw[1 .. raw.len - 1] else raw;
        switch (deliveryScope(attributes, now)) {
            .other_scope => {},
            .clear => bid = null,
            .grant => bid = if (validDeliveryCookie(value)) value else null,
        }
    }
    return bid;
}

const CookieAction = enum { other_scope, clear, grant };

fn deliveryScope(input: std.mem.SplitIterator(u8, .scalar), now: i64) CookieAction {
    var attributes = input;
    var domain: []const u8 = "";
    var path: []const u8 = "";
    var secure = false;
    var expires: ?[]const u8 = null;
    var max_age: ?[]const u8 = null;
    while (attributes.next()) |raw| {
        const attr = std.mem.trim(u8, raw, " \t");
        const pair = std.mem.cutScalar(u8, attr, '=') orelse {
            if (std.ascii.eqlIgnoreCase(attr, "Secure")) secure = true;
            continue;
        };
        if (std.ascii.eqlIgnoreCase(pair[0], "Domain")) {
            domain = std.mem.cutPrefix(u8, pair[1], ".") orelse pair[1];
        } else if (std.ascii.eqlIgnoreCase(pair[0], "Path")) {
            path = pair[1];
        } else if (std.ascii.eqlIgnoreCase(pair[0], "Max-Age")) {
            max_age = pair[1];
        } else if (std.ascii.eqlIgnoreCase(pair[0], "Expires")) {
            expires = pair[1];
        }
    }
    // nvapi issued this cookie. Only its parent domain also covers delivery.
    // The default cookie path of the access POST does not cover media requests.
    if (!std.ascii.eqlIgnoreCase(domain, "nicovideo.jp") or !std.mem.eql(u8, path, "/")) return .other_scope;
    if (!secure) return .clear;
    if (max_age) |text| {
        const age = std.fmt.parseInt(i64, text, 10) catch return .clear;
        return if (age > 0) .grant else .clear;
    }
    if (expires) |text| {
        const end = cookieTimestamp(text) orelse return .clear;
        if (end <= now) return .clear;
    }
    return .grant;
}

fn cookieTimestamp(text: []const u8) ?i64 {
    var day: ?u8 = null;
    var month: ?std.time.epoch.Month = null;
    var year: ?u16 = null;
    var time: ?u32 = null;
    var parts = std.mem.tokenizeAny(u8, text, " ,\t-");
    while (parts.next()) |part| {
        if (std.mem.findScalar(u8, part, ':') != null) {
            if (time != null) return null;
            var clock = std.mem.splitScalar(u8, part, ':');
            const h = parseDatePart(clock.next() orelse return null) orelse return null;
            const m = parseDatePart(clock.next() orelse return null) orelse return null;
            const s = parseDatePart(clock.next() orelse return null) orelse return null;
            if (clock.next() != null or h > 23 or m > 59 or s > 59) return null;
            time = @as(u32, h) * 3600 + @as(u32, m) * 60 + s;
        } else if (common.digits(part, 4)) {
            if (part.len <= 2 and day == null) {
                day = parseDatePart(part);
            } else if (year == null) {
                const y = std.fmt.parseInt(u16, part, 10) catch return null;
                year = if (y < 70) y + 2000 else if (y < 100) y + 1900 else y;
            }
        } else {
            inline for (std.enums.values(std.time.epoch.Month)) |m| {
                if (std.ascii.eqlIgnoreCase(part, @tagName(m))) month = m;
            }
        }
    }
    const y = year orelse return null;
    const m = month orelse return null;
    const d = day orelse return null;
    if (y < 1601 or d == 0 or d > std.time.epoch.getDaysInMonth(y, m)) return null;
    var days = startOfYear(y) - startOfYear(1970) + d - 1;
    inline for (std.enums.values(std.time.epoch.Month)) |prior| {
        if (prior.numeric() < m.numeric()) days += std.time.epoch.getDaysInMonth(y, prior);
    }
    return days * 86400 + (time orelse return null);
}

fn parseDatePart(text: []const u8) ?u8 {
    return if (common.digits(text, 2)) std.fmt.parseInt(u8, text, 10) catch null else null;
}

fn startOfYear(year: u16) i64 {
    const n: i64 = @as(i64, year) - 1;
    return n * 365 + @divTrunc(n, 4) - @divTrunc(n, 100) + @divTrunc(n, 400);
}

test "only a valid server-granted cross-subdomain playback cookie is accepted" {
    const now = 784111777;
    try std.testing.expectEqual(@as(i64, now), cookieTimestamp("Sun, 06 Nov 1994 08:49:37 GMT").?);
    try std.testing.expectEqual(@as(i64, now), cookieTimestamp("Sunday, 06-Nov-94 08:49:37 GMT").?);
    try std.testing.expectEqual(@as(i64, now), cookieTimestamp("Sun Nov  6 08:49:37 1994").?);
    for ([_][]const u8{
        "domain=.nicovideo.jp; Path=/; Secure; HttpOnly",
        "domain=nicovideo.jp; Path=/; Secure; Expires=Sun, 06 Nov 1994 08:49:37 GMT; Max-Age=30",
        "domain=nicovideo.jp; Path=/; Secure; Expires=unknown; Max-Age=30",
    }) |s| try std.testing.expect(deliveryScope(std.mem.splitScalar(u8, s, ';'), now) == .grant);
    for ([_][]const u8{
        "domain=.nicovideo.jp; Path=/", "domain=.jp; Path=/; Secure",                      "domain=nvapi.nicovideo.jp; Path=/; Secure",
        "domain=.nicovideo.jp; Secure", "domain=.nicovideo.jp; Path=/; Secure; Max-Age=0", "domain=.nicovideo.jp; Path=/; Secure; Expires=Sun, 06 Nov 1994 08:49:37 GMT",
    }) |s| try std.testing.expect(deliveryScope(std.mem.splitScalar(u8, s, ';'), now) != .grant);
}

test "only updates for the delivery cookie's domain and path replace its grant" {
    const issued = "domand_bid=sample; Domain=.nicovideo.jp; Path=/; Secure";
    const host_only = "domand_bid=other; Path=/; Secure";
    const path_only = "domand_bid=; Domain=.nicovideo.jp; Path=/account; Secure; Max-Age=0";
    const expired = "domand_bid=; Domain=.nicovideo.jp; Path=/; Secure; Max-Age=0";
    const quoted = "domand_bid=\"replacement\"; Domain=.nicovideo.jp; Path=/; Secure";
    try std.testing.expectEqualStrings("sample", deliveryCookie(&.{ issued, host_only, path_only }, 0).?);
    try std.testing.expectEqual(null, deliveryCookie(&.{ issued, expired, host_only }, 0));
    try std.testing.expectEqualStrings("sample", deliveryCookie(&.{ expired, host_only, issued }, 0).?);
    try std.testing.expectEqualStrings("replacement", deliveryCookie(&.{ issued, quoted }, 0).?);
}

test "byte range ownership and total size" {
    const range: common.ByteRange = .{ .offset = 12, .length = 4 };
    try std.testing.expect(rangeMatches("bytes 12-15/16", range));
    try std.testing.expect(rangeMatches("bytes 12-15/*", range));
    try std.testing.expect(!rangeMatches("bytes 1-4/16", range));
    try std.testing.expect(!rangeMatches("bytes 12-15/15", range));
}
