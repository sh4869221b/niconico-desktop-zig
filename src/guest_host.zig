//! Asynchronous controller for the guest desktop. UI callbacks only exchange
//! queued requests and owned views. Superseded I/O is canceled by a supervisor.
const std = @import("std");
const model = @import("ui/model.zig");
const view = @import("guest_view.zig");
const Client = @import("nico/client.zig").Client;
const http = @import("nico/http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Controller = struct {
    pages: Lane(model.Page),
    players: Lane(model.Player),
    preferences: model.Preferences = .{},
    login_status: []const u8 = "ゲスト（未ログイン）",

    /// The address of this controller is stable until deinit. The allocator
    /// and the guest client's transport are shared by the two workers.
    pub fn init(self: *Controller, allocator: Allocator, io: Io, client: Client) !void {
        self.* = .{
            .pages = .{ .allocator = allocator, .io = io, .client = client },
            .players = .{ .allocator = allocator, .io = io, .client = client },
        };
        try self.pages.start();
        errdefer self.deinit();
        try self.players.start();
    }

    /// Called after the UI closes, before releasing the transport or allocator.
    pub fn deinit(self: *Controller) void {
        self.pages.stop();
        self.players.stop();
        self.pages.join();
        self.players.join();
    }

    pub fn host(self: *Controller) model.Host {
        return .{
            .context = self,
            .dispatch = dispatch,
            .poll = poll,
            .initial_preferences = self.preferences,
            .prepare_route = view.routeForHistory,
        };
    }

    fn dispatch(context: *anyopaque, action: model.Action) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        switch (action) {
            .browse => |b| self.pages.request(b.ticket, b.route),
            .open_player => |p| self.players.request(p.ticket, .{ .kind = .video, .key = p.video_id }),
            .close_player => self.players.request(0, null),
            .save => self.pages.setNotice("この版では登録の保存は未対応です。"),
            .login, .recheck_login => self.login_status = "ゲスト（アプリ内ログインは未対応です）",
            .block => self.players.setNotice("この版ではコメント投稿者の NG 登録は未対応です。"),
            .pause, .seek_ms, .mute, .volume => self.players.setNotice("動画と音声の再生操作は未対応です。"),
            .preferences => |p| self.preferences = p,
        }
    }

    fn poll(context: *anyopaque) model.Snapshot {
        const self: *Controller = @ptrCast(@alignCast(context));
        return .{ .page = self.pages.poll(), .player = self.players.poll(), .login_status = self.login_status };
    }
};

const Request = struct {
    generation: u64,
    ticket: u64,
    route: model.Route,
};

