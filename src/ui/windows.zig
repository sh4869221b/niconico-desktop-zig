const std = @import("std");
const win = @import("winapi.zig");
const model = @import("model.zig");
const dm = @import("danmaku.zig");
const render = @import("render.zig");
const a = std.heap.page_allocator;
const w = win.w;
const H = win.H;

const main_class = w("NiconicoDesktopZig.Browser");
const player_class = w("NiconicoDesktopZig.Player");
const stage_class = w("NiconicoDesktopZig.Stage");
const window_style: u32 = 0x02cf0000; // WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN
const tab: u32 = 0x10000;
const border: u32 = 0x200;
const lb_add = 0x180;
const lb_reset = 0x184;
const lb_select = 0x186;
const lb_selection = 0x188;
const lb_top = 0x18e;
const lb_set_top = 0x197;
const lb_item_at = 0x1a9;
const lb_height = 0x1a0;
const tb_pos = 0x400;
const tb_set_pos = 0x405;
const tb_max = 0x408;

const CommentDigest = [std.crypto.hash.Blake3.digest_length]u8;

fn hashText(hash: *std.crypto.hash.Blake3, text: []const u8) void {
    hash.update(std.mem.asBytes(&text.len));
    hash.update(text);
}

// A Host can recycle every slice at the next poll. Only compare owned digests
// when a metadata revision changes; ordinary playback ticks need no scan.
fn commentDigest(p: model.Player) CommentDigest {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(std.mem.asBytes(&p.comments.len));
    for (p.comments) |comment| {
        hash.update(std.mem.asBytes(&comment.position_ms));
        hashText(&hash, comment.text);
        hashText(&hash, comment.author.id);
        hashText(&hash, comment.author.video);
        hash.update(std.mem.asBytes(&comment.commands.len));
        for (comment.commands) |command| hashText(&hash, command);
    }
    hash.update(std.mem.asBytes(&p.blocked.len));
    for (p.blocked) |author| {
        hashText(&hash, author.id);
        hashText(&hash, author.video);
    }
    var digest: CommentDigest = undefined;
    hash.final(&digest);
    return digest;
}

const CommentPosition = struct {
    selected: ?usize = null,
    top: ?usize = null,

    fn remap(list: H, old: dm.Track, next: dm.Track) CommentPosition {
        if (old.rows.len == 0 or next.rows.len == 0) return .{};
        const selected = std.math.cast(usize, msg(list, lb_selection, 0, 0));
        const first = std.math.cast(usize, msg(list, lb_top, 0, 0));
        return .{
            .selected = if (selected) |i| next.correspondingRow(old, i) else null,
            .top = if (first) |i| next.correspondingRow(old, i) orelse i else null,
        };
    }

    fn restore(position: CommentPosition, list: H) void {
        if (position.selected == null and position.top == null) return;
        const count = std.math.cast(usize, msg(list, 0x18b, 0, 0)) orelse return; // LB_GETCOUNT
        if (count == 0) return;
        if (position.selected) |i| {
            if (i < count) _ = msg(list, lb_select, i, 0);
        }
        // Selecting a row scrolls it into view. Restore the independent viewport last.
        if (position.top) |i| _ = msg(list, lb_set_top, @min(i, count - 1), 0);
    }
};

pub const Id = enum(u16) {
    back = 100,
    forward,
    refresh,
    home,
    query,
    search,
    tag,
    saved,
    history,
    save,
    lists,
    settings,
    login,
    check_login,
    account,
    heading,
    summary,
    example,
    sort,
    order,
    first,
    previous,
    page,
    next,
    items,
    details,
    play,
    status,
    player_title = 200,
    fullscreen,
    keys,
    danmaku,
    list,
    overview,
    retry,
    summary_text,
    stage,
    follow,
    manage,
    comments,
    pause,
    seek,
    time,
    mute,
    volume,
    level,
};

fn child(parent: H, id: Id) H {
    return win.GetDlgItem(parent, @backingInt(id));
}

fn msg(h: H, code: u32, wp: usize, lp: isize) isize {
    return win.SendMessageW(h, code, wp, lp);
}

fn create(parent: H, id: Id, class: win.Z, title: win.Z, style: u32, ex: u32) !void {
    _ = win.CreateWindowExW(ex, class, title, style | 0x50000000, 0, 0, 0, 0, parent, @ptrFromInt(@backingInt(id)), win.GetModuleHandleW(null), null) orelse return error.CreateControl;
}

fn button(parent: H, id: Id, text: win.Z) !void {
    try create(parent, id, w("BUTTON"), text, tab, 0);
}

fn label(parent: H, id: Id, text: win.Z) !void {
    try create(parent, id, w("STATIC"), text, 0x80, 0); // SS_NOPREFIX
}

fn caption(h: H, utf8: []const u8) void {
    const z = std.unicode.utf8ToUtf16LeAllocZ(a, utf8) catch return;
    defer a.free(z);
    _ = win.SetWindowTextW(h, z);
}

fn addString(h: H, code: u32, utf8: []const u8) void {
    const z = std.unicode.utf8ToUtf16LeAllocZ(a, utf8) catch return;
    defer a.free(z);
    _ = msg(h, code, 0, win.pointer(z.ptr));
}

fn enabled(parent: H, id: Id, state: bool) void {
    _ = win.EnableWindow(child(parent, id), @intFromBool(state));
}

fn show(parent: H, id: Id, state: bool) void {
    _ = win.ShowWindow(child(parent, id), if (state) 8 else 0);
}

const Space = struct {
    parent: H,
    dpi: u32,
    width: i32,
    height: i32,

    fn init(hwnd: H) Space {
        var r: win.Rect = .{};
        _ = win.GetClientRect(hwnd, &r);
        const dpi = @max(1, win.dpiForWindow(hwnd));
        return .{ .parent = hwnd, .dpi = dpi, .width = @divTrunc(r.right * 96, @as(i32, @intCast(dpi))), .height = @divTrunc(r.bottom * 96, @as(i32, @intCast(dpi))) };
    }

    fn set(s: Space, id: Id, x: i32, y: i32, width: i32, height: i32) void {
        const h = child(s.parent, id);
        _ = win.MoveWindow(h, win.px(x, s.dpi), win.px(y, s.dpi), win.px(@max(0, width), s.dpi), win.px(@max(0, height), s.dpi), 1);
    }

    fn row(s: Space, controls: []const Id, widths: []const i32, start: i32, y: i32) i32 {
        var x = start;
        for (controls, widths) |id, width| {
            s.set(id, x, y, width, 30);
            x += width + 5;
        }
        return x;
    }
};

const Fonts = struct {
    normal: H = null,
    title: H = null,

    fn deinit(f: *Fonts) void {
        if (f.normal) |h| _ = win.DeleteObject(h);
        if (f.title) |h| _ = win.DeleteObject(h);
        f.* = .{};
    }

    fn apply(f: *Fonts, parent: H, is_player: bool) void {
        const dpi = win.dpiForWindow(parent);
        var old = f.*;
        f.normal = win.font(win.px(15, dpi), 400);
        f.title = win.font(win.px(if (is_player) 18 else 25, dpi), 650);
        const first: u16 = if (is_player) @backingInt(Id.player_title) else @backingInt(Id.back);
        const last: u16 = if (is_player) @backingInt(Id.level) else @backingInt(Id.status);
        for (first..last + 1) |i| {
            const id: Id = @fromBackingInt(@intCast(i));
            const font = if (id == .heading or id == .player_title) f.title else f.normal;
            _ = msg(child(parent, id), 0x30, @intFromPtr(font), 1);
        }
        old.deinit();
    }
};

