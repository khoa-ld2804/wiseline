//! Port of internal/render/{render.go,icons.go} — draws the UI over the
//! passthrough terminal: grey ghost text after the cursor, and a boxed popup
//! with a description pane.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ansi = @import("term/ansi.zig");
const term_tracker = @import("term/tracker.zig");
const vt = @import("term/vt.zig");
const spec = @import("spec/model.zig");

const testing = std.testing;

const Tracker = term_tracker.Tracker;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

/// UI mode.
pub const Mode = enum(u8) {
    ghost,
    popup,
    hybrid,
};

/// Config drives rendering.
pub const Config = struct {
    mode: Mode = .hybrid,
    max_suggestions: usize = 5,
    use_nerd_font: bool = false,
    box_border_style: []const u8 = "square", // "square" | "rounded"
    active_background: []const u8 = "#7D56F4", // hex like #7D56F4
};

/// DefaultConfig matches upstream defaults.
pub fn defaultConfig() Config {
    return .{ .mode = .hybrid, .max_suggestions = 5, .box_border_style = "square", .active_background = "#7D56F4" };
}

const suggestion_width = 40;
const min_popup_width = 12;
const description_width = 30;
const description_height = 5;

/// Renderer tracks what it last drew so it can erase exactly that.
pub const Renderer = struct {
    cfg: Config,

    ghost_drawn: bool = false,
    ghost_sig: []u8 = &.{}, // owned

    popup_drawn: bool = false,
    popup_rows: usize = 0,
    popup_above: bool = false,
    popup_gap: usize = 0,
    popup_sig: u64 = 0,
    underlay: std.ArrayListUnmanaged([]u8) = .empty, // row bytes captured beneath the popup; owned

    /// NewRenderer builds a renderer.
    pub fn init(cfg: Config) Renderer {
        return .{ .cfg = cfg };
    }

    pub fn deinit(r: *Renderer, alloc: Allocator) void {
        if (r.ghost_sig.len > 0) alloc.free(r.ghost_sig);
        r.clearUnderlay(alloc);
        r.underlay.deinit(alloc);
        r.* = undefined;
    }

    fn clearUnderlay(r: *Renderer, alloc: Allocator) void {
        for (r.underlay.items) |row| alloc.free(row);
        r.underlay.clearRetainingCapacity();
    }

    // ---- ghost text ----

    /// DrawGhost paints the dim tail after the cursor (caller verified the
    /// cursor is at command end). maxCells truncates by display width, never
    /// splitting a wide char.
    pub fn drawGhost(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8), tail_in: []const u8, cursor_col: usize, term_cols: usize) Allocator.Error!void {
        const tail = try ansi.printable(alloc, tail_in);
        defer alloc.free(tail);
        if (tail.len == 0) {
            return;
        }
        const max_cells_i: i64 = @as(i64, @intCast(term_cols)) - @as(i64, @intCast(cursor_col));
        if (max_cells_i <= 0) {
            return;
        }
        const max_cells: usize = @intCast(max_cells_i);
        var b: std.ArrayListUnmanaged(u8) = .empty;
        defer b.deinit(alloc);
        var cells: usize = 0;
        var i: usize = 0;
        while (i < tail.len) {
            const d = vt.decodeRune(tail[i..]);
            const ch: u21 = if (d.size == 0) 0xFFFD else d.r;
            const adv: usize = if (d.size == 0) 1 else d.size;
            const w: usize = vt.runeWidth(ch);
            if (cells + w > max_cells) {
                break;
            }
            var enc: [4]u8 = undefined;
            const n = vt.encodeRune(ch, &enc);
            try b.appendSlice(alloc, enc[0..n]);
            cells += w;
            i += adv;
        }
        if (b.items.len == 0) {
            return;
        }
        r.ghost_drawn = true;
        try r.setGhostSig(alloc, tail);
        try out.appendSlice(alloc, ansi.save_cursor);
        try out.appendSlice(alloc, ansi.erase_line_right);
        try out.appendSlice(alloc, ansi.grey_fg);
        try out.appendSlice(alloc, b.items);
        try out.appendSlice(alloc, ansi.reset);
        try out.appendSlice(alloc, ansi.restore_cursor);
    }

    fn setGhostSig(r: *Renderer, alloc: Allocator, tail: []const u8) Allocator.Error!void {
        const dup = try alloc.dupe(u8, tail);
        if (r.ghost_sig.len > 0) alloc.free(r.ghost_sig);
        r.ghost_sig = dup;
    }

    /// ClearGhost erases the ghost (only the ghost: nav keys must not wipe the
    /// typed characters ahead of the cursor).
    pub fn clearGhost(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (!r.ghost_drawn) {
            return;
        }
        r.ghost_drawn = false;
        if (r.ghost_sig.len > 0) alloc.free(r.ghost_sig);
        r.ghost_sig = &.{};
        try out.appendSlice(alloc, ansi.save_cursor);
        try out.appendSlice(alloc, ansi.erase_line_right);
        try out.appendSlice(alloc, ansi.restore_cursor);
    }

    /// Clear removes every drawn element (before forwarding shell output).
    pub fn clear(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        try r.clearGhost(alloc, out);
        if (r.popup_drawn) {
            try r.clearPopup(alloc, out);
        }
    }

    /// GhostVisible reports a pending ghost.
    pub fn ghostVisible(r: *const Renderer) bool {
        return r.ghost_drawn;
    }

    /// Test hook: whether a popup is currently on screen.
    pub fn popupDrawnForTest(r: *const Renderer) bool {
        return r.popup_drawn;
    }

    // ---- popup ----

    /// DrawPopup paints the suggestion box (+ description pane) and captures the
    /// underlay rows so Clear can repaint what was beneath.
    pub fn drawPopup(
        r: *Renderer,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        tr: *Tracker,
        suggestions: []const spec.Suggestion,
        cursor: isize, // selected index
        argument_hint: ?[]const u8,
    ) Allocator.Error!void {
        if (suggestions.len == 0 and argument_hint == null) {
            try r.clear(alloc, out);
            return;
        }
        const rows = tr.screen().rows();
        const cols = tr.screen().cols();
        if (cols < min_popup_width or rows < 3) {
            try r.clear(alloc, out);
            return;
        }
        const st = tr.state();
        const region = tr.popupRegion();
        const placement = placePopup(
            @intCast(st.cursor_row),
            @intCast(region.first),
            @intCast(region.last),
            @intCast(rows),
            @as(i64, @intCast(@min(r.cfg.max_suggestions, 5))) + 2,
        );

        const sig = popupSignature(suggestions, cursor, argument_hint, placement);
        if (sig == r.popup_sig and r.popup_drawn) {
            return;
        }
        try r.clear(alloc, out);

        // active description (else argument hint) drives the description pane
        var desc: []const u8 = "";
        if (cursor >= 0 and cursor < @as(isize, @intCast(suggestions.len))) {
            const d = suggestionDescription(suggestions[@intCast(cursor)]);
            if (d.len != 0) {
                desc = d;
            }
        }
        if (desc.len == 0 and argument_hint != null) {
            desc = argument_hint.?;
        }

        const gap = placement.gap;
        const draw_rows = placement.max_rows;
        if (r.cfg.mode == .ghost or draw_rows < 3) {
            return;
        }

        r.popup_drawn = true;
        r.popup_above = placement.above;
        r.popup_gap = @intCast(gap);
        r.popup_rows = 0;
        r.clearUnderlay(alloc);

        // capture underlay BEFORE drawing (tracker's view = real screen state)
        const covered = coveredRows(@intCast(st.cursor_row), draw_rows, gap, placement.above);
        var row = covered.first;
        while (row <= covered.last) : (row += 1) {
            const captured = try tr.rowANSI(@intCast(row));
            try r.underlay.append(alloc, captured);
        }

        try out.appendSlice(alloc, ansi.cursor_hide);
        try out.appendSlice(alloc, ansi.sco_save);
        if (placement.above) {
            try appendMove(alloc, out, "F", gap + draw_rows);
        } else {
            try appendMove(alloc, out, "E", gap + 1);
        }

        // KEY: the description sits in a side pane right of the list when
        // both fit (as inshellisense draws it); narrow terminals stack it
        // under the list. Widths are rendered cells: padded() fills width-1,
        // + 2 borders.
        const cols_i: i64 = @intCast(cols);
        const list_cells: i64 = @min(suggestion_width, cols_i) + 1;
        const desc_cells: i64 = description_width + 1;
        const side = desc.len != 0 and suggestions.len != 0 and cols_i >= list_cells + desc_cells;
        const box_cells: i64 = if (side) list_cells + desc_cells else @min(suggestion_width, cols_i - 2) + 2;
        // KEY: horizontal padding keeps the box at the cursor column (where the
        // user is typing), clamped so the box never overflows the right edge —
        // upstream emits this as repeated cursor-right before every row.
        const max_padding = @max(cols_i - box_cells, 0);
        const cursor_col: i64 = @intCast(st.cursor_col);
        // KEY: inshellisense's rule (0.1.2 _calculatePadding): the list stays at
        // the cursor, the description goes right of it when both fit, else on
        // its left (a prompt-width cursor in a ~100-column window: left).
        const swap = side and cursor_col > max_padding;
        const padding = if (!side)
            clampInt(cursor_col, 0, max_padding)
        else
            @min(if (swap) @max(cursor_col - desc_cells, 0) else cursor_col, max_padding);

        // KEY: page through the FULL list (paging inside the already-cut first
        // page showed nothing once the selection moved past it).
        const per: usize = @intCast(maxVisible(draw_rows));
        const page: usize = @intCast(@max(pageOf(cursor, @intCast(per)), 0));
        const start = @min(page * per, suggestions.len);
        const visible = suggestions[start..@min(start + per, suggestions.len)];
        // Over the full list, so names don't shift while paging.
        const icons = hasIcons(suggestions, r.cfg.use_nerd_font);

        const desc_lines: []const []const u8 = if (desc.len != 0) try wrapDescription(alloc, desc, cols) else &.{};
        defer if (desc.len != 0) {
            for (desc_lines) |line| alloc.free(line);
            alloc.free(desc_lines);
        };
        var row_idx: i64 = 0;
        if (side) {
            for (0..@max(visible.len, @min(desc_lines.len, per))) |i| {
                const list = if (i < visible.len)
                    try suggestionRow(alloc, visible[i], @as(isize, @intCast(start + i)) == cursor, cols, icons, r.cfg)
                else
                    try alloc.dupe(u8, "");
                defer alloc.free(list);
                const pane = if (i < desc_lines.len) try descPaneRow(alloc, desc_lines[i]) else try alloc.dupe(u8, "");
                defer alloc.free(pane);
                const left = if (swap) pane else list;
                const right = if (swap) list else pane;
                // That panel ended: skip its column so the other stays aligned.
                const skip = if (left.len == 0)
                    try std.fmt.allocPrint(alloc, "\x1b[{d}C", .{if (swap) desc_cells else list_cells})
                else
                    try alloc.dupe(u8, "");
                defer alloc.free(skip);
                const row_str = try std.mem.concat(alloc, u8, &.{ skip, left, right });
                defer alloc.free(row_str);
                r.popup_rows += 1;
                try r.emitPopupRow(alloc, out, row_str, row_idx, draw_rows, padding);
                row_idx += 1;
            }
        } else {
            for (visible, 0..) |s, i| {
                const row_str = try suggestionRow(alloc, s, @as(isize, @intCast(start + i)) == cursor, cols, icons, r.cfg);
                defer alloc.free(row_str);
                r.popup_rows += 1;
                try r.emitPopupRow(alloc, out, row_str, row_idx, draw_rows, padding);
                row_idx += 1;
            }
            // description stacked under the suggestion box
            for (desc_lines) |line| {
                if (row_idx >= draw_rows - 1) {
                    break;
                }
                const bordered = try borderedRow(alloc, line, cols);
                defer alloc.free(bordered);
                r.popup_rows += 1;
                try r.emitPopupRow(alloc, out, bordered, row_idx, draw_rows, padding);
                row_idx += 1;
            }
        }
        try out.appendSlice(alloc, ansi.sco_restore);
        try out.appendSlice(alloc, ansi.cursor_show);
        r.popup_sig = sig;
    }

    fn emitPopupRow(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8), row: []const u8, row_idx: i64, total_rows: i64, padding: i64) Allocator.Error!void {
        _ = r;
        _ = total_rows;
        if (row_idx > 0) {
            try appendMove(alloc, out, "E", 1);
        }
        var p: i64 = 0;
        while (p < padding) : (p += 1) {
            try out.appendSlice(alloc, "\x1b[1C");
        }
        try out.appendSlice(alloc, row);
    }

    fn clearPopup(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (!r.popup_drawn) {
            return;
        }
        r.popup_drawn = false;
        r.popup_sig = 0;
        try out.appendSlice(alloc, ansi.cursor_hide);
        try out.appendSlice(alloc, ansi.sco_save);
        if (r.popup_above) {
            try appendMove(alloc, out, "F", @as(i64, @intCast(r.popup_gap)) + @as(i64, @intCast(r.popup_rows)));
        } else {
            try appendMove(alloc, out, "E", @as(i64, @intCast(r.popup_gap)) + 1);
        }
        var i: usize = 0;
        while (i < r.popup_rows) : (i += 1) {
            if (i > 0) {
                try appendMove(alloc, out, "E", 1);
            }
            try out.appendSlice(alloc, "\x1b[2K");
            if (i < r.underlay.items.len and r.underlay.items[i].len != 0) {
                // repaint what the popup covered, so the tracker's screen and
                // the real screen agree again
                try out.appendSlice(alloc, "\r");
                try out.appendSlice(alloc, r.underlay.items[i]);
            }
        }
        try out.appendSlice(alloc, ansi.sco_restore);
        try out.appendSlice(alloc, ansi.cursor_show);
        r.clearUnderlay(alloc);
    }
};

