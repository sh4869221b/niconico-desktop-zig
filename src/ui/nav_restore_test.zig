//! Drive the real browser's command and timer messages on its UI thread.
const std = @import("std");
const win = @import("winapi.zig");
const ui = @import("windows.zig");
const model = @import("model.zig");
const tw = @import("test_windows.zig");

const Case = enum { restore, sort, deferred_sort, close };
const rows: [48]model.Card = @splat(.{ .title = "Synthetic row" });
threadlocal var current: ?*Fixture = null;

fn command(h: win.H, id: ui.Id) void {
    _ = win.SendMessageW(h, 0x111, @backingInt(id), 0); // WM_COMMAND
}

fn tick(h: win.H) void {
    _ = win.SendMessageW(h, 0x113, 1, 0); // application WM_TIMER
}

fn sortByViews(h: win.H) void {
    const combo = tw.child(h, .sort);
    _ = win.SendMessageW(combo, 0x14e, @backingInt(model.Sort.views), 0); // CB_SETCURSEL
    _ = win.SendMessageW(h, 0x111, 0x10000 | @as(usize, @backingInt(ui.Id.sort)), win.pointer(combo)); // CBN_SELCHANGE
}

const Position = struct {
    selected: usize,
    top: usize,

    fn set(p: Position, list: win.H) !void {
        if (win.SendMessageW(list, 0x186, p.selected, 0) < 0 or win.SendMessageW(list, 0x197, p.top, 0) < 0)
            return error.CouldNotSetListPosition;
        try p.check(list);
    }
    fn check(p: Position, list: win.H) !void {
        try std.testing.expectEqual(@as(isize, @intCast(p.selected)), win.SendMessageW(list, 0x188, 0, 0));
        try std.testing.expectEqual(@as(isize, @intCast(p.top)), win.SendMessageW(list, 0x18e, 0, 0));
    }
};

const Fixture = struct {
    case: Case,
    page: model.Page = .{},
    kind: model.Kind = .home,
    sort: model.Sort = .popular,
    browses: usize = 0,
    preferences: usize = 0,
    sort_inside_poll: bool = false,
    armed: bool = false,
    result: anyerror!void = error.TestDidNotRun,

    fn dispatch(ctx: *anyopaque, action: model.Action) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        switch (action) {
            .browse => |b| {
                f.browses += 1;
                f.kind = b.route.kind;
                f.sort = b.route.sort;
                f.page = .{ .ticket = b.ticket, .state = .loading };
            },
            .preferences => {
                f.preferences += 1;
                if (f.case == .restore) return;
                const h = tw.window(win.w("NiconicoDesktopZig.Browser"));
                if (f.case == .close) _ = win.SendMessageW(h, 0x10, 0, 0) else command(h, .saved);
            },
            else => {},
        }
    }

    fn poll(ctx: *anyopaque) model.Snapshot {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        const h = tw.window(win.w("NiconicoDesktopZig.Browser"));
        if (!f.armed) {
            f.armed = true;
            // The test callback runs outside Host.poll on the same Win32 message loop.
            if (win.SetTimer(h, 93, 1, @ptrCast(@constCast(&drive))) == 0) {
                f.result = error.CouldNotStartTest;
                _ = win.PostMessageW(h, 0x10, 0, 0);
            }
        }
        if (f.sort_inside_poll) {
            f.sort_inside_poll = false;
            sortByViews(h);
        }
        return .{ .page = f.page };
    }

    fn finishLoad(f: *Fixture, h: win.H) void {
        tick(h); // publish the empty loading snapshot
        f.page.state = .ready;
        f.page.items = &rows;
        tick(h); // publish data with the same ticket and revision
    }

    fn scenario(f: *Fixture, h: win.H) !void {
        _ = win.SetWindowTextW(tw.child(h, .query), win.w("original query"));
        command(h, .search);
        f.finishLoad(h);
        try std.testing.expectEqual(model.Kind.keyword, f.kind);
        if (f.case == .restore) {
            const list = tw.child(h, .items);
            const results: Position = .{ .selected = 27, .top = 25 };
            const saved: Position = .{ .selected = 14, .top = 12 };
            try results.set(list);
            f.page.revision += 1;
            tick(h);
            try results.check(list);
            command(h, .refresh);
            tick(h);
            command(h, .refresh); // repeat while the list is still loading
            f.finishLoad(h);
            try results.check(list);
            command(h, .saved);
            f.finishLoad(h);
            try saved.set(list);
            command(h, .back);
            f.finishLoad(h);
            try results.check(list);
            command(h, .forward);
            f.finishLoad(h);
            try saved.check(list);
            command(h, .back);
            sortByViews(h);
            try std.testing.expectEqual(model.Kind.keyword, f.kind);
            try std.testing.expectEqual(model.Sort.views, f.sort);
            return;
        }
        const before = f.browses;
        if (f.case == .deferred_sort) {
            f.sort_inside_poll = true;
            tick(h);
        } else sortByViews(h);
        try std.testing.expectEqual(@as(usize, 1), f.preferences);
        if (f.case == .close) return std.testing.expectEqual(before, f.browses);
        try std.testing.expectEqual(before + 1, f.browses);
        try std.testing.expectEqual(model.Kind.saved, f.kind);
        command(h, .back);
        try std.testing.expectEqual(model.Kind.keyword, f.kind);
        try std.testing.expectEqual(model.Sort.popular, f.sort);
    }
};

fn drive(h: win.H, _: u32, id: usize, _: u32) callconv(.winapi) void {
    _ = win.KillTimer(h, id);
    const f = current orelse return;
    f.result = f.scenario(h);
    if (tw.window(win.w("NiconicoDesktopZig.Browser")) == h) _ = win.PostMessageW(h, 0x10, 0, 0);
}

fn runCase(case: Case) !void {
    var f: Fixture = .{ .case = case };
    current = &f;
    defer current = null;
    try ui.run(.{ .context = &f, .dispatch = Fixture.dispatch, .poll = Fixture.poll });
    return f.result;
}

pub fn run() !void {
    var failure: ?anyerror = null;
    for (std.enums.values(Case)) |case| {
        runCase(case) catch |err| {
            std.debug.print("Browser navigation {s}: {s}\n", .{ @tagName(case), @errorName(err) });
            failure = err;
        };
    }
    if (failure) |err| return err;
    std.debug.print("Browser navigation passed: loading, refresh, back/forward, nested sort and close.\n", .{});
}
