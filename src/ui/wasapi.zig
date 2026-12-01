//! Shared-mode WASAPI output for already decoded signed 16-bit PCM.
//! Create, operate and close a Sink on the same presentation thread. Keep
//! the thread's COM apartment alive across seeks and close it after ui.run.
const std = @import("std");
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const enumerator_class: Guid = .{ .a = 0xbcde0395, .b = 0xe52f, .c = 0x467c, .d = .{ 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e } };
const enumerator_iid: Guid = .{ .a = 0xa95664d2, .b = 0x9614, .c = 0x4f35, .d = .{ 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6 } };
const client_iid: Guid = .{ .a = 0x1cb9ad4c, .b = 0xdbfa, .c = 0x4c32, .d = .{ 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2 } };
const render_iid: Guid = .{ .a = 0xf294acfc, .b = 0x3146, .c = 0x4483, .d = .{ 0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2 } };

const WaveFormat = extern struct {
    tag: u16 = 1,
    channels: u16,
    rate: u32,
    bytes_per_second: u32,
    block_align: u16,
    bits: u16 = 16,
    extra: u16 = 0,
};
const Unused = *const anyopaque;
const UnknownMethods = extern struct {
    query_interface: Unused,
    add_ref: Unused,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
};
const Enumerator = extern struct {
    v: *const extern struct {
        base: UnknownMethods,
        enum_endpoints: Unused,
        default_endpoint: *const fn (*Enumerator, i32, i32, *?*Endpoint) callconv(.winapi) i32,
    },
};
const Endpoint = extern struct {
    v: *const extern struct {
        base: UnknownMethods,
        activate: *const fn (*Endpoint, *const Guid, u32, ?*anyopaque, *?*Client) callconv(.winapi) i32,
    },
};
const Client = extern struct {
    v: *const extern struct {
        base: UnknownMethods,
        initialize: *const fn (*Client, i32, u32, i64, i64, *const WaveFormat, ?*const Guid) callconv(.winapi) i32,
        size: *const fn (*Client, *u32) callconv(.winapi) i32,
        latency: Unused,
        padding: *const fn (*Client, *u32) callconv(.winapi) i32,
        is_supported: Unused,
        mix_format: Unused,
        period: Unused,
        start: *const fn (*Client) callconv(.winapi) i32,
        stop: *const fn (*Client) callconv(.winapi) i32,
        reset: Unused,
        event: Unused,
        service: *const fn (*Client, *const Guid, *?*Render) callconv(.winapi) i32,
    },
};
const Render = extern struct {
    v: *const extern struct {
        base: UnknownMethods,
        get_buffer: *const fn (*Render, u32, *?[*]u8) callconv(.winapi) i32,
        release_buffer: *const fn (*Render, u32, u32) callconv(.winapi) i32,
    },
};

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const Guid, ?*anyopaque, u32, *const Guid, *?*Enumerator) callconv(.winapi) i32;

const Apartment = enum { uninitialized, borrowed, owned };
const changed_mode: i32 = @bitCast(@as(u32, 0x80010106));
const not_found: i32 = @bitCast(@as(u32, 0x80070490));

