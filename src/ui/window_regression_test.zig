const builtin = @import("builtin");

test "native lists restore browser history and show blocked authors across callbacks" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("nav_restore_test.zig").run();
}

test "inputs received during poll target the returned player snapshot" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("poll_input_test.zig").run();
}