const App = struct {
    const PlayerInput = union(enum) {
        pause,
        mute,
        retry,
        toggle_manage,
        unblock_row: struct { index: usize, revision: u64 },
        volume: u8,
        seek_to: u64,
        seek_by: i32,
        seek_end,
        seek_slider: struct { fraction: u16, phase: enum { preview, commit, end } },
        cancel_scrub,

        fn commitsSeek(input: PlayerInput) bool {
            return switch (input) {
                .seek_to, .seek_by, .seek_end => true,
                .seek_slider => |slider| slider.phase == .commit,
                else => false,
            };
        }
    };
    const Deferred = struct {
        payload: union(enum) { action: model.Action, input: PlayerInput },
        player_ticket: u64,
    };
    const Presentation = struct { ticket: u64, revision: u64 };

    host: model.Host,
    can_play_media: bool = true,
    history: model.History = .{},
    prefs: model.Preferences,
    main: H = null,
    player: H = null,
    main_ready: bool = false,
    player_ready: bool = false,
    main_fonts: Fonts = .{},
    player_fonts: Fonts = .{},
    snap: ?model.Snapshot = null,
    // Use unconfirmed requests only to compose input between published snapshots.
    requested_playback: struct {
        position_ms: ?u64 = null,
        paused: ?bool = null,
        muted: ?bool = null,
    } = .{},
    ticking: bool = false,
    deferred_paint: bool = false,
    message_loop: bool = false,
    calling_host: bool = false,
    deferred_actions: std.ArrayList(Deferred) = .empty,
    action_strings: std.heap.ArenaAllocator = .init(a),
    deferred_close: bool = false,
    sort_page_ticket: ?u64 = null,
    emergency_seek: ?Deferred = null,
    deferred_presentation: ?Presentation = null,
    action_memory_failed: bool = false,
    page_ticket: u64 = 0,
    player_ticket: u64 = 0,
    rendered_page: ?struct { revision: u64, state: model.Load } = null,
    player_revision: ?u64 = null,
    presented_revision: ?u64 = null,
    pre_seek_revision: ?u64 = null,
    last_ready_position: ?model.Resume = null,
    video_id: []u8 = &.{},
    last_account: ?u64 = null,
    full: bool = false,
    normal_rect: win.Rect = .{},
    normal_style: isize = 0,
    track: ?dm.Track = null,
    track_input: ?CommentDigest = null,
    surface: render.Stage = .{},
    pending_scrub: ?u64 = null,
    followed: ?usize = null,
    manage_ng: bool = false,
    rendered_ng_revision: ?u64 = null,
    poll_interval: u32 = 0,

    // Win32 can synchronously paint the stage while a control is being
    // changed. Keep callbacks queued until the outer control update is done.
    fn holdHostCallbacks(self: *App) bool {
        const outermost = !self.calling_host;
        self.calling_host = true;
        return outermost;
    }

    fn send(self: *App, command: model.Action) void {
        const outermost = self.holdHostCallbacks();
        var first: ?Deferred = null;
        defer if (outermost) self.finishHostCall(first);
        if (command == .close_player) {
            // A close must stop the endpoint even if allocation fails.
            self.deferred_close = true;
            return;
        }
        var event: Deferred = .{ .player_ticket = self.player_ticket, .payload = .{ .action = command } };
        if (command == .seek_ms) self.emergency_seek = null;
        event.payload.action = self.ownAction(command) catch {
            self.deferFailed(event);
            return;
        };
        if (outermost) {
            first = event;
        } else {
            self.deferred_actions.append(a, event) catch self.deferFailed(event);
        }
    }

    // Even the outermost dispatch can synchronously navigate and replace its
    // source string before its caller finishes inspecting the argument.
    fn ownAction(self: *App, action: model.Action) !model.Action {
        var copy = action;
        const arena = self.action_strings.allocator();
        switch (copy) {
            .browse => |*b| b.route.key = try arena.dupe(u8, b.route.key),
            .save => |*r| r.key = try arena.dupe(u8, r.key),
            .open_player => |*p| p.video_id = try arena.dupe(u8, p.video_id),
            .block => |*b| {
                b.author.id = try arena.dupe(u8, b.author.id);
                b.author.video = try arena.dupe(u8, b.author.video);
            },
            else => {},
        }
        return copy;
    }

    fn deferFailed(self: *App, event: Deferred) void {
        switch (event.payload) {
            .input => |input| {
                if (input.commitsSeek() or (input == .seek_slider and input.seek_slider.phase == .end and self.emergency_seek == null))
                    self.emergency_seek = event;
            },
            .action => |command| switch (command) {
                .seek_ms => self.emergency_seek = event,
                .open_player => self.deferred_close = true,
                .preferences => self.sort_page_ticket = null,
                else => {},
            },
        }
        self.action_memory_failed = true;
    }

    fn dispatchCurrent(self: *App, event: Deferred) void {
        const command = switch (event.payload) {
            .input => |input| blk: {
                const s = self.snap orelse return;
                if (!self.player_ready or event.player_ticket != self.player_ticket or s.player.ticket != event.player_ticket) return;
                const resolved = self.resolveInput(s.player, input) orelse return;
                break :blk self.ownAction(resolved) catch {
                    self.action_memory_failed = true;
                    return;
                };
            },
            .action => |command| command,
        };
        const current = switch (command) {
            .open_player, .pause, .mute, .volume, .seek_ms, .block => self.player_ready and event.player_ticket == self.player_ticket,
            .browse => |b| self.main_ready and b.ticket == self.page_ticket,
            .login, .recheck_login => self.main_ready,
            else => true,
        };
        if (current) {
            switch (command) {
                .pause => |v| self.requested_playback.paused = v,
                .mute => |v| self.requested_playback.muted = v,
                .seek_ms => |v| self.requested_playback.position_ms = v,
                else => {},
            }
            self.host.dispatch(self.host.context, command);
        }
    }

    // Win32 and COM can deliver synchronous messages inside any host callback.
    // Drain them only after its stack has unwound. A later close invalidates
    // all queued commands for the old player before a new open can run.
    fn finishHostCall(self: *App, first: ?Deferred) void {
        var i: usize = 0;
        if (first) |event| self.dispatchCurrent(event);
        while (true) {
            if (self.deferred_close) {
                self.deferred_close = false;
                self.host.dispatch(self.host.context, .close_player);
            } else if (i < self.deferred_actions.items.len) {
                const event = self.deferred_actions.items[i];
                i += 1;
                self.dispatchCurrent(event);
            } else if (self.sort_page_ticket) |ticket| {
                self.sort_page_ticket = null;
                // Preferences may synchronously navigate or close the browser,
                // even when their dispatch was itself queued inside Host.poll.
                if (self.main_ready and ticket == self.page_ticket) {
                    var route = self.history.current().route;
                    route.sort = self.prefs.sort;
                    route.ascending = self.prefs.ascending;
                    route.page = 1;
                    self.go(route);
                }
            } else if (self.emergency_seek) |event| {
                self.emergency_seek = null;
                self.dispatchCurrent(event);
            } else if (self.deferred_presentation) |p| {
                self.deferred_presentation = null;
                const current = self.currentPlayer();
                if (self.player_ready and p.ticket == self.player_ticket and current.frame != null and
                    p.revision == current.frame_revision and p.revision != self.pre_seek_revision)
                    self.host.on_presented.?(self.host.context, p.ticket, p.revision);
            } else break;
        }
        self.deferred_actions.clearRetainingCapacity();
        _ = self.action_strings.reset(.free_all);
        self.calling_host = false;
        if (self.action_memory_failed) {
            self.action_memory_failed = false;
            if (self.main_ready) _ = win.SetWindowTextW(child(self.main, .status), w("操作を保留するメモリが不足しています。"));
        }
    }

    fn presented(self: *App, ticket: u64, revision: u64) void {
        if (self.host.on_presented == null) return;
        self.deferred_presentation = .{ .ticket = ticket, .revision = revision };
        if (self.calling_host) return;
        self.calling_host = true;
        self.finishHostCall(null);
    }

    fn currentPage(self: *App) model.Page {
        if (self.snap) |s| if (s.page.ticket == self.page_ticket) return s.page;
        return .{ .state = .loading };
    }

    fn currentPlayer(self: *App) model.Player {
        if (self.snap) |s| if (s.player.ticket == self.player_ticket) return s.player;
        return .{ .state = .loading };
    }

    fn stagePlayer(self: *App) model.Player {
        var p = self.currentPlayer();
        if (!self.can_play_media) {
            p.frame = null;
            if (p.status.len == 0) p.status = switch (p.state) {
                .idle, .loading => "公開コメントを読み込み中…",
                .failed => "公開コメントを読み込めませんでした。",
                .ready => "公開コメント",
            };
            return p;
        }
        if (self.pre_seek_revision == p.frame_revision) {
            p.frame = null;
            if (p.state == .ready) p.state = .loading;
        }
        return p;
    }

    fn acceptSnapshot(self: *App, snapshot: model.Snapshot) void {
        self.requested_playback = .{};
        self.snap = if (self.main_ready) snapshot else null;
        const before = self.pre_seek_revision orelse return;
        const p = snapshot.player;
        if (!self.player_ready or p.ticket != self.player_ticket or p.frame_revision == before) return;
        const fresh = p.frame orelse return;
        if (fresh.valid()) self.pre_seek_revision = null;
    }

    fn rememberSelection(self: *App) void {
        const rendered = self.rendered_page orelse return;
        if (rendered.state != .ready) return;
        const v = self.history.current();
        const list = child(self.main, .items);
        v.selected = @intCast(msg(list, lb_selection, 0, 0));
        v.top = @intCast(msg(list, lb_top, 0, 0));
    }

    fn load(self: *App) void {
        self.page_ticket += 1;
        self.rendered_page = null;
        const ticket = self.page_ticket;
        self.populatePage();
        if (!self.main_ready or ticket != self.page_ticket) return;
        const route = self.history.current().route;
        self.send(.{ .browse = .{ .ticket = ticket, .route = route } });
    }

    fn go(self: *App, destination: model.Route) void {
        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        const route = if (self.host.prepare_route) |prepare|
            prepare(temporary.allocator(), destination) catch {
                caption(child(self.main, .query), "");
                caption(child(self.main, .status), "この入力は開けません。検索語かニコニコの公開ページを指定してください。");
                return;
            }
        else
            destination;
        self.rememberSelection();
        self.history.go(a, route) catch {
            caption(child(self.main, .status), "履歴を追加するメモリが不足しています。");
            return;
        };
        self.load();
    }

    fn search(self: *App, by_tag: bool) void {
        const field = child(self.main, .query);
        var units: [4097]u16 = undefined;
        const len = win.GetWindowTextW(field, &units, units.len);
        const text = std.unicode.utf16LeToUtf8Alloc(a, units[0..@intCast(@max(len, 0))]) catch return;
        defer a.free(text);
        if (model.input(text, by_tag, self.prefs.sort, self.prefs.ascending)) |r| self.go(r) else _ = win.SetFocus(field);
    }

    fn selectedTarget(self: *App) ?model.Route {
        const i = msg(child(self.main, .items), lb_selection, 0, 0);
        const items = self.currentPage().items;
        if (i < 0 or @as(usize, @intCast(i)) >= items.len) return null;
        return items[@intCast(i)].target;
    }

    fn playable(self: *App) ?[]const u8 {
        const r = self.history.current().route;
        const page = self.currentPage();
        if (page.video_id.len > 0) return page.video_id;
        if (r.kind == .video) return r.key;
        if (self.selectedTarget()) |target| if (target.kind == .video) return target.key;
        return null;
    }

    fn selection(self: *App) void {
        enabled(self.main, .details, self.selectedTarget() != null);
        enabled(self.main, .play, self.playable() != null);
    }

    fn populatePage(self: *App) void {
        const r = self.history.current().route;
        const page = self.currentPage();
        const at_home = r.kind == .home;
        const h = self.main;
        const name = if (page.title.len > 0) page.title else switch (r.kind) {
            .home => "ニコニコ動画",
            .history => "視聴履歴",
            .saved => "登録済み",
            .own_mylists => "自分のマイリスト",
            else => r.key,
        };
        caption(child(h, .heading), name);
        caption(child(h, .summary), if (at_home) "キーワードやタグで動画を検索できます。動画 ID や公式 URL を入力すると詳細を開きます。" else page.summary);
        const status = if (page.status.len > 0) page.status else if (at_home) "" else switch (page.state) {
            .idle, .loading => "読み込み中…",
            .failed => "読み込めませんでした。「更新」で再試行できます。",
            .ready => if (page.items.len == 0 and r.isSearch()) "該当する動画はありません。" else "",
        };
        caption(child(h, .status), status);
        var buf: [40]u8 = undefined;
        caption(child(h, .page), std.fmt.bufPrint(&buf, "{d} ページ", .{r.page}) catch "");
        _ = msg(child(h, .sort), 0x14e, @backingInt(r.sort), 0);
        caption(child(h, .order), if (r.ascending) "昇順" else "降順");
        enabled(h, .back, self.history.canBack());
        enabled(h, .forward, self.history.canForward());
        enabled(h, .save, !at_home and r.kind != .saved and r.kind != .history);
        enabled(h, .first, r.page > 1);
        enabled(h, .previous, r.page > 1);
        enabled(h, .next, page.next_page and r.page < std.math.maxInt(u32));
        enabled(h, .order, r.sort != .popular and r.sort != .personalized);
        const list = child(h, .items);
        _ = msg(list, 0x0b, 0, 0);
        _ = msg(list, lb_reset, 0, 0);
        for (page.items) |item| addString(list, lb_add, item.title);
        const visit = self.history.current();
        if (visit.selected >= 0 and @as(usize, @intCast(visit.selected)) < page.items.len)
            _ = msg(list, lb_select, @intCast(visit.selected), 0);
        // LB_SETCURSEL can scroll a distant selection into view even when
        // the user had scrolled back to the first row.
        if (visit.top >= 0 and page.items.len != 0) _ = msg(list, lb_set_top, @intCast(visit.top), 0);
        _ = msg(list, 0x0b, 1, 0);
        self.layoutMain();
        _ = win.InvalidateRect(list, null, 1);
        self.selection();
    }

    fn layoutMain(self: *App) void {
        if (!self.main_ready) return;
        const h = self.main;
        const s = Space.init(h);
        const r = self.history.current().route;
        const page = self.currentPage();
        const home = r.kind == .home;
        const query_x = s.row(&.{ .back, .forward, .refresh, .home }, &.{ 36, 36, 52, 64 }, 12, 10);
        const kw = @max(70, s.width - query_x - 170);
        s.set(.query, query_x, 10, kw, 30);
        _ = s.row(&.{ .search, .tag }, &.{ 60, 85 }, query_x + kw + 5, 10);
        const compact = s.width < 780;
        const last = s.row(&.{ .saved, .history, .save, .lists, .settings }, &.{ 74, 78, 72, 87, 54 }, 12, 48);
        const account_y: i32 = if (compact) 85 else 48;
        const account_x = s.row(&.{ .login, .check_login }, &.{ 78, 62 }, if (compact) 12 else last, account_y);
        s.set(.account, account_x + 2, account_y + 5, @max(1, s.width - account_x - 15), 23);
        var y: i32 = account_y + 48;
        s.set(.heading, 16, y, s.width - 32, 38);
        y += 43;
        const summary = home or page.summary.len > 0;
        show(h, .summary, summary);
        if (summary) {
            const height: i32 = if (home) 50 else @min(118, @max(50, @divTrunc(s.height, 6)));
            s.set(.summary, 16, y, s.width - 32, height);
            y += height + 6;
        }
        show(h, .example, home);
        if (home) s.set(.example, 16, y, 208, 34);
        const paging = !home and (r.isSearch() or page.next_page or r.page > 1);
        for ([_]Id{ .sort, .order }) |id| show(h, id, r.isSearch());
        for ([_]Id{ .first, .previous, .next, .page }) |id| show(h, id, paging);
        var x: i32 = 16;
        if (r.isSearch()) {
            s.set(.sort, x, y, 162, 320);
            x += 168;
            s.set(.order, x, y, 54, 30);
            x += 60;
        }
        if (paging) {
            _ = s.row(&.{ .first, .previous, .page, .next }, &.{ 74, 52, 76, 52 }, x, y);
            y += 40;
        }
        for ([_]Id{ .items, .details, .play }) |id| show(h, id, !home);
        if (!home) {
            _ = s.row(&.{ .details, .play }, &.{ 92, if (self.can_play_media) 78 else 128 }, 16, y);
            y += 40;
            s.set(.items, 16, y, s.width - 32, s.height - y - 37);
            _ = msg(child(h, .items), lb_height, 0, win.px(62, s.dpi));
        }
        s.set(.status, 16, s.height - 30, s.width - 32, 24);
    }

    fn openPlayer(self: *App, id: []const u8, resume_from: ?model.Resume) void {
        if (id.len == 0) return;
        const owned = a.dupe(u8, id) catch return;
        if (self.player == null) {
            const title = if (self.can_play_media) w("プレーヤー – Niconico Desktop Zig") else w("公開コメント – Niconico Desktop Zig");
            self.player = top(player_class, title, 980, 600) orelse {
                a.free(owned);
                caption(child(self.main, .status), if (self.can_play_media) "プレーヤーを開けませんでした。" else "公開コメントを開けませんでした。");
                return;
            };
            self.createPlayerControls() catch {
                _ = win.DestroyWindow(self.player);
                a.free(owned);
                caption(child(self.main, .status), if (self.can_play_media) "プレーヤーの操作部を準備できませんでした。" else "コメント表示の操作部を準備できませんでした。");
                return;
            };
            self.player_ready = true;
            self.player_fonts.apply(self.player, true);
        }
        a.free(self.video_id);
        self.video_id = owned;
        self.player_ticket += 1;
        self.requested_playback = .{};
        self.player_revision = null;
        self.presented_revision = null;
        self.pre_seek_revision = null;
        self.last_ready_position = resume_from;
        self.pending_scrub = null;
        self.manage_ng = false;
        const ticket = self.player_ticket;
        const window = self.player;
        {
            const outermost = self.holdHostCallbacks();
            defer if (outermost) self.finishHostCall(null);
            self.rebuildPlayer(true);
            self.transport(true, .{});
            _ = win.ShowWindow(window, if (win.IsIconic(window) != 0) 9 else 5);
            _ = win.SetForegroundWindow(window);
        }
        if (!self.player_ready or self.player_ticket != ticket or self.player != window) return;
        self.send(.{ .open_player = .{ .ticket = ticket, .video_id = self.video_id, .resume_from = resume_from } });
        if (self.player_ready and self.player_ticket == ticket and self.player == window) self.timer(16);
    }

    fn closePlayer(self: *App) void {
        const was_ready = self.player_ready;
        self.player_ready = false;
        self.requested_playback = .{};
        self.player = null;
        self.surface.deinit();
        if (self.track) |*track| track.deinit();
        self.track = null;
        self.track_input = null;
        self.full = false;
        self.pending_scrub = null;
        self.pre_seek_revision = null;
        self.player_fonts.deinit();
        self.player_ticket += 1;
        self.timer(120);
        if (was_ready) self.send(.close_player);
    }

    fn timer(self: *App, interval: u32) void {
        if (!self.main_ready or interval == self.poll_interval) return;
        if (win.SetTimer(self.main, 1, interval, null) != 0) self.poll_interval = interval;
    }

    fn createMainControls(self: *App) !void {
        const h = self.main;
        try button(h, .back, w("‹"));
        try button(h, .forward, w("›"));
        try button(h, .refresh, w("更新"));
        try button(h, .home, w("ホーム"));
        try create(h, .query, w("EDIT"), w(""), tab | 0x80, border);
        _ = msg(child(h, .query), 0xc5, 4096, 0); // EM_SETLIMITTEXT
        _ = msg(child(h, .query), 0x1501, 1, win.pointer(w("キーワード・タグ・動画 ID・URL")));
        try button(h, .search, w("検索"));
        try button(h, .tag, w("タグ検索"));
        try button(h, .saved, w("登録済み"));
        try button(h, .history, w("視聴履歴"));
        try button(h, .save, w("☆ 登録"));
        try button(h, .lists, w("マイリスト"));
        try button(h, .settings, w("設定"));
        try button(h, .login, w("ログイン"));
        try button(h, .check_login, w("再確認"));
        try label(h, .account, w(""));
        try label(h, .heading, w(""));
        try create(h, .summary, w("EDIT"), w(""), tab | 0x200804, 0); // read-only, multiline, vertical scroll
        try button(h, .example, w("「初音ミク」を入力"));
        try create(h, .sort, w("COMBOBOX"), w("並べ替え"), tab | 0x200203, 0);
        for (model.sort_labels) |name| addString(child(h, .sort), 0x143, name);
        try button(h, .order, w("降順"));
        try button(h, .first, w("先頭へ"));
        try button(h, .previous, w("前へ"));
        try label(h, .page, w(""));
        try button(h, .next, w("次へ"));
        try create(h, .items, w("LISTBOX"), w("検索結果"), tab | 0x200151, border); // notify, owner-draw fixed, has strings
        try button(h, .details, w("詳細を開く"));
        try button(h, .play, if (self.can_play_media) w("再生") else w("コメントを開く"));
        try label(h, .status, w(""));
    }

    fn createPlayerControls(self: *App) !void {
        const h = self.player;
        try label(h, .player_title, w(""));
        try button(h, .fullscreen, w("全画面"));
        try button(h, .keys, w("操作キー"));
        try button(h, .danmaku, w("弾幕"));
        try button(h, .list, w("コメント一覧"));
        try button(h, .overview, w("概要欄"));
        try button(h, .retry, if (self.can_play_media) w("再試行") else w("コメントを更新"));
        try create(h, .summary_text, w("EDIT"), w(""), tab | 0x200804, border);
        try create(h, .stage, stage_class, if (self.can_play_media) w("映像") else w("コメントの状態"), tab, 0);
        try button(h, .follow, w("追従を停止"));
        try button(h, .manage, w("NG 管理"));
        try create(h, .comments, w("LISTBOX"), w("コメント一覧"), tab | 0x200101, border);
        try button(h, .pause, w("再生"));
        try create(h, .seek, w("msctls_trackbar32"), w("再生位置"), tab | 0x10, 0);
        _ = msg(child(h, .seek), tb_max, 0, 10000);
        try label(h, .time, w(""));
        try button(h, .mute, w("ミュート"));
        try create(h, .volume, w("msctls_trackbar32"), w("音量"), tab | 0x10, 0);
        _ = msg(child(h, .volume), tb_max, 0, 100);
        try label(h, .level, w(""));
        if (!self.can_play_media) {
            for ([_]Id{ .pause, .seek, .time, .mute, .volume, .level, .danmaku, .follow, .manage }) |id| {
                enabled(h, id, false);
                show(h, id, false);
            }
        }
    }

    fn layoutPlayer(self: *App) void {
        if (!self.player_ready) return;
        const outermost = self.holdHostCallbacks();
        defer if (outermost) self.finishHostCall(null);
        const h = self.player;
        const s = Space.init(h);
        const compact = s.width < 780;
        const body_top: i32 = 84;
        const body_bottom = s.height - @as(i32, if (compact) 78 else 45);
        s.set(.player_title, 12, 7, s.width - 24, 30);
        if (!self.can_play_media) {
            const x = s.row(&.{ .fullscreen, .keys, .list, .overview }, &.{ 78, 76, 126, 80 }, 12, 43);
            s.set(.retry, x, 43, 112, 30);
            const state = self.currentPlayer().state;
            show(h, .retry, state == .failed or state == .ready);
            const info_h: i32 = if (self.prefs.overview) @min(110, @max(38, @divTrunc(s.height - body_top, 4))) else 0;
            show(h, .summary_text, self.prefs.overview);
            if (self.prefs.overview) s.set(.summary_text, 8, body_top, s.width - 16, info_h);
            const status_y = body_top + info_h;
            s.set(.stage, 8, status_y, s.width - 16, 52);
            show(h, .comments, self.prefs.comments);
            if (self.prefs.comments) s.set(.comments, 8, status_y + 56, s.width - 16, s.height - status_y - 64);
            return;
        }
        const x = s.row(&.{ .fullscreen, .keys, .danmaku, .list, .overview }, &.{ 78, 76, 92, 126, 80 }, 12, 43);
        const failed = self.currentPlayer().state == .failed;
        s.set(.retry, x, 43, 62, 30);
        show(h, .retry, failed);
        const comments = self.prefs.comments;
        const panel_width = std.math.clamp(@divTrunc(s.width * 3, 10), 246, 340);
        const panel_height = std.math.clamp(@divTrunc(body_bottom - body_top, 3), 65, 145);
        const stage_w = if (!compact and comments) s.width - panel_width - 20 else s.width - 16;
        const stage_bottom = if (compact and comments) body_bottom - panel_height - 5 else body_bottom;
        const info = self.prefs.overview;
        const info_h = @min(110, @max(38, @divTrunc(stage_bottom - body_top, 4)));
        show(h, .summary_text, info);
        if (info) s.set(.summary_text, 8, body_top, stage_w, info_h);
        const video_y = body_top + @as(i32, if (info) info_h + 4 else 0);
        s.set(.stage, 8, video_y, stage_w, stage_bottom - video_y);
        for ([_]Id{ .follow, .manage, .comments }) |id| show(h, id, comments);
        if (comments) {
            const panel_x = if (compact) 8 else s.width - panel_width - 8;
            const panel_y = if (compact) body_bottom - panel_height else body_top;
            const panel_w = if (compact) s.width - 16 else panel_width;
            _ = s.row(&.{ .follow, .manage }, &.{ 128, 94 }, panel_x, panel_y);
            s.set(.comments, panel_x, panel_y + 33, panel_w, body_bottom - panel_y - 33);
        }
        const base = body_bottom + 6;
        s.set(.pause, 8, base, 85, 30);
        const seek_w = @max(72, s.width - @as(i32, if (compact) 245 else 495));
        s.set(.seek, 99, base, seek_w, 30);
        s.set(.time, 104 + seek_w, base + 6, 136, 24);
        const audio_x: i32 = if (compact) 8 else 245 + seek_w;
        const audio_y = base + @as(i32, if (compact) 33 else 0);
        s.set(.mute, audio_x, audio_y, 89, 30);
        s.set(.volume, audio_x + 94, audio_y, 99, 30);
        s.set(.level, audio_x + 198, audio_y + 6, 50, 24);
    }

    fn applyPreferences(self: *App) void {
        self.send(.{ .preferences = self.prefs });
        if (!self.player_ready) return;
        const outermost = self.holdHostCallbacks();
        defer if (outermost) self.finishHostCall(null);
        const h = self.player;
        caption(child(h, .danmaku), if (self.prefs.danmaku) "弾幕を隠す" else "弾幕を表示");
        caption(child(h, .list), if (self.prefs.comments) "コメント一覧を隠す" else "コメント一覧を表示");
        caption(child(h, .overview), if (self.prefs.overview) "概要を隠す" else "概要を表示");
        caption(child(h, .follow), if (self.prefs.follow) "追従を停止" else "再生位置に追従");
        self.followed = null;
        self.layoutPlayer();
        _ = win.InvalidateRect(child(h, .stage), null, 0);
    }

    fn setManual(self: *App) bool {
        if (self.can_play_media and self.prefs.follow and !self.manage_ng) {
            const ticket = self.player_ticket;
            self.prefs.follow = false;
            self.applyPreferences();
            return self.player_ready and self.player_ticket == ticket;
        }
        return true;
    }

    fn rebuildPlayer(self: *App, new_ticket: bool) void {
        const p = self.currentPlayer();
        const previous_revision = self.player_revision;
        if (!new_ticket) self.player_revision = p.revision;
        const digest = commentDigest(p);
        const changed = new_ticket or self.track_input == null or !std.mem.eql(u8, &self.track_input.?, &digest);
        if (changed) {
            const next = dm.Track.init(a, p.comments, p.blocked) catch null;
            var position: CommentPosition = .{};
            const rows_changed = new_ticket or self.track == null or next == null or !next.?.sameRows(self.track.?);
            if (rows_changed) self.surface.invalidate();
            if (self.track) |*old| {
                if (rows_changed and !new_ticket and !self.manage_ng and (!self.can_play_media or !self.prefs.follow) and next != null)
                    position = CommentPosition.remap(child(self.player, .comments), old.*, next.?);
                old.deinit();
            }
            self.track = next;
            self.track_input = if (next != null) digest else null;
            if (rows_changed) {
                self.followed = null;
                if (!self.manage_ng) self.populateComments(position);
            }
        }
        if (self.manage_ng and self.rendered_ng_revision != p.revision) {
            // The complete old list still names exactly these authors in this order.
            if (!changed and self.rendered_ng_revision != null and self.rendered_ng_revision == previous_revision)
                self.rendered_ng_revision = p.revision
            else
                self.populateComments(.{});
        }
        const title = if (p.title.len != 0) p.title else self.video_id;
        caption(child(self.player, .player_title), title);
        caption(child(self.player, .summary_text), if (p.summary.len > 0) p.summary else "概要欄はありません。");
        caption(child(self.player, .danmaku), if (self.prefs.danmaku) "弾幕を隠す" else "弾幕を表示");
        caption(child(self.player, .list), if (self.prefs.comments) "コメント一覧を隠す" else "コメント一覧を表示");
        caption(child(self.player, .overview), if (self.prefs.overview) "概要を隠す" else "概要を表示");
        caption(child(self.player, .follow), if (self.prefs.follow) "追従を停止" else "再生位置に追従");
        if (new_ticket) self.layoutPlayer() else show(self.player, .retry, p.state == .failed or (!self.can_play_media and p.state == .ready));
    }

    fn populateComments(self: *App, position: CommentPosition) void {
        const h = self.player;
        const list = child(h, .comments);
        self.rendered_ng_revision = null;
        _ = msg(list, 0x0b, 0, 0);
        _ = msg(list, lb_reset, 0, 0);
        caption(child(h, .manage), if (self.manage_ng) "一覧に戻る" else "NG 管理");
        enabled(h, .follow, self.can_play_media and !self.manage_ng);
        if (self.manage_ng) {
            const p = self.currentPlayer();
            for (p.blocked) |author| {
                if (author.video.len == 0) {
                    addString(list, lb_add, author.id);
                } else {
                    const text = std.fmt.allocPrint(a, "{s}（{s}）", .{ author.id, author.video }) catch continue;
                    defer a.free(text);
                    addString(list, lb_add, text);
                }
            }
            // Row indices identify authors only for a completely rendered list.
            if (p.ticket == self.player_ticket and std.math.cast(usize, msg(list, 0x18b, 0, 0)) == p.blocked.len)
                self.rendered_ng_revision = p.revision;
        } else if (self.track) |t| {
            var line: std.ArrayList(u16) = .empty;
            defer line.deinit(a);
            for (t.rows) |row| {
                var clock_buf: [40]u8 = undefined;
                const clock = formatTime(&clock_buf, row.time);
                line.clearRetainingCapacity();
                line.ensureTotalCapacity(a, clock.len + 3 + row.text.len + 1) catch break;
                for (clock) |c| line.appendAssumeCapacity(c);
                line.appendSliceAssumeCapacity(&.{ ' ', ' ', ' ' });
                for (row.text) |c| line.appendAssumeCapacity(if (c == '\n' or c == '\r' or c == '\t') ' ' else c);
                line.appendAssumeCapacity(0);
                if (msg(list, lb_add, 0, win.pointer(line.items.ptr)) < 0) break;
            }
            position.restore(list);
        }
        _ = msg(list, 0x0b, 1, 0);
        _ = win.InvalidateRect(list, null, 1);
        self.followed = null;
    }

    fn playerInput(self: *App, input: PlayerInput) void {
        if (!self.can_play_media and input != .retry) return;
        const event: Deferred = .{ .player_ticket = self.player_ticket, .payload = .{ .input = input } };
        if (input.commitsSeek()) self.emergency_seek = null;
        if (self.calling_host) {
            self.deferred_actions.append(a, event) catch self.deferFailed(event);
        } else {
            self.calling_host = true;
            self.finishHostCall(event);
        }
    }

    fn resolveInput(self: *App, p: model.Player, input: PlayerInput) ?model.Action {
        switch (input) {
            .pause => return if (p.state == .ready or p.state == .loading) .{ .pause = !(self.requested_playback.paused orelse p.paused) } else null,
            .mute => return if (p.state == .ready) .{ .mute = !(self.requested_playback.muted orelse p.muted) } else null,
            .volume => |v| return if (p.state == .ready) .{ .volume = v } else null,
            .retry => {
                if (p.state == .failed or (!self.can_play_media and p.state == .ready))
                    self.openPlayer(self.video_id, if (self.can_play_media) self.last_ready_position else null);
                return null;
            },
            .toggle_manage => {
                self.manage_ng = !self.manage_ng;
                self.populateComments(.{});
                return null;
            },
            .unblock_row => |row| {
                if (!self.manage_ng or self.rendered_ng_revision != row.revision or p.revision != row.revision or row.index >= p.blocked.len) return null;
                return .{ .block = .{ .author = p.blocked[row.index], .blocked = false } };
            },
            .cancel_scrub => {
                self.pending_scrub = null;
                return null;
            },
            else => {},
        }
        if (p.state != .ready or p.duration_ms == 0) return null;
        const at = switch (input) {
            .seek_to => |ms| @min(ms, p.duration_ms),
            .seek_by => |delta| model.seekRelative(self.requested_playback.position_ms orelse p.position_ms, p.duration_ms, delta),
            .seek_end => p.duration_ms,
            .seek_slider => |s| blk: {
                const ms: u64 = @intCast(@as(u128, s.fraction) * p.duration_ms / 10000);
                if (s.phase == .preview) {
                    self.pending_scrub = ms;
                    self.transport(true, p);
                    return null;
                }
                if (s.phase == .end and self.pending_scrub == null) return null;
                break :blk ms;
            },
            else => unreachable,
        };
        self.pending_scrub = null;
        self.followed = null;
        self.pre_seek_revision = p.frame_revision;
        _ = win.InvalidateRect(child(self.player, .stage), null, 0);
        return .{ .seek_ms = at };
    }

    fn seekComment(self: *App) void {
        if (!self.can_play_media) return;
        const raw = msg(child(self.player, .comments), lb_selection, 0, 0);
        if (raw < 0) return;
        const i: usize = @intCast(raw);
        if (self.manage_ng) {
            self.playerInput(.{ .unblock_row = .{ .index = i, .revision = self.rendered_ng_revision orelse return } });
        } else if (self.track) |t| if (i < t.rows.len) self.playerInput(.{ .seek_to = t.rows[i].time });
    }

    fn fullscreen(self: *App) void {
        const outermost = self.holdHostCallbacks();
        defer if (outermost) self.finishHostCall(null);
        const h = self.player;
        if (!self.full) {
            var monitor: win.Monitor = .{};
            if (win.GetWindowRect(h, &self.normal_rect) == 0 or win.GetMonitorInfoW(win.MonitorFromWindow(h, 2), &monitor) == 0) return;
            self.normal_style = win.GetWindowLongPtrW(h, -16);
            _ = win.SetWindowLongPtrW(h, -16, self.normal_style & ~@as(isize, 0x00cf0000));
            const r = monitor.area;
            _ = win.SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x24);
        } else {
            _ = win.SetWindowLongPtrW(h, -16, self.normal_style);
            const r = self.normal_rect;
            _ = win.SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x24);
        }
        self.full = !self.full;
        caption(child(h, .fullscreen), if (self.full) "全画面解除" else "全画面");
    }

    fn transport(self: *App, force: bool, previous: model.Player) void {
        const h = self.player;
        if (!self.can_play_media) {
            if (force) _ = win.InvalidateRect(child(h, .stage), null, 0);
            return;
        }
        const p = self.currentPlayer();
        const ready = p.state == .ready;
        const shown = self.pending_scrub orelse p.position_ms;
        if (force or previous.state != p.state) {
            enabled(h, .pause, ready or p.state == .loading);
            enabled(h, .seek, ready and p.duration_ms != 0);
            enabled(h, .mute, ready);
            enabled(h, .volume, ready);
        }
        if (force or previous.duration_ms != p.duration_ms) enabled(h, .seek, ready and p.duration_ms != 0);
        if (force or p.paused != previous.paused) caption(child(h, .pause), if (p.paused) "再生" else "一時停止");
        if (force or p.muted != previous.muted) caption(child(h, .mute), if (p.muted) "ミュート解除" else "ミュート");
        if (force or p.volume != previous.volume) {
            _ = msg(child(h, .volume), tb_set_pos, 1, @min(p.volume, 100));
            var buf: [24]u8 = undefined;
            caption(child(h, .level), std.fmt.bufPrint(&buf, "{d}%", .{@min(p.volume, 100)}) catch "");
        }
        if (force or previous.position_ms != p.position_ms or previous.duration_ms != p.duration_ms or self.pending_scrub != null) {
            const fraction: i32 = if (p.duration_ms == 0) 0 else @intCast(@as(u128, @min(shown, p.duration_ms)) * 10000 / p.duration_ms);
            if (self.pending_scrub == null and msg(child(h, .seek), tb_pos, 0, 0) != fraction)
                _ = msg(child(h, .seek), tb_set_pos, 1, fraction);
            if (force or shown / 1000 != previous.position_ms / 1000 or p.duration_ms != previous.duration_ms) {
                var left: [40]u8 = undefined;
                var right: [40]u8 = undefined;
                var combined: [96]u8 = undefined;
                caption(child(h, .time), std.fmt.bufPrint(&combined, "{s} / {s}", .{
                    formatTime(&left, shown), if (p.duration_ms == 0) "--:--" else formatTime(&right, p.duration_ms),
                }) catch "");
            }
        }
        if (self.prefs.follow and self.prefs.comments and !self.manage_ng) if (self.track) |t| {
            const row = t.followedRow(p.position_ms);
            if (row != self.followed) {
                self.followed = row;
                const list = child(h, .comments);
                if (row) |i| {
                    _ = msg(list, lb_select, i, 0);
                } else {
                    _ = msg(list, lb_select, std.math.maxInt(usize), 0);
                    _ = msg(list, lb_set_top, 0, 0);
                }
            }
        };
        if (force or p.frame_revision != previous.frame_revision or
            (self.prefs.danmaku and p.position_ms != previous.position_ms))
            _ = win.InvalidateRect(child(h, .stage), null, 0);
    }

    fn tick(self: *App) void {
        if (self.ticking or self.calling_host) return;
        self.ticking = true;
        defer self.ticking = false;
        // transport only compares scalar fields once the old snapshot expires.
        const previous = self.currentPlayer();
        // A host may recycle all of the old slices at entry and synchronously
        // trigger Win32 messages (e.g. a repaint) while obtaining the next one.
        self.snap = null;
        self.calling_host = true;
        const snapshot = self.host.poll(self.host.context);
        self.acceptSnapshot(snapshot);
        // Closing the browser inside poll still has to cancel the player.
        self.finishHostCall(null);
        if (!self.main_ready) return;
        const window = self.player;
        self.calling_host = true;
        self.updateControls(snapshot, previous);
        self.finishHostCall(null);
        // A presentation callback can close this player or reuse its window
        // for another video. Its replacement already chose its own timer.
        const p = snapshot.player;
        if (self.player_ready and self.player == window and self.player_ticket == p.ticket)
            self.timer(if (self.can_play_media and p.state == .ready and !p.paused) 16 else 120);
    }

    fn updateControls(self: *App, snapshot: model.Snapshot, previous: model.Player) void {
        if (self.deferred_paint) {
            self.deferred_paint = false;
            _ = win.InvalidateRect(child(self.main, .items), null, 0);
            if (self.player_ready) _ = win.InvalidateRect(child(self.player, .stage), null, 0);
        }
        const account_hash = std.hash.Wyhash.hash(0, snapshot.login_status);
        if (self.last_account != account_hash) {
            self.last_account = account_hash;
            caption(child(self.main, .account), snapshot.login_status);
        }
        const page = snapshot.page;
        const rebuild_page = if (self.rendered_page) |old| old.revision != page.revision or old.state != page.state else true;
        if (page.ticket == self.page_ticket and rebuild_page) {
            self.rememberSelection();
            self.rendered_page = null;
            self.populatePage();
            if (self.main_ready and page.ticket == self.page_ticket)
                self.rendered_page = .{ .revision = page.revision, .state = page.state };
        }
        const p = snapshot.player;
        if (!self.player_ready or p.ticket != self.player_ticket) return;
        if (self.can_play_media and p.state == .ready)
            self.last_ready_position = .{ .position_ms = p.position_ms, .paused = p.paused };
        const changed = self.player_revision != p.revision or p.state != previous.state;
        if (changed) self.rebuildPlayer(false);
        self.transport(changed, previous);
    }

    fn setSort(self: *App, sort: model.Sort, ascending: bool) void {
        if (!self.history.current().route.isSearch()) return;
        self.sort_page_ticket = self.page_ticket;
        self.prefs.sort = sort;
        self.prefs.ascending = ascending and sort != .popular and sort != .personalized;
        self.send(.{ .preferences = self.prefs });
    }

    fn mainCommand(self: *App, id: Id, code: u16) void {
        if (id == .items) {
            if (code == 2) {
                if (self.selectedTarget()) |target| self.go(target);
            } else if (code == 1) self.selection();
            return;
        }
        if (id == .sort) {
            if (code == 1) {
                const i = msg(child(self.main, .sort), 0x147, 0, 0);
                if (i >= 0 and i < model.sorts.len) self.setSort(model.sorts[@intCast(i)], self.prefs.ascending);
            }
            return;
        }
        if (code != 0) return;
        const r = self.history.current().route;
        switch (id) {
            .query, .items, .sort => {},
            .search, .tag => self.search(id == .tag),
            .back, .forward => {
                const back = id == .back;
                if (if (back) !self.history.canBack() else !self.history.canForward()) return;
                self.rememberSelection();
                if (back) self.history.index -= 1 else self.history.index += 1;
                self.load();
            },
            .refresh => {
                self.rememberSelection();
                self.load();
            },
            .home => self.go(.{}),
            .saved => self.go(.{ .kind = .saved }),
            .history => self.go(.{ .kind = .history }),
            .lists => self.go(.{ .kind = .own_mylists }),
            .save => self.send(.{ .save = r }),
            .login => self.send(.login),
            .check_login => self.send(.recheck_login),
            .example => {
                caption(child(self.main, .query), "初音ミク");
                _ = win.SetFocus(child(self.main, .query));
            },
            .first, .previous, .next => {
                var dest = r;
                dest.page = switch (id) {
                    .first => 1,
                    .previous => @max(1, r.page -| 1),
                    else => r.page +| 1,
                };
                self.go(dest);
            },
            .order => self.setSort(r.sort, !r.ascending),
            .details => if (self.selectedTarget()) |target| self.go(target),
            .play => if (self.playable()) |key| self.openPlayer(key, null),
            .settings => self.settings(),
            else => {},
        }
    }

    fn settings(self: *App) void {
        const menu = win.CreatePopupMenu() orelse return;
        defer _ = win.DestroyMenu(menu);
        for ([_]win.Z{ w("弾幕を表示"), w("コメント一覧を表示"), w("再生位置に追従"), w("概要欄を表示") }, [_]bool{ self.prefs.danmaku, self.prefs.comments, self.prefs.follow, self.prefs.overview }, 1..) |name, checked, i| {
            if (!self.can_play_media and (i == 1 or i == 3)) continue;
            _ = win.AppendMenuW(menu, if (checked) 8 else 0, i, name);
        }
        var rect: win.Rect = .{};
        _ = win.GetWindowRect(child(self.main, .settings), &rect);
        switch (win.TrackPopupMenu(menu, 0x100, rect.left, rect.bottom, 0, self.main, null)) {
            1 => self.prefs.danmaku = !self.prefs.danmaku,
            2 => self.prefs.comments = !self.prefs.comments,
            3 => self.prefs.follow = !self.prefs.follow,
            4 => self.prefs.overview = !self.prefs.overview,
            else => return,
        }
        self.applyPreferences();
    }

    fn playerCommand(self: *App, id: Id, code: u16) void {
        if (id == .comments) {
            if (code == 2) self.seekComment();
            return;
        }
        if (code != 0) return;
        switch (id) {
            .fullscreen => self.fullscreen(),
            .pause => self.playerInput(.pause),
            .mute => self.playerInput(.mute),
            .retry => self.playerInput(.retry),
            .danmaku, .list, .overview, .follow => {
                if (!self.can_play_media and (id == .danmaku or id == .follow)) return;
                switch (id) {
                    .danmaku => self.prefs.danmaku = !self.prefs.danmaku,
                    .list => self.prefs.comments = !self.prefs.comments,
                    .overview => self.prefs.overview = !self.prefs.overview,
                    else => self.prefs.follow = !self.prefs.follow,
                }
                self.applyPreferences();
            },
            .manage => self.playerInput(.toggle_manage),
            .keys => {
                const help = if (self.can_play_media)
                    w("Space　再生 / 一時停止\nM　ミュート\nF11　全画面　　Esc　全画面解除\n再生位置にフォーカスして ← → で5秒、Page Up / Down で30秒移動。\nコメントをダブルクリックまたは Enter で、その時刻へ移動します。")
                else
                    w("F5　コメントを更新\n↑ / ↓　コメント一覧を移動\nTab / Shift+Tab　操作を移動\nF11　全画面　　Esc　全画面解除");
                _ = win.MessageBoxW(self.player, help, w("操作キー"), 0x40);
            },
            else => {},
        }
    }

    fn contextMenu(self: *App, lp: isize) void {
        if (!self.can_play_media or !self.setManual()) return;
        const list = child(self.player, .comments);
        var pt: win.Point = .{};
        if (lp == -1) {
            var rect: win.Rect = .{};
            _ = win.GetWindowRect(list, &rect);
            pt = .{ .x = rect.left + 12, .y = rect.top + 12 };
        } else {
            const packed_point: usize = @bitCast(lp);
            pt = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(packed_point)))), .y = @as(i16, @bitCast(@as(u16, @truncate(packed_point >> 16)))) };
            var relative = pt;
            _ = win.ScreenToClient(list, &relative);
            const idx = msg(list, lb_item_at, 0, packPoint(relative));
            if (idx < 0 or (idx >> 16) != 0) return;
            _ = msg(list, lb_select, @intCast(idx), 0);
        }
        const raw = msg(list, lb_selection, 0, 0);
        if (raw < 0) return;
        const index: usize = @intCast(raw);
        const blocking = !self.manage_ng;
        const author = if (blocking) blk: {
            const t = self.track orelse return;
            if (index >= t.rows.len) return;
            break :blk t.rows[index].author;
        } else blk: {
            const p = self.currentPlayer();
            if (p.ticket != self.player_ticket or self.rendered_ng_revision != p.revision or index >= p.blocked.len) return;
            break :blk p.blocked[index];
        };
        if (author.id.len == 0) return;
        // TrackPopupMenu runs a nested message loop. Hold private copies in
        // case a timer replaces the published comments while the menu is open.
        const owned_id = a.dupe(u8, author.id) catch return;
        defer a.free(owned_id);
        const scope = a.dupe(u8, author.video) catch return;
        defer a.free(scope);
        const ticket = self.player_ticket;
        const menu = win.CreatePopupMenu() orelse return;
        defer _ = win.DestroyMenu(menu);
        _ = win.AppendMenuW(menu, 0, 1, if (blocking) w("このユーザーを NG") else w("NG を解除"));
        if (win.TrackPopupMenu(menu, 0x102, pt.x, pt.y, 0, self.player, null) == 1 and ticket == self.player_ticket) {
            self.send(.{ .block = .{ .author = .{ .id = owned_id, .video = scope }, .blocked = blocking } });
        }
    }
};