pub const Sink = struct {
    client: ?*Client = null,
    render: ?*Render = null,
    capacity: u32 = 0,
    channels: u8 = 0,
    rate: u32 = 0,
    playing: bool = false,
    apartment: Apartment = .uninitialized,
    last_hresult: i32 = 0,

    fn check(s: *Sink, result: i32) !void {
        if (result >= 0) return;
        s.last_hresult = result;
        return switch (@as(u32, @bitCast(result))) {
            0x88890004 => error.AudioDeviceInvalidated,
            0x88890008 => error.UnsupportedPCM,
            0x88890010 => error.AudioServiceUnavailable,
            else => error.WasapiCallFailed,
        };
    }

    fn checkDefaultEndpoint(s: *Sink, result: i32) !void {
        // E_NOTFOUND from this lookup specifically means there is no
        // default rendering device. A later COM/stream error is separate.
        if (result == not_found) {
            s.last_hresult = result;
            return error.NoAudioEndpoint;
        }
        try s.check(result);
    }

    fn enterApartment(s: *Sink) !void {
        if (s.apartment != .uninitialized) return;
        const com = CoInitializeEx(null, 2); // COINIT_APARTMENTTHREADED
        if (com == changed_mode) {
            s.apartment = .borrowed;
            return;
        }
        try s.check(com);
        s.apartment = .owned; // Balance both S_OK and S_FALSE.
    }

    pub fn configure(s: *Sink, rate: u32, channels: u8) !void {
        if (s.client != null) {
            if (rate != s.rate or channels != s.channels) return error.AudioFormatChanged;
            return;
        }
        if (rate == 0 or channels == 0 or channels > 2) return error.UnsupportedPCM;
        const alignment = @as(u16, channels) * 2;
        const format: WaveFormat = .{
            .channels = channels,
            .rate = rate,
            .bytes_per_second = try std.math.mul(u32, rate, alignment),
            .block_align = alignment,
        };
        try s.enterApartment();
        errdefer s.resetStream();
        var enumerator: ?*Enumerator = null;
        try s.check(CoCreateInstance(&enumerator_class, null, 1, &enumerator_iid, &enumerator));
        const en = enumerator orelse return error.MissingComInterface;
        defer _ = en.v.base.release(en);
        var device: ?*Endpoint = null;
        try s.checkDefaultEndpoint(en.v.default_endpoint(en, 0, 1, &device)); // eRender, eMultimedia
        const ep = device orelse return error.MissingComInterface;
        defer _ = ep.v.base.release(ep);
        try s.check(ep.v.activate(ep, &client_iid, 1, null, &s.client));
        const c = s.client orelse return error.MissingComInterface;
        // Shared PCM stream, 100 ms endpoint buffer. The audio engine may mix
        // or resample PCM to the hardware format. Compressed input is impossible.
        try s.check(c.v.initialize(c, 0, 0x88000000, 1_000_000, 0, &format, null));
        try s.check(c.v.size(c, &s.capacity));
        try s.check(c.v.service(c, &render_iid, &s.render));
        if (s.capacity == 0 or s.render == null) return error.NoAudioBuffer;
        s.channels = channels;
        s.rate = rate;
    }

    pub fn padding(s: *Sink) !u32 {
        const c = s.client orelse return 0;
        var frames: u32 = 0;
        try s.check(c.v.padding(c, &frames));
        return frames;
    }

    /// Copies directly into the endpoint buffer. The number returned is in
    /// frames per channel. A full endpoint returns zero without blocking.
    pub fn write(s: *Sink, samples: ?[]const i16, requested: usize, gain: u8) !usize {
        const r = s.render orelse return error.NoAudioBuffer;
        const count: u32 = @intCast(@min(requested, s.capacity -| try s.padding()));
        if (count == 0) return 0;
        const n = @as(usize, count) * s.channels;
        if (samples) |data| if (data.len < n) return error.IncompleteAudioBlock;
        var out: ?[*]u8 = null;
        try s.check(r.v.get_buffer(r, count, &out));
        const silence = samples == null or gain == 0;
        if (!silence) {
            const dest_ptr = out orelse {
                _ = r.v.release_buffer(r, 0, 0);
                return error.NoAudioBuffer;
            };
            const dest: [*]align(1) i16 = @ptrCast(dest_ptr);
            const src = samples.?[0..n];
            if (gain >= 100) {
                @memcpy(dest[0..n], src);
            } else {
                for (dest[0..n], src) |*d, value| d.* = @intCast(@divTrunc(@as(i32, value) * gain, 100));
            }
        }
        try s.check(r.v.release_buffer(r, count, if (silence) 2 else 0)); // AUDCLNT_BUFFERFLAGS_SILENT
        return count;
    }

    pub fn setPlaying(s: *Sink, value: bool) !void {
        const c = s.client orelse return;
        if (value == s.playing) return;
        try s.check(if (value) c.v.start(c) else c.v.stop(c));
        s.playing = value;
    }

    /// Discard endpoint state at a seek, player close or failed configure.
    /// Leave the COM apartment usable by the presentation thread.
    pub fn resetStream(s: *Sink) void {
        const old = s.*;
        s.* = .{ .apartment = old.apartment, .last_hresult = old.last_hresult };
        if (old.client) |c| if (old.playing) {
            _ = c.v.stop(c);
        };
        if (old.render) |r| _ = r.v.base.release(r);
        if (old.client) |c| _ = c.v.base.release(c);
    }

    /// Call after the UI loop, including when no endpoint could be opened.
    /// Final COM uninitialization can run a modal message loop.
    pub fn close(s: *Sink) void {
        s.resetStream();
        const owned = s.apartment == .owned;
        s.apartment = .uninitialized;
        if (owned) CoUninitialize();
    }
};

