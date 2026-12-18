//! Tests for render.zig. The Go repo ships no render_test.go — these pin the
//! geometry math, the cell-width-aware padding, and the popup draw/clear
//! cycle against a live tracker (which the Go session e2e exercised).

const std = @import("std");
const render = @import("render.zig");
const ansi = @import("term/ansi.zig");
const tracker_mod = @import("term/tracker.zig");
const vt = @import("term/vt.zig");
const spec = @import("spec/model.zig");

const testing = std.testing;
const Tracker = tracker_mod.Tracker;

const alloc = testing.allocator;

fn suggestion(name: []const u8, desc: []const u8, t: spec.SuggestionType) spec.Suggestion {
    return .{ .name = name, .description = desc, .suggestion_type = t };
}

fn feedTracker(tr: *Tracker, chunks: []const []const u8) !void {
    var sc = ansi.Scanner.init(alloc);
    defer sc.deinit();
    for (chunks) |c| {
        const res = try sc.scanOrdered(c);
        try tr.feedOrdered(res.bytes, res.events);
    }
}

// ---- ghost text ----

test "drawGhost: exact escape sequence and visibility" {
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try r.drawGhost(alloc, &out, "status", 2, 80);
    try testing.expect(r.ghostVisible());
    try testing.expectEqualStrings(
        "\x1b7\x1b[K\x1b[38;5;8mstatus\x1b[0m\x1b8",
        out.items,
    );

    var clear_buf: std.ArrayList(u8) = .empty;
    defer clear_buf.deinit(alloc);
    try r.clearGhost(alloc, &clear_buf);
    try testing.expect(!r.ghostVisible());
    try testing.expectEqualStrings("\x1b7\x1b[K\x1b8", clear_buf.items);

    // second clear is a no-op (nothing drawn)
    var again: std.ArrayList(u8) = .empty;
    defer again.deinit(alloc);
    try r.clearGhost(alloc, &again);
    try testing.expectEqual(@as(usize, 0), again.items.len);
}

test "drawGhost: truncates by cells, never splits a wide char" {
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // 中 is 2 cells: with 3 cells available only one 中 fits.
    try r.drawGhost(alloc, &out, "中中中", 1, 4);
    const body = out.items;
    const count = std.mem.count(u8, body, "中");
    try testing.expectEqual(@as(usize, 1), count);

    // cursor at the right edge: nothing fits
    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(alloc);
    try r.drawGhost(alloc, &out2, "tail", 4, 4);
    try testing.expectEqual(@as(usize, 0), out2.items.len);
    try testing.expect(r.ghostVisible()); // still drawn from the first call
}

test "drawGhost: masks control characters" {
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try r.drawGhost(alloc, &out, "a\x1b[31mb", 0, 80);
    try testing.expect(std.mem.indexOf(u8, out.items, "a?[31mb") != null);
}

// ---- placement ----

test "placePopup: below when there is room" {
    const p = render.placePopup(5, 5, 24, 7);
    try testing.expect(!p.above);
    try testing.expectEqual(@as(i64, 7), p.max_rows);
}

test "placePopup: flips above when more room above" {
    // 5-row terminal, command on the last row, prompt starting at row 2:
    // nothing below, 2 rows above.
    const p = render.placePopup(2, 4, 5, 7);
    try testing.expect(p.above);
    try testing.expectEqual(@as(i64, 2), p.max_rows);
}

test "placePopup: clamps to rows below when below wins" {
    const p = render.placePopup(0, 0, 5, 7); // 4 below, 0 above
    try testing.expect(!p.above);
    try testing.expectEqual(@as(i64, 4), p.max_rows);
}

// ---- text shaping ----

test "padded: pads to width-1 and truncates with ellipsis" {
    const short = try paddedViaSuggestion(alloc, "git", 10);
    defer alloc.free(short);
    try testing.expectEqualStrings("git      ", short);

    const long = try paddedViaSuggestion(alloc, "abcdefghijklmnopqrstuvwxyz0123456789", 10);
    defer alloc.free(long);
    // 8 cells of text + … = 9 cells
    try testing.expectEqualStrings("abcdefghi…", long);
}

fn paddedViaSuggestion(a: std.mem.Allocator, text: []const u8, width: i64) ![]u8 {
    // padded() is private; reach it through the module's test hook below.
    return render.paddedForTest(a, text, width);
}

