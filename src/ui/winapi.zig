//! Win32 declarations used by the desktop view. All handles are borrowed
//! unless returned by a Create* operation documented to transfer ownership.
const std = @import("std");

pub const H = ?*anyopaque;
pub const Z = [*:0]const u16;
pub const w = std.unicode.utf8ToUtf16LeStringLiteral;
pub const Proc = *const fn (H, u32, usize, isize) callconv(.winapi) isize;

pub const Point = extern struct { x: i32 = 0, y: i32 = 0 };
pub const Rect = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
pub const Class = extern struct {
    style: u32 = 0,
    proc: Proc,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: H,
    icon: H = null,
    cursor: H = null,
    background: H = null,
    menu: ?Z = null,
    name: Z,
};
pub const Msg = extern struct { hwnd: H, message: u32, wp: usize, lp: isize, time: u32, pt: Point, private: u32 };
pub const Paint = extern struct { dc: H, erase: i32, rect: Rect, restore: i32, inc: i32, reserved: [32]u8 };
pub const Monitor = extern struct { size: u32 = @sizeOf(Monitor), area: Rect = .{}, work: Rect = .{}, flags: u32 = 0 };
pub const MinMax = extern struct { reserved: Point, max: Point, max_position: Point, min_track: Point, max_track: Point };
pub const DrawItem = extern struct {
    control_type: u32,
    id: u32,
    item: u32,
    action: u32,
    state: u32,
    hwnd: H,
    dc: H,
    rect: Rect,
    data: usize,
};
pub const Bitmap = extern struct {
    size: u32 = @sizeOf(Bitmap),
    width: i32,
    height: i32,
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0,
    image_size: u32 = 0,
    x_ppm: i32 = 0,
    y_ppm: i32 = 0,
    clr_used: u32 = 0,
    clr_important: u32 = 0,
};
pub const Controls = extern struct { size: u32 = @sizeOf(Controls), flags: u32 = 4 };

