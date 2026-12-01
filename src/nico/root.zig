//! Niconico APIs for the desktop UI and native media decoder.
//! All operation results borrow their caller-provided arena. Keep credentials
//! and upstream signed media URLs inside the live playback session.
pub const Client = @import("client.zig").Client;
pub const catalog = @import("catalog.zig");
pub const details = @import("details.zig");
pub const playback = @import("playback.zig");
pub const hls = @import("hls.zig");
pub const session = @import("session.zig");
pub const encoded = @import("encoded.zig");
pub const decoder_input = @import("decoder_input.zig");
pub const http = @import("http.zig");

test {
    _ = catalog;
    _ = details;
    _ = playback;
    _ = hls;
    _ = session;
    _ = http;
    _ = @import("client.zig");
    _ = @import("integration_test.zig");
    _ = @import("decoder_input_test.zig");
    _ = @import("guest_smoke_cli.zig");
    _ = @import("guest_smoke_test.zig");
}
