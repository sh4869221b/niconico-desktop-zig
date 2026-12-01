//! Drive the real browser's command and timer messages on its UI thread.
const std = @import("std");
const win = @import("winapi.zig");
const ui = @import("windows.zig");
const model = @import("model.zig");
const tw = @import("test_windows.zig");

const Case = enum { restore, sort, deferred_sort, close, ng, ng_remove };
const rows: [48]model.Card = @splat(.{ .title = "Synthetic row" });
const authors = [_]model.Author{ .{ .id = "alpha" }, .{ .id = "beta" } };
const reversed = [_]model.Author{ authors[1], authors[0] };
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
    player: model.Player = .{},
    kind: model.Kind = .home,
    sort: model.Sort = .popular,
    browses: usize = 0,
    preferences: usize = 0,
    sort_inside_poll: bool = false,
    ng_input: enum { none, once, twice, replace, remove } = .none,
    removed: usize = 0,
    wrong_author: bool = false,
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
            .open_player => |p| f.player = .{
                .ticket = p.ticket,
                .state = .ready,
                .revision = 7,
                .comments = &.{.{ .position_ms = 0, .text = "comment" }},
                .blocked = &authors,
            },
            .block => |b| {
                f.removed += 1;
                if (b.blocked or !b.author.eql(authors[1])) f.wrong_author = true;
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
        const input = f.ng_input;
        f.ng_input = .none;
        if (input != .none) {
            const player = tw.window(win.w("NiconicoDesktopZig.Player"));
            if (input == .remove) {
                const list = tw.child(player, .comments);
                _ = win.SendMessageW(player, 0x111, 0x20000 | @as(usize, @backingInt(ui.Id.comments)), win.pointer(list)); // LBN_DBLCLK
            } else {
                command(player, .manage);
                if (input == .twice) command(player, .manage);
                if (input == .replace) command(h, .play);
            }
        }
        return .{ .page = f.page, .player = f.player };
    }

    fn finishLoad(f: *Fixture, h: win.H) void {
        tick(h); // publish the empty loading snapshot
        f.page.state = .ready;
        f.page.items = &rows;
        tick(h); // publish data with the same ticket and revision
    }

    fn scenario(f: *Fixture, h: win.H) !void {
        if (f.case == .ng or f.case == .ng_remove) return f.checkNg(h);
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
            const first_row: Position = .{ .selected = 27, .top = 0 };
            try first_row.set(list);
            command(h, .refresh);
            tick(h);
            command(h, .refresh); // repeat while the list is still loading
            f.finishLoad(h);
            try first_row.check(list);
            command(h, .saved);
            f.finishLoad(h);
            try saved.set(list);
            command(h, .back);
            f.finishLoad(h);
            try first_row.check(list);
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

    fn checkNg(f: *Fixture, h: win.H) !void {
        _ = win.SetWindowTextW(tw.child(h, .query), win.w("sm9"));
        command(h, .search);
        command(h, .play);
        tick(h);
        const player = tw.window(win.w("NiconicoDesktopZig.Player")) orelse return error.MissingPlayer;
        const list = tw.child(player, .comments);
        try std.testing.expectEqual(@as(isize, 1), win.SendMessageW(list, 0x18b, 0, 0)); // LB_GETCOUNT
        if (f.case == .ng) {
            f.ng_input = .once;
            tick(h);
        } else command(player, .manage);
        try std.testing.expectEqual(@as(isize, 2), win.SendMessageW(list, 0x18b, 0, 0));
        try std.testing.expectEqual(@as(isize, 1), win.SendMessageW(list, 0x1a2, std.math.maxInt(usize), win.pointer(win.w("beta")))); // LB_FINDSTRINGEXACT
        if (f.case == .ng_remove) {
            _ = win.SendMessageW(list, 0x186, 1, 0); // select displayed beta
            f.ng_input = .remove;
            tick(h);
            try std.testing.expectEqual(@as(usize, 1), f.removed);
            f.player.blocked = &reversed;
            f.player.revision += 1;
            f.ng_input = .remove;
            tick(h);
            try std.testing.expectEqual(@as(usize, 1), f.removed);
            try std.testing.expect(!f.wrong_author);
            return;
        }
        f.ng_input = .twice;
        tick(h);
        try std.testing.expectEqual(@as(isize, 2), win.SendMessageW(list, 0x18b, 0, 0));
        const ticket = f.player.ticket;
        f.ng_input = .replace;
        tick(h);
        tick(h);
        try std.testing.expect(f.player.ticket != ticket);
        try std.testing.expectEqual(@as(isize, 1), win.SendMessageW(list, 0x18b, 0, 0));
        try std.testing.expect(win.IsWindowEnabled(tw.child(player, .follow)) != 0);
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
    std.debug.print("Browser navigation and NG list passed. Restored selection 27 and top row 0. Two blocked authors survived the same revision. A reordered list discarded the old selection.\n", .{});
}
