//! HLS playlists and resources for a single authorized Niconico playback.
//! Results belong to the caller's arena. The parser resolves each reference
//! against the playlist containing it, including child playlists and keys.
const std = @import("std");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const manifest_limit: usize = 2 * 1024 * 1024;
const max_url_len = 16 * 1024;
const max_url_bytes = 16 * 1024 * 1024;
const ns_per_s: u64 = 1_000_000_000;

pub const Resolution = struct { width: u32, height: u32 };
pub const Variant = struct {
    url: []const u8,
    bandwidth: u64,
    average_bandwidth: ?u64,
    resolution: ?Resolution,
    codecs: []const u8,
    frame_rate: ?f64,
    audio_group: ?[]const u8,
};

pub const Rendition = struct {
    kind: enum { audio, video, subtitles, captions },
    group: []const u8,
    name: []const u8,
    language: ?[]const u8,
    default: bool,
    autoselect: bool,
    /// A missing audio URI denotes audio multiplexed in the variant.
    url: ?[]const u8,
};

pub const Master = struct {
    variants: []const Variant,
    renditions: []const Rendition,

    /// Prefer the highest peak bitrate within the budget. If all exceed it,
    /// start with the lowest. The order in the playlist breaks ties.
    pub fn select(self: Master, max_bandwidth: ?u64) Variant {
        const budget = max_bandwidth orelse std.math.maxInt(u64);
        var best: ?Variant = null;
        var lowest = self.variants[0];
        for (self.variants) |v| {
            if (v.bandwidth < lowest.bandwidth) lowest = v;
            if (v.bandwidth <= budget and (best == null or v.bandwidth > best.?.bandwidth)) best = v;
        }
        return best orelse lowest;
    }

    pub fn audio(self: Master, selected: Variant, preferred_language: ?[]const u8) ?Rendition {
        const group = selected.audio_group orelse return null;
        var best: ?Rendition = null;
        var best_rank: u3 = 0;
        for (self.renditions) |r| {
            if (r.kind != .audio or !mem.eql(u8, r.group, group)) continue;
            const language_match = preferred_language != null and r.language != null and
                std.ascii.eqlIgnoreCase(preferred_language.?, r.language.?);
            const preference: u3 = if (r.default) 2 else if (r.autoselect) 1 else 0;
            const rank = if (language_match) preference + 3 else preference;
            if (best == null or rank > best_rank) {
                best = r;
                best_rank = rank;
            }
        }
        return best;
    }
};

pub const Key = struct {
    url: []const u8,
    /// Use the media sequence number as the segment IV when absent.
    iv: ?[16]u8,
};
pub const Resource = struct {
    url: []const u8,
    range: ?common.ByteRange = null,
    key: ?*const Key = null,
    sequence: u64 = 0,
};
pub const Segment = struct {
    resource: Resource,
    /// Shared until a new EXT-X-MAP tag changes the initialization section.
    init: ?*const Resource,
    duration_ns: u64,
    title: []const u8,
    discontinuity: bool,
    discontinuity_sequence: u64,
    gap: bool,
};
pub const Media = struct {
    segments: []const Segment,
    target_duration_s: u32,
    media_sequence: u64,
    discontinuity_sequence: u64,
    ended: bool,
};
pub const Playlist = union(enum) { master: Master, media: Media };

pub fn manifest(arena: Allocator, client: anytype, url: []const u8, cookie: []const u8) !Playlist {
    if (!common.deliveryUrl(url, true)) return error.InvalidDeliveryUrl;
    const bytes = try client.delivery(arena, url, cookie, null, manifest_limit);
    return parseOwned(arena, url, bytes);
}

/// Own a copy of the manifest even when the caller reuses its network buffer.
pub fn parse(arena: Allocator, url: []const u8, body: []const u8) !Playlist {
    if (body.len > manifest_limit) return error.ResponseTooLarge;
    return parseOwned(arena, url, try arena.dupe(u8, body));
}

const Resolver = struct {
    arena: Allocator,
    base: std.Uri,
    used_bytes: usize = 0,

    fn resolve(self: *Resolver, ref: []const u8, playlist: bool) ![]const u8 {
        if (ref.len == 0 or ref.len > max_url_len or mem.find(u8, ref, "{$") != null)
            return error.InvalidDeliveryUrl;
        for (ref) |c| if (c <= ' ' or c == 0x7f or c == '\\' or c == '#' or c == '"')
            return error.InvalidDeliveryUrl;
        // resolveInPlace tries a relative reference after an absolute URI
        // fails to parse. An explicit authority must parse as given.
        const first = ref[0 .. mem.findAny(u8, ref, "/?") orelse ref.len];
        if (mem.findScalar(u8, first, ':') != null) {
            if (!mem.startsWith(u8, ref, "https://")) return error.InvalidDeliveryUrl;
            const absolute = std.Uri.parse(ref) catch return error.InvalidDeliveryUrl;
            if (absolute.host == null) return error.InvalidDeliveryUrl;
        } else if (mem.startsWith(u8, ref, "//")) {
            const network_path = std.Uri.parseAfterScheme("", ref) catch return error.InvalidDeliveryUrl;
            if (network_path.host == null) return error.InvalidDeliveryUrl;
        }
        // resolveInPlace can use the remainder for base directory + reference.
        var storage: [3 * max_url_len + 1]u8 = undefined;
        @memcpy(storage[0..ref.len], ref);
        var workspace: []u8 = &storage;
        const uri = self.base.resolveInPlace(ref.len, &workspace) catch return error.InvalidDeliveryUrl;
        const target = try self.arena.print("{f}", .{uri});
        if (target.len > max_url_len or !common.deliveryUrl(target, playlist)) return error.InvalidDeliveryUrl;
        self.used_bytes += target.len;
        if (self.used_bytes > max_url_bytes) return error.ResponseTooLarge;
        return target;
    }
};

