const std = @import("std");
const media = @import("playback_contract");
const pixels = @import("pixels.zig");

test "validated I420 conversion respects per-plane padding, odd dimensions and range" {
    var b: pixels.Buffer = .{};
    defer b.deinit(std.testing.allocator);
    const luma = [_]u8{ 16, 235, 41, 123, 123, 16, 235, 41, 123, 123, 16, 235, 81 };
    var in: media.VideoFrame = .{
        .pts = .{ .ticks = 0, .timescale = 1 },
        .width = 3,
        .height = 3,
        .y = .{ .bytes = &luma, .stride = 5 },
        .u = .{ .bytes = &.{ 128, 240, 123, 128, 90 }, .stride = 3 },
        .v = .{ .bytes = &.{ 128, 110, 128, 240 }, .stride = 2 },
    };
    const out = try b.convert(std.testing.allocator, in, .bt601, .limited);
    try std.testing.expect(out.valid());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, out.pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, out.pixels[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, out.pixels[8..12]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, out.pixels[32..36]);
    const full = try b.convert(std.testing.allocator, in, .bt709, .full);
    try std.testing.expectEqualSlices(u8, &.{ 16, 16, 16, 255 }, full.pixels[0..4]);
    in.u.bytes = in.u.bytes[0..4];
    try std.testing.expectError(error.InvalidPlane, b.convert(std.testing.allocator, in, .bt709, .limited));
}
