//! Port of internal/term/tracker.go — feeds cleaned PTY bytes through the vt
//! parser and maintains the answer to "what is on the current command line?"
//! using the OSC 6973 prompt markers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ansi = @import("ansi.zig");
const vt = @import("vt.zig");

const unknown: i64 = -1;

pub const CmdState = struct {
    /// PromptStartRow is the first visible row of the whole prompt (popup
    /// rows must stay outside this region).
    prompt_start_row: i64 = unknown, // -1 = unknown
    /// PromptEndRow/Col anchor "start of command" on screen.
    prompt_end_row: i64 = unknown, // -1 = unknown
    prompt_end_col: i64 = unknown, // -1 = unknown
    /// CommandLineStartRow is the logical line containing the anchor; a
    /// wrapped prompt can start the line before PromptEndRow.
    command_line_start_row: i64 = unknown, // -1 = unknown
    command_last_row: i64 = 0,
    in_prompt: bool = false,

    /// Command is the whole current line (not just before the cursor).
    /// Owned by the Tracker.
    command: []u8 = &.{},
    /// CursorOffset counts CHARACTERS (not cells) before the cursor.
    cursor_offset: usize = 0,
    cursor_row: usize = 0,
    cursor_col: usize = 0,
};

/// DebugHook lets the session observe tracker state changes when triaging
/// live issues (set under WIS_DEBUG).
pub var debug_hook: ?*const fn (message: []const u8) void = null;

