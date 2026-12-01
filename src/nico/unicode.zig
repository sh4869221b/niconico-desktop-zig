//! Title filtering uses Unicode 17.0.0 simple lowercase (also used by Go 1.27.3).
//! Source: https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt
//! SHA-256: 2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c
//! The range table groups the Simple_Lowercase_Mapping column by equal delta
//! and adjacent source values one or two code points apart. ASCII uses Zig's
//! standard library. The Unicode data notice appears below.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

/// Match the query anywhere in the title after applying simple lowercase to
/// both strings. Each malformed UTF-8 byte decodes to one U+FFFD, as for a Go
/// rune iteration. Input slices are borrowed and all scratch storage is freed.
pub fn containsFold(arena: Allocator, title: []const u8, query: []const u8) !bool {
    if (query.len == 0) return true;
    if (title.len == 0) return false;
    var needle: Bytes = .empty;
    defer needle.deinit(arena);
    var haystack: Bytes = .empty;
    defer haystack.deinit(arena);
    const lower_query = try lowered(arena, query, &needle);
    const lower_title = try lowered(arena, title, &haystack);
    return std.mem.find(u8, lower_title, lower_query) != null;
}

const Rune = struct { value: u21 = 0xfffd, width: usize = 1 };

fn readRune(bytes: []const u8) Rune {
    if (bytes[0] < 0x80) return .{ .value = bytes[0] };
    const width = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{};
    if (width > bytes.len) return .{};
    const value = std.unicode.utf8Decode(bytes[0..width]) catch return .{};
    return .{ .value = value, .width = width };
}

fn lowered(arena: Allocator, input: []const u8, out: *Bytes) ![]const u8 {
    var offset: usize = 0;
    var unchanged: usize = 0;
    while (offset < input.len) {
        const r = readRune(input[offset..]);
        const cp = simpleLower(r.value);
        const end = offset + r.width;
        if (cp != r.value or (r.value == 0xfffd and r.width == 1)) {
            if (out.capacity == 0) try out.ensureTotalCapacity(arena, input.len);
            try out.appendSlice(arena, input[unchanged..offset]);
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &utf8) catch unreachable;
            try out.appendSlice(arena, utf8[0..n]);
            unchanged = end;
        }
        offset = end;
    }
    if (unchanged == 0) return input;
    try out.appendSlice(arena, input[unchanged..]);
    return out.items;
}

const Range = packed struct(u64) {
    first: u21,
    last: u21,
    delta: i21,
    alternating: bool,
};

fn span(first: u21, last: u21, delta: i21, stride: u2) Range {
    return .{ .first = first, .last = last, .delta = delta, .alternating = stride == 2 };
}

fn simpleLower(cp: u21) u21 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const range = ranges[mid];
        if (cp < range.first) {
            hi = mid;
        } else if (cp > range.last) {
            lo = mid + 1;
        } else {
            if (range.alternating and (cp - range.first) % 2 != 0) return cp;
            return @intCast(@as(i32, cp) + range.delta);
        }
    }
    return cp;
}

