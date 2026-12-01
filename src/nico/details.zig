//! Public video information from Niconico's getthumbinfo endpoint.
//! The allocator passed to load/parse is a per-result arena. All returned
//! strings, including the ID, remain valid independently of the response bytes.
const std = @import("std");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);
const spaces = " \t\r\n";
const max_bytes = 4 << 20;
const max_depth = 48;

pub const Publisher = struct {
    pub const Kind = enum { user, channel };

    kind: Kind,
    id: ?[]const u8,
    name: []const u8,
    videos_url: ?[]const u8 = null,
    mylists_url: ?[]const u8 = null,
    series_url: ?[]const u8 = null,
};

pub const Details = struct {
    id: []const u8,
    title: []const u8,
    /// Text for direct presentation in the native UI.
    description: []const u8,
    /// Original author-provided markup for the native link formatter.
    description_markup: []const u8,
    duration_seconds: ?u32,
    posted_at: ?[]const u8,
    views: ?u64,
    comments: ?u64,
    mylists: ?u64,
    thumbnail_url: ?[]const u8,
    publisher: ?Publisher,
    /// null for missing/unreadable Japanese tag metadata, an empty slice for
    /// an explicit empty Japanese tag group. Preserve the exact search term.
    tags: ?[]const []const u8,
};

pub fn load(arena: Allocator, client: anytype, id: []const u8) !Details {
    if (!common.validVideoId(id)) return error.InvalidVideoId;
    const url = try arena.print("https://ext.nicovideo.jp/api/getthumbinfo/{s}", .{id});
    return parse(arena, id, try client.get(arena, url, false));
}

const Scalar = enum { video_id, title, description, length, first_retrieve, view_counter, comment_num, mylist_counter, thumbnail_url, user_id, user_nickname, ch_id, ch_name };
const Scalars = std.enums.EnumArray(Scalar, ?[]const u8);
const Element = union(enum) { root, thumb, tag_group, tag, service_error, error_code, scalar: Scalar, skip };

const Header = struct {
    name: []const u8,
    status: []const u8 = "",
    domain: []const u8 = "",
    empty: bool = false,
};

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn xmlSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn validXmlChar(c: u21) bool {
    return switch (c) {
        9, 10, 13, 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => true,
        else => false,
    };
}

fn nameStart(c: u21) bool {
    return switch (c) {
        ':', '_', 'A'...'Z', 'a'...'z', 0xc0...0xd6, 0xd8...0xf6, 0xf8...0x2ff, 0x370...0x37d, 0x37f...0x1fff, 0x200c...0x200d, 0x2070...0x218f, 0x2c00...0x2fef, 0x3001...0xd7ff, 0xf900...0xfdcf, 0xfdf0...0xfffd, 0x10000...0xeffff => true,
        else => false,
    };
}

fn nameRest(c: u21) bool {
    return nameStart(c) or switch (c) {
        '-', '.', '0'...'9', 0xb7, 0x300...0x36f, 0x203f...0x2040 => true,
        else => false,
    };
}

fn entity(name: []const u8) ?u21 {
    if (equal(name, "amp")) return '&';
    if (equal(name, "lt")) return '<';
    if (equal(name, "gt")) return '>';
    if (equal(name, "quot")) return '"';
    if (equal(name, "apos")) return '\'';
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x';
    const digits = name[if (hex) @as(usize, 2) else 1..];
    if (digits.len == 0) return null;
    for (digits) |d| {
        if (!(if (hex) std.ascii.isHex(d) else std.ascii.isDigit(d))) return null;
    }
    const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return null;
    return if (validXmlChar(cp)) cp else null;
}

fn putCodepoint(arena: Allocator, dest: *Bytes, cp: u21) !void {
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &utf8) catch return error.InvalidResponse;
    try dest.appendSlice(arena, utf8[0..n]);
}

