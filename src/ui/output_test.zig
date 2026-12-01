const std = @import("std");
const out = @import("output.zig");
const media = @import("playback_contract");
const a = std.testing.allocator;

const Counter = struct {
    count: usize = 0,
    fn release(ctx: *anyopaque) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.count += 1;
    }
    fn lease(c: *Counter) out.Lease {
        return .{ .owned = .{ .context = c, .on_release = release } };
    }
};

fn image(t: i64, counter: anytype, generation: u64) out.Video {
    return .{
        .epoch = generation,
        .matrix = .bt709,
        .range = .limited,
        .lease = counter.lease(),
        .frame = .{
            .pts = .{ .ticks = t, .timescale = 1 },
            .width = 1,
            .height = 1,
            .y = .{ .bytes = &.{128}, .stride = 1 },
            .u = .{ .bytes = &.{128}, .stride = 1 },
            .v = .{ .bytes = &.{128}, .stride = 1 },
        },
    };
}

test "video queue transfers leases, coalesces only due frames and invalidates old generations" {
    var c: Counter = .{};
    var q: out.Queues = .{};
    defer q.deinit();
    var v: out.VideoOutput = .{};
    defer v.deinit(a);
    const epoch = q.generation();
    for (0..out.Queues.video_capacity) |i| try q.putVideo(image(@intCast(i), &c, epoch));
    try std.testing.expectError(error.QueueFull, q.putVideo(image(9, &c, epoch)));
    try std.testing.expectEqual(@as(usize, 0), c.count);
    try v.present(a, &q, 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(?i64, 2 * std.time.ns_per_s), v.pts_ns);
    try std.testing.expect(v.frame.?.valid());
    try std.testing.expectEqual(@as(usize, 3), c.count);
    try std.testing.expectError(error.PresentationOrder, q.putVideo(image(1, &c, epoch)));
    const next = q.advance();
    try std.testing.expectError(error.StaleEpoch, q.putVideo(image(4, &c, epoch)));
    try v.present(a, &q, 0);
    try std.testing.expectEqual(@as(usize, 4), c.count);
    try std.testing.expect(v.frame == null);
    try q.putVideo(image(-1, &c, next));
    try v.present(a, &q, 0);
    try std.testing.expectEqual(@as(usize, 5), c.count);
}

const Fake = struct {
    room: usize = 0,
    samples: [32]i16 = undefined,
    used: usize = 0,
    buffered: u32 = 0,
    playing: bool = false,
    closed: bool = false,
    pub fn configure(_: *Fake, _: u32, _: u8) !void {}
    pub fn resetStream(s: *Fake) void {
        s.playing = false;
        s.buffered = 0;
    }
    pub fn close(s: *Fake) void {
        s.resetStream();
        s.closed = true;
    }
    pub fn padding(s: *Fake) !u32 {
        return s.buffered;
    }
    pub fn setPlaying(s: *Fake, value: bool) !void {
        s.playing = value;
    }
    pub fn write(s: *Fake, data: ?[]const i16, requested: usize, gain: u8) !usize {
        const n = @min(requested, s.room);
        const dst = s.samples[s.used..][0..n];
        if (data) |input| {
            for (input[0..n], dst) |val, *d| d.* = @intCast(@divTrunc(@as(i32, val) * gain, 100));
        } else @memset(dst, 0);
        s.room -= n;
        s.used += n;
        s.buffered += @intCast(n);
        return n;
    }
};

fn audio(t: i64, values: []const i16, c: anytype, epoch: u64) out.Audio {
    return .{ .epoch = epoch, .lease = c.lease(), .block = .{ .pts = .{ .ticks = t, .timescale = 1000 }, .sample_rate = 1000, .channels = 1, .samples = values } };
}

