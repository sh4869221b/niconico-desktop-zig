//! Win32 fixture control and pixel readback. Used only by smoke executables.
const std = @import("std");
const win = @import("winapi.zig");
const windows = @import("windows.zig");

extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "user32" fn FindWindowExW(win.H, win.H, win.Z, ?win.Z) callconv(.winapi) win.H;
extern "user32" fn GetWindowThreadProcessId(win.H, ?*u32) callconv(.winapi) u32;
extern "gdi32" fn GetDIBits(win.H, win.H, u32, u32, [*]u8, *win.Bitmap, u32) callconv(.winapi) i32;

pub fn window(class: win.Z) win.H {
    var after: win.H = null;
    while (FindWindowExW(null, after, class, null)) |candidate| {
        if (GetWindowThreadProcessId(candidate, null) == GetCurrentThreadId()) return candidate;
        after = candidate;
    }
    return null;
}

pub fn child(h: win.H, id: windows.Id) win.H {
    return win.GetDlgItem(h, @backingInt(id));
}

pub fn click(h: win.H, id: windows.Id) void {
    _ = win.PostMessageW(child(h, id), 0x0f5, 0, 0); // BM_CLICK
}

pub fn key(h: win.H, k: usize) void {
    _ = win.SetFocus(h);
    _ = win.PostMessageW(h, 0x100, k, 1);
    _ = win.PostMessageW(h, 0x101, k, 0);
}

pub const Counts = struct { video: usize = 0, red: usize = 0 };
pub fn painted(stage: win.H) !Counts {
    _ = win.UpdateWindow(stage);
    var rect: win.Rect = .{};
    if (win.GetClientRect(stage, &rect) == 0 or rect.right <= 0 or rect.bottom <= 0) return error.NoStage;
    const dc = win.GetDC(stage) orelse return error.NoDC;
    defer _ = win.ReleaseDC(stage, dc);
    const mem = win.CreateCompatibleDC(dc) orelse return error.NoBitmap;
    defer _ = win.DeleteDC(mem);
    const bmp = win.CreateCompatibleBitmap(dc, rect.right, rect.bottom) orelse return error.NoBitmap;
    defer _ = win.DeleteObject(bmp);
    const old = win.SelectObject(mem, bmp);
    const copied = win.BitBlt(mem, 0, 0, rect.right, rect.bottom, dc, 0, 0, 0x00cc0020);
    _ = win.SelectObject(mem, old);
    if (copied == 0) return error.NoBitmap;
    var format: win.Bitmap = .{ .width = rect.right, .height = -rect.bottom };
    const len = @as(usize, @intCast(rect.right)) * @as(usize, @intCast(rect.bottom)) * 4;
    const bytes = try std.heap.page_allocator.alloc(u8, len);
    defer std.heap.page_allocator.free(bytes);
    if (GetDIBits(mem, bmp, 0, @intCast(rect.bottom), bytes.ptr, &format, 0) != rect.bottom) return error.NoBitmap;
    var counts: Counts = .{};
    var p: usize = 0;
    while (p < len) : (p += 4) {
        if (bytes[p] > 245 and bytes[p + 1] < 12 and bytes[p + 2] < 12) counts.video += 1;
        if (bytes[p] < 40 and bytes[p + 1] < 40 and bytes[p + 2] > 200) counts.red += 1;
    }
    return counts;
}