// Validate every entity, even inside an ignored element or attribute. Only the
// predefined XML entities and literal scalar references can contribute text.
fn decode(arena: Allocator, src: []const u8, attribute: bool, dest: ?*Bytes) !void {
    const special: []const u8 = if (attribute) "&\r\n\t" else "&";
    var offset: usize = 0;
    while (std.mem.findAnyPos(u8, src, offset, special)) |start| {
        if (dest) |out| try out.appendSlice(arena, src[offset..start]);
        if (src[start] == '&') {
            const end = std.mem.findScalarPos(u8, src, start + 1, ';') orelse return error.InvalidResponse;
            const cp = entity(src[start + 1 .. end]) orelse return error.InvalidResponse;
            if (dest) |out| try putCodepoint(arena, out, cp);
            offset = end + 1;
        } else {
            if (dest) |out| try out.append(arena, ' ');
            offset = start + 1;
        }
    }
    if (dest) |out| try out.appendSlice(arena, src[offset..]);
}

const ParseError = error{ InvalidResponse, ResponseTooLarge, UnsupportedEncoding, OutOfMemory };

const Xml = struct {
    arena: Allocator,
    rest: []const u8,
    fields: Scalars = .initFill(null),
    tags: std.ArrayList([]const u8) = .empty,
    tags_known: bool = false,
    thumb_seen: bool = false,
    service_code: []const u8 = "",

    fn consume(x: *Xml, token: []const u8) bool {
        if (!std.mem.startsWith(u8, x.rest, token)) return false;
        x.rest = x.rest[token.len..];
        return true;
    }

    fn space(x: *Xml) bool {
        const trimmed = std.mem.trimStart(u8, x.rest, spaces);
        const found = trimmed.len != x.rest.len;
        x.rest = trimmed;
        return found;
    }

    fn before(x: *Xml, token: []const u8) ParseError![]const u8 {
        const end = std.mem.find(u8, x.rest, token) orelse return error.InvalidResponse;
        const result = x.rest[0..end];
        x.rest = x.rest[end + token.len ..];
        return result;
    }

    fn name(x: *Xml) ParseError![]const u8 {
        var it = std.unicode.Utf8View.initUnchecked(x.rest).iterator();
        if (!nameStart(it.nextCodepoint() orelse return error.InvalidResponse)) return error.InvalidResponse;
        var end = it.i;
        while (it.nextCodepoint()) |cp| {
            if (!nameRest(cp)) break;
            end = it.i;
        }
        const result = x.rest[0..end];
        x.rest = x.rest[end..];
        return result;
    }

    // Both the declaration and normal start tags use quoted attributes. Keep
    // the raw value so the declaration can enforce its own narrower grammar.
    fn attributeValue(x: *Xml) ParseError![]const u8 {
        _ = x.space();
        if (!x.consume("=")) return error.InvalidResponse;
        _ = x.space();
        if (x.rest.len == 0 or (x.rest[0] != '"' and x.rest[0] != '\'')) return error.InvalidResponse;
        const quote = x.rest[0];
        x.rest = x.rest[1..];
        const raw = try x.before(&.{quote});
        if (std.mem.findScalar(u8, raw, '<') != null) return error.InvalidResponse;
        return raw;
    }

    fn declaration(x: *Xml) ParseError!void {
        if (!std.mem.startsWith(u8, x.rest, "<?xml") or x.rest.len <= 5 or !xmlSpace(x.rest[5])) return;
        x.rest = x.rest[5..];
        _ = x.space();
        if (!equal(try x.name(), "version") or !equal(try x.attributeValue(), "1.0")) return error.InvalidResponse;
        var encoding = false;
        var standalone = false;
        while (true) {
            const separated = x.space();
            if (x.consume("?>")) return;
            if (!separated) return error.InvalidResponse;
            const key = try x.name();
            const value = try x.attributeValue();
            if (equal(key, "encoding") and !encoding and !standalone) {
                if (!std.ascii.eqlIgnoreCase(value, "utf-8")) return error.UnsupportedEncoding;
                encoding = true;
            } else if (equal(key, "standalone") and !standalone and (equal(value, "yes") or equal(value, "no"))) {
                standalone = true;
            } else return error.InvalidResponse;
        }
    }

    fn misc(x: *Xml) ParseError!bool {
        if (x.consume("<!--")) {
            const comment = try x.before("-->");
            if (std.mem.find(u8, comment, "--") != null or std.mem.endsWith(u8, comment, "-")) return error.InvalidResponse;
            return true;
        }
        if (x.consume("<?")) {
            const target = try x.name();
            if (std.ascii.eqlIgnoreCase(target, "xml")) return error.InvalidResponse;
            if (!x.consume("?>")) {
                if (!x.space()) return error.InvalidResponse;
                _ = try x.before("?>");
            }
            return true;
        }
        return false;
    }

    fn outside(x: *Xml) ParseError!void {
        while (true) {
            _ = x.space();
            if (!try x.misc()) break;
        }
    }

    fn header(x: *Xml) ParseError!Header {
        if (!x.consume("<")) return error.InvalidResponse;
        var result: Header = .{ .name = try x.name() };
        var names: [64][]const u8 = undefined;
        var count: usize = 0;
        while (true) {
            const separated = x.space();
            if (x.consume(">")) return result;
            if (x.consume("/>")) {
                result.empty = true;
                return result;
            }
            if (!separated) return error.InvalidResponse;
            if (count == names.len) return error.ResponseTooLarge;
            const key = try x.name();
            for (names[0..count]) |other| if (equal(key, other)) return error.InvalidResponse;
            names[count] = key;
            count += 1;
            const raw = try x.attributeValue();
            const retain = equal(key, "status") or equal(key, "domain");
            if (retain) {
                var text: Bytes = .empty;
                try decode(x.arena, raw, true, &text);
                if (equal(key, "status")) result.status = text.items else result.domain = text.items;
            } else try decode(x.arena, raw, true, null);
        }
    }

    fn child(x: *Xml, parent: Element, h: Header) ParseError!Element {
        switch (parent) {
            .root => {
                if (equal(h.name, "thumb")) {
                    if (x.thumb_seen) return error.InvalidResponse;
                    x.thumb_seen = true;
                    return .thumb;
                }
                if (equal(h.name, "error")) return .service_error;
            },
            .thumb => {
                if (equal(h.name, "tags") and (h.domain.len == 0 or equal(h.domain, "jp"))) return .tag_group;
                if (std.meta.stringToEnum(Scalar, h.name)) |key| return .{ .scalar = key };
            },
            .tag_group => if (equal(h.name, "tag")) return .tag,
            .service_error => if (equal(h.name, "code")) return .error_code,
            .tag, .scalar, .error_code => return error.InvalidResponse,
            .skip => {},
        }
        return .skip;
    }

    fn contents(x: *Xml, h: Header, kind: Element, depth: usize) ParseError!void {
        if (depth > max_depth) return error.ResponseTooLarge;
        var text: Bytes = .empty;
        const output: ?*Bytes = switch (kind) {
            .tag, .scalar, .error_code => &text,
            else => null,
        };
        var has_tag = false;
        if (!h.empty) while (true) {
            if (x.rest.len == 0) return error.InvalidResponse;
            if (x.rest[0] != '<') {
                const end = std.mem.findScalar(u8, x.rest, '<') orelse return error.InvalidResponse;
                const raw = x.rest[0..end];
                if (std.mem.find(u8, raw, "]]>") != null) return error.InvalidResponse;
                try decode(x.arena, raw, false, output);
                x.rest = x.rest[end..];
            } else if (x.consume("</")) {
                if (!equal(h.name, try x.name())) return error.InvalidResponse;
                _ = x.space();
                if (!x.consume(">")) return error.InvalidResponse;
                break;
            } else if (x.consume("<![CDATA[")) {
                const raw = try x.before("]]>");
                if (output) |dst| try dst.appendSlice(x.arena, raw);
            } else if (!try x.misc()) {
                // Any declaration (including DTD/ENTITY) fails the name
                // grammar in header(). The reader never resolves resources.
                const next = try x.header();
                const next_kind = try x.child(kind, next);
                if (next_kind == .tag) has_tag = true;
                try x.contents(next, next_kind, depth + 1);
            }
        };
        switch (kind) {
            .scalar => |key| {
                if (x.fields.get(key) != null) return error.InvalidResponse;
                x.fields.set(key, text.items);
            },
            .tag_group => if (!has_tag) {
                x.tags_known = true;
            },
            .tag => {
                if (x.tags.items.len < 24 and validTag(text.items)) {
                    for (x.tags.items) |saved| if (equal(saved, text.items)) return;
                    try x.tags.append(x.arena, text.items);
                    x.tags_known = true;
                }
            },
            .error_code => x.service_code = text.items,
            else => {},
        }
    }

    fn field(x: *const Xml, key: Scalar) []const u8 {
        return x.fields.get(key) orelse "";
    }
};

