//! A developer executable. All responses come from the in-memory guest transport.
const std = @import("std");
const builtin = @import("builtin");
const fixture_test = @import("guest_host_test.zig");
const Fixture = fixture_test.Fixture;
const HistorySearch = fixture_test.HistorySearch;
const Controller = @import("guest_host.zig").Controller;
const ui = @import("ui/root.zig");
const win = @import("ui/winapi.zig");
const controls = @import("ui/test_windows.zig");
const Id = @import("ui/windows.zig").Id;

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag == .windows) {
        var history: HistorySearch = .{};
        var fixture: Fixture = .{ .history_search = &history };
        var controller: Controller = undefined;
        try controller.init(init.gpa, init.io, fixture.client(init.io));
        defer controller.deinit();
        defer history.release.set(init.io);
        const inner = controller.host();
        var driver: Driver = .{ .inner = inner, .io = init.io, .history = &history, .deadline = controls.GetTickCount64() + 30000 };
        try ui.run(.{
            .context = &driver,
            .poll = Driver.poll,
            .dispatch = Driver.dispatch,
            .prepare_route = inner.prepare_route,
            .initial_preferences = inner.initial_preferences,
            .can_play_media = inner.can_play_media,
        });
        if (driver.phase != .done or driver.unexpected_action or history.calls() != 3 or fixture.unexpectedRequests() != 0) {
            std.debug.print("Guest UI check stopped at {s}.\n", .{@tagName(driver.phase)});
            return error.GuestUiScenarioFailed;
        }
    } else {
        try fixture_test.scenario(init.gpa, init.io);
        try fixture_test.historyScenario(init.gpa, init.io);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "Guest UI integration passed.\n");
}

fn captionIs(window: win.H, id: Id, comptime expected: []const u8) bool {
    var text: [160]u16 = undefined;
    const length = win.GetWindowTextW(controls.child(window, id), &text, text.len);
    return length >= 0 and std.mem.eql(u16, text[0..@intCast(length)], win.w(expected));
}

fn showsFixtureComment(player: win.H) bool {
    const list = controls.child(player, .comments);
    if (listCount(list) != 1) return false;
    var row: [160]u16 = undefined;
    const len = win.SendMessageW(list, 0x18a, 0, 0); // LB_GETTEXTLEN
    if (len <= 0 or len >= row.len or win.SendMessageW(list, 0x189, 0, win.pointer(&row)) != len) return false; // LB_GETTEXT
    return std.mem.find(u16, row[0..@intCast(len)], win.w(Fixture.comment_text)) != null;
}

fn listCount(list: win.H) isize {
    return win.SendMessageW(list, 0x18b, 0, 0); // LB_GETCOUNT
}

fn atSavedPosition(list: win.H, top: usize) bool {
    return win.SendMessageW(list, 0x188, 0, 0) == HistorySearch.selected_index and // LB_GETCURSEL
        win.SendMessageW(list, 0x18e, 0, 0) == @as(isize, @intCast(top)); // LB_GETTOPINDEX
}

fn transportDisabled(player: win.H) bool {
    for ([_]Id{ .pause, .seek, .mute, .volume }) |id| {
        const control = controls.child(player, id) orelse return false;
        if (win.IsWindowEnabled(control) != 0 or win.IsWindowVisible(control) != 0) return false;
    }
    return true;
}

