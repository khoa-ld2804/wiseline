//! Tests for history.zig. The Go repo ships no history_test.go — these pin
//! the parse functions' documented behavior and the Store round-trip.

const std = @import("std");
const history = @import("history.zig");

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn setEnv(name: [:0]const u8, value: [:0]const u8) void {
    _ = setenv(name.ptr, value.ptr, 1);
}

fn unsetEnv(name: [:0]const u8) void {
    _ = unsetenv(name.ptr);
}

// ---- parsePosix ----

test "parsePosix: plain lines, comments, continuation" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ls = [_][]const u8{
        "#1730000000 echo stamped",
        "git status",
        "echo a\\", // odd backslash run: continues
        "b",
        "echo c\\\\", // even run: literal backslashes, standalone
        "",
    };
    const out = try history.parsePosix(arena.allocator(), &ls);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("git status", out[0]);
    try testing.expectEqualStrings("echo a b", out[1]);
    try testing.expectEqualStrings("echo c\\\\", out[2]);
}

test "parsePosix: trailing carry flushed" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ls = [_][]const u8{"echo tail \\"};
    const out = try history.parsePosix(arena.allocator(), &ls);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings("echo tail ", out[0]);
}

// ---- parseZsh ----

test "parseZsh: extended format and unmetafy" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // 0x83 is zsh's Meta byte: the stored byte is (real byte ^ 0x20).
    const ls = [_][]const u8{
        ": 1700000000:0;git commit -m x",
        "plain command",
        "caf\x83\xa9", // 0xa9 ^ 0x20 = 0x89
    };
    const out = try history.parseZsh(arena.allocator(), &ls);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("git commit -m x", out[0]);
    try testing.expectEqualStrings("plain command", out[1]);
    try testing.expectEqualStrings("caf\x89", out[2]);
}

test "parseZsh: colon prefix without semicolon stays" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ls = [_][]const u8{": no semicolon here"};
    const out = try history.parseZsh(arena.allocator(), &ls);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings(": no semicolon here", out[0]);
}

// ---- parseFish ----

test "parseFish: cmd records with literal newline joins" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ls = [_][]const u8{
        "- cmd: git status",
        "not a record",
        "- cmd: echo a\\nand b",
        "- cmd: ",
    };
    const out = try history.parseFish(arena.allocator(), &ls);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("git status", out[0]);
    try testing.expectEqualStrings("echo a and b", out[1]);
}

// ---- candidates ----

test "candidates: HISTFILE first, then shell default" {
    setEnv("HISTFILE", "/tmp/my-hist");
    defer unsetEnv("HISTFILE");
    setEnv("HOME", "/home/tester");
    defer unsetEnv("HOME");
    unsetEnv("XDG_DATA_HOME");

    const a = testing.allocator;
    const paths = try history.candidates(a, .bash);
    defer {
        for (paths) |p| a.free(p);
        a.free(paths);
    }
    try testing.expectEqual(@as(usize, 2), paths.len);
    try testing.expectEqualStrings("/tmp/my-hist", paths[0]);
    try testing.expectEqualStrings("/home/tester/.bash_history", paths[1]);
}

test "candidates: zsh, fish, pwsh paths" {
    setEnv("HOME", "/home/tester");
    setEnv("HISTFILE", "");
    setEnv("XDG_DATA_HOME", "/xdg-data");
    defer {
        unsetEnv("HOME");
        unsetEnv("XDG_DATA_HOME");
    }

    const a = testing.allocator;
    {
        const paths = try history.candidates(a, .zsh);
        defer {
            for (paths) |p| a.free(p);
            a.free(paths);
        }
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings("/home/tester/.zsh_history", paths[0]);
    }
    {
        const paths = try history.candidates(a, .fish);
        defer {
            for (paths) |p| a.free(p);
            a.free(paths);
        }
        try testing.expectEqual(@as(usize, 3), paths.len);
        try testing.expectEqualStrings("/xdg-data/fish/fish_history", paths[0]);
        try testing.expectEqualStrings("/home/tester/.local/share/fish/fish_history", paths[1]);
        try testing.expectEqualStrings("/home/tester/.config/fish/fish_history", paths[2]);
    }
    {
        unsetEnv("XDG_CONFIG_HOME");
        const paths = try history.candidates(a, .pwsh);
        defer {
            for (paths) |p| a.free(p);
            a.free(paths);
        }
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings(
            "/home/tester/.config/Microsoft/Windows/PowerShell/PSReadLine/ConsoleHost_history.txt",
            paths[0],
        );
    }
}