/// Placement decides above/below and how many rows the popup needs.
pub const Placement = struct {
    above: bool,
    gap: i64,
    max_rows: i64,
    available: i64,
};

/// PlacePopup picks direction: below when there is room, else the side with
/// more room, protecting the whole prompt+command region.
pub fn placePopup(cursor_row: i64, prompt_first_row: i64, command_last_row: i64, term_rows: i64, max_rows: i64) Placement {
    _ = cursor_row; // present in the Go signature but unused there too
    const rows_below = term_rows - (command_last_row + 1);
    const rows_above = prompt_first_row;
    const avail = max_rows;
    if (rows_below >= max_rows) {
        return .{ .above = false, .gap = 0, .max_rows = max_rows, .available = avail };
    }
    if (rows_above >= max_rows or rows_above > rows_below) {
        return .{ .above = true, .gap = 0, .max_rows = @min(max_rows, rows_above), .available = avail };
    }
    return .{ .above = false, .gap = 0, .max_rows = @min(max_rows, rows_below), .available = avail };
}

fn coveredRows(cursor_row: i64, draw_rows: i64, gap: i64, above: bool) struct { first: i64, last: i64 } {
    if (above) {
        const first = cursor_row - (gap + draw_rows);
        return .{ .first = @max(first, 0), .last = cursor_row - 1 };
    }
    return .{ .first = cursor_row + gap + 1, .last = cursor_row + gap + draw_rows };
}

