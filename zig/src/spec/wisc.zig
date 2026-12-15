//! WISC1 — wiseline compact corpus format.
//!
//! KEY (the "24 MB" fix): every spec is its own tiny zlib (flate) blob and
//! its own binary record. Serving one spec costs its own decompression
//! (32 KiB flate window) plus the spec's bytes — no 8 MiB zstd frame, no
//! JSON parser, no cross-spec cost. The format is deliberately boring:
//! fixed field order, presence bytes instead of tags, DFS tree walk.
//!
//! Layout of corpus/wisc.bin:
//!   "WISC1" magic, u8 version=2
//!   u32 LE index_len, u32 LE spec_count
//!   index (uncompressed): per spec  u16 name_len, name, u32 blob_off, u32 blob_len
//!   blob region: per-spec zlib stream; decompressed = serializeSpec record

const std = @import("std");
const model = @import("model.zig");

pub const magic = "WISC1";
pub const version: u8 = 2;

pub const Entry = struct {
    name: []const u8,
    blob_off: u32,
    blob_len: u32,
    /// 1 = primary spec name, 0 = alias of another entry's blob.
    is_primary: u8,
};

pub const Index = struct {
    /// Backing bytes: the embedded corpus slice (index region only).
    pub fn parse(data: []const u8) !struct { count: u32, entries: []const u8 } {
        if (data.len < magic.len + 1 + 8) return error.BadCorpus;
        if (!std.mem.eql(u8, data[0..magic.len], magic)) return error.BadCorpus;
        if (data[magic.len] != version) return error.BadVersion;
        const index_len = std.mem.readInt(u32, data[magic.len + 1 ..][0..4], .little);
        const count = std.mem.readInt(u32, data[magic.len + 5 ..][0..4], .little);
        return .{ .count = count, .entries = data[magic.len + 9 ..][0..index_len] };
    }

    /// Reads ONE entry from the front of `entries`; returns the remaining
    /// region so callers walk the index sequentially.
    pub fn next(entries: []const u8) !struct { e: Entry, rest: []const u8 } {
        var r: Reader = .{ .buf = entries };
        const name_len = try r.readU16();
        const name = try r.bytes(name_len);
        const is_primary = try r.readU8();
        const off = try r.readU32();
        const len = try r.readU32();
        return .{ .e = .{ .name = name, .blob_off = off, .blob_len = len, .is_primary = is_primary }, .rest = entries[r.pos..] };
    }
};

/// A bounds-checked cursor over a byte region.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn readU8(r: *Reader) !u8 {
        if (r.pos + 1 > r.buf.len) return error.ShortRecord;
        const v = r.buf[r.pos];
        r.pos += 1;
        return v;
    }

    pub fn readU16(r: *Reader) !u16 {
        if (r.pos + 2 > r.buf.len) return error.ShortRecord;
        const v = std.mem.readInt(u16, r.buf[r.pos..][0..2], .little);
        r.pos += 2;
        return v;
    }

    pub fn readU32(r: *Reader) !u32 {
        if (r.pos + 4 > r.buf.len) return error.ShortRecord;
        const v = std.mem.readInt(u32, r.buf[r.pos..][0..4], .little);
        r.pos += 4;
        return v;
    }

    pub fn bytes(r: *Reader, n: usize) ![]const u8 {
        if (r.pos + n > r.buf.len) return error.ShortRecord;
        const s = r.buf[r.pos .. r.pos + n];
        r.pos += n;
        return s;
    }

    /// Raw length-prefixed string (encoder's putStr shape).
    pub fn str(r: *Reader, a: std.mem.Allocator) DecodeError![]const u8 {
        const n = try r.readU16();
        const s = try r.bytes(n);
        return try a.dupe(u8, s);
    }

    /// Presence-byte guarded string; empty when the flag is 0.
    pub fn strOpt(r: *Reader, a: std.mem.Allocator) DecodeError!?[]const u8 {
        const has = try r.readU8();
        if (has == 0) return null;
        return try r.str(a);
    }
};

pub fn typeFromOrdinal(ord: u8) model.SuggestionType {
    return switch (ord) {
        1 => .folder,
        2 => .file,
        3 => .subcommand,
        4 => .option,
        5 => .special,
        6 => .mixin,
        7 => .shortcut,
        else => .arg,
    };
}