fn formatTime(buf: []u8, ms: u64) []const u8 {
    const seconds = ms / 1000;
    const minute = seconds / 60;
    if (minute < 60) return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ minute, seconds % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ minute / 60, minute % 60, seconds % 60 }) catch "";
}

fn packPoint(point: win.Point) isize {
    const x: u16 = @truncate(@as(u32, @bitCast(point.x)));
    const y: u16 = @truncate(@as(u32, @bitCast(point.y)));
    return @as(isize, x) | (@as(isize, y) << 16);
}

fn paintCard(app: *App, item: *const win.DrawItem) void {
    const selected = (item.state & 1) != 0;
    _ = win.FillRect(item.dc, &item.rect, win.GetSysColorBrush(if (selected) 13 else 5));
    const page = app.currentPage();
    if (item.item >= page.items.len) return;
    const card = page.items[item.item];
    const dpi = win.dpiForWindow(item.hwnd);
    const pad = win.px(6, dpi);
    const state = win.SaveDC(item.dc);
    defer _ = win.RestoreDC(item.dc, state);
    _ = win.SetBkMode(item.dc, 1);
    _ = win.SelectObject(item.dc, app.main_fonts.normal);
    var x = item.rect.left + pad;
    const thumb: model.Rect = .{ .x = x, .y = item.rect.top + pad, .w = win.px(86, dpi), .h = item.rect.bottom - item.rect.top - pad * 2 };
    if (card.masked) {
        var box: win.Rect = .{ .left = thumb.x, .top = thumb.y, .right = thumb.x + thumb.w, .bottom = thumb.y + thumb.h };
        _ = win.FillRect(item.dc, &box, win.GetSysColorBrush(15));
        _ = win.SetTextColor(item.dc, win.GetSysColor(18));
        win.text(item.dc, w("非表示"), &box, 0x25);
        x += thumb.w + pad;
    } else if (card.visibleThumbnail()) |image| {
        _ = render.frame(item.dc, thumb.fit(image.width, image.height), image);
        x += thumb.w + pad;
    }
    _ = win.SetTextColor(item.dc, win.GetSysColor(if (selected) 14 else if (card.target == null) 17 else 8));
    var r: win.Rect = .{ .left = x, .top = item.rect.top + pad, .right = item.rect.right - pad, .bottom = item.rect.bottom - pad };
    if (std.unicode.utf8ToUtf16LeAlloc(a, card.title)) |s| {
        defer a.free(s);
        win.text(item.dc, s, &r, 0x8020);
    } else |_| {}
    r.top += win.px(24, dpi);
    if (std.unicode.utf8ToUtf16LeAlloc(a, card.subtitle)) |s| {
        defer a.free(s);
        win.text(item.dc, s, &r, 0x8020);
    } else |_| {}
    if (item.state & 0x10 != 0) _ = win.DrawFocusRect(item.dc, &item.rect);
}

