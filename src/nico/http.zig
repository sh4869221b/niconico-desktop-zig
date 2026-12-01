//! Synchronous, cancellable HTTP transport for the Niconico service client.
const std = @import("std");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Http = std.http;
const Tls = std.crypto.tls.Client;

pub const Request = struct {
    method: Http.Method,
    url: []const u8,
    headers: []const Http.Header,
    body: ?[]const u8 = null,
    limit: usize,
    timeout_ms: u32 = 15_000,
    capture_delivery_cookie: bool = false,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
    set_cookies: []const []const u8 = &.{},
    content_range: ?[]const u8 = null,
};

pub const Transport = struct {
    context: *anyopaque,
    sendFn: *const fn (*anyopaque, Allocator, Request) anyerror!Response,

    /// The caller owns the request arena and keeps all inputs alive until return.
    pub fn send(self: Transport, arena: Allocator, request: Request) !Response {
        return self.sendFn(self.context, arena, request);
    }
};

pub fn transport(client: *Http.Client) Transport {
    return .{ .context = client, .sendFn = send };
}

const Error = error{ Canceled, TimedOut, NetworkFailure, ProxyRefused, ResponseTooLarge, InvalidResponse, OutOfMemory };

const Job = struct {
    client: *Http.Client,
    arena: Allocator,
    request: Request,
    done: Io.Event = .unset,
    result: Error!Response = undefined,

    fn run(job: *Job) void {
        job.result = fetch(job.client, job.arena, job.request) catch |err| classify(err);
        job.done.set(job.client.io);
    }
};

fn send(context: *anyopaque, arena: Allocator, request: Request) anyerror!Response {
    const client: *Http.Client = @ptrCast(@alignCast(context));
    if (request.timeout_ms == 0) return error.TimedOut;
    const deadline: Io.Timeout = (Io.Timeout{ .duration = .{
        .raw = .fromMilliseconds(request.timeout_ms),
        .clock = .awake,
    } }).toDeadline(client.io);
    var job: Job = .{ .client = client, .arena = arena, .request = request };
    var task = client.io.concurrent(Job.run, .{&job}) catch return error.NetworkFailure;
    defer task.cancel(client.io); // Also joins the worker before borrowed inputs go out of scope.
    job.done.waitTimeout(client.io, deadline) catch |err| switch (err) {
        error.Timeout => return error.TimedOut,
        error.Canceled => return error.Canceled,
    };
    return job.result;
}

fn classify(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.ProxyRefused => error.ProxyRefused,
        error.Timeout, error.TimedOut => error.TimedOut,
        error.StreamTooLong, error.ResponseTooLarge => error.ResponseTooLarge,
        error.InvalidResponse,
        error.InvalidUrl,
        error.HttpHeadersInvalid,
        error.HttpHeadersOversize,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.HttpChunkInvalid,
        => error.InvalidResponse,
        else => error.NetworkFailure,
    };
}

fn checkHeaders(headers: []const Http.Header) !void {
    for (headers) |h| {
        if (h.name.len == 0) return error.InvalidResponse;
        for (h.name) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_\x60|~", c) == null) return error.InvalidResponse;
        }
        for (h.value) |c| if (std.ascii.isControl(c) and c != '\t') return error.InvalidResponse;
        for ([_][]const u8{ "host", "connection", "content-length", "transfer-encoding", "accept-encoding", "proxy-authorization" }) |reserved| {
            if (std.ascii.eqlIgnoreCase(h.name, reserved)) return error.InvalidResponse;
        }
    }
}

fn requestEncoding(request: Request) []const u8 {
    // Compressed byte ranges would refer to a different representation. Small
    // HLS resources such as sixteen-byte keys can grow under compression.
    if (request.limit < 1024) return "identity";
    for (request.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "Range")) return "identity";
    return "gzip, deflate";
}

