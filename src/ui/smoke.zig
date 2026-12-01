//! A deterministic Windows UI test. This host supplies synthetic frames and
//! catalog data; production hosts enter the exact same ui.run message loop.
const std = @import("std");
const win = @import("winapi.zig");
const windows = @import("windows.zig");
const model = @import("model.zig");
const pixels = @import("pixels.zig");
const media = @import("playback_contract");
const render = @import("render.zig");

const test_win = @import("test_windows.zig");
const GetTickCount64 = test_win.GetTickCount64;
const window = test_win.window;
const child = test_win.child;
const click = test_win.click;
const key = test_win.key;
const painted = test_win.painted;
const Counts = test_win.Counts;

const PaintProbe = struct {
    frame: model.Frame,
    stage: render.Stage = .{},
    presented: ?bool = null,

    const Proc = *const fn (win.H, u32, usize, isize, usize, usize) callconv(.winapi) isize;
    extern "comctl32" fn SetWindowSubclass(win.H, Proc, usize, usize) callconv(.winapi) i32;
    extern "comctl32" fn RemoveWindowSubclass(win.H, Proc, usize) callconv(.winapi) i32;
    extern "comctl32" fn DefSubclassProc(win.H, u32, usize, isize) callconv(.winapi) isize;

    fn handler(hwnd: win.H, msg: u32, wp: usize, lp: isize, _: usize, context: usize) callconv(.winapi) isize {
        if (msg != 0x000f) return DefSubclassProc(hwnd, msg, wp, lp);
        const probe: *PaintProbe = @ptrFromInt(context);
        probe.presented = probe.stage.paint(hwnd, .{ .frame = probe.frame }, null, false);
        return 0;
    }

    fn update(probe: *PaintProbe, hwnd: win.H, rect: win.Rect) !bool {
        probe.presented = null;
        if (win.InvalidateRect(hwnd, &rect, 0) == 0 or win.UpdateWindow(hwnd) == 0) return error.CouldNotUpdateStage;
        return probe.presented orelse error.MissingPaintMessage;
    }
};

fn checkPartialPaint(h: win.H, image: model.Frame) !void {
    var client: win.Rect = .{};
    if (win.GetClientRect(h, &client) == 0) return error.MissingStage;
    var narrow = image;
    narrow.width = 1;
    const region = (model.Rect{ .w = client.right, .h = client.bottom }).fit(narrow.width, narrow.height);
    if (region.x == 0 or region.w == 0) return error.ExpectedLetterbox;
    var probe: PaintProbe = .{ .frame = narrow };
    defer probe.stage.deinit();
    _ = win.UpdateWindow(h);
    if (PaintProbe.SetWindowSubclass(h, PaintProbe.handler, 1, @intFromPtr(&probe)) == 0) return error.CouldNotObservePaint;
    defer _ = win.InvalidateRect(h, null, 0);
    defer _ = PaintProbe.RemoveWindowSubclass(h, PaintProbe.handler, 1);
    if (try probe.update(h, .{ .right = 1, .bottom = 1 })) return error.LetterboxReportedAsPicture;
    const x = region.x + @divTrunc(region.w, 2);
    if (!try probe.update(h, .{ .left = x, .right = x + 1, .bottom = 1 })) return error.VisiblePictureNotReported;
}

const Phase = enum { home, tag, results, unavailable, masked, detail, player, hidden, minimized, paused, muted, seek, comment, fail_stream, retry, retried, reopened_detail, reused, closed, closing_browser, done };
const comments = [_]model.Comment{
    .{ .position_ms = 0, .text = "赤 TEST", .commands = &.{ "ue", "red", "big" } },
    .{ .position_ms = 8000, .text = "次の時刻", .author = .{ .id = "test-user" } },
};

