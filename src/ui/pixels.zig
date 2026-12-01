//! Converts the playback_contract VideoFrame to the top-down Win32 bitmap.
//! The caller selects the matrix and range from stream metadata.
const std = @import("std");
const model = @import("model.zig");

pub const Matrix = enum { bt601, bt709 };
pub const Range = enum { limited, full };
pub const Buffer = struct {
    pixels: std.ArrayList(u8) = .empty,

    pub fn deinit(b: *Buffer, a: std.mem.Allocator) void {
        b.pixels.deinit(a);
    }

    /// Input has playback_contract.VideoFrame's validated Y, U and V planes.
    /// Returned bytes belong to the buffer until its next conversion or deinit.
    pub fn convert(b: *Buffer, a: std.mem.Allocator, source: anytype, matrix: Matrix, range: Range) !model.Frame {
        try source.validate();
        const stride = try std.math.mul(u32, source.width, 4);
        const len = try std.math.mul(usize, stride, source.height);
        try b.pixels.resize(a, len);
        const limited = range == .limited;
        const coefficients: [4]i32 = switch (matrix) {
            .bt601 => if (limited) .{ 409, -100, -208, 516 } else .{ 359, -88, -183, 454 },
            .bt709 => if (limited) .{ 459, -55, -136, 541 } else .{ 403, -48, -120, 475 },
        };
        const scale: i32 = if (limited) 298 else 256;
        const offset: i32 = if (limited) 16 else 0;
        for (0..source.height) |y| {
            const luma = source.y.bytes[y * source.y.stride ..][0..source.width];
            const u = source.u.bytes[y / 2 * source.u.stride ..];
            const v = source.v.bytes[y / 2 * source.v.stride ..];
            const dest = b.pixels.items[y * stride ..][0..stride];
            for (luma, 0..) |sample, x| {
                const l = scale * (@as(i32, sample) - offset) + 128;
                const cb = @as(i32, u[x / 2]) - 128;
                const cr = @as(i32, v[x / 2]) - 128;
                dest[x * 4 ..][0..4].* = .{
                    clip(l + coefficients[3] * cb),
                    clip(l + coefficients[1] * cb + coefficients[2] * cr),
                    clip(l + coefficients[0] * cr),
                    255,
                };
            }
        }
        return .{ .pixels = b.pixels.items, .width = source.width, .height = source.height, .stride = stride };
    }
};

fn clip(fixed: i32) u8 {
    return @intCast(std.math.clamp(fixed >> 8, 0, 255));
}
