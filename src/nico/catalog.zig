//! Niconico search and collection APIs. Allocate each operation in an arena.
//! Page numbers are one-based. Unavailable videos retain their server positions.
const std = @import("std");
const common = @import("common.zig");
const details = @import("details.zig");

const Allocator = std.mem.Allocator;
const Json = common.Json;
const trim = common.trimSpace;
const api = "https://nvapi.nicovideo.jp";
const home = "https://www.nicovideo.jp/";
const snapshot = "https://snapshot.search.nicovideo.jp/api/v2/snapshot/video/contents/search";
const snapshot_fields = "contentId,title,lengthSeconds,viewCounter,commentCounter,thumbnailUrl,tags,userId,channelId,startTime,lastCommentTime,likeCounter,mylistCounter";
pub const search_page_size = 32;
pub const max_page = 4167;
pub const snapshot_limit = 100000;

pub const SearchMode = enum { keyword, tag };

pub const Sort = enum {
    popular,
    recommended,
    posted,
    views,
    last_comment,
    likes,
    comments,
    mylists,
    duration,

    const Keys = struct { web: []const u8, api: []const u8, index: ?[]const u8 };
    fn keys(sort: Sort) Keys {
        return switch (sort) {
            .popular => .{ .web = "", .api = "hot", .index = null },
            .recommended => .{ .web = "personalized", .api = "personalized", .index = null },
            .posted => .{ .web = "f", .api = "registeredAt", .index = "startTime" },
            .views => .{ .web = "v", .api = "viewCount", .index = "viewCounter" },
            .last_comment => .{ .web = "n", .api = "lastCommentTime", .index = "lastCommentTime" },
            .likes => .{ .web = "likeCount", .api = "likeCount", .index = "likeCounter" },
            .comments => .{ .web = "r", .api = "commentCount", .index = "commentCounter" },
            .mylists => .{ .web = "m", .api = "mylistCount", .index = "mylistCounter" },
            .duration => .{ .web = "l", .api = "duration", .index = "lengthSeconds" },
        };
    }

    pub fn fromWeb(value: []const u8) ?Sort {
        if (equal(value, "hot") or equal(value, "hotLikeAndMylist")) return .popular;
        for (std.enums.values(Sort)) |sort| if (equal(value, sort.keys().web)) return sort;
        return null;
    }

    pub fn webKey(sort: Sort) []const u8 {
        return sort.keys().web;
    }

    pub fn directional(sort: Sort) bool {
        return sort.keys().index != null;
    }
};

pub const Search = struct {
    term: []const u8,
    mode: SearchMode = .keyword,
    sort: Sort = .popular,
    ascending: bool = false,
    page: u16 = 1,
};

pub const ListingKind = enum {
    user_videos,
    user_mylists,
    mylist,
    own_mylists,
    own_mylist,
    user_series,
    series,

    pub fn pageSize(kind: ListingKind) u16 {
        return switch (kind) {
            .user_videos, .mylist, .series => 100,
            else => 24,
        };
    }
    fn own(kind: ListingKind) bool {
        return kind == .own_mylists or kind == .own_mylist;
    }
    fn isSeries(kind: ListingKind) bool {
        return kind == .series or kind == .user_series;
    }
};

/// Optional structured details for displaying a failed collection request without its URL or response body.
pub const ListingDiagnostic = struct {
    page: u16 = 1,
    attempt: u8 = 1,
    format: ?enum { syntax, envelope, status, missing_data, missing_contents, row_shape } = null,
};
pub const Listing = struct {
    kind: ListingKind,
    id: []const u8 = "",
    page: u16 = 1,
    diagnostic: ?*ListingDiagnostic = null,
};
pub const Source = enum { public, account, snapshot };
pub const Publisher = struct {
    kind: enum { user, channel, unknown },
    id: []const u8,
    name: []const u8,
    url: []const u8,
};

pub const Card = struct {
    kind: enum { video, mylist, own_mylist, series, unavailable } = .unavailable,
    id: []const u8 = "",
    title: []const u8 = "現在表示できない動画",
    url: []const u8 = "",
    publisher: ?Publisher = null,
    thumbnail: []const u8 = "",
    masked: bool = false,
    /// Null means the response did not establish the tags. An empty list is authoritative.
    tags: ?[]const []const u8 = null,
    duration_seconds: ?u64 = null,
    views: ?u64 = null,
    comments: ?u64 = null,
    likes: ?u64 = null,
    mylists: ?u64 = null,
    posted_at: []const u8 = "",
    last_comment_at: []const u8 = "",
    item_count: ?u64 = null,
    is_public: ?bool = null,
};

pub const Page = struct {
    source: Source,
    page: u16,
    page_size: u16,
    items: []Card,
    raw_count: usize,
    title: []const u8 = "",
    description: []const u8 = "",
    description_markup: []const u8 = "",
    publisher: ?Publisher = null,
    total: ?u64 = null,
    more: bool = false,
    pagination_known: bool = false,
    contains_private_series: bool = false,
    tags_enriched: bool = false,
    filter_term: ?[]const u8 = null,
};

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn stringField(value: Json, key: []const u8) []const u8 {
    return common.string(common.field(value, key));
}
fn countField(value: Json, key: []const u8) ?u64 {
    return common.natural(common.field(value, key));
}
fn validTerm(term: []const u8) bool {
    if (term.len == 0 or term.len > 2000 or equal(term, ".") or equal(term, "..")) return false;
    const view = std.unicode.Utf8View.init(term) catch return false;
    var it = view.iterator();
    var count: usize = 0;
    var visible = false;
    while (it.nextCodepoint()) |cp| {
        count += 1;
        if (count > 500 or cp < 32 or (cp >= 0x7f and cp <= 0x9f)) return false;
        visible = visible or !common.isSpace(cp);
    }
    return visible;
}
fn validatePage(page: u16) !void {
    if (page < 1 or page > max_page) return error.InvalidPage;
}

pub fn searchUrl(arena: Allocator, query: Search) ![]const u8 {
    try validatePage(query.page);
    if (!validTerm(query.term)) return error.InvalidSearch;
    const order = if (!query.sort.directional()) "none" else if (query.ascending) "asc" else "desc";
    return arena.print(api ++ "/v2/search/video?{s}={s}&pageSize=32&page={d}&sortKey={s}&sortOrder={s}" ++
        "&channelVideoListingStatus=included&selectContentType=long&sensitiveContents=mask&_language=ja-jp", .{
        @tagName(query.mode), try common.encode(arena, query.term), query.page, query.sort.keys().api, order,
    });
}

pub fn snapshotUrl(arena: Allocator, query: Search) ![]const u8 {
    try validatePage(query.page);
    if (!validTerm(query.term)) return error.InvalidSearch;
    const key = query.sort.keys().index orelse return error.UnsupportedSort;
    const offset = @as(u32, query.page - 1) * search_page_size;
    if (offset >= snapshot_limit) return error.InvalidPage;
    const targets = if (query.mode == .tag) "tagsExact" else "title,description,tags";
    return arena.print(snapshot ++ "?q={s}&targets={s}&fields=" ++ snapshot_fields ++
        "&_context=NiconicoDesktopZig&_sort={s}{s}&_limit=32&_offset={d}", .{
        try common.encode(arena, query.term), targets, if (query.ascending) "%2B" else "-", key, offset,
    });
}