const Attributes = struct {
    const Pair = struct { key: []const u8, value: []const u8 };
    entries: [40]Pair = undefined,
    len: usize = 0,

    fn parse(text: []const u8) !Attributes {
        var attrs: Attributes = .{};
        var rest = text;
        while (rest.len != 0) {
            const name, const tail = mem.cutScalar(u8, rest, '=') orelse return error.InvalidPlaylist;
            if (name.len == 0 or tail.len == 0 or attrs.len == attrs.entries.len or attrs.get(name) != null)
                return error.InvalidPlaylist;
            for (name) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '-'))
                return error.InvalidPlaylist;
            var value: []const u8 = undefined;
            if (tail[0] == '"') {
                const end = mem.findScalarPos(u8, tail, 1, '"') orelse return error.InvalidPlaylist;
                value = tail[1..end];
                rest = tail[end + 1 ..];
                if (rest.len != 0 and rest[0] != ',') return error.InvalidPlaylist;
            } else {
                const end = mem.findScalar(u8, tail, ',') orelse tail.len;
                value = tail[0..end];
                if (value.len == 0 or mem.findAny(u8, value, "\" \t") != null) return error.InvalidPlaylist;
                rest = tail[end..];
            }
            attrs.entries[attrs.len] = .{ .key = name, .value = value };
            attrs.len += 1;
            if (rest.len == 1) return error.InvalidPlaylist;
            if (rest.len != 0) rest = rest[1..];
        }
        return attrs;
    }

    fn get(self: *const Attributes, key: []const u8) ?[]const u8 {
        for (self.entries[0..self.len]) |entry| if (mem.eql(u8, entry.key, key)) return entry.value;
        return null;
    }

    fn require(self: *const Attributes, key: []const u8) ![]const u8 {
        const v = self.get(key) orelse return error.InvalidPlaylist;
        if (v.len == 0) return error.InvalidPlaylist;
        return v;
    }

    fn yes(self: *const Attributes, key: []const u8) !bool {
        const v = self.get(key) orelse return false;
        if (mem.eql(u8, v, "YES")) return true;
        if (mem.eql(u8, v, "NO")) return false;
        return error.InvalidPlaylist;
    }
};

fn number(comptime T: type, text: []const u8) !T {
    if (text.len == 0) return error.InvalidPlaylist;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPlaylist;
    return std.fmt.parseInt(T, text, 10) catch error.InvalidPlaylist;
}

fn positive(comptime T: type, text: []const u8) !T {
    const n = try number(T, text);
    if (n == 0) return error.InvalidPlaylist;
    return n;
}

// Convert the decimal duration without a floating-point round trip. Keep
// nanosecond precision even when many short segments are added for a seek.
fn parseDuration(text: []const u8) !struct { ns: u64, rounded_seconds: u64 } {
    const dot = mem.findScalar(u8, text, '.') orelse text.len;
    const whole = try number(u64, text[0..dot]);
    var fractional: u64 = 0;
    if (dot < text.len) {
        const digits = text[dot + 1 ..];
        if (digits.len == 0) return error.InvalidPlaylist;
        for (digits, 0..) |c, i| {
            if (!std.ascii.isDigit(c)) return error.InvalidPlaylist;
            if (i < 9) fractional = fractional * 10 + (c - '0');
        }
        for (@min(digits.len, 9)..9) |_| fractional *= 10;
        if (digits.len > 9 and digits[9] >= '5') fractional += 1;
    }
    const ns = std.math.mul(u64, whole, ns_per_s) catch return error.InvalidPlaylist;
    const result = std.math.add(u64, ns, fractional) catch return error.InvalidPlaylist;
    if (result == 0) return error.InvalidPlaylist;
    // TARGETDURATION rounds the source seconds directly, before sub-nanosecond precision is lost.
    const round_up = dot < text.len and text[dot + 1] >= '5';
    return .{ .ns = result, .rounded_seconds = whole + @intFromBool(round_up) };
}

fn variant(attrs: *const Attributes) !Variant {
    const resolution: ?Resolution = if (attrs.get("RESOLUTION")) |value| blk: {
        const width, const height = mem.cutScalar(u8, value, 'x') orelse return error.InvalidPlaylist;
        break :blk .{ .width = try positive(u32, width), .height = try positive(u32, height) };
    } else null;
    const rate = if (attrs.get("FRAME-RATE")) |value| (try parseDuration(value)).ns else null;
    return .{
        .url = "",
        .bandwidth = try positive(u64, try attrs.require("BANDWIDTH")),
        .average_bandwidth = if (attrs.get("AVERAGE-BANDWIDTH")) |v| try positive(u64, v) else null,
        .resolution = resolution,
        .codecs = attrs.get("CODECS") orelse "",
        .frame_rate = if (rate) |n| @as(f64, @floatFromInt(n)) / 1e9 else null,
        .audio_group = attrs.get("AUDIO"),
    };
}