// ---- row rendering ----

fn suggestionRow(alloc: Allocator, s: spec.Suggestion, active: bool, cols: usize, icons: bool, cfg: Config) Allocator.Error![]u8 {
    const width: i64 = @min(suggestion_width, @as(i64, @intCast(cols)));
    var label = s.name;
    if (s.display_name) |dn| {
        if (dn.len != 0) {
            label = dn;
        }
    }
    const padded_text = if (icons) blk: {
        // KEY: a fixed 3-cell lead (2-cell slot + space), whatever the width
        // table makes of the glyph, so names line up with and without an icon.
        const icon = iconFor(s, cfg.use_nerd_font);
        const slot = if (icon.len == 0) "  " else icon;
        // KEY: text-default emoji (U+1F6E0 hammer and wrench, U+2699 gear)
        // draw 1 cell or blank without the emoji presentation selector; on
        // the others it changes nothing.
        const from_spec = icon.len != 0 and !std.mem.startsWith(u8, s.icon.?, "fig://");
        const one_cp = (std.unicode.utf8CountCodepoints(icon) catch 0) == 1;
        const vs16 = if (from_spec and one_cp) "\u{FE0F}" else "";
        const name = try padded(alloc, label, width - 3);
        defer alloc.free(name);
        break :blk try std.mem.concat(alloc, u8, &.{ slot, vs16, " ", name });
    } else try padded(alloc, label, width);
    defer alloc.free(padded_text);
    if (active) {
        const pfx = try activePrefix(alloc, cfg);
        defer alloc.free(pfx);
        const body = try std.mem.concat(alloc, u8, &.{ pfx, padded_text, ansi.reset, "\x1b[49m" });
        defer alloc.free(body);
        return borderRow(alloc, body);
    }
    return borderRow(alloc, padded_text);
}