// UnicodeData.txt column 14, converted to inclusive (first, last, delta, stride).
const ranges = [_]Range{
    span(0x00c0, 0x00d6, 32, 1),
    span(0x00d8, 0x00de, 32, 1),
    span(0x0100, 0x012e, 1, 2),
    span(0x0130, 0x0130, -199, 1),
    span(0x0132, 0x0136, 1, 2),
    span(0x0139, 0x0147, 1, 2),
    span(0x014a, 0x0176, 1, 2),
    span(0x0178, 0x0178, -121, 1),
    span(0x0179, 0x017d, 1, 2),
    span(0x0181, 0x0181, 210, 1),
    span(0x0182, 0x0184, 1, 2),
    span(0x0186, 0x0186, 206, 1),
    span(0x0187, 0x0187, 1, 1),
    span(0x0189, 0x018a, 205, 1),
    span(0x018b, 0x018b, 1, 1),
    span(0x018e, 0x018e, 79, 1),
    span(0x018f, 0x018f, 202, 1),
    span(0x0190, 0x0190, 203, 1),
    span(0x0191, 0x0191, 1, 1),
    span(0x0193, 0x0193, 205, 1),
    span(0x0194, 0x0194, 207, 1),
    span(0x0196, 0x0196, 211, 1),
    span(0x0197, 0x0197, 209, 1),
    span(0x0198, 0x0198, 1, 1),
    span(0x019c, 0x019c, 211, 1),
    span(0x019d, 0x019d, 213, 1),
    span(0x019f, 0x019f, 214, 1),
    span(0x01a0, 0x01a4, 1, 2),
    span(0x01a6, 0x01a6, 218, 1),
    span(0x01a7, 0x01a7, 1, 1),
    span(0x01a9, 0x01a9, 218, 1),
    span(0x01ac, 0x01ac, 1, 1),
    span(0x01ae, 0x01ae, 218, 1),
    span(0x01af, 0x01af, 1, 1),
    span(0x01b1, 0x01b2, 217, 1),
    span(0x01b3, 0x01b5, 1, 2),
    span(0x01b7, 0x01b7, 219, 1),
    span(0x01b8, 0x01b8, 1, 1),
    span(0x01bc, 0x01bc, 1, 1),
    span(0x01c4, 0x01c4, 2, 1),
    span(0x01c5, 0x01c5, 1, 1),
    span(0x01c7, 0x01c7, 2, 1),
    span(0x01c8, 0x01c8, 1, 1),
    span(0x01ca, 0x01ca, 2, 1),
    span(0x01cb, 0x01db, 1, 2),
    span(0x01de, 0x01ee, 1, 2),
    span(0x01f1, 0x01f1, 2, 1),
    span(0x01f2, 0x01f4, 1, 2),
    span(0x01f6, 0x01f6, -97, 1),
    span(0x01f7, 0x01f7, -56, 1),
    span(0x01f8, 0x021e, 1, 2),
    span(0x0220, 0x0220, -130, 1),
    span(0x0222, 0x0232, 1, 2),
    span(0x023a, 0x023a, 10795, 1),
    span(0x023b, 0x023b, 1, 1),
    span(0x023d, 0x023d, -163, 1),
    span(0x023e, 0x023e, 10792, 1),
    span(0x0241, 0x0241, 1, 1),
    span(0x0243, 0x0243, -195, 1),
    span(0x0244, 0x0244, 69, 1),
    span(0x0245, 0x0245, 71, 1),
    span(0x0246, 0x024e, 1, 2),
    span(0x0370, 0x0372, 1, 2),
    span(0x0376, 0x0376, 1, 1),
    span(0x037f, 0x037f, 116, 1),
    span(0x0386, 0x0386, 38, 1),
    span(0x0388, 0x038a, 37, 1),
    span(0x038c, 0x038c, 64, 1),
    span(0x038e, 0x038f, 63, 1),
    span(0x0391, 0x03a1, 32, 1),
    span(0x03a3, 0x03ab, 32, 1),
    span(0x03cf, 0x03cf, 8, 1),
    span(0x03d8, 0x03ee, 1, 2),
    span(0x03f4, 0x03f4, -60, 1),
    span(0x03f7, 0x03f7, 1, 1),
    span(0x03f9, 0x03f9, -7, 1),
    span(0x03fa, 0x03fa, 1, 1),
    span(0x03fd, 0x03ff, -130, 1),
    span(0x0400, 0x040f, 80, 1),
    span(0x0410, 0x042f, 32, 1),
    span(0x0460, 0x0480, 1, 2),
    span(0x048a, 0x04be, 1, 2),
    span(0x04c0, 0x04c0, 15, 1),
    span(0x04c1, 0x04cd, 1, 2),
    span(0x04d0, 0x052e, 1, 2),
    span(0x0531, 0x0556, 48, 1),
    span(0x10a0, 0x10c5, 7264, 1),
    span(0x10c7, 0x10c7, 7264, 1),
    span(0x10cd, 0x10cd, 7264, 1),
    span(0x13a0, 0x13ef, 38864, 1),
    span(0x13f0, 0x13f5, 8, 1),
    span(0x1c89, 0x1c89, 1, 1),
    span(0x1c90, 0x1cba, -3008, 1),
    span(0x1cbd, 0x1cbf, -3008, 1),
    span(0x1e00, 0x1e94, 1, 2),
    span(0x1e9e, 0x1e9e, -7615, 1),
    span(0x1ea0, 0x1efe, 1, 2),
    span(0x1f08, 0x1f0f, -8, 1),
    span(0x1f18, 0x1f1d, -8, 1),
    span(0x1f28, 0x1f2f, -8, 1),
    span(0x1f38, 0x1f3f, -8, 1),
    span(0x1f48, 0x1f4d, -8, 1),
    span(0x1f59, 0x1f5f, -8, 2),
    span(0x1f68, 0x1f6f, -8, 1),
    span(0x1f88, 0x1f8f, -8, 1),
    span(0x1f98, 0x1f9f, -8, 1),
    span(0x1fa8, 0x1faf, -8, 1),
    span(0x1fb8, 0x1fb9, -8, 1),
    span(0x1fba, 0x1fbb, -74, 1),
    span(0x1fbc, 0x1fbc, -9, 1),
    span(0x1fc8, 0x1fcb, -86, 1),
    span(0x1fcc, 0x1fcc, -9, 1),
    span(0x1fd8, 0x1fd9, -8, 1),
    span(0x1fda, 0x1fdb, -100, 1),
    span(0x1fe8, 0x1fe9, -8, 1),
    span(0x1fea, 0x1feb, -112, 1),
    span(0x1fec, 0x1fec, -7, 1),
    span(0x1ff8, 0x1ff9, -128, 1),
    span(0x1ffa, 0x1ffb, -126, 1),
    span(0x1ffc, 0x1ffc, -9, 1),
    span(0x2126, 0x2126, -7517, 1),
    span(0x212a, 0x212a, -8383, 1),
    span(0x212b, 0x212b, -8262, 1),
    span(0x2132, 0x2132, 28, 1),
    span(0x2160, 0x216f, 16, 1),
    span(0x2183, 0x2183, 1, 1),
    span(0x24b6, 0x24cf, 26, 1),
    span(0x2c00, 0x2c2f, 48, 1),
    span(0x2c60, 0x2c60, 1, 1),
    span(0x2c62, 0x2c62, -10743, 1),
    span(0x2c63, 0x2c63, -3814, 1),
    span(0x2c64, 0x2c64, -10727, 1),
    span(0x2c67, 0x2c6b, 1, 2),
    span(0x2c6d, 0x2c6d, -10780, 1),
    span(0x2c6e, 0x2c6e, -10749, 1),
    span(0x2c6f, 0x2c6f, -10783, 1),
    span(0x2c70, 0x2c70, -10782, 1),
    span(0x2c72, 0x2c72, 1, 1),
    span(0x2c75, 0x2c75, 1, 1),
    span(0x2c7e, 0x2c7f, -10815, 1),
    span(0x2c80, 0x2ce2, 1, 2),
    span(0x2ceb, 0x2ced, 1, 2),
    span(0x2cf2, 0x2cf2, 1, 1),
    span(0xa640, 0xa66c, 1, 2),
    span(0xa680, 0xa69a, 1, 2),
    span(0xa722, 0xa72e, 1, 2),
    span(0xa732, 0xa76e, 1, 2),
    span(0xa779, 0xa77b, 1, 2),
    span(0xa77d, 0xa77d, -35332, 1),
    span(0xa77e, 0xa786, 1, 2),
    span(0xa78b, 0xa78b, 1, 1),
    span(0xa78d, 0xa78d, -42280, 1),
    span(0xa790, 0xa792, 1, 2),
    span(0xa796, 0xa7a8, 1, 2),
    span(0xa7aa, 0xa7aa, -42308, 1),
    span(0xa7ab, 0xa7ab, -42319, 1),
    span(0xa7ac, 0xa7ac, -42315, 1),
    span(0xa7ad, 0xa7ad, -42305, 1),
    span(0xa7ae, 0xa7ae, -42308, 1),
    span(0xa7b0, 0xa7b0, -42258, 1),
    span(0xa7b1, 0xa7b1, -42282, 1),
    span(0xa7b2, 0xa7b2, -42261, 1),
    span(0xa7b3, 0xa7b3, 928, 1),
    span(0xa7b4, 0xa7c2, 1, 2),
    span(0xa7c4, 0xa7c4, -48, 1),
    span(0xa7c5, 0xa7c5, -42307, 1),
    span(0xa7c6, 0xa7c6, -35384, 1),
    span(0xa7c7, 0xa7c9, 1, 2),
    span(0xa7cb, 0xa7cb, -42343, 1),
    span(0xa7cc, 0xa7da, 1, 2),
    span(0xa7dc, 0xa7dc, -42561, 1),
    span(0xa7f5, 0xa7f5, 1, 1),
    span(0xff21, 0xff3a, 32, 1),
    span(0x10400, 0x10427, 40, 1),
    span(0x104b0, 0x104d3, 40, 1),
    span(0x10570, 0x1057a, 39, 1),
    span(0x1057c, 0x1058a, 39, 1),
    span(0x1058c, 0x10592, 39, 1),
    span(0x10594, 0x10595, 39, 1),
    span(0x10c80, 0x10cb2, 64, 1),
    span(0x10d50, 0x10d65, 32, 1),
    span(0x118a0, 0x118bf, 32, 1),
    span(0x16e40, 0x16e5f, 32, 1),
    span(0x16ea0, 0x16eb8, 27, 1),
    span(0x1e900, 0x1e921, 34, 1),
};