fn rendition(r: *Resolver, attrs: *const Attributes) !Rendition {
    const kind = std.StaticStringMap(@FieldType(Rendition, "kind")).initComptime(.{
        .{ "AUDIO", .audio }, .{ "VIDEO", .video }, .{ "SUBTITLES", .subtitles }, .{ "CLOSED-CAPTIONS", .captions },
    }).get(try attrs.require("TYPE")) orelse return error.InvalidPlaylist;
    const url = if (attrs.get("URI")) |value| try r.resolve(value, true) else null;
    if ((kind == .subtitles and url == null) or (kind == .captions and url != null)) return error.InvalidPlaylist;
    return .{
        .kind = kind,
        .url = url,
        .group = try attrs.require("GROUP-ID"),
        .name = try attrs.require("NAME"),
        .language = attrs.get("LANGUAGE"),
        .default = try attrs.yes("DEFAULT"),
        .autoselect = try attrs.yes("AUTOSELECT"),
    };
}

fn encryption(r: *Resolver, attrs: *const Attributes) !?*const Key {
    const method = try attrs.require("METHOD");
    if (mem.eql(u8, method, "NONE")) {
        if (attrs.len != 1) return error.InvalidPlaylist;
        return null;
    }
    if (!mem.eql(u8, method, "AES-128") or !mem.eql(u8, attrs.get("KEYFORMAT") orelse "identity", "identity"))
        return error.UnsupportedEncryption;
    if (attrs.get("KEYFORMATVERSIONS")) |versions| {
        var it = mem.splitScalar(u8, versions, '/');
        var supported = false;
        while (it.next()) |v| {
            if (try positive(u32, v) == 1) supported = true;
        }
        if (!supported) return error.UnsupportedEncryption;
    }
    const url = try r.resolve(try attrs.require("URI"), false);
    const iv: ?[16]u8 = if (attrs.get("IV")) |text| blk: {
        const digits = mem.cutPrefix(u8, text, "0x") orelse mem.cutPrefix(u8, text, "0X") orelse return error.InvalidPlaylist;
        if (digits.len == 0 or digits.len > 32) return error.InvalidPlaylist;
        for (digits) |c| if (!std.ascii.isHex(c)) return error.InvalidPlaylist;
        const n = std.fmt.parseInt(u128, digits, 16) catch return error.InvalidPlaylist;
        var bytes: [16]u8 = undefined;
        mem.writeInt(u128, &bytes, n, .big);
        break :blk bytes;
    } else null;
    const key = try r.arena.create(Key);
    key.* = .{ .url = url, .iv = iv };
    return key;
}

const RangeSpec = struct {
    length: u64,
    offset: ?u64,

    fn parse(value: []const u8) !RangeSpec {
        const at = mem.findScalar(u8, value, '@') orelse value.len;
        return .{
            .length = try positive(u64, value[0..at]),
            .offset = if (at < value.len) try number(u64, value[at + 1 ..]) else null,
        };
    }

    fn resolve(spec: RangeSpec, url: []const u8, previous: ?Resource) !common.ByteRange {
        const start = spec.offset orelse blk: {
            const prior = previous orelse return error.InvalidPlaylist;
            if (!mem.eql(u8, url, prior.url)) return error.InvalidPlaylist;
            const range = prior.range orelse return error.InvalidPlaylist;
            break :blk std.math.add(u64, range.offset, range.length) catch return error.InvalidPlaylist;
        };
        _ = std.math.add(u64, start, spec.length - 1) catch return error.InvalidPlaylist;
        return .{ .length = spec.length, .offset = start };
    }
};

const Tag = enum {
    stream,
    rendition,
    iframe,
    session_key,
    session_data,
    target,
    sequence,
    discontinuity_sequence,
    inf,
    byte_range,
    map,
    key,
    discontinuity,
    gap,
    end,
    playlist_type,
    version,
    header,
    unsupported,
    ignore,
};

const tags = std.StaticStringMap(Tag).initComptime(.{
    .{ "#EXTM3U", .header },
    .{ "#EXT-X-VERSION", .version },
    .{ "#EXT-X-STREAM-INF", .stream },
    .{ "#EXT-X-MEDIA", .rendition },
    .{ "#EXT-X-I-FRAME-STREAM-INF", .iframe },
    .{ "#EXT-X-SESSION-KEY", .session_key },
    .{ "#EXT-X-SESSION-DATA", .session_data },
    .{ "#EXT-X-TARGETDURATION", .target },
    .{ "#EXT-X-MEDIA-SEQUENCE", .sequence },
    .{ "#EXT-X-DISCONTINUITY-SEQUENCE", .discontinuity_sequence },
    .{ "#EXTINF", .inf },
    .{ "#EXT-X-BYTERANGE", .byte_range },
    .{ "#EXT-X-MAP", .map },
    .{ "#EXT-X-KEY", .key },
    .{ "#EXT-X-DISCONTINUITY", .discontinuity },
    .{ "#EXT-X-GAP", .gap },
    .{ "#EXT-X-ENDLIST", .end },
    .{ "#EXT-X-PLAYLIST-TYPE", .playlist_type },
    .{ "#EXT-X-I-FRAMES-ONLY", .unsupported },
    .{ "#EXT-X-DEFINE", .unsupported },
    .{ "#EXT-X-CONTENT-STEERING", .unsupported },
    .{ "#EXT-X-PART", .unsupported },
    .{ "#EXT-X-PRELOAD-HINT", .unsupported },
    .{ "#EXT-X-RENDITION-REPORT", .unsupported },
    .{ "#EXT-X-SKIP", .unsupported },
});

