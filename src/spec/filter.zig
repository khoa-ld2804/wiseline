//! Name filtering — port of internal/spec/filter.go.

const std = @import("std");
const model = @import("model.zig");

/// Matches reports whether candidate passes the strategy's filter for query.
///
/// KEY: all matching is case-insensitive, flags included — typing -c surfaces
/// both -C and -c as distinct options (upstream-verified behavior).
pub fn matches(strategy: model.FilterStrategy, candidate: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    return switch (strategy) {
        // Upstream's "fuzzy" is really case-insensitive contains.
        .fuzzy => ciContains(candidate, query),
        else => ciStartsWith(candidate, query), // default | prefix
    };
}

/// Lowercasing: ASCII only. Go's strings.ToLower folds full Unicode; the
/// spec corpus (command/option names, user queries for those names) is
/// ASCII for every fold that matters, so the ASCII pass covers parity.
/// DEVIATION: non-ASCII code points compare byte-exact.

/// Lowercases `s` into `buf`, or returns false if it does not fit.
fn lowerInto(buf: []u8, s: []const u8) ?[]const u8 {
    if (s.len > buf.len) return null;
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..s.len];
}

var lower_buf_a: [512]u8 = undefined;
var lower_buf_b: [512]u8 = undefined;

/// ciStartsWith is a prefix match of the lowercased strings.
pub fn ciStartsWith(s: []const u8, prefix: []const u8) bool {
    const l = lowerInto(&lower_buf_a, s) orelse {
        // fall back to chunked comparison below
        return lowerHasPrefixSlow(s, prefix);
    };
    const p = lowerInto(&lower_buf_b, prefix) orelse return lowerHasPrefixSlow(s, prefix);
    return std.mem.startsWith(u8, l, p);
}

/// Contains on lowercased strings (fuzzy strategy).
pub fn ciContains(s: []const u8, needle: []const u8) bool {
    const l = lowerInto(&lower_buf_a, s) orelse return lowerContainsSlow(s, needle);
    const n = lowerInto(&lower_buf_b, needle) orelse return lowerContainsSlow(s, needle);
    return std.mem.indexOf(u8, l, n) != null;
}

fn lowerHasPrefixSlow(s: []const u8, prefix: []const u8) bool {
    if (prefix.len > s.len) return false;
    for (prefix, 0..) |pc, i| {
        if (std.ascii.toLower(s[i]) != std.ascii.toLower(pc)) return false;
    }
    return true;
}

fn lowerContainsSlow(s: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > s.len) return false;
    var i: usize = 0;
    while (i + needle.len <= s.len) : (i += 1) {
        if (lowerHasPrefixSlow(s[i..], needle)) return true;
    }
    return false;
}

/// PickPrimary chooses which of a candidate's names to show.
///
/// KEY: with a partial typed, upstream picks the FIRST alias that prefix-
/// matches (ls - with [-a, --attach] picks -a); with no partial (trailing
/// space) it picks the LONGEST name ([-p, --paginate] → --paginate).
pub fn pickPrimary(names: []const []const u8, partial: []const u8) ?[]const u8 {
    if (names.len == 0) return null;
    if (partial.len == 0) {
        var longest = names[0];
        for (names[1..]) |n| {
            if (n.len > longest.len) longest = n;
        }
        return longest;
    }
    for (names) |n| {
        if (ciStartsWith(n, partial)) return n;
    }
    return null;
}

/// NameEq compares an accepted token against a declared option name;
/// trailing `=` on either side is tolerated (--opt=PLACEHOLDER normalization).
pub fn nameEq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or
        std.mem.eql(u8, trimEqSuffix(a), b) or
        std.mem.eql(u8, trimEqSuffix(b), a);
}

fn trimEqSuffix(s: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, "=")) return s[0 .. s.len - 1];
    return s;
}

/// Counts how many times name appears among typed option tokens.
pub fn countAccepted(accepted: []const []const u8, name: []const u8) usize {
    var n: usize = 0;
    for (accepted) |a| {
        if (nameEq(a, name)) n += 1;
    }
    return n;
}

/// OptionSatisfied: has the option *named* `wanted` been supplied, under any
/// of its aliases? exclusiveOn/dependsOn name options by one name but the
/// user may have typed a different alias for the same option.
pub fn optionSatisfied(opts: []const *model.Opt, accepted: []const []const u8, wanted: []const u8) bool {
    for (accepted) |a| {
        if (nameEq(a, wanted)) return true;
    }
    var target: ?*model.Opt = null;
    for (opts) |o| {
        for (o.names) |n| {
            if (nameEq(n, wanted)) {
                target = o;
                break;
            }
        }
        if (target != null) break;
    }
    const t = target orelse return false;
    for (t.names) |n| {
        for (accepted) |a| {
            if (nameEq(a, n)) return true;
        }
    }
    return false;
}

