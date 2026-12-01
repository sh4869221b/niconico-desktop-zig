const std = @import("std");

pub const Json = std.json.Value;
pub const ByteRange = struct { offset: u64, length: u64 };

pub fn digits(s: []const u8, max_len: usize) bool {
    if (s.len == 0 or s.len > max_len) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', 9...13, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn trimSpace(value: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(value) catch return "";
    var it = view.iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        if (isSpace(std.unicode.utf8Decode(bytes) catch unreachable)) continue;
        if (start == null) start = it.i - bytes.len;
        end = it.i;
    }
    return value[start orelse 0 .. end];
}

pub fn validVideoId(id: []const u8) bool {
    for ([_][]const u8{ "sm", "nm", "so" }) |prefix| {
        if (std.mem.cutPrefix(u8, id, prefix)) |number| return digits(number, 20);
    }
    return digits(id, 20);
}

pub fn encode(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const escaped: std.Uri.Component = .{ .raw = value };
    return arena.print("{f}", .{std.fmt.alt(escaped, .formatEscaped)});
}

/// The guest comment service can supply up to 15,000 displayed comments with
/// nested metadata. Catalog pages have a smaller limit for their response shape.
pub fn json(arena: std.mem.Allocator, bytes: []const u8) !Json {
    return jsonWithStructureLimit(arena, bytes, 1024 * 1024);
}

/// Bound the number of containers and field/element separators before std.json
/// allocates its value tree. Punctuation in string data has no structural cost.
pub fn jsonWithStructureLimit(arena: std.mem.Allocator, bytes: []const u8, structural_limit: usize) !Json {
    if (bytes.len > 8 * 1024 * 1024) return error.ResponseTooLarge;
    var structural_tokens: usize = 0;
    var nesting: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |c| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                quoted = false;
            }
            continue;
        }
        switch (c) {
            '"' => quoted = true,
            '{', '[' => {
                structural_tokens += 1;
                nesting += 1;
                if (nesting > 64) return error.InvalidResponse;
            },
            '}', ']' => {
                if (nesting == 0) return error.InvalidResponse;
                nesting -= 1;
            },
            ':', ',' => structural_tokens += 1,
            else => {},
        }
        if (structural_tokens > structural_limit) return error.ResponseTooLarge;
    }
    return std.json.parseFromSliceLeaky(Json, arena, bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
}

pub fn field(obj: Json, key: []const u8) Json {
    return if (obj == .object) obj.object.get(key) orelse .null else .null;
}

pub fn string(value: Json) []const u8 {
    return if (value == .string) value.string else "";
}

pub fn flag(value: Json) ?bool {
    return if (value == .bool) value.bool else null;
}

pub fn natural(value: Json) ?u64 {
    return switch (value) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| if (digits(s, 20)) std.fmt.parseInt(u64, s, 10) catch null else null,
        else => null,
    };
}

pub fn idString(arena: std.mem.Allocator, value: Json) ![]const u8 {
    if (value == .string) return value.string;
    if (natural(value)) |n| return arena.print("{d}", .{n});
    return "";
}

pub fn list(value: Json) ?[]const Json {
    return if (value == .array) value.array.items else null;
}

pub fn status(code: u16) !void {
    switch (code) {
        200...299 => {},
        300...399 => return error.Redirected,
        401 => return error.SignInRequired,
        402, 403, 451 => return error.AccessDenied,
        404, 410 => return error.NotFound,
        408, 504 => return error.TimedOut,
        429 => return error.RateLimited,
        400, 405...407, 409, 411...428, 430...450, 452...499 => return error.RequestRejected,
        500...503, 505...599 => return error.ServiceFailure,
        else => return error.InvalidResponse,
    }
}

pub fn envelope(value: Json) !Json {
    const code = natural(field(field(value, "meta"), "status")) orelse return error.InvalidResponse;
    try status(std.math.cast(u16, code) orelse return error.InvalidResponse);
    const data = field(value, "data");
    if (data == .null) return error.InvalidResponse;
    return data;
}

pub fn component(c: std.Uri.Component) []const u8 {
    return switch (c) {
        inline else => |s| s,
    };
}

/// For network endpoints only. Keep authority and path checks byte-exact.
pub fn checkedUri(raw: []const u8) !std.Uri {
    if (raw.len == 0 or raw.len > 16 * 1024) return error.InvalidUrl;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidUrl;
        if (c == '%') {
            if (raw.len - i < 3 or !std.ascii.isHex(raw[i + 1]) or !std.ascii.isHex(raw[i + 2])) return error.InvalidUrl;
            i += 2;
        }
    }
    const uri = std.Uri.parse(raw) catch return error.InvalidUrl;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null or uri.port != null or
        uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidUrl;
    const path = component(uri.path);
    if (std.mem.startsWith(u8, path, "//")) return error.InvalidUrl;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        // Disallow encoded separators, control characters, and dot segments.
        var offset: usize = 0;
        var only_dots = true;
        var length: usize = 0;
        while (offset < segment.len) {
            var c = segment[offset];
            offset += 1;
            if (c == '%') {
                c = std.fmt.parseInt(u8, segment[offset..][0..2], 16) catch return error.InvalidUrl;
                offset += 2;
            }
            if (c == '/' or c == '\\' or std.ascii.isControl(c)) return error.InvalidUrl;
            only_dots = only_dots and c == '.';
            length += 1;
        }
        if (only_dots and (length == 1 or length == 2)) return error.InvalidUrl;
    }
    return uri;
}

