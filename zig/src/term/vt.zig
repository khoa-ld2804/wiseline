//! Port of internal/term/vt.go — a minimal headless vt100 parser tracking
//! the wrapped shell's screen, plus the rune-width tables it needs.
//!
//! KEY: we do not parse PS1 or guess prompt shapes. The shell integration
//! script emits OSC 6973 markers around the prompt (PS/PE) and for the cwd,
//! we strip them from the stream before it reaches this parser, and anchor
//! "start of command" at the cursor position when PE fires.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Attr is one cell's rendition state (fg/bg palette index or 24-bit color).
pub const Attr = struct {
    fg: u32 = 0,
    bg: u32 = 0,
    bold: bool = false,
    dim: bool = false,
    under: bool = false,
    inverse: bool = false,
    has_fg: bool = false,
    has_bg: bool = false,
    is_24bit: bool = false,
};

/// wide_tail is the content of the right half of a wide char (no real code
/// point); 0 is a blank.
pub const wide_tail: u21 = std.math.maxInt(u21);

/// Cell is one screen cell.
pub const Cell = struct {
    ch: u21 = 0,
    attr: Attr = .{},
};

pub const CursorPos = struct {
    row: usize,
    col: usize,
};

/// Screen is a minimal vt100 grid with wrap + scroll-region support.
pub const Screen = struct {
    alloc: Allocator,
    grid_rows: usize,
    grid_cols: usize,
    cells: [][]Cell,
    wrapped: []bool, // row continues into row+1 (autowrap happened)

    cur_row: usize,
    cur_col: usize,
    saved_row: usize,
    saved_col: usize,
    visible: bool,

    alt_screen: bool,
    saved_main: ?*Screen, // main screen snapshot while alt is active

    /// known is the first row whose content the grid really holds: a taller
    /// terminal pulls scrollback lines in above it that wis never saw. Rows
    /// above it must not be covered, since they could not be repainted.
    known: usize = 0,
    /// scrolled_off: rows left at the top, so a resize can bring some back.
    scrolled_off: bool = false,
    /// row_epoch bumps whenever rows move or are wiped wholesale (scroll,
    /// line insert/delete, erase display, alt switch, resize, shift):
    /// anything drawn over the screen at an older epoch may sit on the
    /// wrong rows.
    row_epoch: u64 = 0,

    // scroll region
    top: usize,
    bottom: usize,

    /// curAttr is the current SGR rendition applied to newly written cells.
    cur_attr: Attr = .{},

    pending: std.ArrayListUnmanaged(u8) = .empty, // incomplete escape / utf-8 carried across feeds

    /// NewScreen creates a screen of the given geometry (degenerate sizes are
    /// clamped to 1 so a resize race can never produce a zero-row grid).
    pub fn create(alloc: Allocator, rows_in: usize, cols_in: usize) Allocator.Error!*Screen {
        const n_rows = @max(rows_in, 1);
        const n_cols = @max(cols_in, 1);
        const s = try alloc.create(Screen);
        errdefer alloc.destroy(s);
        s.* = .{
            .alloc = alloc,
            .grid_rows = n_rows,
            .grid_cols = n_cols,
            .cells = &.{},
            .wrapped = &.{},
            .cur_row = 0,
            .cur_col = 0,
            .saved_row = 0,
            .saved_col = 0,
            .visible = true,
            .alt_screen = false,
            .saved_main = null,
            .top = 0,
            .bottom = n_rows - 1,
        };
        try s.allocGrid();
        return s;
    }

    pub fn destroy(s: *Screen) void {
        s.freeGrid();
        if (s.saved_main) |m| {
            m.freeGrid();
            s.alloc.destroy(m);
        }
        s.pending.deinit(s.alloc);
        s.alloc.destroy(s);
    }

    fn freeGrid(s: *Screen) void {
        if (s.cells.len == 0) return;
        for (s.cells) |row| s.alloc.free(row);
        s.alloc.free(s.cells);
        s.alloc.free(s.wrapped);
        s.cells = &.{};
        s.wrapped = &.{};
    }

    fn allocGrid(s: *Screen) Allocator.Error!void {
        const cells = try s.alloc.alloc([]Cell, s.grid_rows);
        errdefer s.alloc.free(cells);
        var filled: usize = 0;
        errdefer for (cells[0..filled]) |row| s.alloc.free(row);
        for (cells) |*row| {
            row.* = try s.alloc.alloc(Cell, s.grid_cols);
            @memset(row.*, Cell{});
            filled += 1;
        }
        const wrapped = try s.alloc.alloc(bool, s.grid_rows);
        @memset(wrapped, false);
        s.cells = cells;
        s.wrapped = wrapped;
    }

    /// Rows / Cols expose geometry.
    pub fn rows(s: *const Screen) usize {
        return s.grid_rows;
    }

    pub fn cols(s: *const Screen) usize {
        return s.grid_cols;
    }

    /// epoch counts wholesale row changes (see row_epoch).
    pub fn epoch(s: *const Screen) u64 {
        return s.row_epoch;
    }

    /// Cursor returns the current cursor position.
    pub fn cursor(s: *const Screen) CursorPos {
        return .{ .row = s.cur_row, .col = s.cur_col };
    }

    /// Alternate reports whether a full-screen app owns the terminal.
    pub fn alternate(s: *const Screen) bool {
        return s.alt_screen;
    }

    /// RowWrapped reports whether row continues into its successor.
    pub fn rowWrapped(s: *const Screen, row: usize) bool {
        if (row >= s.grid_rows - 1) {
            return false;
        }
        return s.wrapped[row];
    }

    /// CellAt returns one cell (zero value if out of bounds).
    pub fn cellAt(s: *const Screen, row: isize, col: isize) Cell {
        if (row < 0 or row >= s.grid_rows or col < 0 or col >= s.grid_cols) {
            return Cell{};
        }
        return s.cells[@intCast(row)][@intCast(col)];
    }

    /// Resize changes the geometry the way terminals do: wrapped lines reflow,
    /// and rows that no longer fit leave at the top. It returns how many rows
    /// the cursor moved.
    ///
    /// KEY: the cursor's own line keeps its rows (cut at the new width). The
    /// shell redraws it after SIGWINCH by moving relative to its OLD layout.
    pub fn resize(s: *Screen, rows_in: usize, cols_in: usize) Allocator.Error!i64 {
        s.row_epoch +%= 1;
        const n_rows = @max(rows_in, 1);
        const n_cols = @max(cols_in, 1);
        s.saved_row = @min(s.saved_row, n_rows - 1);
        s.saved_col = @min(s.saved_col, n_cols - 1);
        if (s.alt_screen) {
            if (s.saved_main) |m| _ = try m.resize(n_rows, n_cols);
            try s.regrid(n_rows, n_cols); // full-screen apps repaint themselves
            s.cur_row = @min(s.cur_row, n_rows - 1);
            s.cur_col = @min(s.cur_col, n_cols - 1);
            return 0;
        }

        var first = s.cur_row;
        var last = s.cur_row;
        while (first > 0 and s.wrapped[first - 1]) first -= 1;
        while (last < s.grid_rows - 1 and s.wrapped[last]) last += 1;
        var end = last;
        for (last + 1..s.grid_rows) |r| {
            if (trimBlank(s.cells[r]).len > 0) end = r;
        }

        const Row = struct { cells: []const Cell, wraps: bool };
        var arena_state = std.heap.ArenaAllocator.init(s.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var grid: std.ArrayListUnmanaged(Row) = .empty;
        var cur: usize = 0;
        var known: usize = 0;
        var r: usize = 0;
        while (r <= end) {
            if (r == s.known) known = grid.items.len;
            if (r >= first and r <= last) {
                if (r == s.cur_row) cur = grid.items.len;
                const kept = try arena.dupe(Cell, s.cells[r][0..@min(n_cols, s.grid_cols)]);
                try grid.append(arena, .{ .cells = kept, .wraps = s.wrapped[r] });
                r += 1;
                continue;
            }
            var joined: std.ArrayListUnmanaged(Cell) = .empty;
            while (true) {
                try joined.appendSlice(arena, trimBlank(s.cells[r]));
                const more = s.wrapped[r] and r < end;
                r += 1;
                if (!more) break;
            }
            var line: []const Cell = joined.items;
            while (line.len > n_cols) {
                // a wide char never splits across rows
                const n = if (line[n_cols].ch == wide_tail and n_cols > 1) n_cols - 1 else n_cols;
                try grid.append(arena, .{ .cells = line[0..n], .wraps = true });
                line = line[n..];
            }
            try grid.append(arena, .{ .cells = line, .wraps = false });
        }

        const drop = @min(grid.items.len -| n_rows, cur);
        const before = s.curRowI();
        try s.regrid(n_rows, n_cols);
        for (grid.items[drop..], 0..) |row, i| {
            if (i == n_rows) break;
            @memcpy(s.cells[i][0..row.cells.len], row.cells);
            s.wrapped[i] = row.wraps;
        }
        s.known = known -| drop;
        s.scrolled_off = s.scrolled_off or drop > 0;
        s.cur_row = cur - drop;
        s.cur_col = @min(s.cur_col, n_cols - 1);
        return s.curRowI() - before;
    }

    /// regrid replaces the grid with a blank one of the given geometry.
    fn regrid(s: *Screen, n_rows: usize, n_cols: usize) Allocator.Error!void {
        s.freeGrid();
        s.grid_rows = n_rows;
        s.grid_cols = n_cols;
        s.top = 0;
        s.bottom = n_rows - 1;
        try s.allocGrid();
    }

    /// Shift moves the whole grid n rows down (up when negative) to line it
    /// up with the terminal; rows entering at the top are unknown.
    pub fn shift(s: *Screen, n: i64) Allocator.Error!void {
        s.row_epoch +%= 1;
        const old = s.cells;
        const old_wrapped = s.wrapped;
        try s.allocGrid();
        for (old, 0..) |row, r| {
            const to = @as(i64, @intCast(r)) + n;
            if (to >= 0 and to < s.grid_rows) {
                @memcpy(s.cells[@intCast(to)], row);
                s.wrapped[@intCast(to)] = old_wrapped[r];
            }
            s.alloc.free(row);
        }
        s.alloc.free(old);
        s.alloc.free(old_wrapped);
        s.known = @intCast(clamp(@as(i64, @intCast(s.known)) + n, 0, @intCast(s.grid_rows)));
        s.cur_row = @intCast(clamp(s.curRowI() + n, 0, @as(i64, @intCast(s.grid_rows)) - 1));
    }

    /// Repaint appends the bytes that make the terminal show the known rows.
    pub fn repaint(s: *const Screen, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        try out.appendSlice(alloc, "\x1b[?7l"); // a resize mid-paint must not wrap rows
        for (s.known..s.grid_rows) |r| {
            const row = try s.rowANSI(r, 0, s.grid_cols);
            defer s.alloc.free(row);
            try out.print(alloc, "\x1b[{d};1H\x1b[2K{s}", .{ r + 1, row });
        }
        try out.print(alloc, "\x1b[?7h\x1b[{d};{d}H", .{ s.cur_row + 1, @min(s.cur_col, s.grid_cols - 1) + 1 });
    }

    fn trimBlank(cells: []const Cell) []const Cell {
        var n = cells.len;
        while (n > 0 and cells[n - 1].ch == 0) n -= 1;
        return cells[0..n];
    }

    const StepResult = struct {
        n: usize = 0,
        consumed: bool = false,
    };

    /// Feed processes raw terminal bytes (OSC 6973 already stripped upstream).
    pub fn feed(s: *Screen, bytes_in: []const u8) Allocator.Error!void {
        var b: []const u8 = bytes_in;
        var from_pending = false;
        if (s.pending.items.len > 0) {
            try s.pending.appendSlice(s.alloc, bytes_in);
            b = s.pending.items;
            from_pending = true;
        }
        var i: usize = 0;
        while (i < b.len) {
            const res = try s.step(b[i..]);
            if (!res.consumed) {
                const rem = b.len - i;
                if (from_pending) {
                    // b aliases the pending buffer; shift the tail to the front.
                    std.mem.copyForwards(u8, s.pending.items[0..rem], b[i..]);
                    s.pending.shrinkRetainingCapacity(rem);
                } else {
                    s.pending.clearRetainingCapacity();
                    try s.pending.appendSlice(s.alloc, b[i..]);
                }
                return;
            }
            i += res.n;
        }
        if (from_pending) s.pending.clearRetainingCapacity();
    }

    /// step consumes one unit from b; returns bytes eaten and whether anything
    /// was consumed. When a sequence is incomplete it returns consumed=false so
    /// the tail is held pending until the next feed.
    fn step(s: *Screen, b: []const u8) Allocator.Error!StepResult {
        const c = b[0];
        switch (c) {
            0x1b => return try s.stepEscape(b),
            '\r' => {
                s.cur_col = 0;
                return .{ .n = 1, .consumed = true };
            },
            '\n' => {
                s.lineFeed();
                return .{ .n = 1, .consumed = true };
            },
            0x08 => { // \b
                if (s.cur_col > 0) {
                    s.cur_col -= 1;
                }
                return .{ .n = 1, .consumed = true };
            },
            '\t' => {
                const nt = @min(8 - s.cur_col % 8, s.grid_cols - 1 -| s.cur_col); // tabs stop at the last column
                for (0..nt) |_| {
                    s.put(' ');
                }
                return .{ .n = 1, .consumed = true };
            },
            0x07 => return .{ .n = 1, .consumed = true }, // BEL
            else => {
                if (c < 0x20) return .{ .n = 1, .consumed = true }; // other C0: ignore
                const d = decodeRune(b);
                if (d.r == 0 and d.size == 0) {
                    return .{ .n = 0, .consumed = false }; // incomplete utf-8
                }
                s.put(d.r);
                return .{ .n = d.size, .consumed = true };
            },
        }
    }

    /// stepEscape handles ESC-prefixed sequences.
    fn stepEscape(s: *Screen, b: []const u8) Allocator.Error!StepResult {
        if (b.len < 2) {
            return .{ .n = 0, .consumed = false };
        }
        switch (b[1]) {
            '[' => { // CSI: parameters.. final byte 0x40-0x7e
                var i: usize = 2;
                while (i < b.len) : (i += 1) {
                    if (b[i] >= 0x40 and b[i] <= 0x7e) {
                        try s.csi(b[2..i], b[i]);
                        return .{ .n = i + 1, .consumed = true };
                    }
                }
                return .{ .n = 0, .consumed = false };
            },
            ']' => { // OSC: consume through BEL or ESC \
                var i: usize = 2;
                while (i < b.len) : (i += 1) {
                    if (b[i] == 0x07) {
                        return .{ .n = i + 1, .consumed = true };
                    }
                    if (b[i] == 0x1b) {
                        if (i + 1 >= b.len) {
                            return .{ .n = 0, .consumed = false };
                        }
                        if (b[i + 1] == '\\') {
                            return .{ .n = i + 2, .consumed = true };
                        }
                    }
                }
                return .{ .n = 0, .consumed = false };
            },
            '7' => { // DECSC
                s.saved_row = s.cur_row;
                s.saved_col = s.cur_col;
                return .{ .n = 2, .consumed = true };
            },
            '8' => { // DECRC
                s.cur_row = s.saved_row;
                s.cur_col = s.saved_col;
                return .{ .n = 2, .consumed = true };
            },
            'M' => { // RI: reverse linefeed
                if (s.cur_row == s.top) {
                    s.scrollDown();
                } else if (s.cur_row > 0) {
                    s.cur_row -= 1;
                }
                return .{ .n = 2, .consumed = true };
            },
            '(' => { // charset designation: consume 1 more
                if (b.len < 3) {
                    return .{ .n = 0, .consumed = false };
                }
                return .{ .n = 3, .consumed = true };
            },
            'P', 'X', '^', '_' => { // DCS/SOS/PM/APC: consume through ST
                var i: usize = 2;
                while (i + 1 < b.len) : (i += 1) {
                    if (b[i] == 0x1b and b[i + 1] == '\\') {
                        return .{ .n = i + 2, .consumed = true };
                    }
                }
                return .{ .n = 0, .consumed = false };
            },
            else => return .{ .n = 2, .consumed = true }, // two-byte escape: ignore
        }
    }

    /// csi applies one CSI sequence.
    fn csi(s: *Screen, params_in: []const u8, final: u8) Allocator.Error!void {
        var params = params_in;
        var private: u8 = 0;
        if (params.len > 0 and (params[0] == '?' or params[0] == '>' or params[0] == '<')) {
            private = params[0];
            params = params[1..];
        }
        const nums: []const i64 = try parseParams(s.alloc, params);
        defer if (nums.len > 0) s.alloc.free(@constCast(nums));

        const get = struct {
            fn f(ns: []const i64, i: usize, dflt: i64) i64 {
                if (i < ns.len and ns[i] >= 0) {
                    return ns[i];
                }
                return dflt;
            }
        }.f;

        switch (final) {
            'A' => { // CUU
                s.cur_row = clampIdx(s.curRowI() - get(nums, 0, 1), s.topI());
            },
            'B', 'e' => { // CUD / VPR
                s.cur_row = clampHigh(s.curRowI() + get(nums, 0, 1), s.bottomI());
            },
            'C', 'a' => { // CUF / HPR
                s.cur_col = clampHigh(s.curColI() + get(nums, 0, 1), @as(i64, @intCast(s.grid_cols)) - 1);
            },
            'D' => { // CUB
                s.cur_col = clampIdx(s.curColI() - get(nums, 0, 1), 0);
            },
            'E' => { // CNL
                s.cur_row = clampHigh(s.curRowI() + get(nums, 0, 1), s.bottomI());
                s.cur_col = 0;
            },
            'F' => { // CPL
                s.cur_row = clampIdx(s.curRowI() - get(nums, 0, 1), s.topI());
                s.cur_col = 0;
            },
            'G', '`' => { // CHA / HPA
                s.cur_col = @intCast(clamp(get(nums, 0, 1) - 1, 0, @as(i64, @intCast(s.grid_cols)) - 1));
            },
            'H', 'f' => { // CUP / HVP
                s.cur_row = @intCast(clampLo(@min(get(nums, 0, 1) - 1, @as(i64, @intCast(s.grid_rows)) - 1), s.topI()));
                s.cur_col = @intCast(clampLo(@min(get(nums, 1, 1) - 1, @as(i64, @intCast(s.grid_cols)) - 1), 0));
            },
            'd' => { // VPA
                s.cur_row = @intCast(clampLo(@min(get(nums, 0, 1) - 1, @as(i64, @intCast(s.grid_rows)) - 1), s.topI()));
            },
            'J' => { // ED
                s.eraseDisplay(get(nums, 0, 0));
            },
            'K' => { // EL
                s.eraseLine(get(nums, 0, 0));
            },
            'L' => { // IL
                try s.insertLines(get(nums, 0, 1));
            },
            'M' => { // DL
                try s.deleteLines(get(nums, 0, 1));
            },
            'P' => { // DCH
                s.deleteChars(get(nums, 0, 1));
            },
            '@' => { // ICH
                s.insertChars(get(nums, 0, 1));
            },
            'X' => { // ECH
                const n = get(nums, 0, 1);
                var i: i64 = 0;
                while (i < n and s.curColI() + i < @as(i64, @intCast(s.grid_cols))) : (i += 1) {
                    s.cells[s.cur_row][s.cur_col + @as(usize, @intCast(i))] = Cell{};
                }
            },
            'S' => { // SU
                var i: i64 = 0;
                while (i < get(nums, 0, 1)) : (i += 1) {
                    s.scrollUp();
                }
            },
            'T' => { // SD
                var i: i64 = 0;
                while (i < get(nums, 0, 1)) : (i += 1) {
                    s.scrollDown();
                }
            },
            'r' => { // DECSTBM
                var top = get(nums, 0, 1) - 1;
                var bottom = get(nums, 1, @intCast(s.grid_rows)) - 1;
                if (top < 0) {
                    top = 0;
                }
                if (bottom >= @as(i64, @intCast(s.grid_rows))) {
                    bottom = @as(i64, @intCast(s.grid_rows)) - 1;
                }
                if (top < bottom) {
                    s.top = @intCast(top);
                    s.bottom = @intCast(bottom);
                    s.cur_row = s.top;
                    s.cur_col = 0;
                }
            },
            's' => { // SCO save
                s.saved_row = s.cur_row;
                s.saved_col = s.cur_col;
            },
            'u' => { // SCO restore
                s.cur_row = s.saved_row;
                s.cur_col = s.saved_col;
            },
            'h', 'l' => { // DECSET / DECRST
                if (private == '?') {
                    for (nums) |n| {
                        if (n == 1049 or n == 47 or n == 1047) {
                            try s.setAlt(final == 'h');
                        }
                    }
                }
            },
            'm' => { // SGR (only what row_ansi needs for repainting)
                s.applySGR(nums);
            },
            else => {},
        }
    }

    fn curRowI(s: *const Screen) i64 {
        return @intCast(s.cur_row);
    }

    fn curColI(s: *const Screen) i64 {
        return @intCast(s.cur_col);
    }

    fn topI(s: *const Screen) i64 {
        return @intCast(s.top);
    }

    fn bottomI(s: *const Screen) i64 {
        return @intCast(s.bottom);
    }

    fn setAlt(s: *Screen, on: bool) Allocator.Error!void {
        s.row_epoch +%= 1;
        if (on == s.alt_screen) {
            return;
        }
        if (on) {
            const backup = try s.alloc.create(Screen);
            errdefer s.alloc.destroy(backup);
            backup.* = .{
                .alloc = s.alloc,
                .grid_rows = s.grid_rows,
                .grid_cols = s.grid_cols,
                .cells = s.cells,
                .wrapped = s.wrapped,
                .cur_row = s.cur_row,
                .cur_col = s.cur_col,
                .saved_row = 0,
                .saved_col = 0,
                .visible = true,
                .alt_screen = false,
                .saved_main = null,
                .known = s.known,
                .scrolled_off = s.scrolled_off,
                .top = 0,
                .bottom = s.grid_rows - 1,
            };
            try s.allocGrid(); // the snapshot keeps the main grid
            s.saved_main = backup;
            s.alt_screen = true;
            s.cur_row = 0;
            s.cur_col = 0;
        } else {
            s.alt_screen = false;
            if (s.saved_main) |m| {
                s.saved_main = null;
                // resize() keeps the snapshot at the live geometry
                s.freeGrid();
                s.cells = m.cells;
                s.wrapped = m.wrapped;
                s.known = m.known;
                s.scrolled_off = m.scrolled_off;
                s.cur_row = m.cur_row;
                s.cur_col = m.cur_col;
                s.alloc.destroy(m); // shell only; grid ownership moved to s
            }
        }
    }

    fn applySGR(s: *Screen, nums: []const i64) void {
        if (nums.len == 0) {
            s.cur_attr = Attr{};
            return;
        }
        var i: usize = 0;
        while (i < nums.len) : (i += 1) {
            var n = nums[i];
            if (n < 0) {
                n = 0;
            }
            if (n == 0) {
                s.cur_attr = Attr{};
            } else if (n == 1) {
                s.cur_attr.bold = true;
            } else if (n == 2) {
                s.cur_attr.dim = true;
            } else if (n == 4) {
                s.cur_attr.under = true;
            } else if (n == 7) {
                s.cur_attr.inverse = true;
            } else if (n == 22) {
                s.cur_attr.bold = false;
                s.cur_attr.dim = false;
            } else if (n == 24) {
                s.cur_attr.under = false;
            } else if (n == 27) {
                s.cur_attr.inverse = false;
            } else if (n >= 30 and n <= 37) {
                s.cur_attr.fg = @intCast(n - 30);
                s.cur_attr.has_fg = true;
                s.cur_attr.is_24bit = false;
            } else if (n == 39) {
                s.cur_attr.has_fg = false;
            } else if (n >= 40 and n <= 47) {
                s.cur_attr.bg = @intCast(n - 40);
                s.cur_attr.has_bg = true;
            } else if (n == 49) {
                s.cur_attr.has_bg = false;
            } else if (n >= 90 and n <= 97) {
                s.cur_attr.fg = @intCast(n - 90 + 8);
                s.cur_attr.has_fg = true;
            } else if (n >= 100 and n <= 107) {
                s.cur_attr.bg = @intCast(n - 100 + 8);
                s.cur_attr.has_bg = true;
            } else if (n == 38 or n == 48) {
                // 38;5;n (256) or 38;2;r;g;b (truecolor)
                if (i + 1 < nums.len) {
                    switch (nums[i + 1]) {
                        5 => {
                            if (i + 2 < nums.len) {
                                const v: u32 = @intCast(nums[i + 2]);
                                if (n == 38) {
                                    s.cur_attr.fg = v;
                                    s.cur_attr.has_fg = true;
                                } else {
                                    s.cur_attr.bg = v;
                                    s.cur_attr.has_bg = true;
                                }
                                i += 2;
                            }
                        },
                        2 => {
                            if (i + 4 < nums.len) {
                                const v: u32 = @as(u32, @intCast(nums[i + 2])) << 16 |
                                    @as(u32, @intCast(nums[i + 3])) << 8 |
                                    @as(u32, @intCast(nums[i + 4]));
                                if (n == 38) {
                                    s.cur_attr.fg = v;
                                    s.cur_attr.has_fg = true;
                                } else {
                                    s.cur_attr.bg = v;
                                    s.cur_attr.has_bg = true;
                                }
                                s.cur_attr.is_24bit = true;
                                i += 4;
                            }
                        },
                        else => {},
                    }
                }
            }
        }
    }

    fn lineFeed(s: *Screen) void {
        if (s.cur_row == s.bottom) {
            s.scrollUp();
        } else if (s.cur_row < s.grid_rows - 1) {
            s.cur_row += 1;
            s.wrapped[s.cur_row - 1] = false; // a hard LF starts a fresh logical line
        }
    }

    /// put writes one character at the cursor honoring autowrap.
    fn put(s: *Screen, r: u21) void {
        var w: usize = 1;
        if (runeWidth(r) == 2) {
            w = 2;
        }
        if (s.cur_col + w > s.grid_cols) {
            // autowrap: the logical line continues on the next row
            s.wrapped[s.cur_row] = true;
            if (s.cur_row == s.bottom) {
                s.scrollUp();
            } else if (s.cur_row < s.grid_rows - 1) {
                s.cur_row += 1;
            }
            s.cur_col = 0;
        }
        s.cells[s.cur_row][s.cur_col] = Cell{ .ch = r, .attr = s.cur_attr };
        if (w == 2 and s.cur_col + 1 < s.grid_cols) {
            s.cells[s.cur_row][s.cur_col + 1] = Cell{ .ch = wide_tail };
        }
        s.cur_col += w;
    }

    fn eraseDisplay(s: *Screen, mode: i64) void {
        s.row_epoch +%= 1;
        switch (mode) {
            0 => { // cursor to end
                s.eraseLine(0);
                var r: usize = s.cur_row + 1;
                while (r < s.grid_rows) : (r += 1) {
                    s.clearRow(r);
                }
            },
            1 => { // start to cursor
                var r: usize = 0;
                while (r < s.cur_row) : (r += 1) {
                    s.clearRow(r);
                }
                s.eraseLine(1);
            },
            2, 3 => { // whole screen (3: + scrollback)
                for (0..s.grid_rows) |r| {
                    s.clearRow(r);
                }
                s.known = 0;
                if (mode == 3) s.scrolled_off = false;
            },
            else => {},
        }
    }

    fn eraseLine(s: *Screen, mode: i64) void {
        const row = s.cells[s.cur_row];
        switch (mode) {
            0 => { // cursor to end of line
                var c = s.cur_col;
                while (c < s.grid_cols) : (c += 1) {
                    row[c] = Cell{};
                }
            },
            1 => { // start of line to cursor
                var c: usize = 0;
                while (c <= s.cur_col and c < s.grid_cols) : (c += 1) {
                    row[c] = Cell{};
                }
            },
            2 => {
                for (0..s.grid_cols) |c| {
                    row[c] = Cell{};
                }
            },
            else => return,
        }
        if (mode != 2) {
            s.wrapped[s.cur_row] = false;
        }
    }

    fn clearRow(s: *Screen, r: usize) void {
        for (0..s.grid_cols) |c| {
            s.cells[r][c] = Cell{};
        }
        s.wrapped[r] = false;
    }

    fn scrollUp(s: *Screen) void {
        s.row_epoch +%= 1;
        // shift rows up within the scroll region; the row that falls off the
        // top is reused as the fresh bottom row.
        const fallen = s.cells[s.top];
        var r = s.top;
        while (r < s.bottom) : (r += 1) {
            s.cells[r] = s.cells[r + 1];
            s.wrapped[r] = s.wrapped[r + 1];
        }
        s.cells[s.bottom] = fallen;
        @memset(s.cells[s.bottom], Cell{});
        s.wrapped[s.bottom] = false;
        if (s.top == 0) {
            s.scrolled_off = true;
            s.known -|= 1;
        }
    }

    fn scrollDown(s: *Screen) void {
        s.row_epoch +%= 1;
        const fallen = s.cells[s.bottom];
        var r = s.bottom;
        while (r > s.top) : (r -= 1) {
            s.cells[r] = s.cells[r - 1];
            s.wrapped[r] = s.wrapped[r - 1];
        }
        s.cells[s.top] = fallen;
        @memset(s.cells[s.top], Cell{});
        s.wrapped[s.top] = false;
    }

    fn insertLines(s: *Screen, n_in: i64) Allocator.Error!void {
        s.row_epoch +%= 1;
        if (s.cur_row < s.top or s.cur_row > s.bottom) {
            return;
        }
        const n: usize = @intCast(@min(n_in, s.bottomI() - s.curRowI() + 1));
        if (n == 0) return;
        // capture the n row buffers that the downward shift overwrites
        const fallen = try s.alloc.alloc([]Cell, n);
        defer s.alloc.free(fallen);
        for (0..n) |k| fallen[k] = s.cells[s.bottom - k];
        var r: i64 = s.bottomI();
        while (r >= s.curRowI() + @as(i64, @intCast(n))) : (r -= 1) {
            s.cells[@intCast(r)] = s.cells[@intCast(r - @as(i64, @intCast(n)))];
            s.wrapped[@intCast(r)] = s.wrapped[@intCast(r - @as(i64, @intCast(n)))];
        }
        for (0..n) |k| {
            const idx = s.cur_row + k;
            s.cells[idx] = fallen[k];
            @memset(s.cells[idx], Cell{});
            s.wrapped[idx] = false;
        }
    }

    fn deleteLines(s: *Screen, n_in: i64) Allocator.Error!void {
        s.row_epoch +%= 1;
        if (s.cur_row < s.top or s.cur_row > s.bottom) {
            return;
        }
        const n: usize = @intCast(@min(n_in, s.bottomI() - s.curRowI() + 1));
        if (n == 0) return;
        // capture the n row buffers that the upward shift overwrites
        const fallen = try s.alloc.alloc([]Cell, n);
        defer s.alloc.free(fallen);
        for (0..n) |k| fallen[k] = s.cells[s.cur_row + k];
        var r: usize = s.cur_row;
        while (r + n <= s.bottom) : (r += 1) {
            s.cells[r] = s.cells[r + n];
            s.wrapped[r] = s.wrapped[r + n];
        }
        for (0..n) |k| {
            const idx = s.bottom - n + 1 + k;
            s.cells[idx] = fallen[k];
            @memset(s.cells[idx], Cell{});
            s.wrapped[idx] = false;
        }
    }

    fn deleteChars(s: *Screen, n_in: i64) void {
        const n: usize = @intCast(@max(n_in, 0));
        const row = s.cells[s.cur_row];
        const src_end = @min(s.cur_col + n, s.grid_cols);
        // Go: copy(row[curCol:], row[min(curCol+n, cols):]) — left shift.
        std.mem.copyForwards(u8, std.mem.sliceAsBytes(row[s.cur_col..]), std.mem.sliceAsBytes(row[src_end..]));
        // then blank the last n columns (Go loops from cols-n, guarding c >= 0)
        var c_i: i64 = @as(i64, @intCast(s.grid_cols)) - @as(i64, @intCast(n));
        while (c_i < s.grid_cols) : (c_i += 1) {
            if (c_i >= 0) {
                row[@intCast(c_i)] = Cell{};
            }
        }
        s.wrapped[s.cur_row] = false;
    }

    fn insertChars(s: *Screen, n_in: i64) void {
        const n: usize = @intCast(@max(n_in, 0));
        const row = s.cells[s.cur_row];
        // Go: copy(row[curCol+n:], row[curCol:]) — right shift, backwards copy.
        if (s.cur_col + n < s.grid_cols) {
            std.mem.copyBackwards(
                u8,
                std.mem.sliceAsBytes(row[s.cur_col + n ..]),
                std.mem.sliceAsBytes(row[s.cur_col .. s.grid_cols - n]),
            );
        }
        var c = s.cur_col;
        const stop = @min(s.cur_col + n, s.grid_cols);
        while (c < stop) : (c += 1) {
            row[c] = Cell{};
        }
        s.wrapped[s.cur_row] = false;
    }

    /// RowRange returns the text of row's cells [fromCol, toCol) — built from
    /// the cell grid, so wide chars occupy exactly their cell count and the
    /// caller's column arithmetic stays exact. Caller owns the result.
    ///
    /// KEY: slicing a rendered UTF-8 string by cell index is wrong whenever a
    /// multi-byte char sits before it (the ◆ prompt marker shifted every
    /// extraction by 2 bytes — the original "no suggestions at wide sizes"
    /// bug). Walk the cells instead.
    pub fn rowRange(s: *const Screen, row: usize, from_col: usize, to_col: usize) Allocator.Error![]u8 {
        if (row >= s.grid_rows) {
            return s.alloc.dupe(u8, "");
        }
        const from = @max(from_col, 0);
        const to = @min(to_col, s.grid_cols);
        var b: std.ArrayListUnmanaged(u8) = .empty;
        errdefer b.deinit(s.alloc);
        var c = from;
        while (c < to) : (c += 1) {
            const cell = s.cells[row][c];
            if (cell.ch == wide_tail) continue;
            if (cell.ch == 0) {
                // never-written blank: renders as one blank column only when
                // squeezed between written cells.
                if (c > from and s.cells[row][c - 1].ch != 0 and c + 1 < to and s.cells[row][c + 1].ch != 0) {
                    try b.append(s.alloc, ' ');
                }
                continue;
            }
            var enc: [4]u8 = undefined;
            const n = encodeRune(cell.ch, &enc);
            try b.appendSlice(s.alloc, enc[0..n]);
        }
        return b.toOwnedSlice(s.alloc);
    }

    /// RowText returns row's text up to its last visible cell. Caller owns.
    pub fn rowText(s: *const Screen, row: usize) Allocator.Error![]u8 {
        var last: isize = -1;
        for (0..s.grid_cols) |c| {
            if (s.cells[row][c].ch != 0) {
                last = @intCast(c);
            }
        }
        return s.rowRange(row, 0, @intCast(last + 1));
    }

    /// RowANSI serializes the cells [from, to) of one row with the SGR codes
    /// needed to repaint them verbatim, starting at column from. Caller owns.
    ///
    /// KEY: blanks are erased (ECH) and skipped, never omitted: dropping them
    /// slides the rest of the row left. ECH also keeps the terminal's own
    /// soft-wrap flag, which a whole-line erase clears.
    pub fn rowANSI(s: *const Screen, row: usize, from: usize, to: usize) Allocator.Error![]u8 {
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(s.alloc);
        var last = Attr{};
        var blanks: usize = 0;
        for (s.cells[row][from..@min(to, s.grid_cols)]) |cell| {
            if (cell.ch == wide_tail) continue;
            const restyle = !std.meta.eql(cell.attr, last);
            if (blanks > 0 and (restyle or cell.ch != 0)) {
                try b.print(s.alloc, "\x1b[{d}X\x1b[{d}C", .{ blanks, blanks });
                blanks = 0;
            }
            if (restyle) {
                try sgrFor(s.alloc, &b, cell.attr);
                last = cell.attr;
            }
            if (cell.ch == 0) {
                blanks += 1;
                continue;
            }
            var enc: [4]u8 = undefined;
            const n = encodeRune(cell.ch, &enc);
            try b.appendSlice(s.alloc, enc[0..n]);
        }
        if (blanks > 0) try b.print(s.alloc, "\x1b[{d}X\x1b[{d}C", .{ blanks, blanks });
        if (!std.meta.eql(last, Attr{})) try b.appendSlice(s.alloc, "\x1b[0m");
        return b.toOwnedSlice(s.alloc);
    }

    pub const Span = struct { from: usize, to: usize };

    /// WideSpan widens [from, to) so it never cuts a wide char in half.
    pub fn wideSpan(s: *const Screen, row: usize, from: usize, to: usize) Span {
        const cut_left = s.cellAt(@intCast(row), @intCast(from)).ch == wide_tail;
        const cut_right = s.cellAt(@intCast(row), @intCast(to)).ch == wide_tail;
        return .{ .from = from - @intFromBool(cut_left), .to = to + @intFromBool(cut_right) };
    }
};

fn sgrFor(alloc: Allocator, b: *std.ArrayListUnmanaged(u8), a: Attr) Allocator.Error!void {
    var parts: [7][]const u8 = undefined;
    parts[0] = "0"; // drop the previous cell's attributes first
    var nparts: usize = 1;
    var num_buf: [3][32]u8 = undefined; // indexed by nparts: fg, bg
    if (a.has_fg) {
        if (a.is_24bit) {
            parts[nparts] = std.fmt.bufPrint(&num_buf[nparts], "38;2;{d};{d};{d}", .{
                a.fg >> 16 & 0xff, a.fg >> 8 & 0xff, a.fg & 0xff,
            }) catch unreachable;
        } else {
            parts[nparts] = std.fmt.bufPrint(&num_buf[nparts], "38;5;{d}", .{a.fg}) catch unreachable;
        }
        nparts += 1;
    }
    if (a.has_bg) {
        if (a.is_24bit) {
            parts[nparts] = std.fmt.bufPrint(&num_buf[nparts], "48;2;{d};{d};{d}", .{
                a.bg >> 16 & 0xff, a.bg >> 8 & 0xff, a.bg & 0xff,
            }) catch unreachable;
        } else {
            parts[nparts] = std.fmt.bufPrint(&num_buf[nparts], "48;5;{d}", .{a.bg}) catch unreachable;
        }
        nparts += 1;
    }
    if (a.bold) {
        parts[nparts] = "1";
        nparts += 1;
    }
    if (a.dim) {
        parts[nparts] = "2";
        nparts += 1;
    }
    if (a.under) {
        parts[nparts] = "4";
        nparts += 1;
    }
    if (a.inverse) {
        parts[nparts] = "7";
        nparts += 1;
    }
    try b.appendSlice(alloc, "\x1b[");
    for (parts[0..nparts], 0..) |p, i| {
        if (i > 0) try b.append(alloc, ';');
        try b.appendSlice(alloc, p);
    }
    try b.append(alloc, 'm');
}

fn parseParams(alloc: Allocator, p: []const u8) Allocator.Error![]i64 {
    if (p.len == 0) {
        return &.{};
    }
    var count: usize = 1;
    for (p) |c| {
        if (c == ';') count += 1;
    }
    const out = try alloc.alloc(i64, count);
    var idx: usize = 0;
    var n: i64 = 0;
    var ok = p.len > 0 and p[0] != ';';
    // Go splits on ';'; empty parts yield -1.
    var started = false;
    for (p) |c| {
        if (c == ';') {
            out[idx] = if (ok and started) n else -1;
            idx += 1;
            n = 0;
            ok = true;
            started = false;
            continue;
        }
        started = true;
        if (c < '0' or c > '9') {
            ok = false;
            continue;
        }
        n = n *% 10 +% (c - '0');
    }
    out[idx] = if (ok and started) n else -1;
    return out;
}

fn clamp(v: i64, lo: i64, hi: i64) i64 {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/// clampLo clamps only from below (hi may be degenerate during resize races).
fn clampLo(v: i64, lo: i64) i64 {
    if (v < lo) return lo;
    return v;
}

fn clampIdx(v: i64, lo: i64) usize {
    const c = if (v < lo) lo else v;
    return @intCast(c);
}

fn clampHigh(v: i64, hi: i64) usize {
    const c = if (v > hi) hi else v;
    return @intCast(c);
}

/// encodeRune writes r's UTF-8 bytes into out, substituting U+FFFD for
/// surrogates (matching Go's utf8.EncodeRune). Returns the byte count.
pub fn encodeRune(r: u21, out: *[4]u8) usize {
    const n = std.unicode.utf8Encode(r, out) catch {
        return @intCast(std.unicode.utf8Encode(0xFFFD, out) catch unreachable);
    };
    return @intCast(n);
}

/// decodeRune decodes one UTF-8 scalar; (0, 0) when incomplete and
/// (0xFFFD, 1) for invalid bytes — matching Go's utf8 decoding in range.
pub fn decodeRune(b: []const u8) struct { r: u21, size: usize } {
    const c = b[0];
    var size: usize = undefined;
    if (c < 0x80) {
        return .{ .r = c, .size = 1 };
    }
    if (c & 0xe0 == 0xc0) {
        size = 2;
    } else if (c & 0xf0 == 0xe0) {
        size = 3;
    } else if (c & 0xf8 == 0xf0) {
        size = 4;
    } else {
        return .{ .r = 0xfffd, .size = 1 }; // stray continuation: replacement
    }
    if (b.len < size) {
        return .{ .r = 0, .size = 0 };
    }
    var r: u32 = c & (@as(u8, 0x7f) >> @as(u3, @intCast(size)));
    for (b[1..size]) |cc| {
        if (cc & 0xc0 != 0x80) {
            return .{ .r = 0xfffd, .size = 1 };
        }
        r = (r << 6) | (cc & 0x3f);
    }
    return .{ .r = @intCast(r), .size = size };
}

// ---- rune width (ported from go-runewidth, EastAsian=false path) ----

/// RuneWidth returns the number of cells in r: 0 for nonprint/combining,
/// 2 for East Asian wide/fullwidth, 1 otherwise. See
/// http://www.unicode.org/reports/tr11/
pub fn runeWidth(r: u21) u8 {
    if (r < 0x20) {
        return 0;
    }
    if ((r >= 0x7F and r <= 0x9F) or r == 0xAD) { // nonprint
        return 0;
    }
    if (r < 0x300) {
        return 1;
    }
    if (inTable(r, &combining_table) or inTable(r, &nonprint_table)) {
        return 0;
    }
    if (inTable(r, &doublewidth_table)) {
        return 2;
    }
    return 1;
}

const Interval = struct {
    first: u21,
    last: u21,
};

fn inTable(r: u21, t: []const Interval) bool {
    if (t.len == 0) return false;
    if (r < t[0].first) return false;
    if (r > t[t.len - 1].last) return false;
    var bot: usize = 0;
    var top: usize = t.len - 1;
    while (top >= bot) {
        const mid = (bot + top) >> 1;
        if (t[mid].last < r) {
            bot = mid + 1;
        } else if (t[mid].first > r) {
            if (mid == 0) return false;
            top = mid - 1;
        } else {
            return true;
        }
        if (bot > top) break;
    }
    return false;
}

const nonprint_table = [_]Interval{
    .{ .first = 0x0000, .last = 0x001F }, .{ .first = 0x007F, .last = 0x009F }, .{ .first = 0x00AD, .last = 0x00AD },
    .{ .first = 0x061C, .last = 0x061C }, .{ .first = 0x070F, .last = 0x070F }, .{ .first = 0x180B, .last = 0x180E },
    .{ .first = 0x200B, .last = 0x200F }, .{ .first = 0x2028, .last = 0x202E }, .{ .first = 0x2060, .last = 0x2064 },
    .{ .first = 0x2066, .last = 0x206F }, .{ .first = 0xD800, .last = 0xDFFF }, .{ .first = 0xFEFF, .last = 0xFEFF },
    .{ .first = 0xFFF9, .last = 0xFFFB }, .{ .first = 0xFFFE, .last = 0xFFFF }, .{ .first = 0x13430, .last = 0x1343F },
    .{ .first = 0x1BCA0, .last = 0x1BCA3 }, .{ .first = 0x1D173, .last = 0x1D17A }, .{ .first = 0xE0001, .last = 0xE0001 },
};
// Ported from go-runewidth runewidth_table.go (mattn/go-runewidth, MIT).
const combining_table = [_]Interval{
    .{ .first = 0x300, .last = 0x36f }, .{ .first = 0x483, .last = 0x489 }, .{ .first = 0x591, .last = 0x5bd },
    .{ .first = 0x5bf, .last = 0x5bf }, .{ .first = 0x5c1, .last = 0x5c2 }, .{ .first = 0x5c4, .last = 0x5c5 },
    .{ .first = 0x5c7, .last = 0x5c9 }, .{ .first = 0x610, .last = 0x61a }, .{ .first = 0x64b, .last = 0x65f },
    .{ .first = 0x670, .last = 0x670 }, .{ .first = 0x6d6, .last = 0x6dc }, .{ .first = 0x6df, .last = 0x6e4 },
    .{ .first = 0x6e7, .last = 0x6e8 }, .{ .first = 0x6ea, .last = 0x6ed }, .{ .first = 0x711, .last = 0x711 },
    .{ .first = 0x730, .last = 0x74a }, .{ .first = 0x7a6, .last = 0x7b0 }, .{ .first = 0x7eb, .last = 0x7f3 },
    .{ .first = 0x7fd, .last = 0x7fd }, .{ .first = 0x816, .last = 0x819 }, .{ .first = 0x81b, .last = 0x823 },
    .{ .first = 0x825, .last = 0x827 }, .{ .first = 0x829, .last = 0x82d }, .{ .first = 0x859, .last = 0x85b },
    .{ .first = 0x897, .last = 0x89f }, .{ .first = 0x8ca, .last = 0x8e1 }, .{ .first = 0x8e3, .last = 0x902 },
    .{ .first = 0x93a, .last = 0x93a }, .{ .first = 0x93c, .last = 0x93c }, .{ .first = 0x941, .last = 0x948 },
    .{ .first = 0x94d, .last = 0x94d }, .{ .first = 0x951, .last = 0x957 }, .{ .first = 0x962, .last = 0x963 },
    .{ .first = 0x981, .last = 0x981 }, .{ .first = 0x9bc, .last = 0x9bc }, .{ .first = 0x9c1, .last = 0x9c4 },
    .{ .first = 0x9cd, .last = 0x9cd }, .{ .first = 0x9e2, .last = 0x9e3 }, .{ .first = 0x9fe, .last = 0x9fe },
    .{ .first = 0xa01, .last = 0xa02 }, .{ .first = 0xa3c, .last = 0xa3c }, .{ .first = 0xa41, .last = 0xa42 },
    .{ .first = 0xa47, .last = 0xa48 }, .{ .first = 0xa4b, .last = 0xa4d }, .{ .first = 0xa51, .last = 0xa51 },
    .{ .first = 0xa70, .last = 0xa71 }, .{ .first = 0xa75, .last = 0xa75 }, .{ .first = 0xa81, .last = 0xa82 },
    .{ .first = 0xabc, .last = 0xabc }, .{ .first = 0xac1, .last = 0xac5 }, .{ .first = 0xac7, .last = 0xac8 },
    .{ .first = 0xacd, .last = 0xacd }, .{ .first = 0xae2, .last = 0xae3 }, .{ .first = 0xafa, .last = 0xaff },
    .{ .first = 0xb01, .last = 0xb01 }, .{ .first = 0xb3c, .last = 0xb3c }, .{ .first = 0xb3f, .last = 0xb3f },
    .{ .first = 0xb41, .last = 0xb44 }, .{ .first = 0xb4d, .last = 0xb4d }, .{ .first = 0xb53, .last = 0xb56 },
    .{ .first = 0xb62, .last = 0xb63 }, .{ .first = 0xb82, .last = 0xb82 }, .{ .first = 0xbc0, .last = 0xbc0 },
    .{ .first = 0xbcd, .last = 0xbcd }, .{ .first = 0xc00, .last = 0xc00 }, .{ .first = 0xc04, .last = 0xc04 },
    .{ .first = 0xc3c, .last = 0xc3c }, .{ .first = 0xc3e, .last = 0xc40 }, .{ .first = 0xc46, .last = 0xc48 },
    .{ .first = 0xc4a, .last = 0xc4d }, .{ .first = 0xc55, .last = 0xc56 }, .{ .first = 0xc62, .last = 0xc63 },
    .{ .first = 0xc81, .last = 0xc81 }, .{ .first = 0xcbc, .last = 0xcbc }, .{ .first = 0xcbf, .last = 0xcbf },
    .{ .first = 0xcc6, .last = 0xcc6 }, .{ .first = 0xccc, .last = 0xccd }, .{ .first = 0xce2, .last = 0xce3 },
    .{ .first = 0xd00, .last = 0xd01 }, .{ .first = 0xd3b, .last = 0xd3c }, .{ .first = 0xd41, .last = 0xd44 },
    .{ .first = 0xd4d, .last = 0xd4d }, .{ .first = 0xd62, .last = 0xd63 }, .{ .first = 0xd81, .last = 0xd81 },
    .{ .first = 0xdca, .last = 0xdca }, .{ .first = 0xdd2, .last = 0xdd4 }, .{ .first = 0xdd6, .last = 0xdd6 },
    .{ .first = 0xe31, .last = 0xe31 }, .{ .first = 0xe34, .last = 0xe3a }, .{ .first = 0xe47, .last = 0xe4e },
    .{ .first = 0xeb1, .last = 0xeb1 }, .{ .first = 0xeb4, .last = 0xebc }, .{ .first = 0xec8, .last = 0xece },
    .{ .first = 0xf18, .last = 0xf19 }, .{ .first = 0xf35, .last = 0xf35 }, .{ .first = 0xf37, .last = 0xf37 },
    .{ .first = 0xf39, .last = 0xf39 }, .{ .first = 0xf71, .last = 0xf7e }, .{ .first = 0xf80, .last = 0xf84 },
    .{ .first = 0xf86, .last = 0xf87 }, .{ .first = 0xf8d, .last = 0xf97 }, .{ .first = 0xf99, .last = 0xfbc },
    .{ .first = 0xfc6, .last = 0xfc6 }, .{ .first = 0x102d, .last = 0x1030 }, .{ .first = 0x1032, .last = 0x1037 },
    .{ .first = 0x1039, .last = 0x103a }, .{ .first = 0x103d, .last = 0x103e }, .{ .first = 0x1058, .last = 0x1059 },
    .{ .first = 0x105e, .last = 0x1060 }, .{ .first = 0x1071, .last = 0x1074 }, .{ .first = 0x1082, .last = 0x1082 },
    .{ .first = 0x1085, .last = 0x1086 }, .{ .first = 0x108d, .last = 0x108d }, .{ .first = 0x109d, .last = 0x109d },
    .{ .first = 0x135d, .last = 0x135f }, .{ .first = 0x1712, .last = 0x1714 }, .{ .first = 0x1732, .last = 0x1733 },
    .{ .first = 0x1752, .last = 0x1753 }, .{ .first = 0x1772, .last = 0x1773 }, .{ .first = 0x17b4, .last = 0x17b5 },
    .{ .first = 0x17b7, .last = 0x17bd }, .{ .first = 0x17c6, .last = 0x17c6 }, .{ .first = 0x17c9, .last = 0x17d3 },
    .{ .first = 0x17dd, .last = 0x17dd }, .{ .first = 0x180b, .last = 0x180d }, .{ .first = 0x180f, .last = 0x180f },
    .{ .first = 0x1885, .last = 0x1886 }, .{ .first = 0x18a9, .last = 0x18a9 }, .{ .first = 0x1920, .last = 0x1922 },
    .{ .first = 0x1927, .last = 0x1928 }, .{ .first = 0x1932, .last = 0x1932 }, .{ .first = 0x1939, .last = 0x193b },
    .{ .first = 0x1a17, .last = 0x1a18 }, .{ .first = 0x1a1b, .last = 0x1a1b }, .{ .first = 0x1a56, .last = 0x1a56 },
    .{ .first = 0x1a58, .last = 0x1a5e }, .{ .first = 0x1a60, .last = 0x1a60 }, .{ .first = 0x1a62, .last = 0x1a62 },
    .{ .first = 0x1a65, .last = 0x1a6c }, .{ .first = 0x1a73, .last = 0x1a7c }, .{ .first = 0x1a7f, .last = 0x1a7f },
    .{ .first = 0x1ab0, .last = 0x1af0 }, .{ .first = 0x1b00, .last = 0x1b03 }, .{ .first = 0x1b34, .last = 0x1b34 },
    .{ .first = 0x1b36, .last = 0x1b3a }, .{ .first = 0x1b3c, .last = 0x1b3c }, .{ .first = 0x1b42, .last = 0x1b42 },
    .{ .first = 0x1b6b, .last = 0x1b73 }, .{ .first = 0x1b80, .last = 0x1b81 }, .{ .first = 0x1ba2, .last = 0x1ba5 },
    .{ .first = 0x1ba8, .last = 0x1ba9 }, .{ .first = 0x1bab, .last = 0x1bad }, .{ .first = 0x1be6, .last = 0x1be6 },
    .{ .first = 0x1be8, .last = 0x1be9 }, .{ .first = 0x1bed, .last = 0x1bed }, .{ .first = 0x1bef, .last = 0x1bf1 },
    .{ .first = 0x1c2c, .last = 0x1c33 }, .{ .first = 0x1c36, .last = 0x1c37 }, .{ .first = 0x1cd0, .last = 0x1cd2 },
    .{ .first = 0x1cd4, .last = 0x1ce0 }, .{ .first = 0x1ce2, .last = 0x1ce8 }, .{ .first = 0x1ced, .last = 0x1ced },
    .{ .first = 0x1cf4, .last = 0x1cf4 }, .{ .first = 0x1cf8, .last = 0x1cf9 }, .{ .first = 0x1dc0, .last = 0x1dff },
    .{ .first = 0x20d0, .last = 0x20f0 }, .{ .first = 0x2cef, .last = 0x2cf1 }, .{ .first = 0x2d7f, .last = 0x2d7f },
    .{ .first = 0x2de0, .last = 0x2dff }, .{ .first = 0x302a, .last = 0x302d }, .{ .first = 0x3099, .last = 0x309a },
    .{ .first = 0xa66f, .last = 0xa672 }, .{ .first = 0xa674, .last = 0xa67d }, .{ .first = 0xa69e, .last = 0xa69f },
    .{ .first = 0xa6f0, .last = 0xa6f1 }, .{ .first = 0xa802, .last = 0xa802 }, .{ .first = 0xa806, .last = 0xa806 },
    .{ .first = 0xa80b, .last = 0xa80b }, .{ .first = 0xa825, .last = 0xa826 }, .{ .first = 0xa82c, .last = 0xa82c },
    .{ .first = 0xa8c4, .last = 0xa8c5 }, .{ .first = 0xa8e0, .last = 0xa8f1 }, .{ .first = 0xa8ff, .last = 0xa8ff },
    .{ .first = 0xa926, .last = 0xa92d }, .{ .first = 0xa947, .last = 0xa951 }, .{ .first = 0xa980, .last = 0xa982 },
    .{ .first = 0xa9b3, .last = 0xa9b3 }, .{ .first = 0xa9b6, .last = 0xa9b9 }, .{ .first = 0xa9bc, .last = 0xa9bd },
    .{ .first = 0xa9e5, .last = 0xa9e5 }, .{ .first = 0xaa29, .last = 0xaa2e }, .{ .first = 0xaa31, .last = 0xaa32 },
    .{ .first = 0xaa35, .last = 0xaa36 }, .{ .first = 0xaa43, .last = 0xaa43 }, .{ .first = 0xaa4c, .last = 0xaa4c },
    .{ .first = 0xaa7c, .last = 0xaa7c }, .{ .first = 0xaab0, .last = 0xaab0 }, .{ .first = 0xaab2, .last = 0xaab4 },
    .{ .first = 0xaab7, .last = 0xaab8 }, .{ .first = 0xaabe, .last = 0xaabf }, .{ .first = 0xaac1, .last = 0xaac1 },
    .{ .first = 0xaaec, .last = 0xaaed }, .{ .first = 0xaaf6, .last = 0xaaf6 }, .{ .first = 0xabe5, .last = 0xabe5 },
    .{ .first = 0xabe8, .last = 0xabe8 }, .{ .first = 0xabed, .last = 0xabed }, .{ .first = 0xfb1e, .last = 0xfb1e },
    .{ .first = 0xfe00, .last = 0xfe0f }, .{ .first = 0xfe20, .last = 0xfe2f }, .{ .first = 0x101fd, .last = 0x101fd },
    .{ .first = 0x102e0, .last = 0x102e0 }, .{ .first = 0x10376, .last = 0x1037a }, .{ .first = 0x10a01, .last = 0x10a03 },
    .{ .first = 0x10a05, .last = 0x10a06 }, .{ .first = 0x10a0c, .last = 0x10a0f }, .{ .first = 0x10a38, .last = 0x10a3a },
    .{ .first = 0x10a3f, .last = 0x10a3f }, .{ .first = 0x10ae5, .last = 0x10ae6 }, .{ .first = 0x10d24, .last = 0x10d27 },
    .{ .first = 0x10d69, .last = 0x10d6d }, .{ .first = 0x10eab, .last = 0x10eac }, .{ .first = 0x10ecb, .last = 0x10ecf },
    .{ .first = 0x10ef0, .last = 0x10eff }, .{ .first = 0x10f46, .last = 0x10f50 }, .{ .first = 0x10f82, .last = 0x10f85 },
    .{ .first = 0x11001, .last = 0x11001 }, .{ .first = 0x11038, .last = 0x11046 }, .{ .first = 0x11070, .last = 0x11070 },
    .{ .first = 0x11073, .last = 0x11074 }, .{ .first = 0x1107f, .last = 0x11081 }, .{ .first = 0x110b3, .last = 0x110b6 },
    .{ .first = 0x110b9, .last = 0x110ba }, .{ .first = 0x110c2, .last = 0x110c2 }, .{ .first = 0x11100, .last = 0x11102 },
    .{ .first = 0x11127, .last = 0x1112b }, .{ .first = 0x1112d, .last = 0x11134 }, .{ .first = 0x11173, .last = 0x11173 },
    .{ .first = 0x11180, .last = 0x11181 }, .{ .first = 0x111b6, .last = 0x111be }, .{ .first = 0x111c9, .last = 0x111cc },
    .{ .first = 0x111cf, .last = 0x111cf }, .{ .first = 0x1122f, .last = 0x11231 }, .{ .first = 0x11234, .last = 0x11234 },
    .{ .first = 0x11236, .last = 0x11237 }, .{ .first = 0x1123e, .last = 0x1123e }, .{ .first = 0x11241, .last = 0x11241 },
    .{ .first = 0x112df, .last = 0x112df }, .{ .first = 0x112e3, .last = 0x112ea }, .{ .first = 0x11300, .last = 0x11301 },
    .{ .first = 0x1133b, .last = 0x1133c }, .{ .first = 0x11340, .last = 0x11340 }, .{ .first = 0x11366, .last = 0x1136c },
    .{ .first = 0x11370, .last = 0x11374 }, .{ .first = 0x113bb, .last = 0x113c0 }, .{ .first = 0x113ce, .last = 0x113ce },
    .{ .first = 0x113d0, .last = 0x113d0 }, .{ .first = 0x113d2, .last = 0x113d2 }, .{ .first = 0x113e1, .last = 0x113e2 },
    .{ .first = 0x11438, .last = 0x1143f }, .{ .first = 0x11442, .last = 0x11444 }, .{ .first = 0x11446, .last = 0x11446 },
    .{ .first = 0x1145e, .last = 0x1145e }, .{ .first = 0x114b3, .last = 0x114b8 }, .{ .first = 0x114ba, .last = 0x114ba },
    .{ .first = 0x114bf, .last = 0x114c0 }, .{ .first = 0x114c2, .last = 0x114c3 }, .{ .first = 0x115b2, .last = 0x115b5 },
    .{ .first = 0x115bc, .last = 0x115bd }, .{ .first = 0x115bf, .last = 0x115c0 }, .{ .first = 0x115dc, .last = 0x115dd },
    .{ .first = 0x11633, .last = 0x1163a }, .{ .first = 0x1163d, .last = 0x1163d }, .{ .first = 0x1163f, .last = 0x11640 },
    .{ .first = 0x116ab, .last = 0x116ab }, .{ .first = 0x116ad, .last = 0x116ad }, .{ .first = 0x116b0, .last = 0x116b5 },
    .{ .first = 0x116b7, .last = 0x116b7 }, .{ .first = 0x1171d, .last = 0x1171d }, .{ .first = 0x1171f, .last = 0x1171f },
    .{ .first = 0x11722, .last = 0x11725 }, .{ .first = 0x11727, .last = 0x1172b }, .{ .first = 0x1182f, .last = 0x11837 },
    .{ .first = 0x11839, .last = 0x1183a }, .{ .first = 0x1193b, .last = 0x1193c }, .{ .first = 0x1193e, .last = 0x1193e },
    .{ .first = 0x11943, .last = 0x11943 }, .{ .first = 0x119d4, .last = 0x119d7 }, .{ .first = 0x119da, .last = 0x119db },
    .{ .first = 0x119e0, .last = 0x119e0 }, .{ .first = 0x11a01, .last = 0x11a0a }, .{ .first = 0x11a33, .last = 0x11a38 },
    .{ .first = 0x11a3b, .last = 0x11a3e }, .{ .first = 0x11a47, .last = 0x11a47 }, .{ .first = 0x11a51, .last = 0x11a56 },
    .{ .first = 0x11a59, .last = 0x11a5b }, .{ .first = 0x11a8a, .last = 0x11a96 }, .{ .first = 0x11a98, .last = 0x11a99 },
    .{ .first = 0x11b60, .last = 0x11b60 }, .{ .first = 0x11b62, .last = 0x11b64 }, .{ .first = 0x11b66, .last = 0x11b66 },
    .{ .first = 0x11c30, .last = 0x11c36 }, .{ .first = 0x11c38, .last = 0x11c3d }, .{ .first = 0x11c3f, .last = 0x11c3f },
    .{ .first = 0x11c92, .last = 0x11ca7 }, .{ .first = 0x11caa, .last = 0x11cb0 }, .{ .first = 0x11cb2, .last = 0x11cb3 },
    .{ .first = 0x11cb5, .last = 0x11cb6 }, .{ .first = 0x11d31, .last = 0x11d36 }, .{ .first = 0x11d3a, .last = 0x11d3a },
    .{ .first = 0x11d3c, .last = 0x11d3d }, .{ .first = 0x11d3f, .last = 0x11d45 }, .{ .first = 0x11d47, .last = 0x11d47 },
    .{ .first = 0x11d90, .last = 0x11d91 }, .{ .first = 0x11d95, .last = 0x11d95 }, .{ .first = 0x11d97, .last = 0x11d97 },
    .{ .first = 0x11df0, .last = 0x11df0 }, .{ .first = 0x11ef3, .last = 0x11ef4 }, .{ .first = 0x11f00, .last = 0x11f01 },
    .{ .first = 0x11f36, .last = 0x11f3a }, .{ .first = 0x11f40, .last = 0x11f40 }, .{ .first = 0x11f42, .last = 0x11f42 },
    .{ .first = 0x11f5a, .last = 0x11f5a }, .{ .first = 0x13440, .last = 0x13440 }, .{ .first = 0x13447, .last = 0x13455 },
    .{ .first = 0x1611e, .last = 0x16129 }, .{ .first = 0x1612d, .last = 0x1612f }, .{ .first = 0x16af0, .last = 0x16af4 },
    .{ .first = 0x16b30, .last = 0x16b36 }, .{ .first = 0x16f4f, .last = 0x16f4f }, .{ .first = 0x16f8f, .last = 0x16f92 },
    .{ .first = 0x16fe4, .last = 0x16fe4 }, .{ .first = 0x1bc9d, .last = 0x1bc9e }, .{ .first = 0x1cf00, .last = 0x1cf2d },
    .{ .first = 0x1cf30, .last = 0x1cf46 }, .{ .first = 0x1d127, .last = 0x1d128 }, .{ .first = 0x1d167, .last = 0x1d169 },
    .{ .first = 0x1d17b, .last = 0x1d182 }, .{ .first = 0x1d185, .last = 0x1d18b }, .{ .first = 0x1d1aa, .last = 0x1d1ad },
    .{ .first = 0x1d242, .last = 0x1d244 }, .{ .first = 0x1d25b, .last = 0x1d25c }, .{ .first = 0x1da00, .last = 0x1da36 },
    .{ .first = 0x1da3b, .last = 0x1da6c }, .{ .first = 0x1da75, .last = 0x1da75 }, .{ .first = 0x1da84, .last = 0x1da84 },
    .{ .first = 0x1da9b, .last = 0x1da9f }, .{ .first = 0x1daa1, .last = 0x1daaf }, .{ .first = 0x1e000, .last = 0x1e006 },
    .{ .first = 0x1e008, .last = 0x1e018 }, .{ .first = 0x1e01b, .last = 0x1e021 }, .{ .first = 0x1e023, .last = 0x1e024 },
    .{ .first = 0x1e026, .last = 0x1e02a }, .{ .first = 0x1e08f, .last = 0x1e08f }, .{ .first = 0x1e130, .last = 0x1e136 },
    .{ .first = 0x1e2ae, .last = 0x1e2ae }, .{ .first = 0x1e2ec, .last = 0x1e2ef }, .{ .first = 0x1e4ec, .last = 0x1e4ef },
    .{ .first = 0x1e5ee, .last = 0x1e5ef }, .{ .first = 0x1e6e3, .last = 0x1e6e3 }, .{ .first = 0x1e6e6, .last = 0x1e6e6 },
    .{ .first = 0x1e6ee, .last = 0x1e6ef }, .{ .first = 0x1e6f5, .last = 0x1e6f5 }, .{ .first = 0x1e8d0, .last = 0x1e8d6 },
    .{ .first = 0x1e944, .last = 0x1e94a }, .{ .first = 0xe0100, .last = 0xe01ef },
};

const doublewidth_table = [_]Interval{
    .{ .first = 0x1100, .last = 0x115f }, .{ .first = 0x231a, .last = 0x231b }, .{ .first = 0x2329, .last = 0x232a },
    .{ .first = 0x23e9, .last = 0x23ec }, .{ .first = 0x23f0, .last = 0x23f0 }, .{ .first = 0x23f3, .last = 0x23f3 },
    .{ .first = 0x25fd, .last = 0x25fe }, .{ .first = 0x2614, .last = 0x2615 }, .{ .first = 0x2630, .last = 0x2637 },
    .{ .first = 0x2648, .last = 0x2653 }, .{ .first = 0x267f, .last = 0x267f }, .{ .first = 0x268a, .last = 0x268f },
    .{ .first = 0x2693, .last = 0x2693 }, .{ .first = 0x26a1, .last = 0x26a1 }, .{ .first = 0x26aa, .last = 0x26ab },
    .{ .first = 0x26bd, .last = 0x26be }, .{ .first = 0x26c4, .last = 0x26c5 }, .{ .first = 0x26ce, .last = 0x26ce },
    .{ .first = 0x26d4, .last = 0x26d4 }, .{ .first = 0x26ea, .last = 0x26ea }, .{ .first = 0x26f2, .last = 0x26f3 },
    .{ .first = 0x26f5, .last = 0x26f5 }, .{ .first = 0x26fa, .last = 0x26fa }, .{ .first = 0x26fd, .last = 0x26fd },
    .{ .first = 0x2705, .last = 0x2705 }, .{ .first = 0x270a, .last = 0x270b }, .{ .first = 0x2728, .last = 0x2728 },
    .{ .first = 0x274c, .last = 0x274c }, .{ .first = 0x274e, .last = 0x274e }, .{ .first = 0x2753, .last = 0x2755 },
    .{ .first = 0x2757, .last = 0x2757 }, .{ .first = 0x2795, .last = 0x2797 }, .{ .first = 0x27b0, .last = 0x27b0 },
    .{ .first = 0x27bf, .last = 0x27bf }, .{ .first = 0x2b1b, .last = 0x2b1c }, .{ .first = 0x2b50, .last = 0x2b50 },
    .{ .first = 0x2b55, .last = 0x2b55 }, .{ .first = 0x2e80, .last = 0x2e99 }, .{ .first = 0x2e9b, .last = 0x2ef3 },
    .{ .first = 0x2f00, .last = 0x2fd5 }, .{ .first = 0x2ff0, .last = 0x303e }, .{ .first = 0x3041, .last = 0x3096 },
    .{ .first = 0x3099, .last = 0x30ff }, .{ .first = 0x3105, .last = 0x312f }, .{ .first = 0x3131, .last = 0x318e },
    .{ .first = 0x3190, .last = 0x31e5 }, .{ .first = 0x31ef, .last = 0x321e }, .{ .first = 0x3220, .last = 0x3247 },
    .{ .first = 0x3250, .last = 0xa48c }, .{ .first = 0xa490, .last = 0xa4c6 }, .{ .first = 0xa960, .last = 0xa97c },
    .{ .first = 0xac00, .last = 0xd7a3 }, .{ .first = 0xf900, .last = 0xfaff }, .{ .first = 0xfe10, .last = 0xfe19 },
    .{ .first = 0xfe30, .last = 0xfe52 }, .{ .first = 0xfe54, .last = 0xfe66 }, .{ .first = 0xfe68, .last = 0xfe6b },
    .{ .first = 0xff01, .last = 0xff60 }, .{ .first = 0xffe0, .last = 0xffe6 }, .{ .first = 0x16fe0, .last = 0x16fe4 },
    .{ .first = 0x16ff0, .last = 0x16ff6 }, .{ .first = 0x17000, .last = 0x18cda }, .{ .first = 0x18cff, .last = 0x18d20 },
    .{ .first = 0x18d80, .last = 0x18df2 }, .{ .first = 0x18e00, .last = 0x19191 }, .{ .first = 0x191a0, .last = 0x191d2 },
    .{ .first = 0x1aff0, .last = 0x1aff3 }, .{ .first = 0x1aff5, .last = 0x1affb }, .{ .first = 0x1affd, .last = 0x1affe },
    .{ .first = 0x1b000, .last = 0x1b128 }, .{ .first = 0x1b132, .last = 0x1b132 }, .{ .first = 0x1b150, .last = 0x1b152 },
    .{ .first = 0x1b155, .last = 0x1b155 }, .{ .first = 0x1b164, .last = 0x1b168 }, .{ .first = 0x1b170, .last = 0x1b2fb },
    .{ .first = 0x1d300, .last = 0x1d356 }, .{ .first = 0x1d360, .last = 0x1d376 }, .{ .first = 0x1f004, .last = 0x1f004 },
    .{ .first = 0x1f0cf, .last = 0x1f0cf }, .{ .first = 0x1f18e, .last = 0x1f18e }, .{ .first = 0x1f191, .last = 0x1f19a },
    .{ .first = 0x1f1ae, .last = 0x1f1ae }, .{ .first = 0x1f200, .last = 0x1f202 }, .{ .first = 0x1f210, .last = 0x1f23b },
    .{ .first = 0x1f240, .last = 0x1f248 }, .{ .first = 0x1f250, .last = 0x1f251 }, .{ .first = 0x1f260, .last = 0x1f265 },
    .{ .first = 0x1f300, .last = 0x1f320 }, .{ .first = 0x1f32d, .last = 0x1f335 }, .{ .first = 0x1f337, .last = 0x1f37c },
    .{ .first = 0x1f37e, .last = 0x1f393 }, .{ .first = 0x1f3a0, .last = 0x1f3ca }, .{ .first = 0x1f3cf, .last = 0x1f3d3 },
    .{ .first = 0x1f3e0, .last = 0x1f3f0 }, .{ .first = 0x1f3f4, .last = 0x1f3f4 }, .{ .first = 0x1f3f8, .last = 0x1f43e },
    .{ .first = 0x1f440, .last = 0x1f440 }, .{ .first = 0x1f442, .last = 0x1f4fc }, .{ .first = 0x1f4ff, .last = 0x1f53d },
    .{ .first = 0x1f54b, .last = 0x1f54e }, .{ .first = 0x1f550, .last = 0x1f567 }, .{ .first = 0x1f57a, .last = 0x1f57a },
    .{ .first = 0x1f595, .last = 0x1f596 }, .{ .first = 0x1f5a4, .last = 0x1f5a4 }, .{ .first = 0x1f5fb, .last = 0x1f64f },
    .{ .first = 0x1f680, .last = 0x1f6c5 }, .{ .first = 0x1f6cc, .last = 0x1f6cc }, .{ .first = 0x1f6d0, .last = 0x1f6d2 },
    .{ .first = 0x1f6d5, .last = 0x1f6d9 }, .{ .first = 0x1f6dc, .last = 0x1f6df }, .{ .first = 0x1f6eb, .last = 0x1f6ec },
    .{ .first = 0x1f6f4, .last = 0x1f6fc }, .{ .first = 0x1f7da, .last = 0x1f7da }, .{ .first = 0x1f7e0, .last = 0x1f7eb },
    .{ .first = 0x1f7f0, .last = 0x1f7f0 }, .{ .first = 0x1f90c, .last = 0x1f93a }, .{ .first = 0x1f93c, .last = 0x1f945 },
    .{ .first = 0x1f947, .last = 0x1f9ff }, .{ .first = 0x1fa70, .last = 0x1fa7c }, .{ .first = 0x1fa80, .last = 0x1fac6 },
    .{ .first = 0x1fac8, .last = 0x1fac8 }, .{ .first = 0x1facc, .last = 0x1fadd }, .{ .first = 0x1fadf, .last = 0x1faeb },
    .{ .first = 0x1faef, .last = 0x1fafa }, .{ .first = 0x20000, .last = 0x2fffd }, .{ .first = 0x30000, .last = 0x3fffd },
};