test "PCM partial writes, gaps, overlaps, pause, engine clock and seek release" {
    var q: out.Queues = .{};
    defer q.deinit();
    var c: Counter = .{};
    var sink: Fake = .{ .room = 2 };
    var feeder: out.AudioOutput = .{};
    defer feeder.reset(&sink);
    const e = q.generation();
    try q.putAudio(audio(-1, &.{ 1, 2, 3, 4 }, &c, e));
    try q.putAudio(audio(5, &.{ 7, 8, 9 }, &c, e));
    try q.putAudio(audio(7, &.{ 91, 10, 11 }, &c, e));
    try feeder.pump(&q, &sink, .{ .paused = true });
    try std.testing.expect(!sink.playing);
    try feeder.pump(&q, &sink, .{});
    try std.testing.expect(sink.playing);
    try std.testing.expectEqual(@as(usize, 0), c.count);
    sink.room = 20;
    sink.buffered = 0;
    try feeder.pump(&q, &sink, .{});
    try std.testing.expectEqualSlices(i16, &.{ 1, 2, 3, 4, 0, 0, 7, 8, 9, 10, 11 }, sink.samples[0..sink.used]);
    try std.testing.expectEqual(@as(?i64, 1_000_000), try feeder.positionNs(&sink));
    try std.testing.expectEqual(@as(usize, 3), c.count);
    try feeder.pump(&q, &sink, .{ .paused = true });
    try std.testing.expect(!sink.playing);
    sink.room = 1;
    try q.putAudio(audio(10, &.{ 14, 15, 16 }, &c, e));
    try feeder.pump(&q, &sink, .{ .volume = 50 });
    try std.testing.expectEqual(@as(i16, 7), sink.samples[sink.used - 1]);
    _ = q.advance();
    try feeder.pump(&q, &sink, .{});
    try std.testing.expectEqual(@as(usize, 4), c.count);
    try std.testing.expectEqual(@as(?i64, null), try feeder.positionNs(&sink));
}

test "full audio queue preserves caller ownership and reports malformed PCM" {
    var q: out.Queues = .{};
    var c: Counter = .{};
    const e = q.generation();
    var bad = audio(0, &.{1}, &c, e);
    bad.block.channels = 2;
    try std.testing.expectError(error.IncompleteAudioBlock, q.putAudio(bad));
    bad.block.channels = 3;
    bad.block.samples = &.{ 10, 20, 30 };
    try std.testing.expectError(error.UnsupportedPCM, q.putAudio(bad));
    for (0..out.Queues.audio_capacity) |i| try q.putAudio(audio(@intCast(i), &.{1}, &c, e));
    try std.testing.expectError(error.QueueFull, q.putAudio(audio(100, &.{1}, &c, e)));
    q.deinit();
    try std.testing.expectEqual(out.Queues.audio_capacity, c.count);
}

test "a rejected PCM format stays with the producer and leaves valid audio playable" {
    var q: out.Queues = .{};
    defer q.deinit();
    var feeder: out.AudioOutput = .{};
    var sink: Fake = .{ .room = 8 };
    defer feeder.reset(&sink);
    var valid: Counter = .{};
    var rejected: Counter = .{};
    const e = q.generation();
    try q.putAudio(audio(0, &.{1}, &valid, e));
    var change = audio(1, &.{2}, &rejected, e);
    change.block.sample_rate = 2000;
    try std.testing.expectError(error.FormatChangeRequiresNewEpoch, q.putAudio(change));
    change.block.sample_rate = 1000;
    change.block.channels = 2;
    change.block.samples = &.{ 3, 4 };
    try std.testing.expectError(error.FormatChangeRequiresNewEpoch, q.putAudio(change));
    try q.putAudio(audio(1, &.{5}, &valid, e));
    try feeder.pump(&q, &sink, .{});
    try std.testing.expect(sink.playing);
    try std.testing.expectEqualSlices(i16, &.{ 1, 5 }, sink.samples[0..sink.used]);
    try std.testing.expectEqual(@as(usize, 2), valid.count);
    try std.testing.expectEqual(@as(usize, 0), rejected.count);

    var v: out.VideoOutput = .{};
    defer v.deinit(a);
    change.epoch = out.restart(&q, &v, &feeder, &sink);
    change.block.sample_rate = 2000;
    change.block.channels = 1;
    try q.putAudio(change);
    try feeder.pump(&q, &sink, .{});
    try std.testing.expectEqual(@as(u32, 2000), feeder.rate);
    try std.testing.expectEqual(@as(usize, 1), rejected.count);
}