fn fetch(client: *Http.Client, arena: Allocator, request: Request) !Response {
    const uri = try common.checkedUri(request.url);
    if (request.method != .GET and request.method != .POST and request.method != .HEAD) return error.InvalidResponse;
    if (request.method != .POST and request.body != null) return error.InvalidResponse;
    if (request.limit == std.math.maxInt(usize)) return error.ResponseTooLarge;
    try checkHeaders(request.headers);
    if (client.https_proxy) |proxy| return throughProxy(client, proxy, arena, request, uri);

    var req = try client.request(request.method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .omit, .accept_encoding = .{ .override = requestEncoding(request) } },
        .extra_headers = request.headers,
    });
    var complete = false;
    defer {
        // A partially consumed or rejected response must not be drained in deinit.
        if (!complete) req.connection.?.closing = true;
        req.deinit();
    }
    const conn = req.connection.?;
    if (conn.proxied or conn.protocol != .tls or !std.ascii.eqlIgnoreCase(conn.host().bytes, common.component(uri.host.?)))
        return error.NetworkFailure;

    if (request.body) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var w = try req.sendBodyUnflushed(&.{});
        try w.writer.writeAll(body);
        try w.end();
        try conn.flush();
    } else {
        try req.sendBodiless();
    }
    const head = try receiveHead(&req.reader);
    if (!head.keep_alive) conn.closing = true;
    const result = try readResponse(arena, client.allocator, request, &req.reader, head);
    complete = req.reader.state == .ready;
    return result;
}

fn responseReader(reader: *Io.Reader, max_head_len: usize) Http.Reader {
    return .{ .in = reader, .interface = undefined, .state = .ready, .max_head_len = max_head_len, .side = .response };
}

fn receiveHead(reader: *Http.Reader) !Http.Client.Response.Head {
    while (true) {
        const bytes = try reader.receiveHead();
        if (bytes.len > reader.max_head_len) return error.HttpHeadersOversize;
        if (bytes.len < 12 or !common.digits(bytes[9..12], 3)) return error.InvalidResponse;
        const head = Http.Client.Response.Head.parse(bytes) catch return error.InvalidResponse;
        const code = @backingInt(head.status);
        if (code < 100 or code > 599) return error.InvalidResponse;
        if (head.status.class() != .informational or head.status == .switching_protocols) return head;
    }
}

