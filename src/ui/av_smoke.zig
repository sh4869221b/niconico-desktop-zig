//! Plays a two-second synthetic stereo tone and two solid frames. The fixture
//! producer is a real decoder-side thread; the UI and WASAPI consumer share
//! no mutable frame/sample buffers with it.
const std = @import("std");
const media = @import("playback_contract");
const win = @import("winapi.zig");
const ui = @import("windows.zig");
const model = @import("model.zig");
const output = @import("output.zig");
const wasapi = @import("wasapi.zig");
const tw = @import("test_windows.zig");
const capture = @import("capture_sink.zig");
const a = std.heap.page_allocator;
const rate = 48_000;
const block_frames = 960;
const blocks = 100;
const total = block_frames * blocks;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

const Pcm = struct {
    released: *std.atomic.Value(u32),
    samples: [block_frames * 2]i16,

    fn recycle(ctx: *anyopaque) void {
        const p: *Pcm = @ptrCast(@alignCast(ctx));
        _ = p.released.fetchAdd(1, .monotonic);
        a.destroy(p);
    }
};

fn picture(epoch: u64, time_ms: i64, comptime red: bool) output.Video {
    const planes = struct {
        const y: [16 * 9]u8 = @splat(if (red) 81 else 41);
        const u: [8 * 5]u8 = @splat(if (red) 90 else 240);
        const v: [8 * 5]u8 = @splat(if (red) 240 else 110);
    };
    return .{
        .epoch = epoch,
        .lease = .static_storage,
        .matrix = .bt601,
        .range = .limited,
        .frame = .{
            .pts = .{ .ticks = time_ms, .timescale = 1000 },
            .width = 16,
            .height = 9,
            .y = .{ .bytes = &planes.y, .stride = 16 },
            .u = .{ .bytes = &planes.u, .stride = 8 },
            .v = .{ .bytes = &planes.v, .stride = 8 },
        },
    };
}

fn makeSource(t: anytype, epoch: u64) void {
    produce(t, epoch) catch |err| {
        std.debug.print("Synthetic producer failed: {s}\n", .{@errorName(err)});
        t.producer_failed.store(true, .release);
    };
}

fn produce(t: anytype, epoch: u64) !void {
    try t.queues.putVideo(picture(epoch, 0, false));
    try t.queues.putVideo(picture(epoch, 900, true));
    for (0..blocks) |i| {
        const p = try a.create(Pcm);
        p.released = &t.released;
        var owned = true;
        defer if (owned) Pcm.recycle(p);
        for (0..block_frames) |j| {
            const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i * block_frames + j)) / rate;
            p.samples[j * 2] = @intFromFloat(@round(8000 * @sin(440 * phase)));
            p.samples[j * 2 + 1] = @intFromFloat(@round(6000 * @sin(880 * phase)));
        }
        const block: media.AudioBlock = .{
            .pts = .{ .ticks = @intCast(i * block_frames), .timescale = rate },
            .sample_rate = rate,
            .channels = 2,
            .samples = &p.samples,
        };
        while (!t.stop.load(.acquire)) {
            t.queues.putAudio(.{ .epoch = epoch, .block = block, .lease = .{ .owned = .{ .context = p, .on_release = Pcm.recycle } } }) catch |err| switch (err) {
                error.QueueFull => {
                    _ = t.backpressure.fetchAdd(1, .monotonic);
                    Sleep(1);
                    continue;
                },
                error.StaleEpoch => return,
                else => return err,
            };
            owned = false;
            break;
        }
        if (owned) return;
    }
}