pub fn ordinalOf(t: model.SuggestionType) u8 {
    return switch (t) {
        .arg => 0,
        .folder => 1,
        .file => 2,
        .subcommand => 3,
        .option => 4,
        .special => 5,
        .mixin => 6,
        .shortcut => 7,
    };
}

/// Decodes one decompressed blob into a fresh Subcommand tree.
/// All allocations land in `a` (arena expected).
pub const DecodeError = error{ ShortRecord, OutOfMemory };

pub fn decodeSpec(a: std.mem.Allocator, blob: []const u8) DecodeError!model.Subcommand {
    var r: Reader = .{ .buf = blob };
    return decodeSub(a, &r);
}

fn decodeSub(a: std.mem.Allocator, r: *Reader) DecodeError!model.Subcommand {
    var s = model.Subcommand{};
    const n_names = try r.readU16();
    const names = try a.alloc([]const u8, n_names);
    for (names) |*n| n.* = try r.str(a);
    s.names = names;
    s.display_name = try r.strOpt(a);
    s.description = try r.strOpt(a);

    s.requires_subcommand = (try r.readU8()) != 0;
    if ((try r.readU8()) != 0) s.filter_strategy = try r.str(a);
    s.parser_directives = .{
        .flags_are_posix_noncompliant = (try r.readU8()) != 0,
        .options_must_precede_arguments = (try r.readU8()) != 0,
    };
    const n_seps = try r.readU16();
    if (n_seps > 0) {
        const seps = try a.alloc([]const u8, n_seps);
        for (seps) |*x| x.* = try r.str(a);
        s.parser_directives.option_arg_separators = seps;
    }
    if ((try r.readU8()) != 0) s.priority = try r.readU8();
    s.hidden = (try r.readU8()) != 0;
    s.is_dangerous = (try r.readU8()) != 0;
    s.deprecated = (try r.readU8()) != 0;
    s.icon = try r.strOpt(a);
    if ((try r.readU8()) != 0) {
        s.load_spec = try decodeLoadSpec(a, r);
    }

    const n_subs = try r.readU16();
    if (n_subs > 0) {
        const subs = try a.alloc(model.Subcommand, n_subs);
        for (subs) |*sub| sub.* = try decodeSub(a, r);
        s.subcommands = subs;
    }
    const n_opts = try r.readU16();
    if (n_opts > 0) {
        const opts = try a.alloc(model.Opt, n_opts);
        for (opts) |*o| o.* = try decodeOpt(a, r);
        s.options = opts;
    }
    const n_args = try r.readU16();
    if (n_args > 0) {
        const args = try a.alloc(model.Arg, n_args);
        for (args) |*arg| arg.* = try decodeArg(a, r);
        s.args = args;
    }
    return s;
}

fn decodeLoadSpec(a: std.mem.Allocator, r: *Reader) DecodeError!model.LoadSpec {
    var l = model.LoadSpec{};
    l.kind = try r.str(a);
    l.name = try r.str(a);
    if ((try r.readU8()) != 0) {
        if (std.mem.eql(u8, l.kind, "inline")) {
            const heap = try a.create(model.Subcommand);
            heap.* = try decodeSub(a, r);
            l.spec = heap;
        }
    }
    return l;
}

fn decodeOpt(a: std.mem.Allocator, r: *Reader) DecodeError!model.Opt {
    var o = model.Opt{};
    const n_names = try r.readU16();
    const names = try a.alloc([]const u8, n_names);
    for (names) |*n| n.* = try r.str(a);
    o.names = names;
    o.display_name = try r.strOpt(a);
    o.description = try r.strOpt(a);
    o.is_persistent = (try r.readU8()) != 0;
    o.is_required = (try r.readU8()) != 0;
    const rep = try r.readU8();
    if (rep != 0) {
        o.is_repeatable = switch (rep) {
            1 => .{ .bool_ = true, .set = true },
            2 => blk: {
                const n = try r.readU16();
                break :blk .{ .n = n, .set = true };
            },
            else => null,
        };
    }
    if ((try r.readU8()) != 0) o.requires_separator = try r.str(a);
    const n_ex = try r.readU16();
    if (n_ex > 0) {
        const ex = try a.alloc([]const u8, n_ex);
        for (ex) |*x| x.* = try r.str(a);
        o.exclusive_on = ex;
    }
    const n_dep = try r.readU16();
    if (n_dep > 0) {
        const dep = try a.alloc([]const u8, n_dep);
        for (dep) |*x| x.* = try r.str(a);
        o.depends_on = dep;
    }
    if ((try r.readU8()) != 0) o.priority = try r.readU8();
    o.hidden = (try r.readU8()) != 0;
    o.deprecated = (try r.readU8()) != 0;
    o.icon = try r.strOpt(a);
    const n_args = try r.readU16();
    if (n_args > 0) {
        const args = try a.alloc(model.Arg, n_args);
        for (args) |*arg| arg.* = try decodeArg(a, r);
        o.args = args;
    }
    return o;
}