fn validTag(value: []const u8) bool {
    if (value.len == 0 or value.len > 2000 or equal(value, ".") or equal(value, "..")) return false;
    var it = std.unicode.Utf8View.initUnchecked(value).iterator();
    var count: usize = 0;
    var named = false;
    while (it.nextCodepoint()) |cp| {
        if (cp < 32 or (cp >= 127 and cp <= 159) or count == 500) return false;
        if (!common.isSpace(cp)) named = true;
        count += 1;
    }
    return named;
}

fn unsigned(comptime T: type, value: []const u8) ?T {
    if (value.len == 0) return null;
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, value, 10) catch null;
}

fn duration(value: []const u8) ?u32 {
    const colon = std.mem.findScalar(u8, value, ':') orelse return null;
    if (colon == 0 or colon > 6 or value.len != colon + 3) return null;
    const minutes = unsigned(u32, value[0..colon]) orelse return null;
    const seconds = unsigned(u8, value[colon + 1 ..]) orelse return null;
    if (seconds > 59) return null;
    return minutes * 60 + seconds;
}

pub fn timestamp(value: []const u8) ?[]const u8 {
    if (value.len < 20 or value[4] != '-' or value[7] != '-' or value[10] != 'T' or value[13] != ':' or value[16] != ':') return null;
    const year = unsigned(u16, value[0..4]) orelse return null;
    const month = unsigned(u8, value[5..7]) orelse return null;
    const day = unsigned(u8, value[8..10]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(month))))) return null;
    if ((unsigned(u8, value[11..13]) orelse return null) > 23 or
        (unsigned(u8, value[14..16]) orelse return null) > 59 or
        (unsigned(u8, value[17..19]) orelse return null) > 59) return null;
    var i: usize = 19;
    if (value[i] == '.') {
        i += 1;
        const start = i;
        while (i < value.len and std.ascii.isDigit(value[i])) : (i += 1) {}
        if (i == start) return null;
    }
    const zone = value[i..];
    if (equal(zone, "Z")) return value;
    if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return null;
    if ((unsigned(u8, zone[1..3]) orelse return null) > 23 or (unsigned(u8, zone[4..6]) orelse return null) > 59) return null;
    return value;
}