pub fn listingUrl(arena: Allocator, query: Listing) ![]const u8 {
    try validatePage(query.page);
    const key_ok = switch (query.kind) {
        .own_mylists => query.id.len == 0,
        .user_videos, .user_mylists, .user_series => common.digits(query.id, 9),
        else => common.digits(query.id, 12),
    };
    if (!key_ok) return error.InvalidIdentifier;
    const path = switch (query.kind) {
        .user_videos => try arena.print("/v3/users/{s}/videos", .{query.id}),
        .user_mylists => try arena.print("/v1/users/{s}/mylists", .{query.id}),
        .mylist => try arena.print("/v2/mylists/{s}", .{query.id}),
        .own_mylists => "/v1/users/me/mylists",
        .own_mylist => try arena.print("/v1/users/me/mylists/{s}", .{query.id}),
        .user_series => try arena.print("/v1/users/{s}/series", .{query.id}),
        .series => try arena.print("/v2/series/{s}", .{query.id}),
    };
    const extra = switch (query.kind) {
        .user_videos => "&q=&sortKey=registeredAt&sortOrder=desc&_language=ja-jp&sensitiveContents=mask&selectContentType=long",
        .user_mylists, .own_mylists => "&sampleItemCount=1&sensitiveContents=mask",
        .mylist => "&sensitiveContents=mask",
        else => "",
    };
    return arena.print(api ++ "{s}?page={d}&pageSize={d}{s}", .{ path, query.page, query.kind.pageSize(), extra });
}

fn responseJson(arena: Allocator, body: []const u8) !Json {
    if (body.len > 4 * 1024 * 1024) return error.ResponseTooLarge;
    // A catalog page has at most 100 rows. Allow room for nested row metadata.
    return common.jsonWithStructureLimit(arena, body, 64 * 1024);
}
fn dataOf(root: Json) !Json {
    const data = try common.envelope(root);
    if (countField(common.field(root, "meta"), "status") != 200) return error.InvalidResponse;
    return data;
}

const Shape = enum {
    text,
    count,
    object,
    array,
    boolean,

    fn accepts(shape: Shape, value: Json) bool {
        if (value == .null) return true;
        return switch (shape) {
            .text => value == .string,
            .count => value == .integer or (value == .number_string and common.natural(value) != null),
            .object => value == .object,
            .array => value == .array,
            .boolean => value == .bool,
        };
    }
};

fn checkFields(object: Json, shape: Shape, keys: []const []const u8) error{InvalidResponse}!void {
    if (!Shape.object.accepts(object)) return error.InvalidResponse;
    for (keys) |key| if (!shape.accepts(common.field(object, key))) return error.InvalidResponse;
}

fn checkVideo(video: Json, from_index: bool) !void {
    if (from_index) {
        try checkFields(video, .text, &.{ "contentId", "title", "thumbnailUrl", "startTime", "lastCommentTime" });
        try checkFields(video, .count, &.{ "lengthSeconds", "viewCounter", "commentCounter", "likeCounter", "mylistCounter" });
    } else {
        try checkFields(video, .text, &.{ "id", "title", "registeredAt", "lastCommentTime" });
        try checkFields(video, .count, &.{"duration"});
        try checkFields(video, .boolean, &.{"requireSensitiveMasking"});
        try checkFields(common.field(video, "count"), .count, &.{ "view", "comment", "like", "mylist" });
        try checkFields(common.field(video, "thumbnail"), .text, &.{ "listingUrl", "middleUrl", "url" });
        try checkFields(common.field(video, "owner"), .text, &.{ "name", "nickname", "ownerType" });
    }
}

fn publisherFor(arena: Allocator, kind: []const u8, id: Json, name: []const u8) !?Publisher {
    const raw = try common.idString(arena, id);
    if (equal(kind, "user") and common.digits(raw, 9)) {
        return .{ .kind = .user, .id = raw, .name = name, .url = try arena.print(home ++ "user/{s}/video", .{raw}) };
    }
    if (equal(kind, "channel")) {
        const digits = if (std.mem.startsWith(u8, raw, "ch")) raw[2..] else raw;
        if (common.digits(digits, 12)) {
            return .{ .kind = .channel, .id = digits, .name = name, .url = try arena.print("https://ch.nicovideo.jp/ch{s}/video", .{digits}) };
        }
    }
    if (name.len == 0) return null;
    return .{
        .kind = if (equal(kind, "user")) .user else if (equal(kind, "channel")) .channel else .unknown,
        .id = "",
        .name = name,
        .url = "",
    };
}

fn owner(arena: Allocator, value: Json, fallback_kind: []const u8) !?Publisher {
    const kind = stringField(value, "ownerType");
    const name = trim(stringField(value, "name"));
    return publisherFor(arena, if (kind.len != 0) kind else fallback_kind, common.field(value, "id"), if (name.len != 0) name else trim(stringField(value, "nickname")));
}

fn thumbnail(arena: Allocator, raw: []const u8) ![]const u8 {
    return (try common.thumbnailUrl(arena, raw)) orelse "";
}

fn sensitive(video: Json) bool {
    const flag = common.field(video, "requireSensitiveMasking");
    return flag != .null and (common.flag(flag) orelse true);
}
fn videoThumb(arena: Allocator, video: Json) ![]const u8 {
    if (sensitive(video)) return "";
    const image = common.field(video, "thumbnail");
    for ([_][]const u8{ "listingUrl", "middleUrl", "url" }) |key| {
        const url = try thumbnail(arena, stringField(image, key));
        if (url.len > 0) return url;
    }
    return "";
}

fn addTag(arena: Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
    if (names.items.len == 24 or !validTerm(name)) return;
    for (names.items) |existing| if (equal(existing, name)) return;
    try names.append(arena, name);
}

fn tagsOf(arena: Allocator, value: Json) !?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (value == .string) {
        if (value.string.len == 0) return &.{};
        var parts = std.mem.tokenizeScalar(u8, value.string, ' ');
        while (parts.next()) |name| try addTag(arena, &names, name);
    } else {
        const items = common.list(if (value == .object) common.field(value, "items") else value) orelse return null;
        if (items.len == 0) return &.{};
        for (items) |item| try addTag(arena, &names, if (item == .object) stringField(item, "name") else common.string(item));
    }
    return if (names.items.len == 0) null else names.items;
}

fn videoCard(arena: Allocator, video: Json, fallback_id: []const u8, from_index: bool) !Card {
    try checkVideo(video, from_index);
    const raw_title = trim(stringField(video, "title"));
    const raw_id = stringField(video, if (from_index) "contentId" else "id");
    const source_id = if (raw_id.len == 0 and raw_title.len > 0) fallback_id else raw_id;
    if (source_id.len == 0 or source_id.len > 22) return .{};
    const id = try std.ascii.allocLowerString(arena, source_id);
    if (!common.validVideoId(id)) return .{};
    var card: Card = .{
        .kind = .video,
        .id = id,
        .title = if (raw_title.len != 0) raw_title else id,
        .url = try arena.print(home ++ "watch/{s}", .{id}),
        .tags = try tagsOf(arena, common.field(video, "tags")),
        .last_comment_at = details.timestamp(stringField(video, "lastCommentTime")) orelse "",
    };
    if (from_index) {
        card.duration_seconds = countField(video, "lengthSeconds");
        card.views = countField(video, "viewCounter");
        card.comments = countField(video, "commentCounter");
        card.likes = countField(video, "likeCounter");
        card.mylists = countField(video, "mylistCounter");
        card.posted_at = details.timestamp(stringField(video, "startTime")) orelse "";
        card.thumbnail = try thumbnail(arena, stringField(video, "thumbnailUrl"));
        card.publisher = try publisherFor(arena, "channel", common.field(video, "channelId"), "");
        if (card.publisher == null) card.publisher = try publisherFor(arena, "user", common.field(video, "userId"), "");
    } else {
        const count = common.field(video, "count");
        card.duration_seconds = countField(video, "duration");
        card.views = countField(count, "view");
        card.comments = countField(count, "comment");
        card.likes = countField(count, "like");
        card.mylists = countField(count, "mylist");
        card.posted_at = details.timestamp(stringField(video, "registeredAt")) orelse "";
        card.thumbnail = try videoThumb(arena, video);
        card.masked = sensitive(video);
        card.publisher = try owner(arena, common.field(video, "owner"), "");
        if (card.tags == null or card.tags.?.len == 0) {
            if (try tagsOf(arena, common.field(video, "tag"))) |other| card.tags = other;
        }
    }
    return card;
}

