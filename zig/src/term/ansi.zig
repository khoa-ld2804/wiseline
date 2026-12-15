//! Port of internal/term/ansi.go — ANSI constants, the OSC 6973 scanner and
//! the printable sanitizer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vt = @import("vt.zig");

// ANSI constants shared by the tracker and the renderer.
pub const osc_number = "6973";

pub const cursor_hide = "\x1b[?25l";
pub const cursor_show = "\x1b[?25h";
pub const reset = "\x1b[0m";
pub const grey_fg = "\x1b[38;5;8m";
pub const erase_line_right = "\x1b[K";
pub const save_cursor = "\x1b7"; // DECSC — used for ghost text
pub const restore_cursor = "\x1b8"; // DECRC
pub const sco_save = "\x1b[s"; // SCO save — used for popups (upstream parity)
pub const sco_restore = "\x1b[u";

/// Event is one OSC 6973 marker extracted from the PTY stream.
///
/// `cwd` borrows scanner-owned memory (the raw payload for CWDRAW, an
/// arena allocation for CWD;): it stays valid until the next call to
/// `Scanner.scanOrdered` on the same scanner.
pub const Event = struct {
    kind: u8, // 'S' prompt start, 'E' prompt end, 'C' cwd
    cwd: []const u8 = "",
};

/// OffsetEvent is an event anchored at a byte offset of the cleaned stream.
pub const OffsetEvent = struct {
    offset: usize,
    event: Event,
};

/// Scanner strips OSC 6973 sequences from the PTY byte stream and reports
/// them as events at their original byte offsets, so the tracker can apply
/// them in order relative to the surrounding screen paint.
///
/// KEY: our markers must never reach the real terminal or the vt parser —
/// a terminal that does not know OSC 6973 would print it as garbage.
pub const Scanner = struct {
    alloc: Allocator,
    /// Per-call allocations (unescaped CWD payloads). Reset on every scan.
    arena: std.heap.ArenaAllocator,
    /// Trailing partial marker stashed until the next chunk.
    stash: std.ArrayListUnmanaged(u8) = .empty,
    /// Cleaned output; valid until the next scanOrdered call.
    out_buf: std.ArrayListUnmanaged(u8) = .empty,
    events: std.ArrayListUnmanaged(OffsetEvent) = .empty,

    pub const Result = struct {
        /// Cleaned bytes; borrowed from the scanner until the next call.
        bytes: []const u8,
        events: []const OffsetEvent,
    };

    pub fn init(alloc: Allocator) Scanner {
        return .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(sc: *Scanner) void {
        sc.stash.deinit(sc.alloc);
        sc.out_buf.deinit(sc.alloc);
        sc.events.deinit(sc.alloc);
        sc.arena.deinit();
        sc.* = undefined;
    }

    /// ScanOrdered processes one chunk; the cleaned bytes keep the original
    /// offsets of every event relative to the returned slice.
    /// The returned slices are borrowed: valid until the next scanOrdered.
    pub fn scanOrdered(sc: *Scanner, input: []const u8) Allocator.Error!Result {
        _ = sc.arena.reset(.retain_capacity);
        sc.out_buf.clearRetainingCapacity();
        sc.events.clearRetainingCapacity();

        var buf: []const u8 = input;
        var buf_is_stash = false;
        if (sc.stash.items.len > 0) {
            try sc.stash.appendSlice(sc.alloc, input);
            buf = sc.stash.items;
            buf_is_stash = true;
        }
        const needle = "\x1b]6973;";
        var i: usize = 0;
        while (i < buf.len) {
            const rest = buf[i..];
            const at = std.mem.indexOf(u8, rest, needle) orelse {
                try sc.out_buf.appendSlice(sc.alloc, rest);
                try sc.holdTail(needle);
                break;
            };
            try sc.out_buf.appendSlice(sc.alloc, rest[0..at]);
            const payload = rest[at + needle.len ..];
            const parsed = try sc.parsePayload(payload);
            if (parsed.end == 0) {
                // Unterminated: stash the whole tail for the next chunk.
                if (buf_is_stash) {
                    // rest already lives in the stash buffer; shift it to the front.
                    std.mem.copyForwards(u8, sc.stash.items[0..rest.len], rest);
                    sc.stash.shrinkRetainingCapacity(rest.len);
                } else {
                    sc.stash.clearRetainingCapacity();
                    try sc.stash.appendSlice(sc.alloc, rest);
                }
                return .{ .bytes = sc.out_buf.items, .events = sc.events.items };
            }
            if (parsed.ev) |ev| {
                try sc.events.append(sc.alloc, .{ .offset = sc.out_buf.items.len, .event = ev });
            }
            i += at + needle.len + parsed.end;
        }
        return .{ .bytes = sc.out_buf.items, .events = sc.events.items };
    }

    /// holdTail stashes a trailing partial-marker suffix into sc.stash,
    /// removing it from the cleaned output.
    fn holdTail(sc: *Scanner, needle: []const u8) Allocator.Error!void {
        const b = sc.out_buf.items;
        const max = @min(needle.len, b.len);
        var keep = max;
        while (keep > 0) : (keep -= 1) {
            if (std.mem.startsWith(u8, needle, b[b.len - keep ..])) {
                sc.stash.clearRetainingCapacity();
                try sc.stash.appendSlice(sc.alloc, b[b.len - keep ..]);
                sc.out_buf.shrinkRetainingCapacity(b.len - keep);
                return;
            }
        }
    }

    const Parsed = struct {
        /// Consumed length including the terminator; 0 = unterminated.
        end: usize = 0,
        ev: ?Event = null,
    };

    /// parsePayload finds the terminator (BEL or ESC \) and decodes the event.
    fn parsePayload(sc: *Scanner, p: []const u8) Allocator.Error!Parsed {
        for (p, 0..) |c, i| {
            if (c == 0x07) {
                return .{ .end = i + 1, .ev = try sc.decodeEvent(p[0..i]) };
            }
            if (c == 0x1b) {
                if (i + 1 < p.len and p[i + 1] == '\\') {
                    return .{ .end = i + 2, .ev = try sc.decodeEvent(p[0..i]) };
                }
                return .{}; // ESC that is not ST: unterminated
            }
        }
        return .{};
    }

    fn decodeEvent(sc: *Scanner, payload: []const u8) Allocator.Error!?Event {
        if (std.mem.eql(u8, payload, "PS")) return .{ .kind = 'S' };
        if (std.mem.eql(u8, payload, "PE")) return .{ .kind = 'E' };
        if (std.mem.startsWith(u8, payload, "CWD;")) {
            return .{ .kind = 'C', .cwd = try unescapeOSC(sc.arena.allocator(), payload[4..]) };
        }
        if (std.mem.startsWith(u8, payload, "CWDRAW;")) {
            return .{ .kind = 'C', .cwd = payload[7..] };
        }
        return null;
    }
};

/// unescapeOSC applies the OSC 6973 backslash escapes. A doubled backslash
/// maps to itself (Go's NewReplacer lists it first, identity); \x3b, \x1b,
/// \x07 and \x0a decode to the raw bytes. Caller owns the result.
pub fn unescapeOSC(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(alloc);
    try b.ensureTotalCapacity(alloc, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            if (s[i + 1] == '\\') {
                try b.appendSlice(alloc, "\\\\");
                i += 2;
                continue;
            }
            if (i + 4 <= s.len and s[i + 1] == 'x') {
                const val: ?u8 = if (std.mem.eql(u8, s[i + 2 .. i + 4], "3b"))
                    ';'
                else if (std.mem.eql(u8, s[i + 2 .. i + 4], "1b"))
                    0x1b
                else if (std.mem.eql(u8, s[i + 2 .. i + 4], "07"))
                    0x07
                else if (std.mem.eql(u8, s[i + 2 .. i + 4], "0a"))
                    '\n'
                else
                    null;
                if (val) |v| {
                    try b.append(alloc, v);
                    i += 4;
                    continue;
                }
            }
        }
        try b.append(alloc, s[i]);
        i += 1;
    }
    return b.toOwnedSlice(alloc);
}