fn decodeArg(a: std.mem.Allocator, r: *Reader) DecodeError!model.Arg {
    var g = model.Arg{};
    g.name = try r.strOpt(a);
    g.description = try r.strOpt(a);
    const n_sug = try r.readU16();
    if (n_sug > 0) {
        const sug = try a.alloc(model.Suggestion, n_sug);
        for (sug) |*x| x.* = try decodeSug(a, r);
        g.suggestions = sug;
    }
    const n_gen = try r.readU16();
    if (n_gen > 0) {
        const gens = try a.alloc(model.Generator, n_gen);
        for (gens) |*x| x.* = try decodeGen(a, r);
        g.generators = gens;
    }
    const n_tpl = try r.readU16();
    if (n_tpl > 0) {
        const tpl = try a.alloc([]const u8, n_tpl);
        for (tpl) |*x| x.* = try r.str(a);
        g.templates = tpl;
    }
    g.is_variadic = (try r.readU8()) != 0;
    g.is_optional = (try r.readU8()) != 0;
    g.is_command = (try r.readU8()) != 0;
    g.is_script = (try r.readU8()) != 0;
    g.debounce = (try r.readU8()) != 0;
    g.options_can_break_variadic_arg = (try r.readU8()) != 0;
    if ((try r.readU8()) != 0) g.filter_strategy = try r.str(a);
    g.default = try r.strOpt(a);
    if ((try r.readU8()) != 0) g.load_spec = try decodeLoadSpec(a, r);
    return g;
}

fn decodeSug(a: std.mem.Allocator, r: *Reader) DecodeError!model.Suggestion {
    var s = model.Suggestion{};
    s.name = try r.str(a);
    const n_all = try r.readU16();
    if (n_all > 0) {
        const all = try a.alloc([]const u8, n_all);
        for (all) |*x| x.* = try r.str(a);
        s.all_names = all;
    }
    s.display_name = try r.strOpt(a);
    s.insert_value = try r.strOpt(a);
    s.description = try r.strOpt(a);
    s.icon = try r.strOpt(a);
    s.suggestion_type = typeFromOrdinal(try r.readU8());
    if ((try r.readU8()) != 0) s.priority = try r.readU8();
    s.is_dangerous = (try r.readU8()) != 0;
    s.hidden = (try r.readU8()) != 0;
    s.deprecated = (try r.readU8()) != 0;
    return s;
}

fn decodeGen(a: std.mem.Allocator, r: *Reader) DecodeError!model.Generator {
    var g = model.Generator{};
    g.kind = try r.str(a);
    const n_ext = try r.readU16();
    if (n_ext > 0) {
        const exts = try a.alloc([]const u8, n_ext);
        for (exts) |*x| x.* = try r.str(a);
        g.extensions = exts;
    }
    g.template = try r.str(a);
    g.pattern = try r.str(a);
    g.reader = try r.str(a);
    g.fn_id = try r.readU32();
    g.path = try r.str(a);
    g.content_contains = try r.strOpt(a);
    if ((try r.readU8()) != 0) {
        const heap = try a.create(model.Subcommand);
        heap.* = try decodeSub(a, r);
        g.subcommand = heap;
    }
    if ((try r.readU8()) != 0) {
        var sg = model.Generator.ScriptGen{};
        sg.input = .{
            .kind = try r.str(a),
            .script = try r.str(a),
            .template = try r.str(a),
        };
        const n_argv = try r.readU16();
        if (n_argv > 0) {
            const argv = try a.alloc([]const u8, n_argv);
            for (argv) |*x| x.* = try r.str(a);
            sg.input.argv = argv;
        }
        sg.split_on = try r.strOpt(a);
        if ((try r.readU8()) != 0) sg.post_process = try decodePost(a, r);
        sg.timeout_ms = try r.readU32();
        if ((try r.readU8()) != 0) {
            sg.cache = .{
                .strategy = try r.str(a),
                .ttl_secs = try r.readU32(),
                .by_dir = (try r.readU8()) != 0,
            };
        }
        g.script = sg;
    }
    return g;
}