fn Lane(comptime Value: type) type {
    return struct {
        const Self = @This();
        const Publication = struct {
            value: Value = .{},
            memory: ?std.heap.ArenaAllocator = null,

            fn deinit(p: *Publication) void {
                if (p.memory) |*arena| arena.deinit();
            }
        };

        allocator: Allocator,
        io: Io,
        client: Client,
        supervisor: ?Io.Future(void) = null,

        mutex: Io.Mutex = .init,
        wake: Io.Condition = .init,
        stopping: bool = false,
        changed: bool = false,
        generation: u64 = 0,
        queued: ?Request = null,
        pending: ?Publication = null,
        notice: ?[]const u8 = null,
        notice_changed: bool = false,

        // Only the UI thread releases the previously displayed view.
        displayed: Publication = .{},
        revision: u64 = 0,

        fn start(self: *Self) !void {
            self.supervisor = try self.io.concurrent(supervise, .{self});
        }

        fn stop(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.wake.signal(self.io);
            self.mutex.unlock(self.io);
        }

        fn join(self: *Self) void {
            if (self.supervisor) |*task| task.await(self.io);
            self.supervisor = null;
            if (self.queued) |job| self.allocator.free(job.route.key);
            if (self.pending) |*p| p.deinit();
            self.displayed.deinit();
            self.queued = null;
            self.pending = null;
            self.displayed = .{};
        }

        fn request(self: *Self, ticket: u64, route: ?model.Route) void {
            var value: Value = .{ .ticket = ticket };
            var owned: ?model.Route = null;
            if (route) |r| {
                if (self.allocator.dupe(u8, r.key)) |key| {
                    owned = r;
                    owned.?.key = key;
                    value.state = .loading;
                } else |_| {
                    value.state = .failed;
                    value.status = view.errorText(error.OutOfMemory);
                }
            }
            self.mutex.lockUncancelable(self.io);
            const replaced = self.queued;
            var discarded = self.pending;
            self.generation +%= 1;
            self.queued = if (owned) |copy| .{ .generation = self.generation, .ticket = ticket, .route = copy } else null;
            self.pending = .{ .value = value };
            self.notice = null;
            self.changed = true;
            self.wake.signal(self.io);
            self.mutex.unlock(self.io);

            if (replaced) |job| self.allocator.free(job.route.key);
            if (discarded) |*p| p.deinit();
        }

        fn setNotice(self: *Self, message: []const u8) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.notice) |previous| if (std.mem.eql(u8, previous, message)) return;
            self.notice = message;
            self.notice_changed = true;
        }

        fn poll(self: *Self) Value {
            self.mutex.lockUncancelable(self.io);
            const pending = self.pending;
            const notice = self.notice;
            const changed = self.notice_changed;
            self.pending = null;
            self.notice_changed = false;
            self.mutex.unlock(self.io);
            if (pending) |publication| {
                self.displayed.deinit();
                self.displayed = publication;
            }
            if (pending != null or changed) self.revision +%= 1;
            var result = self.displayed.value;
            result.revision = self.revision;
            if (notice) |message| result.status = message;
            return result;
        }

        fn supervise(self: *Self) void {
            var active: ?Io.Future(void) = null;
            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (!self.changed and !self.stopping) self.wake.waitUncancelable(self.io, &self.mutex);
                self.mutex.unlock(self.io);
                if (active) |*task| {
                    task.cancel(self.io);
                    active = null;
                }
                // Requests can arrive during cancellation. Take only the most
                // recent one after the earlier job has relinquished its input.
                self.mutex.lockUncancelable(self.io);
                if (self.stopping) {
                    self.mutex.unlock(self.io);
                    return;
                }
                const next = self.queued;
                self.queued = null;
                self.changed = false;
                self.mutex.unlock(self.io);
                if (next) |job| {
                    active = self.io.concurrent(load, .{ self, job }) catch {
                        self.allocator.free(job.route.key);
                        self.publish(job.generation, .{ .value = .{
                            .ticket = job.ticket,
                            .state = .failed,
                            .status = "バックグラウンド処理を開始できませんでした。",
                        } });
                        continue;
                    };
                }
            }
        }

        fn current(self: *Self, generation: u64) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return !self.stopping and self.generation == generation;
        }

        const Transport = struct {
            lane: *Self,
            generation: u64,

            // A request superseded between service calls cannot fetch another
            // resource, even if an injected transport completed despite cancel.
            fn send(context: *anyopaque, arena: Allocator, req: http.Request) anyerror!http.Response {
                const t: *@This() = @ptrCast(@alignCast(context));
                if (!t.lane.current(t.generation)) return error.Canceled;
                const reply = try t.lane.client.transport.send(arena, req);
                if (!t.lane.current(t.generation)) return error.Canceled;
                return reply;
            }
        };

        fn load(self: *Self, job: Request) void {
            defer self.allocator.free(job.route.key);
            if (!self.current(job.generation)) return;
            var transport: Transport = .{ .lane = self, .generation = job.generation };
            const client: Client = .{ .io = self.client.io, .transport = .{ .context = &transport, .sendFn = Transport.send } };
            var memory = std.heap.ArenaAllocator.init(self.allocator);
            // The view mapper places public display data in this arena, and
            // releases its service response storage before returning.
            const loaded = if (Value == model.Page)
                view.page(memory.allocator(), client, job.route)
            else
                view.player(memory.allocator(), client, job.route.key);
            var value = loaded catch |err| {
                memory.deinit();
                self.publish(job.generation, .{ .value = .{ .ticket = job.ticket, .state = .failed, .status = view.errorText(err) } });
                return;
            };
            value.ticket = job.ticket;
            self.publish(job.generation, .{ .value = value, .memory = memory });
        }

        fn publish(self: *Self, generation: u64, result: Publication) void {
            self.mutex.lockUncancelable(self.io);
            var discarded: ?Publication = result;
            if (!self.stopping and self.generation == generation) {
                discarded = self.pending;
                self.pending = result;
                self.notice = null;
            }
            self.mutex.unlock(self.io);
            if (discarded) |*p| p.deinit();
        }
    };
}

test "a request whose key cannot be copied publishes its failed ticket without fetching" {
    const Counter = std.atomic.Value(usize);
    const Local = struct {
        fn send(context: *anyopaque, _: Allocator, _: http.Request) !http.Response {
            const count: *Counter = @ptrCast(@alignCast(context));
            _ = count.fetchAdd(1, .monotonic);
            return error.UnexpectedFixtureRequest;
        }
    };
    var count: Counter = .init(0);
    var space: [0]u8 = .{};
    var empty = std.heap.FixedBufferAllocator.init(&space);
    const io = std.testing.io;
    var controller: Controller = undefined;
    try controller.init(empty.allocator(), io, .{ .io = io, .transport = .{ .context = &count, .sendFn = Local.send } });
    {
        defer controller.deinit();
        const ui = controller.host();
        ui.dispatch(ui.context, .{ .browse = .{ .ticket = 5, .route = .{ .kind = .keyword, .key = "sample" } } });
        const page = ui.poll(ui.context).page;
        try std.testing.expectEqual(model.Load.failed, page.state);
        try std.testing.expectEqual(5, page.ticket);
        try std.testing.expectEqualStrings(view.errorText(error.OutOfMemory), page.status);
    }
    try std.testing.expectEqual(0, count.load(.monotonic));
}
