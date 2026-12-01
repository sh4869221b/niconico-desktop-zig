//! Drive the visible player list with follow disabled across host revisions.
const std = @import("std");
const model = @import("model.zig");
const ui = @import("windows.zig");
const win = @import("winapi.zig");
const tw = @import("test_windows.zig");

const top_text = "Manual top cue";
const selected_text = "Manual selected cue";
const selected_index = 33;
const muted_author: model.Author = .{ .id = "muted fixture" };
const original = blk: {
    var rows: [64]model.Comment = undefined;
    for (&rows, 0..) |*row, i| row.* = .{
        .position_ms = (if (i == selected_index) i else i + 1) * 1000,
        .author = switch (i) {
            5, 12, 31 => muted_author,
            else => .{ .id = "fixture author" },
        },
        .text = switch (i) {
            30 => top_text,
            32 => "Original sibling at selected time",
            selected_index => selected_text,
            else => "Fixture comment",
        },
    };
    break :blk rows;
};
const prefix = [_]model.Comment{.{ .position_ms = 0, .text = "New first cue" }} ++
    original[0..selected_index].* ++ [_]model.Comment{.{
    .position_ms = original[selected_index].position_ms,
    .author = original[selected_index].author,
    .text = "New sibling at selected time",
}};
const inserted = prefix ++ original[selected_index..].*;
const removed = prefix ++ original[selected_index + 1 ..].*;

const lb_reset = 0x184;
const lb_set_selection = 0x186;
const lb_selection = 0x188;
const lb_text = 0x189;
const lb_text_len = 0x18a;
const lb_count = 0x18b;
const lb_top = 0x18e;
const lb_set_top = 0x197;
const Subclass = *const fn (win.H, u32, usize, isize, usize, usize) callconv(.winapi) isize;
extern "comctl32" fn SetWindowSubclass(win.H, Subclass, usize, usize) callconv(.winapi) i32;
extern "comctl32" fn RemoveWindowSubclass(win.H, Subclass, usize) callconv(.winapi) i32;
extern "comctl32" fn DefSubclassProc(win.H, u32, usize, isize) callconv(.winapi) isize;

fn index(list: win.H, message: u32) isize {
    return win.SendMessageW(list, message, 0, 0);
}

fn findCue(list: win.H, comptime text: []const u8) !usize {
    const count = std.math.cast(usize, index(list, lb_count)) orelse return error.InvalidList;
    for (0..count) |i| {
        var buf: [128]u16 = undefined;
        const len = win.SendMessageW(list, lb_text_len, i, 0);
        if (len < 0 or len >= buf.len) return error.InvalidFixtureRow;
        if (win.SendMessageW(list, lb_text, i, win.pointer(&buf)) != len) return error.InvalidFixtureRow;
        if (std.mem.endsWith(u16, buf[0..@intCast(len)], win.w(text))) return i;
    }
    return error.MissingFixtureCue;
}

fn manualView(list: win.H) !void {
    const selected = try findCue(list, selected_text);
    const top = try findCue(list, top_text);
    _ = win.SendMessageW(list, lb_set_selection, selected, 0);
    _ = win.SendMessageW(list, lb_set_top, top, 0);
    if (index(list, lb_selection) != selected or index(list, lb_top) != top)
        return error.CouldNotEstablishManualView;
}

fn hasText(control: win.H, comptime text: []const u8) bool {
    var buf: [80]u16 = undefined;
    const len = win.GetWindowTextW(control, &buf, buf.len);
    return len > 0 and std.mem.eql(u16, buf[0..@intCast(len)], win.w(text));
}

fn search(browser: win.H, comptime id: []const u8) void {
    _ = win.SetWindowTextW(tw.child(browser, .query), win.w(id));
    tw.click(browser, .search);
}