const Driver = struct {
    inner: ui.model.Host,
    io: std.Io,
    history: *HistorySearch,
    deadline: u64,
    phase: enum { home, rejected, results, details, comments, refreshed_comments, back_loading, back_ready, forward, back_at_top, link, done } = .home,
    search_ticket: u64 = 0,
    restore_ticket: u64 = 0,
    comment_ticket: u64 = 0,
    unexpected_action: bool = false,

    fn dispatch(context: *anyopaque, action: ui.model.Action) void {
        const self: *Driver = @ptrCast(@alignCast(context));
        switch (action) {
            .browse => |b| if (b.route.kind == .link) {
                self.unexpected_action = true;
            },
            .pause, .seek_ms, .mute, .volume => self.unexpected_action = true,
            else => {},
        }
        self.inner.dispatch(self.inner.context, action);
    }

    fn poll(context: *anyopaque) ui.model.Snapshot {
        const self: *Driver = @ptrCast(@alignCast(context));
        const snap = self.inner.poll(self.inner.context);
        const browser = controls.window(win.w("NiconicoDesktopZig.Browser")) orelse return snap;
        const player = controls.window(win.w("NiconicoDesktopZig.Player"));
        const items = controls.child(browser, .items);
        if (self.unexpected_action or controls.GetTickCount64() > self.deadline or (player != null and !transportDisabled(player))) {
            std.debug.print("Guest window {s}, page {s}, rows {d}, selected {d}, first visible {d}.\n", .{
                @tagName(self.phase),                 @tagName(snap.page.state),            listCount(items),
                win.SendMessageW(items, 0x188, 0, 0), win.SendMessageW(items, 0x18e, 0, 0),
            });
            _ = win.PostMessageW(browser, 0x10, 0, 0); // WM_CLOSE
            return snap;
        }
        const field = controls.child(browser, .query);
        switch (self.phase) {
            .home => {
                _ = win.SetWindowTextW(field, win.w("https://fixture.invalid/path?private-fixture"));
                controls.click(browser, .search);
                self.phase = .rejected;
            },
            .rejected => if (captionIs(browser, .query, "") and win.IsWindowEnabled(controls.child(browser, .back)) == 0) {
                _ = win.SetWindowTextW(field, win.w(Fixture.keyword));
                controls.click(browser, .search);
                self.phase = .results;
            },
            .results => if (snap.page.state == .ready and snap.page.items.len == HistorySearch.row_count and listCount(items) == HistorySearch.row_count) {
                _ = win.SendMessageW(items, 0x186, HistorySearch.selected_index, 0); // LB_SETCURSEL
                _ = win.SendMessageW(items, 0x197, HistorySearch.top_index, 0); // LB_SETTOPINDEX
                if (atSavedPosition(items, HistorySearch.top_index)) {
                    self.search_ticket = snap.page.ticket;
                    controls.key(items, 0x0d);
                    self.phase = .details;
                }
            },
            .details => if (std.mem.eql(u8, snap.page.video_id, Fixture.video_id) and captionIs(browser, .heading, Fixture.title) and
                captionIs(browser, .play, "コメントを開く"))
            {
                controls.click(browser, .play);
                self.phase = .comments;
            },
            .comments => if (player != null and snap.player.state == .failed and snap.player.frame == null and snap.player.paused and
                snap.player.position_ms == 0 and std.mem.find(u8, snap.player.status, "映像・音声の再生は未対応") != null and
                snap.player.comments.len == 1 and std.mem.eql(u8, snap.player.comments[0].text, Fixture.comment_text) and
                captionIs(player, .player_title, Fixture.title) and captionIs(player, .retry, "コメントを更新") and showsFixtureComment(player))
            {
                controls.key(controls.child(player, .stage), 0x20); // Space on the stage
                controls.key(controls.child(player, .stage), 0x74); // F5 refreshes comments
                self.comment_ticket = snap.player.ticket;
                self.phase = .refreshed_comments;
            },
            .refreshed_comments => if (player != null and snap.player.ticket > self.comment_ticket and snap.player.state == .failed and
                snap.player.paused and snap.player.frame == null and snap.player.position_ms == 0 and showsFixtureComment(player))
            {
                _ = win.PostMessageW(player, 0x10, 0, 0);
                controls.click(browser, .back);
                self.phase = .back_loading;
            },
            .back_loading => if (player == null and snap.page.ticket > self.search_ticket and snap.page.state == .loading and
                self.history.entered.isSet() and listCount(items) == 0)
            {
                self.restore_ticket = snap.page.ticket;
                self.history.release.set(self.io);
                self.phase = .back_ready;
            },
            .back_ready => if (snap.page.ticket == self.restore_ticket and snap.page.state == .ready and
                listCount(items) == HistorySearch.row_count and atSavedPosition(items, HistorySearch.top_index))
            {
                // A selection stays active when the reader scrolls it out of sight.
                _ = win.SendMessageW(items, 0x197, 0, 0); // LB_SETTOPINDEX
                if (atSavedPosition(items, 0)) {
                    controls.click(browser, .forward);
                    self.phase = .forward;
                }
            },
            .forward => if (std.mem.eql(u8, snap.page.video_id, Fixture.video_id) and captionIs(browser, .heading, Fixture.title)) {
                controls.click(browser, .back);
                self.phase = .back_at_top;
            },
            .back_at_top => if (snap.page.ticket > self.restore_ticket and snap.page.state == .ready and
                listCount(items) == HistorySearch.row_count and atSavedPosition(items, 0))
            {
                _ = win.SetWindowTextW(field, win.w("https://www.nicovideo.jp/watch/" ++ Fixture.video_id));
                controls.click(browser, .search);
                self.phase = .link;
            },
            .link => if (std.mem.eql(u8, snap.page.video_id, Fixture.video_id) and captionIs(browser, .heading, Fixture.title)) {
                self.phase = .done;
                _ = win.PostMessageW(browser, 0x10, 0, 0);
            },
            .done => {},
        }
        return snap;
    }
};