const Harness = struct {
    phase: Phase = .home,
    deadline: u64,
    snap: model.Snapshot = .{},
    frame: model.Frame,
    frame_bytes: []u8,
    cards: [3]model.Card = .{
        .{ .title = "検索で見つかった動画", .subtitle = "2026-01-01", .target = .{ .kind = .video, .key = "sm9" } },
        .{ .title = "利用できない動画" },
        .{ .title = "サムネイルの表示制限", .target = .{ .kind = .video, .key = "sm11" }, .masked = true },
    },
    original_player: win.H = null,
    opens: u32 = 0,
    closes: u32 = 0,
    keyword_seen: bool = false,
    tag_seen: bool = false,
    polling: bool = false,
    presenting: bool = false,
    mutes: u32 = 0,
    minimized_at: u64 = 0,
    minimized_intervals: u8 = 0,
    minimized_samples: [7]u64 = @splat(0),
    median_minimized_ms: u64 = 0,
    failed_ticket: u64 = 0,
    failed_seek_pixels: ?usize = null,
    counts: Counts = .{},
    failed: bool = false,

    fn step(self: *Harness, to: Phase) void {
        self.phase = to;
        self.deadline = GetTickCount64() + 10000;
    }

    fn poll(raw: *anyopaque) model.Snapshot {
        const self: *Harness = @ptrCast(@alignCast(raw));
        if (self.polling) {
            self.failed = true;
            return self.snap;
        }
        self.polling = true;
        defer self.polling = false;
        const browser = window(win.w("NiconicoDesktopZig.Browser")) orelse return self.snap;
        if (self.failed) {
            _ = win.PostMessageW(browser, 0x10, 0, 0);
            return self.snap;
        }
        if (GetTickCount64() > self.deadline) {
            std.debug.print("UI smoke timed out at {s}, playback {d} ms\n", .{ @tagName(self.phase), self.snap.player.position_ms });
            self.failed = true;
            _ = win.PostMessageW(browser, 0x10, 0, 0);
            return self.snap;
        }
        const play = window(win.w("NiconicoDesktopZig.Player"));
        switch (self.phase) {
            .home => {
                _ = win.SendMessageW(browser, 0x113, 1, 0); // Nested WM_TIMER while the host owns the snapshot.
                _ = win.SetWindowTextW(child(browser, .query), win.w("superseded"));
                _ = win.SendMessageW(browser, 0x111, @backingInt(windows.Id.tag), 0);
                _ = win.SetWindowTextW(child(browser, .query), win.w("SM9"));
                _ = win.SendMessageW(browser, 0x111, @backingInt(windows.Id.tag), 0);
                _ = win.SetWindowTextW(child(browser, .query), win.w(""));
                self.step(.tag);
            },
            .tag => if (self.tag_seen) {
                _ = win.SetWindowTextW(child(browser, .query), win.w("初音ミク"));
                key(child(browser, .query), 0x0d);
                self.step(.results);
            },
            .results => if (self.keyword_seen and win.SendMessageW(child(browser, .items), 0x18b, 0, 0) == self.cards.len) {
                const list = child(browser, .items);
                _ = win.SendMessageW(list, 0x186, 0, 0);
                key(list, 0x28);
                self.step(.unavailable);
            },
            .unavailable => if (win.SendMessageW(child(browser, .items), 0x188, 0, 0) == 1) {
                if (win.IsWindowEnabled(child(browser, .details)) != 0 or win.IsWindowEnabled(child(browser, .play)) != 0) self.failed = true;
                key(child(browser, .items), 0x0d);
                key(child(browser, .items), 0x28);
                self.step(.masked);
            },
            .masked => if (win.SendMessageW(child(browser, .items), 0x188, 0, 0) == 2) {
                const list = child(browser, .items);
                const counts = painted(list) catch return self.snap;
                if (counts.video != 0) self.failed = true;
                key(list, 0x24);
                key(list, 0x0d);
                self.step(.detail);
            },
            .detail => if (std.mem.eql(u8, self.snap.page.video_id, "sm9") and win.IsWindowEnabled(child(browser, .play)) != 0) {
                click(browser, .play);
                self.step(.player);
            },
            .player => if (play != null and self.opens == 1 and win.SendMessageW(child(play, .comments), 0x18b, 0, 0) == 2) {
                self.original_player = play;
                const counts = painted(child(play, .stage)) catch return self.snap;
                if (counts.video > 100 and counts.red > 5) {
                    self.counts = counts;
                    // Host.poll can immediately recycle the last published image.
                    const saved = self.frame_bytes[0..36].*;
                    @memset(self.frame_bytes, 0);
                    const stage = child(play, .stage);
                    _ = win.InvalidateRect(stage, null, 0);
                    const nested = painted(stage) catch Counts{};
                    @memcpy(self.frame_bytes, &saved);
                    if (nested.video == 0) self.failed = true;
                    checkPartialPaint(stage, self.frame) catch |err| {
                        std.debug.print("Partial paint failed: {s}\n", .{@errorName(err)});
                        self.failed = true;
                    };
                    click(play, .danmaku);
                    self.step(.hidden);
                }
            },
            .hidden => {
                const counts = painted(child(play, .stage)) catch return self.snap;
                if (counts.video > 100 and counts.red == 0) {
                    _ = win.ShowWindow(play, 6);
                    self.minimized_at = GetTickCount64();
                    self.step(.minimized);
                }
            },
            .minimized => {
                const now = GetTickCount64();
                // The first timer can already be queued when the window is minimized.
                if (self.minimized_intervals != 0) self.minimized_samples[self.minimized_intervals - 1] = now - self.minimized_at;
                self.minimized_at = now;
                self.minimized_intervals += 1;
                if (self.minimized_intervals == self.minimized_samples.len + 1) {
                    std.mem.sort(u64, &self.minimized_samples, {}, std.sort.asc(u64));
                    self.median_minimized_ms = self.minimized_samples[self.minimized_samples.len / 2];
                    if (win.IsIconic(play) == 0 or self.median_minimized_ms >= 100) self.failed = true;
                    _ = win.ShowWindow(play, 9);
                    key(child(play, .stage), 0x20);
                    self.step(.paused);
                }
            },
            .paused => if (self.snap.player.paused) {
                key(child(play, .stage), 'M');
                self.step(.muted);
            },
            .muted => if (self.snap.player.muted) {
                key(child(play, .seek), 0x27);
                self.step(.seek);
            },
            .seek => if (self.snap.player.paused and self.snap.player.position_ms == 6234) {
                key(child(play, .comments), 0x28);
                key(child(play, .comments), 0x0d);
                self.step(.comment);
            },
            .comment => if (self.snap.player.paused and self.snap.player.position_ms == 8000) {
                self.step(.fail_stream);
            },
            .fail_stream => {
                self.failed_ticket = self.snap.player.ticket;
                // The decoder failed before replacing the picture from the previous position.
                self.snap.player.state = .failed;
                self.snap.player.revision += 1;
                self.step(.retry);
            },
            .retry => if (win.IsWindowVisible(child(play, .retry)) != 0) {
                const counts = painted(child(play, .stage)) catch return self.snap;
                self.failed_seek_pixels = counts.video;
                if (counts.video != 0) return self.snap;
                click(play, .retry);
                self.step(.retried);
            },
            .retried => if (self.opens == 2 and self.snap.player.ticket != self.failed_ticket and self.snap.player.paused and self.snap.player.position_ms == 8000) {
                _ = win.SetWindowTextW(child(browser, .query), win.w("SM10"));
                click(browser, .search);
                self.step(.reopened_detail);
            },
            .reopened_detail => if (std.mem.eql(u8, self.snap.page.video_id, "sm10")) {
                click(browser, .play);
                self.step(.reused);
            },
            .reused => {}, // The presentation callback closes the reused player.
            .closed => if (play == null and self.closes == 1 and win.IsWindowVisible(browser) != 0) {
                click(browser, .play);
                self.step(.closing_browser);
            },
            .closing_browser => if (play != null and self.opens == 5) {
                self.step(.done);
                _ = win.SendMessageW(browser, 0x10, 0, 0);
                if (self.closes != 1) self.failed = true;
            },
            .done => {},
        }
        return self.snap;
    }

    fn presented(raw: *anyopaque, ticket: u64, _: u64) void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        if (self.polling or self.presenting) self.failed = true;
        if (self.phase != .reused or self.opens != 3 or ticket != self.snap.player.ticket) return;
        self.presenting = true;
        defer self.presenting = false;
        const play = window(win.w("NiconicoDesktopZig.Player"));
        if (play == null or play != self.original_player) self.failed = true;
        self.step(.closed);
        // The close supersedes this queued mute for the old ticket. The host
        // must not be reentered by either command while presenting a frame.
        _ = win.SendMessageW(play, 0x111, @backingInt(windows.Id.mute), 0);
        _ = win.SendMessageW(play, 0x10, 0, 0);
        if (self.closes != 0) self.failed = true;
    }

    fn dispatch(raw: *anyopaque, command: model.Action) void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        if (self.polling or self.presenting) self.failed = true;
        switch (command) {
            .browse => |b| {
                self.snap.page = .{ .ticket = b.ticket, .revision = 1, .state = .ready };
                switch (b.route.kind) {
                    .tag => {
                        self.tag_seen = std.mem.eql(u8, b.route.key, "SM9");
                        if (!self.tag_seen) self.failed = true;
                    },
                    .keyword => {
                        self.keyword_seen = std.mem.eql(u8, b.route.key, "初音ミク");
                        self.snap.page.title = "検索結果";
                        self.snap.page.items = &self.cards;
                    },
                    .video => {
                        self.snap.page.title = "動画の詳細";
                        self.snap.page.video_id = if (std.mem.eql(u8, b.route.key, "sm10")) "sm10" else "sm9";
                    },
                    else => {},
                }
            },
            .open_player => |p| {
                self.opens += 1;
                if (self.phase == .closing_browser and self.opens == 4) {
                    // The nested open frees the UI's previous video ID before
                    // the outer host callback finishes reading its argument.
                    const browser = window(win.w("NiconicoDesktopZig.Browser"));
                    _ = win.SendMessageW(browser, 0x111, @backingInt(windows.Id.play), 0);
                    if (self.opens != 4 or !std.mem.eql(u8, p.video_id, "sm10")) self.failed = true;
                }
                self.snap.player = .{
                    .ticket = p.ticket,
                    .revision = 1,
                    .frame_revision = 1,
                    .state = .ready,
                    .title = "テスト動画",
                    .frame = self.frame,
                    .comments = &comments,
                    .position_ms = 1234,
                    .duration_ms = 12000,
                };
                if (p.resume_from) |from| {
                    if (self.phase != .retried or !std.mem.eql(u8, p.video_id, "sm9")) self.failed = true;
                    self.snap.player.position_ms = from.position_ms;
                    self.snap.player.paused = from.paused;
                }
            },
            .close_player => {
                self.closes += 1;
                self.snap.player = .{};
            },
            .mute => |set| {
                self.mutes += 1;
                self.snap.player.muted = set;
            },
            .pause => |set| self.snap.player.paused = set,
            .seek_ms => |ms| {
                // Force a repaint between accepting the seek and publishing the
                // new frame. The previous picture must already be gone.
                const h = window(win.w("NiconicoDesktopZig.Player"));
                const stage = child(h, .stage);
                _ = win.InvalidateRect(stage, null, 0);
                const counts = painted(stage) catch {
                    self.failed = true;
                    return;
                };
                if (counts.video != 0) self.failed = true;
                self.snap.player.position_ms = ms;
                if (self.phase != .comment) self.snap.player.frame_revision += 1;
            },
            else => {},
        }
    }
};