/// Printable replaces every control character with '?' (one cell wide) so a
/// malicious generator can never smuggle escape sequences into the UI.
/// Caller owns the result.
pub fn printable(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(alloc);
    try b.ensureTotalCapacity(alloc, s.len);
    var i: usize = 0;
    while (i < s.len) {
        // Go's `for _, r := range s` yields U+FFFD consuming 1 byte per
        // invalid byte; decodeRune matches that behavior.
        const d = vt.decodeRune(s[i..]);
        const r: u21 = if (d.size == 0) 0xfffd else d.r;
        const adv: usize = if (d.size == 0) 1 else d.size;
        if (r < 0x20 or r == 0x7f or (r >= 0x80 and r < 0xa0)) {
            try b.append(alloc, '?');
        } else {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(r, &enc) catch blk: {
                // Surrogate halves cannot be encoded; Go would have decoded
                // them as U+FFFD already, so this is unreachable in practice.
                enc[0] = '?';
                break :blk 1;
            };
            try b.appendSlice(alloc, enc[0..n]);
        }
        i += adv;
    }
    return b.toOwnedSlice(alloc);
}

test "unescapeOSC decodes known escapes" {
    const alloc = std.testing.allocator;
    const got = try unescapeOSC(alloc, "a\\x3bb\\x1bc\\x07d\\x0ae\\\\f\\g");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("a;b\x1bc\x07d\ne\\\\f\\g", got);
}

test "printable masks control characters" {
    const alloc = std.testing.allocator;
    const got = try printable(alloc, "ok\x01\x1b[2J\x7f\xc2\x9done");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("ok??[2J??one", got);
}

test "printable passes through wide runes" {
    const alloc = std.testing.allocator;
    const got = try printable(alloc, "中\u{feff}x");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("中\u{feff}x", got);
}