test "hexToRGB: parses hex and falls back on garbage" {
    const c1 = render.hexToRGB("#7D56F4");
    try testing.expectEqual(@as(u8, 125), c1.r);
    try testing.expectEqual(@as(u8, 86), c1.g);
    try testing.expectEqual(@as(u8, 244), c1.b);
    const c2 = render.hexToRGB("#xyz");
    try testing.expectEqual(@as(u8, 125), c2.r);
    try testing.expectEqual(@as(u8, 86), c2.g);
    try testing.expectEqual(@as(u8, 244), c2.b);
}

test "icons: only icons the spec sets" {
    var s = suggestion("status", "", .subcommand);
    try testing.expectEqualStrings("", render.iconFor(s, false));
    try testing.expectEqualStrings("", render.iconFor(s, true));
    s.icon = "\u{1F4E6}";
    try testing.expectEqualStrings("\u{1F4E6}", render.iconFor(s, false));
    s.icon = "fig://icon?type=folder";
    try testing.expectEqualStrings("\u{1F4C1}", render.iconFor(s, false));
    try testing.expectEqualStrings("\u{f07b} ", render.iconFor(s, true));
    for ([_][]const u8{ "fig://icon?type=weird", "fig://icon", "fig://template?badge=\u{1F527}", "https://example.com/favicon.svg", "data:image/png;base64,iVBOR", "\u{9b}2J" }) |bad| {
        s.icon = bad;
        try testing.expectEqualStrings("", render.iconFor(s, false));
    }
}

test "wrapDescription: wraps words and caps at 5 lines" {
    const desc = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen";
    const lines = try render.wrapDescriptionForTest(alloc, desc, 80);
    defer {
        for (lines) |line| alloc.free(line);
        alloc.free(lines);
    }
    try testing.expect(lines.len >= 2);
    try testing.expect(lines.len <= 5);
    for (lines) |line| {
        try testing.expect(line.len <= 28); // width-2 byte budget
    }
}

// ---- popup end-to-end against a tracker ----

test "drawPopup: draws, captures underlay, skips identical redraw, clears with repaint" {
    const tr = try Tracker.create(alloc, 24, 80);
    defer tr.destroy();

    // Long command wrapping across rows 0-2, cursor parked at the prompt end
    // (row 0): the popup goes below the whole command.
    var long_cmd: [256]u8 = undefined;
    long_cmd[0] = 'g';
    long_cmd[1] = 'i';
    long_cmd[2] = 't';
    long_cmd[3] = ' ';
    @memset(long_cmd[4..], 'x');
    try feedTracker(tr, &.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        long_cmd[0..],
        "\r\x1b[3A", // home, up 3: cursor mid-line at the top of the command
    });

    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const ranked = [_]spec.Suggestion{
        suggestion("status", "Show the working tree status", .subcommand),
        suggestion("commit", "Record changes to the repository", .subcommand),
        suggestion("push", "Update remote refs", .subcommand),
    };

    try r.drawPopup(alloc, &out, tr, &ranked, 0, null, tr.state().cursor_col, "");
    try testing.expect(r.popupVisible());
    try testing.expect(std.mem.indexOf(u8, out.items, "\x1b[?25l") != null); // CursorHide
    try testing.expect(std.mem.indexOf(u8, out.items, "\x1b[s") != null); // SCOSave
    try testing.expect(std.mem.indexOf(u8, out.items, "│") != null); // box border
    try testing.expect(std.mem.indexOf(u8, out.items, "status") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Show the working tree status") != null); // desc pane

    // identical signature: no new bytes
    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(alloc);
    try r.drawPopup(alloc, &out2, tr, &ranked, 0, null, tr.state().cursor_col, "");
    try testing.expectEqual(@as(usize, 0), out2.items.len);

    // empty suggestions + no hint: Clear repaints the underlay rows
    var out3: std.ArrayList(u8) = .empty;
    defer out3.deinit(alloc);
    try r.drawPopup(alloc, &out3, tr, &.{}, 0, null, tr.state().cursor_col, "");
    try testing.expect(!r.popupVisible());
    try testing.expect(out3.items.len > 0); // underlay repainted
}