fn parseSearch(arena: Allocator, bytes: []const u8, query: Search, source: Source) !Page {
    const root = try responseJson(arena, bytes);
    const data = try dataOf(root);
    const from_index = source == .snapshot;
    try checkFields(if (from_index) common.field(root, "meta") else data, .count, &.{"totalCount"});
    if (!from_index) try checkFields(data, .boolean, &.{"hasNext"});
    const rows = common.list(if (from_index) data else common.field(data, "items")) orelse return error.InvalidResponse;
    if (rows.len > search_page_size) return error.ResponseTooLarge;
    const items = try arena.alloc(Card, rows.len);
    for (rows, items) |row, *item| item.* = try videoCard(arena, row, "", from_index);
    const total = countField(if (from_index) common.field(root, "meta") else data, "totalCount");
    const end = @as(u64, query.page) * search_page_size;
    const bounded_total = @min(total orelse std.math.maxInt(u64), if (from_index) @as(u64, snapshot_limit) else @as(u64, max_page) * search_page_size);
    const has_next = common.flag(common.field(data, "hasNext"));
    return .{
        .source = source,
        .page = query.page,
        .page_size = search_page_size,
        .items = items,
        .raw_count = items.len,
        .title = try arena.dupe(u8, query.term),
        .total = total,
        .pagination_known = total != null or has_next != null,
        .more = query.page < max_page and end < bounded_total and (has_next orelse (total != null or rows.len == search_page_size)),
    };
}

fn fetchSearch(arena: Allocator, client: anytype, query: Search, url: []const u8, source: Source) !Page {
    return parseSearch(arena, try client.get(arena, url, source == .account), query, source);
}

pub fn search(arena: Allocator, client: anytype, query: Search) !Page {
    const url = try searchUrl(arena, query);
    if (client.hasSession()) {
        if (fetchSearch(arena, client, query, url, .account)) |page| return page else |err| {
            if (err != error.SignInRequired) return err;
        }
    }
    return fetchSearch(arena, client, query, url, .public) catch |err| switch (@as(anyerror, err)) {
        // Only availability or format errors can use the public index. Access decisions and rate limits are final.
        error.NetworkFailure, error.TimedOut, error.ServiceFailure, error.NotFound, error.InvalidResponse => {
            if (!query.sort.directional() or @as(u32, query.page - 1) * search_page_size >= snapshot_limit) return err;
            return fetchSearch(arena, client, query, try snapshotUrl(arena, query), .snapshot);
        },
        else => return err,
    };
}

fn directoryCard(arena: Allocator, query: Listing, row: Json) !?Card {
    const id = try common.idString(arena, common.field(row, "id"));
    if (!common.digits(id, 12)) return null;
    const public = common.flag(common.field(row, "isPublic"));
    if (query.kind == .user_series) {
        const visibility = common.field(row, "isPublic");
        if (visibility != .null and public != true) return null;
        const title = trim(stringField(row, "title"));
        return .{
            .kind = .series,
            .id = id,
            .is_public = public,
            .title = if (title.len == 0) try arena.print("シリーズ {s}", .{id}) else title,
            .url = try arena.print(home ++ "user/{s}/series/{s}", .{ query.id, id }),
            .thumbnail = try thumbnail(arena, stringField(row, "thumbnailUrl")),
        };
    }
    if (query.kind == .user_mylists and public != true) return null;
    const own = query.kind == .own_mylists;
    var item: Card = .{
        .kind = if (own) .own_mylist else .mylist,
        .id = id,
        .is_public = public,
        .item_count = countField(row, "itemsCount"),
        .title = stringField(row, "name"),
        .url = if (own) try arena.print(home ++ "my/mylist#/{s}", .{id}) else try arena.print(home ++ "mylist/{s}", .{id}),
    };
    if (common.list(common.field(row, "sampleItems"))) |samples| {
        for (samples) |sample| {
            const video = common.field(sample, "video");
            item.masked = item.masked or sensitive(video);
            item.thumbnail = try videoThumb(arena, video);
            if (item.thumbnail.len != 0) {
                item.masked = false;
                break;
            }
        }
    }
    return item;
}

fn parseListing(arena: Allocator, bytes: []const u8, query: Listing, signed: bool) !Page {
    if (query.diagnostic) |d| {
        d.page = query.page;
        d.format = .syntax;
    }
    const root = try responseJson(arena, bytes);
    if (query.diagnostic) |d| d.format = .envelope;
    if (root != .object or !Shape.object.accepts(common.field(root, "meta"))) return error.InvalidResponse;
    if (query.diagnostic) |d| d.format = .status;
    const code = countField(common.field(root, "meta"), "status") orelse return error.InvalidResponse;
    if (code < 100 or code > 599) return error.InvalidResponse;
    if (query.diagnostic) |d| d.format = null;
    try common.status(@intCast(code));
    if (code != 200) return error.InvalidResponse;
    if (query.diagnostic) |d| d.format = .missing_data;
    const data = common.field(root, "data");
    if (data == .null) return error.InvalidResponse;
    if (query.diagnostic) |d| d.format = .row_shape;
    if (data != .object) return error.InvalidResponse;
    try checkFields(data, .object, &.{ "mylist", "detail" });

    const contents = switch (query.kind) {
        .mylist, .own_mylist => common.field(data, "mylist"),
        else => data,
    };
    if (contents == .null) {
        if (query.diagnostic) |d| d.format = .missing_contents;
        return error.InvalidResponse;
    }
    try checkFields(contents, .count, &.{ "totalItemCount", "totalCount" });
    try checkFields(contents, .boolean, &.{"hasNext"});
    try checkFields(contents, .text, &.{ "name", "description" });
    try checkFields(contents, .array, &.{ "mylists", "items" });
    const directory = query.kind == .own_mylists or query.kind == .user_mylists;
    const rows = common.list(common.field(contents, if (directory) "mylists" else "items")) orelse {
        if (query.diagnostic) |d| d.format = .missing_contents;
        return error.InvalidResponse;
    };
    const limit = query.kind.pageSize();
    if (rows.len > limit) return error.ResponseTooLarge;
    const has_next = common.flag(common.field(contents, "hasNext"));
    const total = countField(contents, if (query.kind == .mylist or query.kind == .own_mylist) "totalItemCount" else "totalCount");
    const more = has_next orelse if (total) |n| @as(u64, query.page) * limit < n else query.kind.isSeries() and rows.len >= limit;
    var result: Page = .{
        .source = if (signed) .account else .public,
        .page = query.page,
        .page_size = limit,
        .items = try arena.alloc(Card, rows.len),
        .raw_count = rows.len,
        .total = total,
        .pagination_known = has_next != null or total != null,
        .more = more and query.page < max_page,
        .title = switch (query.kind) {
            .user_videos => "投稿動画",
            .mylist, .own_mylist => "マイリスト",
            .user_mylists => "公開マイリスト",
            .own_mylists => "自分のマイリスト",
            .user_series => "シリーズ一覧",
            .series => "シリーズ",
        },
    };
    switch (query.kind) {
        .mylist, .own_mylist, .series => {
            const detail = if (query.kind == .series) common.field(data, "detail") else contents;
            const title = trim(stringField(detail, if (query.kind == .series) "title" else "name"));
            if (title.len != 0) result.title = title;
            result.description_markup = stringField(detail, "description");
            result.description = try details.plainDescription(arena, result.description_markup);
            result.publisher = try owner(arena, common.field(detail, "owner"), "user");
        },
        .user_mylists, .user_videos, .user_series => {
            result.publisher = try publisherFor(arena, "user", .{ .string = try arena.dupe(u8, query.id) }, "");
        },
        .own_mylists => {},
    }
    var n: usize = 0;
    for (rows) |row| {
        try checkFields(row, .text, &.{ "watchId", "name", "title", "thumbnailUrl" });
        try checkFields(row, .boolean, &.{"isPublic"});
        try checkFields(row, .count, &.{"itemsCount"});
        try checkFields(row, .array, &.{"sampleItems"});
        if (directory or query.kind == .user_series) {
            if (query.kind == .user_series and common.flag(common.field(row, "isPublic")) == false)
                result.contains_private_series = true;
            result.items[n] = (try directoryCard(arena, query, row)) orelse continue;
        } else {
            const video = common.field(row, if (query.kind == .user_videos) "essential" else "video");
            var card = try videoCard(arena, video, if (query.kind == .series) "" else stringField(row, "watchId"), false);
            if (query.kind == .user_videos and card.kind == .video) {
                if (card.publisher == null or card.publisher.?.kind == .unknown) card.publisher = try owner(arena, common.field(video, "owner"), "user");
                if (card.publisher) |publisher| {
                    if (result.publisher.?.name.len == 0 and (publisher.id.len == 0 or equal(publisher.id, query.id)) and publisher.kind == .user and publisher.name.len != 0) {
                        result.publisher.?.name = publisher.name;
                        result.title = try arena.print("{s} の投稿動画", .{publisher.name});
                    }
                }
            }
            result.items[n] = card;
        }
        n += 1;
    }
    result.items = result.items[0..n];
    if (query.diagnostic) |d| d.format = null;
    return result;
}

