//! Playback entry point for a native decoder. Keep the session arena alive
//! while reading tracks. Use a separate, reusable arena for each segment.
const std = @import("std");
const playback = @import("playback.zig");
const hls = @import("hls.zig");

pub const Preferences = struct {
    quality: playback.Quality = .auto,
    max_bandwidth: ?u64 = null,
    audio_language: ?[]const u8 = "ja",
};

pub const Session = struct {
    watch: playback.Watch,
    source: playback.Source,
    video: Track,
    /// Null when the selected variant contains multiplexed audio.
    audio: ?Track,
    variant: ?hls.Variant,
};

pub fn open(arena: std.mem.Allocator, client: anytype, id: []const u8, action_ms: u64, preferences: Preferences) !Session {
    const watch = try playback.watch(arena, client, id, action_ms);
    const source = try playback.open(arena, client, watch, preferences.quality);
    return prepare(arena, client, watch, source, preferences);
}

/// A caller which already obtained watch metadata can reuse its authorized
/// source, including when choosing another permitted HLS variant.
pub fn prepare(arena: std.mem.Allocator, client: anytype, watch: playback.Watch, source: playback.Source, preferences: Preferences) !Session {
    const root = try hls.manifest(arena, client, source.playlist, source.delivery_cookie);
    switch (root) {
        .media => |m| return .{ .watch = watch, .source = source, .video = try Track.init(arena, source.playlist, m), .audio = null, .variant = null },
        .master => |master| {
            const variant = master.select(preferences.max_bandwidth);
            const video = try loadTrack(arena, client, variant.url, source.delivery_cookie);
            const rendition = master.audio(variant, preferences.audio_language);
            if (variant.audio_group != null and rendition == null) return error.MissingAudioRendition;
            const audio = if (rendition) |r| if (r.url) |url|
                try loadTrack(arena, client, url, source.delivery_cookie)
            else
                null else null;
            return .{ .watch = watch, .source = source, .video = video, .audio = audio, .variant = variant };
        },
    }
}

fn loadTrack(arena: std.mem.Allocator, client: anytype, url: []const u8, cookie: []const u8) !Track {
    return switch (try hls.manifest(arena, client, url, cookie)) {
        .media => |m| try Track.init(arena, url, m),
        .master => error.InvalidPlaylist,
    };
}

pub const Track = struct {
    media: hls.Media,
    playlist_url: []const u8,
    /// Prefix sums. The final entry is the end of the playlist.
    offsets_ns: []const u64,

    fn init(arena: std.mem.Allocator, playlist_url: []const u8, media: hls.Media) !Track {
        const offsets = try arena.alloc(u64, media.segments.len + 1);
        offsets[0] = 0;
        for (media.segments, 0..) |s, i| {
            offsets[i + 1] = std.math.add(u64, offsets[i], s.duration_ns) catch return error.InvalidPlaylist;
        }
        return .{ .media = media, .playlist_url = try arena.dupe(u8, playlist_url), .offsets_ns = offsets };
    }

    pub fn durationNs(self: Track) u64 {
        return self.offsets_ns[self.offsets_ns.len - 1];
    }

    pub fn cursor(self: Track) Cursor {
        return .{ .track = self };
    }
};

pub const Chunk = struct {
    position_ns: u64,
    duration_ns: u64,
    discontinuity: bool,
    /// Gaps advance the timeline without providing media bytes.
    gap: bool,
    init_bytes: ?[]const u8,
    bytes: []const u8,
};