pub const Tracker = struct {
    alloc: Allocator,
    term_screen: *vt.Screen,
    cwd: []u8 = &.{},
    cmd_state: CmdState = .{},

    scanner: ansi.Scanner,

    /// sawPromptMarker: at least one PS ever arrived (ConPTY fallback gate).
    saw_prompt_marker: bool = false,
    /// sawPromptPaint: bytes arrived between PS and PE in the same chunk.
    saw_prompt_paint: bool = false,
    /// pendingPromptEnd defers anchoring until paint bytes update the screen.
    pending_prompt_end: bool = false,
    /// provisional: the PE anchor still follows the cursor. ConPTY can
    /// deliver PE before the rest of the prompt paint (seen after a scroll:
    /// `PS \r\n\n user@host\r PE \n$ `), so later paint moves the anchor
    /// until the first forwarded key.
    provisional: bool = false,
    /// typeahead: a key was forwarded while no prompt was anchored; its echo
    /// after PE is command text, so that anchor must not follow the cursor.
    typeahead: bool = false,

    terminal_app_active: bool = false,

    /// NewTracker builds a tracker for the given geometry.
    pub fn create(alloc: Allocator, rows: usize, cols: usize) Allocator.Error!*Tracker {
        const scr = try vt.Screen.create(alloc, rows, cols);
        errdefer scr.destroy();
        const t = try alloc.create(Tracker);
        errdefer alloc.destroy(t);
        t.* = .{
            .alloc = alloc,
            .term_screen = scr,
            .cmd_state = .{
                .prompt_start_row = unknown,
                .prompt_end_row = unknown,
                .prompt_end_col = unknown,
                .command_line_start_row = unknown,
            },
            .scanner = ansi.Scanner.init(alloc),
        };
        return t;
    }

    pub fn destroy(t: *Tracker) void {
        t.scanner.deinit();
        t.term_screen.destroy();
        if (t.cwd.len > 0) t.alloc.free(t.cwd);
        if (t.cmd_state.command.len > 0) t.alloc.free(t.cmd_state.command);
        t.alloc.destroy(t);
    }

    /// CWD returns the last OSC 6973 CWD value.
    pub fn cwdValue(t: *const Tracker) []const u8 {
        return t.cwd;
    }

    fn setCwd(t: *Tracker, cwd: []const u8) Allocator.Error!void {
        const dup = try t.alloc.dupe(u8, cwd);
        if (t.cwd.len > 0) t.alloc.free(t.cwd);
        t.cwd = dup;
    }

    fn setCommand(t: *Tracker, cmd: []const u8) Allocator.Error!void {
        const dup = try t.alloc.dupe(u8, cmd);
        if (t.cmd_state.command.len > 0) t.alloc.free(t.cmd_state.command);
        t.cmd_state.command = dup;
    }

    /// State returns the current command-line state snapshot.
    pub fn state(t: *Tracker) *CmdState {
        return &t.cmd_state;
    }

    /// Screen exposes the vt screen (for popup underlay capture).
    pub fn screen(t: *Tracker) *vt.Screen {
        return t.term_screen;
    }

    /// TerminalAppActive: a full-screen program owns the terminal.
    pub fn terminalAppActive(t: *const Tracker) bool {
        return t.terminal_app_active;
    }

    /// HasPromptAnchor: is a PromptEnd anchored?
    pub fn hasPromptAnchor(t: *const Tracker) bool {
        return t.cmd_state.prompt_end_row != unknown;
    }

    /// WantsFallbackAnchor: should a keystroke anchor the command at the cursor?
    /// Only when no marker ever arrived (markerless shells) or PE is still
    /// waiting for its paint — otherwise the shell owns the terminal and drawing
    /// popups over a running program's output would be wrong.
    pub fn wantsFallbackAnchor(t: *const Tracker) bool {
        return t.cmd_state.prompt_end_row == unknown and (!t.saw_prompt_marker or t.pending_prompt_end);
    }

    /// SetFallbackAnchor anchors the prompt at the current cursor position (the
    /// user just started typing right after the prompt).
    pub fn setFallbackAnchor(t: *Tracker) void {
        const c = t.term_screen.cursor();
        t.cmd_state.prompt_start_row = @intCast(t.logicalLineStart(c.row));
        t.cmd_state.prompt_end_row = @intCast(c.row);
        t.cmd_state.prompt_end_col = @intCast(c.col);
        t.cmd_state.command_line_start_row = @intCast(t.logicalLineStart(c.row));
        t.cmd_state.command_last_row = @intCast(t.logicalLineEnd(c.row));
        t.debugHook("fallback anchor at row={d} col={d} (sawMarker={})", .{ c.row, c.col, t.saw_prompt_marker });
    }

    /// RemainingRows: rows below the cursor row (popup flip decision).
    pub fn remainingRows(t: *const Tracker) i64 {
        return @as(i64, @intCast(t.term_screen.grid_rows)) - (@as(i64, @intCast(t.cmd_state.cursor_row)) + 1);
    }

    pub const Region = struct { first: usize, last: usize };

    /// PopupRegion: inclusive rows occupied by prompt + command; popups must
    /// never draw over or clear outside this span.
    pub fn popupRegion(t: *const Tracker) Region {
        const cursor = t.cmd_state.cursor_row;
        var first = cursor;
        if (t.cmd_state.prompt_start_row != unknown and t.cmd_state.prompt_start_row < @as(i64, @intCast(first))) {
            first = @intCast(t.cmd_state.prompt_start_row);
        }
        var last: usize = @intCast(@max(t.cmd_state.command_last_row, 0));
        if (cursor > last) {
            last = cursor;
        }
        last = @min(last, t.term_screen.grid_rows - 1);
        return .{ .first = @min(first, t.term_screen.grid_rows - 1), .last = last };
    }

    /// CursorAtCommandEnd suppresses ghost redraws when the user moved the
    /// cursor into the middle of the line: cells ahead of the cursor are real
    /// typed characters, and ghost text would corrupt them.
    pub fn cursorAtCommandEnd(t: *const Tracker) bool {
        if (t.cmd_state.prompt_end_row == unknown) {
            return true;
        }
        return t.cmd_state.cursor_offset == runeLen(t.cmd_state.command);
    }

    /// CommandBeforeCursor is the line prefix completions are computed from.
    /// The result borrows from the tracked command.
    pub fn commandBeforeCursor(t: *const Tracker) []const u8 {
        if (t.cmd_state.cursor_offset == 0) {
            return "";
        }
        if (t.cursorAtCommandEnd()) {
            return t.cmd_state.command;
        }
        if (t.cmd_state.cursor_offset >= runeLen(t.cmd_state.command)) {
            return t.cmd_state.command;
        }
        return t.cmd_state.command[0..byteOffsetOfRunes(t.cmd_state.command, t.cmd_state.cursor_offset)];
    }

    /// Resize propagates a SIGWINCH to the headless parser.
    pub fn resize(t: *Tracker, rows: usize, cols: usize) Allocator.Error!void {
        t.moveAnchors(try t.term_screen.resize(rows, cols));
    }

    /// SyncRow lines the screen model up with the terminal, which reported
    /// its cursor n rows below where the model had it.
    pub fn syncRow(t: *Tracker, n: i64) Allocator.Error!void {
        try t.term_screen.shift(n);
        t.moveAnchors(n);
    }

    fn moveAnchors(t: *Tracker, n: i64) void {
        const st = &t.cmd_state;
        const last_row = @as(i64, @intCast(t.term_screen.grid_rows)) - 1;
        for ([_]*i64{ &st.prompt_start_row, &st.prompt_end_row, &st.command_line_start_row, &st.command_last_row }) |row| {
            if (row.* != unknown) row.* = @max(@min(row.* + n, last_row), 0);
        }
        const c = t.term_screen.cursor();
        st.cursor_row = c.row;
        st.cursor_col = c.col;
    }

    /// FeedOrdered processes one cleaned chunk with its marker events applied
    /// at their original offsets.
    pub fn feedOrdered(t: *Tracker, bytes: []const u8, events: []const ansi.OffsetEvent) Allocator.Error!void {
        var prev: usize = 0;
        for (events) |oe| {
            const off = @min(@max(oe.offset, prev), bytes.len);
            try t.process(bytes[prev..off], null);
            try t.process(null, &oe.event);
            prev = off;
        }
        try t.process(bytes[prev..], null);
        try t.refreshCommand();
    }

    /// process feeds bytes (or one marker) into the screen + anchor machine.
    /// (pub for the test suite, which drives it directly like the Go tests do.)
    pub fn process(t: *Tracker, bytes: ?[]const u8, ev: ?*const ansi.Event) Allocator.Error!void {
        const starts_prompt = ev != null and ev.?.kind == 'S';
        if (starts_prompt) {
            t.saw_prompt_marker = true;
            const cr = t.term_screen.cursor();
            t.cmd_state.prompt_start_row = @intCast(cr.row);
        }
        const b: []const u8 = bytes orelse &.{};
        if (t.cmd_state.in_prompt and b.len > 0) {
            t.saw_prompt_paint = true;
        }
        if (b.len > 0) {
            try t.term_screen.feed(b);
        }
        if (t.term_screen.alternate()) {
            if (!t.terminal_app_active) {
                t.clearAnchor();
            }
            t.terminal_app_active = true;
        } else if (starts_prompt) {
            t.terminal_app_active = false;
        }

        if (b.len > 0) {
            if (t.pending_prompt_end) {
                // A deferred PE from a previous chunk: cursor now reflects the paint.
                t.pending_prompt_end = false;
                t.anchorAtCursor();
            } else if (t.provisional) {
                t.anchorAtCursor();
            }
        }

        const e = ev orelse return;
        switch (e.kind) {
            'S' => {
                t.cmd_state.in_prompt = true;
                t.cmd_state.prompt_end_row = unknown;
                t.cmd_state.prompt_end_col = unknown;
                t.cmd_state.command_line_start_row = unknown;
                try t.setCommand("");
                t.pending_prompt_end = false;
                t.provisional = false;
                t.saw_prompt_paint = b.len > 0;
                const c = t.term_screen.cursor();
                t.debugHook("PS marker: cursor row={d} col={d}", .{ c.row, c.col });
            },
            'E' => {
                t.cmd_state.in_prompt = false;
                if (t.saw_prompt_paint) {
                    // Paint already processed: snapshot now. Deferring would anchor
                    // after any typeahead echo in the next chunk.
                    t.debugHook("PE: anchoring now (paint seen)", .{});
                    t.anchorAtCursor();
                } else {
                    // Markers can arrive before the paint bytes: defer.
                    t.debugHook("PE: deferring (no paint seen yet)", .{});
                    t.pending_prompt_end = true;
                }
            },
            'C' => {
                try t.setCwd(e.cwd);
            },
            else => {},
        }
    }

    fn anchorAtCursor(t: *Tracker) void {
        const c = t.term_screen.cursor();
        t.cmd_state.prompt_end_row = @intCast(c.row);
        t.cmd_state.prompt_end_col = @intCast(c.col);
        t.cmd_state.command_line_start_row = @intCast(t.logicalLineStart(c.row));
        t.provisional = !t.typeahead;
        t.typeahead = false;
        const h = debug_hook orelse return;
        // Go logs screen.RowText(r) with the anchor; build it lazily so the
        // zero-hook path never allocates.
        const line_text = t.term_screen.rowText(c.row) catch return;
        defer t.alloc.free(line_text);
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "anchor PE at row={d} col={d} lineText={s}", .{ c.row, c.col, line_text }) catch return;
        h(msg);
    }

    fn debugHook(t: *const Tracker, comptime fmt: []const u8, args: anytype) void {
        _ = t;
        const h = debug_hook orelse return;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        h(msg);
    }

    fn clearAnchor(t: *Tracker) void {
        t.cmd_state.prompt_end_row = unknown;
        t.cmd_state.prompt_end_col = unknown;
        t.cmd_state.command_line_start_row = unknown;
        t.setCommandEmpty();
        t.cmd_state.cursor_offset = 0;
        t.provisional = false;
    }

    /// noteKey records that the session forwarded input to the shell: the
    /// anchor stops following the cursor. A key sent while no prompt is
    /// anchored (and no full-screen app owns the terminal) is typeahead.
    pub fn noteKey(t: *Tracker) void {
        if (t.cmd_state.prompt_end_row == unknown and !t.terminal_app_active) {
            t.typeahead = true;
        }
        t.provisional = false;
    }

    fn setCommandEmpty(t: *Tracker) void {
        if (t.cmd_state.command.len > 0) t.alloc.free(t.cmd_state.command);
        t.cmd_state.command = &.{};
    }

    /// refreshCommand re-extracts the command line from the screen. Called once
    /// per chunk.
    ///
    /// KEY: the screen scrolls when you type past the bottom row, so the stored
    /// anchor goes stale. The logical line's first row (found by walking up
    /// through wrapped rows) tells exactly how far it scrolled — re-anchor.
    /// (pub for the test suite, like the Go package-internal call.)
    pub fn refreshCommand(t: *Tracker) Allocator.Error!void {
        const cur = t.term_screen.cursor();
        t.cmd_state.cursor_row = cur.row;
        t.cmd_state.cursor_col = cur.col;

        if (t.cmd_state.prompt_end_row == unknown or t.cmd_state.prompt_end_col == unknown) {
            t.setCommandEmpty();
            t.cmd_state.cursor_offset = 0;
            return;
        }

        const first_row: i64 = @intCast(t.logicalLineStart(cur.row));
        var line_start = t.cmd_state.command_line_start_row;
        if (line_start == unknown) {
            line_start = t.cmd_state.prompt_end_row;
        }

        var pr = t.cmd_state.prompt_end_row;
        if (first_row < line_start) {
            // Screen scrolled: move the anchor up with the line.
            const scrolled = line_start - first_row;
            t.cmd_state.prompt_end_row = @max(pr - scrolled, 0);
            t.cmd_state.command_line_start_row = first_row;
            if (t.cmd_state.prompt_start_row != unknown) {
                t.cmd_state.prompt_start_row = @max(t.cmd_state.prompt_start_row - scrolled, 0);
            }
            pr = t.cmd_state.prompt_end_row;
        } else if (first_row > line_start) {
            // Cursor on a different logical line: stale anchor (nested shell
            // without our integration). Drop it and wait for a real PE.
            t.clearAnchor();
            return;
        }

        const pc = t.cmd_state.prompt_end_col;
        if (pc > @as(i64, @intCast(t.term_screen.grid_cols))) {
            t.clearAnchor();
            return;
        }

        const pr_us: usize = @intCast(pr);
        const pc_us: usize = @intCast(pc);
        const last_row = t.logicalLineEnd(pr_us);
        t.cmd_state.command_last_row = @intCast(last_row);

        // Extract the whole line, prompt column onward.
        // KEY: cell-based extraction (RowRange) — the rendered string is UTF-8
        // and cannot be sliced by column index.
        var b: std.ArrayListUnmanaged(u8) = .empty;
        defer b.deinit(t.alloc);
        {
            const seg = try t.term_screen.rowRange(pr_us, pc_us, t.term_screen.grid_cols);
            defer t.alloc.free(seg);
            try b.appendSlice(t.alloc, seg);
        }
        var r: usize = pr_us + 1;
        while (r < last_row) : (r += 1) {
            const seg = try t.term_screen.rowRange(r, 0, t.term_screen.grid_cols);
            defer t.alloc.free(seg);
            try b.appendSlice(t.alloc, seg);
        }
        if (last_row != pr_us) {
            const seg = try t.term_screen.rowRange(last_row, 0, t.term_screen.grid_cols);
            defer t.alloc.free(seg);
            try b.appendSlice(t.alloc, seg);
        }

        // Cursor offset counted in CHARS (wide chars are 1 char, 2 cells).
        const charCount = struct {
            fn f(sc: *const vt.Screen, row: usize, from: usize, to_in: usize) usize {
                var n: usize = 0;
                const to = @min(to_in, sc.grid_cols);
                var c = from;
                while (c < to) : (c += 1) {
                    const cell = sc.cellAt(@intCast(row), @intCast(c));
                    if (cell.ch != 0 and cell.ch != vt.wide_tail) {
                        n += 1;
                    }
                }
                return n;
            }
        }.f;

        var offset: usize = 0;
        if (cur.row == pr_us) {
            offset = charCount(t.term_screen, pr_us, pc_us, cur.col);
        } else {
            offset = charCount(t.term_screen, pr_us, pc_us, t.term_screen.grid_cols);
            var rr = pr_us + 1;
            while (rr < cur.row) : (rr += 1) {
                offset += charCount(t.term_screen, rr, 0, t.term_screen.grid_cols);
            }
            offset += charCount(t.term_screen, cur.row, 0, cur.col);
        }

        // The row is blank-padded; trim trailing spaces but never past the
        // cursor — a trailing space the user typed (git ) is indistinguishable
        // from padding except by cursor position.
        const trimmed_byte_len = trimRightSpacesLen(b.items);
        const typed_len = runeLen(b.items[0..trimmed_byte_len]);
        const cmd_runes = runeLen(b.items);
        var keep = @max(typed_len, offset);
        if (keep > cmd_runes) {
            keep = cmd_runes;
        }
        const byte_len = byteOffsetOfRunes(b.items, keep);
        try t.setCommand(b.items[0..byte_len]);
        t.cmd_state.cursor_offset = @min(offset, runeLen(t.cmd_state.command));
    }

    /// logicalLineStart walks up through rows that wrap into their successor.
    fn logicalLineStart(t: *const Tracker, row: usize) usize {
        var first = row;
        while (first > 0 and t.term_screen.rowWrapped(first - 1)) {
            first -= 1;
        }
        return first;
    }

    /// logicalLineEnd walks down through wrapped rows.
    fn logicalLineEnd(t: *const Tracker, row: usize) usize {
        var last = row;
        while (last + 1 < t.term_screen.grid_rows and t.term_screen.rowWrapped(last)) {
            last += 1;
        }
        return last;
    }
};

/// Counts UTF-8 runes (Go len([]rune(s)): each invalid byte counts as one).
fn runeLen(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// Byte offset of the idx-th rune (idx <= runeLen).
fn byteOffsetOfRunes(s: []const u8, idx: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < idx) : (i += 1) {
        if (s[i] & 0xC0 != 0x80) n += 1;
    }
    return i;
}

fn trimRightSpacesLen(s: []const u8) usize {
    var i = s.len;
    while (i > 0 and (s[i - 1] == ' ' or s[i - 1] == '\t')) {
        i -= 1;
    }
    return i;
}

test "runeLen and byteOffsetOfRunes" {
    try std.testing.expectEqual(@as(usize, 5), runeLen("中中abc"));
    try std.testing.expectEqual(@as(usize, 5), runeLen("中中ab\xc3")); // truncated seq: lead byte counts once
    try std.testing.expectEqual(@as(usize, 9), byteOffsetOfRunes("中中abc", 5));
}