fn pressed(key: i32) bool {
    return win.GetKeyState(key) < 0;
}

fn imeComposing(h: H) bool {
    const ctx = win.ImmGetContext(h) orelse return false;
    defer _ = win.ImmReleaseContext(h, ctx);
    return win.ImmGetCompositionStringW(ctx, 8, null, 0) > 0;
}

fn preTranslate(app: *App, m: *win.Msg, is_player: bool) bool {
    const key = m.wp;
    const down = m.message == 0x100 or m.message == 0x104;
    const repeat = (@as(usize, @bitCast(m.lp)) & (1 << 30)) != 0;
    const h = if (is_player) app.player else app.main;
    const focus = win.GetFocus();
    if (is_player) {
        const in_list = m.hwnd == child(h, .comments);
        const scrollbar_press = m.message == 0x00a1 and m.wp == 7; // WM_NCLBUTTONDOWN on HTVSCROLL
        if (in_list and (scrollbar_press or m.message == 0x201 or m.message == 0x204 or m.message == 0x20a or
            (down and (key >= 0x21 and key <= 0x28))))
        {
            if (!app.setManual()) return true;
        }
        if (!down) return false;
        switch (key) {
            0x74 => if (!app.can_play_media) {
                if (!repeat) app.playerInput(.retry);
                return true;
            }, // F5
            0x7a => {
                if (!repeat) app.fullscreen();
                return true;
            }, // F11
            0x1b => if (app.full) {
                if (!repeat) app.fullscreen();
                return true;
            },
            0x0d => if (in_list) {
                if (!repeat) app.seekComment();
                return true;
            },
            else => {},
        }
        if (!app.can_play_media) return false;
        if (focus == child(h, .seek)) {
            const input: App.PlayerInput = switch (key) {
                0x25 => .{ .seek_by = -5000 },
                0x27 => .{ .seek_by = 5000 },
                0x21 => .{ .seek_by = 30000 },
                0x22 => .{ .seek_by = -30000 },
                0x24 => .{ .seek_to = 0 },
                0x23 => .seek_end,
                else => return false,
            };
            app.playerInput(input);
            return true;
        }
        if (in_list or focus == child(h, .summary_text) or focus == child(h, .volume)) return false;
        if (key == 'M') {
            if (!repeat) app.playerCommand(.mute, 0);
            return true;
        }
        // Native buttons handle Space on release. Do not also toggle playback.
        if (key == 0x20 and (focus == h or focus == child(h, .stage) or focus == null)) {
            if (!repeat) app.playerCommand(.pause, 0);
            return true;
        }
    } else {
        if (m.message == 0x202 and m.hwnd == child(h, .items)) {
            const hit = msg(m.hwnd, lb_item_at, 0, m.lp);
            if (hit >= 0 and hit >> 16 == 0 and @as(usize, @intCast(hit)) < app.currentPage().items.len) {
                const card = app.currentPage().items[@intCast(hit)];
                const x: u16 = @truncate(@as(usize, @bitCast(m.lp)));
                if (card.target) |target| if (target.kind == .video and card.visibleThumbnail() != null and x < win.px(98, win.dpiForWindow(h))) {
                    app.openPlayer(target.key, null);
                    // The listbox still needs its button-up to release capture.
                    return false;
                };
            }
        }
        if (!down) return false;
        if (focus == child(h, .query) and key == 0x0d) {
            if (imeComposing(focus)) return false;
            if (!repeat) app.search(false);
            return true;
        }
        const id: Id = if (key == 0x74) .refresh else if (pressed(0x12) and key == 0x25) .back else if (pressed(0x12) and key == 0x27) .forward else if (key == 0x0d and focus == child(h, .items)) .details else blk: {
            if (pressed(0x11) and key == 'L') {
                _ = win.SetFocus(child(h, .query));
                _ = msg(child(h, .query), 0xb1, 0, -1);
                return true;
            }
            if (key == 0x75) {
                const list = child(h, .items);
                _ = win.SetFocus(if (focus == child(h, .query) and win.IsWindowVisible(list) != 0) list else child(h, .query));
                return true;
            }
            break :blk .query;
        };
        if (id != .query) {
            if (!repeat) app.mainCommand(id, 0);
            return true;
        }
    }
    return false;
}