pub fn deliveryUrl(url: []const u8, playlist: bool) bool {
    const uri = checkedUri(url) catch return false;
    const host = component(uri.host.?);
    const path = component(uri.path);
    if (path.len < 2 or path[0] != '/') return false;
    if (std.mem.eql(u8, host, "delivery.domand.nicovideo.jp")) return true;
    return !playlist and std.mem.eql(u8, host, "asset.domand.nicovideo.jp") and
        (std.mem.endsWith(u8, path, ".cmfa") or std.mem.endsWith(u8, path, ".cmfv"));
}

pub fn commentBase(url: []const u8) bool {
    const uri = checkedUri(url) catch return false;
    const path = component(uri.path);
    if (uri.query != null or (path.len != 0 and !std.mem.eql(u8, path, "/"))) return false;
    return commentHost(component(uri.host.?));
}

pub fn commentHost(host: []const u8) bool {
    for ([_][]const u8{ "public.nvcomment.nicovideo.jp", "nvcomment.nicovideo.jp", "nv-comment.nicovideo.jp" }) |s| {
        if (std.mem.eql(u8, host, s)) return true;
    }
    return false;
}

pub fn thumbnailUrl(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0 or raw.len > 2048) return null;
    const url = if (std.mem.cutPrefix(u8, raw, "http://")) |rest|
        try arena.print("https://{s}", .{rest})
    else
        raw;
    const uri = checkedUri(url) catch return null;
    const host = component(uri.host.?);
    const path = component(uri.path);
    const valid = (std.mem.eql(u8, host, "nicovideo.cdn.nimg.jp") and std.mem.startsWith(u8, path, "/thumbnails/")) or
        (std.mem.eql(u8, host, "img.cdn.nimg.jp") and std.mem.startsWith(u8, path, "/s/nicovideo/thumbnails/"));
    return if (valid) url else null;
}

test "network references reject userinfo, fragment and ambiguous paths" {
    const expect = std.testing.expect;
    try expect(deliveryUrl("https://delivery.domand.nicovideo.jp/watch?id=1", true));
    try expect(deliveryUrl("https://asset.domand.nicovideo.jp/seg.cmfa", false));
    try expect(!deliveryUrl("https://asset.domand.nicovideo.jp/seg.cmfa", true));
    try expect(!deliveryUrl("https://asset.domand.nicovideo.jp/no-key", false));
    for ([_][]const u8{ "https://x@delivery.domand.nicovideo.jp/v", "https://delivery.domand.nicovideo.jp:443/v", "https://delivery.domand.nicovideo.jp/v#x", "https://delivery.domand.nicovideo.jp/a%2fb", "https://delivery.domand.nicovideo.jp/%2E%2E/b", "https://delivery.domand.nicovideo.jp/a%00x", "https://delivery.domand.nicovideo.jp/a%f" }) |url| {
        try expect(!deliveryUrl(url, false));
    }
    try expect(commentBase("https://public.nvcomment.nicovideo.jp/"));
    try expect(!commentBase("https://nvcomment.nicovideo.jp/?test"));
}

test "strict JSON status, size and depth contract" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try std.testing.expectError(error.InvalidResponse, json(arena, "{\"a\":true,\"a\":null}"));
    var deep: [130]u8 = undefined;
    @memset(deep[0..65], '[');
    @memset(deep[65..], ']');
    try std.testing.expectError(error.InvalidResponse, json(arena, &deep));
    try std.testing.expectError(error.RateLimited, envelope(try json(arena, "{\"meta\":{\"status\":429}}")));
    try std.testing.expectEqualStrings("%E7%8C%AB%20%26%2B", try encode(arena, "猫 &+"));
    try std.testing.expectEqualStrings("18446744073709551615", try idString(arena, try json(arena, "18446744073709551615")));
}

test "structural limits are checked before allocations and exclude quoted punctuation" {
    const body =
        \\{"items":[0,1],"label":"[,\"{:} ]"}
    ;
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    // Two containers, two fields, one array separator, one object separator.
    const object = try jsonWithStructureLimit(storage.allocator(), body, 6);
    try std.testing.expectEqual(2, list(field(object, "items")).?.len);
    try std.testing.expectError(error.ResponseTooLarge, jsonWithStructureLimit(std.testing.failing_allocator, body, 5));
}