// Unicode Character Database 17.0.0
// © 2025 Unicode®, Inc.
// https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt
// https://www.unicode.org/Public/17.0.0/ucd/ReadMe.txt
// https://www.unicode.org/license.txt
//
// UNICODE LICENSE V3
//
// COPYRIGHT AND PERMISSION NOTICE
//
// Copyright © 1991-2026 Unicode, Inc.
//
// NOTICE TO USER: Carefully read the following legal agreement. BY
// DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
// SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
// TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
// DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of data files and any associated documentation (the "Data Files") or
// software and any associated documentation (the "Software") to deal in the
// Data Files or Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, and/or sell
// copies of the Data Files or Software, and to permit persons to whom the
// Data Files or Software are furnished to do so, provided that either (a)
// this copyright and permission notice appear with all copies of the Data
// Files or Software, or (b) this copyright and permission notice appear in
// associated Documentation.
//
// THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
// KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
// THIRD PARTY RIGHTS.
//
// IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
// BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
// OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
// WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
// ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
// FILES OR SOFTWARE.
//
// Except as contained in this notice, the name of a copyright holder shall
// not be used in advertising or otherwise to promote the sale, use or other
// dealings in these Data Files or Software without prior written
// authorization of the copyright holder.
//
// SPDX-License-Identifier: Unicode-3.0