fn dpiChanged(hwnd: H, lp: isize) void {
    const r: *const win.Rect = @ptrFromInt(@as(usize, @bitCast(lp)));
    _ = win.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x14);
}

fn minimum(hwnd: H, lp: isize, width: i32, height: i32) void {
    const limits: *win.MinMax = @ptrFromInt(@as(usize, @bitCast(lp)));
    const dpi = win.dpiForWindow(hwnd);
    limits.min_track = .{ .x = win.px(width, dpi), .y = win.px(height, dpi) };
}

fn controlId(raw: usize) ?Id {
    const n: u16 = @truncate(raw);
    if ((n >= @backingInt(Id.back) and n <= @backingInt(Id.status)) or
        (n >= @backingInt(Id.player_title) and n <= @backingInt(Id.level))) return @fromBackingInt(@intCast(n));
    return null;
}

var running = std.atomic.Value(bool).init(false);
threadlocal var active: ?*App = null;

test "comment list input stops when its preference callback closes the player" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Host = struct {
        fn dispatch(ctx: *anyopaque, action: model.Action) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (action == .preferences) app.closePlayer();
        }
        fn poll(_: *anyopaque) model.Snapshot {
            unreachable;
        }
    };
    const parent = top(w("STATIC"), w(""), 320, 200) orelse return error.CreateWindow;
    defer _ = win.DestroyWindow(parent);
    try create(parent, .comments, w("LISTBOX"), w(""), tab, 0);
    var app: App = .{ .prefs = .{ .follow = true }, .host = undefined, .player = parent, .player_ready = true };
    app.host = .{ .context = &app, .dispatch = Host.dispatch, .poll = Host.poll };
    defer app.action_strings.deinit();
    defer app.deferred_actions.deinit(a);
    var wheel: win.Msg = .{ .hwnd = child(parent, .comments), .message = 0x20a, .wp = 0, .lp = 0, .time = 0, .pt = .{}, .private = 0 };
    try std.testing.expect(preTranslate(&app, &wheel, true));
    try std.testing.expect(!app.player_ready);
}

