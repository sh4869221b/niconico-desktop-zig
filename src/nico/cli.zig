//! Standalone entry point for exercising the same service client as the UI.
//! zig run src/nico/cli.zig -- search "音楽" --sort views
const std = @import("std");
const nico = @import("root.zig");

const help =
    \\nico search <語句> [--sort <順位>] [--asc] [--page <番号>]
    \\nico tag <完全一致タグ> [--sort <順位>] [--asc] [--page <番号>]
    \\  順位は popular, recommended, posted, views, last_comment, likes, comments, mylists, duration
    \\nico list <user_videos|user_mylists|mylist|user_series|series> <ID> [--page <番号>]
    \\nico details <動画ID>
    \\nico comments <動画ID>
    \\nico stream <動画ID> [auto|economy|high]
    \\nico login  （アプリ内ログインは未対応）
    \\
;

fn writeJson(writer: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}

fn pageNumber(text: []const u8) !u16 {
    const p = std.fmt.parseInt(u16, text, 10) catch return error.InvalidArguments;
    return if (p != 0 and p <= nico.catalog.max_page) p else error.InvalidArguments;
}

fn searchArgs(args: []const []const u8) !nico.catalog.Search {
    var query: nico.catalog.Search = .{ .term = args[1], .mode = if (std.mem.eql(u8, args[0], "tag")) .tag else .keyword };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--asc")) {
            query.ascending = true;
        } else if (std.mem.eql(u8, args[i], "--sort") and i + 1 < args.len) {
            i += 1;
            query.sort = std.meta.stringToEnum(nico.catalog.Sort, args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, args[i], "--page") and i + 1 < args.len) {
            i += 1;
            query.page = try pageNumber(args[i]);
        } else return error.InvalidArguments;
    }
    if (query.ascending and !query.sort.directional()) return error.InvalidArguments;
    return query;
}

/// Emit public metadata and playlist counts. Keep transient access grants,
/// signed URLs and comment author identifiers within the playback client.
pub fn run(arena: std.mem.Allocator, io: std.Io, client: nico.Client, args: []const []const u8, out: *std.Io.Writer) !void {
    if (args.len == 0) return out.writeAll(help);
    if (std.mem.eql(u8, args[0], "--help")) {
        if (args.len != 1) return error.InvalidArguments;
        return out.writeAll(help);
    }
    const op = args[0];
    if (std.mem.eql(u8, op, "login")) {
        if (args.len != 1) return error.InvalidArguments;
        return error.LoginUnsupported;
    }
    if (args.len < 2) return error.InvalidArguments;
    if (std.mem.eql(u8, op, "search") or std.mem.eql(u8, op, "tag")) {
        const page = try nico.catalog.search(arena, client, try searchArgs(args));
        return renderPage(out, page);
    }
    if (std.mem.eql(u8, op, "list")) {
        if (args.len != 3 and args.len != 5) return error.InvalidArguments;
        const kind = std.meta.stringToEnum(nico.catalog.ListingKind, args[1]) orelse return error.InvalidArguments;
        if (kind == .own_mylists or kind == .own_mylist) return error.SignInRequired;
        var q: nico.catalog.Listing = .{ .kind = kind, .id = args[2] };
        if (args.len == 5) {
            if (!std.mem.eql(u8, args[3], "--page")) return error.InvalidArguments;
            q.page = try pageNumber(args[4]);
        }
        return renderPage(out, try nico.catalog.list(arena, client, q));
    }
    if (std.mem.eql(u8, op, "details") and args.len == 2) {
        const d = try nico.details.load(arena, client, args[1]);
        return writeJson(out, .{ .id = d.id, .title = d.title, .description = d.description, .duration_seconds = d.duration_seconds, .posted_at = d.posted_at, .views = d.views, .comments = d.comments, .mylists = d.mylists, .publisher = d.publisher, .tags = d.tags });
    }
    const now = std.math.cast(u64, std.Io.Clock.real.now(io).toMilliseconds()) orelse return error.InvalidClock;
    if (std.mem.eql(u8, op, "comments") and args.len == 2) {
        const watch = try nico.playback.watch(arena, client, args[1], now);
        for (try nico.playback.comments(arena, client, watch)) |row| {
            try writeJson(out, .{ .position_ms = row.position_ms, .body = row.body, .commands = row.commands });
        }
        return;
    }
    if (std.mem.eql(u8, op, "stream") and (args.len == 2 or args.len == 3)) {
        const quality = if (args.len == 3) std.meta.stringToEnum(nico.playback.Quality, args[2]) orelse return error.InvalidArguments else .auto;
        const s = try nico.session.open(arena, client, args[1], now, .{ .quality = quality });
        return writeJson(out, .{ .id = s.watch.id, .title = s.watch.title, .quality = quality, .duration_ns = s.video.durationNs(), .video_segments = s.video.media.segments.len, .audio_segments = if (s.audio) |a| a.media.segments.len else null, .codecs = if (s.variant) |v| v.codecs else null });
    }
    return error.InvalidArguments;
}

