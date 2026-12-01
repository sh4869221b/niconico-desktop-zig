//! The timeline owns its strings and measures each cue once per layout.
//! Seeking only changes the range of visible cues. No wall clock is involved.
const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const Position = enum { scroll, top, bottom };
pub const Font = enum { small, medium, big };

pub const Style = struct {
    position: Position = .scroll,
    font: Font = .medium,
    rgb: u24 = 0xffffff,

    pub fn parse(commands: []const []const u8) Style {
        var s: Style = .{};
        var position: ?Position = null;
        var font: ?Font = null;
        var color: ?u24 = null;
        for (commands) |raw| {
            const c = std.mem.trim(u8, raw, " \r\n\t");
            if (position == null) {
                for ([_][]const u8{ "naka", "ue", "shita" }, [_]Position{ .scroll, .top, .bottom }) |name, p| {
                    if (std.ascii.eqlIgnoreCase(c, name)) position = p;
                }
            }
            if (font == null) {
                for ([_]Font{ .small, .medium, .big }) |f| if (std.ascii.eqlIgnoreCase(c, @tagName(f))) {
                    font = f;
                    break;
                };
            }
            if (color == null) color = parseColor(c);
        }
        s.position = position orelse s.position;
        s.font = font orelse s.font;
        s.rgb = color orelse s.rgb;
        return s;
    }
};

const colors = .{
    .{ "white", 0xffffff },          .{ "red", 0xff0000 },         .{ "pink", 0xff8080 },      .{ "orange", 0xffcc00 },
    .{ "yellow", 0xffff00 },         .{ "green", 0x00ff00 },       .{ "cyan", 0x00ffff },      .{ "blue", 0x0000ff },
    .{ "purple", 0xc000ff },         .{ "black", 0x000000 },       .{ "white2", 0xcccc99 },    .{ "niconicowhite", 0xcccc99 },
    .{ "red2", 0xcc0033 },           .{ "truered", 0xcc0033 },     .{ "pink2", 0xff33cc },     .{ "orange2", 0xff6600 },
    .{ "passionorange", 0xff6600 },  .{ "yellow2", 0x999900 },     .{ "madyellow", 0x999900 }, .{ "green2", 0x00cc66 },
    .{ "elementalgreen", 0x00cc66 }, .{ "cyan2", 0x00cccc },       .{ "blue2", 0x3399ff },     .{ "marineblue", 0x3399ff },
    .{ "purple2", 0x6633cc },        .{ "nobleviolet", 0x6633cc }, .{ "black2", 0x666666 },
};

fn parseColor(c: []const u8) ?u24 {
    if (c.len == 7 and c[0] == '#') {
        for (c[1..]) |v| if (!std.ascii.isHex(v)) return null;
        return std.fmt.parseInt(u24, c[1..], 16) catch null;
    }
    inline for (colors) |item| if (std.ascii.eqlIgnoreCase(c, item[0])) return item[1];
    return null;
}

pub fn fontPixels(font: Font, picture_height: i32) i32 {
    const em: i64 = switch (font) {
        .small => 15,
        .medium => 26,
        .big => 38,
    };
    return @intCast(std.math.clamp(@divTrunc(em * picture_height + 180, 360), 1, 4096));
}

pub const Row = struct {
    text: []const u16,
    time: u64,
    style: Style,
    author: model.Author,
    ordinal: usize,

    fn earlier(_: void, a: Row, b: Row) bool {
        return a.time < b.time or (a.time == b.time and a.ordinal < b.ordinal);
    }

    fn sameContent(a: Row, b: Row) bool {
        return a.time == b.time and std.mem.eql(u16, a.text, b.text) and std.mem.eql(u8, a.author.id, b.author.id) and
            std.mem.eql(u8, a.author.video, b.author.video);
    }

    fn sameCue(a: Row, b: Row) bool {
        return a.sameContent(b) and std.meta.eql(a.style, b.style);
    }
};