fn borderedRow(alloc: Allocator, text: []const u8, cols: usize) Allocator.Error![]u8 {
    const width: i64 = @min(suggestion_width, @as(i64, @intCast(cols)));
    const padded_text = try padded(alloc, text, width);
    defer alloc.free(padded_text);
    return borderRow(alloc, padded_text);
}

fn descPaneRow(alloc: Allocator, line: []const u8) Allocator.Error![]u8 {
    const body = try padded(alloc, line, description_width);
    defer alloc.free(body);
    return borderRow(alloc, body);
}

fn borderRow(alloc: Allocator, body: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ "\x1b[0m│", body, "\x1b[0m│" });
}

fn activePrefix(alloc: Allocator, cfg: Config) Allocator.Error![]u8 {
    const rgb = hexToRGB(cfg.active_background);
    if (isTruecolor()) {
        return std.fmt.allocPrint(alloc, "\x1b[48;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b });
    }
    return alloc.dupe(u8, "\x1b[48;5;105m");
}

/// padded: truncate with … when too wide, pad with spaces to width-1 cells.
fn padded(alloc: Allocator, s: []const u8, width: i64) Allocator.Error![]u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(alloc);
    const printable = try ansi.printable(alloc, s);
    defer alloc.free(printable);
    var cells: i64 = 0;
    var i: usize = 0;
    while (i < printable.len) {
        const d = vt.decodeRune(printable[i..]);
        const ch: u21 = if (d.size == 0) 0xFFFD else d.r;
        const adv: usize = if (d.size == 0) 1 else d.size;
        const w: i64 = vt.runeWidth(ch);
        if (cells + w > width - 1) {
            try b.appendSlice(alloc, "…");
            cells += 1;
            break;
        }
        var enc: [4]u8 = undefined;
        const n = vt.encodeRune(ch, &enc);
        try b.appendSlice(alloc, enc[0..n]);
        cells += w;
        i += adv;
    }
    while (cells < width - 1) {
        try b.append(alloc, ' ');
        cells += 1;
    }
    return b.toOwnedSlice(alloc);
}