fn readResponse(arena: Allocator, scratch: Allocator, request: Request, reader: *Http.Reader, head: Http.Client.Response.Head) !Response {
    const code: u16 = @backingInt(head.status);
    var result: Response = .{ .status = code, .body = "" };
    if (code < 200 or code >= 300) return result;

    var cookies: std.ArrayList([]const u8) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Range")) {
            if (result.content_range != null) return error.InvalidResponse;
            result.content_range = try arena.dupe(u8, header.value);
        } else if (code == 206 and std.ascii.eqlIgnoreCase(header.name, "Content-Encoding") and
            !std.ascii.eqlIgnoreCase(header.value, "identity"))
        {
            // HLS byte ranges address the identity representation. A transfer
            // encoding, by contrast, is removed before interpreting a range.
            return error.InvalidResponse;
        } else if (request.capture_delivery_cookie and std.ascii.eqlIgnoreCase(header.name, "Set-Cookie")) {
            if (std.mem.startsWith(u8, header.value, "domand_bid=")) {
                try cookies.append(arena, try arena.dupe(u8, header.value));
            }
        }
    }
    result.set_cookies = cookies.items;
    if (request.method == .HEAD or code == 204 or code == 205) return result;
    if (head.content_length != null and head.transfer_encoding == .chunked) return error.InvalidResponse;
    if (head.content_length) |n| if (n > request.limit) return error.ResponseTooLarge;
    if (head.content_encoding != .identity and head.content_encoding != .gzip and head.content_encoding != .deflate) return error.InvalidResponse;
    const compressed = head.content_encoding != .identity;

    var transfer_buffer: [1024]u8 = undefined;
    const input = reader.bodyReader(&transfer_buffer, head.transfer_encoding, head.content_length);
    const storage = if (compressed) scratch else arena;
    const encoded = input.allocRemaining(storage, .limited(request.limit)) catch |err| {
        if (reader.body_err) |specific| return specific;
        return err;
    };
    defer if (compressed) scratch.free(encoded);
    if (head.content_length) |n| if (encoded.len != n) return error.InvalidResponse;
    if (head.transfer_encoding == .chunked and reader.state != .ready) return error.InvalidResponse;
    if (!compressed) {
        result.body = encoded;
        return result;
    }

    var encoded_reader: Io.Reader = .fixed(encoded);
    const window = try scratch.alloc(u8, std.compress.flate.max_window_len);
    defer scratch.free(window);
    const container: std.compress.flate.Container = if (head.content_encoding == .gzip) .gzip else .zlib;
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(arena);
    while (true) {
        const start = plain.items.len;
        var inflater: std.compress.flate.Decompress = .init(&encoded_reader, container, window);
        // appendRemaining's limit is exclusive, shared by all gzip members.
        inflater.reader.appendRemaining(arena, &plain, .limited(request.limit - start + 1)) catch |err| switch (err) {
            error.ReadFailed => return error.InvalidResponse,
            else => |e| return e,
        };
        if (inflater.err != null) return error.InvalidResponse;
        const member = plain.items[start..];
        // Zig 0.17.1 exposes the footer fields without verifying them.
        switch (inflater.container_metadata) {
            .gzip => |footer| {
                if (footer.count != @as(u32, @truncate(member.len)) or footer.crc != std.hash.Crc32.hash(member))
                    return error.InvalidResponse;
            },
            .zlib => |footer| if (footer.adler != std.hash.Adler32.hash(member)) return error.InvalidResponse,
            .raw => unreachable,
        }
        if (encoded_reader.bufferedLen() == 0) break;
        if (container != .gzip) return error.InvalidResponse;
    }
    result.body = try plain.toOwnedSlice(arena);
    return result;
}

fn ensureTrust(client: *Http.Client) !void {
    const io = client.io;
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    const now = Io.Clock.real.now(io);
    var roots: std.crypto.Certificate.Bundle = .empty;
    errdefer roots.deinit(client.allocator);
    try roots.rescan(client.allocator, io, now);
    client.ca_bundle.deinit(client.allocator);
    client.ca_bundle = roots;
    client.now = now;
}