fn getPublisher(x: *const Xml) !?Publisher {
    const user = x.field(.user_id);
    if (common.digits(user, 9)) {
        return Publisher{
            .kind = .user,
            .id = user,
            .name = common.trimSpace(x.field(.user_nickname)),
            .videos_url = try x.arena.print("https://www.nicovideo.jp/user/{s}/video", .{user}),
            .mylists_url = try x.arena.print("https://www.nicovideo.jp/user/{s}/mylist", .{user}),
            .series_url = try x.arena.print("https://www.nicovideo.jp/user/{s}/series", .{user}),
        };
    }
    const channel = x.field(.ch_id);
    const label = common.trimSpace(x.field(.ch_name));
    if (channel.len == 0 and label.len == 0) return null;
    const id = if (std.mem.startsWith(u8, channel, "ch")) channel[2..] else channel;
    var result: Publisher = .{ .kind = .channel, .name = label, .id = null };
    if (common.digits(id, 12)) {
        result.id = id;
        result.videos_url = try x.arena.print("https://ch.nicovideo.jp/ch{s}/video", .{id});
    }
    return result;
}

fn htmlTagEnd(text: []const u8) ?usize {
    var quote: u8 = 0;
    for (text, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '"', '\'' => quote = c,
            '>' => return i,
            else => {},
        }
    }
    return null;
}