const MasterBuilder = struct {
    variants: std.ArrayList(Variant) = .empty,
    renditions: std.ArrayList(Rendition) = .empty,
    pending: ?Variant = null,

    fn apply(self: *MasterBuilder, r: *Resolver, tag: Tag, value: []const u8) !void {
        if (self.pending != null) return error.InvalidPlaylist;
        const attrs = try Attributes.parse(value);
        switch (tag) {
            .stream => self.pending = try variant(&attrs),
            .rendition => try self.renditions.append(r.arena, try rendition(r, &attrs)),
            .iframe => {
                // A trick-play rendition never takes the place of a full variant.
                _ = try variant(&attrs);
                _ = try r.resolve(try attrs.require("URI"), true);
            },
            .session_key => if (try encryption(r, &attrs) == null) return error.InvalidPlaylist,
            .session_data => if (attrs.get("URI") != null) return error.UnsupportedPlaylist,
            else => unreachable,
        }
    }

    fn uri(self: *MasterBuilder, r: *Resolver, line: []const u8) !void {
        var v = self.pending orelse return error.InvalidPlaylist;
        v.url = try r.resolve(line, true);
        try self.variants.append(r.arena, v);
        self.pending = null;
    }

    fn finish(self: *MasterBuilder) !Playlist {
        if (self.pending != null or self.variants.items.len == 0) return error.InvalidPlaylist;
        return .{ .master = .{ .variants = self.variants.items, .renditions = self.renditions.items } };
    }
};

const MediaBuilder = struct {
    segments: std.ArrayList(Segment) = .empty,
    target_duration: ?u32 = null,
    longest_rounded_seconds: u64 = 0,
    media_sequence: ?u64 = null,
    discontinuity_sequence: ?u64 = null,
    discontinuities: u64 = 0,
    ended: bool = false,
    playlist_type_seen: bool = false,
    key: ?*const Key = null,
    init: ?*const Resource = null,
    duration_ns: ?u64 = null,
    title: []const u8 = "",
    range: ?RangeSpec = null,
    discontinuity: bool = false,
    gap: bool = false,

    fn previous(self: *const MediaBuilder) ?Resource {
        const segments = self.segments.items;
        return if (segments.len != 0) segments[segments.len - 1].resource else null;
    }

    fn apply(self: *MediaBuilder, r: *Resolver, tag: Tag, value: []const u8) !void {
        switch (tag) {
            .target => {
                if (self.target_duration != null) return error.InvalidPlaylist;
                self.target_duration = try positive(u32, value);
            },
            .sequence => {
                if (self.media_sequence != null or self.segments.items.len != 0) return error.InvalidPlaylist;
                self.media_sequence = try number(u64, value);
            },
            .discontinuity_sequence => {
                if (self.discontinuity_sequence != null or self.segments.items.len != 0 or self.discontinuities != 0)
                    return error.InvalidPlaylist;
                self.discontinuity_sequence = try number(u64, value);
            },
            .inf => {
                if (self.duration_ns != null) return error.InvalidPlaylist;
                const comma = mem.findScalar(u8, value, ',') orelse value.len;
                const duration = try parseDuration(value[0..comma]);
                self.duration_ns = duration.ns;
                self.longest_rounded_seconds = @max(self.longest_rounded_seconds, duration.rounded_seconds);
                self.title = if (comma < value.len) value[comma + 1 ..] else "";
            },
            .byte_range => {
                if (self.range != null) return error.InvalidPlaylist;
                self.range = try RangeSpec.parse(value);
            },
            .key => self.key = try encryption(r, &try Attributes.parse(value)),
            .map => {
                if (self.key) |k| if (k.iv == null) return error.InvalidPlaylist;
                const attrs = try Attributes.parse(value);
                const url = try r.resolve(try attrs.require("URI"), false);
                const resource = try r.arena.create(Resource);
                resource.* = .{
                    .url = url,
                    .range = if (attrs.get("BYTERANGE")) |v| try (try RangeSpec.parse(v)).resolve(url, self.previous()) else null,
                    .key = self.key,
                };
                self.init = resource;
            },
            .discontinuity => {
                if (self.discontinuity or value.len != 0) return error.InvalidPlaylist;
                self.discontinuities += 1;
                self.discontinuity = true;
            },
            .gap => {
                if (self.gap or value.len != 0) return error.InvalidPlaylist;
                self.gap = true;
            },
            .end => {
                if (self.ended or value.len != 0) return error.InvalidPlaylist;
                self.ended = true;
            },
            .playlist_type => {
                if (self.playlist_type_seen or !(mem.eql(u8, value, "VOD") or mem.eql(u8, value, "EVENT")))
                    return error.InvalidPlaylist;
                self.playlist_type_seen = true;
            },
            else => unreachable,
        }
    }

    fn uri(self: *MediaBuilder, r: *Resolver, line: []const u8) !void {
        const duration = self.duration_ns orelse return error.InvalidPlaylist;
        const url = try r.resolve(line, false);
        const segment: Segment = .{
            .resource = .{
                .url = url,
                .range = if (self.range) |v| try v.resolve(url, self.previous()) else null,
                .key = self.key,
                .sequence = std.math.add(u64, self.media_sequence orelse 0, self.segments.items.len) catch return error.InvalidPlaylist,
            },
            .init = self.init,
            .title = self.title,
            .duration_ns = duration,
            .discontinuity = self.discontinuity,
            .discontinuity_sequence = std.math.add(u64, self.discontinuity_sequence orelse 0, self.discontinuities) catch return error.InvalidPlaylist,
            .gap = self.gap,
        };
        try self.segments.append(r.arena, segment);
        self.duration_ns = null;
        self.range = null;
        self.discontinuity = false;
        self.gap = false;
    }

    fn finish(self: *MediaBuilder) !Playlist {
        const target = self.target_duration orelse return error.InvalidPlaylist;
        if (self.duration_ns != null or self.range != null or self.discontinuity or self.gap) return error.InvalidPlaylist;
        if (self.longest_rounded_seconds > target) return error.InvalidPlaylist;
        return .{ .media = .{
            .segments = self.segments.items,
            .target_duration_s = target,
            .media_sequence = self.media_sequence orelse 0,
            .discontinuity_sequence = self.discontinuity_sequence orelse 0,
            .ended = self.ended,
        } };
    }
};