/// CONNECT authenticates the origin only after the tunneled TLS handshake.
/// An HTTP-level fallback would disclose the service headers to the proxy.
fn throughProxy(client: *Http.Client, proxy: *Http.Client.Proxy, arena: Allocator, request: Request, uri: std.Uri) !Response {
    if (!proxy.supports_connect) return error.NetworkFailure;
    try ensureTrust(client);
    const io = client.io;
    const conn = try client.connectTcp(proxy.host, proxy.port, proxy.protocol);
    defer {
        // The pooled connection records the proxy's authority, not the tunneled origin.
        conn.closing = true;
        client.connection_pool.release(conn, io);
    }
    if (conn.proxied or conn.protocol != proxy.protocol or !conn.host().eql(proxy.host)) return error.NetworkFailure;
    const host = common.component(uri.host.?);
    _ = Io.net.HostName.init(host) catch return error.InvalidResponse;
    const out = conn.writer();
    try out.print("CONNECT {s}:443 HTTP/1.1\r\nHost: {s}:443\r\n", .{ host, host });
    if (proxy.authorization) |auth| {
        for (auth) |c| if (c < ' ' or c > '~') return error.InvalidResponse;
        try out.print("Proxy-Authorization: {s}\r\n", .{auth});
    }
    try out.writeAll("\r\n");
    try conn.flush();
    var connect_reader = responseReader(conn.reader(), client.read_buffer_size);
    const connect_head = try receiveHead(&connect_reader);
    // An explicit refusal from the configured proxy ends this operation.
    // Catalog searches can use another origin for ordinary service failures.
    if (connect_head.status != .ok) return error.ProxyRefused;

    var encrypted_in_buf: [Tls.min_buffer_len]u8 = undefined;
    var encrypted_in = conn.reader().limited(.unlimited, &encrypted_in_buf);
    var encrypted_out_buf: [Tls.min_buffer_len]u8 = undefined;
    var encrypted_out: TunnelWriter = .{
        .conn = conn,
        .writer = .{ .buffer = &encrypted_out_buf, .vtable = &.{ .drain = TunnelWriter.drain, .flush = TunnelWriter.flush } },
    };
    var entropy: [Tls.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    const inner_read = try client.allocator.alloc(u8, Tls.min_buffer_len + client.read_buffer_size);
    defer client.allocator.free(inner_read);
    var inner_write: [4096]u8 = undefined;
    var tls = try Tls.init(&encrypted_in.interface, &encrypted_out.writer, .{
        .host = .{ .explicit = host },
        .ca = .{ .bundle = .{
            .gpa = client.allocator,
            .io = io,
            .lock = &client.ca_bundle_lock,
            .bundle = &client.ca_bundle,
        } },
        .realtime_now = Io.Clock.real.now(io),
        .entropy = &entropy,
        .read_buffer = inner_read,
        .write_buffer = &inner_write,
    });
    try writeOriginRequest(&tls.writer, request, uri);
    try tls.writer.flush();
    try encrypted_out.writer.flush();
    var reader = responseReader(&tls.reader, client.read_buffer_size);
    const head = try receiveHead(&reader);
    return readResponse(arena, client.allocator, request, &reader, head);
}

/// TLS needs a complete encrypted-record buffer. A flush must reach the
/// socket even when the connection to the proxy has its own TLS layer.
const TunnelWriter = struct {
    conn: *Http.Client.Connection,
    writer: Io.Writer,

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *TunnelWriter = @fieldParentPtr("writer", writer);
        try self.conn.writer().writeAll(writer.buffered());
        writer.end = 0;
        return self.conn.writer().writeSplat(data, splat);
    }

    fn flush(writer: *Io.Writer) Io.Writer.Error!void {
        const self: *TunnelWriter = @fieldParentPtr("writer", writer);
        try self.conn.writer().writeAll(writer.buffered());
        writer.end = 0;
        try self.conn.flush();
    }
};

fn writeOriginRequest(w: *Io.Writer, request: Request, uri: std.Uri) Io.Writer.Error!void {
    try w.print("{s} ", .{@tagName(request.method)});
    try uri.writeToStream(w, .{ .path = true, .query = true });
    try w.writeAll(" HTTP/1.1\r\nHost: ");
    try uri.writeToStream(w, .{ .authority = true });
    try w.print("\r\nConnection: close\r\nAccept-Encoding: {s}\r\n", .{requestEncoding(request)});
    if (request.body) |body| try w.print("Content-Length: {d}\r\n", .{body.len});
    for (request.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    try w.writeAll("\r\n");
    if (request.body) |body| try w.writeAll(body);
}

fn fixtureResponse(arena: Allocator, request: Request, bytes: []const u8) !Response {
    var source: Io.Reader = .fixed(bytes);
    var reader = responseReader(&source, 8192);
    const head = try receiveHead(&reader);
    return readResponse(arena, std.testing.allocator, request, &reader, head) catch |err| classify(err);
}

const fixture_request: Request = .{ .method = .GET, .url = "https://origin.invalid/unit", .headers = &.{}, .limit = 1024 };
// Gzip encoding of "alice" repeated 100 times.
const fixture_gzip = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 2, 3, 75, 204, 201, 76, 78, 77, 28, 37, 70, 18, 1, 0, 162, 162, 173, 211, 244, 1, 0, 0 };

