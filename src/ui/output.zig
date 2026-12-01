//! Bounded single-producer/single-consumer handoff of decoded tracks.
//! A successful put transfers one lease. On error the producer keeps it.
const std = @import("std");
const media = @import("playback_contract");
const pixels = @import("pixels.zig");
const model = @import("model.zig");
const Atomic = std.atomic.Value;

pub const Lease = union(enum) {
    static_storage,
    owned: struct { context: *anyopaque, on_release: *const fn (*anyopaque) void },

    pub fn release(l: Lease) void {
        switch (l) {
            .static_storage => {},
            .owned => |o| o.on_release(o.context),
        }
    }
};

pub const Video = struct {
    epoch: u64,
    frame: media.VideoFrame,
    matrix: pixels.Matrix,
    range: pixels.Range,
    lease: Lease,
};

pub const Audio = struct {
    epoch: u64,
    block: media.AudioBlock,
    lease: Lease,
};

fn Ring(comptime T: type, comptime n: usize) type {
    comptime std.debug.assert(n != 0 and std.math.isPowerOfTwo(n));
    return struct {
        items: [n]T = undefined,
        head: Atomic(usize) = .init(0),
        tail: Atomic(usize) = .init(0),
        const Self = @This();

        fn put(q: *Self, value: T) error{QueueFull}!void {
            const next = q.tail.load(.monotonic);
            if (next -% q.head.load(.acquire) >= n) return error.QueueFull;
            q.items[next & (n - 1)] = value;
            q.tail.store(next +% 1, .release);
        }

        fn peek(q: *Self) ?T {
            const i = q.head.load(.monotonic);
            if (i == q.tail.load(.acquire)) return null;
            return q.items[i & (n - 1)];
        }

        fn pop(q: *Self) ?T {
            const out = q.peek() orelse return null;
            q.head.store(q.head.load(.monotonic) +% 1, .release);
            return out;
        }

        fn prune(q: *Self, epoch: u64) void {
            for (0..n) |_| {
                const v = q.peek() orelse break;
                if (v.epoch == epoch) break;
                q.pop().?.lease.release();
            }
        }
    };
}

pub const Queues = struct {
    pub const video_capacity = 4;
    pub const audio_capacity = 16;
    epoch: Atomic(u64) = .init(1),
    video: Ring(Video, video_capacity) = .{},
    audio: Ring(Audio, audio_capacity) = .{},
    // Only the producer for this track touches the ordering marker.
    last_video: ?Stamp = null,
    last_audio: ?struct { epoch: u64, ns: i64, rate: u32, channels: u8 } = null,
    const Stamp = struct { epoch: u64, ns: i64 };

    pub fn generation(q: *const Queues) u64 {
        return q.epoch.load(.acquire);
    }

    fn nextEpoch(q: *Queues) u64 {
        return q.epoch.fetchAdd(1, .acq_rel) +% 1;
    }

    fn discardPrevious(q: *Queues, epoch: u64) void {
        q.video.prune(epoch);
        q.audio.prune(epoch);
    }

    /// Invalidate queued track data on the consumer thread. For a playing
    /// stream use restart so playback stops before old leases are returned.
    /// A publish already in flight can still arrive and will be pruned.
    pub fn advance(q: *Queues) u64 {
        const epoch = q.nextEpoch();
        q.discardPrevious(epoch);
        return epoch;
    }

    pub fn putVideo(q: *Queues, v: Video) !void {
        if (v.epoch != q.generation()) return error.StaleEpoch;
        try v.frame.validate();
        const ns = try v.frame.pts.nanoseconds();
        if (q.last_video) |p| if (p.epoch == v.epoch and p.ns > ns) return error.PresentationOrder;
        try q.video.put(v);
        q.last_video = .{ .epoch = v.epoch, .ns = ns };
    }

    /// Accept interleaved mono or stereo PCM of one format per generation.
    pub fn putAudio(q: *Queues, v: Audio) !void {
        if (v.epoch != q.generation()) return error.StaleEpoch;
        const b = v.block;
        _ = try b.frameCount();
        if (b.channels > 2) return error.UnsupportedPCM;
        const ns = try b.pts.nanoseconds();
        if (q.last_audio) |p| {
            if (p.epoch == v.epoch) {
                if (p.rate != b.sample_rate or p.channels != b.channels) return error.FormatChangeRequiresNewEpoch;
                if (p.ns > ns) return error.PresentationOrder;
            }
        }
        try q.audio.put(v);
        q.last_audio = .{ .epoch = v.epoch, .ns = ns, .rate = b.sample_rate, .channels = b.channels };
    }

    /// Call after all producers have joined. A concurrently running consumer
    /// must also have stopped. Releases queued decoder buffers exactly once.
    pub fn deinit(q: *Queues) void {
        while (q.video.pop()) |p| p.lease.release();
        while (q.audio.pop()) |p| p.lease.release();
    }
};