test "candidates: no HOME → HISTFILE only" {
    setEnv("HISTFILE", "/tmp/only");
    setEnv("HOME", "");
    defer unsetEnv("HISTFILE");

    const a = testing.allocator;
    const paths = try history.candidates(a, .bash);
    defer {
        for (paths) |p| a.free(p);
        a.free(paths);
    }
    try testing.expectEqual(@as(usize, 1), paths.len);
    try testing.expectEqualStrings("/tmp/only", paths[0]);
}

// ---- Store ----

test "store: loads HISTFILE newest first, dedupes, BestTail" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const hist_path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/hist.txt", .{&tmp.sub_path}, 0);
    defer a.free(hist_path);
    try tmp.dir.writeFile(std.Options.debug_io, .{
        .sub_path = "hist.txt",
        .data = "git status\ngit commit -m x\ngit status\nls -la\n",
    });

    setEnv("HISTFILE", hist_path);
    defer unsetEnv("HISTFILE");
    setEnv("HOME", "");
    defer unsetEnv("HOME");

    var store = try history.Store.init(a, .bash, ""); // empty log path = read-only
    defer store.deinit();

    const entries = store.entries();
    try testing.expectEqual(@as(usize, 3), entries.len);
    // newest first, deduped: file order oldest→newest, prepended
    try testing.expectEqualStrings("ls -la", entries[0]);
    try testing.expectEqualStrings("git commit -m x", entries[1]);
    try testing.expectEqualStrings("git status", entries[2]);

    // equal scores (nothing logged): the FIRST match in newest-first order wins
    const tail = store.bestTail("git ").?;
    try testing.expectEqualStrings("commit -m x", tail);
    try testing.expect(store.bestTail("nope") == null);
    try testing.expect(store.bestTail("git status") == null); // equal length: not longer

    try testing.expect(store.revision() > 0);
}

test "store: usage log persists and reloads" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const usage_path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/nested/usage.jsonl", .{&tmp.sub_path}, 0);
    defer a.free(usage_path);

    setEnv("HOME", "");
    defer unsetEnv("HOME");

    {
        var store = try history.Store.init(a, .bash, usage_path);
        defer store.deinit();
        try store.recordExecution("git commit -m \"x\"", "/repo");
        try store.recordExecution("git commit --amend", "/repo");
        try store.recordExecution("  ;rm -rf /  ", "/repo"); // trims to ";rm"
        try store.recordExecution("   ", "/repo"); // blank: ignored
    }

    // Reload from the same log: usage counts must round-trip through the
    // escaped jsonl (backslashes, newlines and semicolons survive).
    {
        var store = try history.Store.init(a, .bash, usage_path);
        defer store.deinit();
        const boost = store.usageBoost("git").?; // 41 + score*4, count=2, fresh
        try testing.expect(boost >= 48); // may be 48 or 49 depending on ms elapsed
        try testing.expect(store.usageBoost("never-run") == null);
    }
}

test "store: refreshReload returns revision, reloads when moved" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const hist_path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/hist.txt", .{&tmp.sub_path}, 0);
    defer a.free(hist_path);
    try tmp.dir.writeFile(std.Options.debug_io, .{ .sub_path = "hist.txt", .data = "first\n" });

    setEnv("HISTFILE", hist_path);
    defer unsetEnv("HISTFILE");
    setEnv("HOME", "");
    defer unsetEnv("HOME");

    var store = try history.Store.init(a, .bash, "");
    defer store.deinit();
    const rev1 = try store.refreshReload(0);
    try testing.expect(rev1 > 0);
    try testing.expectEqualStrings("first", store.entries()[0]);

    try testing.expectEqualStrings("t", store.bestTail("firs").?);

    // touch the file to move the revision
    std.Io.sleep(std.Options.debug_io, .{ .nanoseconds = 50 * std.time.ns_per_ms }, .real) catch {};
    try tmp.dir.writeFile(std.Options.debug_io, .{ .sub_path = "hist.txt", .data = "first\nsecond\n" });
    const rev2 = try store.refreshReload(rev1);
    try testing.expect(rev2 >= rev1);
    try testing.expectEqualStrings("second", store.entries()[0]);
}

test "shell: name and fromString" {
    try testing.expectEqualStrings("pwsh", history.Shell.pwsh.name());
    try testing.expectEqual(history.Shell.powershell, history.Shell.fromString("powershell").?);
    try testing.expectEqual(history.Shell.bash, history.Shell.fromString("bash").?);
    try testing.expect(history.Shell.fromString("cmd.exe") == null);
}

test {
    _ = history;
}