pub const Track = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const Row,

    pub fn init(gpa: Allocator, comments: []const model.Comment, blocked: []const model.Author) !Track {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var rows = try std.ArrayList(Row).initCapacity(a, comments.len);
        for (comments, 0..) |c, i| {
            for (blocked) |author| {
                if (c.author.eql(author)) break;
            } else {
                const source = std.mem.trim(u8, c.text, " \t\r\n");
                if (source.len == 0 or !std.unicode.utf8ValidateSlice(source)) continue;
                const units = try std.unicode.utf8ToUtf16LeAlloc(a, source);
                var n: usize = 0;
                for (units, 0..) |u, k| {
                    if (u == '\r' and k + 1 < units.len and units[k + 1] == '\n') continue;
                    if (u < ' ' and u != '\r' and u != '\n' and u != '\t') continue;
                    units[n] = if (u == '\r') '\n' else u;
                    n += 1;
                }
                if (n == 0) continue;
                rows.appendAssumeCapacity(.{
                    .text = units[0..n],
                    .time = c.position_ms,
                    .style = Style.parse(c.commands),
                    .ordinal = i,
                    .author = .{ .id = try a.dupe(u8, c.author.id), .video = try a.dupe(u8, c.author.video) },
                });
            }
        }
        std.mem.sortUnstable(Row, rows.items, {}, Row.earlier);
        return .{ .arena = arena, .rows = rows.items };
    }

    pub fn deinit(t: *Track) void {
        t.arena.deinit();
    }

    pub fn sameRows(t: Track, other: Track) bool {
        if (t.rows.len != other.rows.len) return false;
        for (t.rows, other.rows) |a, b| if (!a.sameCue(b)) return false;
        return true;
    }

    fn uniqueContent(t: Track, cue: Row) ?usize {
        var found: ?usize = null;
        for (t.rows, 0..) |row, i| {
            if (row.time > cue.time) break;
            if (cue.sameContent(row)) {
                if (found != null) return null;
                found = i;
            }
        }
        return found;
    }

    /// Map the same occurrence of a cue between two owned, time-sorted tracks.
    pub fn correspondingRow(t: Track, previous: Track, index: usize) ?usize {
        if (index >= previous.rows.len) return null;
        const cue = previous.rows[index];
        var occurrence: usize = 0;
        var i = index;
        while (i != 0) {
            i -= 1;
            const other = previous.rows[i];
            if (other.time != cue.time) break;
            if (cue.sameCue(other)) occurrence += 1;
        }
        for (t.rows, 0..) |row, j| {
            if (row.time > cue.time) break;
            if (cue.sameCue(row)) {
                if (occurrence == 0) return j;
                occurrence -= 1;
            }
        }
        // Styling can change without replacing a uniquely identifiable comment.
        return if (previous.uniqueContent(cue) != null) t.uniqueContent(cue) else null;
    }

    pub fn followedRow(t: Track, ms: u64) ?usize {
        var lo: usize = 0;
        var hi = t.rows.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (t.rows[mid].time <= ms) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const reached = t.rows[lo - 1].time;
        hi = lo;
        lo = 0;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (t.rows[mid].time < reached) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

pub const Extent = struct { w: i32, h: i32 };

pub const Cue = struct {
    row: usize,
    start: i64,
    end: i64,
    size: Extent,
    y: i32 = 0,
    position: Position,

    pub fn x(c: Cue, at: i64, width: i32) i32 {
        if (c.position != .scroll) return @divTrunc(width - c.size.w, 2);
        const elapsed = std.math.clamp(at -| c.start, 0, c.end - c.start);
        const travel = @as(i64, width) + c.size.w;
        return @intCast(@as(i64, width) - @divTrunc(travel * elapsed, c.end - c.start));
    }

    fn earlier(_: void, a: Cue, b: Cue) bool {
        return a.start < b.start or (a.start == b.start and a.row < b.row);
    }

    fn safeAfter(c: Cue, previous: Cue, width: i32) bool {
        if (previous.end <= c.start) return true;
        if (c.position != .scroll) return false;
        // Both edges move linearly. Separating the boxes at the two endpoints
        // also separates them throughout their shared lifetime.
        const end = @min(previous.end, c.end);
        for ([_]i64{ c.start, end }) |t| {
            if (@as(i64, c.x(t, width)) < @as(i64, previous.x(t, width)) + previous.size.w + 2) return false;
        }
        return true;
    }
};

pub const Layout = struct {
    cues: []Cue,

    pub fn init(a: Allocator, track: Track, field: Extent, context: anytype, comptime measure: anytype) !Layout {
        const count = if (field.w <= 0 or field.h <= 0) 0 else track.rows.len;
        const cues = try a.alloc(Cue, count);
        errdefer a.free(cues);
        if (count == 0) return .{ .cues = cues };
        for (track.rows, cues, 0..) |row, *c, i| {
            const scroll = row.style.position == .scroll;
            const origin: i64 = @intCast(@min(row.time, std.math.maxInt(i64) - 4000));
            const start = origin - @as(i64, if (scroll) 1000 else 0);
            const extent = measure(context, row.text, row.style.font);
            c.* = .{
                .row = i,
                .start = start,
                .end = start + @as(i64, if (scroll) 4000 else 3000),
                .size = .{ .w = @max(1, extent.w), .h = @max(1, extent.h) },
                .position = row.style.position,
            };
        }
        std.mem.sortUnstable(Cue, cues, {}, Cue.earlier);
        const step = @max(@divTrunc(field.h, 180), 2);
        const bands: usize = @intCast(@max(1, @divTrunc(field.h - 1, step) + 1));
        const slots = try a.alloc(?usize, bands * 2);
        defer a.free(slots);
        @memset(slots, null);
        var overflow = [_]usize{ 0, 0, 0 };
        for (cues, 0..) |*c, i| {
            // Fixed top/bottom messages share a plane. Scrolling messages move
            // through the independent scrolling plane, as on the video site.
            const layer = if (c.position == .scroll) slots[0..bands] else slots[bands..];
            const span: usize = @intCast(@min(@as(i64, @intCast(bands)), @divTrunc(@as(i64, c.size.h) + 1, step) + 1));
            var run: usize = 0;
            var first: ?usize = null;
            for (0..bands) |j| {
                const band = if (c.position == .bottom) bands - 1 - j else j;
                const clear = if (layer[band]) |previous| c.safeAfter(cues[previous], field.w) else true;
                run = if (clear) run + 1 else 0;
                if (run == span) {
                    first = if (c.position == .bottom) band else band + 1 - span;
                    break;
                }
            }
            const slot = first orelse blk: {
                const cursor = &overflow[@backingInt(c.position)];
                const offset = cursor.* % (bands - span + 1);
                cursor.* +%= span;
                break :blk if (c.position == .bottom) bands - span - offset else offset;
            };
            const y: i64 = if (c.position == .bottom)
                @as(i64, field.h) - c.size.h - @as(i64, @intCast(bands - slot - span)) * step
            else
                @as(i64, @intCast(slot)) * step;
            c.y = @intCast(std.math.clamp(y, 0, @max(0, field.h - c.size.h)));
            @memset(layer[slot..][0..span], i);
        }
        return .{ .cues = cues };
    }

    pub fn deinit(layout: *Layout, a: Allocator) void {
        a.free(layout.cues);
    }

    pub fn active(layout: Layout, ms: u64) Active {
        const at: i64 = @intCast(@min(ms, std.math.maxInt(i64)));
        var lo: usize = 0;
        var hi = layout.cues.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (layout.cues[mid].start <= at - 4000) lo = mid + 1 else hi = mid;
        }
        return .{ .rest = layout.cues[lo..], .at = at };
    }
};