fn mainProc(h: H, code: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    const app = active orelse return win.DefWindowProcW(h, code, wp, lp);
    switch (code) {
        0x0005 => {
            app.layoutMain();
            return 0;
        },
        0x0024 => {
            minimum(h, lp, 570, 430);
            return 0;
        },
        0x002b => if (lp != 0 and app.main_ready) {
            const item: *const win.DrawItem = @ptrFromInt(@as(usize, @bitCast(lp)));
            if (item.id == @backingInt(Id.items)) {
                if (app.snap == null) app.deferred_paint = true else paintCard(app, item);
                return 1;
            }
        },
        0x0111 => if (app.main_ready) {
            if (controlId(wp)) |id| app.mainCommand(id, @truncate(wp >> 16));
            return 0;
        },
        0x0113 => if (wp == 1 and app.main_ready) {
            app.tick();
            return 0;
        },
        0x02e0 => {
            dpiChanged(h, lp);
            if (app.main_ready) {
                app.main_fonts.apply(h, false);
                app.layoutMain();
            }
            return 0;
        },
        0x0002 => {
            app.main_ready = false;
            _ = win.KillTimer(h, 1);
            if (app.player) |player| _ = win.DestroyWindow(player);
            app.main = null;
            if (app.message_loop) win.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return win.DefWindowProcW(h, code, wp, lp);
}

fn playerProc(h: H, code: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    const app = active orelse return win.DefWindowProcW(h, code, wp, lp);
    switch (code) {
        0x0005 => {
            app.layoutPlayer();
            return 0;
        },
        0x0024 => {
            minimum(h, lp, 560, 380);
            return 0;
        },
        0x0006 => if (@as(u16, @truncate(wp)) == 0) {
            app.playerInput(.cancel_scrub);
        },
        0x0111 => if (app.player_ready) {
            if (controlId(wp)) |id| app.playerCommand(id, @truncate(wp >> 16));
            return 0;
        },
        0x0114 => if (app.player_ready and lp != 0) {
            const slider: H = @ptrFromInt(@as(usize, @bitCast(lp)));
            const event: u16 = @truncate(wp);
            const raw = msg(slider, tb_pos, 0, 0);
            if (slider == child(h, .volume)) {
                if (event != 8) app.playerInput(.{ .volume = @intCast(std.math.clamp(raw, 0, 100)) });
            } else if (slider == child(h, .seek)) {
                app.playerInput(.{ .seek_slider = .{
                    .fraction = @intCast(std.math.clamp(raw, 0, 10000)),
                    .phase = switch (event) {
                        5 => .preview,
                        8 => .end,
                        else => .commit,
                    },
                } });
            }
            return 0;
        },
        0x007b => if (app.player_ready and wp == @intFromPtr(child(h, .comments))) {
            app.contextMenu(lp);
            return 0;
        },
        0x02e0 => {
            const outermost = app.holdHostCallbacks();
            defer if (outermost) app.finishHostCall(null);
            dpiChanged(h, lp);
            if (app.player_ready) {
                app.player_fonts.apply(h, true);
                app.layoutPlayer();
            }
            return 0;
        },
        0x0002 => {
            app.closePlayer();
            return 0;
        },
        else => {},
    }
    return win.DefWindowProcW(h, code, wp, lp);
}

fn stageProc(h: H, code: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    if (active) |app| switch (code) {
        0x000f => {
            if (app.snap == null) {
                app.deferred_paint = true;
                var info: win.Paint = undefined;
                _ = win.BeginPaint(h, &info);
                _ = win.EndPaint(h, &info);
                return 0;
            }
            const p = app.stagePlayer();
            const painted = app.surface.paint(h, p, app.track, app.can_play_media and app.prefs.danmaku);
            if (painted and app.presented_revision != p.frame_revision and win.IsWindowVisible(h) != 0 and win.IsIconic(app.player) == 0) {
                app.presented_revision = p.frame_revision;
                app.presented(p.ticket, p.frame_revision);
            }
            return 0;
        },
        0x0014 => return 1,
        0x0201 => {
            _ = win.SetFocus(h);
            return 0;
        },
        0x0202 => {
            app.playerCommand(.pause, 0);
            return 0;
        },
        else => {},
    };
    return win.DefWindowProcW(h, code, wp, lp);
}

fn register(name: win.Z, proc: win.Proc, brush: H) !void {
    const wc: win.Class = .{ .instance = win.GetModuleHandleW(null), .name = name, .proc = proc, .cursor = win.LoadCursorW(null, 32512), .background = brush };
    if (win.RegisterClassW(&wc) == 0) return error.RegisterWindowClass;
}

fn top(class: win.Z, title: win.Z, width: i32, height: i32) H {
    return win.CreateWindowExW(0x10000, class, title, window_style, std.math.minInt(i32), std.math.minInt(i32), width, height, null, null, win.GetModuleHandleW(null), null);
}

pub fn run(host: model.Host) !void {
    if (running.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return error.AlreadyRunning;
    defer running.store(false, .release);
    var app: App = .{ .host = host, .can_play_media = host.can_play_media, .prefs = host.initial_preferences };
    defer app.action_strings.deinit();
    defer app.deferred_actions.deinit(a);
    try app.history.go(a, .{});
    defer app.history.deinit(a);
    defer a.free(app.video_id);
    defer app.main_fonts.deinit();
    active = &app;
    defer active = null;
    win.enableDpi();
    if (win.InitCommonControlsEx(&.{}) == 0) return error.CommonControls;
    const instance = win.GetModuleHandleW(null);
    try register(main_class, mainProc, win.GetSysColorBrush(15));
    defer _ = win.UnregisterClassW(main_class, instance);
    try register(player_class, playerProc, win.GetSysColorBrush(15));
    defer _ = win.UnregisterClassW(player_class, instance);
    try register(stage_class, stageProc, null);
    defer _ = win.UnregisterClassW(stage_class, instance);
    app.main = top(main_class, w("Niconico Desktop Zig"), 1024, 690) orelse return error.CreateWindow;
    defer if (app.main) |h| {
        _ = win.DestroyWindow(h);
    };
    try app.createMainControls();
    app.main_ready = true;
    app.main_fonts.apply(app.main, false);
    app.load();
    if (!app.main_ready) return;
    if (app.poll_interval == 0) app.timer(120);
    if (app.poll_interval == 0) return error.CreateTimer;
    _ = win.ShowWindow(app.main, 5);
    _ = win.UpdateWindow(app.main);
    _ = win.SetFocus(child(app.main, .query));
    var m: win.Msg = undefined;
    app.message_loop = true;
    defer app.message_loop = false;
    while (true) {
        const result = win.GetMessageW(&m, null, 0, 0);
        if (result < 0) return error.WindowMessages;
        if (result == 0) return;
        const in_player = app.player != null and (m.hwnd == app.player or win.IsChild(app.player, m.hwnd) != 0);
        if (preTranslate(&app, &m, in_player)) continue;
        const target = if (in_player) app.player else app.main;
        // IsDialogMessage supplies native tab traversal and button activation.
        // Let an IME consume Enter when the candidate selection is still open.
        const composing = !in_player and m.message == 0x100 and m.wp == 0x0d and
            m.hwnd == child(app.main, .query) and imeComposing(m.hwnd);
        if (!composing and win.IsDialogMessageW(target, &m) != 0) continue;
        _ = win.TranslateMessage(&m);
        _ = win.DispatchMessageW(&m);
    }
}

test "a failed seek hides the old picture while preserving the host's failure" {
    const frame: model.Frame = .{ .width = 1, .height = 1, .stride = 4, .pixels = &.{ 1, 2, 3, 255 } };
    var app: App = .{ .prefs = .{}, .host = undefined, .player_ticket = 4, .pre_seek_revision = 9 };
    app.snap = .{ .player = .{ .ticket = 4, .frame_revision = 9, .frame = frame, .state = .ready } };
    try std.testing.expect(app.stagePlayer().frame == null);
    try std.testing.expectEqual(model.Load.loading, app.stagePlayer().state);
    app.snap.?.player.state = .failed;
    try std.testing.expect(app.stagePlayer().frame == null);
    try std.testing.expectEqual(model.Load.failed, app.stagePlayer().state);
    app.snap.?.player.status = "合成ストリームのシークに失敗しました";
    try std.testing.expectEqualStrings(app.snap.?.player.status, app.stagePlayer().status);
    try std.testing.expectEqual(model.Load.failed, app.currentPlayer().state);
}

test "only a fresh frame for the seeking player retires its old revision" {
    const frame: model.Frame = .{ .width = 1, .height = 1, .stride = 4, .pixels = &.{ 1, 2, 3, 255 } };
    var app: App = .{ .prefs = .{}, .host = undefined, .main_ready = true, .player_ready = true, .player_ticket = 4, .pre_seek_revision = 9 };
    var p: model.Player = .{ .ticket = 3, .frame_revision = 10, .frame = frame };
    app.acceptSnapshot(.{ .player = p });
    try std.testing.expectEqual(@as(?u64, 9), app.pre_seek_revision);
    p.ticket = 4;
    p.frame = null;
    app.acceptSnapshot(.{ .player = p });
    try std.testing.expectEqual(@as(?u64, 9), app.pre_seek_revision);
    p.frame = frame;
    app.acceptSnapshot(.{ .player = p });
    try std.testing.expectEqual(@as(?u64, null), app.pre_seek_revision);
    p.frame_revision = 9;
    app.acceptSnapshot(.{ .player = p });
    try std.testing.expect(app.stagePlayer().frame != null);
}

const TimerTransition = enum { close_during_open, open_during_close, open_at_startup, replace_during_poll };

fn checkTimerTransition(mode: TimerTransition) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Harness = struct {
        mode: TimerTransition,
        reopened: bool = false,
        complete: bool = false,
        polls: usize = 0,
        interval: ?u32 = null,
        has_player: bool = false,

        fn dispatch(raw: *anyopaque, action: model.Action) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const app = active.?;
            if (!app.main_ready) return;
            switch (action) {
                .browse => |b| switch (b.route.kind) {
                    .home => if (self.mode == .open_at_startup) {
                        app.openPlayer("sm9", null);
                    } else {
                        _ = win.SetWindowTextW(child(app.main, .query), w("sm9"));
                        _ = win.PostMessageW(app.main, 0x111, @backingInt(Id.search), 0);
                    },
                    .video => _ = win.PostMessageW(app.main, 0x111, @backingInt(Id.play), 0),
                    else => {},
                },
                .open_player => switch (self.mode) {
                    .close_during_open => {
                        _ = win.SendMessageW(app.player, 0x10, 0, 0);
                        self.complete = true;
                    },
                    .open_during_close => if (self.reopened) {
                        self.complete = true;
                    } else {
                        _ = win.PostMessageW(app.player, 0x10, 0, 0);
                    },
                    .open_at_startup => self.complete = true,
                    .replace_during_poll => self.complete = self.reopened,
                },
                .close_player => if (self.mode == .open_during_close and !self.reopened) {
                    self.reopened = true;
                    app.openPlayer("sm10", null);
                },
                else => {},
            }
        }

        fn poll(raw: *anyopaque) model.Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const app = active.?;
            self.polls += 1;
            if (self.mode == .replace_during_poll and app.player_ready and !self.reopened) {
                const old_ticket = app.player_ticket;
                self.reopened = true;
                _ = win.SendMessageW(app.main, 0x111, @backingInt(Id.play), 0);
                return .{ .player = .{ .ticket = old_ticket, .state = .ready, .paused = true } };
            }
            if (self.complete or self.polls >= 15) {
                if (self.complete and self.interval == null) {
                    self.interval = app.poll_interval;
                    self.has_player = app.player_ready;
                }
                _ = win.PostMessageW(app.main, 0x10, 0, 0);
            }
            return .{};
        }
    };
    var h: Harness = .{ .mode = mode };
    try run(.{ .context = &h, .poll = Harness.poll, .dispatch = Harness.dispatch });
    try std.testing.expectEqual(mode != .close_during_open, h.has_player);
    const expected: u32 = if (mode == .close_during_open) 120 else 16;
    try std.testing.expectEqual(expected, h.interval orelse return error.TransitionNotObserved);
}