fn wrapDescription(alloc: Allocator, desc: []const u8, cols: usize) Allocator.Error![][]const u8 {
    const width: i64 = @min(description_width, @max(@as(i64, @intCast(cols)) - 2, 4));
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| alloc.free(line);
        lines.deinit(alloc);
    }

    const replaced = try std.mem.replaceOwned(u8, alloc, desc, "\n", " ");
    defer alloc.free(replaced);
    const printable = try ansi.printable(alloc, replaced);
    defer alloc.free(printable);

    var paras = std.mem.splitSequence(u8, printable, "  ");
    while (paras.next()) |para| {
        var words = std.mem.tokenizeAny(u8, para, " \t\r\n\x0b\x0c");
        var cur: std.ArrayListUnmanaged(u8) = .empty;
        defer cur.deinit(alloc);
        while (words.next()) |w| {
            if (cur.items.len == 0) {
                try cur.appendSlice(alloc, w);
            } else if (@as(i64, @intCast(cur.items.len + 1 + w.len)) <= width - 2) {
                try cur.append(alloc, ' ');
                try cur.appendSlice(alloc, w);
            } else {
                try lines.append(alloc, try alloc.dupe(u8, cur.items));
                cur.clearRetainingCapacity();
                try cur.appendSlice(alloc, w);
            }
        }
        if (cur.items.len != 0) {
            try lines.append(alloc, try alloc.dupe(u8, cur.items));
        }
        if (lines.items.len >= description_height) {
            break;
        }
    }
    return lines.toOwnedSlice(alloc);
}

fn suggestionDescription(s: spec.Suggestion) []const u8 {
    if (s.description) |d| {
        return d;
    }
    return "";
}

fn maxVisible(draw_rows: i64) i64 {
    return @max(draw_rows - 2, 1);
}

fn pageOf(cursor: i64, per: i64) i64 {
    if (per <= 0) {
        return 0;
    }
    return @divTrunc(cursor, per);
}

fn popupSignature(s: []const spec.Suggestion, cursor: isize, hint: ?[]const u8, p: Placement) u64 {
    var h = std.hash.Fnv1a_64.init();
    var num_buf: [24]u8 = undefined;
    for (s, 0..) |x, i| {
        h.update(x.name);
        h.update(displayOf(x));
        h.update(iconKeyOf(x));
        if (@as(isize, @intCast(i)) == cursor) {
            h.update("*");
        }
    }
    if (hint) |ht| {
        h.update(ht);
    }
    // Go hashes sprintf("%v", p) — a deterministic struct dump; hash the
    // fields directly.
    const above_byte: []const u8 = if (p.above) "1" else "0";
    h.update(above_byte);
    for ([_]i64{ p.gap, p.max_rows, p.available }) |v| {
        const txt = std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable;
        h.update(txt);
    }
    return h.final();
}

fn displayOf(s: spec.Suggestion) []const u8 {
    if (s.display_name) |d| return d;
    return "";
}