test "collection substring matching uses simple lowercase in both operands" {
    const cases = [_]struct { title: []const u8, query: []const u8, expected: bool }{
        .{ .title = "雪のＰＩＡＮＯ曲", .query = "ｐｉａ", .expected = true },
        .{ .title = "１２ＡＢ", .query = "ab", .expected = false },
        .{ .title = "日本の音楽 LIVE", .query = "楽 liVe", .expected = true },
        .{ .title = "未知の朝", .query = "知の", .expected = true },
        .{ .title = "線", .query = "泉", .expected = false },
        .{ .title = "İSTANBUL", .query = "istan", .expected = true },
        .{ .title = "I", .query = "ı", .expected = false },
        .{ .title = "ΚΟΣΜΟΣ", .query = "οσμοσ", .expected = true },
        .{ .title = "Σ", .query = "ς", .expected = false },
        .{ .title = "ẞ", .query = "ß", .expected = true },
        .{ .title = "Straße", .query = "STRASSE", .expected = false },
        .{ .title = "é", .query = "e\u{301}", .expected = false },
        .{ .title = "\u{16ea0}", .query = "\u{16ebb}", .expected = true },
        .{ .title = "", .query = "", .expected = true },
        .{ .title = "", .query = "曲", .expected = false },
    };
    for (cases) |item| {
        try std.testing.expectEqual(item.expected, try containsFold(std.testing.allocator, item.title, item.query));
    }
}

test "invalid UTF-8 consumes one byte per replacement and preserves neighbours" {
    const a = std.testing.allocator;
    try std.testing.expect(try containsFold(a, "A\xc0\xafZ", "a��z"));
    try std.testing.expect(try containsFold(a, "\xed\xa0\x80R", "���r"));
    try std.testing.expect(try containsFold(a, "x\xe3\x81B", "X��b"));
    try std.testing.expect(try containsFold(a, "x�Y", "\xffy"));
    try std.testing.expect(!(try containsFold(a, "\xed\xa0\x80", "����")));
}

test "all simple lowercase mappings match the Unicode 17 data digest" {
    // SHA-256 over each non-identity (source, mapped) pair from UnicodeData.txt
    // in source order. Each field is encoded as an unsigned big-endian u32.
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    var count: usize = 0;
    for (0..0x110000) |source| {
        const cp: u21 = @intCast(source);
        const lower = simpleLower(cp);
        if (lower == cp) continue;
        var pair: [8]u8 = undefined;
        std.mem.writeInt(u32, pair[0..4], cp, .big);
        std.mem.writeInt(u32, pair[4..8], lower, .big);
        digest.update(&pair);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1488), count);
    const hex = std.fmt.bytesToHex(digest.finalResult(), .lower);
    try std.testing.expectEqualStrings("0cb5965c795fb59e89a286f89f35d4c1aa0f4f9961760da79fa3ae6a6fbb2164", &hex);
}
