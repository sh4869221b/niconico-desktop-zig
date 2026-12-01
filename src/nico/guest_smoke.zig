//! A bounded, opt-in check of the public guest APIs. Only parsed facts leave
//! this module. The production client owns authorization and destination checks.
const std = @import("std");
const catalog = @import("catalog.zig");
const common = @import("common.zig");
const details = @import("details.zig");
const playback = @import("playback.zig");
const hls = @import("hls.zig");
const http = @import("http.zig");
const Client = @import("client.zig").Client;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    video_id: []const u8,
    listing: catalog.Listing,
};

pub const Status = enum { passed, failed, skipped };
pub const Reason = enum {
    stopped,
    access_denied,
    sign_in_required,
    rate_limited,
    redirected,
    not_found,
    request_rejected,
    service_error,
    transport_error,
    timed_out,
    canceled,
    request_limit,
    resource_limit,
    invalid_response,
    unavailable,
    unsupported,
};

fn Check(comptime Facts: type) type {
    return struct {
        status: Status = .skipped,
        reason: ?Reason = .stopped,
        facts: ?Facts = null,
    };
}

const CatalogFacts = struct {
    source: catalog.Source,
    raw_rows: usize,
    parsed_items: usize,
    video_items: usize,
    total_available: bool,
    items_with_known_tags: usize,
    items_with_nonempty_tags: usize,
    items_with_duration: usize,
    pagination_known: bool,

    fn fromPage(page: catalog.Page) CatalogFacts {
        var facts: CatalogFacts = .{
            .source = page.source,
            .raw_rows = page.raw_count,
            .parsed_items = page.items.len,
            .video_items = 0,
            .total_available = page.total != null,
            .items_with_known_tags = 0,
            .items_with_nonempty_tags = 0,
            .items_with_duration = 0,
            .pagination_known = page.pagination_known,
        };
        for (page.items) |item| {
            if (item.kind == .video) facts.video_items += 1;
            if (item.tags) |tags| {
                facts.items_with_known_tags += 1;
                if (tags.len != 0) facts.items_with_nonempty_tags += 1;
            }
            if (item.duration_seconds != null) facts.items_with_duration += 1;
        }
        return facts;
    }
};

const DetailsFacts = struct {
    parsed_title_nonempty: bool,
    duration_available: bool,
    tags_available: bool,
    posted_at_available: bool,
    view_count_available: bool,
    publisher_available: bool,
};

const CommentsFacts = struct { parsed_comments: usize, comments_with_commands: usize };
const ManifestFacts = struct {
    playlist_kind: std.meta.Tag(hls.Playlist),
    variants: ?usize = null,
    segments: ?usize = null,
    audio_renditions: ?usize = null,
    ended: ?bool = null,
    has_segment_init_map: ?bool = null,
};

pub const Report = struct {
    requests: usize = 0,
    stopped_http_status: ?u16 = null,
    search: Check(CatalogFacts) = .{},
    details: Check(DetailsFacts) = .{},
    public_list: Check(CatalogFacts) = .{},
    comments: Check(CommentsFacts) = .{},
    hls_manifest: Check(ManifestFacts) = .{},

    pub fn passed(self: Report) bool {
        return self.search.status == .passed and self.details.status == .passed and
            self.public_list.status == .passed and self.comments.status == .passed and self.hls_manifest.status == .passed;
    }
};

fn failureReason(err: anyerror) Reason {
    return switch (err) {
        error.AccessDenied => .access_denied,
        error.SignInRequired => .sign_in_required,
        error.RateLimited => .rate_limited,
        error.Redirected => .redirected,
        error.NotFound => .not_found,
        error.RequestRejected => .request_rejected,
        error.ServiceFailure => .service_error,
        error.NetworkFailure => .transport_error,
        error.TimedOut, error.Timeout => .timed_out,
        error.Canceled => .canceled,
        error.OutOfMemory, error.ResponseTooLarge => .resource_limit,
        error.NoPlayableTracks, error.CommentsUnavailable, error.MissingDeliveryGrant, error.VideoUnavailable => .unavailable,
        error.UnsupportedDeliveryUrl, error.InvalidDeliveryUrl, error.UnapprovedEndpoint, error.UnsupportedEncryption, error.UnsupportedPlaylist, error.UnsupportedEncoding => .unsupported,
        else => .invalid_response,
    };
}

const Meter = struct {
    upstream: http.Transport,
    report: *Report,
    stopped: ?Reason = null,

    fn send(context: *anyopaque, arena: Allocator, request: http.Request) anyerror!http.Response {
        const self: *Meter = @ptrCast(@alignCast(context));
        if (self.stopped != null) return error.SmokeStopped;
        if (self.report.requests == 7) {
            self.stopped = .request_limit;
            return error.SmokeStopped;
        }
        self.report.requests += 1;
        const response = self.upstream.send(arena, request) catch |err| {
            // A transport can return arbitrary error names. Keep those private.
            self.stopped = switch (err) {
                error.Canceled, error.TimedOut, error.Timeout, error.OutOfMemory, error.InvalidResponse, error.ResponseTooLarge => failureReason(err),
                else => .transport_error,
            };
            return error.SmokeStopped;
        };
        common.status(response.status) catch |err| {
            if (response.status >= 100 and response.status <= 599) self.report.stopped_http_status = response.status;
            self.stopped = failureReason(err);
            return error.SmokeStopped;
        };
        return response;
    }

    fn failed(self: *Meter, err: anyerror) Reason {
        if (self.stopped) |why| return why;
        const why = failureReason(err);
        // Service envelopes and XML can report a refusal in a successful HTTP response.
        switch (err) {
            error.AccessDenied,
            error.SignInRequired,
            error.Redirected,
            error.RateLimited,
            error.RequestRejected,
            error.NotFound,
            error.ServiceFailure,
            error.VideoUnavailable,
            error.TimedOut,
            error.Canceled,
            error.OutOfMemory,
            error.NetworkFailure,
            => self.stopped = why,
            else => {},
        }
        return why;
    }

    fn record(self: *Meter, check: anytype, result: anytype) void {
        if (result) |facts| {
            check.* = .{ .status = .passed, .reason = null, .facts = facts };
        } else |err| {
            check.* = .{ .status = .failed, .reason = self.failed(err) };
        }
    }
};