pub const Cursor = struct {
    track: Track,
    index: usize = 0,
    previous_init: ?*const hls.Resource = null,
    last_discontinuity_sequence: ?u64 = null,
    window_start_ns: u64 = 0,

    /// The decoder can discard samples before position_ns after restarting at
    /// the selected segment's boundary. Seeking to/beyond the end yields EOF.
    pub fn seek(self: *Cursor, position_ns: u64) void {
        var low: usize = 0;
        var high = self.track.media.segments.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.track.offsets_ns[middle + 1] <= position_ns -| self.window_start_ns) low = middle + 1 else high = middle;
        }
        self.index = low;
        self.previous_init = null;
        self.last_discontinuity_sequence = null;
    }

    /// For a live/event playlist, call this at its target duration. The new
    /// snapshot belongs to new_arena. A true result always replaces the old
    /// snapshot, even if no segments were added. A false result preserves it.
    pub fn refresh(self: *Cursor, new_arena: std.mem.Allocator, client: anytype, delivery_cookie: []const u8) !bool {
        if (self.track.media.ended) return false;
        const fresh = try loadTrack(new_arena, client, self.track.playlist_url, delivery_cookie);
        const old = self.track.media;
        const current = fresh.media;
        if (current.media_sequence < old.media_sequence) return error.PlaylistChanged;
        const skipped = current.media_sequence - old.media_sequence;
        if (skipped > old.segments.len) return error.MediaWindowExpired;
        const first: usize = @intCast(skipped);
        const overlap = old.segments.len - first;
        if (current.segments.len < overlap) return error.PlaylistChanged;
        for (old.segments[first..], current.segments[0..overlap]) |before, after| {
            if (before.duration_ns != after.duration_ns or before.discontinuity_sequence != after.discontinuity_sequence or
                before.gap != after.gap or !std.mem.eql(u8, before.resource.url, after.resource.url) or
                !std.meta.eql(before.resource.range, after.resource.range)) return error.PlaylistChanged;
        }
        const new_start = std.math.add(u64, self.window_start_ns, self.track.offsets_ns[first]) catch return error.InvalidPlaylist;
        _ = std.math.add(u64, new_start, fresh.durationNs()) catch return error.InvalidPlaylist;
        const index = self.index -| first;
        // Map identities belong to different arenas. Re-send the init section
        // without resetting the decoder when the consumed timeline overlaps.
        self.previous_init = null;
        if (self.index < first) self.last_discontinuity_sequence = null;
        self.index = index;
        self.track = fresh;
        self.window_start_ns = new_start;
        return true;
    }

    /// A failed read leaves the cursor at its original segment.
    pub fn next(self: *Cursor, arena: std.mem.Allocator, client: anytype, delivery_cookie: []const u8, max_bytes: usize) !?Chunk {
        if (self.index >= self.track.media.segments.len) return null;
        const segment = self.track.media.segments[self.index];
        var result: Chunk = .{
            .position_ns = self.window_start_ns + self.track.offsets_ns[self.index],
            .duration_ns = segment.duration_ns,
            .discontinuity = segment.discontinuity or self.last_discontinuity_sequence != segment.discontinuity_sequence,
            .gap = segment.gap,
            .init_bytes = null,
            .bytes = "",
        };
        if (segment.gap) {
            self.last_discontinuity_sequence = null;
        } else {
            if (segment.init) |map| {
                if (result.discontinuity or map != self.previous_init) {
                    result.init_bytes = try hls.read(arena, client, map.*, delivery_cookie, max_bytes);
                }
            }
            result.bytes = try hls.readSegment(arena, client, segment, delivery_cookie, max_bytes);
            self.previous_init = segment.init;
            self.last_discontinuity_sequence = segment.discontinuity_sequence;
        }
        self.index += 1;
        return result;
    }
};