/// CITail is the remainder of name after partial, matched case-insensitively.
/// Filtering is case-insensitive, so the ghost must be too — git CH gets a
/// checkout tail. Slices by chars, not bytes, so a case fold that changes
/// byte length cannot split a char boundary.
pub fn ciTail(alloc: std.mem.Allocator, name: []const u8, partial: []const u8) !?[]const u8 {
    const name_offs = try runeOffsets(alloc, name);
    const n_runes = try countRunes(alloc, partial);
    const name_runes = name_offs.len - 1;
    const head_end = @min(n_runes, name_runes);
    const head = name[name_offs[0]..name_offs[head_end]];
    if (head_end != n_runes or !lowerEq(head, partial)) return null;
    if (head_end == name_runes) return null; // tail == ""
    return name[name_offs[head_end]..];
}

fn lowerEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) {
        // byte-length mismatch cannot happen for the folds we support
        // (ASCII lowering is byte-length preserving) unless the strings
        // genuinely differ in length.
        return false;
    }
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn runeOffsets(alloc: std.mem.Allocator, s: []const u8) ![]const usize {
    var offs = try alloc.alloc(usize, s.len + 1);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        offs[n] = i;
        n += 1;
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + len <= s.len) len else 1;
    }
    offs[n] = s.len;
    return offs[0 .. n + 1];
}

fn countRunes(alloc: std.mem.Allocator, s: []const u8) !usize {
    const offs = try runeOffsets(alloc, s);
    return offs.len - 1;
}

test "matches strategies" {
    const t = std.testing;
    try t.expect(matches(.default, "checkout", ""));
    try t.expect(matches(.default, "checkout", "ch"));
    try t.expect(matches(.default, "Checkout", "ch"));
    try t.expect(!matches(.default, "checkout", "ut"));
    try t.expect(matches(.fuzzy, "checkout", "ut"));
    try t.expect(matches(.fuzzy, "Checkout", "UT"));
    try t.expect(matches(.prefix, "--COLOR", "--col"));
    try t.expect(!matches(.prefix, "--color", "-C"));
    try t.expect(matches(.default, "--color", "--COL")); // default == prefix
}

test "pick primary" {
    const t = std.testing;
    try t.expectEqualStrings("--paginate", pickPrimary(&.{ "-p", "--paginate" }, "").?);
    try t.expectEqualStrings("-a", pickPrimary(&.{ "-a", "--attach" }, "-").?);
    try t.expectEqualStrings("--attach", pickPrimary(&.{ "-a", "--attach" }, "--").?);
    try t.expect(pickPrimary(&.{}, "") == null);
    try t.expectEqualStrings("checkout", pickPrimary(&.{ "checkout", "CHECK" }, "ch").?);
}

test "name eq / count / satisfied" {
    const t = std.testing;
    try t.expect(nameEq("--opt", "--opt"));
    try t.expect(nameEq("--opt=", "--opt"));
    try t.expect(nameEq("--opt", "--opt="));
    try t.expect(!nameEq("--opt", "--other"));
    try t.expectEqual(@as(usize, 2), countAccepted(&.{ "--opt", "--opt=", "--x" }, "--opt"));

    const o1 = model.Opt{ .names = &.{ "-f", "--force" } };
    const o2 = model.Opt{ .names = &.{"--other"} };
    var o1_mut = o1;
    var o2_mut = o2;
    const opts = [_]*model.Opt{ &o1_mut, &o2_mut };
    try t.expect(optionSatisfied(&opts, &.{"--force"}, "-f"));
    try t.expect(optionSatisfied(&opts, &.{"-f"}, "--force"));
    try t.expect(optionSatisfied(&opts, &.{"--other"}, "--other"));
    try t.expect(!optionSatisfied(&opts, &.{"--x"}, "--force"));
}

test "ci tail" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("eckout", (try ciTail(a, "checkout", "ch")).?);
    try t.expectEqualStrings("ECKOUT", (try ciTail(a, "CHECKOUT", "ch")).?);
    try t.expectEqualStrings("eckout", (try ciTail(a, "checkout", "CH")).?);
    try t.expect((try ciTail(a, "checkout", "xc")) == null);
    try t.expect((try ciTail(a, "checkout", "checkout")) == null); // empty tail
    try t.expect((try ciTail(a, "ch", "checkout")) == null);
    // multi-byte rune boundary: emoji tail never split mid-char
    try t.expectEqualStrings("😀x", (try ciTail(a, "ab😀x", "ab")).?);
    try t.expect((try ciTail(a, "ab😀x", "ab😀")) != null);
}