test "restart cancels the old generation and stops the endpoint before recycling leases" {
    const Probe = struct {
        q: *out.Queues,
        sink: *Fake,
        epoch: u64,
        count: usize = 0,
        released_during_playback: bool = false,
        released_before_cancel: bool = false,

        fn release(ctx: *anyopaque) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.count += 1;
            p.released_during_playback = p.released_during_playback or p.sink.playing;
            p.released_before_cancel = p.released_before_cancel or p.q.generation() == p.epoch;
        }
        fn lease(p: *@This()) out.Lease {
            return .{ .owned = .{ .context = p, .on_release = release } };
        }
    };
    var q: out.Queues = .{};
    defer q.deinit();
    var v: out.VideoOutput = .{};
    defer v.deinit(a);
    var feeder: out.AudioOutput = .{};
    var sink: Fake = .{ .room = 1 };
    defer feeder.reset(&sink);
    const e = q.generation();
    var p: Probe = .{ .q = &q, .sink = &sink, .epoch = e };
    try q.putVideo(image(8, &p, e));
    try q.putAudio(audio(0, &.{ 1, 2 }, &p, e));
    try q.putAudio(audio(2, &.{3}, &p, e));
    try feeder.pump(&q, &sink, .{});
    try std.testing.expect(sink.playing and feeder.pending != null);
    try std.testing.expectEqual(@as(usize, 0), p.count);
    _ = out.restart(&q, &v, &feeder, &sink);
    try std.testing.expectEqual(@as(usize, 3), p.count);
    try std.testing.expect(!p.released_during_playback);
    try std.testing.expect(!p.released_before_cancel);
    try std.testing.expect(!sink.closed);
    try std.testing.expect(feeder.pending == null and v.frame == null);
    try std.testing.expectEqual(@as(?i64, null), try feeder.positionNs(&sink));
    sink.close();
    try std.testing.expect(sink.closed);
}

test "a backpressured decoder releases its rejected lease and resumes in the new generation" {
    const Worker = struct {
        q: *out.Queues,
        blocked: std.Io.Event = .unset,
        retry: std.Io.Event = .unset,
        queued: [out.Queues.audio_capacity]Counter = @splat(.{}),
        caller_owned: Counter = .{},
        replacement: Counter = .{},
        result: anyerror!void = {},

        fn produce(self: *@This()) !void {
            const epoch = self.q.generation();
            for (&self.queued, 0..) |*c, i| try self.q.putAudio(audio(@intCast(i), &.{1}, c, epoch));
            const held = audio(out.Queues.audio_capacity, &.{2}, &self.caller_owned, epoch);
            try std.testing.expectError(error.QueueFull, self.q.putAudio(held));
            self.blocked.set(std.testing.io);
            self.retry.waitUncancelable(std.testing.io);
            try std.testing.expectError(error.StaleEpoch, self.q.putAudio(held));
            held.lease.release();
            try self.q.putAudio(audio(0, &.{42}, &self.replacement, self.q.generation()));
        }
        fn run(self: *@This()) void {
            // Wake the test if a producer-side assertion fails before the barrier.
            defer self.blocked.set(std.testing.io);
            self.result = self.produce();
        }
    };
    var q: out.Queues = .{};
    defer q.deinit();
    var v: out.VideoOutput = .{};
    defer v.deinit(a);
    var feeder: out.AudioOutput = .{};
    var sink: Fake = .{ .room = 1 };
    defer feeder.reset(&sink);
    var w: Worker = .{ .q = &q };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&w});
    w.blocked.waitUncancelable(std.testing.io);
    _ = out.restart(&q, &v, &feeder, &sink);
    w.retry.set(std.testing.io);
    thread.join();
    try w.result;
    for (w.queued) |c| try std.testing.expectEqual(@as(usize, 1), c.count);
    try std.testing.expectEqual(@as(usize, 1), w.caller_owned.count);
    try feeder.pump(&q, &sink, .{});
    try std.testing.expectEqualSlices(i16, &.{42}, sink.samples[0..sink.used]);
    try std.testing.expectEqual(@as(usize, 1), w.replacement.count);
}