fn decodePost(a: std.mem.Allocator, r: *Reader) DecodeError!model.PostProcess {
    var p = model.PostProcess{};
    p.kind = try r.str(a);
    p.sep = try r.str(a);
    const n_skip = try r.readU16();
    if (n_skip > 0) {
        const sk = try a.alloc([]const u8, n_skip);
        for (sk) |*x| x.* = try r.str(a);
        p.skip_prefixes = sk;
    }
    if ((try r.readU8()) != 0) {
        const heap = try a.create(model.PostProcess);
        heap.* = try decodePost(a, r);
        p.inner = heap;
    }
    p.path = try r.str(a);
    p.index = try r.readU8();
    p.fn_id = try r.readU32();
    return p;
}

// ---- ENCODER (lives with the decoder so the two cannot drift) ----

const ArrayListBuf = *std.ArrayListUnmanaged(u8);

fn patchEntry(buf: []u8, placeholder_at: u32, blob_off: u32, blob_len: u32) void {
    var ob: [4]u8 = undefined;
    std.mem.writeInt(u32, &ob, blob_off, .little);
    @memcpy(buf[placeholder_at .. placeholder_at + 4], &ob);
    var lb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lb, blob_len, .little);
    @memcpy(buf[placeholder_at + 4 .. placeholder_at + 8], &lb);
}

/// zlib (flate) at level 9 via the pure-Zig compressor.
pub fn flateCompress(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const flate = std.compress.flate;
    var aw = try std.Io.Writer.Allocating.initCapacity(a, 4096);
    var window: [flate.max_window_len]u8 = undefined;
    var comp = try flate.Compress.init(&aw.writer, &window, .zlib, .best);
    try comp.writer.writeAll(raw);
    try comp.finish();
    return try aw.toOwnedSlice();
}

pub fn W(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), bytes: []const u8) !void {
    try buf.appendSlice(a, bytes);
}

pub fn putU16(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try W(a, buf, &b);
}

pub fn putU32(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try W(a, buf, &b);
}

pub fn putFlag(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: bool) !void {
    try buf.append(a, if (v) 1 else 0);
}

pub fn putStr(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try putU16(a, buf, @intCast(s.len));
    try W(a, buf, s);
}

pub fn putStrOpt(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), s: ?[]const u8) !void {
    if (s) |v| {
        try putFlag(a, buf, true);
        try putStr(a, buf, v);
    } else {
        try putFlag(a, buf, false);
    }
}

pub fn putStrList(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), xs: []const []const u8) !void {
    try putU16(a, buf, @intCast(xs.len));
    for (xs) |x| try putStr(a, buf, x);
}

pub fn encodeSub(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), s: model.Subcommand) anyerror!void {
    try putStrList(a, buf, s.names);
    try putStrOpt(a, buf, s.display_name);
    try putStrOpt(a, buf, s.description);
    try putFlag(a, buf, s.requires_subcommand);
    if (s.filter_strategy) |fs| {
        try putFlag(a, buf, true);
        try putStr(a, buf, fs);
    } else try putFlag(a, buf, false);
    try putFlag(a, buf, s.parser_directives.flags_are_posix_noncompliant);
    try putFlag(a, buf, s.parser_directives.options_must_precede_arguments);
    try putStrList(a, buf, s.parser_directives.option_arg_separators);
    if (s.priority) |p| {
        try putFlag(a, buf, true);
        try buf.append(a, p);
    } else try putFlag(a, buf, false);
    try putFlag(a, buf, s.hidden);
    try putFlag(a, buf, s.is_dangerous);
    try putFlag(a, buf, s.deprecated);
    try putStrOpt(a, buf, s.icon);
    if (s.load_spec) |*l| {
        try putFlag(a, buf, true);
        try encodeLoadSpec(a, buf, l.*);
    } else try putFlag(a, buf, false);

    try putU16(a, buf, @intCast(s.subcommands.len));
    for (s.subcommands) |sub| try encodeSub(a, buf, sub);
    try putU16(a, buf, @intCast(s.options.len));
    for (s.options) |o| try encodeOpt(a, buf, o);
    try putU16(a, buf, @intCast(s.args.len));
    for (s.args) |arg| try encodeArg(a, buf, arg);
}