pub const Active = struct {
    rest: []const Cue,
    at: i64,

    pub fn next(it: *Active) ?Cue {
        while (it.rest.len != 0) {
            const cue = it.rest[0];
            if (cue.start > it.at) return null;
            it.rest = it.rest[1..];
            if (it.at < cue.end) return cue;
        }
        return null;
    }
};

fn mono(_: void, text: []const u16, _: Font) Extent {
    return .{ .w = @as(i32, @intCast(text.len)) * 16, .h = 26 };
}

test "command precedence, aliases and malformed colors" {
    const s = Style.parse(&.{ " UE ", "shita", "small", "big", "MaRineBlue", "#ffffff" });
    try std.testing.expectEqual(Style{ .position = .top, .font = .small, .rgb = 0x3399ff }, s);
    try std.testing.expectEqual(@as(u24, 0x31a2de), Style.parse(&.{"#31A2DE"}).rgb);
    try std.testing.expectEqual(@as(u24, 0xffffff), Style.parse(&.{"#+0abcd"}).rgb);
}

test "comment rows are normalized, scoped, stable at equal timestamps and kept independently of the service" {
    const a = std.testing.allocator;
    var text = "keep\r\nline".*;
    var track = try Track.init(a, &.{
        .{ .position_ms = 1100, .text = "hidden", .author = .{ .id = "x", .video = "sm1" } },
        .{ .position_ms = 1100, .text = "separate", .author = .{ .id = "x", .video = "sm2" } },
        .{ .position_ms = 100, .text = &text },
        .{ .position_ms = 1100, .text = "日本語" },
    }, &.{.{ .id = "x", .video = "sm1" }});
    defer track.deinit();
    text[0] = 'z';
    try std.testing.expectEqual(@as(usize, 3), track.rows.len);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("keep\nline"), track.rows[0].text);
    try std.testing.expectEqual(@as(?usize, 1), track.followedRow(1100));
    try std.testing.expectEqual(@as(?usize, null), track.followedRow(99));
}