pub extern "kernel32" fn GetModuleHandleW(?Z) callconv(.winapi) H;
pub extern "user32" fn RegisterClassW(*const Class) callconv(.winapi) u16;
pub extern "user32" fn UnregisterClassW(Z, H) callconv(.winapi) i32;
pub extern "user32" fn LoadCursorW(H, usize) callconv(.winapi) H;
pub extern "user32" fn CreateWindowExW(u32, Z, ?Z, u32, i32, i32, i32, i32, H, H, H, H) callconv(.winapi) H;
pub extern "user32" fn DefWindowProcW(H, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn DestroyWindow(H) callconv(.winapi) i32;
pub extern "user32" fn ShowWindow(H, i32) callconv(.winapi) i32;
pub extern "user32" fn UpdateWindow(H) callconv(.winapi) i32;
pub extern "user32" fn MoveWindow(H, i32, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "user32" fn GetClientRect(H, *Rect) callconv(.winapi) i32;
pub extern "user32" fn GetWindowRect(H, *Rect) callconv(.winapi) i32;
pub extern "user32" fn GetWindowLongPtrW(H, i32) callconv(.winapi) isize;
pub extern "user32" fn SetWindowLongPtrW(H, i32, isize) callconv(.winapi) isize;
pub extern "user32" fn MonitorFromWindow(H, u32) callconv(.winapi) H;
pub extern "user32" fn GetMonitorInfoW(H, *Monitor) callconv(.winapi) i32;
pub extern "user32" fn SetWindowPos(H, H, i32, i32, i32, i32, u32) callconv(.winapi) i32;
pub extern "user32" fn SetFocus(H) callconv(.winapi) H;
pub extern "user32" fn GetFocus() callconv(.winapi) H;
pub extern "user32" fn SetForegroundWindow(H) callconv(.winapi) i32;
pub extern "user32" fn IsIconic(H) callconv(.winapi) i32;
pub extern "user32" fn EnableWindow(H, i32) callconv(.winapi) i32;
pub extern "user32" fn IsWindowVisible(H) callconv(.winapi) i32;
pub extern "user32" fn IsWindowEnabled(H) callconv(.winapi) i32;
pub extern "user32" fn SetWindowTextW(H, Z) callconv(.winapi) i32;
pub extern "user32" fn GetWindowTextW(H, [*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn GetWindowTextLengthW(H) callconv(.winapi) i32;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub extern "user32" fn GetDlgCtrlID(H) callconv(.winapi) i32;
pub extern "user32" fn GetDlgItem(H, i32) callconv(.winapi) H;
pub extern "user32" fn IsChild(H, H) callconv(.winapi) i32;
pub extern "user32" fn IsDialogMessageW(H, *Msg) callconv(.winapi) i32;
pub extern "user32" fn GetMessageW(*Msg, H, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn TranslateMessage(*const Msg) callconv(.winapi) i32;
pub extern "user32" fn DispatchMessageW(*const Msg) callconv(.winapi) isize;
pub extern "user32" fn SendMessageW(H, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn PostMessageW(H, u32, usize, isize) callconv(.winapi) i32;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn SetTimer(H, usize, u32, H) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(H, usize) callconv(.winapi) i32;
pub extern "user32" fn BeginPaint(H, *Paint) callconv(.winapi) H;
pub extern "user32" fn EndPaint(H, *const Paint) callconv(.winapi) i32;
pub extern "user32" fn InvalidateRect(H, ?*const Rect, i32) callconv(.winapi) i32;
pub extern "user32" fn GetDC(H) callconv(.winapi) H;
pub extern "user32" fn ReleaseDC(H, H) callconv(.winapi) i32;
pub extern "user32" fn FillRect(H, *const Rect, H) callconv(.winapi) i32;
pub extern "user32" fn DrawTextW(H, [*]const u16, i32, *Rect, u32) callconv(.winapi) i32;
pub extern "user32" fn DrawFocusRect(H, *const Rect) callconv(.winapi) i32;
pub extern "user32" fn GetSysColor(i32) callconv(.winapi) u32;
pub extern "user32" fn GetSysColorBrush(i32) callconv(.winapi) H;
extern "kernel32" fn GetProcAddress(H, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "user32" fn SetProcessDPIAware() callconv(.winapi) i32;
extern "gdi32" fn GetDeviceCaps(H, i32) callconv(.winapi) i32;

pub fn enableDpi() void {
    if (GetProcAddress(GetModuleHandleW(w("user32.dll")), "SetProcessDpiAwarenessContext")) |symbol| {
        const set: *const fn (isize) callconv(.winapi) i32 = @ptrCast(symbol);
        if (set(-4) != 0) return;
    }
    _ = SetProcessDPIAware();
}

pub fn dpiForWindow(hwnd: H) u32 {
    if (GetProcAddress(GetModuleHandleW(w("user32.dll")), "GetDpiForWindow")) |symbol| {
        const get: *const fn (H) callconv(.winapi) u32 = @ptrCast(symbol);
        const dpi = get(hwnd);
        if (dpi != 0) return dpi;
    }
    const dc = GetDC(hwnd) orelse return 96;
    defer _ = ReleaseDC(hwnd, dc);
    const dpi = GetDeviceCaps(dc, 88);
    return if (dpi <= 0) 96 else @intCast(dpi);
}
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) H;
pub extern "user32" fn DestroyMenu(H) callconv(.winapi) i32;
pub extern "user32" fn AppendMenuW(H, u32, usize, Z) callconv(.winapi) i32;
pub extern "user32" fn TrackPopupMenu(H, u32, i32, i32, i32, H, ?*const Rect) callconv(.winapi) u32;
pub extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
pub extern "user32" fn ScreenToClient(H, *Point) callconv(.winapi) i32;
pub extern "comctl32" fn InitCommonControlsEx(*const Controls) callconv(.winapi) i32;
pub extern "imm32" fn ImmGetContext(H) callconv(.winapi) H;
pub extern "imm32" fn ImmGetCompositionStringW(H, u32, ?*anyopaque, u32) callconv(.winapi) i32;
pub extern "imm32" fn ImmReleaseContext(H, H) callconv(.winapi) i32;
pub extern "gdi32" fn GetStockObject(i32) callconv(.winapi) H;
pub extern "gdi32" fn SelectObject(H, H) callconv(.winapi) H;
pub extern "gdi32" fn DeleteObject(H) callconv(.winapi) i32;
pub extern "gdi32" fn CreateFontW(i32, i32, i32, i32, i32, u32, u32, u32, u32, u32, u32, u32, u32, Z) callconv(.winapi) H;
pub extern "gdi32" fn SetBkMode(H, i32) callconv(.winapi) i32;
pub extern "gdi32" fn SetTextColor(H, u32) callconv(.winapi) u32;
pub extern "gdi32" fn SaveDC(H) callconv(.winapi) i32;
pub extern "gdi32" fn RestoreDC(H, i32) callconv(.winapi) i32;
pub extern "gdi32" fn IntersectClipRect(H, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn CreateCompatibleDC(H) callconv(.winapi) H;
pub extern "gdi32" fn DeleteDC(H) callconv(.winapi) i32;
pub extern "gdi32" fn CreateCompatibleBitmap(H, i32, i32) callconv(.winapi) H;
pub extern "gdi32" fn BitBlt(H, i32, i32, i32, i32, H, i32, i32, u32) callconv(.winapi) i32;
pub extern "gdi32" fn StretchDIBits(H, i32, i32, i32, i32, i32, i32, i32, i32, [*]const u8, *const Bitmap, u32, u32) callconv(.winapi) i32;

pub fn px(dips: i32, dpi: u32) i32 {
    return @intCast(@divTrunc(@as(i64, dips) * dpi + 48, 96));
}
pub extern "gdi32" fn GetGlyphIndicesW(H, [*]const u16, i32, [*]u16, u32) callconv(.winapi) u32;

pub fn font(height: i32, weight: i32) H {
    const dc = GetDC(null);
    defer _ = ReleaseDC(null, dc);
    for ([_]Z{ w("Yu Gothic UI"), w("Meiryo UI"), w("Noto Sans CJK JP"), w("Noto Sans JP"), w("MS UI Gothic") }) |face| {
        const candidate = CreateFontW(-height, 0, 0, 0, weight, 0, 0, 0, 128, 0, 0, 5, 0, face) orelse continue;
        const previous = SelectObject(dc, candidate);
        var glyphs: [2]u16 = undefined;
        const found = GetGlyphIndicesW(dc, w("あ漢"), 2, &glyphs, 1);
        _ = SelectObject(dc, previous);
        if (found == 2 and glyphs[0] != 0xffff and glyphs[1] != 0xffff) return candidate;
        _ = DeleteObject(candidate);
    }
    return CreateFontW(-height, 0, 0, 0, weight, 0, 0, 0, 1, 0, 0, 5, 0, w("Segoe UI"));
}
pub fn pointer(p: anytype) isize {
    return @bitCast(@intFromPtr(p));
}
pub fn color(rgb: u24) u32 {
    return @as(u32, rgb & 0xff00) | (@as(u32, rgb) >> 16) | (@as(u32, rgb & 0xff) << 16);
}
pub fn text(dc: H, units: []const u16, rect: *Rect, flags: u32) void {
    if (units.len == 0) return;
    _ = DrawTextW(dc, units.ptr, @intCast(@min(units.len, std.math.maxInt(i32))), rect, flags | 0x800);
}
pub extern "user32" fn MessageBoxW(H, Z, Z, u32) callconv(.winapi) i32;