fn parseOwned(arena: Allocator, url: []const u8, body: []const u8) !Playlist {
    if (url.len > max_url_len or !common.deliveryUrl(url, true)) return error.InvalidDeliveryUrl;
    if (body.len > manifest_limit) return error.ResponseTooLarge;
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidPlaylist;
    var r: Resolver = .{ .arena = arena, .base = std.Uri.parse(url) catch return error.InvalidDeliveryUrl };
    var lines = mem.splitScalar(u8, body, '\n');
    const header = lines.next() orelse return error.InvalidPlaylist;
    if (!mem.eql(u8, mem.cutSuffix(u8, header, "\r") orelse header, "#EXTM3U")) return error.InvalidPlaylist;
    var master: MasterBuilder = .{};
    var media: MediaBuilder = .{};
    var kind: enum { unknown, master, media } = .unknown;
    var version_seen = false;
    while (lines.next()) |raw| {
        const line = mem.cutSuffix(u8, raw, "\r") orelse raw;
        // In validated UTF-8, U+0080 through U+009F have the byte sequence C2 80..9F.
        for (line, 0..) |c, i| if (c < 0x20 or c == 0x7f or (c == 0xc2 and line[i + 1] <= 0x9f))
            return error.InvalidPlaylist;
        if (line.len == 0) continue;
        if (line[0] != '#') {
            if (kind == .master) {
                try master.uri(&r, line);
            } else {
                kind = .media;
                try media.uri(&r, line);
            }
            continue;
        }
        const colon = mem.findScalar(u8, line, ':') orelse line.len;
        const tag = tags.get(line[0..colon]) orelse .ignore;
        const value = if (colon < line.len) line[colon + 1 ..] else "";
        switch (tag) {
            .stream, .rendition, .iframe, .session_key, .session_data => {
                if (kind == .media) return error.InvalidPlaylist;
                kind = .master;
                try master.apply(&r, tag, value);
            },
            .target, .sequence, .discontinuity_sequence, .inf, .byte_range, .map, .key, .discontinuity, .gap, .end, .playlist_type => {
                if (kind == .master) return error.InvalidPlaylist;
                kind = .media;
                try media.apply(&r, tag, value);
            },
            .version => {
                if (version_seen) return error.InvalidPlaylist;
                version_seen = true;
                if (try positive(u32, value) > 7) return error.UnsupportedPlaylist;
            },
            .header => return error.InvalidPlaylist,
            .unsupported => return error.UnsupportedPlaylist,
            .ignore => {},
        }
    }
    return if (kind == .master) master.finish() else media.finish();
}

/// Fetch a segment or its initialization section. The transport also verifies
/// the requested Content-Range. Only delivery.domand may receive the cookie.
pub fn read(arena: Allocator, client: anytype, resource: Resource, cookie: []const u8, limit: usize) ![]const u8 {
    if (!common.deliveryUrl(resource.url, false)) return error.InvalidDeliveryUrl;
    if (resource.range) |range| {
        if (range.length == 0) return error.InvalidPlaylist;
        if (range.length > limit) return error.ResponseTooLarge;
        _ = std.math.add(u64, range.offset, range.length - 1) catch return error.InvalidPlaylist;
    }
    if (resource.key) |key| {
        if (!common.deliveryUrl(key.url, false)) return error.InvalidDeliveryUrl;
    }
    const resource_cookie = if (common.deliveryUrl(resource.url, true)) cookie else "";
    const cipher = try client.delivery(arena, resource.url, resource_cookie, resource.range, limit);
    if (cipher.len > limit) return error.ResponseTooLarge;
    if (resource.range) |range| if (range.length != cipher.len) return error.InvalidResponse;
    const key = resource.key orelse return cipher;
    const key_cookie = if (common.deliveryUrl(key.url, true)) cookie else "";
    var temporary = std.heap.ArenaAllocator.init(arena);
    defer temporary.deinit();
    const material = try client.delivery(temporary.allocator(), key.url, key_cookie, null, 16);
    if (material.len != 16) return error.InvalidKey;
    var iv: [16]u8 = undefined;
    if (key.iv) |v| iv = v else mem.writeInt(u128, &iv, resource.sequence, .big);
    return decrypt(arena, material[0..16].*, iv, cipher);
}

pub fn readSegment(arena: Allocator, client: anytype, segment: Segment, cookie: []const u8, limit: usize) ![]const u8 {
    if (segment.gap) return error.SegmentGap;
    return read(arena, client, segment.resource, cookie, limit);
}

fn decrypt(arena: Allocator, key: [16]u8, iv: [16]u8, ciphertext: []const u8) ![]const u8 {
    if (ciphertext.len == 0 or ciphertext.len % 16 != 0) return error.InvalidCiphertext;
    const out = try arena.alloc(u8, ciphertext.len);
    var aes = std.crypto.core.aes.Aes128.initDec(key);
    defer std.crypto.secureZero(u8, mem.asBytes(&aes));
    var previous = iv;
    var i: usize = 0;
    while (i < ciphertext.len) : (i += 16) {
        const block = ciphertext[i..][0..16];
        const dst = out[i..][0..16];
        aes.decrypt(dst, block);
        for (dst, previous) |*b, v| b.* ^= v;
        previous = block.*;
    }
    const pad: usize = out[out.len - 1];
    if (pad == 0 or pad > 16) return error.InvalidCiphertext;
    for (out[out.len - pad ..]) |v| if (v != pad) return error.InvalidCiphertext;
    return out[0 .. out.len - pad];
}

