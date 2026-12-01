const builtin = @import("builtin");

test "native lists restore browser history and show blocked authors across callbacks" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("nav_restore_test.zig").run();
}

test "inputs received during poll target the returned player snapshot" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("poll_input_test.zig").run();
}

test "scrolling the comment scrollbar keeps the manual position as playback advances" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("scrollbar_follow_test.zig").run();
}

test "independent playback messages accumulate until the next player poll" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("posted_input_test.zig").run();
}

test "manual comment selection and scroll survive player metadata updates" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("normal_comment_list_test.zig").run();
}