fn renderPage(out: *std.Io.Writer, page: nico.catalog.Page) !void {
    try writeJson(out, .{ .title = page.title, .page = page.page, .source = page.source, .total = page.total, .more = page.more });
    for (page.items) |row| {
        try writeJson(out, .{ .id = row.id, .kind = row.kind, .title = row.title, .url = row.url, .tags = row.tags, .duration_seconds = row.duration_seconds, .views = row.views, .comments = row.comments, .masked = row.masked });
    }
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    return execute(init, args[1..]);
}

/// Execute arguments following the product's "nico" subcommand.
pub fn execute(init: std.process.Init, args: []const []const u8) !u8 {
    const arena = init.arena.allocator();
    var transport: std.http.Client = .{ .io = init.io, .allocator = init.gpa };
    defer transport.deinit();
    if (args.len != 0 and !std.mem.eql(u8, args[0], "--help") and !std.mem.eql(u8, args[0], "login")) {
        try transport.initDefaultProxies(arena, init.environ_map);
    }
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    run(arena, init.io, nico.Client.init(&transport), args, &out.interface) catch |err| {
        var error_buf: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &error_buf);
        if (err == error.LoginUnsupported) {
            try stderr.interface.writeAll("アプリ内ログインは未対応です。\n");
        } else {
            try stderr.interface.print("nico: {s}\n", .{@errorName(err)});
            if (err == error.InvalidArguments) try stderr.interface.writeAll(help);
        }
        try stderr.interface.flush();
        return if (err == error.InvalidArguments) 2 else 1;
    };
    try out.interface.flush();
    return 0;
}

test "CLI search arguments keep exact Japanese tags, ordering and page" {
    const query = try searchArgs(&.{ "tag", "音楽と映像", "--asc", "--page", "3", "--sort", "views" });
    try std.testing.expectEqual(.tag, query.mode);
    try std.testing.expectEqualStrings("音楽と映像", query.term);
    try std.testing.expect(query.ascending);
    try std.testing.expectEqual(.views, query.sort);
    try std.testing.expectEqual(3, query.page);
    try std.testing.expectError(error.InvalidArguments, searchArgs(&.{ "search", "x", "--page", "0" }));
    try std.testing.expectError(error.InvalidArguments, searchArgs(&.{ "tag", "x", "--asc" }));
}

test "CLI renders public output without watch grants, media URLs, or comment authors" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var fixture: @import("integration_test.zig").Fixture = .{};
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try run(memory.allocator(), std.testing.io, fixture.client(), &.{ "tag", "猫", "--sort", "views" }, &writer);
    try run(memory.allocator(), std.testing.io, fixture.client(), &.{ "comments", "sm101" }, &writer);
    try run(memory.allocator(), std.testing.io, fixture.client(), &.{ "stream", "sm101" }, &writer);
    const output = writer.buffered();
    for ([_][]const u8{ "自作動画", "手作り", "\"video_segments\":1" }) |public_field|
        try std.testing.expect(std.mem.indexOf(u8, output, public_field) != null);
    for ([_][]const u8{ "domand.nicovideo.jp", "media-example", "delivery-example", "thread-example", "local-track", "example-author" }) |internal_field|
        try std.testing.expect(std.mem.indexOf(u8, output, internal_field) == null);
    try std.testing.expectEqual(8, fixture.requests);
}

test "unsupported login never initiates a request" {
    var fixture: @import("integration_test.zig").Fixture = .{};
    var writer: std.Io.Writer = .fixed(&.{});
    try std.testing.expectError(error.LoginUnsupported, run(std.testing.allocator, std.testing.io, fixture.client(), &.{"login"}, &writer));
    try std.testing.expectEqual(0, fixture.requests);
}
