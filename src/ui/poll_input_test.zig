//! Send native controls' input synchronously from Host.poll, while the UI's
//! previous borrowed snapshot has already expired.
const std = @import("std");
const model = @import("model.zig");
const ui = @import("windows.zig");
const win = @import("winapi.zig");
const tw = @import("test_windows.zig");

fn button(h: win.H, id: ui.Id) void {
    _ = win.SendMessageW(h, 0x111, @backingInt(id), 0);
}

fn slider(h: win.H, id: ui.Id, value: i32, notification: u16) void {
    const control = tw.child(h, id);
    _ = win.SendMessageW(control, 0x405, 1, value); // TBM_SETPOS
    _ = win.SendMessageW(h, 0x114, notification, win.pointer(control));
}

const Phase = enum { home, detail, controls, ready_results, loading_result, mismatch, failed_result, replacing, done };
const Probe = struct {
    phase: Phase = .home,
    deadline: u64,
    snap: model.Snapshot = .{},
    ticket: u64 = 0,
    opens: u32 = 0,
    closes: u32 = 0,
    paused: ?bool = null,
    muted: ?bool = null,
    sought: ?u64 = null,
    volume: ?u8 = null,
    inputs: u32 = 0,
    in_poll: bool = false,
    failed: bool = false,

    fn controls(h: win.H) void {
        button(h, .pause);
        button(h, .mute);
        slider(h, .seek, 2500, 5); // thumb drag, then release at a new position
        slider(h, .seek, 5000, 4);
        slider(h, .seek, 5000, 8); // end must not commit twice
        slider(h, .volume, 73, 4);
        button(h, .retry);
    }

    fn dispatch(ctx: *anyopaque, request: model.Action) void {
        const s: *Probe = @ptrCast(@alignCast(ctx));
        if (s.in_poll) s.failed = true;
        switch (request) {
            .browse => |b| {
                s.snap.page = .{ .ticket = b.ticket, .state = .ready };
                if (b.route.kind == .video) s.snap.page.video_id = "sm9";
            },
            .open_player => |p| {
                s.opens += 1;
                if (s.opens == 2 and (s.phase != .failed_result or p.resume_from == null)) s.failed = true;
                s.ticket = p.ticket;
                s.snap.player = .{ .ticket = p.ticket, .state = .ready, .duration_ms = 10000 };
            },
            .close_player => s.closes += 1,
            .pause, .mute, .seek_ms, .volume => {
                s.inputs += 1;
                switch (request) {
                    .pause => |x| s.paused = x,
                    .mute => |x| s.muted = x,
                    .seek_ms => |x| s.sought = x,
                    .volume => |x| s.volume = x,
                    else => unreachable,
                }
            },
            else => {},
        }
    }

    fn poll(ctx: *anyopaque) model.Snapshot {
        const s: *Probe = @ptrCast(@alignCast(ctx));
        s.in_poll = true;
        defer s.in_poll = false;
        const browser = tw.window(win.w("NiconicoDesktopZig.Browser")) orelse return s.snap;
        const player = tw.window(win.w("NiconicoDesktopZig.Player"));
        if (s.failed or tw.GetTickCount64() >= s.deadline) {
            s.failed = true;
            _ = win.PostMessageW(browser, 0x10, 0, 0);
            return s.snap;
        }
        switch (s.phase) {
            .home => {
                _ = win.SetWindowTextW(tw.child(browser, .query), win.w("sm9"));
                tw.click(browser, .search);
                s.phase = .detail;
            },
            .detail => if (s.snap.page.video_id.len != 0) {
                tw.click(browser, .play);
                s.phase = .controls;
            },
            .controls => if (s.opens == 1 and win.IsWindowEnabled(tw.child(player, .seek)) != 0) {
                controls(player);
                // These values first become available when the poll returns.
                s.snap.player.paused = true;
                s.snap.player.muted = true;
                s.snap.player.duration_ms = 80000;
                s.phase = .ready_results;
            },
            .ready_results => {
                if (s.inputs != 4 or s.paused != false or s.muted != false or s.sought != 40000 or s.volume != 73) {
                    s.failed = true;
                    return s.snap;
                }
                controls(player);
                button(player, .pause);
                s.snap.player.state = .loading;
                s.snap.player.paused = false;
                s.phase = .loading_result;
            },
            .loading_result => {
                // Only the two toggles apply while loading; they cancel out.
                if (s.inputs != 6 or s.paused != false) s.failed = true;
                controls(player);
                s.snap.player.ticket = s.ticket + 100;
                s.phase = .mismatch;
            },
            .mismatch => {
                if (s.inputs != 6 or s.opens != 1) s.failed = true;
                controls(player);
                s.snap.player = .{ .ticket = s.ticket, .state = .failed };
                s.phase = .failed_result;
            },
            .failed_result => {
                if (s.inputs != 6 or s.opens != 2) s.failed = true;
                controls(player);
                // The same HWND now belongs to a different player ticket.
                button(browser, .play);
                s.phase = .replacing;
            },
            .replacing => {
                if (s.inputs != 6 or s.opens != 3) s.failed = true;
                s.phase = .done;
                _ = win.PostMessageW(browser, 0x10, 0, 0);
            },
            .done => {},
        }
        return s.snap;
    }
};

pub fn run() !void {
    var s: Probe = .{ .deadline = tw.GetTickCount64() + 20000 };
    try ui.run(.{ .context = &s, .dispatch = Probe.dispatch, .poll = Probe.poll });
    if (s.failed or s.phase != .done or s.closes != 1) {
        std.debug.print("Poll input failed at {s}: events {d}, pause {any}, mute {any}, seek {any}, volume {any}, opens {d}, closes {d}.\n", .{
            @tagName(s.phase), s.inputs, s.paused, s.muted, s.sought, s.volume, s.opens, s.closes,
        });
        return error.PollInputFailed;
    }
    std.debug.print("Poll input passed: resumed, unmuted, sought to 40000 ms, volume 73, stale inputs discarded and retry reopened.\n", .{});
}