pub fn encodeLoadSpec(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), l: model.LoadSpec) anyerror!void {
    try putStr(a, buf, l.kind);
    try putStr(a, buf, l.name);
    if (l.spec) |sp| {
        try putFlag(a, buf, true);
        try encodeSub(a, buf, sp.*);
    } else try putFlag(a, buf, false);
}

pub fn encodeOpt(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), o: model.Opt) anyerror!void {
    try putStrList(a, buf, o.names);
    try putStrOpt(a, buf, o.display_name);
    try putStrOpt(a, buf, o.description);
    try putFlag(a, buf, o.is_persistent);
    try putFlag(a, buf, o.is_required);
    if (o.is_repeatable) |rep| {
        if (rep.bool_) {
            try buf.append(a, 1);
        } else {
            try buf.append(a, 2);
            try putU16(a, buf, rep.n);
        }
    } else try buf.append(a, 0);
    if (o.requires_separator) |sep| {
        try putFlag(a, buf, true);
        try putStr(a, buf, sep);
    } else try putFlag(a, buf, false);
    try putStrList(a, buf, o.exclusive_on);
    try putStrList(a, buf, o.depends_on);
    if (o.priority) |p| {
        try putFlag(a, buf, true);
        try buf.append(a, p);
    } else try putFlag(a, buf, false);
    try putFlag(a, buf, o.hidden);
    try putFlag(a, buf, o.deprecated);
    try putStrOpt(a, buf, o.icon);
    try putU16(a, buf, @intCast(o.args.len));
    for (o.args) |arg| try encodeArg(a, buf, arg);
}

pub fn encodeArg(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), g: model.Arg) anyerror!void {
    try putStrOpt(a, buf, g.name);
    try putStrOpt(a, buf, g.description);
    try putU16(a, buf, @intCast(g.suggestions.len));
    for (g.suggestions) |s| try encodeSug(a, buf, s);
    try putU16(a, buf, @intCast(g.generators.len));
    for (g.generators) |gen| try encodeGen(a, buf, gen);
    try putStrList(a, buf, g.templates);
    try putFlag(a, buf, g.is_variadic);
    try putFlag(a, buf, g.is_optional);
    try putFlag(a, buf, g.is_command);
    try putFlag(a, buf, g.is_script);
    try putFlag(a, buf, g.debounce);
    try putFlag(a, buf, g.options_can_break_variadic_arg);
    if (g.filter_strategy) |fs| {
        try putFlag(a, buf, true);
        try putStr(a, buf, fs);
    } else try putFlag(a, buf, false);
    try putStrOpt(a, buf, g.default);
    if (g.load_spec) |*l| {
        try putFlag(a, buf, true);
        try encodeLoadSpec(a, buf, l.*);
    } else try putFlag(a, buf, false);
}

pub fn encodeSug(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), s: model.Suggestion) anyerror!void {
    try putStr(a, buf, s.name);
    try putStrList(a, buf, s.all_names);
    try putStrOpt(a, buf, s.display_name);
    try putStrOpt(a, buf, s.insert_value);
    try putStrOpt(a, buf, s.description);
    try putStrOpt(a, buf, s.icon);
    try buf.append(a, ordinalOf(s.suggestion_type));
    if (s.priority) |p| {
        try putFlag(a, buf, true);
        try buf.append(a, p);
    } else try putFlag(a, buf, false);
    try putFlag(a, buf, s.is_dangerous);
    try putFlag(a, buf, s.hidden);
    try putFlag(a, buf, s.deprecated);
}

