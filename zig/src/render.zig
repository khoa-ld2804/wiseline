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
    background: []const u8 = "#262626", // popup fill; "" or "none": no fill
};

/// DefaultConfig matches upstream defaults.
pub fn defaultConfig() Config {
    return .{ .mode = .hybrid, .max_suggestions = 5, .box_border_style = "square", .active_background = "#7D56F4", .background = "#262626" };
}

const suggestion_width = 40;
const min_popup_width = 12;
const description_width = 30;
/// Narrower than this, a side pane is no use and the description goes under
/// the list.
const min_description_width = 15;
const description_height = 5;

/// Renderer tracks what it last drew so it can erase exactly that.
pub const Renderer = struct {
    cfg: Config,

    ghost_drawn: bool = false,
    ghost_sig: []u8 = &.{}, // owned

    popup_sig: u64 = 0,
    popup_top: i64 = 0, // first popup row, relative to the cursor row
    underlay: std.ArrayListUnmanaged(Underlay) = .empty, // what each popup row covers; empty = no popup
    // Where the popup was drawn, to tell whether later output left it alone.
    draw_top: usize = 0,
    draw_row: usize = 0,
    draw_epoch: u64 = 0,

    /// Underlay is the repaint of the cells one popup row covers.
    const Underlay = struct {
        col: usize,
        end: usize,
        ansi: []u8, // owned
    };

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
        for (r.underlay.items) |u| alloc.free(u.ansi);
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
        try r.clearPopup(alloc, out);
    }

    /// PopupVisible reports a drawn popup.
    pub fn popupVisible(r: *const Renderer) bool {
        return r.underlay.items.len > 0;
    }

    /// ForgetPopup drops the popup without erasing it: after a resize its
    /// rows have moved, so the caller repaints the screen instead.
    pub fn forgetPopup(r: *Renderer, alloc: Allocator) void {
        r.popup_sig = 0;
        r.clearUnderlay(alloc);
    }

    /// GhostVisible reports a pending ghost.
    pub fn ghostVisible(r: *const Renderer) bool {
        return r.ghost_drawn;
    }

    // ---- popup ----

    /// popupIntact: the popup is on screen and the shell output fed since it
    /// was drawn left its rows alone (same cursor row, no scroll or wipe,
    /// the covered cells unchanged), so it can stay up instead of flashing
    /// off and on around every echo.
    pub fn popupIntact(r: *const Renderer, tr: *Tracker) bool {
        if (!r.popupVisible()) return false;
        const scr = tr.screen();
        if (scr.cursor().row != r.draw_row or scr.epoch() != r.draw_epoch) return false;
        for (r.underlay.items, 0..) |u, i| {
            const now = scr.rowANSI(r.draw_top + i, u.col, u.end) catch return false;
            defer scr.alloc.free(now);
            if (!std.mem.eql(u8, now, u.ansi)) return false;
        }
        return true;
    }

    /// DrawPopup paints the suggestion box (+ description pane) and captures the
    /// underlay rows so Clear can repaint what was beneath. cursor_col is
    /// the text cursor's column: the list's text starts there. match is the
    /// word being typed; the part of each suggestion that matches it is
    /// highlighted.
    pub fn drawPopup(
        r: *Renderer,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        tr: *Tracker,
        suggestions: []const spec.Suggestion,
        cursor: isize, // selected index
        argument_hint: ?[]const u8,
        cursor_col: usize,
        match: []const u8,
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
            @as(i64, @intCast(region.first)) - @as(i64, @intCast(tr.screen().known)),
            @intCast(region.last),
            @intCast(rows),
            @as(i64, @intCast(@min(r.cfg.max_suggestions, 5))) + 2,
        );

        var where_buf: [96]u8 = undefined;
        const where = std.fmt.bufPrint(&where_buf, "{d},{d},{d},{d}", .{ cursor_col, region.first, region.last, st.cursor_row }) catch unreachable;
        const sig = popupSignature(suggestions, cursor, argument_hint, placement) ^ std.hash.Fnv1a_64.hash(where) ^ (std.hash.Fnv1a_64.hash(match) *% 31);
        if (sig == r.popup_sig and r.popupVisible()) {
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

        const draw_rows = placement.max_rows;
        if (r.cfg.mode == .ghost or draw_rows < 3) {
            return;
        }

        // KEY: the description sits in a side pane next to the list when both
        // fit; narrow terminals stack it under the list. Widths are rendered
        // cells: padded() fills width-1, + 2 borders.
        // KEY: one predictable layout. The list's text starts at the cursor
        // (its border one cell left) and moves only at the right edge. The
        // description takes the left side when it fits there, else the
        // right; with room for neither, it narrows into the roomier side
        // (left on a tie), and below a usable width it goes under the list.
        // padding is emitted as cursor-right on every row.
        const cols_i: i64 = @intCast(cols);
        const list_cells: i64 = listWidth(cols) + 1;
        const cursor_i: i64 = @intCast(cursor_col);
        const list_start = clampInt(cursor_i - 1, 0, @max(cols_i - list_cells, 0));
        var desc_w: i64 = 0;
        var swap = false;
        if (desc.len != 0 and suggestions.len != 0) {
            const room_left = list_start + 1; // pane cells left of the list, its right border shared
            const room_right = cols_i - list_start - list_cells + 1;
            if (room_left > description_width) {
                desc_w = description_width;
                swap = true;
            } else if (room_right > description_width) {
                desc_w = description_width;
            } else if (room_left >= room_right and room_left > min_description_width) {
                desc_w = room_left - 1;
                swap = true;
            } else if (room_right > min_description_width) {
                desc_w = room_right - 1;
            }
        }
        const side = desc_w > 0;
        const desc_cells: i64 = desc_w + 1;
        const box_cells: i64 = if (side) list_cells + desc_cells - 1 else list_cells; // one shared divider
        const padding: i64 = if (side and swap) list_start - desc_cells + 1 else list_start;

        // KEY: page through the FULL list (paging inside the already-cut first
        // page showed nothing once the selection moved past it).
        const per: usize = @intCast(maxVisible(draw_rows));
        const page: usize = @intCast(@max(pageOf(cursor, @intCast(per)), 0));
        const start = @min(page * per, suggestions.len);
        const visible = suggestions[start..@min(start + per, suggestions.len)];
        // Over the full list, so names don't shift while paging.
        const icons = hasIcons(suggestions, r.cfg.use_nerd_font);

        // stacked: the list's width; beside the list: the pane's
        const room: usize = if (side) @intCast(desc_w + 2) else cols;
        const desc_lines: []const []const u8 = if (desc.len != 0) try wrapDescription(alloc, desc, room) else &.{};
        defer if (desc.len != 0) {
            for (desc_lines) |line| alloc.free(line);
            alloc.free(desc_lines);
        };
        var box: std.ArrayListUnmanaged([]u8) = .empty; // owned rows
        defer {
            for (box.items) |row| alloc.free(row);
            box.deinit(alloc);
        }
        try box.ensureTotalCapacity(alloc, @intCast(draw_rows));
        const bg = try boxBackground(alloc, r.cfg);
        defer alloc.free(bg);
        const edge = try rowEdge(alloc, bg);
        defer alloc.free(edge);
        if (side) {
            for (0..@max(visible.len, @min(desc_lines.len, per))) |i| {
                const list = if (i < visible.len)
                    try suggestionRow(alloc, visible[i], @as(isize, @intCast(start + i)) == cursor, cols, icons, r.cfg, match)
                else
                    try alloc.dupe(u8, "");
                defer alloc.free(list);
                const pane = if (i < desc_lines.len) try descPaneRow(alloc, desc_lines[i], desc_w, bg) else try alloc.dupe(u8, "");
                defer alloc.free(pane);
                const left = if (swap) pane else list;
                var right = if (swap) list else pane;
                // KEY: one divider between the panels: the right one drops its
                // left border, unless the left panel has ended, then the right
                // panel's own border stands on the divider column.
                const skip = if (left.len == 0)
                    try std.fmt.allocPrint(alloc, "\x1b[{d}C", .{(if (swap) desc_cells else list_cells) - 1})
                else
                    try alloc.dupe(u8, "");
                defer alloc.free(skip);
                if (left.len != 0 and std.mem.startsWith(u8, right, edge)) right = right[edge.len..];
                box.appendAssumeCapacity(try std.mem.concat(alloc, u8, &.{ skip, left, right }));
            }
        } else {
            for (visible, 0..) |s, i| {
                box.appendAssumeCapacity(try suggestionRow(alloc, s, @as(isize, @intCast(start + i)) == cursor, cols, icons, r.cfg, match));
            }
            // description stacked under the suggestion box
            for (desc_lines) |line| {
                if (box.items.len >= draw_rows - 1) {
                    break;
                }
                box.appendAssumeCapacity(try borderedRow(alloc, line, cols, bg));
            }
        }
        if (box.items.len == 0) {
            return;
        }

        // KEY: the box touches the prompt+command region and never enters it,
        // and it covers only as many rows as it has.
        const top = if (placement.above) region.first - box.items.len else region.last + 1;
        r.popup_top = @as(i64, @intCast(top)) - @as(i64, @intCast(st.cursor_row));
        try out.appendSlice(alloc, ansi.cursor_hide);
        try out.appendSlice(alloc, ansi.sco_save);
        try appendRowMove(alloc, out, r.popup_top);
        for (box.items, 0..) |row, i| {
            const span = tr.screen().wideSpan(top + i, @intCast(padding), @intCast(padding + box_cells));
            const covered = try tr.screen().rowANSI(top + i, span.from, span.to);
            defer tr.screen().alloc.free(covered);
            try r.underlay.append(alloc, .{ .col = span.from, .end = span.to, .ansi = try alloc.dupe(u8, covered) });
            try emitPopupRow(alloc, out, row, i, @intCast(padding));
        }
        if (bg.len != 0) try out.appendSlice(alloc, ansi.reset); // the fill must not reach the shell's own output
        try out.appendSlice(alloc, ansi.sco_restore);
        try out.appendSlice(alloc, ansi.cursor_show);
        r.popup_sig = sig;
        r.draw_top = top;
        r.draw_row = st.cursor_row;
        r.draw_epoch = tr.screen().epoch();
    }

    fn emitPopupRow(alloc: Allocator, out: *std.ArrayList(u8), row: []const u8, row_idx: usize, col: usize) Allocator.Error!void {
        if (row_idx > 0) {
            try appendMove(alloc, out, "E", 1);
        }
        for (0..col) |_| {
            try out.appendSlice(alloc, "\x1b[1C");
        }
        try out.appendSlice(alloc, row);
    }

    /// clearPopup repaints the covered cells, so the real screen and the
    /// tracker's screen agree again.
    fn clearPopup(r: *Renderer, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (!r.popupVisible()) {
            return;
        }
        try out.appendSlice(alloc, ansi.cursor_hide);
        try out.appendSlice(alloc, ansi.sco_save);
        try appendRowMove(alloc, out, r.popup_top);
        for (r.underlay.items, 0..) |u, i| {
            try emitPopupRow(alloc, out, u.ansi, i, u.col);
        }
        try out.appendSlice(alloc, ansi.sco_restore);
        try out.appendSlice(alloc, ansi.cursor_show);
        r.forgetPopup(alloc);
    }
};

