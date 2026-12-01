const builtin = @import("builtin");

test "browser history and ordering survive callbacks and asynchronous page loads" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("nav_restore_test.zig").run();
}

test "inputs received during poll target the returned player snapshot" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("poll_input_test.zig").run();
}