const Phase = enum { home, detail, opening, playing, done };
fn Harness(comptime Sink: type) type {
    return struct {
        const Test = @This();
        phase: Phase = .home,
        deadline: u64,
        snap: model.Snapshot = .{},
        queues: output.Queues = .{},
        video: output.VideoOutput = .{},
        audio: output.AudioOutput = .{},
        sink: *Sink,
        thread: ?std.Thread = null,
        stop: std.atomic.Value(bool) = .init(false),
        producer_failed: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(u32) = .init(0),
        backpressure: std.atomic.Value(u32) = .init(0),
        presentations: u64 = 0,
        checked: u64 = 0,
        blue: usize = 0,
        red: usize = 0,
        end_ns: i64 = 0,
        endpoint_capacity: u32 = 0,
        submitted: u64 = 0,
        failed: bool = false,

        fn presented(ctx: *anyopaque, ticket: u64, revision: u64) void {
            const t: *Test = @ptrCast(@alignCast(ctx));
            if (ticket == t.snap.player.ticket and revision == t.video.revision) t.presentations += 1;
        }

        fn dispatch(ctx: *anyopaque, command: model.Action) void {
            const t: *Test = @ptrCast(@alignCast(ctx));
            switch (command) {
                .browse => |b| {
                    t.snap.page = .{ .ticket = b.ticket, .state = .ready };
                    if (b.route.kind == .video) t.snap.page.video_id = "sm9";
                },
                .open_player => |p| {
                    if (t.thread != null) return;
                    t.snap.player = .{ .ticket = p.ticket, .state = .loading, .title = "映像・ステレオ音声テスト", .duration_ms = 2000 };
                    t.phase = .playing;
                    const epoch = output.restart(&t.queues, &t.video, &t.audio, t.sink);
                    t.thread = std.Thread.spawn(.{}, makeSource, .{ t, epoch }) catch {
                        t.failed = true;
                        return;
                    };
                },
                .close_player => {
                    t.stop.store(true, .release);
                    _ = output.restart(&t.queues, &t.video, &t.audio, t.sink);
                },
                else => {},
            }
        }

        fn poll(ctx: *anyopaque) model.Snapshot {
            const t: *Test = @ptrCast(@alignCast(ctx));
            const browser = tw.window(win.w("NiconicoDesktopZig.Browser")) orelse return t.snap;
            if (tw.GetTickCount64() > t.deadline or t.producer_failed.load(.acquire)) t.failed = true;
            if (t.failed) {
                _ = win.PostMessageW(browser, 0x10, 0, 0);
                return t.snap;
            }
            switch (t.phase) {
                .home => {
                    _ = win.SetWindowTextW(tw.child(browser, .query), win.w("sm9"));
                    tw.click(browser, .search);
                    t.phase = .detail;
                },
                .detail => if (t.snap.page.video_id.len > 0 and win.IsWindowEnabled(tw.child(browser, .play)) != 0) {
                    tw.click(browser, .play);
                    t.phase = .opening;
                },
                .playing => t.tick(browser) catch |err| {
                    std.debug.print("Presentation failed: {s}\n", .{@errorName(err)});
                    if (Sink == wasapi.Sink) std.debug.print("WASAPI HRESULT 0x{x}\n", .{@as(u32, @bitCast(t.sink.last_hresult))});
                    t.failed = true;
                },
                else => {},
            }
            return t.snap;
        }

        fn tick(t: *Test, browser: win.H) !void {
            if (t.presentations > 0) {
                if (t.checked != t.presentations) {
                    const player = tw.window(win.w("NiconicoDesktopZig.Player"));
                    const pixels = try tw.painted(tw.child(player, .stage));
                    t.blue = @max(t.blue, pixels.video);
                    t.red = @max(t.red, pixels.red);
                    t.checked = t.presentations;
                }
                try t.audio.pump(&t.queues, t.sink, .{});
            }
            const ns = try t.audio.positionNs(t.sink) orelse 0;
            try t.video.present(a, &t.queues, ns);
            const p = &t.snap.player;
            p.frame = t.video.frame;
            p.frame_revision = t.video.revision;
            p.position_ms = @intCast(@divFloor(ns, std.time.ns_per_ms));
            if (p.frame != null) p.state = .ready;
            t.end_ns = ns;
            t.submitted = t.audio.submitted;
            if (Sink == wasapi.Sink) t.endpoint_capacity = t.sink.capacity;
            if (ns >= 2 * std.time.ns_per_s and t.audio.submitted == total and t.released.load(.acquire) == blocks and t.blue > 100 and t.red > 100) {
                t.phase = .done;
                _ = win.PostMessageW(browser, 0x10, 0, 0);
            }
        }
    };
}

fn runFixture(comptime Sink: type, sink: *Sink) !void {
    const Test = Harness(Sink);
    var t: Test = .{ .sink = sink, .deadline = tw.GetTickCount64() + 30_000 };
    defer {
        t.stop.store(true, .release);
        if (t.thread) |thread| thread.join();
        t.audio.reset(t.sink);
        t.video.deinit(a);
        t.queues.deinit();
    }
    try ui.run(.{ .context = &t, .dispatch = Test.dispatch, .poll = Test.poll, .on_presented = Test.presented });
    if (t.failed or t.phase != .done) {
        std.debug.print("A/V smoke failed at {s}. Presented {d}, engine clock {d} ns.\n", .{ @tagName(t.phase), t.presentations, t.end_ns });
        return error.AVSmokeFailed;
    }
    if (Sink == wasapi.Sink) {
        std.debug.print("WASAPI render passed, endpoint capacity {d} frames.\n", .{t.endpoint_capacity});
    } else {
        std.debug.print("Headless Win32 PCM capture passed.\n", .{});
    }
    std.debug.print("Blue {d}, red {d}, blits {d}. PCM {d} frames, clock {d} ns, leases {d}, queue-full retries {d}.\n", .{
        t.blue, t.red, t.presentations, t.submitted, t.end_ns, t.released.load(.monotonic), t.backpressure.load(.monotonic),
    });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 3 and std.mem.eql(u8, args[1], "--capture-pcm")) {
        const samples = try a.alloc(i16, total * 2);
        defer a.free(samples);
        var sink: capture.Sink = .{ .samples = samples };
        try runFixture(capture.Sink, &sink);
        if (sink.written != samples.len) return error.IncompleteCapture;
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = std.mem.sliceAsBytes(samples) });
        return;
    }
    const hosted = args.len == 2 and std.mem.eql(u8, args[1], "--hosted-endpoint");
    if (!hosted and args.len != 1) return error.UnexpectedArguments;
    var sink: wasapi.Sink = .{};
    defer sink.close();
    if (hosted) {
        sink.configure(rate, 2) catch |err| {
            std.debug.print("WASAPI preflight: {s} (HRESULT 0x{x})\n", .{ @errorName(err), @as(u32, @bitCast(sink.last_hresult)) });
            if (err == error.NoAudioEndpoint) {
                sink.close();
                std.process.exit(77);
            }
            return err;
        };
    }
    try runFixture(wasapi.Sink, &sink);
}