/// Placement decides above/below and how many rows the popup may use.
pub const Placement = struct {
    above: bool,
    max_rows: i64,
};

/// PlacePopup picks direction: below when there is room, else the side with
/// more room, protecting the whole prompt+command region. rows_above counts
/// the rows above the prompt that can be repainted afterwards.
pub fn placePopup(rows_above: i64, command_last_row: i64, term_rows: i64, max_rows: i64) Placement {
    const rows_below = term_rows - (command_last_row + 1);
    if (rows_below >= max_rows or rows_below >= rows_above) {
        return .{ .above = false, .max_rows = @min(max_rows, rows_below) };
    }
    return .{ .above = true, .max_rows = @min(max_rows, rows_above) };
}

/// appendRowMove goes to column 0 of the row n below the cursor (above when
/// negative; never the cursor's own row).
fn appendRowMove(alloc: Allocator, out: *std.ArrayList(u8), n: i64) Allocator.Error!void {
    if (n < 0) {
        try appendMove(alloc, out, "F", -n);
    } else {
        try appendMove(alloc, out, "E", n);
    }
}

/// listWidth leaves one column for the second border: a row is width+1
/// cells, and one that wraps would push the whole screen down.
fn listWidth(cols: usize) i64 {
    return @min(suggestion_width, @as(i64, @intCast(cols)) - 1);
}