test "reads framed bodies, captures only requested delivery cookies and content range" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const sample = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-5/12\r\nTransfer-Encoding: chunked\r\n" ++
        "Set-Cookie: unrelated=example\r\nSet-Cookie: domand_bid=example; Secure; Path=/\r\n\r\n" ++
        "1\r\nu\r\n3\r\nnit\r\n0\r\n\r\n";
    var request = fixture_request;
    const anonymous = try fixtureResponse(memory.allocator(), request, sample);
    try std.testing.expectEqual(0, anonymous.set_cookies.len);
    request.capture_delivery_cookie = true;
    var wire = sample.*;
    const result = try fixtureResponse(memory.allocator(), request, &wire);
    @memset(&wire, 0);
    try std.testing.expectEqualStrings("unit", result.body);
    try std.testing.expectEqualStrings("bytes 2-5/12", result.content_range.?);
    try std.testing.expectEqual(1, result.set_cookies.len);
    try std.testing.expectEqualStrings("domand_bid=example; Secure; Path=/", result.set_cookies[0]);
}

test "rejects incomplete framing and bounds both representations of compressed bodies" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var req = fixture_request;
    try std.testing.expectError(error.InvalidResponse, fixtureResponse(arena, req, "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nabc"));
    try std.testing.expectError(error.InvalidResponse, fixtureResponse(arena, req, "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try std.testing.expectError(error.InvalidResponse, fixtureResponse(arena, req, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nab"));
    const bytes = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 30\r\n\r\n" ++ fixture_gzip;
    req.limit = 29;
    try std.testing.expectError(error.ResponseTooLarge, fixtureResponse(arena, req, bytes));
    req.limit = 499;
    try std.testing.expectError(error.ResponseTooLarge, fixtureResponse(arena, req, bytes));
    req.limit = 500;
    const result = try fixtureResponse(arena, req, bytes);
    try std.testing.expectEqual(500, result.body.len);
    try std.testing.expectEqualStrings("alice", result.body[0..5]);
    req.limit = 0;
    const redirect = try fixtureResponse(arena, req, "HTTP/1.1 302 Found\r\nLocation: https://other.invalid/\r\nContent-Length: 1000000\r\n\r\n");
    try std.testing.expectEqual(302, redirect.status);
    try std.testing.expectEqualStrings("", redirect.body);
}

test "interim response headers are skipped until the final response" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var req = fixture_request;
    req.capture_delivery_cookie = true;
    const result = try fixtureResponse(memory.allocator(), req, "HTTP/1.1 103 Early Hints\r\nSet-Cookie: domand_bid=provisional\r\n\r\n" ++
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nunit");
    try std.testing.expectEqual(200, result.status);
    try std.testing.expectEqualStrings("unit", result.body);
    try std.testing.expectEqual(0, result.set_cookies.len);
}

test "gzip members and zlib bodies validate their footers before delivery" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const gzip_head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n";
    const deflate_head = "HTTP/1.1 200 OK\r\nContent-Encoding: deflate\r\n\r\n";
    const zlib_unit = "\x78\x9c\x2b\xcd\xcb\x2c\x01\x00\x04\x68\x01\xc1";
    var req = fixture_request;
    req.limit = 1000;
    const both = gzip_head ++ fixture_gzip ++ fixture_gzip;
    const gzip_result = try fixtureResponse(arena, req, both);
    const expected: [200][5]u8 = @splat("alice".*);
    try std.testing.expectEqualStrings(std.mem.asBytes(&expected), gzip_result.body);
    req.limit -= 1;
    try std.testing.expectError(error.ResponseTooLarge, fixtureResponse(arena, req, both));
    const zlib_result = try fixtureResponse(arena, req, deflate_head ++ zlib_unit);
    try std.testing.expectEqualStrings("unit", zlib_result.body);
    for ([_]usize{ fixture_gzip.len - 8, fixture_gzip.len - 4 }) |footer_byte| {
        var wrong = fixture_gzip;
        wrong[footer_byte] ^= 1;
        try std.testing.expectError(error.InvalidResponse, fixtureResponse(arena, req, gzip_head ++ wrong));
    }
    var wrong_zlib = zlib_unit.*;
    wrong_zlib[wrong_zlib.len - 1] ^= 1;
    try std.testing.expectError(error.InvalidResponse, fixtureResponse(arena, req, deflate_head ++ wrong_zlib));
}