// The real terminal is a second screen that also receives what the renderer
// draws. An open popup never touches the prompt or the command, and closing
// it leaves the terminal exactly as it was.
fn expectNoTrace(cols: usize, output: []const u8, n: usize) !void {
    const tr = try Tracker.create(alloc, 24, cols);
    defer tr.destroy();
    const real = try vt.Screen.create(alloc, 24, cols);
    defer real.destroy();
    try feedTracker(tr, &.{output});
    try real.feed(output);

    const names = [_][]const u8{ "item0", "item1", "item2", "item3", "item4", "item5", "item6" };
    var items: [names.len]spec.Suggestion = undefined;
    for (names, 0..) |name, i| items[i] = suggestion(name, "About this entry", .subcommand);

    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try r.drawPopup(alloc, &out, tr, items[0..n], 0, null, tr.state().cursor_col, "");
    try testing.expect(r.popupVisible());
    try real.feed(out.items);
    const region = tr.popupRegion();
    var covered: usize = 0;
    for (0..24) |row| {
        if (std.meta.eql(rowHash(real, row), rowHash(tr.screen(), row))) continue;
        covered += 1;
        try testing.expect(row < region.first or row > region.last);
    }
    try testing.expect(covered > 0);

    out.clearRetainingCapacity();
    try r.clear(alloc, &out);
    try real.feed(out.items);
    for (0..24) |row| try testing.expectEqual(rowHash(tr.screen(), row), rowHash(real, row));
}

fn rowHash(s: *const vt.Screen, row: usize) u64 {
    var h = std.hash.Wyhash.init(0);
    for (0..s.cols()) |c| std.hash.autoHash(&h, s.cellAt(@intCast(row), @intCast(c)));
    return h.final();
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const done = buf;
        break :blk &done;
    };
}

test "popup leaves no trace" {
    const ps = "\x1b]6973;PS\x07";
    const pe = "\x1b]6973;PE\x07";
    const prompt = ps ++ "\x1b[32mkhoa@pc\x1b[0m:~$ " ++ pe;
    const full = repeat("line of output\r\n", 40);
    const long = "git " ++ repeat("x", 80);
    const cases = [_]struct { cols: usize, output: []const u8 }{
        .{ .cols = 80, .output = prompt ++ "git " }, // room below
        .{ .cols = 80, .output = full ++ prompt ++ "git " }, // last row
        .{ .cols = 80, .output = repeat("x\r\n", 17) ++ prompt ++ "git " }, // a few rows below
        .{ .cols = 80, .output = full ++ "a\tbb\tccc\r\n\x1b[1;31mred\x1b[0m x\r\n日本語日本語日本語日本語日本語\r\n\x1b[1mbold\x1b[22m thin\r\n" ++ prompt ++ "git " },
        .{ .cols = 60, .output = full ++ prompt ++ long ++ " " }, // wrapped command
        .{ .cols = 60, .output = prompt ++ long ++ " " },
        .{ .cols = 60, .output = prompt ++ long ++ "\r\x1b[A" }, // cursor mid-command
        .{ .cols = 80, .output = full ++ ps ++ "~/Projects\r\n> " ++ pe ++ "git " }, // two-line prompt
        .{ .cols = 34, .output = full ++ prompt ++ "git " }, // narrow
    };
    for (cases) |c| {
        for (1..8) |n| try expectNoTrace(c.cols, c.output, n);
    }
}

fn drawItems(cols: u16, n: usize, cursor: isize, out: *std.ArrayList(u8)) !void {
    try drawItemsAt(cols, "$ ", n, cursor, null, out);
}

/// icon1: the spec icon of item1, if any.
fn drawItemsAt(cols: u16, prompt: []const u8, n: usize, cursor: isize, icon1: ?[]const u8, out: *std.ArrayList(u8)) !void {
    const tr = try Tracker.create(alloc, 24, cols);
    defer tr.destroy();
    const ps = try std.mem.concat(alloc, u8, &.{ "\x1b]6973;PS\x07", prompt, "\x1b]6973;PE\x07" });
    defer alloc.free(ps);
    try feedTracker(tr, &.{ ps, "git " });
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    const names = [_][]const u8{ "item0", "item1", "item2", "item3", "item4", "item5", "item6", "item7", "item8", "item9", "item10", "item11" };
    const descs = [_][]const u8{ "Description of item0", "Description of item1", "Description of item2", "Description of item3", "Description of item4", "Description of item5", "Description of item6", "Description of item7", "Description of item8", "Description of item9", "Description of item10", "Description of item11" };
    var ranked: [12]spec.Suggestion = undefined;
    for (0..n) |i| ranked[i] = suggestion(names[i], descs[i], .subcommand);
    if (n > 1) ranked[1].icon = icon1;
    try r.drawPopup(alloc, out, tr, ranked[0..n], cursor, null, tr.state().cursor_col, "");
}

