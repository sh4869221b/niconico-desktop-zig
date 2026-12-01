//! In-memory PCM destination for the hosted Win32 fixture. It consumes writes
//! synchronously; its clock measures captured source frames, not device time.
const std = @import("std");

pub const Sink = struct {
    samples: []i16,
    written: usize = 0,

    pub fn configure(_: *Sink, rate: u32, channels: u8) !void {
        if (rate != 48_000 or channels != 2) return error.UnexpectedFixtureFormat;
    }

    pub fn write(s: *Sink, input: ?[]const i16, frames: usize, gain: u8) !usize {
        // Bound writes so the producer and UI must exercise partial handoff.
        const count: usize = @min(480, frames);
        const n = count * 2;
        if (n > s.samples.len - s.written) return error.CaptureTooLong;
        const dest = s.samples[s.written..][0..n];
        if (input) |data| {
            if (data.len < n or gain != 100) return error.UnexpectedFixtureSamples;
            @memcpy(dest, data[0..n]);
        } else {
            @memset(dest, 0);
        }
        s.written += n;
        return count;
    }

    pub fn padding(_: *Sink) !u32 {
        return 0;
    }
    pub fn setPlaying(_: *Sink, _: bool) !void {}
    pub fn close(_: *Sink) void {}
};