// Markup is never sent to a renderer capable of executing it. Preserve the
// visible text and line breaks; the caller can format links from the source.
pub fn plainDescription(arena: Allocator, source: []const u8) ![]const u8 {
    if (std.mem.findAny(u8, source, "<&") == null) return common.trimSpace(source);
    var out: Bytes = .empty;
    var rest = source;
    while (rest.len != 0) {
        const i = std.mem.findAny(u8, rest, "<&") orelse rest.len;
        try out.appendSlice(arena, rest[0..i]);
        rest = rest[i..];
        if (rest.len == 0) break;
        if (rest[0] == '&') {
            // HTML character references left after the enclosing XML decode.
            if (std.mem.findScalar(u8, rest[0..@min(36, rest.len)], ';')) |end| {
                const name = rest[1..end];
                const cp: ?u21 = if (equal(name, "nbsp"))
                    0xa0
                else if (equal(name, "copy") or equal(name, "COPY"))
                    0xa9
                else
                    entity(name);
                if (cp) |c| {
                    try putCodepoint(arena, &out, c);
                    rest = rest[end + 1 ..];
                    continue;
                }
            }
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.find(u8, rest[4..], "-->") orelse break;
            rest = rest[4 + end + 3 ..];
            continue;
        } else if (rest.len > 1) {
            const closing = rest[1] == '/';
            const start: usize = if (closing) 2 else 1;
            if (start < rest.len and std.ascii.isAlphabetic(rest[start])) {
                var end = start;
                while (end < rest.len and !xmlSpace(rest[end]) and rest[end] != '/' and rest[end] != '>') end += 1;
                const tag = rest[start..end];
                const finish = htmlTagEnd(rest[end..]) orelse break;
                rest = rest[end + finish + 1 ..];
                if (!closing) {
                    if (std.ascii.eqlIgnoreCase(tag, "br") or std.ascii.eqlIgnoreCase(tag, "p") or std.ascii.eqlIgnoreCase(tag, "div")) {
                        try out.append(arena, '\n');
                    } else if (std.ascii.eqlIgnoreCase(tag, "script") or std.ascii.eqlIgnoreCase(tag, "style")) {
                        const close = if (std.ascii.eqlIgnoreCase(tag, "script")) "</script" else "</style";
                        while (std.ascii.findIgnoreCase(rest, close)) |pos| {
                            rest = rest[pos + close.len ..];
                            if (rest.len != 0 and (rest[0] == '>' or rest[0] == '/' or xmlSpace(rest[0]))) {
                                const close_end = htmlTagEnd(rest) orelse rest.len;
                                rest = rest[@min(close_end + 1, rest.len)..];
                                break;
                            }
                        } else rest = "";
                    }
                }
                continue;
            }
        }
        try out.append(arena, rest[0]);
        rest = rest[1..];
    }
    return common.trimSpace(out.items);
}