fn fetchListing(arena: Allocator, client: anytype, query: Listing, url: []const u8, signed: bool) !Page {
    return parseListing(arena, try client.get(arena, url, signed), query, signed);
}

pub fn list(arena: Allocator, client: anytype, query: Listing) !Page {
    if (query.diagnostic) |d| d.attempt = 1;
    return loadListing(arena, client, query);
}

fn loadListing(arena: Allocator, client: anytype, query: Listing) !Page {
    if (query.diagnostic) |d| {
        d.page = query.page;
        d.format = null;
    }
    const url = try listingUrl(arena, query);
    if (query.kind.own() and !client.hasSession()) return error.SignInRequired;
    return fetchListing(arena, client, query, url, query.kind.own()) catch |err| {
        if ((err == error.SignInRequired or err == error.AccessDenied) and query.kind.isSeries() and client.hasSession())
            return fetchListing(arena, client, query, url, true);
        return err;
    };
}

/// Fill unknown tags from a single anonymous index lookup on the currently displayed video IDs.
/// The result order, query, and explicit empty tag lists survive an index failure.
pub fn enrichTags(arena: Allocator, io: std.Io, client: anytype, page: *Page) !bool {
    return enrichTagsFor(arena, io, client, page, 2000);
}

fn enrichTagsFor(arena: Allocator, io: std.Io, client: anytype, page: *Page, timeout_ms: u32) !bool {
    if (page.source == .snapshot or page.page_size != search_page_size) return false;
    const Worker = struct {
        fn run(a: Allocator, transport: @TypeOf(client), original: Page) anyerror!?[]Card {
            return lookupTags(a, transport, original);
        }
    };
    const items = (try within(?[]Card, io, timeout_ms, Worker.run, .{ arena, client, page.* })) orelse return false;
    page.items = items;
    page.tags_enriched = true;
    return true;
}

fn lookupTags(arena: Allocator, client: anytype, page: Page) !?[]Card {
    var ids: [search_page_size][]const u8 = undefined;
    var count: usize = 0;
    for (page.items) |item| {
        if (item.kind != .video or item.masked or item.tags != null or !common.validVideoId(item.id)) continue;
        if (item.id.len == 0 or std.ascii.isDigit(item.id[0])) continue;
        if (idIndex(ids[0..count], item.id) != null) continue;
        ids[count] = item.id;
        count += 1;
        if (count == ids.len) break;
    }
    if (count == 0) return null;
    var url: std.Io.Writer.Allocating = .init(arena);
    try url.writer.print(snapshot ++ "?q=&fields=contentId,tags&_sort=-startTime&_context=NiconicoDesktopZig&_limit={d}", .{count});
    for (ids[0..count], 0..) |id, i| try url.writer.print("&filters%5BcontentId%5D%5B{d}%5D={s}", .{ i, id });
    const root = try responseJson(arena, try client.get(arena, url.written(), false));
    const rows = common.list(try dataOf(root)) orelse return error.InvalidResponse;
    if (rows.len > count or (countField(common.field(root, "meta"), "totalCount") orelse 0) > count) return null;

    var seen: [search_page_size]bool = @splat(false);
    var found: [search_page_size]?[]const []const u8 = @splat(null);
    for (rows) |row| {
        const i = idIndex(ids[0..count], stringField(row, "contentId")) orelse continue;
        if (seen[i]) {
            found[i] = null;
            continue;
        }
        seen[i] = true;
        found[i] = try tagsOf(arena, common.field(row, "tags"));
    }
    var updated: ?[]Card = null;
    for (page.items, 0..) |item, index| {
        if (item.kind != .video or item.masked or item.tags != null) continue;
        const i = idIndex(ids[0..count], item.id) orelse continue;
        const tags = found[i] orelse continue;
        if (tags.len == 0) continue;
        if (updated == null) updated = try arena.dupe(Card, page.items);
        updated.?[index].tags = tags;
    }
    return updated;
}

fn idIndex(ids: []const []const u8, candidate: []const u8) ?usize {
    for (ids, 0..) |id, i| if (equal(candidate, id)) return i;
    return null;
}

pub const FilterOptions = struct {
    timeout_ms: u32 = 30_000,
    retry_delay_ms: u32 = 250,
};

fn copyPublisher(arena: Allocator, value: ?Publisher) !?Publisher {
    const old = value orelse return null;
    return .{ .kind = old.kind, .id = try arena.dupe(u8, old.id), .name = try arena.dupe(u8, old.name), .url = try arena.dupe(u8, old.url) };
}

fn copyCard(arena: Allocator, old: Card) !Card {
    var copy = old;
    inline for (.{ "id", "title", "url", "thumbnail", "posted_at", "last_comment_at" }) |field| {
        @field(copy, field) = try arena.dupe(u8, @field(old, field));
    }
    copy.publisher = try copyPublisher(arena, old.publisher);
    if (old.tags) |names| {
        const owned = try arena.alloc([]const u8, names.len);
        for (owned, names) |*dst, name| dst.* = try arena.dupe(u8, name);
        copy.tags = owned;
    }
    return copy;
}

/// Scan every server page in order. A partial scan cannot produce a misleading empty result.
/// Use a reclaiming allocator for temporary page data; the arena retains only matches and their metadata.
pub fn filterCollection(
    arena: Allocator,
    temporary: Allocator,
    io: std.Io,
    client: anytype,
    query: Listing,
    term: []const u8,
    options: FilterOptions,
) !Page {
    switch (query.kind) {
        .user_videos, .mylist, .own_mylist => {},
        else => return error.UnsupportedFilter,
    }
    const filter = trim(term);
    if (filter.len == 0) return error.InvalidSearch;
    const Worker = struct {
        fn run(output: Allocator, scratch: Allocator, worker_io: std.Io, transport: @TypeOf(client), listing: Listing, needle: []const u8, opts: FilterOptions) anyerror!Page {
            return scanCollection(output, scratch, worker_io, transport, listing, needle, opts);
        }
    };
    return within(Page, io, options.timeout_ms, Worker.run, .{ arena, temporary, io, client, query, filter, options });
}

/// The worker is joined even on timeout so the arena and borrowed request arguments remain alive.
fn within(comptime T: type, io: std.Io, timeout_ms: u32, comptime operation: anytype, args: std.meta.ArgsTuple(@TypeOf(operation))) !T {
    if (timeout_ms == 0) return error.TimedOut;
    const Job = struct {
        io: std.Io,
        arguments: @TypeOf(args),
        ready: std.Io.Event = .unset,
        outcome: anyerror!T = undefined,

        fn run(self: *@This()) void {
            self.outcome = @call(.auto, operation, self.arguments);
            self.ready.set(self.io);
        }
    };
    const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }).toDeadline(io);
    var job: Job = .{ .io = io, .arguments = args };
    var worker = try io.concurrent(Job.run, .{&job});
    defer worker.cancel(io);
    job.ready.waitTimeout(io, deadline) catch |err| switch (err) {
        error.Timeout => return error.TimedOut,
        error.Canceled => return error.Canceled,
    };
    return job.outcome;
}