test "drawPopup: moving past the first page shows the next page" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItems(100, 12, 6, &out);
    for ([_][]const u8{ "item5", "item6", "item9" }) |want| {
        try testing.expect(std.mem.indexOf(u8, out.items, want) != null);
    }
    try testing.expect(std.mem.indexOf(u8, out.items, "item4 ") == null);
    try testing.expect(std.mem.indexOf(u8, out.items, "item10") == null);
}

/// The first popup row ([0] is the move down to it).
fn firstRow(out: []const u8) []const u8 {
    var rows = std.mem.splitSequence(u8, out, "\x1b[1E");
    _ = rows.next();
    return rows.next().?;
}

/// listAt is where the list's "item0" sits in a row; the pane's
/// "Description of item0" holds an "item0" too.
fn listAt(row: []const u8) usize {
    const d = std.mem.indexOf(u8, row, "Description of item0") orelse return std.mem.indexOf(u8, row, "item0").?;
    const first_hit = std.mem.indexOf(u8, row, "item0").?;
    return if (first_hit == d + "Description of ".len) std.mem.lastIndexOf(u8, row, "item0").? else first_hit;
}

/// long_prompt leaves room for the description left of the list.
const long_prompt = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx> ";

test "drawPopup: the description takes the left side when it fits" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItemsAt(120, long_prompt, 3, 0, null, &out);
    const first = firstRow(out.items);
    const l = std.mem.indexOf(u8, first, "item0").?;
    const d = std.mem.indexOf(u8, first, "Description of item0").?;
    try testing.expect(d < l);
}

// Whichever side the description takes, the list's text starts at the
// cursor (prompt + "git ").
test "drawPopup: the list's text starts at the cursor" {
    for ([_][]const u8{ "$ ", "PS C:\\Users\\82427> ", long_prompt }) |prompt| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try drawItemsAt(120, prompt, 3, 0, null, &out);
        const first = firstRow(out.items);
        const border = std.mem.indexOf(u8, first, "│").?;
        const pad = std.mem.count(u8, first[0..border], "\x1b[1C");
        const l = listAt(first);
        const d = std.mem.indexOf(u8, first, "Description of item0").?;
        const text_col = if (d < l) pad + 31 else pad + 1; // pane first shares the list's left border
        try testing.expectEqual(prompt.len + "git ".len, text_col);
    }
}

// Too little room left of the cursor: the description goes right.
test "drawPopup: too little room on the left puts the description right" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItemsAt(93, "PS C:\\Users\\82427> ", 3, 0, null, &out);
    const first = firstRow(out.items);
    const l = std.mem.indexOf(u8, first, "item0").?;
    const d = std.mem.indexOf(u8, first, "Description of item0").?;
    try testing.expect(l < d);
}

// Room for the full description on neither side (an 84-column window with
// a PowerShell prompt): the list stays at the cursor and the description
// narrows into the roomier side.
test "drawPopup: the description narrows instead of moving the list" {
    const prompt = "PS C:\\Users\\82427> ";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItemsAt(84, prompt, 3, 0, null, &out);
    const first = firstRow(out.items);
    const border = std.mem.indexOf(u8, first, "│").?;
    const l = listAt(first);
    const d = std.mem.indexOf(u8, first, "Description of item0").?;
    try testing.expect(d < l);
    // pane cells: the bars and spaces between the first border and the list
    // text, escapes skipped (the pane is plain ASCII here)
    var cells: usize = 0;
    var i = border;
    while (i < l) {
        if (first[i] == 0x1b) {
            while (i < l and !std.ascii.isAlphabetic(first[i])) i += 1;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, first[i..], "│")) {
            cells += 1;
            i += "│".len;
            continue;
        }
        cells += 1;
        i += 1;
    }
    const pad = std.mem.count(u8, first[0..border], "\x1b[1C");
    try testing.expectEqual(prompt.len + "git ".len, pad + cells);
    try testing.expect(cells - 1 < 30);
}