pub const VideoOutput = struct {
    buffer: pixels.Buffer = .{},
    frame: ?model.Frame = null,
    pts_ns: ?i64 = null,
    revision: u64 = 0,
    epoch: u64 = 0,

    pub fn deinit(v: *VideoOutput, a: std.mem.Allocator) void {
        v.buffer.deinit(a);
    }

    fn clear(v: *VideoOutput, epoch: u64) void {
        v.frame = null;
        v.pts_ns = null;
        v.epoch = epoch;
        v.revision +%= 1;
    }

    /// Run during Host.poll. Frames already superseded at this media time are
    /// released without conversion. Published BGRA remains valid until next poll.
    pub fn present(v: *VideoOutput, a: std.mem.Allocator, q: *Queues, at_ns: i64) !void {
        const epoch = q.generation();
        if (epoch != v.epoch) v.clear(epoch);
        q.video.prune(epoch);
        var candidate: ?Video = null;
        defer if (candidate) |c| c.lease.release();
        for (0..Queues.video_capacity) |_| {
            const next = q.video.peek() orelse break;
            if (next.epoch != epoch) {
                q.video.pop().?.lease.release();
                continue;
            }
            if (try next.frame.pts.nanoseconds() > at_ns) break;
            if (candidate) |old| old.lease.release();
            candidate = q.video.pop().?;
        }
        if (candidate) |c| {
            v.frame = try v.buffer.convert(a, c.frame, c.matrix, c.range);
            v.pts_ns = try c.frame.pts.nanoseconds();
            v.revision +%= 1;
        }
    }
};

pub const Sound = struct {
    paused: bool = false,
    muted: bool = false,
    volume: u8 = 100,
};

/// Consumer-side PCM scheduling. The Windows sink implements configure, write,
/// setPlaying, padding and close. Keeping this scheduler OS-independent also
/// lets sample-accurate overlap and gap handling run in host tests.
pub const AudioOutput = struct {
    pending: ?Audio = null,
    offset: usize = 0,
    epoch: u64 = 0,
    start_ns: ?i64 = null,
    rate: u32 = 0,
    channels: u8 = 0,
    submitted: u64 = 0,

    fn releasePending(s: *AudioOutput) void {
        const pending = s.pending;
        s.pending = null;
        s.offset = 0;
        if (pending) |p| p.lease.release();
    }

    pub fn reset(s: *AudioOutput, sink: anytype) void {
        // WASAPI keeps its COM apartment until the host closes the sink.
        if (@hasDecl(@TypeOf(sink.*), "resetStream")) sink.resetStream() else sink.close();
        s.releasePending();
        s.* = .{};
    }

    pub fn pump(s: *AudioOutput, q: *Queues, sink: anytype, sound: Sound) !void {
        const epoch = q.generation();
        if (s.epoch != epoch) {
            s.reset(sink);
            s.epoch = epoch;
        }
        q.audio.prune(epoch);
        if (sound.paused) {
            try sink.setPlaying(false);
            return;
        }
        const gain: u8 = if (sound.muted) 0 else @min(100, sound.volume);
        for (0..Queues.audio_capacity + 1) |_| {
            if (s.pending == null) s.pending = q.audio.pop();
            const packet = s.pending orelse break;
            if (packet.epoch != epoch) {
                s.releasePending();
                continue;
            }
            const b = packet.block;
            const pts = try b.pts.nanoseconds();
            const frames = b.samples.len / b.channels;
            if (s.start_ns == null) {
                try sink.configure(b.sample_rate, b.channels);
                s.start_ns = pts;
                s.rate = b.sample_rate;
                s.channels = b.channels;
            }
            std.debug.assert(s.rate == b.sample_rate and s.channels == b.channels);
            // Round to the nearest source sample when a container timestamp
            // cannot represent an exact PCM sample boundary.
            const offset_ns = @as(i128, pts) - s.start_ns.?;
            const packet_start = @divFloor(offset_ns * s.rate + std.time.ns_per_s / 2, std.time.ns_per_s);
            const delta = packet_start + s.offset - s.submitted;
            if (delta > 0) {
                const gap: usize = @intCast(@min(delta, std.math.maxInt(usize)));
                const wrote = try sink.write(null, gap, 0);
                s.submitted = try std.math.add(u64, s.submitted, wrote);
                if (wrote < gap) break;
            } else if (delta < 0) {
                s.offset += @as(usize, @intCast(@min(-delta, frames - s.offset)));
            }
            if (s.offset < frames) {
                const left = frames - s.offset;
                const wrote = try sink.write(b.samples[s.offset * b.channels ..], left, gain);
                s.submitted = try std.math.add(u64, s.submitted, wrote);
                s.offset += wrote;
                if (wrote < left) break;
            }
            s.releasePending();
        }
        if (s.submitted > 0) try sink.setPlaying(true);
    }

    /// Time consumed by the shared audio engine. It freezes when queued
    /// source samples run out. Acoustic latency downstream of the engine varies.
    pub fn positionNs(s: *const AudioOutput, sink: anytype) !?i64 {
        const start = s.start_ns orelse return null;
        const frames = s.submitted -| try sink.padding();
        const ns = @as(i128, start) + @divTrunc(@as(i128, frames) * std.time.ns_per_s, s.rate);
        return std.math.cast(i64, ns) orelse error.TimestampOutOfRange;
    }
};

/// Presentation-thread boundary for seek, stream replacement and window close.
/// Stop queued device audio before waiting for the next visible frame.
pub fn restart(q: *Queues, video: *VideoOutput, audio: *AudioOutput, sink: anytype) u64 {
    const epoch = q.nextEpoch();
    video.clear(epoch);
    audio.reset(sink);
    audio.epoch = epoch;
    q.discardPrevious(epoch);
    return epoch;
}