pub fn encodeGen(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), g: model.Generator) anyerror!void {
    try putStr(a, buf, g.kind);
    try putStrList(a, buf, g.extensions);
    try putStr(a, buf, g.template);
    try putStr(a, buf, g.pattern);
    try putStr(a, buf, g.reader);
    var fb: [4]u8 = undefined;
    std.mem.writeInt(u32, &fb, g.fn_id, .little);
    try W(a, buf, &fb);
    try putStr(a, buf, g.path);
    try putStrOpt(a, buf, g.content_contains);
    if (g.subcommand) |sp| {
        try putFlag(a, buf, true);
        try encodeSub(a, buf, sp.*);
    } else try putFlag(a, buf, false);
    if (g.script) |sg| {
        try putFlag(a, buf, true);
        try putStr(a, buf, sg.input.kind);
        try putStr(a, buf, sg.input.script);
        try putStr(a, buf, sg.input.template);
        try putStrList(a, buf, sg.input.argv);
        try putStrOpt(a, buf, sg.split_on);
        if (sg.post_process) |pp| {
            try putFlag(a, buf, true);
            try encodePost(a, buf, pp);
        } else try putFlag(a, buf, false);
        var tb: [4]u8 = undefined;
        std.mem.writeInt(u32, &tb, sg.timeout_ms, .little);
        try W(a, buf, &tb);
        if (sg.cache) |cache| {
            try putFlag(a, buf, true);
            try putStr(a, buf, cache.strategy);
            var cb: [4]u8 = undefined;
            std.mem.writeInt(u32, &cb, @intCast(cache.ttl_secs), .little);
            try W(a, buf, &cb);
            try putFlag(a, buf, cache.by_dir);
        } else try putFlag(a, buf, false);
    } else try putFlag(a, buf, false);
}

pub fn encodePost(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), p: model.PostProcess) anyerror!void {
    try putStr(a, buf, p.kind);
    try putStr(a, buf, p.sep);
    try putStrList(a, buf, p.skip_prefixes);
    if (p.inner) |inner| {
        try putFlag(a, buf, true);
        try encodePost(a, buf, inner.*);
    } else try putFlag(a, buf, false);
    try putStr(a, buf, p.path);
    try buf.append(a, p.index);
    var fb: [4]u8 = undefined;
    std.mem.writeInt(u32, &fb, p.fn_id, .little);
    try W(a, buf, &fb);
}


test "encode/decode round-trip: a representative spec survives intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var gens = [_]model.Generator{.{ .kind = "template", .template = "history" }};
    var tpls = [_][]const u8{"filepaths"};
    var sub_args = [_]model.Arg{.{
        .name = "branch",
        .is_optional = true,
        .is_variadic = true,
        .generators = gens[0..],
    }};
    var subs = [_]model.Subcommand{.{
        .names = &.{"checkout"},
        .description = "Switch branches",
        .args = sub_args[0..],
    }};
    var opt_args = [_]model.Arg{.{
        .name = "path",
        .templates = tpls[0..],
        .is_optional = true,
    }};
    var opts = [_]model.Opt{.{
        .names = &.{ "-C", "--cwd" },
        .description = "run as if started in the given path",
        .is_persistent = true,
        .args = opt_args[0..],
    }};
    const spec2 = model.Subcommand{
        .names = &.{ "git", "g" },
        .description = "distributed vcs",
        .priority = 90,
        .filter_strategy = "fuzzy",
        .requires_subcommand = true,
        .parser_directives = .{ .flags_are_posix_noncompliant = true },
        .subcommands = subs[0..],
        .options = opts[0..],
    };

    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(a);
    try encodeSub(a, &buf, spec2);

    const back = try decodeSpec(a, buf.items);
    try std.testing.expectEqualStrings("git", back.names[0]);
    try std.testing.expectEqualStrings("distributed vcs", back.description.?.ptr[0.."distributed vcs".len]);
    try std.testing.expectEqual(@as(?u8, 90), back.priority);
    try std.testing.expect(back.requires_subcommand);
    try std.testing.expectEqualStrings("fuzzy", back.filter_strategy.?);
    try std.testing.expectEqual(@as(usize, 1), back.subcommands.len);
    try std.testing.expectEqualStrings("checkout", back.subcommands[0].names[0]);
    try std.testing.expectEqualStrings("history", back.subcommands[0].args[0].generators[0].template);
    try std.testing.expectEqual(@as(usize, 1), back.options.len);
    try std.testing.expectEqualStrings("--cwd", back.options[0].names[1]);
    try std.testing.expect(back.options[0].is_persistent);
    try std.testing.expect(back.options[0].args[0].is_optional);
}
