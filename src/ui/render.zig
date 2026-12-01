//! The stage accepts decoded pixels only. GDI presents those pixels and
//! rasterizes Japanese text, while Zig owns timing, clipping and placement.
const std = @import("std");
const win = @import("winapi.zig");
const model = @import("model.zig");
const dm = @import("danmaku.zig");
const alloc = std.heap.page_allocator;
const copy = 0x00cc0020;
extern "gdi32" fn RectVisible(win.H, *const win.Rect) callconv(.winapi) i32;

pub fn frame(dc: win.H, dest: model.Rect, image: model.Frame) bool {
    if (!image.valid() or dest.w <= 0 or dest.h <= 0) return false;
    // BI_RGB reads whole aligned scanlines. Declare the padded width and
    // select only the visible source rectangle, so padding is never displayed.
    const info: win.Bitmap = .{ .width = @intCast(image.stride / 4), .height = -@as(i32, @intCast(image.height)) };
    return win.StretchDIBits(dc, dest.x, dest.y, dest.w, dest.h, 0, 0, @intCast(image.width), @intCast(image.height), image.pixels.ptr, &info, 0, copy) > 0;
}

pub const Stage = struct {
    dc: win.H = null,
    bitmap: win.H = null,
    old_bitmap: win.H = null,
    size: dm.Extent = .{ .w = 0, .h = 0 },
    layout: ?dm.Layout = null,
    layout_size: dm.Extent = .{ .w = 0, .h = 0 },
    fonts: [3]win.H = @splat(null),

    pub fn invalidate(s: *Stage) void {
        if (s.layout) |*layout| layout.deinit(alloc);
        s.layout = null;
        for (&s.fonts) |*font| {
            if (font.*) |f| _ = win.DeleteObject(f);
            font.* = null;
        }
    }

    fn releaseBuffer(s: *Stage) void {
        if (s.dc != null) {
            _ = win.SelectObject(s.dc, s.old_bitmap);
            _ = win.DeleteObject(s.bitmap);
            _ = win.DeleteDC(s.dc);
        }
        s.bitmap = null;
        s.dc = null;
    }

    pub fn deinit(s: *Stage) void {
        s.invalidate();
        s.releaseBuffer();
    }

    fn buffer(s: *Stage, output: win.H, size: dm.Extent) win.H {
        if (s.dc != null and std.meta.eql(s.size, size)) return s.dc;
        s.releaseBuffer();
        const dc = win.CreateCompatibleDC(output) orelse return output;
        const bitmap = win.CreateCompatibleBitmap(output, size.w, size.h) orelse {
            _ = win.DeleteDC(dc);
            return output;
        };
        const old = win.SelectObject(dc, bitmap) orelse {
            _ = win.DeleteObject(bitmap);
            _ = win.DeleteDC(dc);
            return output;
        };
        s.dc = dc;
        s.bitmap = bitmap;
        s.old_bitmap = old;
        s.size = size;
        return dc;
    }

    const Measure = struct {
        stage: *Stage,
        dc: win.H,

        fn extent(m: Measure, units: []const u16, size: dm.Font) dm.Extent {
            const orig = win.SelectObject(m.dc, m.stage.fonts[@backingInt(size)]);
            defer _ = win.SelectObject(m.dc, orig);
            var rect: win.Rect = .{};
            win.text(m.dc, units, &rect, 0x400); // DT_CALCRECT
            return .{ .w = rect.right, .h = rect.bottom };
        }
    };

    fn drawComments(s: *Stage, dc: win.H, area: model.Rect, track: dm.Track, at: u64) void {
        if (track.rows.len == 0 or area.w <= 0 or area.h <= 0) return;
        const size: dm.Extent = .{ .w = area.w, .h = area.h };
        if (s.layout == null or !std.meta.eql(size, s.layout_size)) {
            s.invalidate();
            for ([_]dm.Font{ .small, .medium, .big }) |f| {
                s.fonts[@backingInt(f)] = win.font(dm.fontPixels(f, size.h), 700);
            }
            s.layout = dm.Layout.init(alloc, track, size, Measure{ .stage = s, .dc = dc }, Measure.extent) catch return;
            s.layout_size = size;
        }
        const save = win.SaveDC(dc);
        defer _ = win.RestoreDC(dc, save);
        _ = win.IntersectClipRect(dc, area.x, area.y, area.x + area.w, area.y + area.h);
        _ = win.SetBkMode(dc, 1);
        const stroke: i32 = @max(1, @divTrunc(area.h, 240));
        var it = s.layout.?.active(at);
        while (it.next()) |cue| {
            const row = track.rows[cue.row];
            _ = win.SelectObject(dc, s.fonts[@backingInt(row.style.font)]);
            const x = area.x + cue.x(it.at, area.w);
            const y = area.y + cue.y;
            const offsets = [_][2]i32{ .{ -stroke, 0 }, .{ 0, -stroke }, .{ stroke, 0 }, .{ 0, stroke }, .{ 0, 0 } };
            const outline: u24 = if (row.style.rgb == 0) 0xffffff else 0x101010;
            for (offsets, 0..) |offset, i| {
                var rect: win.Rect = .{ .left = x + offset[0], .top = y + offset[1] };
                rect.right = rect.left +| cue.size.w +| 2;
                rect.bottom = rect.top +| cue.size.h +| 2;
                _ = win.SetTextColor(dc, win.color(if (i == offsets.len - 1) row.style.rgb else outline));
                win.text(dc, row.text, &rect, 0x100); // DT_NOCLIP within the stage clip
            }
        }
    }

    pub fn paint(s: *Stage, hwnd: win.H, player: model.Player, track: ?dm.Track, visible: bool) bool {
        var info: win.Paint = undefined;
        const out = win.BeginPaint(hwnd, &info);
        defer _ = win.EndPaint(hwnd, &info);
        var box: win.Rect = .{};
        _ = win.GetClientRect(hwnd, &box);
        if (out == null or box.right <= 0 or box.bottom <= 0) return false;
        const view: model.Rect = .{ .w = box.right, .h = box.bottom };
        const dc = s.buffer(out, .{ .w = view.w, .h = view.h });
        _ = win.FillRect(dc, &box, win.GetStockObject(4)); // BLACK_BRUSH
        var presented = false;
        if (player.frame) |image| {
            if (image.valid()) {
                const picture = view.fit(image.width, image.height);
                // The scratch bitmap is not clipped to the window's update
                // region. A repaint confined to a letterbox shows no picture.
                const bounds: win.Rect = .{ .left = picture.x, .top = picture.y, .right = picture.x + picture.w, .bottom = picture.y + picture.h };
                presented = frame(dc, picture, image) and RectVisible(out, &bounds) != 0;
                if (visible) if (track) |t| s.drawComments(dc, view.overlay(picture), t, player.position_ms);
            }
        } else {
            const status = if (player.status.len != 0) player.status else switch (player.state) {
                .loading => "映像を準備しています…",
                .failed => "再生できませんでした。",
                else => "映像を待っています。",
            };
            if (std.unicode.utf8ToUtf16LeAlloc(alloc, status)) |units| {
                defer alloc.free(units);
                const old = win.SelectObject(dc, win.GetStockObject(17));
                defer _ = win.SelectObject(dc, old);
                _ = win.SetBkMode(dc, 1);
                _ = win.SetTextColor(dc, 0xffffff);
                win.text(dc, units, &box, 0x25); // SINGLELINE | CENTER | VCENTER
            } else |_| {}
        }
        if (dc != out and win.BitBlt(out, 0, 0, view.w, view.h, dc, 0, 0, copy) == 0) return false;
        return presented and info.rect.right > info.rect.left and info.rect.bottom > info.rect.top;
    }
};