pub fn main() !void {
    // Limited-range BT.601 blue, with odd dimensions and padded Y/U planes.
    const y = [_]u8{ 41, 41, 41, 0, 41, 41, 41, 0, 41, 41, 41 };
    const u = [_]u8{ 240, 240, 0, 240, 240 };
    const v = [_]u8{ 110, 110, 110, 110 };
    const frame: media.VideoFrame = .{
        .pts = .{ .ticks = 0, .timescale = 1 },
        .width = 3,
        .height = 3,
        .y = .{ .bytes = &y, .stride = 4 },
        .u = .{ .bytes = &u, .stride = 3 },
        .v = .{ .bytes = &v, .stride = 2 },
    };
    var buffer: pixels.Buffer = .{};
    defer buffer.deinit(std.heap.page_allocator);
    const image = try buffer.convert(std.heap.page_allocator, frame, .bt601, .limited);
    var harness: Harness = .{ .deadline = GetTickCount64() + 15000, .frame = image, .frame_bytes = buffer.pixels.items };
    harness.cards[2].thumbnail = harness.frame;
    try windows.run(.{ .context = &harness, .dispatch = Harness.dispatch, .poll = Harness.poll, .on_presented = Harness.presented });
    if (harness.failed or harness.phase != .done or harness.closes != 2 or harness.mutes != 1 or harness.failed_seek_pixels != 0) {
        std.debug.print("UI smoke failed at {s}, opens {d}, closes {d}, median minimized poll {d} ms.\n", .{
            @tagName(harness.phase), harness.opens, harness.closes, harness.median_minimized_ms,
        });
        return error.UISmokeFailed;
    }
    std.debug.print("UI smoke passed. Blue frame pixels {d}, red comment pixels {d}, stale pixels after failed seek {d}, opens {d}, closes {d}, median minimized poll {d} ms.\n", .{
        harness.counts.video, harness.counts.red, harness.failed_seek_pixels.?, harness.opens, harness.closes, harness.median_minimized_ms,
    });
}