test "media cursor seeks by nanoseconds, handles gaps and leaves failed reads retryable" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const url = "https://delivery.domand.nicovideo.jp/selfmade/list";
    const parsed = try hls.parse(arena, url, "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MAP:URI=\"init\"\n" ++
        "#EXTINF:1.5,\na\n#EXT-X-GAP\n#EXTINF:1,\nb\n#EXT-X-DISCONTINUITY\n#EXTINF:2,\nc\n#EXT-X-ENDLIST\n");
    var cursor = (try Track.init(arena, url, parsed.media)).cursor();
    const Fake = struct {
        fail: bool = false,
        calls: usize = 0,
        pub fn delivery(self: *@This(), _: std.mem.Allocator, resource: []const u8, _: []const u8, _: ?@import("common.zig").ByteRange, _: usize) ![]const u8 {
            self.calls += 1;
            if (self.fail and std.mem.endsWith(u8, resource, "/a")) return error.TimedOut;
            return if (std.mem.endsWith(u8, resource, "/init")) "INIT" else "FRAME";
        }
    };
    var fake: Fake = .{ .fail = true };
    try std.testing.expectError(error.TimedOut, cursor.next(arena, &fake, "fixture", 128));
    try std.testing.expectEqual(0, cursor.index);
    fake.fail = false;
    const first = (try cursor.next(arena, &fake, "fixture", 128)).?;
    try std.testing.expectEqualStrings("INIT", first.init_bytes.?);
    try std.testing.expectEqualStrings("FRAME", first.bytes);
    const before_gap = fake.calls;
    const gap = (try cursor.next(arena, &fake, "fixture", 128)).?;
    try std.testing.expect(gap.gap);
    try std.testing.expectEqual(before_gap, fake.calls);
    const final = (try cursor.next(arena, &fake, "fixture", 128)).?;
    try std.testing.expect(final.discontinuity);
    try std.testing.expectEqualStrings("INIT", final.init_bytes.?);
    try std.testing.expectEqual(2500000000, final.position_ns);
    cursor.seek(1499999999);
    try std.testing.expectEqual(0, cursor.index);
    cursor.seek(1500000000);
    try std.testing.expectEqual(1, cursor.index);
    cursor.seek(4500000000);
    try std.testing.expectEqual(null, try cursor.next(arena, &fake, "fixture", 128));
}

test "live refresh advances by media sequence and preserves absolute clock and cursor on errors" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const url = "https://delivery.domand.nicovideo.jp/example/live";
    const prefix = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n";
    const first = prefix ++ "#EXT-X-MEDIA-SEQUENCE:4\n#EXTINF:2,\n4\n#EXTINF:1,\n5\n";
    const next = prefix ++ "#EXT-X-MEDIA-SEQUENCE:5\n#EXTINF:1,\n5\n#EXTINF:2,\n6\n";
    const other = prefix ++ "#EXT-X-MEDIA-SEQUENCE:20\n#EXTINF:2,\n20\n";
    const Fake = struct {
        manifest: []const u8,
        pub fn delivery(self: *@This(), _: std.mem.Allocator, resource: []const u8, _: []const u8, _: ?@import("common.zig").ByteRange, _: usize) ![]const u8 {
            return if (std.mem.endsWith(u8, resource, "/live")) self.manifest else resource;
        }
    };
    var fixture: Fake = .{ .manifest = first };
    var cursor = (try loadTrack(arena, &fixture, url, "fixture")).cursor();
    cursor.seek(3000000000);
    try std.testing.expectEqual(null, try cursor.next(arena, &fixture, "fixture", 256));
    fixture.manifest = next;
    try std.testing.expect(try cursor.refresh(arena, &fixture, "fixture"));
    const chunk = (try cursor.next(arena, &fixture, "fixture", 256)).?;
    try std.testing.expectEqual(3000000000, chunk.position_ns);
    try std.testing.expect(std.mem.endsWith(u8, chunk.bytes, "/6"));
    fixture.manifest = prefix ++ "#EXT-X-MEDIA-SEQUENCE:6\n#EXTINF:2,\nreplacement\n";
    try std.testing.expectError(error.PlaylistChanged, cursor.refresh(arena, &fixture, "fixture"));
    try std.testing.expectEqual(2, cursor.index);
    fixture.manifest = other;
    try std.testing.expectError(error.MediaWindowExpired, cursor.refresh(arena, &fixture, "fixture"));
    try std.testing.expectEqual(5, cursor.track.media.media_sequence);
    // The discontinuity tag has left the window before this client reloads it.
    fixture.manifest = prefix ++ "#EXT-X-MEDIA-SEQUENCE:7\n#EXT-X-DISCONTINUITY-SEQUENCE:1\n" ++
        "#EXTINF:1,\n7\n#EXTINF:1,\n8\n#EXT-X-ENDLIST\n";
    try std.testing.expect(try cursor.refresh(arena, &fixture, "fixture"));
    const resumed = (try cursor.next(arena, &fixture, "fixture", 256)).?;
    try std.testing.expect(resumed.discontinuity);
    try std.testing.expectEqual(5000000000, resumed.position_ns);
    try std.testing.expect(!(try cursor.next(arena, &fixture, "fixture", 256)).?.discontinuity);
    try std.testing.expect(!try cursor.refresh(arena, &fixture, "fixture"));
}