const fixture_base = "https://delivery.domand.nicovideo.jp/demo/master?ticket=fixture";

test "master selects a bitrate and a rendition within its own audio group" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const source =
        \\#EXTM3U
        \\#EXT-X-VERSION:7
        \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="日本語, 解説",LANGUAGE="ja",URI="/sound/description"
        \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="日本語, Stereo",LANGUAGE="ja",DEFAULT=YES,AUTOSELECT=YES,URI="/sound/ja?x=1"
        \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="English commentary",LANGUAGE="en",URI="/sound/commentary"
        \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="English",LANGUAGE="en",AUTOSELECT=YES,URI="../sound/en"
        \\#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="other",NAME="alternate",LANGUAGE="de",URI="/sound/de"
        \\#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=1,URI="trick.m3u8"
        \\#EXT-X-STREAM-INF:BANDWIDTH=200,AVERAGE-BANDWIDTH=180,RESOLUTION=640x360,FRAME-RATE=23.976,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="main"
        \\levels/normal?scope=video%2B1
        \\#EXT-X-STREAM-INF:BANDWIDTH=450,RESOLUTION=1280x720
        \\levels/high
        \\#EXT-X-STREAM-INF:BANDWIDTH=90
        \\levels/low
    ;
    const m = (try parse(memory.allocator(), fixture_base, source)).master;
    try std.testing.expectEqual(@as(usize, 3), m.variants.len);
    const selected = m.select(300);
    try std.testing.expectEqual(@as(u64, 200), selected.bandwidth);
    try std.testing.expectEqual(@as(u64, 180), selected.average_bandwidth.?);
    try std.testing.expectEqual(Resolution{ .width = 640, .height = 360 }, selected.resolution.?);
    try std.testing.expectApproxEqAbs(@as(f64, 23.976), selected.frame_rate.?, 0.000001);
    try std.testing.expectEqualStrings("avc1.4d401e,mp4a.40.2", selected.codecs);
    try std.testing.expectEqualStrings("https://delivery.domand.nicovideo.jp/demo/levels/normal?scope=video%2B1", selected.url);
    try std.testing.expectEqualStrings("https://delivery.domand.nicovideo.jp/sound/en", m.audio(selected, "EN").?.url.?);
    try std.testing.expectEqualStrings("日本語, Stereo", m.audio(selected, "ja").?.name);
    try std.testing.expectEqualStrings("日本語, Stereo", m.audio(selected, "de").?.name);
    try std.testing.expectEqual(@as(u64, 450), m.select(null).bandwidth);
    try std.testing.expectEqual(@as(u64, 90), m.select(5).bandwidth);
    try std.testing.expectEqual(null, m.audio(m.select(null), null));
}

test "target duration rounds source seconds independently of nanosecond storage" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n";
    const accepted = try parse(arena, fixture_base, header ++ "#EXTINF:1.4999999999,\nclip\n");
    try std.testing.expectEqual(1_500_000_000, accepted.media.segments[0].duration_ns);
    try std.testing.expectError(error.InvalidPlaylist, parse(arena, fixture_base, header ++ "#EXTINF:1.5000000000,\nclip\n"));
}

test "ranges, map encryption, sequence, and discontinuities follow each segment" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const text =
        \\#EXTM3U
        \\#EXT-X-TARGETDURATION:6
        \\#EXT-X-MEDIA-SEQUENCE:8
        \\#EXT-X-DISCONTINUITY-SEQUENCE:3
        \\#EXT-X-KEY:METHOD=AES-128,URI="keys/a",IV=0x1
        \\#EXT-X-MAP:URI="/pack.cmfa",BYTERANGE="16@0"
        \\#EXT-X-KEY:METHOD=AES-128,KEYFORMAT="identity",KEYFORMATVERSIONS="1/2",URI="keys/b"
        \\#EXTINF:5.000000120,先頭
        \\#EXT-X-BYTERANGE:16@16
        \\../pack.cmfa
        \\#EXT-X-DISCONTINUITY
        \\#EXT-X-KEY:METHOD=NONE
        \\#EXT-X-BYTERANGE:32
        \\#EXTINF:4.25,second
        \\/pack.cmfa
        \\#EXT-X-GAP
        \\#EXTINF:1,
        \\//asset.domand.nicovideo.jp/clip.cmfv
        \\#EXT-X-ENDLIST
    ;
    const m = (try parse(a, fixture_base, text)).media;
    try std.testing.expect(m.ended);
    try std.testing.expectEqual(@as(usize, 3), m.segments.len);
    try std.testing.expectEqual(@as(u32, 6), m.target_duration_s);
    const first = m.segments[0];
    const second = m.segments[1];
    try std.testing.expectEqual(@as(u64, 5_000_000_120), first.duration_ns);
    try std.testing.expectEqualStrings("先頭", first.title);
    try std.testing.expectEqual(@as(u64, 8), first.resource.sequence);
    try std.testing.expectEqual(@as(u64, 9), second.resource.sequence);
    try std.testing.expectEqual(@as(u64, 3), first.discontinuity_sequence);
    try std.testing.expect(second.discontinuity);
    try std.testing.expectEqual(@as(u64, 4), second.discontinuity_sequence);
    try std.testing.expect(first.init == second.init);
    try std.testing.expectEqual(@as(u8, 1), first.init.?.key.?.iv.?[15]);
    try std.testing.expectEqualStrings("https://delivery.domand.nicovideo.jp/demo/keys/a", first.init.?.key.?.url);
    try std.testing.expectEqualStrings("https://delivery.domand.nicovideo.jp/demo/keys/b", first.resource.key.?.url);
    try std.testing.expectEqual(null, first.resource.key.?.iv);
    try std.testing.expectEqual(null, second.resource.key);
    try std.testing.expectEqual(common.ByteRange{ .offset = 0, .length = 16 }, first.init.?.range.?);
    try std.testing.expectEqual(common.ByteRange{ .offset = 32, .length = 32 }, second.resource.range.?);
    try std.testing.expect(m.segments[2].gap);
    try std.testing.expect(!m.segments[2].discontinuity);
}

