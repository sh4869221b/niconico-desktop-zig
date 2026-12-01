//! Offline microbenchmark for the native playlist and segment reader.
const std = @import("std");
const hls = @import("hls.zig");
const common = @import("common.zig");

const base = "https://delivery.domand.nicovideo.jp/fixture/playlist";
const key = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
const plaintext_block = "0123456789abcdef".*;
const size = 4 * 1024 * 1024;
const iterations = 20;

const Fixture = struct {
    ciphertext: []const u8,

    pub fn delivery(self: Fixture, _: std.mem.Allocator, url: []const u8, _: []const u8, _: ?common.ByteRange, _: usize) ![]const u8 {
        return if (std.mem.endsWith(u8, url, "/key")) &key else self.ciphertext;
    }
};

fn encryptedFixture(arena: std.mem.Allocator) ![]const u8 {
    const ciphertext = try arena.alloc(u8, size + 16);
    const aes = std.crypto.core.aes.Aes128.initEnc(key);
    var previous: [16]u8 = @splat(0);
    for (0..ciphertext.len / 16) |i| {
        const block: [16]u8 = if (i == size / 16) @splat(16) else plaintext_block;
        var input: [16]u8 = undefined;
        for (0..16) |j| input[j] = previous[j] ^ block[j];
        aes.encrypt(&previous, &input);
        ciphertext[i * 16 ..][0..16].* = previous;
    }
    return ciphertext;
}

pub fn main(init: std.process.Init) !void {
    var writer: std.Io.Writer.Allocating = .init(init.gpa);
    defer writer.deinit();
    try writer.writer.writeAll("#EXTM3U\n#EXT-X-TARGETDURATION:2\n");
    for (0..1000) |i| try writer.writer.print("#EXTINF:2,\nclip{d}.cmfv\n", .{i});
    try writer.writer.writeAll("#EXT-X-ENDLIST\n");
    const manifest = writer.written();
    const fixture: Fixture = .{ .ciphertext = try encryptedFixture(init.arena.allocator()) };
    const key_ref: hls.Key = .{ .url = "https://delivery.domand.nicovideo.jp/fixture/key", .iv = null };
    const resource: hls.Resource = .{ .url = base, .key = &key_ref, .sequence = 0 };
    var working = std.heap.ArenaAllocator.init(init.gpa);
    defer working.deinit();

    const start = std.Io.Clock.awake.now(init.io).nanoseconds;
    for (0..100) |_| {
        const playlist = try hls.parse(working.allocator(), base, manifest);
        if (playlist.media.segments.len != 1000) return error.InvalidFixture;
        std.mem.doNotOptimizeAway(playlist.media.segments[999].resource.url);
        _ = working.reset(.retain_capacity);
    }
    const parsed = std.Io.Clock.awake.now(init.io).nanoseconds;
    for (0..iterations) |_| {
        const plain = try hls.read(working.allocator(), fixture, resource, "fixture", fixture.ciphertext.len);
        if (plain.len != size or !std.mem.eql(u8, plain[size - 16 ..], &plaintext_block)) return error.InvalidFixture;
        std.mem.doNotOptimizeAway(plain);
        _ = working.reset(.retain_capacity);
    }
    const end = std.Io.Clock.awake.now(init.io).nanoseconds;
    const parse_ns: f64 = @floatFromInt(parsed - start);
    const decrypt_ns: f64 = @floatFromInt(end - parsed);
    var buf: [192]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("parse_ms_per_1000_segments={d:.3} decrypt_MiB_per_second={d:.1}\n", .{
        parse_ns / 100 / 1e6, iterations * (size / (1024 * 1024)) * 1e9 / decrypt_ns,
    });
    try out.interface.flush();
}