pub fn parse(arena: Allocator, request_id: []const u8, body: []const u8) !Details {
    if (!common.validVideoId(request_id)) return error.InvalidVideoId;
    if (body.len > max_bytes) return error.ResponseTooLarge;
    const view = std.unicode.Utf8View.init(body) catch return error.InvalidResponse;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (!validXmlChar(cp)) return error.InvalidResponse;

    // XML end-of-line normalization occurs before attribute/text reference
    // decoding, so a literal CR and a character reference to CR stay distinct.
    var bytes = if (std.mem.startsWith(u8, body, "\xef\xbb\xbf")) body[3..] else body;
    if (std.mem.findScalar(u8, bytes, '\r') != null) {
        const normalized = try std.mem.replaceOwned(u8, arena, bytes, "\r\n", "\n");
        for (normalized) |*c| if (c.* == '\r') {
            c.* = '\n';
        };
        bytes = normalized;
    }
    var x: Xml = .{ .arena = arena, .rest = bytes };
    try x.declaration();
    try x.outside();
    const root = try x.header();
    if (!equal(root.name, "nicovideo_thumb_response")) return error.InvalidResponse;
    try x.contents(root, .root, 1);
    try x.outside();
    if (x.rest.len != 0) return error.InvalidResponse;
    if (equal(root.status, "fail")) {
        const code = x.service_code;
        if (equal(code, "DELETED") or equal(code, "VIDEO_NOT_FOUND")) return error.NotFound;
        if (equal(code, "COMMUNITY") or equal(code, "FORBIDDEN") or equal(code, "NOT_PERMITTED")) return error.AccessDenied;
        return error.VideoUnavailable;
    }
    if (!equal(root.status, "ok") or !x.thumb_seen) return error.InvalidResponse;
    const title = x.field(.title);
    if (std.mem.trim(u8, title, spaces).len == 0) return error.InvalidResponse;
    const received_id = x.field(.video_id);
    var id = request_id;
    if (received_id.len != 0) {
        if (received_id.len > 22) return error.InvalidResponse;
        const lower = try std.ascii.allocLowerString(arena, received_id);
        if (!common.validVideoId(lower)) return error.InvalidResponse;
        // A decimal watch ID can be a service-issued alias for a prefixed ID.
        if ((!std.ascii.isDigit(request_id[0]) or std.ascii.isDigit(lower[0])) and !std.ascii.eqlIgnoreCase(request_id, lower))
            return error.VideoMismatch;
        id = lower;
    } else id = try arena.dupe(u8, request_id);
    const markup = x.field(.description);
    return .{
        .id = id,
        .title = title,
        .description = try plainDescription(arena, markup),
        .description_markup = markup,
        .duration_seconds = duration(x.field(.length)),
        .posted_at = timestamp(x.field(.first_retrieve)),
        .views = unsigned(u64, x.field(.view_counter)),
        .comments = unsigned(u64, x.field(.comment_num)),
        .mylists = unsigned(u64, x.field(.mylist_counter)),
        .thumbnail_url = try common.thumbnailUrl(arena, x.field(.thumbnail_url)),
        .publisher = try getPublisher(&x),
        .tags = if (x.tags_known) x.tags.items else null,
    };
}

const fixture =
    \\<?xml version='1.0' encoding='UTF-8' standalone='yes'?>
    \\<!-- leading comment --><?fixture consumed?>
    \\<nicovideo_thumb_response status="&#111;k">
    \\ <thumb>
    \\  <video_id>sm450</video_id>
    \\  <title>波 &amp; <!-- join -->光 &#x2728;</title>
    \\  <description><![CDATA[一行目<br data-label=">"><script>hidden();</script>二行目 &amp; 三]]></description>
    \\  <length>13:04</length><first_retrieve>2024-02-29T18:05:42.03+09:00</first_retrieve>
    \\  <view_counter>0</view_counter><comment_num>21</comment_num><mylist_counter>3</mylist_counter>
    \\  <thumbnail_url>https://nicovideo.cdn.nimg.jp/thumbnails/450/7</thumbnail_url>
    \\  <ch_id>ch85</ch_id><ch_name>架空チャンネル</ch_name>
    \\  <tags domain='tw'><tag>台灣</tag></tags>
    \\  <tags domain='jp'><tag> 演奏 + 音 </tag><tag> 演奏 + 音 </tag><tag>&lt;曲&gt;</tag></tags>
    \\  <unknown><title>ignored</title><tags><tag>ignored</tag></tags></unknown>
    \\ </thumb>
    \\</nicovideo_thumb_response>
;