test "an open callback may close the player without leaving the browser's timer fast" {
    try checkTimerTransition(.close_during_open);
}

test "a close callback may open a player without slowing its timer" {
    try checkTimerTransition(.open_during_close);
}

test "an initial browse callback may open a player before the message loop starts" {
    try checkTimerTransition(.open_at_startup);
}

test "a superseded poll result cannot change the new player's timer" {
    try checkTimerTransition(.replace_during_poll);
}

test "direct playback transaction composes nested toggles and relative seeks for one ticket" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Probe = struct {
        phase: enum { initial, toggling, seeking, replacing, new_player, done } = .initial,
        polls: u32 = 0,
        ticket: u64 = 0,
        opens: u8 = 0,
        closes: u8 = 0,
        pauses: [4]bool = undefined,
        pause_count: usize = 0,
        seeks: [2]u64 = undefined,
        seek_count: usize = 0,
        in_callback: bool = false,
        invalid: bool = false,

        fn dispatch(ctx: *anyopaque, action: model.Action) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.in_callback) self.invalid = true;
            self.in_callback = true;
            defer self.in_callback = false;
            const app = active.?;
            switch (action) {
                .browse => |b| if (b.route.kind == .home) app.openPlayer("sm9", null),
                .open_player => |p| {
                    self.opens += 1;
                    if (p.ticket <= self.ticket or p.ticket != app.player_ticket) self.invalid = true;
                    self.ticket = p.ticket;
                },
                .close_player => self.closes += 1,
                .pause => |v| {
                    if (self.pause_count == self.pauses.len) {
                        self.invalid = true;
                        return;
                    }
                    self.pauses[self.pause_count] = v;
                    self.pause_count += 1;
                    if (self.phase == .toggling and self.pause_count == 1) {
                        _ = msg(app.player, 0x111, @backingInt(Id.pause), 0);
                    } else if (self.phase == .replacing and self.pause_count == 3) {
                        _ = msg(app.player, 0x111, @backingInt(Id.pause), 0);
                        app.openPlayer("sm10", null);
                    }
                },
                .seek_ms => |at| {
                    if (self.seek_count == self.seeks.len) {
                        self.invalid = true;
                        return;
                    }
                    self.seeks[self.seek_count] = at;
                    self.seek_count += 1;
                    if (self.seek_count == 1) {
                        // A nested message loop uses the same keyboard handler.
                        var key = std.mem.zeroes(win.Msg);
                        key.hwnd = child(app.player, .seek);
                        key.message = 0x100;
                        key.wp = 0x27;
                        if (!preTranslate(app, &key, true)) self.invalid = true;
                    }
                },
                else => {},
            }
        }

        fn poll(ctx: *anyopaque) model.Snapshot {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.in_callback) self.invalid = true;
            self.in_callback = true;
            defer self.in_callback = false;
            self.polls += 1;
            const app = active.?;
            const seek = child(app.player, .seek);
            if (self.polls > 60 or self.invalid) {
                _ = win.PostMessageW(app.main, 0x10, 0, 0);
            } else switch (self.phase) {
                .initial => if (win.IsWindowEnabled(seek) != 0) {
                    self.phase = .toggling;
                    _ = win.PostMessageW(app.player, 0x111, @backingInt(Id.pause), 0);
                },
                .toggling => if (self.pause_count == 2) {
                    self.phase = .seeking;
                    _ = win.SetFocus(seek);
                    _ = win.PostMessageW(seek, 0x100, 0x27, 1); // Right, +5 seconds.
                },
                .seeking => if (self.seek_count == 2) {
                    self.phase = .replacing;
                    _ = win.PostMessageW(app.player, 0x111, @backingInt(Id.pause), 0);
                },
                .replacing => if (self.opens == 2 and win.IsWindowEnabled(seek) != 0) {
                    self.phase = .new_player;
                    _ = win.PostMessageW(app.player, 0x111, @backingInt(Id.pause), 0);
                },
                .new_player => if (self.pause_count == 4) {
                    self.phase = .done;
                    _ = win.PostMessageW(app.main, 0x10, 0, 0);
                },
                .done => {},
            }
            return .{ .player = .{ .ticket = self.ticket, .state = .ready, .position_ms = 1000, .duration_ms = 30000 } };
        }
    };
    var probe: Probe = .{};
    try run(.{ .context = &probe, .dispatch = Probe.dispatch, .poll = Probe.poll });
    try std.testing.expect(!probe.invalid and probe.phase == .done and probe.opens == 2 and probe.closes == 1);
    try std.testing.expectEqual(@as(usize, 2), probe.seek_count);
    try std.testing.expectEqual(@as(usize, 4), probe.pause_count);
    std.debug.print("Direct input produced toggles {any} and seek targets {any} ms.\n", .{ probe.pauses, probe.seeks });
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, true }, &probe.pauses);
    try std.testing.expectEqualSlices(u64, &.{ 6000, 11000 }, &probe.seeks);
}

