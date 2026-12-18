//! Config — port of internal/config/config.go (defaults, structure, key
//! bindings, re-entry guard, load-over-defaults).
//!
//! FILE FORMAT LIMITATION: Go reads TOML via BurntSushi. Zig 0.17 has no
//! std TOML parser and this port deliberately does not ship one — the
//! loader understands only a trivial `key = "value"` line format (blank
//! lines and # comments skipped; `[bindings]` section header routes keys
//! into the binding map; quoted or bare string values, ints, true/false).
//! Full TOML (tables, arrays, multiline strings) is NOT supported; an
//! unparseable file is skipped like Go's (warn + defaults).
//!
//! STRING LIFETIME: `load` dupes every parsed string into `arena` — pass
//! an allocator that outlives the returned Config (the session arena).

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const c = std.c;

/// KeyBinding is one configurable UI key.
pub const KeyBinding = struct {
    key: []const u8 = "",
    shift: bool = false,
    control: bool = false,

    /// Matches compares a raw key byte sequence against the binding.
    /// Named keys accept both CSI and SS3 forms; escape matches the exact
    /// lone ESC.
    ///
    /// Direct port of Go KeyBinding.Matches, quirks included: the
    /// configured key must equal-fold the CANONICAL name ("down"/"up"/
    /// "tab"/...) — a custom key like "ctrl-j" never matches, matching Go
    /// (the EqualFold gate blocks the default arm for non-canonical keys).
    pub fn matches(b: KeyBinding, name: []const u8, kb: []const u8) bool {
        if (b.key.len == 0) return false; // Go: empty key never matches
        if (b.key.len > 32) return false;
        var key_buf: [32]u8 = undefined;
        for (b.key, 0..) |ch, i| key_buf[i] = std.ascii.toLower(ch);
        const key = key_buf[0..b.key.len];
        if (!std.ascii.eqlIgnoreCase(key, name)) return false;
        switch (canon(name)) {
            .down => return matchAny(kb, &.{ "\x1b[B", "\x1bOB" }),
            .up => return matchAny(kb, &.{ "\x1b[A", "\x1bOA" }),
            .right => return matchAny(kb, &.{ "\x1b[C", "\x1bOC" }),
            .left => return matchAny(kb, &.{ "\x1b[D", "\x1bOD" }),
            .tab => return kb.len == 1 and kb[0] == '\t',
            .escape => return kb.len == 1 and kb[0] == 0x1b,
            .enter => return kb.len == 1 and kb[0] == '\r',
            .other => {
                // single letter / ctrl bindings
                if (kb.len == 1 and key.len == 1) return kb[0] == key[0];
                if (b.control and kb.len == 1 and key.len == 1)
                    return kb[0] == (key[0] & 0x1f);
                return false;
            },
        }
    }
};

const Canon = enum { down, up, right, left, tab, escape, enter, other };

fn canon(name: []const u8) Canon {
    if (eqlFold(name, "down")) return .down;
    if (eqlFold(name, "up")) return .up;
    if (eqlFold(name, "right")) return .right;
    if (eqlFold(name, "left")) return .left;
    if (eqlFold(name, "tab")) return .tab;
    if (eqlFold(name, "escape") or eqlFold(name, "esc")) return .escape;
    if (eqlFold(name, "enter") or eqlFold(name, "return")) return .enter;
    return .other;
}

fn matchAny(kb: []const u8, forms: []const []const u8) bool {
    for (forms) |f| {
        if (std.mem.eql(u8, kb, f)) return true;
    }
    return false;
}

/// Bindings is the UI key map.
pub const Bindings = struct {
    next_suggestion: KeyBinding = .{ .key = "down" },
    previous_suggestion: KeyBinding = .{ .key = "up" },
    accept_suggestion: KeyBinding = .{ .key = "tab" },
    dismiss_suggestions: KeyBinding = .{ .key = "escape" },

    /// Matches dispatch helpers used by the session.
    pub fn matches(b: *const Bindings, which: []const u8, kb: []const u8) bool {
        if (std.mem.eql(u8, which, "next_suggestion"))
            return b.next_suggestion.matches("down", kb);
        if (std.mem.eql(u8, which, "previous_suggestion"))
            return b.previous_suggestion.matches("up", kb);
        if (std.mem.eql(u8, which, "accept_suggestion"))
            return b.accept_suggestion.matches("tab", kb);
        if (std.mem.eql(u8, which, "dismiss_suggestions"))
            return b.dismiss_suggestions.matches("escape", kb);
        return false;
    }
};

