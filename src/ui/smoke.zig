//! A deterministic Windows UI test. This host supplies synthetic frames and
//! catalog data; production hosts enter the exact same ui.run message loop.
const std = @import("std");
const win = @import("winapi.zig");
const windows = @import("windows.zig");
const model = @import("model.zig");
const pixels = @import("pixels.zig");
const media = @import("playback_contract");

const test_win = @import("test_windows.zig");
const GetTickCount64 = test_win.GetTickCount64;
const window = test_win.window;
const child = test_win.child;
const click = test_win.click;
const key = test_win.key;
const painted = test_win.painted;
const Counts = test_win.Counts;

const Phase = enum { home, tag, results, unavailable, masked, detail, player, hidden, paused, muted, seek, comment, reopened_detail, reused, closed, done };
const comments = [_]model.Comment{
    .{ .position_ms = 0, .text = "赤 TEST", .commands = &.{ "ue", "red", "big" } },
    .{ .position_ms = 8000, .text = "次の時刻", .author = .{ .id = "test-user" } },
};

const Harness = struct {
    phase: Phase = .home,
    deadline: u64,
    snap: model.Snapshot = .{},
    frame: model.Frame,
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
    counts: Counts = .{},
    failed: bool = false,

    fn step(self: *Harness, to: Phase) void {
        self.phase = to;
        self.deadline = GetTickCount64() + 10000;
    }

    fn poll(raw: *anyopaque) model.Snapshot {
        const self: *Harness = @ptrCast(@alignCast(raw));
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
                _ = win.SetWindowTextW(child(browser, .query), win.w("SM9"));
                click(browser, .tag);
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
                    click(play, .danmaku);
                    self.step(.hidden);
                }
            },
            .hidden => {
                const counts = painted(child(play, .stage)) catch return self.snap;
                if (counts.video > 100 and counts.red == 0) {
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
                _ = win.SetWindowTextW(child(browser, .query), win.w("SM10"));
                click(browser, .search);
                self.step(.reopened_detail);
            },
            .reopened_detail => if (std.mem.eql(u8, self.snap.page.video_id, "sm10")) {
                click(browser, .play);
                self.step(.reused);
            },
            .reused => if (self.opens == 2 and play != null and play == self.original_player) {
                _ = win.PostMessageW(play, 0x10, 0, 0);
                self.step(.closed);
            },
            .closed => if (play == null and self.closes == 1 and win.IsWindowVisible(browser) != 0) {
                _ = win.PostMessageW(browser, 0x10, 0, 0);
                self.step(.done);
            },
            .done => {},
        }
        return self.snap;
    }

    fn dispatch(raw: *anyopaque, command: model.Action) void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        switch (command) {
            .browse => |b| {
                self.snap.page = .{ .ticket = b.ticket, .revision = 1, .state = .ready };
                switch (b.route.kind) {
                    .tag => self.tag_seen = std.mem.eql(u8, b.route.key, "SM9"),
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
            },
            .close_player => {
                self.closes += 1;
                self.snap.player = .{};
            },
            .mute => |set| self.snap.player.muted = set,
            .pause => |set| self.snap.player.paused = set,
            .seek_ms => |ms| self.snap.player.position_ms = ms,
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
    var harness: Harness = .{ .deadline = GetTickCount64() + 15000, .frame = try buffer.convert(std.heap.page_allocator, frame, .bt601, .limited) };
    harness.cards[2].thumbnail = harness.frame;
    try windows.run(.{ .context = &harness, .dispatch = Harness.dispatch, .poll = Harness.poll });
    if (harness.failed or harness.phase != .done) return error.UISmokeFailed;
    std.debug.print("UI smoke passed. Blue frame pixels {d}, red comment pixels {d}, opens {d}, closes {d}.\n", .{
        harness.counts.video, harness.counts.red, harness.opens, harness.closes,
    });
}