test "drawPopup: list and description share one divider, on either side" {
    var right: std.ArrayList(u8) = .empty;
    defer right.deinit(alloc);
    try drawItems(100, 3, 0, &right);
    var left: std.ArrayList(u8) = .empty;
    defer left.deinit(alloc);
    try drawItemsAt(120, long_prompt, 3, 0, null, &left);
    for ([_][]const u8{ right.items, left.items }) |out| {
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, firstRow(out), "│"));
    }
}

test "drawPopup: the popup fill covers every row; \"none\" turns it off" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItems(100, 3, 0, &out);
    try testing.expect(std.mem.count(u8, firstRow(out.items), "\x1b[48;") >= 2);
}

test "drawPopup: the typed part of each suggestion is highlighted" {
    const tr = try Tracker.create(alloc, 24, 100);
    defer tr.destroy();
    try feedTracker(tr, &.{ "\x1b]6973;PS\x07$ \x1b]6973;PE\x07", "git it" });
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const ranked = [_]spec.Suggestion{ suggestion("item0", "Description of item0", .subcommand), suggestion("item1", "Description of item1", .subcommand) };
    try r.drawPopup(alloc, &out, tr, &ranked, 0, null, tr.state().cursor_col, "IT");
    try testing.expect(std.mem.indexOf(u8, out.items, "it\x1b[22;39mem1") != null);

    var none = render.defaultConfig();
    none.background = "none";
    var r2 = render.Renderer.init(none);
    defer r2.deinit(alloc);
    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(alloc);
    try r2.drawPopup(alloc, &out2, tr, &ranked, 0, null, tr.state().cursor_col, "");
    try testing.expect(std.mem.count(u8, out2.items, "\x1b[48;") <= 1); // only the selected row
}

test "drawPopup: narrow terminal stacks the description under the list" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try drawItems(60, 3, 0, &out);
    const desc_at = std.mem.indexOf(u8, out.items, "Description of item0").?;
    try testing.expect(desc_at > std.mem.indexOf(u8, out.items, "item2").?);
}

test "drawPopup: too-small terminal draws nothing" {
    const tr = try Tracker.create(alloc, 24, 10); // cols < minPopupWidth
    defer tr.destroy();
    try feedTracker(tr, &.{"\x1b]6973;PS\x07$ \x1b]6973;PE\x07"});

    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const ranked = [_]spec.Suggestion{suggestion("status", "", .subcommand)};
    try r.drawPopup(alloc, &out, tr, &ranked, 0, null, tr.state().cursor_col, "");
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(!r.popupVisible());
}

test "drawPopup: ghost mode never draws the box" {
    const tr = try Tracker.create(alloc, 24, 80);
    defer tr.destroy();
    try feedTracker(tr, &.{
        "\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
        "git ",
    });
    var cfg = render.defaultConfig();
    cfg.mode = .ghost;
    var r = render.Renderer.init(cfg);
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const ranked = [_]spec.Suggestion{suggestion("status", "", .subcommand)};
    try r.drawPopup(alloc, &out, tr, &ranked, 0, null, tr.state().cursor_col, "");
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(!r.popupVisible());
}

test "clear with nothing drawn writes nothing" {
    var r = render.Renderer.init(render.defaultConfig());
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try r.clear(alloc, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test {
    _ = ansi;
    _ = tracker_mod;
    _ = spec;
}

// No suggestion with an icon: no icon column at all. Some: rows without one
// get a blank slot so the names stay aligned.
test "drawPopup: icon column only when some suggestion has an icon" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    try drawItems(100, 3, 0, &plain);
    try testing.expect(std.mem.indexOf(u8, plain.items, "  item0") == null);
    var mixed: std.ArrayList(u8) = .empty;
    defer mixed.deinit(alloc);
    try drawItemsAt(100, "$ ", 3, 0, "\u{1F4E6}", &mixed);
    try testing.expect(std.mem.indexOf(u8, mixed.items, "   item0") != null);
    try testing.expect(std.mem.indexOf(u8, mixed.items, "\u{1F4E6}\u{FE0F} item1") != null);
}