fn iconKeyOf(s: spec.Suggestion) []const u8 {
    if (s.icon) |i| return i;
    return "";
}

fn appendMove(alloc: Allocator, out: *std.ArrayList(u8), comptime final: []const u8, n: i64) Allocator.Error!void {
    if (n <= 0) {
        try out.appendSlice(alloc, "\x1b[" ++ final);
        return;
    }
    var buf: [24]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "\x1b[{d}" ++ final, .{n}) catch unreachable;
    try out.appendSlice(alloc, txt);
}

fn clampInt(v: i64, lo: i64, hi: i64) i64 {
    if (v < lo) {
        return lo;
    }
    if (v > hi) {
        return hi;
    }
    return v;
}

// Test hooks (Go's tests lived in the same package and could reach these).
pub fn paddedForTest(alloc: Allocator, s: []const u8, width: i64) Allocator.Error![]u8 {
    return padded(alloc, s, width);
}

pub fn wrapDescriptionForTest(alloc: Allocator, desc: []const u8, cols: usize) Allocator.Error![][]const u8 {
    return wrapDescription(alloc, desc, cols);
}

// ---- icons (icons.go) ----

fn hashOf(s: []const u8) u64 {
    var h = std.hash.Fnv1a_64.init();
    h.update(s);
    return h.final();
}

fn isTruecolor() bool {
    const ct = getenv("COLORTERM") orelse return false;
    const v = std.mem.span(ct);
    return std.mem.eql(u8, v, "truecolor") or std.mem.eql(u8, v, "24bit");
}

pub const RGB = struct { r: u8, g: u8, b: u8 };

pub fn hexToRGB(hex_in: []const u8) RGB {
    const hex = std.mem.trimStart(u8, hex_in, "#");
    if (hex.len != 6) {
        return .{ .r = 125, .g = 86, .b = 244 }; // #7D56F4
    }
    var v: u32 = 0;
    for (hex) |c| {
        v = v * 16 + hexVal(c);
    }
    return .{ .r = @intCast(v >> 16 & 0xff), .g = @intCast(v >> 8 & 0xff), .b = @intCast(v & 0xff) };
}

fn hexVal(c: u8) u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

/// iconEmoji / iconNerd map suggestion types to glyphs. fig:// icon URLs map
/// to the type glyphs when the spec carries no better hint.
/// Icon slots for spec-defined fig://icon?type=<x> icons, 2 cells each:
/// Nerd Font glyphs are 1 cell wide, so their slot ends in a space.
fn figIcon(typ: []const u8, nerd: bool) []const u8 {
    const table = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "folder", "\u{1F4C1}", "\u{f07b} " },
        .{ "file", "\u{1F4C4}", "\u{f016} " },
        .{ "option", "\u{1F517}", "\u{f0e7} " },
        .{ "command", "\u{1F4E6}", "\u{f489} " },
        .{ "string", "\u{1F4B2}", "\u{f49b} " },
    };
    for (table) |e| {
        if (std.mem.eql(u8, typ, e[0])) return if (nerd) e[2] else e[1];
    }
    return "";
}

/// iconFor returns the icon one suggestion's spec sets (an emoji, or a
/// fig://icon?type= URL as a 2-cell slot), "" when it sets none: wis invents
/// no per-type icons. Image URLs and data: icons have no terminal form.
pub fn iconFor(s: spec.Suggestion, nerd: bool) []const u8 {
    const icon = s.icon orelse return "";
    if (figIconType(icon)) |typ| return figIcon(typ, nerd);
    return if (isGlyph(icon)) icon else "";
}

/// isGlyph: a short run of printable non-ASCII codepoints (an emoji, maybe
/// with selectors or a ZWJ), never a URL, path, data: string or control code.
fn isGlyph(s: []const u8) bool {
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0xA0) return false;
        n += 1;
    }
    return n > 0 and n <= 4;
}

/// hasIcons: the icon column shows only when some suggestion has an icon.
fn hasIcons(suggestions: []const spec.Suggestion, nerd: bool) bool {
    for (suggestions) |s| {
        if (iconFor(s, nerd).len != 0) return true;
    }
    return false;
}

fn figIconType(icon: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, icon, "fig://icon")) {
        return null;
    }
    if (std.mem.indexOf(u8, icon, "type=")) |i| {
        return icon[i + "type=".len ..];
    }
    return null;
}

test "hashOf matches fnv1a64" {
    // FNV-1a 64 of "" is the offset basis
    try testing.expectEqual(@as(u64, 0xcbf29ce484222325), hashOf(""));
}
