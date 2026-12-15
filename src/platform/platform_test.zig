//! End-to-end platform tests. They run on Linux: the posix backend spawns
//! /bin/sh under a forkpty, drives it, and asserts echo + exit code.
//! (The windows backend is exercised compile-only via windows_smoke.zig.)

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");

test "posix backend: /bin/sh echo + exit code end-to-end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var child = try platform.Child.spawn(
        alloc,
        .bash,
        &.{"/bin/sh"},
        &.{},
        .{ .rows = 24, .cols = 80 },
    );
    defer child.close();

    _ = try child.write("echo ok_$((1+1))\nexit\n");

    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(alloc);

    var buf: [4096]u8 = undefined;
    while (true) {
        // Poll first so the test only reads when the shell actually has
        // output or exits (the master fd is blocking).
        var fds = [_]std.posix.pollfd{
            .{ .fd = child.master, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&fds, 5000) catch break;
        if (ready == 0) break; // 5s with no output and no exit: fail below
        const n = child.read(&buf) catch break; // EIO once the shell exits
        if (n == 0) break; // EOF
        try acc.appendSlice(alloc, buf[0..n]);
    }

    try std.testing.expect(std.mem.indexOf(u8, acc.items, "ok_2") != null);
    const code = try child.wait();
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "posix backend: SIGWINCH handler installs and fires" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const S = struct {
        var fired: bool = false;
        fn onWinch(sig: std.posix.SIG) callconv(.c) void {
            _ = sig;
            fired = true;
        }
    };
    platform.Terminal.installWinchHandler(&S.onWinch);
    try std.posix.raise(.WINCH);
    try std.testing.expect(S.fired);
}

test "posix backend: raw mode roundtrip errors off-tty" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Under `zig test` stdin is not a terminal; tcgetattr must say so.
    try std.testing.expectError(error.NotATerminal, platform.Terminal.enableRaw());
}
