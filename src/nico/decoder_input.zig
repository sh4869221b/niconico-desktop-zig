//! A guest playback session supplies encoded events to a container reader.
const std = @import("std");
const Client = @import("client.zig").Client;
const session = @import("session.zig");
const encoded = @import("encoded.zig");

pub const Reader = struct {
    client: Client,
    delivery_cookie: []const u8,
    cursor: session.Cursor,
    pending_seek: ?u64 = null,

    /// Keep the session arena and HTTP client alive for the reader's lifetime.
    pub fn init(client: Client, opened: session.Session, track: encoded.Track) ?Reader {
        const selected = switch (track) {
            .primary => opened.video,
            .alternate_audio => opened.audio orelse return null,
        };
        return .{
            .client = client,
            .delivery_cookie = opened.source.delivery_cookie,
            .cursor = selected.cursor(),
        };
    }

    /// Consecutive seeks before the next read select the latest position.
    pub fn seek(self: *Reader, position_ns: u64) void {
        self.cursor.seek(position_ns);
        self.pending_seek = position_ns;
    }

    /// A true result borrows the new snapshot arena until the next successful
    /// refresh or until the reader is discarded. An error keeps the old cursor.
    pub fn refresh(self: *Reader, snapshot_arena: std.mem.Allocator) !bool {
        return self.cursor.refresh(snapshot_arena, self.client, self.delivery_cookie);
    }

    /// The byte limit applies separately to the initialization and media
    /// resources. A failed fetch leaves the same segment available for retry.
    pub fn next(self: *Reader, segment_arena: std.mem.Allocator, max_resource_bytes: usize) !encoded.Event {
        if (self.pending_seek) |position_ns| {
            self.pending_seek = null;
            return .{ .seek = position_ns };
        }
        const chunk = try self.cursor.next(segment_arena, self.client, self.delivery_cookie, max_resource_bytes) orelse
            return if (self.cursor.track.media.ended) .end else .waiting;
        if (chunk.gap) return .{ .gap = .{ .position_ns = chunk.position_ns, .duration_ns = chunk.duration_ns } };
        return .{ .segment = .{
            .position_ns = chunk.position_ns,
            .duration_ns = chunk.duration_ns,
            .reset_decoder = chunk.discontinuity,
            .init_bytes = chunk.init_bytes,
            .bytes = chunk.bytes,
        } };
    }
};
