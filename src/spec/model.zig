//! Spec data model — Zig mirror of the wiseline Go model.
//!
//! KEY: the bundle corpus is canonical snake_case JSON, so plain struct
//! parsing works everywhere EXCEPT two shapes that need custom jsonParse:
//! `is_repeatable` (bool OR number) and `generators` (kind-tagged with a
//! pointer payload that must not recurse the type definition).

const std = @import("std");

pub const FilterStrategy = enum {
    default,
    prefix,
    fuzzy,

    pub fn fromJson(s: []const u8) FilterStrategy {
        if (std.mem.eql(u8, s, "prefix")) return .prefix;
        if (std.mem.eql(u8, s, "fuzzy")) return .fuzzy;
        return .default;
    }
};

pub const ParserDirectives = struct {
    flags_are_posix_noncompliant: bool = false,
    options_must_precede_arguments: bool = false,
    option_arg_separators: []const []const u8 = &.{},
};

pub const SuggestionType = enum {
    arg,
    folder,
    file,
    subcommand,
    option,
    special,
    mixin,
    shortcut,

    pub fn name(t: SuggestionType) []const u8 {
        return @tagName(t);
    }
};

pub const Suggestion = struct {
    name: []const u8 = "",
    all_names: []const []const u8 = &.{},
    display_name: ?[]const u8 = null,
    insert_value: ?[]const u8 = null,
    description: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    suggestion_type: SuggestionType = .arg,
    priority: ?u8 = null,
    is_dangerous: bool = false,
    hidden: bool = false,
    deprecated: bool = false,

    /// Runtime-only: data read at completion time (generator output),
    /// quoted on insertion like a filename.
    external: bool = false,
    /// Runtime-only: typed spelling when the name itself is not it.
    match_name: ?[]const u8 = null,

    pub fn priorityOr(s: Suggestion, dft: u8) u8 {
        return s.priority orelse dft;
    }
};

/// `is_repeatable` comes as `false`/`true` or a max count.
pub const Repeatable = struct {
    bool_: bool = false,
    n: u16 = 0,
    set: bool = false,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const v = try std.json.Value.jsonParse(allocator, source, options);
        return fromValue(v);
    }

    pub fn fromValue(v: std.json.Value) !@This() {
        switch (v) {
            .bool => |b| return .{ .bool_ = b, .set = true },
            .integer => |i| {
                if (i < 0 or i > 65535) return error.UnexpectedToken;
                return .{ .n = @intCast(i), .set = true };
            },
            else => return error.UnexpectedToken,
        }
    }

    /// How many times the option may appear on one line.
    pub fn limit(r: Repeatable) usize {
        if (!r.set or (!r.bool_ and r.n == 0)) return 1;
        if (r.bool_) return std.math.maxInt(usize);
        return @max(@as(usize, r.n), 1);
    }
};

pub const Template = enum {
    filepaths,
    folders,
    history,
    help,

    pub fn fromJson(s: []const u8) ?Template {
        inline for (@typeInfo(Template).@"enum".fields) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }
};

pub const ScriptInput = struct {
    kind: []const u8 = "shell",
    script: []const u8 = "",
    argv: []const []const u8 = &.{},
    template: []const u8 = "",
};

pub const PostProcessKind = enum {
    none,
    split,
    pattern,
    fn_,
};

pub const PostProcess = struct {
    kind: []const u8 = "none",
    sep: []const u8 = "",
    skip_prefixes: []const []const u8 = &.{},
    inner: ?*PostProcess = null,
    path: []const u8 = "",
    index: u8 = 0,
    fn_id: u32 = 0,
};

pub const CacheSpec = struct {
    strategy: []const u8 = "max_age",
    ttl_secs: u64 = 30,
    ttl_ms: ?u64 = null,
    by_dir: bool = true,
};

pub const LoadSpec = struct {
    kind: []const u8 = "",
    name: []const u8 = "",
    spec: ?*Subcommand = null,
    fn_id: u32 = 0,
};

pub const Arg = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    suggestions: []Suggestion = &.{},
    generators: []Generator = &.{},
    templates: []const []const u8 = &.{},

    is_variadic: bool = false,
    is_optional: bool = false,
    is_command: bool = false,
    is_script: bool = false,
    debounce: bool = false,
    options_can_break_variadic_arg: bool = false,

    filter_strategy: ?[]const u8 = null,
    default: ?[]const u8 = null,
    load_spec: ?LoadSpec = null,

    pub fn templatesParsed(a: Arg) []Template {
        // parsed lazily by the engine; the corpus only uses valid names.
        _ = a;
        return &.{};
    }
};

pub const Opt = struct {
    names: []const []const u8 = &.{},
    display_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    args: []Arg = &.{},
    is_persistent: bool = false,
    is_required: bool = false,
    is_repeatable: ?Repeatable = null,
    requires_separator: ?[]const u8 = null,
    exclusive_on: []const []const u8 = &.{},
    depends_on: []const []const u8 = &.{},
    priority: ?u8 = null,
    hidden: bool = false,
    deprecated: bool = false,
    icon: ?[]const u8 = null,

    /// KEY: option names with an embedded placeholder (`--opt=PLACEHOLDER`)
    /// normalize to the attach form `--opt=`; matching strips the `=`.
    pub fn matches(o: Opt, token: []const u8) bool {
        for (o.names) |n| {
            if (std.mem.eql(u8, n, token)) return true;
            if (n.len > 0 and n[n.len - 1] == '=' and
                std.mem.eql(u8, n[0 .. n.len - 1], token)) return true;
        }
        return false;
    }

    pub fn repeatLimit(o: Opt) usize {
        if (o.is_repeatable) |r| return r.limit();
        return 1;
    }
};

