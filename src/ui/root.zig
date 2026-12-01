//! Windows desktop entry point. Link user32, gdi32, comctl32 and imm32.
//! See model.Host for the request and snapshot lifetime contract.
pub const model = @import("model.zig");
pub const danmaku = @import("danmaku.zig");
pub const pixels = @import("pixels.zig");
pub const output = @import("output.zig");
pub const wasapi = @import("wasapi.zig");
pub const run = @import("windows.zig").run;

test {
    _ = model;
    _ = danmaku;
}