fn scanCollection(arena: Allocator, temporary: Allocator, io: std.Io, client: anytype, query: Listing, term: []const u8, options: FilterOptions) !Page {
    var work = std.heap.ArenaAllocator.init(temporary);
    defer work.deinit();
    var id_storage = std.heap.ArenaAllocator.init(temporary);
    defer id_storage.deinit();
    var identities = std.StringHashMapUnmanaged(void).empty;
    defer identities.deinit(temporary);
    var result: ?Page = null;
    var matches: std.ArrayList(Card) = .empty;
    var loaded: usize = 0;
    var retried = false;
    var next = query;
    next.page = 1;
    while (next.page <= 100) : (next.page += 1) {
        try io.checkCancel();
        _ = work.reset(.retain_capacity);
        const page = list(work.allocator(), client, next) catch |err| retry: {
            if (err != error.TimedOut or retried) return err;
            retried = true;
            if (next.diagnostic) |d| d.attempt = 2;
            try io.sleep(.fromMilliseconds(options.retry_delay_ms), .awake);
            _ = work.reset(.retain_capacity);
            break :retry try loadListing(work.allocator(), client, next);
        };
        if (result == null) {
            result = page;
            result.?.title = try arena.dupe(u8, page.title);
            result.?.description = try arena.dupe(u8, page.description);
            result.?.description_markup = try arena.dupe(u8, page.description_markup);
            result.?.publisher = try copyPublisher(arena, page.publisher);
            result.?.items = &.{};
            result.?.filter_term = try arena.dupe(u8, term);
        } else if (result.?.total != page.total) return error.IncompleteCollection;
        loaded += page.raw_count;
        if (!page.pagination_known or (page.more and page.raw_count == 0)) return error.IncompleteCollection;
        if (page.total) |total| if (loaded > total) return error.IncompleteCollection;

        for (page.items) |item| {
            if (item.masked or item.kind != .video) continue;
            if (query.kind == .user_videos and !std.ascii.isDigit(item.id[0])) {
                const key = try identities.getOrPut(temporary, item.id);
                if (key.found_existing) return error.IncompleteCollection;
                key.key_ptr.* = try id_storage.allocator().dupe(u8, item.id);
            }
            if (try @import("unicode.zig").containsFold(work.allocator(), item.title, term)) try matches.append(arena, try copyCard(arena, item));
        }
        try io.checkCancel();
        if (!page.more) {
            if (page.total) |total| if (loaded != total) return error.IncompleteCollection;
            result.?.items = matches.items;
            result.?.more = false;
            result.?.raw_count = loaded;
            return result.?;
        }
    }
    return error.IncompleteCollection;
}

const Exchange = struct {
    path: []const u8,
    signed: bool = false,
    response: []const u8 = "",
    failure: ?anyerror = null,
    required: []const []const u8 = &.{},
    forbidden: []const []const u8 = &.{},
};

const FixtureClient = struct {
    exchanges: []const Exchange,
    session: bool = false,
    next: usize = 0,

    pub fn hasSession(self: *FixtureClient) bool {
        return self.session;
    }
    pub fn get(self: *FixtureClient, arena: Allocator, url: []const u8, signed: bool) anyerror![]const u8 {
        if (self.next == self.exchanges.len) return error.UnexpectedRequest;
        const event = self.exchanges[self.next];
        self.next += 1;
        try std.testing.expectEqual(event.signed, signed);
        try std.testing.expect(std.mem.startsWith(u8, url, event.path));
        for (event.required) |fragment| try std.testing.expect(std.mem.find(u8, url, fragment) != null);
        for (event.forbidden) |fragment| try std.testing.expect(std.mem.find(u8, url, fragment) == null);
        if (event.failure) |err| return err;
        return arena.dupe(u8, event.response);
    }
};

const empty_search = "{\"meta\":{\"status\":200},\"data\":{\"items\":[]}}";
const search_endpoint = api ++ "/v2/search/video?";
const search_fixture =
    \\{"meta":{"status":200},"data":{"totalCount":64,"hasNext":true,"items":[
    \\  {"id":"SM71","title":"  流星  ","duration":0,"count":{"view":0,"like":7},"registeredAt":"2024-04-12T01:03:05+09:00",
    \\   "tag":{"items":[{"name":"空"},{"name":"空"},{"name":"春"}]},"owner":{"id":6,"ownerType":"user","nickname":"映像係"},
    \\   "thumbnail":{"listingUrl":"https://invalid.example/image","url":"http://nicovideo.cdn.nimg.jp/thumbnails/71/4"}},
    \\  {"id":"sm72","tags":[],"requireSensitiveMasking":true,"thumbnail":{"url":"https://nicovideo.cdn.nimg.jp/thumbnails/72/9"}},
    \\  {}]}}
;

test "search URLs encode terms and retain all nine sort identities and index bounds" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for (std.enums.values(Sort)) |sort| {
        try std.testing.expectEqual(sort, Sort.fromWeb(sort.webKey()).?);
        const query: Search = .{ .term = "星 +&?", .mode = .tag, .sort = sort, .ascending = true, .page = 2 };
        const url = try searchUrl(a, query);
        try std.testing.expect(std.mem.find(u8, url, "tag=%E6%98%9F%20%2B%26%3F") != null);
        try std.testing.expect(std.mem.find(u8, url, if (sort.directional()) "sortOrder=asc" else "sortOrder=none") != null);
        if (sort.directional()) {
            const fallback = try snapshotUrl(a, query);
            try std.testing.expect(std.mem.find(u8, fallback, "targets=tagsExact") != null);
            try std.testing.expect(std.mem.find(u8, fallback, "&_sort=%2B") != null);
            try std.testing.expect(std.mem.find(u8, fallback, "&_offset=32") != null);
        } else try std.testing.expectError(error.UnsupportedSort, snapshotUrl(a, query));
    }
    try std.testing.expectEqual(Sort.popular, Sort.fromWeb("hotLikeAndMylist").?);
    try std.testing.expectEqual(@as(?Sort, null), Sort.fromWeb("typo"));
    for ([_][]const u8{ "", "　", "\x01", "\xc2\x80", "\xff", ".." }) |invalid|
        try std.testing.expectError(error.InvalidSearch, searchUrl(a, .{ .term = invalid }));
    try std.testing.expectError(error.InvalidPage, searchUrl(a, .{ .term = "a", .page = 0 }));
    _ = try snapshotUrl(a, .{ .term = "a", .sort = .posted, .page = 3125 });
    try std.testing.expectError(error.InvalidPage, snapshotUrl(a, .{ .term = "a", .sort = .posted, .page = 3126 }));
}

test "authenticated tag search preserves masked and unavailable rows and unknown counters" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var client: FixtureClient = .{ .session = true, .exchanges = &.{.{
        .path = search_endpoint,
        .signed = true,
        .response = search_fixture,
        .required = &.{ "tag=Sky", "pageSize=32", "page=1", "sortKey=viewCount", "sortOrder=desc", "sensitiveContents=mask" },
    }} };
    const page = try search(pool.allocator(), &client, .{ .term = "Sky", .mode = .tag, .sort = .views });
    try std.testing.expectEqual(Source.account, page.source);
    try std.testing.expect(page.more and page.pagination_known);
    try std.testing.expectEqual(@as(usize, 3), page.raw_count);
    const item = page.items[0];
    try std.testing.expectEqualStrings("sm71", item.id);
    try std.testing.expectEqualStrings("流星", item.title);
    try std.testing.expectEqualStrings(home ++ "watch/sm71", item.url);
    try std.testing.expectEqual(@as(?u64, 0), item.duration_seconds);
    try std.testing.expectEqual(@as(?u64, 0), item.views);
    try std.testing.expectEqual(@as(?u64, null), item.comments);
    try std.testing.expectEqual(@as(?u64, 7), item.likes);
    try std.testing.expectEqualStrings(home ++ "user/6/video", item.publisher.?.url);
    try std.testing.expectEqualStrings("映像係", item.publisher.?.name);
    try std.testing.expectEqualStrings("春", item.tags.?[1]);
    try std.testing.expectEqualStrings("https://nicovideo.cdn.nimg.jp/thumbnails/71/4", item.thumbnail);
    try std.testing.expect(page.items[1].masked and page.items[1].thumbnail.len == 0 and page.items[1].tags.?.len == 0);
    try std.testing.expect(page.items[2].kind == .unavailable and page.items[2].url.len == 0);
}