pub const Subcommand = struct {
    names: []const []const u8 = &.{},
    display_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    subcommands: []Subcommand = &.{},
    options: []Opt = &.{},
    args: []Arg = &.{},
    load_spec: ?LoadSpec = null,
    filter_strategy: ?[]const u8 = null,
    requires_subcommand: bool = false,
    parser_directives: ParserDirectives = .{},
    priority: ?u8 = null,
    hidden: bool = false,
    is_dangerous: bool = false,
    deprecated: bool = false,
    icon: ?[]const u8 = null,

    pub fn primaryName(s: Subcommand) []const u8 {
        if (s.names.len == 0) return "";
        return s.names[0];
    }

    pub fn matches(s: Subcommand, token: []const u8) bool {
        for (s.names) |n| {
            if (std.mem.eql(u8, n, token)) return true;
        }
        return false;
    }
};

/// Generators are kind-tagged but modeled as a flat struct (Go-style).
/// Custom parse: `file_exists_then` carries an inline subcommand that must
/// be boxed behind a pointer to keep the type definitions acyclic.
pub const Generator = struct {
    kind: []const u8 = "",
    // kind == "template"
    template: []const u8 = "",
    // kind == "template" (filepaths): Fig filepaths({extensions})
    extensions: []const []const u8 = &.{},
    // kind == "glob"
    pattern: []const u8 = "",
    // kind == "project_file"
    reader: []const u8 = "",
    // kind == "custom"
    fn_id: u32 = 0,
    // kind == "file_exists_then"
    path: []const u8 = "",
    content_contains: ?[]const u8 = null,
    subcommand: ?*Subcommand = null,
    // kind == "script" payload
    script: ?ScriptGen = null,

    pub const ScriptGen = struct {
        input: ScriptInput = .{},
        split_on: ?[]const u8 = null,
        post_process: ?PostProcess = null,
        timeout_ms: u32 = 5000,
        cache: ?CacheSpec = null,
    };

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const v = try std.json.Value.jsonParse(allocator, source, options);
        return fromValue(allocator, v, options);
    }

    pub fn fromValue(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) !@This() {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var g = Generator{};
        if (obj.get("kind")) |kv| {
            g.kind = switch (kv) {
                .string => |s| s,
                else => "",
            };
        }
        g.template = getString(obj, "template");
        if (obj.get("extensions")) |ev| {
            if (ev == .array) {
                var exts: std.ArrayListUnmanaged([]const u8) = .empty;
                for (ev.array.items) |item| {
                    if (item == .string) try exts.append(allocator, item.string);
                }
                g.extensions = exts.items;
            }
        }
        g.pattern = getString(obj, "pattern");
        g.reader = getString(obj, "reader");
        g.path = getString(obj, "path");
        if (obj.get("content_contains")) |cv| {
            if (cv == .string) g.content_contains = cv.string;
        }
        if (obj.get("fn_id")) |fv| {
            if (fv == .integer) g.fn_id = @intCast(@max(fv.integer, 0));
        }
        if (obj.get("subcommand")) |sv| {
            const heap = try allocator.create(Subcommand);
            heap.* = try std.json.parseFromValueLeaky(Subcommand, allocator, sv, options);
            g.subcommand = heap;
        }
        if (std.mem.eql(u8, g.kind, "script")) {
            var sg = ScriptGen{};
            if (obj.get("input")) |iv| {
                sg.input = try std.json.parseFromValueLeaky(ScriptInput, allocator, iv, options);
            }
            if (obj.get("split_on")) |sv| {
                if (sv == .string) sg.split_on = sv.string;
            }
            if (obj.get("post_process")) |pv| {
                sg.post_process = try std.json.parseFromValueLeaky(PostProcess, allocator, pv, options);
            }
            if (obj.get("timeout_ms")) |tv| {
                if (tv == .integer and tv.integer >= 0) sg.timeout_ms = @intCast(tv.integer);
            }
            if (obj.get("cache")) |cv| {
                sg.cache = try std.json.parseFromValueLeaky(CacheSpec, allocator, cv, options);
            }
            g.script = sg;
        }
        return g;
    }

    fn getString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
        if (obj.get(key)) |v| {
            if (v == .string) return v.string;
        }
        return "";
    }
};

test "repeatable bool or number" {
    const r1 = try Repeatable.fromValue(.{ .bool = true });
    try std.testing.expect(r1.limit() > 1);
    const r2 = try Repeatable.fromValue(.{ .integer = 3 });
    try std.testing.expectEqual(@as(usize, 3), r2.limit());
    const r3 = try Repeatable.fromValue(.{ .bool = false });
    try std.testing.expectEqual(@as(usize, 1), r3.limit());
}

test "generator custom parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{"kind":"file_exists_then","path":"manage.py","content_contains":"django",
        \\ "subcommand":{"names":["manage.py"],"description":"Django manage.py"}}
    ;
    const g = try std.json.parseFromSlice(Generator, a, src, .{});
    defer g.deinit();
    try std.testing.expectEqualStrings("file_exists_then", g.value.kind);
    try std.testing.expect(g.value.subcommand != null);
    try std.testing.expectEqualStrings("manage.py", g.value.subcommand.?.primaryName());
}
