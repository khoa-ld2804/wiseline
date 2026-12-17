//! Port of internal/term/{tracker_test.go,replay_test.go}. The tracker tests
//! run always; the replay test needs WIS_DUMP_REPLAY set to a hex dump file.

const std = @import("std");
const ansi = @import("ansi.zig");
const vt = @import("vt.zig");
const tracker_mod = @import("tracker.zig");
const Tracker = tracker_mod.Tracker;

const testing = std.testing;

// A simulated bash session: prompt paint wrapped in PS/PE markers, then the
// shell echoing what the user typed: every chunk after the first follows a
// forwarded key. Caller owns the returned tracker.
fn feedSession(chunks: []const []const u8) !*Tracker {
    const alloc = testing.allocator;
    const tr = try Tracker.create(alloc, 24, 80);
    errdefer tr.destroy();
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();
    for (chunks, 0..) |c, i| {
        if (i > 0) tr.noteKey();
        const res = try sc.scanOrdered(c);
        try tr.feedOrdered(res.bytes, res.events);
    }
    return tr;
}

test "prompt anchor and command" {
    const tr = try feedSession(&.{
        "\x1b]6973;PS\x07user@host:~$ \x1b]6973;PE\x07",
        "git ch",
    });
    defer tr.destroy();
    const st = tr.state();
    try testing.expectEqualStrings("git ch", st.command);
    try testing.expectEqual(@as(usize, 6), st.cursor_offset);
    try testing.expectEqual(@as(i64, 13), st.prompt_end_col);
    try testing.expect(tr.cursorAtCommandEnd());
    try testing.expectEqualStrings("git ch", tr.commandBeforeCursor());
}

test "cwd marker" {
    const tr = try feedSession(&.{
        "\x1b]6973;CWD;/home/khoale/caf\xc3\xa9\x07",
    });
    defer tr.destroy();
    try testing.expectEqualStrings("/home/khoale/café", tr.cwdValue());
}

test "line edit rewrite" {
    // readline backspace redraw: \r, move right past the prompt, shorter
    // text, then erase-to-end.
    const tr = try feedSession(&.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "git checkut",
        "\r\x1b[2Cgit check\x1b[K",
    });
    defer tr.destroy();
    const st = tr.state();
    try testing.expectEqualStrings("git check", st.command);
}

test "cursor mid line" {
    // readline home (cursor to prompt end) then right one char.
    const tr = try feedSession(&.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "git ch",
        "\r\x1b[3C", // home then right one
    });
    defer tr.destroy();
    const st = tr.state();
    try testing.expectEqualStrings("git ch", st.command);
    try testing.expectEqual(@as(usize, 1), st.cursor_offset);
    try testing.expect(!tr.cursorAtCommandEnd());
    try testing.expectEqualStrings("g", tr.commandBeforeCursor());
}

test "prompt scroll reanchor" {
    // 5-row screen: fill it, prompt lands on the last row, then type past
    // the width so the line wraps and scrolls.
    const alloc = testing.allocator;
    const tr = try Tracker.create(alloc, 5, 10);
    defer tr.destroy();
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();
    const feeds = [_][]const u8{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "abcdefgh", // fills the row: prompt(2)+8=10 cols, no wrap yet
        "ijkl", // wraps to next row -> scrolls
    };
    for (feeds, 0..) |f, i| {
        if (i > 0) tr.noteKey();
        const res = try sc.scanOrdered(f);
        try tr.feedOrdered(res.bytes, res.events);
    }
    const st = tr.state();
    try testing.expectEqualStrings("abcdefghijkl", st.command);
    try testing.expectEqual(@as(usize, 12), st.cursor_offset);
}

test "alt screen suppresses anchor" {
    const tr = try feedSession(&.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "vim ",
        "\x1b[?1049h",
    });
    defer tr.destroy();
    try testing.expect(tr.terminalAppActive());
    try testing.expect(!tr.hasPromptAnchor());
}

test "fallback anchor" {
    // markerless shell: the session anchors at the cursor BEFORE the first
    // keystroke is forwarded (the cursor sits right after the prompt).
    const tr = try feedSession(&.{"$ "});
    defer tr.destroy();
    try testing.expect(tr.wantsFallbackAnchor());
    tr.setFallbackAnchor();
    try tr.process("ls", null);
    try tr.refreshCommand();
    const st = tr.state();
    try testing.expectEqualStrings("ls", st.command);
}