// ---- row rendering ----

fn suggestionRow(alloc: Allocator, s: spec.Suggestion, active: bool, cols: usize, icons: bool, cfg: Config, match: []const u8) Allocator.Error![]u8 {
    const width = listWidth(cols);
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
        const plain = try padded(alloc, label, width - 3);
        defer alloc.free(plain);
        const name = try highlightMatch(alloc, plain, match);
        defer alloc.free(name);
        break :blk try std.mem.concat(alloc, u8, &.{ slot, vs16, " ", name });
    } else blk: {
        const plain = try padded(alloc, label, width);
        defer alloc.free(plain);
        break :blk try highlightMatch(alloc, plain, match);
    };
    defer alloc.free(padded_text);
    const bg = try boxBackground(alloc, cfg);
    defer alloc.free(bg);
    if (active) {
        const pfx = try activePrefix(alloc, cfg);
        defer alloc.free(pfx);
        const body = try std.mem.concat(alloc, u8, &.{ pfx, padded_text, ansi.reset, bg });
        defer alloc.free(body);
        return borderRow(alloc, body, bg);
    }
    return borderRow(alloc, padded_text, bg);
}

fn borderedRow(alloc: Allocator, text: []const u8, cols: usize, bg: []const u8) Allocator.Error![]u8 {
    const padded_text = try padded(alloc, text, listWidth(cols));
    defer alloc.free(padded_text);
    return borderRow(alloc, padded_text, bg);
}