test "expired login can use public search, authorization and rate-limit failures end the request" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var expired: FixtureClient = .{ .session = true, .exchanges = &.{
        .{ .path = search_endpoint, .signed = true, .response = "{\"meta\":{\"status\":401}}" },
        .{ .path = search_endpoint, .response = empty_search },
    } };
    const query: Search = .{ .term = "sky", .sort = .views };
    try std.testing.expectEqual(Source.public, (try search(a, &expired, query)).source);
    for ([_]anyerror{ error.AccessDenied, error.ProxyRefused, error.RateLimited, error.Canceled }) |failure| {
        for ([_]bool{ false, true }) |signed| {
            var stopped: FixtureClient = .{ .session = signed, .exchanges = &.{.{ .path = search_endpoint, .signed = signed, .failure = failure }} };
            try std.testing.expectError(failure, search(a, &stopped, query));
            try std.testing.expectEqual(@as(usize, 1), stopped.next);
        }
    }
    var ranking: FixtureClient = .{ .exchanges = &.{.{ .path = search_endpoint, .failure = error.ServiceFailure }} };
    try std.testing.expectError(error.ServiceFailure, search(a, &ranking, .{ .term = "sky", .sort = .recommended }));
    var high_page: FixtureClient = .{ .exchanges = &.{.{ .path = search_endpoint, .failure = error.ServiceFailure }} };
    try std.testing.expectError(error.ServiceFailure, search(a, &high_page, .{ .term = "sky", .sort = .views, .page = 3126 }));
}

test "public index returns optional fields and uses raw rows at the last permitted offset" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var client: FixtureClient = .{ .exchanges = &.{
        .{ .path = search_endpoint, .failure = error.ServiceFailure },
        .{ .path = snapshot, .required = &.{ "targets=title,description,tags", "_sort=-likeCounter", "_offset=99968" }, .response =
        \\{"meta":{"status":200,"totalCount":120000},"data":[{"contentId":"so91","title":"春","channelId":"ch7",
        \\  "userId":8,"tags":"空 春 空","likeCounter":2},{}]}
        },
    } };
    const page = try search(pool.allocator(), &client, .{ .term = "季節", .sort = .likes, .page = 3125 });
    try std.testing.expect(page.source == .snapshot and !page.more and page.raw_count == 2);
    try std.testing.expectEqual(@as(?u64, 120000), page.total);
    try std.testing.expectEqualStrings("https://ch.nicovideo.jp/ch7/video", page.items[0].publisher.?.url);
    try std.testing.expectEqual(@as(usize, 2), page.items[0].tags.?.len);
    try std.testing.expect(page.items[1].kind == .unavailable);
}

test "upload and mylist pages use official page sizes, sort, and signed scope" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var client: FixtureClient = .{ .session = true, .exchanges = &.{
        .{ .path = api ++ "/v3/users/8/videos?", .required = &.{ "page=2", "pageSize=100", "sortKey=registeredAt", "sortOrder=desc", "sensitiveContents=mask" }, .response =
        \\{"meta":{"status":200},"data":{"totalCount":102,"items":[{"essential":{"id":"sm71","owner":{"id":"8","name":"空の会"}}},{}]}}
        },
        .{ .path = api ++ "/v2/mylists/20?", .required = &.{ "pageSize=100", "sensitiveContents=mask" }, .forbidden = &.{ "sortKey", "sortOrder" }, .response =
        \\{"meta":{"status":200},"data":{"mylist":{"name":"観測", "description":"<b>短編の一覧</b>","totalItemCount":4,"hasNext":false,"items":[
        \\ {"watchId":"nm81","video":{"title":"北風"}},{"watchId":"nm82","video":{}}]}}}
        },
        .{ .path = api ++ "/v1/users/me/mylists/20?", .signed = true, .required = &.{ "pageSize=24", "page=1" }, .response = "{\"meta\":{\"status\":403}}" },
    } };
    const uploads = try list(a, &client, .{ .kind = .user_videos, .id = "8", .page = 2 });
    try std.testing.expect(!uploads.more and uploads.items.len == 2 and uploads.items[1].kind == .unavailable);
    try std.testing.expectEqualStrings("空の会", uploads.publisher.?.name);
    const mylist = try list(a, &client, .{ .kind = .mylist, .id = "20" });
    try std.testing.expectEqualStrings("観測", mylist.title);
    try std.testing.expectEqualStrings("短編の一覧", mylist.description);
    try std.testing.expectEqualStrings("<b>短編の一覧</b>", mylist.description_markup);
    try std.testing.expectEqualStrings("nm81", mylist.items[0].id);
    try std.testing.expect(mylist.items[1].kind == .unavailable);
    try std.testing.expectError(error.AccessDenied, list(a, &client, .{ .kind = .own_mylist, .id = "20" }));
    var guest: FixtureClient = .{ .exchanges = &.{} };
    try std.testing.expectError(error.SignInRequired, list(a, &guest, .{ .kind = .own_mylists }));
    try std.testing.expectError(error.InvalidIdentifier, list(a, &guest, .{ .kind = .series, .id = "8/next" }));
}

test "public and account directories have different visibility and destinations" {
    const directory =
        \\{"meta":{"status":200},"data":{"mylists":[
        \\ {"id":8,"name":"公開","isPublic":true,"itemsCount":2,"sampleItems":[{"video":{"requireSensitiveMasking":true}}]},
        \\ {"id":9,"name":"個人用","isPublic":false}]}}
    ;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var client: FixtureClient = .{ .session = true, .exchanges = &.{
        .{ .path = api ++ "/v1/users/2/mylists?", .required = &.{"sampleItemCount=1"}, .response = directory },
        .{ .path = api ++ "/v1/users/me/mylists?", .signed = true, .response = directory },
    } };
    const shared = try list(a, &client, .{ .kind = .user_mylists, .id = "2" });
    try std.testing.expectEqual(@as(usize, 1), shared.items.len);
    try std.testing.expect(shared.items[0].masked);
    try std.testing.expectEqualStrings(home ++ "mylist/8", shared.items[0].url);
    const private = try list(a, &client, .{ .kind = .own_mylists });
    try std.testing.expectEqual(@as(usize, 2), private.items.len);
    try std.testing.expectEqualStrings(home ++ "my/mylist#/9", private.items[1].url);
}