// ConPTY delivers PE before the rest of the prompt paint once the screen
// has scrolled (bytes captured from Windows 10.0.26300 + Git Bash): the
// anchor must follow the paint until the first key, not stay on the
// user@host row.
test "conpty late prompt paint" {
    const alloc = testing.allocator;
    const tr = try Tracker.create(alloc, 5, 40);
    defer tr.destroy();
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();
    const feeds = [_][]const u8{
        "1\r\n2\r\n3\r\n4\r\n40",
        "\x1b[?2004h\x1b]6973;PS\x07\r\n\n82427@host UCRT64 ~\r\x1b]6973;PE\x07",
        "\n$\x1b[1C",
    };
    for (feeds) |f| {
        const res = try sc.scanOrdered(f);
        try tr.feedOrdered(res.bytes, res.events);
    }
    try testing.expectEqual(@as(i64, 4), tr.state().prompt_end_row);
    try testing.expectEqual(@as(i64, 2), tr.state().prompt_end_col);
    tr.noteKey();
    const res = try sc.scanOrdered("git --vers");
    try tr.feedOrdered(res.bytes, res.events);
    try testing.expectEqualStrings("git --vers", tr.state().command);
}

// Typeahead: keys forwarded before the prompt; their echo after PE is
// command text, so the anchor stays at PE.
test "typeahead keeps anchor" {
    const alloc = testing.allocator;
    const tr = try Tracker.create(alloc, 24, 80);
    defer tr.destroy();
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();
    tr.noteKey(); // typed while the previous command still ran
    for ([_][]const u8{ "\x1b]6973;PS\x07$ \x1b]6973;PE\x07", "ls" }) |f| {
        const res = try sc.scanOrdered(f);
        try tr.feedOrdered(res.bytes, res.events);
    }
    try testing.expectEqualStrings("ls", tr.state().command);
}

test "row ansi repaints attrs" {
    const tr = try feedSession(&.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "\x1b[31mred\x1b[0m plain",
    });
    defer tr.destroy();
    const row = try tr.screen().rowANSI(tr.state().cursor_row, 0, tr.screen().cols());
    defer testing.allocator.free(row);
    const has_color = std.mem.indexOf(u8, row, "38;5;1mred") != null;
    try testing.expect(has_color); // row ansi lost color
    try testing.expect(std.mem.indexOf(u8, row, "plain") != null); // row ansi lost text
}

// ---- vt parser coverage (vt.go had no dedicated Go test file; these pin
// ---- the behaviors the tracker suite relies on). ----

test "screen feed wraps and tracks cursor" {
    const alloc = testing.allocator;
    const s = try vt.Screen.create(alloc, 3, 10);
    defer s.destroy();
    try s.feed("0123456789AB"); // wraps after 10 cols
    try testing.expectEqual(@as(usize, 1), s.cursor().row);
    try testing.expectEqual(@as(usize, 2), s.cursor().col);
    try testing.expect(s.rowWrapped(0));
    const text = try s.rowText(0);
    defer alloc.free(text);
    try testing.expectEqualStrings("0123456789", text);
}

test "screen feed split across chunks holds incomplete utf-8" {
    const alloc = testing.allocator;
    const s = try vt.Screen.create(alloc, 2, 20);
    defer s.destroy();
    try s.feed("caf"); // incomplete é (\xc3\xa9) next chunk
    try s.feed("\xc3\xa9!");
    const text = try s.rowText(0);
    defer alloc.free(text);
    try testing.expectEqualStrings("café!", text);
}

test "screen incomplete escape held pending" {
    const alloc = testing.allocator;
    const s = try vt.Screen.create(alloc, 2, 20);
    defer s.destroy();
    try s.feed("ab\x1b[");
    {
        const text = try s.rowText(0);
        defer alloc.free(text);
        try testing.expectEqualStrings("ab", text);
    }
    try s.feed("2C"); // completes \x1b[2C — cursor right 2
    {
        const text = try s.rowText(0);
        defer alloc.free(text);
        try testing.expectEqual(@as(usize, 4), s.cursor().col); // ab + 2 right
    }
}

test "screen scroll region and RI" {
    const alloc = testing.allocator;
    const s = try vt.Screen.create(alloc, 4, 10);
    defer s.destroy();
    try s.feed("a\r\nb\r\nc\r\nd"); // 4 rows
    try s.feed("\x1b[1;2r"); // scroll region rows 1-2 (0-based 0..1)
    try testing.expectEqual(@as(usize, 0), s.cursor().row);
    try s.feed("\x1bM"); // RI at top -> scrollDown within region
    const row0 = try s.rowText(0);
    defer alloc.free(row0);
    try testing.expectEqualStrings("", row0); // blank row inserted at region top
    const row1 = try s.rowText(1);
    defer alloc.free(row1);
    try testing.expectEqualStrings("a", row1); // old row 0 shifted down
}