test "revised tracks preserve duplicate occurrence, author scope and uniquely restyled cues" {
    const a = std.testing.allocator;
    const cue: model.Comment = .{ .position_ms = 1000, .text = "same text", .author = .{ .id = "local", .video = "sm9" } };
    const anonymous: model.Comment = .{ .position_ms = 1000, .text = "same text" };
    const unique: model.Comment = .{ .position_ms = 1000, .text = "edited color", .commands = &.{"red"} };
    var restyled = unique;
    restyled.commands = &.{"green"};
    var other_video = cue;
    other_video.author.video = "sm10";

    var previous = try Track.init(a, &.{ cue, anonymous, cue, unique }, &.{});
    defer previous.deinit();
    var next = try Track.init(a, &.{ other_video, cue, restyled, anonymous, cue }, &.{});
    defer next.deinit();
    for ([_]usize{ 1, 3, 4, 2 }, 0..) |expected, before| {
        try std.testing.expectEqual(@as(?usize, expected), next.correspondingRow(previous, before));
    }

    var reduced = try Track.init(a, &.{cue}, &.{});
    defer reduced.deinit();
    try std.testing.expectEqual(@as(?usize, null), reduced.correspondingRow(previous, 2));
}

test "long scrolling cue cannot overtake, and seeks exactly recompute active positions" {
    const a = std.testing.allocator;
    var t = try Track.init(a, &.{
        .{ .position_ms = 1000, .text = "abcd" },
        .{ .position_ms = 1800, .text = "abcdefghijklmnopqrstuvwxyz" },
        .{ .position_ms = 2800, .text = "a" },
        .{ .position_ms = 19900, .text = "later", .commands = &.{"ue"} },
    }, &.{});
    defer t.deinit();
    var l = try Layout.init(a, t, .{ .w = 640, .h = 360 }, {}, mono);
    defer l.deinit(a);
    try std.testing.expect(l.cues[1].y >= l.cues[0].size.h);
    try std.testing.expectEqual(l.cues[0].y, l.cues[2].y);
    try std.testing.expectEqual(@as(i32, 640), l.cues[0].x(0, 640));
    try std.testing.expectEqual(@as(i32, -64), l.cues[0].x(4000, 640));
    var end = l.active(22900);
    try std.testing.expect(end.next() == null);
    var early = l.active(800);
    try std.testing.expectEqual(@as(usize, 0), early.next().?.row);
    try std.testing.expectEqual(@as(usize, 1), early.next().?.row);
    try std.testing.expect(early.next() == null);
}

test "multiline fixed rows anchor to opposite edges, stack and expire" {
    const a = std.testing.allocator;
    var t = try Track.init(a, &.{
        .{ .position_ms = 0, .text = "a\nb", .commands = &.{"ue"} },
        .{ .position_ms = 0, .text = "c", .commands = &.{"ue"} },
        .{ .position_ms = 0, .text = "d", .commands = &.{"shita"} },
        .{ .position_ms = 3000, .text = "e", .commands = &.{"ue"} },
    }, &.{});
    defer t.deinit();
    var l = try Layout.init(a, t, .{ .w = 200, .h = 150 }, {}, struct {
        fn box(_: void, s: []const u16, _: Font) Extent {
            return .{ .w = 10, .h = if (std.mem.indexOfScalar(u16, s, '\n') != null) 40 else 20 };
        }
    }.box);
    defer l.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), l.cues[0].y);
    try std.testing.expect(l.cues[1].y >= 40);
    try std.testing.expectEqual(@as(i32, 130), l.cues[2].y);
    var at = l.active(3000);
    try std.testing.expectEqual(@as(usize, 3), at.next().?.row);
    try std.testing.expect(at.next() == null);
}