const Probe = struct {
    phase: enum { home, first_detail, rows, title, status, inserted, filtered, removed, after_enter, shrink, empty, restore, next_detail, fresh, done } = .home,
    deadline: u64,
    snap: model.Snapshot = .{},
    same_rows: [original.len]model.Comment = original,
    first_list: win.H = null,
    resets: usize = 0,
    failures: usize = 0,
    seeks: usize = 0,
    opens: usize = 0,
    result: anyerror!void = error.ManualViewTestDidNotRun,

    fn dispatch(ctx: *anyopaque, action: model.Action) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        switch (action) {
            .browse => |b| p.snap.page = .{
                .ticket = b.ticket,
                .state = .ready,
                .video_id = if (b.route.kind != .video) "" else if (std.mem.eql(u8, b.route.key, "sm10")) "sm10" else "sm9",
            },
            .open_player => |v| {
                p.opens += 1;
                p.snap.player = .{
                    .ticket = v.ticket,
                    .revision = 1,
                    .state = .ready,
                    .title = if (std.mem.eql(u8, v.video_id, "sm10")) "Second video" else "First video",
                    .duration_ms = 80000,
                    .comments = &original,
                };
            },
            .seek_ms => p.seeks += 1,
            else => {},
        }
    }

    fn observe(list: win.H, message: u32, wp: usize, lp: isize, id: usize, ctx: usize) callconv(.winapi) isize {
        const p: *Probe = @ptrFromInt(ctx);
        if (message == lb_reset) p.resets += 1;
        if (message == 0x82) _ = RemoveWindowSubclass(list, observe, id); // WM_NCDESTROY
        return DefSubclassProc(list, message, wp, lp);
    }

    fn check(p: *Probe, label: []const u8, expected: isize, actual: isize) void {
        if (expected == actual) return;
        p.failures += 1;
        std.debug.print("Manual comments {s}, {s}: expected {d}, found {d}.\n", .{ @tagName(p.phase), label, expected, actual });
    }

    fn expectView(p: *Probe, list: win.H, keep_selected: bool) !void {
        const selected: isize = if (keep_selected) @intCast(try findCue(list, selected_text)) else -1;
        p.check("selected cue", selected, index(list, lb_selection));
        p.check("top cue", @intCast(try findCue(list, top_text)), index(list, lb_top));
    }

    fn drive(p: *Probe, browser: win.H) !void {
        if (tw.GetTickCount64() >= p.deadline) return error.ManualViewTimedOut;
        const player = tw.window(win.w("NiconicoDesktopZig.Player"));
        const list = tw.child(player, .comments);
        switch (p.phase) {
            .home => {
                search(browser, "sm9");
                p.phase = .first_detail;
            },
            .first_detail, .next_detail => {
                const first = p.phase == .first_detail;
                const target = if (first) "sm9" else "sm10";
                if (!std.mem.eql(u8, p.snap.page.video_id, target)) return;
                tw.click(browser, .play);
                p.phase = if (first) .rows else .fresh;
            },
            .rows => {
                if (win.IsWindowVisible(list) == 0 or index(list, lb_count) != original.len) return;
                p.first_list = list;
                if (SetWindowSubclass(list, observe, 1, @intFromPtr(p)) == 0) return error.CannotObserveCommentList;
                _ = win.SetFocus(list);
                try manualView(list);
                p.snap.player.title = "Renamed video";
                p.snap.player.position_ms = 40000;
                p.snap.player.revision += 1;
                p.phase = .title;
            },
            .title, .status => {
                try p.expectView(list, true);
                p.check("LB_RESETCONTENT", 0, @intCast(p.resets));
                std.debug.print("Manual comments after {s} update: selected {d}, top {d}, resets {d}.\n", .{
                    @tagName(p.phase), index(list, lb_selection), index(list, lb_top), p.resets,
                });
                // Reseat the view so each metadata update stands on its own.
                try manualView(list);
                p.resets = 0;
                if (p.phase == .title) {
                    p.check("updated title", 1, @intFromBool(hasText(tw.child(player, .player_title), "Renamed video")));
                    p.check("advanced time", 1, @intFromBool(hasText(tw.child(player, .time), "0:40 / 1:20")));
                    p.snap.player.status = "Fixture status update";
                    // A host may return identical comments from a different allocation.
                    p.snap.player.comments = &p.same_rows;
                    p.snap.player.position_ms = 52000;
                    p.phase = .status;
                } else {
                    p.check("advanced time", 1, @intFromBool(hasText(tw.child(player, .time), "0:52 / 1:20")));
                    p.snap.player.comments = &inserted;
                    p.phase = .inserted;
                }
                p.snap.player.revision += 1;
            },
            .inserted, .filtered => {
                const was_insert = p.phase == .inserted;
                p.check("visible rows", if (was_insert) inserted.len else inserted.len - 3, index(list, lb_count));
                try p.expectView(list, true);
                try manualView(list);
                if (was_insert) {
                    p.snap.player.blocked = &.{muted_author};
                    p.phase = .filtered;
                } else {
                    p.snap.player.comments = &removed;
                    p.phase = .removed;
                }
                p.snap.player.revision += 1;
            },
            .removed => {
                p.check("visible rows", removed.len - 3, index(list, lb_count));
                try p.expectView(list, false);
                // Siblings sharing the removed cue's author and timestamp are still present.
                _ = try findCue(list, "New sibling at selected time");
                tw.key(list, 0x0d); // Enter with the removed selection must not seek to a sibling.
                p.phase = .after_enter;
            },
            .after_enter => {
                p.check("seeks after removal", 0, @intCast(p.seeks));
                p.snap.player.comments = original[0..3];
                p.snap.player.revision += 1;
                p.phase = .shrink;
            },
            .shrink => {
                p.check("visible rows", 3, index(list, lb_count));
                p.check("no selection", -1, index(list, lb_selection));
                p.check("clamped top in a list that fits", 0, index(list, lb_top));
                p.snap.player.comments = &.{};
                p.snap.player.revision += 1;
                p.phase = .empty;
            },
            .empty => {
                p.check("empty list", 0, index(list, lb_count));
                p.check("no selection", -1, index(list, lb_selection));
                tw.key(list, 0x0d);
                p.snap.player.comments = &original;
                p.snap.player.blocked = &.{};
                p.snap.player.revision += 1;
                p.phase = .restore;
            },
            .restore => {
                p.check("seeks from empty list", 0, @intCast(p.seeks));
                try manualView(list);
                search(browser, "sm10");
                p.phase = .next_detail;
            },
            .fresh => {
                if (p.opens != 2 or !hasText(tw.child(player, .player_title), "Second video")) return;
                p.check("visible new list", 1, @intFromBool(win.IsWindowVisible(list) != 0));
                p.check("visible rows", original.len, index(list, lb_count));
                p.check("new video selection", -1, index(list, lb_selection));
                p.check("new video top", 0, index(list, lb_top));
                std.debug.print("Manual comments on the second video used the same list HWND: {}.\n", .{list == p.first_list});
                if (p.failures > 0) return error.ManualCommentViewChanged;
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
        if (p.result) |_| {} else |err| {
            std.debug.print("Manual comments stopped in {s}: {s}.\n", .{ @tagName(p.phase), @errorName(err) });
            p.phase = .done;
        }
        if (p.phase == .done) _ = win.PostMessageW(browser, 0x10, 0, 0);
        return p.snap;
    }
};

pub fn run() !void {
    var p: Probe = .{ .deadline = tw.GetTickCount64() + 15000 };
    try ui.run(.{ .context = &p, .dispatch = Probe.dispatch, .poll = Probe.poll, .initial_preferences = .{ .follow = false } });
    if (p.phase != .done) return error.ManualViewTestDidNotRun;
    return p.result;
}