// Port of replay_test.go: feeds the exact byte stream captured from a real
// bash startup (WIS_DUMP_BYTES hex dump, one read-chunk per line).
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

test "replay dump" {
    const path_env = getenv("WIS_DUMP_REPLAY") orelse {
        return error.SkipZigTest; // set WIS_DUMP_REPLAY=<hex dump file>
    };
    const alloc = testing.allocator;
    const path = try alloc.dupe(u8, std.mem.span(path_env));
    defer alloc.free(path);
    const io = std.Options.debug_io;
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 << 20)) catch |err| {
        std.debug.print("replay: cannot read {s} ({t})\n", .{ path, err });
        return err;
    };
    defer alloc.free(data);

    const tr = try Tracker.create(alloc, 24, 80);
    defer tr.destroy();
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();

    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        var chunk: std.ArrayListUnmanaged(u8) = .empty;
        defer chunk.deinit(alloc);
        while (fields.next()) |f| {
            var b: u8 = 0;
            for (f) |c| {
                b = b << 4 | hexVal(c);
            }
            try chunk.append(alloc, b);
        }
        if (chunk.items.len == 0) continue;
        const res = try sc.scanOrdered(chunk.items);
        try tr.feedOrdered(res.bytes, res.events);
    }
    const st = tr.state();
    std.debug.print("replay: command={s} row={d} col={d}\n", .{ st.command, st.cursor_row, st.cursor_col });
}

fn hexVal(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

test {
    _ = ansi;
    _ = vt;
    _ = tracker_mod;
}

fn expectRows(s: *vt.Screen, want: []const []const u8) !void {
    for (0..s.rows()) |r| {
        const text = try s.rowText(r);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(if (r < want.len) want[r] else "", text);
    }
}

test "resize reflows wrapped lines" {
    const s = try vt.Screen.create(testing.allocator, 6, 10);
    defer s.destroy();
    try s.feed("abcdefghijkl\r\nxy\r\n$ cmd");
    try testing.expectEqual(@as(i64, 0), try s.resize(6, 6));
    try expectRows(s, &.{ "abcdef", "ghijkl", "xy", "$ cmd" });
    try testing.expectEqual(@as(i64, -1), try s.resize(6, 20));
    try expectRows(s, &.{ "abcdefghijkl", "xy", "$ cmd" });
    _ = try s.resize(2, 20);
    try expectRows(s, &.{ "xy", "$ cmd" });
    try testing.expect(s.scrolled_off);
}

test "resize keeps the cursor line's rows for the shell's redraw" {
    const s = try vt.Screen.create(testing.allocator, 6, 10);
    defer s.destroy();
    try s.feed("$ 123456789012");
    _ = try s.resize(6, 5);
    try expectRows(s, &.{ "$ 123", "9012" });
    try testing.expectEqual(vt.CursorPos{ .row = 1, .col = 4 }, s.cursor());
}

test "shift marks the rows it never saw as unknown" {
    const s = try vt.Screen.create(testing.allocator, 6, 10);
    defer s.destroy();
    try s.feed("one\r\ntwo");
    try s.shift(3);
    try expectRows(s, &.{ "", "", "", "one", "two" });
    try testing.expectEqual(@as(usize, 3), s.known);
    try s.feed("\r\n\r\n");
    try testing.expectEqual(@as(usize, 2), s.known);
    try s.feed("\x1b[2J");
    try testing.expectEqual(@as(usize, 0), s.known);
}

test "alternate screen restores the main screen, resized or not" {
    const s = try vt.Screen.create(testing.allocator, 4, 10);
    defer s.destroy();
    try s.feed("abcdefgh\r\n$ vi\x1b[?1049hfull\x1b[2Jscreen");
    _ = try s.resize(4, 5);
    try s.feed("\x1b[?1049l");
    try expectRows(s, &.{ "abcde", "fgh", "$ vi" });
}

test "wide chars take two cells" {
    const s = try vt.Screen.create(testing.allocator, 3, 8);
    defer s.destroy();
    try s.feed("日本x");
    try testing.expectEqual(@as(usize, 5), s.cursor().col);
    try s.feed("\r\n日本語日本");
    try expectRows(s, &.{ "日本x", "日本語日", "本" });
}
