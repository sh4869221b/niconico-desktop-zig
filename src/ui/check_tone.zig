//! Verify the AV smoke signal in stereo, 48 kHz, signed little-endian PCM.
//! Input can be captured before the endpoint or recorded from its loopback.
const std = @import("std");
const rate = 48000;

fn sample(data: []const u8, frame: usize, ch: usize) i16 {
    return std.mem.readInt(i16, data[(frame * 2 + ch) * 2 ..][0..2], .little);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedRawLoopbackFile;
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(64 * 1024 * 1024));
    if (raw.len % 4 != 0) return error.InvalidStereoPCM;
    var first: ?usize = null;
    var last: usize = 0;
    for (0..raw.len / 4) |i| {
        if (@max(@abs(sample(raw, i, 0)), @abs(sample(raw, i, 1))) <= 100) continue;
        if (first == null) first = i;
        last = i;
    }
    const from = first orelse return error.SilentRecording;
    const active = last - from + 1;
    if (active < rate * 19 / 10 or active > rate * 21 / 10) return error.UnexpectedToneDuration;
    const start = from + (active - rate) / 2;
    for ([_]u32{ 440, 880 }, 0..) |hz, ch| {
        var energy: f64 = 0;
        var real: f64 = 0;
        var imag: f64 = 0;
        for (0..rate) |i| {
            const value: f64 = @floatFromInt(sample(raw, start + i, ch));
            const angle = 2.0 * std.math.pi * @as(f64, @floatFromInt(hz)) * @as(f64, @floatFromInt(i)) / rate;
            energy += value * value;
            real += value * @cos(angle);
            imag += value * @sin(angle);
        }
        const rms = @sqrt(energy / rate);
        const fraction = 2.0 * (real * real + imag * imag) / (rate * @max(energy, 1));
        if (rms < 100 or fraction < 0.90) return error.MissingChannelTone;
        std.debug.print("Channel {d}: {d} Hz, RMS {d:.2}, tone energy {d:.2}%.\n", .{ ch + 1, hz, rms, fraction * 100 });
    }
    std.debug.print("Stereo PCM verified: {d} active frames ({d:.4} s).\n", .{ active, @as(f64, @floatFromInt(active)) / rate });
}