test "partial content must match the requested identity representation" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var req = fixture_request;
    req.headers = &.{.{ .name = "Range", .value = "bytes=0-499" }};
    const response = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-499/1000\r\nContent-Encoding: gzip\r\n\r\n" ++ fixture_gzip;
    try std.testing.expectError(error.InvalidResponse, fixtureResponse(memory.allocator(), req, response));
    const transfer = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-499/1000\r\nTransfer-Encoding: gzip, chunked\r\n\r\n1e\r\n" ++ fixture_gzip ++ "\r\n0\r\n\r\n";
    const result = try fixtureResponse(memory.allocator(), req, transfer);
    try std.testing.expectEqual(500, result.body.len);
}

const ProxyFixture = struct {
    server: *Io.net.Server,
    mode: enum { refuse, challenge, stall },
    received_connect: Io.Event = .unset,

    fn serve(self: *ProxyFixture) !void {
        const io = std.testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var in_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(io, &in_buf);
        var head_reader = responseReader(&net_reader.interface, in_buf.len);
        const bytes = try head_reader.receiveHead();
        try std.testing.expect(std.mem.startsWith(u8, bytes, "CONNECT origin.invalid:443 HTTP/1.1\r\n"));
        try std.testing.expect(std.mem.find(u8, bytes, "X-Unit-Header") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "/unit") == null);
        self.received_connect.set(io);
        var out_buf: [128]u8 = undefined;
        var out = stream.writer(io, &out_buf);
        switch (self.mode) {
            .refuse => {
                try out.interface.writeAll("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
                try out.interface.flush();
            },
            .challenge => {
                try out.interface.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
                try out.interface.flush();
                const tls_record = try net_reader.interface.takeArray(5);
                try std.testing.expectEqual(@as(u8, 0x16), tls_record[0]);
                try std.testing.expectEqual(@as(u8, 3), tls_record[1]);
            },
            .stall => {
                var stop: Io.Event = .unset;
                try stop.wait(io);
            },
        }
    }
};

test "proxy refusal, tunneled TLS handshake and request deadline through send" {
    const io = std.testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var proxy: Http.Client.Proxy = .{ .protocol = .plain, .host = try .init("127.0.0.1"), .port = server.socket.address.getPort(), .authorization = null, .supports_connect = true };
    var client: Http.Client = .{ .allocator = std.testing.allocator, .io = io, .https_proxy = &proxy, .now = Io.Clock.real.now(io) };
    defer client.deinit();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var fixture: ProxyFixture = .{ .server = &server, .mode = .refuse };
    for ([_]@TypeOf(fixture.mode){ .refuse, .challenge, .stall }) |mode| {
        fixture.mode = mode;
        fixture.received_connect = .unset;
        var server_task = try io.concurrent(ProxyFixture.serve, .{&fixture});
        defer _ = server_task.cancel(io) catch {};
        var request = fixture_request;
        request.headers = &.{.{ .name = "X-Unit-Header", .value = "sample" }};
        request.timeout_ms = if (mode == .stall) 250 else 2_000;
        const expected: anyerror = switch (mode) {
            .refuse => error.ProxyRefused,
            .challenge => error.NetworkFailure,
            .stall => error.TimedOut,
        };
        try std.testing.expectError(expected, transport(&client).send(memory.allocator(), request));
        try std.testing.expect(fixture.received_connect.isSet());
        if (mode != .stall) try server_task.await(io);
    }

    fixture.mode = .stall;
    fixture.received_connect = .unset;
    var server_task = try io.concurrent(ProxyFixture.serve, .{&fixture});
    defer _ = server_task.cancel(io) catch {};
    var sending = try io.concurrent(Transport.send, .{ transport(&client), memory.allocator(), fixture_request });
    defer _ = sending.cancel(io) catch {};
    try fixture.received_connect.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    try std.testing.expectError(error.Canceled, sending.cancel(io));
}