test "unsigned public endpoint to complete, detached video details" {
    const Fake = struct {
        calls: usize = 0,

        pub fn get(self: *@This(), allocator: Allocator, url: []const u8, signed: bool) ![]const u8 {
            _ = allocator;
            self.calls += 1;
            try std.testing.expect(!signed);
            try std.testing.expectEqualStrings("https://ext.nicovideo.jp/api/getthumbinfo/sm450", url);
            return fixture;
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var client: Fake = .{};
    const details = try load(storage.allocator(), &client, "sm450");
    try std.testing.expectEqual(@as(usize, 1), client.calls);
    try std.testing.expectEqualStrings("sm450", details.id);
    try std.testing.expectEqualStrings("波 & 光 ✨", details.title);
    try std.testing.expectEqualStrings("一行目\n二行目 & 三", details.description);
    try std.testing.expectEqual(@as(?u32, 784), details.duration_seconds);
    try std.testing.expectEqualStrings("2024-02-29T18:05:42.03+09:00", details.posted_at.?);
    try std.testing.expectEqual(@as(?u64, 0), details.views);
    try std.testing.expectEqual(@as(?u64, 21), details.comments);
    try std.testing.expectEqual(@as(?u64, 3), details.mylists);
    try std.testing.expectEqualStrings("https://nicovideo.cdn.nimg.jp/thumbnails/450/7", details.thumbnail_url.?);
    try std.testing.expectEqual(Publisher.Kind.channel, details.publisher.?.kind);
    try std.testing.expectEqualStrings("https://ch.nicovideo.jp/ch85/video", details.publisher.?.videos_url.?);
    try std.testing.expectEqualStrings("架空チャンネル", details.publisher.?.name);
    try std.testing.expectEqual(@as(usize, 2), details.tags.?.len);
    try std.testing.expectEqualStrings(" 演奏 + 音 ", details.tags.?[0]);
    try std.testing.expectEqualStrings("<曲>", details.tags.?[1]);
    try std.testing.expectError(error.InvalidVideoId, load(storage.allocator(), &client, "../test"));
    try std.testing.expectEqual(@as(usize, 1), client.calls);
}

const head = "<nicovideo_thumb_response status='ok'><thumb>";
const tail = "</thumb></nicovideo_thumb_response>";

test "unknown, empty and malformed optional fields; valid user and numeric alias" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const source = try a.dupe(u8, head ++ "<title>借りない</title><video_id>so123</video_id><tags domain='jp'/>" ++
        "<length>1:61</length><first_retrieve>2023-02-29T01:02:03Z</first_retrieve><view_counter>-1</view_counter>" ++
        "<thumbnail_url>https://invalid.test/x</thumbnail_url><user_id>42</user_id><user_nickname> 架空投稿者 </user_nickname>" ++ tail);
    const details = try parse(a, "987", source);
    @memset(source[0..source.len], 'x');
    try std.testing.expectEqualStrings("借りない", details.title);
    try std.testing.expectEqualStrings("so123", details.id);
    try std.testing.expectEqual(@as(usize, 0), details.tags.?.len);
    try std.testing.expect(details.duration_seconds == null and details.posted_at == null and details.comments == null and details.views == null);
    try std.testing.expect(details.thumbnail_url == null);
    try std.testing.expectEqualStrings("架空投稿者", details.publisher.?.name);
    try std.testing.expectEqualStrings("https://www.nicovideo.jp/user/42/mylist", details.publisher.?.mylists_url.?);
    try std.testing.expectEqualStrings("https://www.nicovideo.jp/user/42/series", details.publisher.?.series_url.?);
    const sparse = try parse(a, "sm20", head ++ "<title>x</title><tags domain='en'><tag>outside</tag></tags><tags><tag>　</tag></tags>" ++ tail);
    try std.testing.expect(sparse.tags == null and sparse.publisher == null);
    try std.testing.expectEqualStrings("sm20", sparse.id);
}

test "service statuses, identity mismatch and invalid metadata" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fail_head = "<nicovideo_thumb_response status='fail'><error><code>";
    const fail_tail = "</code></error></nicovideo_thumb_response>";
    try std.testing.expectError(error.NotFound, parse(a, "sm77", fail_head ++ "DELETED" ++ fail_tail));
    try std.testing.expectError(error.AccessDenied, parse(a, "sm77", fail_head ++ "COMMUNITY" ++ fail_tail));
    try std.testing.expectError(error.VideoUnavailable, parse(a, "sm77", fail_head ++ "OTHER" ++ fail_tail));
    try std.testing.expectError(error.VideoMismatch, parse(a, "sm77", head ++ "<title>x</title><video_id>nm99</video_id>" ++ tail));
    try std.testing.expectError(error.InvalidResponse, parse(a, "sm77", head ++ "<title>x</title><video_id>user/123</video_id>" ++ tail));
}