test "series directory omits non-public rows; playback order and bounded access retry are preserved" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var client: FixtureClient = .{ .session = true, .exchanges = &.{
        .{ .path = api ++ "/v1/users/92/series?", .required = &.{"pageSize=24"}, .response =
        \\{"meta":{"status":200},"data":{"hasNext":true,"items":[{"id":"77","title":"空"},{"id":78,"isPublic":false},{"id":79}]}}
        },
        .{ .path = api ++ "/v2/series/77?", .required = &.{"pageSize=100"}, .response = "{\"meta\":{\"status\":403}}" },
        .{ .path = api ++ "/v2/series/77?", .signed = true, .response =
        \\{"meta":{"status":200},"data":{"totalCount":2,"detail":{"title":"季節","owner":{"id":92,"nickname":"観測係"}},"items":[
        \\ {"video":{"id":"so90","title":"夏"}},{}]}}
        },
    } };
    const directory = try list(a, &client, .{ .kind = .user_series, .id = "92" });
    try std.testing.expect(directory.more and directory.contains_private_series and directory.raw_count == 3);
    try std.testing.expectEqual(@as(usize, 2), directory.items.len);
    try std.testing.expectEqualStrings(home ++ "user/92/series/77", directory.items[0].url);
    try std.testing.expectEqualStrings("シリーズ 79", directory.items[1].title);
    const detail = try list(a, &client, .{ .kind = .series, .id = "77" });
    try std.testing.expect(detail.source == .account and !detail.more);
    try std.testing.expectEqualStrings("季節", detail.title);
    try std.testing.expectEqualStrings("観測係", detail.publisher.?.name);
    try std.testing.expectEqualStrings("so90", detail.items[0].id);
    try std.testing.expect(detail.items[1].kind == .unavailable);
}

test "invalid envelopes, absent collection rows, and explicit denials are distinguishable" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_][]const u8{ "[]", "{", "{\"meta\":{\"status\":200},\"data\":{}}", "{\"meta\":{\"status\":200},\"data\":{\"mylist\":null}}", "{\"meta\":{\"status\":200},\"data\":{\"mylist\":{\"items\":3}}}" }) |bytes| {
        try std.testing.expectError(error.InvalidResponse, parseListing(a, bytes, .{ .kind = .mylist, .id = "1" }, false));
    }
    try std.testing.expectError(error.NotFound, parseListing(a, "{\"meta\":{\"status\":404}}", .{ .kind = .series, .id = "1" }, false));
    try std.testing.expectError(error.SignInRequired, parseListing(a, "{\"meta\":{\"status\":401}}", .{ .kind = .own_mylists }, true));
}

test "supplementing live search tags discloses only missing public IDs, preserves other rows and skips duplicates" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const term = "sensitive-search-term";
    const rows =
        \\{"meta":{"status":200},"data":{"items":[{"id":"sm11"},{"id":"sm12","requireSensitiveMasking":true},
        \\ {"id":"sm13","tags":[]},{"id":"sm14"},{"id":"sm15"},{"id":"sm11"}]}}
    ;
    var page = try parseSearch(a, rows, .{ .term = term }, .account);
    var client: FixtureClient = .{ .session = true, .exchanges = &.{.{ .path = snapshot, .required = &.{ "_limit=3", "=sm11", "=sm14", "=sm15" }, .forbidden = &.{ term, "sm12", "sm13" }, .response =
        \\{"meta":{"status":200,"totalCount":3},"data":[{"contentId":"sm11","tags":"風"},{"contentId":"sm14","tags":"空"},{"contentId":"sm14","tags":"森"}]}
    }} };
    try std.testing.expect(try enrichTags(a, std.testing.io, &client, &page));
    try std.testing.expectEqualStrings("風", page.items[0].tags.?[0]);
    try std.testing.expect(page.items[1].tags == null and page.items[2].tags.?.len == 0 and page.items[3].tags == null and page.items[4].tags == null);
    try std.testing.expectEqualStrings("風", page.items[5].tags.?[0]);
    try std.testing.expect(page.tags_enriched);
}

test "whole-collection title filter preserves order across pages, missing rows and scoped credentials" {
    const first =
        \\{"meta":{"status":200},"data":{"mylist":{"name":"映像祭","totalItemCount":4,"hasNext":true,"items":[
        \\ {"video":{"id":"sm71","title":"星 LIMÓN","tags":["天文"],"owner":{"ownerType":"channel","id":"ch5","name":"空"}}},
        \\ {"video":{"id":"sm72","title":"星 limón","requireSensitiveMasking":true}}]}}}
    ;
    const last =
        \\{"meta":{"status":200},"data":{"mylist":{"name":"映像祭","totalItemCount":4,"hasNext":false,"items":[
        \\ {},{"video":{"id":"sm73","title":"星 limón #2"}}]}}}
    ;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var client: FixtureClient = .{ .session = true, .exchanges = &.{
        .{ .path = api ++ "/v1/users/me/mylists/7?", .required = &.{"page=1&"}, .signed = true, .failure = error.TimedOut },
        .{ .path = api ++ "/v1/users/me/mylists/7?", .required = &.{"page=1&"}, .signed = true, .response = first },
        .{ .path = api ++ "/v1/users/me/mylists/7?", .required = &.{"page=2&"}, .signed = true, .response = last },
    } };
    const result = try filterCollection(pool.allocator(), std.testing.allocator, std.testing.io, &client, .{ .kind = .own_mylist, .id = "7" }, "星 limón", .{ .retry_delay_ms = 1 });
    try std.testing.expectEqual(@as(usize, 3), client.next);
    try std.testing.expect(result.items.len == 2 and result.raw_count == 4 and !result.more);
    try std.testing.expectEqualStrings("映像祭", result.title);
    try std.testing.expectEqualStrings("星 limón", result.filter_term.?);
    try std.testing.expectEqualStrings("sm71", result.items[0].id);
    try std.testing.expectEqualStrings("天文", result.items[0].tags.?[0]);
    try std.testing.expectEqualStrings("https://ch.nicovideo.jp/ch5/video", result.items[0].publisher.?.url);
    try std.testing.expectEqualStrings("sm73", result.items[1].id);
}

test "whole-collection title filter rejects changing totals, duplicate canonical uploads and missing coverage" {
    const initial =
        \\{"meta":{"status":200},"data":{"totalCount":2,"hasNext":true,"items":[{"essential":{"id":"sm21","title":"星"}}]}}
    ;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_][]const u8{
        "{\"meta\":{\"status\":200},\"data\":{\"totalCount\":3,\"hasNext\":false,\"items\":[]}}",
        "{\"meta\":{\"status\":200},\"data\":{\"totalCount\":2,\"hasNext\":false,\"items\":[{\"essential\":{\"id\":\"SM21\",\"title\":\"再掲載\"}}]}}",
        "{\"meta\":{\"status\":200},\"data\":{\"totalCount\":2,\"hasNext\":false,\"items\":[]}}",
        "{\"meta\":{\"status\":200},\"data\":{\"hasNext\":true,\"items\":[]}}",
    }) |second| {
        var client: FixtureClient = .{ .exchanges = &.{
            .{ .path = api ++ "/v3/users/6/videos?", .response = initial },
            .{ .path = api ++ "/v3/users/6/videos?", .response = second },
        } };
        try std.testing.expectError(error.IncompleteCollection, filterCollection(a, std.testing.allocator, std.testing.io, &client, .{ .kind = .user_videos, .id = "6" }, "星", .{}));
    }
    var limited: FixtureClient = .{ .exchanges = &.{.{ .path = api ++ "/v3/users/6/videos?", .failure = error.RateLimited }} };
    try std.testing.expectError(error.RateLimited, filterCollection(a, std.testing.allocator, std.testing.io, &limited, .{ .kind = .user_videos, .id = "6" }, "星", .{}));
}

test "filter deadline cancels an in-flight GET" {
    const Slow = struct {
        pub fn hasSession(_: *@This()) bool {
            return false;
        }
        pub fn get(_: *@This(), _: Allocator, _: []const u8, _: bool) anyerror![]const u8 {
            try std.testing.io.sleep(.fromSeconds(30), .awake);
            return error.UnexpectedRequest;
        }
    };
    var transport: Slow = .{};
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectError(error.TimedOut, filterCollection(pool.allocator(), std.testing.allocator, std.testing.io, &transport, .{ .kind = .mylist, .id = "7" }, "星", .{ .timeout_ms = 5 }));
}