test "only a missing default endpoint is reported as NoAudioEndpoint" {
    var sink: Sink = .{};
    try std.testing.expectError(error.NoAudioEndpoint, sink.checkDefaultEndpoint(not_found));
    try std.testing.expectEqual(not_found, sink.last_hresult);
    try std.testing.expectError(error.WasapiCallFailed, sink.check(not_found));
    const unavailable: i32 = @bitCast(@as(u32, 0x88890010));
    try std.testing.expectError(error.AudioServiceUnavailable, sink.checkDefaultEndpoint(unavailable));
    try std.testing.expectEqual(unavailable, sink.last_hresult);
    try std.testing.expectError(error.AudioDeviceInvalidated, sink.checkDefaultEndpoint(@bitCast(@as(u32, 0x88890004))));
    try std.testing.expectError(error.UnsupportedPCM, sink.check(@bitCast(@as(u32, 0x88890008))));
}

test "a reentrant endpoint stop releases each interface once and retains the apartment" {
    const Fixture = struct {
        client: Client,
        render: Render,
        sink: Sink = .{},
        stops: u8 = 0,
        render_releases: u8 = 0,
        client_releases: u8 = 0,
        render_released_first: bool = false,

        fn stop(c: *Client) callconv(.winapi) i32 {
            const f: *@This() = @fieldParentPtr("client", c);
            f.stops += 1;
            if (f.stops == 1) f.sink.resetStream();
            return 0;
        }

        fn releaseRender(raw: *anyopaque) callconv(.winapi) u32 {
            const r: *Render = @ptrCast(@alignCast(raw));
            const f: *@This() = @fieldParentPtr("render", r);
            f.render_releases += 1;
            return 0;
        }

        fn releaseClient(raw: *anyopaque) callconv(.winapi) u32 {
            const c: *Client = @ptrCast(@alignCast(raw));
            const f: *@This() = @fieldParentPtr("client", c);
            f.render_released_first = f.render_releases == 1 and f.client_releases == 0;
            f.client_releases += 1;
            return 0;
        }
    };
    var client_v: std.meta.Child(@FieldType(Client, "v")) = undefined;
    client_v.stop = Fixture.stop;
    client_v.base.release = Fixture.releaseClient;
    var render_v: std.meta.Child(@FieldType(Render, "v")) = undefined;
    render_v.base.release = Fixture.releaseRender;
    var fixture: Fixture = .{ .client = .{ .v = &client_v }, .render = .{ .v = &render_v } };
    fixture.sink = .{ .client = &fixture.client, .render = &fixture.render, .playing = true, .apartment = .borrowed };
    fixture.sink.resetStream();
    fixture.sink.resetStream();
    try std.testing.expectEqual(@as(u8, 1), fixture.stops);
    try std.testing.expectEqual(@as(u8, 1), fixture.render_releases);
    try std.testing.expectEqual(@as(u8, 1), fixture.client_releases);
    try std.testing.expect(fixture.render_released_first);
    try std.testing.expect(fixture.sink.client == null and fixture.sink.render == null);
    try std.testing.expectEqual(Apartment.borrowed, fixture.sink.apartment);
}