/// Config is the resolved configuration.
pub const Config = struct {
    ui: []const u8 = "hybrid",
    max_suggestions: usize = 5,
    use_nerd_font: bool = false,
    use_aliases: bool = false,
    description_width: usize = 30,
    description_height: usize = 5,
    truncate_descriptions: bool = true,
    box_border_style: []const u8 = "square",
    active_background: []const u8 = "#7D56F4",
    popup_background: []const u8 = "#262626",

    bindings: Bindings = .{},
};

/// Default returns upstream-compatible defaults.
pub fn default() Config {
    return .{};
}

/// Path returns the config file location ($WIS_CONFIG or
/// ~/.config/wiseline/rc.toml). Returns null when HOME is unknown.
pub fn path(buf: []u8) ?[]const u8 {
    if (envVal("WIS_CONFIG")) |x| {
        if (x.len > 0 and x.len < buf.len) {
            @memcpy(buf[0..x.len], x);
            return buf[0..x.len];
        }
    }
    const home = envVal("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.config/wiseline/rc.toml", .{home}) catch null;
}

/// Load reads the config file over the defaults (missing file: defaults).
pub fn load(arena: Allocator) Config {
    var cfg = default();
    var pbuf: [512]u8 = undefined;
    const p = path(&pbuf) orelse return cfg;
    const io = std.Options.debug_io;
    const data = std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)) catch
        return cfg;
    parseInto(arena, &cfg, data);
    applyEnvOverrides(&cfg);
    return cfg;
}

// --- trivial `key = value` parser (see file-format limitation above) ---

fn parseInto(arena: Allocator, cfg: *Config, data: []const u8) void {
    var in_bindings = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            // [bindings] section header; other headers ignored
            in_bindings = std.mem.startsWith(u8, line, "[bindings]");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (in_bindings) {
            const binding_key = arena.dupe(u8, unquote(val)) catch continue;
            if (std.mem.eql(u8, key, "next_suggestion")) {
                cfg.bindings.next_suggestion.key = binding_key;
            } else if (std.mem.eql(u8, key, "previous_suggestion")) {
                cfg.bindings.previous_suggestion.key = binding_key;
            } else if (std.mem.eql(u8, key, "accept_suggestion")) {
                cfg.bindings.accept_suggestion.key = binding_key;
            } else if (std.mem.eql(u8, key, "dismiss_suggestions")) {
                cfg.bindings.dismiss_suggestions.key = binding_key;
            }
            continue;
        }
        if (std.mem.eql(u8, key, "ui")) {
            cfg.ui = dupeLower(arena, unquote(val)) catch continue;
        } else if (std.mem.eql(u8, key, "max_suggestions")) {
            if (std.fmt.parseInt(usize, val, 10)) |n| {
                if (n > 0) cfg.max_suggestions = n;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "use_nerd_font")) {
            cfg.use_nerd_font = parseBool(val, cfg.use_nerd_font);
        } else if (std.mem.eql(u8, key, "use_aliases")) {
            cfg.use_aliases = parseBool(val, cfg.use_aliases);
        } else if (std.mem.eql(u8, key, "truncate_descriptions")) {
            if (parseBool(val, false)) cfg.truncate_descriptions = true;
        } else if (std.mem.eql(u8, key, "description_width")) {
            if (std.fmt.parseInt(usize, val, 10)) |n| {
                if (n >= 3) cfg.description_width = n;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "description_height")) {
            if (std.fmt.parseInt(usize, val, 10)) |n| {
                if (n >= 1) cfg.description_height = n;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "box_border_style")) {
            // Go lowercases the style; strings in practice are lowercase.
            if (val.len > 0) cfg.box_border_style = dupeLower(arena, unquote(val)) catch continue;
        } else if (std.mem.eql(u8, key, "active_suggestion_background_color")) {
            if (val.len > 0) cfg.active_background = arena.dupe(u8, unquote(val)) catch continue;
        } else if (std.mem.eql(u8, key, "popup_background_color")) {
            if (val.len > 0) cfg.popup_background = arena.dupe(u8, unquote(val)) catch continue;
        }
    }
}

/// Env overrides for headless testing (no Go counterpart — WIS_UI etc.
/// are read AFTER the file so they win, like cmdStart's --ui flag).
/// getenv pointers are process-stable, no dupe needed.
fn applyEnvOverrides(cfg: *Config) void {
    if (envVal("WIS_UI")) |v| {
        if (v.len > 0) cfg.ui = v;
    }
    if (envVal("WIS_MAX_SUGGESTIONS")) |v| {
        if (std.fmt.parseInt(usize, v, 10)) |n| {
            if (n > 0) cfg.max_suggestions = n;
        } else |_| {}
    }
    if (envVal("WIS_NERD_FONT")) |v| {
        cfg.use_nerd_font = parseBool(v, cfg.use_nerd_font);
    }
}