test "malformed XML, unknown entities, DTDs and hostile limits" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_][]const u8{
        head ++ "<title>x</title>" ++ tail ++ "<second/>",
        "<!DOCTYPE x SYSTEM 'https://invalid.test/resource'>" ++ head ++ "<title>x</title>" ++ tail,
        head ++ "<title>&#xD800;</title>" ++ tail,
        head ++ "<title>&&#49;</title>" ++ tail,
        head ++ "<unknown bad='&unbound;'/>" ++ tail,
        head ++ "<title a='x' a='x'>y</title>" ++ tail,
        head ++ "<title>x</bad>" ++ tail,
        head ++ "<title>x</title><title>y</title>" ++ tail,
        head ++ "<title><![CDATA[bad</title>" ++ tail,
        head ++ "<title>x]]>y</title>" ++ tail,
        head ++ "<title>\xff</title>" ++ tail,
        head ++ "<title>\x00</title>" ++ tail,
        head ++ "<title>x</title><!-- bad--comment -->" ++ tail,
        head ++ "<title>x</title><?xml version='1.0'?>" ++ tail,
        head ++ "<unclosed" ++ tail,
        head ++ "<extra status='x'domain='y'/><title>x</title>" ++ tail,
        "<r status='ok'><thumb><title>x</title></thumb></r>",
        head ++ "<unknown><title>spoof</title></unknown>" ++ tail,
    }) |bad| try std.testing.expectError(error.InvalidResponse, parse(a, "sm20", bad));
    try std.testing.expectError(error.UnsupportedEncoding, parse(a, "sm20", "<?xml version='1.0' encoding='UTF-16'?>" ++ head ++ "<title>x</title>" ++ tail));
    var deep: Bytes = .empty;
    try deep.appendSlice(a, head);
    for (0..max_depth) |_| try deep.appendSlice(a, "<node>");
    try std.testing.expectError(error.ResponseTooLarge, parse(a, "sm20", deep.items));
    const long = try a.alloc(u8, max_bytes + 1);
    try std.testing.expectError(error.ResponseTooLarge, parse(a, "sm20", long));
}

test "line endings, supplementary characters, entity boundaries and CDATA" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const info = try parse(storage.allocator(), "sm10", "\xef\xbb\xbf" ++ head ++
        "<title>d\r\ne\rf&#13;g</title><description>&lt;p&gt;曲 &#x1F3B5; &amp;amp; &lt;/p&gt;" ++
        "<![CDATA[<style>discard</style><b>続き</b>]]></description><tags domain='j&#112;'><tag>歌</tag></tags>" ++ tail);
    try std.testing.expectEqualStrings("d\ne\nf\rg", info.title);
    try std.testing.expectEqualStrings("曲 🎵 & 続き", info.description);
    try std.testing.expectEqualStrings("歌", info.tags.?[0]);
}

test "details trim Japanese whitespace around publisher names and visible descriptions" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try std.testing.expectEqualStrings("春　の曲", try plainDescription(a, "　春　の曲\u{a0}"));
    try std.testing.expectEqualStrings("© / ©", try plainDescription(a, " &copy; / &COPY; "));
    const user = try parse(a, "sm21", head ++ "<title>曲</title><description>　&lt;b&gt;春　の曲&lt;/b&gt;&amp;nbsp;</description><user_id>7</user_id><user_nickname>　演奏者　</user_nickname>" ++ tail);
    try std.testing.expectEqualStrings("春　の曲", user.description);
    try std.testing.expectEqualStrings("演奏者", user.publisher.?.name);
    const channel = try parse(a, "sm21", head ++ "<title>曲</title><ch_id>8</ch_id><ch_name>　音楽部　</ch_name>" ++ tail);
    try std.testing.expectEqualStrings("音楽部", channel.publisher.?.name);
}
