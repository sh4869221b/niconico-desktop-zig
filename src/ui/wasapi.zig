//! Shared-mode WASAPI output for already decoded signed 16-bit PCM.
//! Create, operate and close a Sink on the same presentation thread.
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

pub const Sink = struct {
    client: ?*Client = null,
    render: ?*Render = null,
    capacity: u32 = 0,
    channels: u8 = 0,
    rate: u32 = 0,
    playing: bool = false,
    owns_com: bool = false,
    last_hresult: i32 = 0,

    fn check(s: *Sink, result: i32) !void {
        if (result >= 0) return;
        s.last_hresult = result;
        return switch (@as(u32, @bitCast(result))) {
            0x80070490 => error.NoAudioEndpoint,
            0x88890004 => error.AudioDeviceInvalidated,
            0x88890008 => error.UnsupportedPCM,
            0x88890010 => error.AudioServiceUnavailable,
            else => error.WasapiCallFailed,
        };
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
        const com = CoInitializeEx(null, 2);
        // An existing MTA also permits these calls. Only balance a successful initialization.
        if (@as(u32, @bitCast(com)) != 0x80010106) {
            try s.check(com);
            s.owns_com = true;
        }
        errdefer s.close();
        var enumerator: ?*Enumerator = null;
        try s.check(CoCreateInstance(&enumerator_class, null, 1, &enumerator_iid, &enumerator));
        const en = enumerator orelse return error.NoAudioEndpoint;
        defer _ = en.v.base.release(en);
        var device: ?*Endpoint = null;
        try s.check(en.v.default_endpoint(en, 0, 1, &device)); // eRender, eMultimedia
        const ep = device orelse return error.NoAudioEndpoint;
        defer _ = ep.v.base.release(ep);
        try s.check(ep.v.activate(ep, &client_iid, 1, null, &s.client));
        const c = s.client orelse return error.NoAudioEndpoint;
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

    pub fn close(s: *Sink) void {
        if (s.client) |c| if (s.playing) {
            _ = c.v.stop(c);
        };
        if (s.render) |r| _ = r.v.base.release(r);
        if (s.client) |c| _ = c.v.base.release(c);
        if (s.owns_com) CoUninitialize();
        s.* = .{ .last_hresult = s.last_hresult };
    }
};