test "reject invalid addresses in every reference-bearing field" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_][]const u8{
        "#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://example.invalid/level",
        "#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://asset.domand.nicovideo.jp/level.cmfv",
        "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"g\",NAME=\"n\",URI=\"//example.invalid/sound\"",
        "#EXT-X-MAP:URI=\"https://delivery.domand.nicovideo.jp:443/init\"",
        "#EXT-X-KEY:METHOD=AES-128,URI=\"https://name@delivery.domand.nicovideo.jp/k\"",
        "#EXTINF:1,\nlocal#frag",
        "#EXTINF:1,\n%2e%2e/piece",
        "#EXTINF:1,\nhttps://asset.domand.nicovideo.jp/file.mp4",
        "#EXTINF:1,\n\\broken-path",
        "#EXTINF:1,\nhttps://delivery.domand.nicovideo.jp:oops/bad",
        "#EXTINF:1,\n{$variable}",
    }) |tags_and_url| {
        const text = try a.print("#EXTM3U\r\n{s}\r\n", .{tags_and_url});
        try std.testing.expectError(error.InvalidDeliveryUrl, parse(a, fixture_base, text));
    }
}

test "unsupported indirection and encryption produce explicit failures" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_][]const u8{
        "#EXT-X-DEFINE:NAME=\"ticket\",VALUE=\"synthetic\"",
        "#EXT-X-CONTENT-STEERING:SERVER-URI=\"unused\"",
        "#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"future\"",
        "#EXT-X-I-FRAMES-ONLY",
    }) |tag| try std.testing.expectError(error.UnsupportedPlaylist, parse(a, fixture_base, try a.print("#EXTM3U\n{s}\n", .{tag})));
    for ([_][]const u8{
        "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"demo\"",
        "#EXT-X-KEY:METHOD=AES-128,KEYFORMAT=\"unsupported\",URI=\"demo\"",
        "#EXT-X-SESSION-KEY:METHOD=AES-128,KEYFORMATVERSIONS=\"8\",URI=\"demo\"",
    }) |tag| try std.testing.expectError(error.UnsupportedEncryption, parse(a, fixture_base, try a.print("#EXTM3U\n{s}\n", .{tag})));
}

test "malformed manifests cannot yield partial playable resources" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_][]const u8{
        "#EXT-X-STREAM-INF:BANDWIDTH=12",
        "#EXT-X-STREAM-INF:BAD=\"caption,still open,BANDWIDTH=2\nurl",
        "#EXT-X-STREAM-INF:BANDWIDTH=1,BANDWIDTH=2\nurl",
        "#EXT-X-STREAM-INF:BANDWIDTH=3\nurl\n#EXTINF:2,\nseg",
        "#EXTINF:2,\n#EXT-X-KEY:METHOD=NONE,URI=\"odd\"",
        "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n#EXT-X-MAP:URI=\"encrypted-init\"",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:2,",
        "#EXT-X-TARGETDURATION:3\nseg",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:NaN,\nx",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:1,A\u{85}B\nx",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:4,\nx",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:1,\n#EXT-X-BYTERANGE:2\nx",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:1,\n#EXT-X-BYTERANGE:2@18446744073709551615\nx",
        "#EXT-X-TARGETDURATION:3\n#EXTINF:1,\n#EXT-X-BYTERANGE:2@1\nx\n#EXTINF:1,\n#EXT-X-BYTERANGE:2\ny",
        "#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:18446744073709551615\n#EXTINF:1,\nx\n#EXTINF:1,\ny",
        "#EXT-X-TARGETDURATION:1\n#EXT-X-DISCONTINUITY-SEQUENCE:18446744073709551615\n#EXT-X-DISCONTINUITY\n#EXTINF:1,\nx",
        "#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nx\n#EXT-X-MEDIA-SEQUENCE:5",
    }) |tags_and_url| {
        const text = try a.print("#EXTM3U\n{s}", .{tags_and_url});
        try std.testing.expectError(error.InvalidPlaylist, parse(a, fixture_base, text));
    }
    try std.testing.expectError(error.InvalidPlaylist, parse(a, fixture_base, "#EXTM3UX\n"));
    try std.testing.expectError(error.InvalidPlaylist, parse(a, fixture_base, "#EXTM3U\r\r\n#EXT-X-TARGETDURATION:2"));
    try std.testing.expectError(error.ResponseTooLarge, parse(a, fixture_base, try a.alloc(u8, manifest_limit + 1)));
    const live = (try parse(a, fixture_base, "#EXTM3U\r\n#Live\u{a0}event\r\n#EXT-X-TARGETDURATION:3\r\n")).media;
    try std.testing.expect(!live.ended and live.segments.len == 0);
}