const PaintTransition = enum { close_in_rebuild, replace_in_transport };

fn checkNestedPaint(mode: PaintTransition) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Probe = struct {
        const Subclass = *const fn (H, u32, usize, isize, usize, usize) callconv(.winapi) isize;
        extern "comctl32" fn SetWindowSubclass(H, Subclass, usize, usize) callconv(.winapi) i32;
        extern "comctl32" fn RemoveWindowSubclass(H, Subclass, usize) callconv(.winapi) i32;
        extern "comctl32" fn DefSubclassProc(H, u32, usize, isize) callconv(.winapi) isize;

        mode: PaintTransition,
        ticket: ?u64 = null,
        stage: H = null,
        polls: usize = 0,
        primed: bool = false,
        published: bool = false,
        armed: bool = false,
        inside_control: bool = false,
        nested_paint: bool = false,
        notified: bool = false,
        nested_callback: bool = false,
        interval: ?u32 = null,
        replacement_correct: bool = false,

        fn hook(h: H, msg_id: u32, wp: usize, lp: isize, role: usize, raw: usize) callconv(.winapi) isize {
            const self: *@This() = @ptrFromInt(raw);
            if (msg_id == 0x82) _ = RemoveWindowSubclass(h, hook, role); // WM_NCDESTROY
            if (role == 1 and msg_id == 0x0f and self.inside_control) self.nested_paint = true;
            if (role == 2 and msg_id == 0x0c and self.armed) { // WM_SETTEXT
                self.armed = false;
                self.inside_control = true;
                defer self.inside_control = false;
                _ = win.InvalidateRect(self.stage, null, 0);
                _ = win.UpdateWindow(self.stage);
                if (!active.?.player_ready) return 0;
                return DefSubclassProc(h, msg_id, wp, lp);
            }
            return DefSubclassProc(h, msg_id, wp, lp);
        }

        fn dispatch(raw: *anyopaque, command: model.Action) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const app = active.?;
            switch (command) {
                .browse => |b| if (b.route.kind == .home) app.openPlayer("sm9", null),
                .open_player => |p| if (self.ticket == null) {
                    self.ticket = p.ticket;
                    self.stage = child(app.player, .stage);
                    const control = child(app.player, if (self.mode == .close_in_rebuild) .player_title else .pause);
                    if (SetWindowSubclass(self.stage, hook, 1, @intFromPtr(self)) == 0 or
                        SetWindowSubclass(control, hook, 2, @intFromPtr(self)) == 0)
                        _ = win.PostMessageW(app.main, 0x10, 0, 0);
                },
                else => {},
            }
        }

        fn presented(raw: *anyopaque, ticket: u64, revision: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (ticket != self.ticket or revision != 2 or self.notified) return;
            self.notified = true;
            self.nested_callback = self.inside_control;
            const app = active.?;
            if (self.mode == .close_in_rebuild) {
                _ = win.SendMessageW(app.player, 0x10, 0, 0);
            } else {
                app.openPlayer("sm10", null); // Reuse the same HWND with a new ticket.
            }
        }

        fn poll(raw: *anyopaque) model.Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const app = active.?;
            self.polls += 1;
            if (self.notified or self.polls > 15) {
                self.interval = app.poll_interval;
                if (self.mode == .replace_in_transport and app.player_ready and app.player_ticket != self.ticket) {
                    var text: [16]u16 = undefined;
                    const n = win.GetWindowTextW(child(app.player, .level), &text, text.len);
                    self.replacement_correct = n == 3 and std.mem.eql(u16, text[0..3], w("80%"));
                } else self.replacement_correct = self.mode == .close_in_rebuild and !app.player_ready;
                _ = win.PostMessageW(app.main, 0x10, 0, 0);
                return .{};
            }
            const ticket = self.ticket orelse return .{};
            var p: model.Player = .{ .ticket = ticket, .revision = 1, .state = .ready };
            if (!self.primed) {
                self.primed = true;
            } else {
                self.armed = !self.published;
                self.published = true;
                if (self.mode == .close_in_rebuild) p.revision = 2 else p.paused = true;
                p.title = "合成映像";
                p.volume = 27;
                p.frame_revision = 2;
                p.frame = .{ .width = 1, .height = 1, .stride = 4, .pixels = &.{ 255, 0, 0, 255 } };
            }
            return .{ .player = p };
        }
    };
    var probe: Probe = .{ .mode = mode };
    try run(.{ .context = &probe, .poll = Probe.poll, .dispatch = Probe.dispatch, .on_presented = Probe.presented });
    const expected: u32 = if (mode == .close_in_rebuild) 120 else 16;
    std.debug.print("Nested paint {s}: WM_PAINT {}, callback {}, inside WM_SETTEXT {}, timer {?d} ms, player controls correct {}.\n", .{
        @tagName(mode), probe.nested_paint, probe.notified, probe.nested_callback, probe.interval, probe.replacement_correct,
    });
    if (!probe.nested_paint or !probe.notified or probe.nested_callback or probe.interval != expected or !probe.replacement_correct)
        return error.NestedPresentationState;
}

test "closing after a nested frame paint preserves the idle timer" {
    try checkNestedPaint(.close_in_rebuild);
}

test "replacement after a nested frame paint preserves new controls and timer" {
    try checkNestedPaint(.replace_in_transport);
}
