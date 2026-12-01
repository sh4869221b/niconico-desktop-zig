const std = @import("std");

/// Presentation time in the track's native ticks per second.
pub const Timestamp = struct {
    ticks: i64,
    timescale: u32,

    /// Round towards negative infinity so that times just before zero stay negative.
    pub fn nanoseconds(self: Timestamp) error{ InvalidTimescale, TimestampOutOfRange }!i64 {
        if (self.timescale == 0) return error.InvalidTimescale;
        const ns = @divFloor(@as(i128, self.ticks) * std.time.ns_per_s, self.timescale);
        return std.math.cast(i64, ns) orelse error.TimestampOutOfRange;
    }
};

/// Bytes are borrowed. The final row need only contain its visible columns.
pub const Plane = struct {
    bytes: []const u8,
    stride: usize,

    fn fits(self: Plane, columns: usize, rows: usize) bool {
        if (self.stride < columns or self.bytes.len < columns) return false;
        return rows - 1 <= (self.bytes.len - columns) / self.stride;
    }
};

/// 8-bit planar YUV 4:2:0 in Y, U, V order. Dimensions are visible pixels.
pub const VideoFrame = struct {
    pts: Timestamp,
    width: u32,
    height: u32,
    y: Plane,
    u: Plane,
    v: Plane,

    pub fn validate(self: VideoFrame) !void {
        if (self.width == 0 or self.height == 0) return error.EmptyFrame;
        const cw = self.width / 2 + self.width % 2;
        const ch = self.height / 2 + self.height % 2;
        if (!self.y.fits(self.width, self.height) or !self.u.fits(cw, ch) or !self.v.fits(cw, ch))
            return error.InvalidPlane;
        _ = try self.pts.nanoseconds();
    }
};

/// Borrowed signed 16-bit PCM interleaved in playback-channel order.
pub const AudioBlock = struct {
    pts: Timestamp,
    sample_rate: u32,
    channels: u8,
    samples: []const i16,

    pub fn frameCount(self: AudioBlock) !usize {
        if (self.channels == 0 or self.sample_rate == 0) return error.InvalidAudioFormat;
        if (self.samples.len == 0 or self.samples.len % self.channels != 0)
            return error.IncompleteAudioBlock;
        _ = try self.pts.nanoseconds();
        return self.samples.len / self.channels;
    }
};

pub fn selfTest() !void {
    // Two independent track clocks describe the same presentation instant.
    const luma = [_]u8{ 16, 48, 96, 235 };
    const chroma = [_]u8{128};
    const frame: VideoFrame = .{
        .pts = .{ .ticks = 90_000, .timescale = 90_000 },
        .width = 2,
        .height = 2,
        .y = .{ .bytes = &luma, .stride = 2 },
        .u = .{ .bytes = &chroma, .stride = 1 },
        .v = .{ .bytes = &chroma, .stride = 1 },
    };
    const pcm: AudioBlock = .{
        .pts = .{ .ticks = 48_000, .timescale = 48_000 },
        .sample_rate = 48_000,
        .channels = 2,
        .samples = &.{ 0, 0, -1, 1 },
    };
    try frame.validate();
    if (try pcm.frameCount() != 2 or try frame.pts.nanoseconds() != try pcm.pts.nanoseconds())
        return error.SelfTestFailed;
}

test "timestamp keeps negative presentation times and detects overflow" {
    const timestamp: Timestamp = .{ .ticks = -1, .timescale = 3 };
    try std.testing.expectEqual(@as(i64, -333_333_334), try timestamp.nanoseconds());
    try std.testing.expectError(error.InvalidTimescale, (Timestamp{ .ticks = 0, .timescale = 0 }).nanoseconds());
    try std.testing.expectError(error.TimestampOutOfRange, (Timestamp{ .ticks = std.math.maxInt(i64), .timescale = 1 }).nanoseconds());
}

test "odd dimensions, row padding and independent chroma planes" {
    const y: [13]u8 = @splat(0);
    const uv: [4]u8 = @splat(128);
    var frame: VideoFrame = .{
        .pts = .{ .ticks = 0, .timescale = 1 },
        .width = 3,
        .height = 3,
        .y = .{ .bytes = &y, .stride = 5 },
        .u = .{ .bytes = &uv, .stride = 2 },
        .v = .{ .bytes = &uv, .stride = 2 },
    };
    try frame.validate();
    frame.u.bytes = uv[0..3];
    try std.testing.expectError(error.InvalidPlane, frame.validate());
    frame.u.bytes = &uv;
    frame.y.stride = std.math.maxInt(usize);
    try std.testing.expectError(error.InvalidPlane, frame.validate());
    frame.y.stride = 0;
    try std.testing.expectError(error.InvalidPlane, frame.validate());
    frame.width = 0;
    try std.testing.expectError(error.EmptyFrame, frame.validate());
}

test "audio frame counts keep channels together" {
    var block: AudioBlock = .{
        .pts = .{ .ticks = 0, .timescale = 1 },
        .sample_rate = 48_000,
        .channels = 2,
        .samples = &.{ 1, 2, 3 },
    };
    try std.testing.expectError(error.IncompleteAudioBlock, block.frameCount());
    block.samples = &.{};
    try std.testing.expectError(error.IncompleteAudioBlock, block.frameCount());
    block.samples = &.{ 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(usize, 2), try block.frameCount());
    block.sample_rate = 0;
    try std.testing.expectError(error.InvalidAudioFormat, block.frameCount());
    block.sample_rate = 48_000;
    block.channels = 0;
    try std.testing.expectError(error.InvalidAudioFormat, block.frameCount());
}
