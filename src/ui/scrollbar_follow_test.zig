//! Exercise the comment list's nonclient scrollbar through the desktop message loop.
const std = @import("std");
const model = @import("model.zig");
const ui = @import("windows.zig");
const win = @import("winapi.zig");
const tw = @import("test_windows.zig");

const comments = blk: {
    var result: [80]model.Comment = undefined;
    for (&result, 0..) |*entry, i| entry.* = .{ .position_ms = i * 1000, .text = "Synthetic comment" };
    break :blk result;
};

const ScrollBarInfo = extern struct {
    size: u32 = @sizeOf(ScrollBarInfo),
    rect: win.Rect = .{},
    line_button: i32 = 0,
    thumb_top: i32 = 0,
    thumb_bottom: i32 = 0,
    reserved: i32 = 0,
    state: [6]u32 = @splat(0),
};
extern "user32" fn GetScrollBarInfo(win.H, i32, *ScrollBarInfo) callconv(.winapi) i32;
const SubclassProc = *const fn (win.H, u32, usize, isize, usize, usize) callconv(.winapi) isize;
extern "comctl32" fn SetWindowSubclass(win.H, SubclassProc, usize, usize) callconv(.winapi) i32;
extern "comctl32" fn RemoveWindowSubclass(win.H, SubclassProc, usize) callconv(.winapi) i32;
extern "comctl32" fn DefSubclassProc(win.H, u32, usize, isize) callconv(.winapi) isize;

const nc_button_down = 0x00a1;
const ht_vscroll = 7;

fn topRow(list: win.H) isize {
    return win.SendMessageW(list, 0x18e, 0, 0); // LB_GETTOPINDEX
}

const Probe = struct {
    phase: enum { home, detail, rows, waiting_for_press, advancing, done } = .home,
    deadline: u64,
    snap: model.Snapshot = .{},
    follow: bool = true,
    manual_notifications: usize = 0,
    press: isize = 0,
    manual_top: ?isize = null,
    result: anyerror!void = error.ScrollbarTestDidNotRun,

    fn dispatch(ctx: *anyopaque, action: model.Action) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        switch (action) {
            .browse => |b| p.snap.page = .{ .ticket = b.ticket, .state = .ready, .video_id = if (b.route.kind == .video) "sm9" else "" },
            .open_player => |v| p.snap.player = .{ .ticket = v.ticket, .state = .ready, .revision = 1, .duration_ms = 80000, .comments = &comments },
            .preferences => |prefs| {
                p.follow = prefs.follow;
                if (!p.follow) p.manual_notifications += 1;
            },
            else => {},
        }
    }

    fn startPress(p: *Probe, list: win.H) !void {
        // The reported scrollbar and its arrow are measured in screen coordinates.
        var bar: ScrollBarInfo = .{};
        if (GetScrollBarInfo(list, -5, &bar) == 0) return error.MissingVerticalScrollbar; // OBJID_VSCROLL
        const x = bar.rect.left + @divTrunc(bar.rect.right - bar.rect.left, 2);
        const y = bar.rect.bottom - @max(1, @divTrunc(bar.line_button, 2));
        const xp: u16 = @bitCast(@as(i16, @intCast(x)));
        const yp: u16 = @bitCast(@as(i16, @intCast(y)));
        p.press = (@as(u32, yp) << 16) | xp;
        const hit = win.SendMessageW(list, 0x84, 0, p.press); // WM_NCHITTEST
        std.debug.print("Comment scrollbar at ({d},{d}): hit {d}, initial follow {}, top {d}.\n", .{ x, y, hit, p.follow, topRow(list) });
        try std.testing.expectEqual(@as(isize, ht_vscroll), hit);
        try std.testing.expect(p.follow);
        try std.testing.expectEqual(@as(isize, 0), topRow(list));
        if (SetWindowSubclass(list, onPress, 1, @intFromPtr(p)) == 0) return error.CouldNotObservePress;
        errdefer _ = RemoveWindowSubclass(list, onPress, 1);
        if (win.PostMessageW(list, nc_button_down, @intCast(hit), p.press) == 0) return error.CouldNotPostPress;
        p.phase = .waiting_for_press;
    }

    fn onPress(list: win.H, message: u32, wp: usize, lp: isize, id: usize, context: usize) callconv(.winapi) isize {
        const p: *Probe = @ptrFromInt(context);
        if (message != nc_button_down or wp != ht_vscroll or lp != p.press) return DefSubclassProc(list, message, wp, lp);
        _ = RemoveWindowSubclass(list, onPress, id);
        // Desktop pretranslation already saw the queued press. Advance the real
        // list by one arrow step without entering the OS's modal drag tracking.
        _ = win.SendMessageW(list, 0x115, 1, 0); // WM_VSCROLL / SB_LINEDOWN
        p.manual_top = topRow(list);
        return 0;
    }

    fn drive(p: *Probe, browser: win.H) !void {
        if (tw.GetTickCount64() >= p.deadline) return error.ScrollbarTestTimedOut;
        const player = tw.window(win.w("NiconicoDesktopZig.Player"));
        const list = tw.child(player, .comments);
        switch (p.phase) {
            .home => {
                _ = win.SetWindowTextW(tw.child(browser, .query), win.w("sm9"));
                tw.click(browser, .search);
                p.phase = .detail;
            },
            .detail => if (p.snap.page.video_id.len > 0) {
                tw.click(browser, .play);
                p.phase = .rows;
            },
            .rows => if (list != null and win.SendMessageW(list, 0x18b, 0, 0) == comments.len)
                try p.startPress(list),
            .waiting_for_press => if (p.manual_top) |top| {
                try std.testing.expectEqual(@as(isize, 1), top);
                p.snap.player.position_ms = comments[comments.len - 1].position_ms;
                p.phase = .advancing;
            },
            .advancing => {
                const after = topRow(list);
                std.debug.print("Comment scrollbar after playback advanced: manual top {d}, current top {d}, follow {}, manual notifications {d}.\n", .{ p.manual_top.?, after, p.follow, p.manual_notifications });
                try std.testing.expectEqual(p.manual_top.?, after);
                try std.testing.expect(!p.follow);
                try std.testing.expectEqual(@as(usize, 1), p.manual_notifications);
                p.phase = .done;
            },
            .done => {},
        }
    }

    fn poll(ctx: *anyopaque) model.Snapshot {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        const browser = tw.window(win.w("NiconicoDesktopZig.Browser")) orelse return p.snap;
        if (p.phase == .done) return p.snap;
        p.result = p.drive(browser);
        if (p.result) |_| {} else |_| p.phase = .done;
        if (p.phase == .done) _ = win.PostMessageW(browser, 0x10, 0, 0);
        return p.snap;
    }
};

pub fn run() !void {
    var p: Probe = .{ .deadline = tw.GetTickCount64() + 10000 };
    try ui.run(.{ .context = &p, .poll = Probe.poll, .dispatch = Probe.dispatch });
    if (p.phase != .done) return error.ScrollbarTestDidNotRun;
    return p.result;
}