fn descPaneRow(alloc: Allocator, line: []const u8, width: i64, bg: []const u8) Allocator.Error![]u8 {
    const body = try padded(alloc, line, width);
    defer alloc.free(body);
    return borderRow(alloc, body, bg);
}

/// highlightMatch marks the start of text that matches what was typed
/// (case-insensitive), bold yellow (caller frees). It ends with "normal
/// weight, default foreground" only, so the row's background stays.
fn highlightMatch(alloc: Allocator, text: []const u8, match: []const u8) Allocator.Error![]u8 {
    if (match.len == 0 or match.len > text.len or !std.ascii.eqlIgnoreCase(text[0..match.len], match)) {
        return alloc.dupe(u8, text);
    }
    const on = if (isTruecolor()) "\x1b[1;38;2;255;216;102m" else "\x1b[1;38;5;221m";
    return std.mem.concat(alloc, u8, &.{ on, text[0..match.len], "\x1b[22;39m", text[match.len..] });
}

/// rowEdge opens and closes every bordered row; the reset in it drops any
/// color the row set, and bg brings the popup fill back.
fn rowEdge(alloc: Allocator, bg: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ ansi.reset, bg, "│" });
}

fn borderRow(alloc: Allocator, body: []const u8, bg: []const u8) Allocator.Error![]u8 {
    const edge = try rowEdge(alloc, bg);
    defer alloc.free(edge);
    return std.mem.concat(alloc, u8, &.{ edge, body, edge });
}

/// boxBackground is the popup fill's SGR (caller frees), "" when there is
/// none.
fn boxBackground(alloc: Allocator, cfg: Config) Allocator.Error![]u8 {
    const hex = std.mem.trimStart(u8, cfg.background, "#");
    const valid = hex.len == 6 and for (hex) |c| {
        if (!std.ascii.isHex(c)) break false;
    } else true;
    if (!valid) return alloc.dupe(u8, ""); // "none", empty or not a color
    const rgb = hexToRGB(hex);
    if (isTruecolor()) {
        return std.fmt.allocPrint(alloc, "\x1b[48;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b });
    }
    return std.fmt.allocPrint(alloc, "\x1b[48;5;{d}m", .{ansi256(rgb)});
}

/// ansi256 is the nearest xterm-256 color: the grey ramp for greys, else
/// the 6x6x6 cube.
fn ansi256(c: RGB) u8 {
    if (c.r == c.g and c.g == c.b) {
        if (c.r < 8) return 16;
        if (c.r > 238) return 231;
        return @intCast(232 + (@as(u16, c.r) - 8 + 5) / 10);
    }
    const q = struct {
        fn f(v: u8) u16 {
            if (v < 48) return 0;
            if (v < 115) return 1;
            return (@as(u16, v) - 35) / 40;
        }
    }.f;
    return @intCast(16 + 36 * q(c.r) + 6 * q(c.g) + q(c.b));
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
    for ([_]i64{p.max_rows}) |v| {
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