test "list shape diagnostic discards partial matches across a malformed retried page" {
    const first =
        \\{"meta":{"status":200},"data":{"mylist":{"hasNext":true,"totalItemCount":2,"items":[{"video":{"id":"sm15","title":"夜"}}]}}}
    ;
    const broken =
        \\{"meta":{"status":200},"data":{"mylist":{"hasNext":false,"totalItemCount":2,"items":[{"video":{"title":"夜","duration":"a string"}}]}}}
    ;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var diagnostics: ListingDiagnostic = .{};
    var client: FixtureClient = .{ .exchanges = &.{
        .{ .path = api ++ "/v2/mylists/21?", .response = first },
        .{ .path = api ++ "/v2/mylists/21?", .failure = error.TimedOut },
        .{ .path = api ++ "/v2/mylists/21?", .response = broken },
    } };
    const query: Listing = .{ .kind = .mylist, .id = "21", .diagnostic = &diagnostics };
    try std.testing.expectError(error.InvalidResponse, filterCollection(a, std.testing.allocator, std.testing.io, &client, query, "夜", .{ .retry_delay_ms = 1 }));
    try std.testing.expect(diagnostics.page == 2 and diagnostics.attempt == 2 and diagnostics.format == .row_shape);
    var retry: FixtureClient = .{ .exchanges = &.{.{ .path = api ++ "/v2/mylists/21?", .response = first }} };
    _ = try list(a, &retry, query);
    try std.testing.expect(diagnostics.page == 1 and diagnostics.attempt == 1 and diagnostics.format == null);

    for ([_][]const u8{ "{", "{\"meta\":[]}", "{}", "{\"meta\":{\"status\":200}}", "{\"meta\":{\"status\":200},\"data\":{}}" }, 0..) |body, i| {
        try std.testing.expectError(error.InvalidResponse, parseListing(a, body, query, false));
        const expected = [_][]const u8{ "syntax", "envelope", "status", "missing_data", "missing_contents" };
        try std.testing.expectEqualStrings(expected[i], @tagName(diagnostics.format.?));
    }
}

test "tag enrichment cancels stalled lookups and leaves the original page intact" {
    const Slow = struct {
        pub fn get(_: *@This(), _: Allocator, _: []const u8, _: bool) anyerror![]const u8 {
            try std.testing.io.sleep(.fromSeconds(30), .awake);
            return error.UnexpectedRequest;
        }
    };
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const body = "{\"meta\":{\"status\":200},\"data\":{\"items\":[{\"id\":\"sm31\"}]}}";
    var page = try parseSearch(a, body, .{ .term = "春" }, .public);
    const original = page.items.ptr;
    var client: Slow = .{};
    try std.testing.expectError(error.TimedOut, enrichTagsFor(a, std.testing.io, &client, &page, 5));
    try std.testing.expect(page.items.ptr == original and !page.tags_enriched and page.items[0].tags == null);
}

test "the guest client falls back to the public snapshot and refuses private lists locally" {
    const http = @import("http.zig");
    const Wire = struct {
        calls: u8 = 0,

        fn send(context: *anyopaque, _: Allocator, req: http.Request) anyerror!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            try std.testing.expect(req.method == .GET and req.body == null and req.limit == 4 << 20);
            for (req.headers) |header| try std.testing.expect(!std.ascii.eqlIgnoreCase(header.name, "Cookie"));
            if (self.calls == 1 and std.mem.startsWith(u8, req.url, search_endpoint))
                return .{ .status = 503, .body = "" };
            if (self.calls == 2 and std.mem.startsWith(u8, req.url, snapshot ++ "?"))
                return .{ .status = 200, .body = "{\"meta\":{\"status\":200},\"data\":[{\"contentId\":\"sm88\"}]}" };
            return error.UnexpectedRequest;
        }
    };
    var wire: Wire = .{};
    const service: @import("client.zig").Client = .{
        .io = std.testing.io,
        .transport = .{ .context = &wire, .sendFn = Wire.send },
    };
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const index = try search(a, service, .{ .term = "雨", .sort = .duration });
    try std.testing.expect(index.source == .snapshot and index.items.len == 1);
    try std.testing.expectEqualStrings("sm88", index.items[0].id);
    try std.testing.expectError(error.SignInRequired, list(a, service, .{ .kind = .own_mylists }));
    try std.testing.expectEqual(@as(u8, 2), wire.calls);
}

test "card retains a display name without an ID and rejects invalid calendar timestamps" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const body =
        \\{"meta":{"status":200},"data":{"items":[{"essential":{"id":"sm34","title":"　月　",
        \\ "registeredAt":"2025-02-29T00:00:00Z","lastCommentTime":"2024-02-29T00:00:00Z","owner":{"name":"　編集部　"}}}]}}
    ;
    const page = try parseListing(a, body, .{ .kind = .user_videos, .id = "54" }, false);
    try std.testing.expectEqualStrings("月", page.items[0].title);
    try std.testing.expectEqualStrings("編集部", page.items[0].publisher.?.name);
    try std.testing.expectEqualStrings("", page.items[0].publisher.?.url);
    try std.testing.expectEqualStrings(home ++ "user/54/video", page.publisher.?.url);
    try std.testing.expectEqualStrings("", page.items[0].posted_at);
    try std.testing.expectEqualStrings("2024-02-29T00:00:00Z", page.items[0].last_comment_at);
}

test "catalog pages reject excess server rows before constructing cards" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]struct { prefix: []const u8, suffix: []const u8, limit: usize }{
        .{ .prefix = "{\"meta\":{\"status\":200},\"data\":{\"items\":[", .suffix = "]}}", .limit = search_page_size },
        .{ .prefix = "{\"meta\":{\"status\":200},\"data\":[", .suffix = "]}", .limit = search_page_size },
        .{ .prefix = "{\"meta\":{\"status\":200},\"data\":{\"mylists\":[", .suffix = "]}}", .limit = ListingKind.user_mylists.pageSize() },
        .{ .prefix = "{\"meta\":{\"status\":200},\"data\":{\"items\":[", .suffix = "]}}", .limit = ListingKind.user_videos.pageSize() },
    }, 0..) |tc, i| {
        for ([_]usize{ tc.limit, tc.limit + 1 }) |count| {
            var body: std.Io.Writer.Allocating = .init(a);
            try body.writer.writeAll(tc.prefix);
            try body.writer.splatBytesAll("{},", count - 1);
            try body.writer.writeAll("{}");
            try body.writer.writeAll(tc.suffix);
            const page = switch (i) {
                0 => parseSearch(a, body.written(), .{ .term = "夏" }, .public),
                1 => parseSearch(a, body.written(), .{ .term = "夏" }, .snapshot),
                else => parseListing(a, body.written(), .{ .kind = if (i == 2) .user_mylists else .user_videos, .id = "7" }, false),
            };
            if (count == tc.limit) {
                try std.testing.expectEqual(count, (try page).raw_count);
            } else {
                try std.testing.expectError(error.ResponseTooLarge, page);
                if (i == 0) {
                    var client: FixtureClient = .{ .exchanges = &.{.{ .path = search_endpoint, .response = body.written() }} };
                    try std.testing.expectError(error.ResponseTooLarge, search(a, &client, .{ .term = "夏", .sort = .views }));
                    try std.testing.expectEqual(1, client.next);
                }
            }
        }
    }
}

test "nonmatching upload identities live only for the duration of a collection scan" {
    var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"meta\":{\"status\":200},\"data\":{\"totalCount\":100,\"items\":[");
    for (0..100) |i| {
        if (i != 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"essential\":{{\"id\":\"sm{d}\",\"title\":\"夏\"}}}}", .{10_000_000 + i});
    }
    try body.writer.writeAll("]}}");
    var client: FixtureClient = .{ .exchanges = &.{.{ .path = api ++ "/v3/users/6/videos?", .response = body.written() }} };
    var storage: [256]u8 = undefined;
    var output = std.heap.FixedBufferAllocator.init(&storage);
    const result = try filterCollection(output.allocator(), std.testing.allocator, std.testing.io, &client, .{ .kind = .user_videos, .id = "6" }, "春", .{});
    try std.testing.expectEqual(0, result.items.len);
    try std.testing.expectEqual(100, result.raw_count);
}
