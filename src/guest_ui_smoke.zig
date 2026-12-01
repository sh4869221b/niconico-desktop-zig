//! A developer executable. All responses come from the in-memory guest transport.
const std = @import("std");
const builtin = @import("builtin");
const fixture_test = @import("guest_host_test.zig");
const Fixture = fixture_test.Fixture;
const Controller = @import("guest_host.zig").Controller;
const ui = @import("ui/root.zig");
const win = @import("ui/winapi.zig");
const controls = @import("ui/test_windows.zig");
const Id = @import("ui/windows.zig").Id;

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag == .windows) {
        var fixture: Fixture = .{};
        var controller: Controller = undefined;
        try controller.init(init.gpa, init.io, fixture.client(init.io));
        defer controller.deinit();
        const inner = controller.host();
        var driver: Driver = .{ .inner = inner, .deadline = controls.GetTickCount64() + 30000 };
        try ui.run(.{
            .context = &driver,
            .poll = Driver.poll,
            .dispatch = Driver.dispatch,
            .prepare_route = inner.prepare_route,
            .initial_preferences = inner.initial_preferences,
        });
        if (driver.phase != .done or fixture.unexpectedRequests() != 0) {
            std.debug.print("Guest UI check stopped at {s}.\n", .{@tagName(driver.phase)});
            return error.GuestUiScenarioFailed;
        }
    } else {
        try fixture_test.scenario(init.gpa, init.io);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "Guest UI integration passed.\n");
}

fn captionIs(window: win.H, id: Id, comptime expected: []const u8) bool {
    var text: [160]u16 = undefined;
    const length = win.GetWindowTextW(controls.child(window, id), &text, text.len);
    return length >= 0 and std.mem.eql(u16, text[0..@intCast(length)], win.w(expected));
}

const Driver = struct {
    inner: ui.model.Host,
    deadline: u64,
    phase: enum { home, rejected, results, details, comments, back, link, done } = .home,
    saw_raw_link: bool = false,

    fn dispatch(context: *anyopaque, action: ui.model.Action) void {
        const self: *Driver = @ptrCast(@alignCast(context));
        if (action == .browse and action.browse.route.kind == .link) self.saw_raw_link = true;
        self.inner.dispatch(self.inner.context, action);
    }

    fn poll(context: *anyopaque) ui.model.Snapshot {
        const self: *Driver = @ptrCast(@alignCast(context));
        const snap = self.inner.poll(self.inner.context);
        const browser = controls.window(win.w("NiconicoDesktopZig.Browser")) orelse return snap;
        if (self.saw_raw_link or controls.GetTickCount64() > self.deadline) {
            _ = win.PostMessageW(browser, 0x10, 0, 0); // WM_CLOSE
            return snap;
        }
        const field = controls.child(browser, .query);
        const items = controls.child(browser, .items);
        const player = controls.window(win.w("NiconicoDesktopZig.Player"));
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
            .results => if (snap.page.state == .ready and snap.page.items.len == 3 and win.SendMessageW(items, 0x18b, 0, 0) == 3) {
                _ = win.SendMessageW(items, 0x186, 0, 0); // LB_SETCURSEL
                controls.key(items, 0x0d);
                self.phase = .details;
            },
            .details => if (std.mem.eql(u8, snap.page.video_id, Fixture.video_id) and captionIs(browser, .heading, Fixture.title)) {
                controls.click(browser, .play);
                self.phase = .comments;
            },
            .comments => if (player != null and snap.player.state == .failed and snap.player.frame == null and
                snap.player.position_ms == 0 and snap.player.status.len != 0 and snap.player.comments.len != 0 and
                captionIs(player, .player_title, Fixture.title) and win.SendMessageW(controls.child(player, .comments), 0x18b, 0, 0) > 0 and
                win.IsWindowEnabled(controls.child(player, .pause)) == 0 and win.IsWindowEnabled(controls.child(player, .seek)) == 0)
            {
                _ = win.PostMessageW(player, 0x10, 0, 0);
                controls.click(browser, .back);
                self.phase = .back;
            },
            .back => if (player == null and snap.page.video_id.len == 0 and win.SendMessageW(items, 0x18b, 0, 0) == 3) {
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