fn parseBool(val: []const u8, dft: bool) bool {
    if (eqlFold(val, "true") or std.mem.eql(u8, val, "1") or eqlFold(val, "yes")) return true;
    if (eqlFold(val, "false") or std.mem.eql(u8, val, "0") or eqlFold(val, "no")) return false;
    return dft;
}

fn unquote(val: []const u8) []const u8 {
    if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') return val[1 .. val.len - 1];
    if (val.len >= 2 and val[0] == '\'' and val[val.len - 1] == '\'') return val[1 .. val.len - 1];
    return val;
}

/// Active returns whether a wrapped session is live (re-entry guard).
///
/// KEY: env vars alone lie. `exec bash` inherits WISTERM=1 from a dead
/// wrapper, producing shells that LOOK wrapped but aren't. The real test:
/// the environment says wiseline AND a `wis` process is still our ancestor.
pub fn active() bool {
    if (!isOn(envVal("WISTERM")) and !isOn(envVal("WISELINE"))) return false;
    return hasWisAncestor();
}

fn isOn(v: ?[]const u8) bool {
    const s = v orelse return false;
    return s.len > 0 and !std.mem.eql(u8, s, "0") and !eqlFold(s, "false");
}

/// hasWisAncestor walks a few /proc parents looking for a wis process.
fn hasWisAncestor() bool {
    if (builtin.os.tag == .windows) return false; // no /proc
    var p = getppid();
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        if (p <= 1) return false;
        var buf: [64]u8 = undefined;
        const cmd = readProcFile(&buf, "/proc/{d}/cmdline", p) orelse return false;
        defer std.heap.c_allocator.free(cmd);
        if (std.mem.indexOf(u8, cmd, "wis") != null) return true;
        const st = readProcFile(&buf, "/proc/{d}/stat", p) orelse return false;
        defer std.heap.c_allocator.free(st);
        // stat: pid (comm) state ppid ... — find ppid after the closing paren
        const close = std.mem.lastIndexOfScalar(u8, st, ')') orelse return false;
        var fields = std.mem.tokenizeAny(u8, st[@min(close + 2, st.len)..], " \t");
        _ = fields.next() orelse return false; // state
        const pp_s = fields.next() orelse return false;
        p = std.fmt.parseInt(i32, pp_s, 10) catch return false;
    }
    return false;
}

extern "c" fn getppid() i32;

fn readProcFile(name_buf: []u8, comptime fmt: []const u8, pid: i32) ?[]u8 {
    const p = std.fmt.bufPrint(name_buf, fmt, .{pid}) catch return null;
    const io = std.Options.debug_io;
    return std.Io.Dir.cwd().readFileAlloc(io, p, std.heap.c_allocator, .limited(4096)) catch null;
}

fn envVal(name: []const u8) ?[]const u8 {
    var nbuf: [64]u8 = undefined;
    if (name.len >= nbuf.len) return null;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    const v = c.getenv(nbuf[0..name.len :0].ptr) orelse return null;
    return std.mem.span(v);
}

fn eqlFold(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn dupeLower(arena: Allocator, s: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

test "bindings default keys match canonical forms" {
    const b = Bindings{};
    try std.testing.expect(b.matches("next_suggestion", "\x1b[B"));
    try std.testing.expect(b.matches("next_suggestion", "\x1bOB"));
    try std.testing.expect(!b.matches("next_suggestion", "\x1b[A"));
    try std.testing.expect(b.matches("previous_suggestion", "\x1b[A"));
    try std.testing.expect(b.matches("accept_suggestion", "\t"));
    try std.testing.expect(!b.matches("accept_suggestion", "\x1b[B"));
    try std.testing.expect(b.matches("dismiss_suggestions", "\x1b"));
    // exact lone ESC only — a CSI sequence is not dismiss
    try std.testing.expect(!b.matches("dismiss_suggestions", "\x1b[B"));
}

test "parse trivial key=value config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = default();
    parseInto(arena.allocator(), &cfg,
        \\# comment
        \\ui = "popup"
        \\max_suggestions = 9
        \\use_nerd_font = true
        \\
        \\[bindings]
        \\accept_suggestion = "enter"
    );
    try std.testing.expectEqualStrings("popup", cfg.ui);
    try std.testing.expectEqual(@as(usize, 9), cfg.max_suggestions);
    try std.testing.expect(cfg.use_nerd_font);
    try std.testing.expectEqualStrings("enter", cfg.bindings.accept_suggestion.key);
    try std.testing.expectEqualStrings("down", cfg.bindings.next_suggestion.key);
}