test "render packets respect endpoint padding, stereo gain and silence flags" {
    const Fixture = struct {
        client: Client,
        render: Render,
        pending: u32 = 2,
        samples: [8]i16 = @splat(-1),
        acquisitions: usize = 0,
        acquired: u32 = 0,
        released: u32 = 0,
        flags: u32 = 0,

        fn padding(c: *Client, frames: *u32) callconv(.winapi) i32 {
            const f: *@This() = @fieldParentPtr("client", c);
            frames.* = f.pending;
            return 0;
        }

        fn get(r: *Render, frames: u32, data: *?[*]u8) callconv(.winapi) i32 {
            const f: *@This() = @fieldParentPtr("render", r);
            f.acquisitions += 1;
            f.acquired = frames;
            data.* = @ptrCast(&f.samples);
            return 0;
        }

        fn release(r: *Render, frames: u32, flags: u32) callconv(.winapi) i32 {
            const f: *@This() = @fieldParentPtr("render", r);
            f.released = frames;
            f.flags = flags;
            return 0;
        }
    };
    var cv: std.meta.Child(@FieldType(Client, "v")) = undefined;
    cv.padding = Fixture.padding;
    var rv: std.meta.Child(@FieldType(Render, "v")) = undefined;
    rv.get_buffer = Fixture.get;
    rv.release_buffer = Fixture.release;
    var f: Fixture = .{ .client = .{ .v = &cv }, .render = .{ .v = &rv } };
    var sink: Sink = .{ .client = &f.client, .render = &f.render, .capacity = 4, .channels = 2 };
    const input = [_]i16{ -1280, 1600, 80, -100, 1000, -1000 };
    try std.testing.expectEqual(@as(usize, 2), try sink.write(&input, 3, 50));
    try std.testing.expectEqual(@as(u32, 2), f.acquired);
    try std.testing.expectEqual(f.acquired, f.released);
    try std.testing.expectEqual(@as(u32, 0), f.flags);
    try std.testing.expectEqualSlices(i16, &.{ -640, 800, 40, -50, -1, -1, -1, -1 }, &f.samples);
    try std.testing.expectError(error.IncompleteAudioBlock, sink.write(input[0..1], 3, 100));
    f.pending = 4;
    try std.testing.expectEqual(@as(usize, 0), try sink.write(&input, 3, 100));
    try std.testing.expectEqual(@as(usize, 1), f.acquisitions);
    f.pending = 3;
    try std.testing.expectEqual(@as(usize, 1), try sink.write(null, 3, 0));
    try std.testing.expectEqual(@as(u32, 1), f.released);
    try std.testing.expectEqual(@as(u32, 2), f.flags);
}

test "Windows balances owned and borrowed COM apartments after endpoint resets" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Worker = struct {
        fn run(result: *?anyerror) void {
            verify() catch |err| {
                result.* = err;
            };
        }

        fn verify() !void {
            var sink: Sink = .{};
            defer sink.close();
            try sink.enterApartment();
            try std.testing.expectEqual(Apartment.owned, sink.apartment);
            sink.resetStream();
            try sink.enterApartment();
            // A different mode on this fresh thread can succeed only after
            // the last active STA reference is released.
            const during = CoInitializeEx(null, 0);
            if (during >= 0) CoUninitialize();
            try std.testing.expectEqual(changed_mode, during);
            sink.close();
            const mta = CoInitializeEx(null, 0);
            defer if (mta >= 0) CoUninitialize();
            try std.testing.expectEqual(@as(i32, 0), mta);
            try sink.enterApartment();
            try std.testing.expectEqual(Apartment.borrowed, sink.apartment);
            sink.resetStream();
            sink.close();
            const after = CoInitializeEx(null, 2);
            if (after >= 0) CoUninitialize();
            try std.testing.expectEqual(changed_mode, after);
        }
    };
    var result: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&result});
    thread.join();
    if (result) |err| return err;
}
