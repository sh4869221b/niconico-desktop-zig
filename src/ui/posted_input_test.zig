//! Deliver each playback input on a separate turn of the Win32 message loop.
const std = @import("std");
const model = @import("model.zig");
const ui = @import("windows.zig");
const win = @import("winapi.zig");
const tw = @import("test_windows.zig");

const Input = union(enum) { seek: u64, pause: bool, mute: bool };
const Phase = enum { home, detail, first_open, pair, corrected, failed, stale, retried, retry_input, reopened, last_input, done };

fn ready(ticket: u64, position: u64, toggled: bool) model.Player {
    return .{ .ticket = ticket, .state = .ready, .duration_ms = 60_000, .position_ms = position, .paused = toggled, .muted = toggled };
}

fn postInputs(player: win.H, count: usize) void {
    const seek = tw.child(player, .seek);
    _ = win.SetFocus(seek);
    for (0..count) |_| {
        _ = win.PostMessageW(seek, 0x100, 0x27, 1); // WM_KEYDOWN, Right
        _ = win.PostMessageW(player, 0x111, @backingInt(ui.Id.pause), 0);
        _ = win.PostMessageW(player, 0x111, @backingInt(ui.Id.mute), 0);
    }
}

fn hasText(h: win.H, expected: win.Z) bool {
    var text: [32]u16 = undefined;
    const n = win.GetWindowTextW(h, &text, text.len);
    return n > 0 and std.mem.eql(u16, text[0..@intCast(n)], std.mem.span(expected));
}

const Probe = struct {
    deadline: u64,
    phase: Phase = .home,
    snap: model.Snapshot = .{},
    ticket: u64 = 0,
    opens: usize = 0,
    closes: usize = 0,
    log: [24]Input = undefined,
    count: usize = 0,
    in_poll: bool = false,
    invalid: bool = false,

    fn record(self: *Probe, input: Input) void {
        if (self.count == self.log.len) {
            self.invalid = true;
            return;
        }
        self.log[self.count] = input;
        self.count += 1;
        const p = self.snap.player;
        const player = tw.window(win.w("NiconicoDesktopZig.Player"));
        // Drawing and labels must still describe the last published snapshot,
        // including between the first and second toggle in a pair.
        if (p.state != .ready or p.ticket != self.ticket or
            win.SendMessageW(tw.child(player, .seek), 0x400, 0, 0) != @as(isize, @intCast(p.position_ms * 10000 / p.duration_ms)) or
            !hasText(tw.child(player, .pause), if (p.paused) win.w("再生") else win.w("一時停止")) or
            !hasText(tw.child(player, .mute), if (p.muted) win.w("ミュート解除") else win.w("ミュート"))) self.invalid = true;
    }

    fn dispatch(ctx: *anyopaque, action: model.Action) void {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (self.in_poll) self.invalid = true;
        switch (action) {
            .browse => |b| self.snap.page = .{ .ticket = b.ticket, .state = .ready, .video_id = if (b.route.kind == .video) "sm9" else "" },
            .open_player => |p| {
                self.opens += 1;
                if (p.ticket <= self.ticket) self.invalid = true;
                self.ticket = p.ticket;
                switch (self.opens) {
                    1 => self.snap.player = ready(p.ticket, 1000, false),
                    // Retain the failed ticket until a delayed old result has been exercised.
                    2 => if (!std.meta.eql(p.resume_from, @as(?model.Resume, .{ .position_ms = 20_000, .paused = true }))) {
                        self.invalid = true;
                    },
                    3 => self.snap.player = ready(p.ticket, 7000, true),
                    else => self.invalid = true,
                }
            },
            .close_player => self.closes += 1,
            .seek_ms => |v| self.record(.{ .seek = v }),
            .pause => |v| self.record(.{ .pause = v }),
            .mute => |v| self.record(.{ .mute = v }),
            else => {},
        }
    }

    fn poll(ctx: *anyopaque) model.Snapshot {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        self.in_poll = true;
        defer self.in_poll = false;
        const browser = tw.window(win.w("NiconicoDesktopZig.Browser")) orelse return self.snap;
        const player = tw.window(win.w("NiconicoDesktopZig.Player"));
        const seek_enabled = player != null and win.IsWindowEnabled(tw.child(player, .seek)) != 0;
        if (tw.GetTickCount64() >= self.deadline) {
            self.invalid = true;
            _ = win.PostMessageW(browser, 0x10, 0, 0);
            return self.snap;
        }
        switch (self.phase) {
            .home => {
                _ = win.SetWindowTextW(tw.child(browser, .query), win.w("sm9"));
                tw.click(browser, .search);
                self.phase = .detail;
            },
            .detail => if (self.snap.page.video_id.len != 0) {
                tw.click(browser, .play);
                self.phase = .first_open;
            },
            .first_open => if (self.opens == 1 and seek_enabled) {
                postInputs(player, 2);
                self.phase = .pair;
            },
            .pair => {
                if (self.count != 6) self.invalid = true;
                self.snap.player = ready(self.ticket, 20_000, true);
                postInputs(player, 1);
                self.phase = .corrected;
            },
            .corrected => {
                if (self.count != 9) self.invalid = true;
                self.snap.player.state = .failed;
                postInputs(player, 1);
                _ = win.PostMessageW(player, 0x111, @backingInt(ui.Id.retry), 0);
                self.phase = .failed;
            },
            .failed => {
                if (self.opens != 2 or self.count != 9) self.invalid = true;
                self.snap.player = ready(self.snap.player.ticket, 45_000, true);
                postInputs(player, 1);
                self.phase = .stale;
            },
            .stale => {
                if (self.count != 9) self.invalid = true;
                self.snap.player = ready(self.ticket, 3000, false);
                self.phase = .retried;
            },
            .retried => if (seek_enabled) {
                postInputs(player, 1);
                self.phase = .retry_input;
            },
            .retry_input => {
                if (self.count != 12) self.invalid = true;
                _ = win.PostMessageW(player, 0x10, 0, 0); // Destroy this player HWND.
                _ = win.PostMessageW(browser, 0x111, @backingInt(ui.Id.play), 0);
                self.phase = .reopened;
            },
            .reopened => if (self.opens == 3 and seek_enabled) {
                postInputs(player, 1);
                self.phase = .last_input;
            },
            .last_input => {
                self.phase = .done;
                _ = win.PostMessageW(browser, 0x10, 0, 0);
            },
            .done => {},
        }
        return self.snap;
    }
};

pub fn run() !void {
    var probe: Probe = .{ .deadline = tw.GetTickCount64() + 20_000 };
    try ui.run(.{ .context = &probe, .dispatch = Probe.dispatch, .poll = Probe.poll });
    std.debug.print("Posted playback inputs {any}\n", .{probe.log[0..probe.count]});
    try std.testing.expect(!probe.invalid and probe.phase == .done and probe.opens == 3 and probe.closes == 2);
    try std.testing.expectEqualSlices(Input, &.{
        .{ .seek = 6000 },  .{ .pause = true },  .{ .mute = true },
        .{ .seek = 11000 }, .{ .pause = false }, .{ .mute = false },
        .{ .seek = 25000 }, .{ .pause = false }, .{ .mute = false },
        .{ .seek = 8000 },  .{ .pause = true },  .{ .mute = true },
        .{ .seek = 12000 }, .{ .pause = false }, .{ .mute = false },
    }, probe.log[0..probe.count]);
}