const DemoClient = struct {
    const Reply = struct {
        url: []const u8,
        body: []const u8,
        range: ?common.ByteRange = null,
        budget: usize,
        credential: []const u8 = "synthetic",
        denied: bool = false,
    };
    replies: []const Reply,
    count: usize = 0,

    pub fn delivery(self: *DemoClient, _: Allocator, url: []const u8, cookie: []const u8, range: ?common.ByteRange, limit: usize) ![]const u8 {
        try std.testing.expect(self.count < self.replies.len);
        const reply = self.replies[self.count];
        self.count += 1;
        try std.testing.expectEqualStrings(reply.url, url);
        try std.testing.expectEqualStrings(reply.credential, cookie);
        try std.testing.expectEqual(reply.range, range);
        try std.testing.expectEqual(reply.budget, limit);
        if (reply.denied) return error.AccessDenied;
        return reply.body;
    }
};

test "native entry points load an extensionless master then read encrypted init and media" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const level = "https://delivery.domand.nicovideo.jp/demo/lists/media?scope=fixture";
    const key_url = "https://delivery.domand.nicovideo.jp/demo/key";
    const media_text =
        \\#EXTM3U
        \\#EXT-X-VERSION:7
        \\#EXT-X-MEDIA-SEQUENCE:42
        \\#EXT-X-TARGETDURATION:2
        \\#EXT-X-KEY:METHOD=AES-128,URI="../key",IV=0x1
        \\#EXT-X-MAP:URI="https://asset.domand.nicovideo.jp/movie.cmfv",BYTERANGE="32@0"
        \\#EXT-X-KEY:METHOD=AES-128,URI="../key"
        \\#EXTINF:1.25,fixture
        \\#EXT-X-BYTERANGE:48@32
        \\https://asset.domand.nicovideo.jp/movie.cmfv
        \\#EXT-X-ENDLIST
    ;
    const key = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    // OpenSSL enc -aes-128-cbc with PKCS#7, synthetic plaintext, IVs 1 and 42.
    var encrypted_init: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&encrypted_init, "1411b68e787bd939ae1c328acc33a2fcdcb7b72557cef29c992c0e3e46601e5e");
    var encrypted_media: [48]u8 = undefined;
    _ = try std.fmt.hexToBytes(&encrypted_media, "fb2e499e4a7109c40f3a7a38a62e86b8a85c6a429e447b44e14180ff94f49cb86ce2d771917cb3e5481f978a243fea1a");
    const asset = "https://asset.domand.nicovideo.jp/movie.cmfv";
    var client: DemoClient = .{ .replies = &.{
        .{ .url = fixture_base, .budget = manifest_limit, .body = "#EXTM3U\r\n#EXT-X-STREAM-INF:BANDWIDTH=4\r\nlists/media?scope=fixture\r\n" },
        .{ .url = level, .budget = manifest_limit, .body = media_text },
        .{ .url = asset, .budget = 1000, .range = .{ .offset = 0, .length = 32 }, .body = &encrypted_init, .credential = "" },
        .{ .url = key_url, .budget = 16, .body = &key },
        .{ .url = asset, .budget = 2000, .range = .{ .offset = 32, .length = 48 }, .body = &encrypted_media, .credential = "" },
        .{ .url = key_url, .budget = 16, .body = &key },
    } };
    const master = (try manifest(a, &client, fixture_base, "synthetic")).master;
    const media = (try manifest(a, &client, master.select(null).url, "synthetic")).media;
    const segment = media.segments[0];
    try std.testing.expectEqualStrings("Synthetic init bytes", try read(a, &client, segment.init.?.*, "synthetic", 1000));
    const plaintext = try readSegment(a, &client, segment, "synthetic", 2000);
    try std.testing.expectEqualStrings("Fixture segment payload " ++ [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, plaintext);
    try std.testing.expectEqual(client.replies.len, client.count);
}

test "content denials, short ranges and invalid cipher padding stop playback" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const url = "https://delivery.domand.nicovideo.jp/demo/segment";
    var fixture: DemoClient = .{ .replies = &.{
        .{ .url = url, .budget = manifest_limit, .denied = true, .body = "" },
        .{ .url = url, .budget = 10, .range = .{ .offset = 4, .length = 3 }, .body = "ab" },
        .{ .url = url, .budget = 4, .body = "abcd" },
        .{ .url = fixture_base, .budget = 16, .body = "short" },
    } };
    try std.testing.expectError(error.AccessDenied, manifest(a, &fixture, url, "synthetic"));
    const range: Resource = .{ .url = url, .range = .{ .offset = 4, .length = 3 } };
    try std.testing.expectError(error.ResponseTooLarge, read(a, &fixture, range, "synthetic", 2));
    try std.testing.expectError(error.InvalidResponse, read(a, &fixture, range, "synthetic", 10));
    const key: Key = .{ .url = fixture_base, .iv = null };
    try std.testing.expectError(error.InvalidKey, read(a, &fixture, .{ .url = url, .key = &key }, "synthetic", 4));
    try std.testing.expectEqual(fixture.replies.len, fixture.count);
    var padding: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&padding, "954f64f2e4e86e9eee82d20216684899");
    const demo_key = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const zeros: [16]u8 = @splat(0);
    try std.testing.expectEqual(@as(usize, 0), (try decrypt(a, demo_key, zeros, &padding)).len);
    var corrupted_iv = zeros;
    corrupted_iv[0] = 1;
    try std.testing.expectError(error.InvalidCiphertext, decrypt(a, demo_key, corrupted_iv, &padding));
    try std.testing.expectError(error.InvalidCiphertext, decrypt(a, demo_key, zeros, "small"));
    const gap = (try parse(a, url, "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-GAP\n#EXTINF:1,\ngone")).media.segments[0];
    try std.testing.expectError(error.SegmentGap, readSegment(a, &fixture, gap, "synthetic", 16));
    try std.testing.expectEqual(fixture.replies.len, fixture.count);
}