fn searchFacts(arena: Allocator, client: Client) !CatalogFacts {
    return .fromPage(try catalog.search(arena, client, .{ .term = "音楽", .mode = .tag, .sort = .popular }));
}

fn detailFacts(arena: Allocator, client: Client, id: []const u8) !DetailsFacts {
    const d = try details.load(arena, client, id);
    return .{
        .parsed_title_nonempty = common.trimSpace(d.title).len != 0,
        .duration_available = d.duration_seconds != null,
        .tags_available = d.tags != null,
        .posted_at_available = d.posted_at != null,
        .view_count_available = d.views != null,
        .publisher_available = d.publisher != null,
    };
}

fn listFacts(arena: Allocator, client: Client, listing: catalog.Listing) !CatalogFacts {
    return .fromPage(try catalog.list(arena, client, listing));
}

fn commentFacts(arena: Allocator, client: Client, watch: playback.Watch) !CommentsFacts {
    const comments = try playback.comments(arena, client, watch);
    var with_commands: usize = 0;
    for (comments) |comment| {
        if (comment.commands.len != 0) with_commands += 1;
    }
    return .{ .parsed_comments = comments.len, .comments_with_commands = with_commands };
}

fn manifestFacts(arena: Allocator, client: Client, watch: playback.Watch) !ManifestFacts {
    const source = try playback.open(arena, client, watch, .auto);
    switch (try hls.manifest(arena, client, source.playlist, source.delivery_cookie)) {
        .master => |m| {
            var audio: usize = 0;
            for (m.renditions) |r| {
                if (r.kind == .audio) audio += 1;
            }
            return .{ .playlist_kind = .master, .variants = m.variants.len, .audio_renditions = audio };
        },
        .media => |m| {
            const has_map = for (m.segments) |segment| {
                if (segment.init != null) break true;
            } else false;
            return .{ .playlist_kind = .media, .segments = m.segments.len, .ended = m.ended, .has_segment_init_map = has_map };
        },
    }
}

/// Both identifiers are checked before the first network call. Empty, valid
/// service results have a parsed count of zero. Unattempted checks stay skipped.
pub fn run(arena: Allocator, client: Client, options: Options) !Report {
    if (!common.validVideoId(options.video_id)) return error.InvalidVideoId;
    const listing: catalog.Listing = .{ .kind = options.listing.kind, .id = options.listing.id, .page = options.listing.page };
    switch (listing.kind) {
        .own_mylist, .own_mylists => return error.InvalidListingKind,
        .user_videos, .user_mylists, .mylist, .user_series, .series => {},
    }

    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    _ = try catalog.listingUrl(tmp, listing);
    const now = std.math.cast(u64, std.Io.Clock.real.now(client.io).toMilliseconds()) orelse return error.InvalidClock;

    var report: Report = .{};
    var meter: Meter = .{ .upstream = client.transport, .report = &report };
    const guest: Client = .{ .io = client.io, .transport = .{ .context = &meter, .sendFn = Meter.send } };
    meter.record(&report.search, searchFacts(tmp, guest));
    if (meter.stopped != null) return report;
    _ = scratch.reset(.free_all);
    meter.record(&report.details, detailFacts(tmp, guest, options.video_id));
    if (meter.stopped != null) return report;
    _ = scratch.reset(.free_all);
    meter.record(&report.public_list, listFacts(tmp, guest, listing));
    if (meter.stopped != null) return report;
    _ = scratch.reset(.free_all);

    var watch_memory = std.heap.ArenaAllocator.init(arena);
    defer watch_memory.deinit();
    const watch = playback.watch(watch_memory.allocator(), guest, options.video_id, now) catch |err| {
        const why = meter.failed(err);
        report.comments = .{ .status = .failed, .reason = why };
        report.hls_manifest = .{ .status = .failed, .reason = why };
        return report;
    };
    meter.record(&report.comments, commentFacts(tmp, guest, watch));
    if (meter.stopped != null) return report;
    _ = scratch.reset(.free_all);
    meter.record(&report.hls_manifest, manifestFacts(tmp, guest, watch));
    return report;
}

test "the transport rejects an eighth request before dispatch" {
    const Counter = struct {
        calls: usize = 0,

        fn send(context: *anyopaque, _: Allocator, _: http.Request) anyerror!http.Response {
            const counter: *@This() = @ptrCast(@alignCast(context));
            counter.calls += 1;
            return .{ .status = 200, .body = "" };
        }
    };
    var counter: Counter = .{};
    var report: Report = .{};
    var meter: Meter = .{ .upstream = .{ .context = &counter, .sendFn = Counter.send }, .report = &report };
    const local: http.Request = .{ .method = .GET, .url = "unused", .headers = &.{}, .limit = 1 };
    for (0..7) |_| _ = try Meter.send(&meter, std.testing.allocator, local);
    try std.testing.expectError(error.SmokeStopped, Meter.send(&meter, std.testing.allocator, local));
    try std.testing.expectEqual(.request_limit, meter.stopped.?);
    try std.testing.expectEqual(7, counter.calls);
    try std.testing.expectEqual(7, report.requests);
    try std.testing.expectEqual(null, report.stopped_http_status);
}
