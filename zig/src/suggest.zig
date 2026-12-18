//! Suggest engine (offline mode) — port of internal/suggest/engine.go minus
//! history, aliases and generators (those need the gen/history subsystems;
//! plain text completion needs none of them).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("spec/model.zig");
const parser = @import("spec/parser.zig");
const filter = @import("spec/filter.zig");
const resolver = @import("spec/resolver.zig");
const wisc_registry = @import("spec/wisc_registry.zig");
const gen = @import("gen.zig");

/// Caps candidates sent to the UI per keystroke.
const max_suggestions_per_request = 5000;

pub const Completion = struct {
    suggestions: []model.Suggestion = &.{},
    active_token: ?parser.CommandToken = null,
    argument_description: ?[]const u8 = null,
};

pub const Engine = struct {
    registry: *wisc_registry.Registry,

    /// Tokenizer flavor (Go Engine.Shell). The offline CLI leaves it .posix;
    /// the session sets it from the wrapped shell (fish completion rules).
    flavor: parser.ShellFlavor = .posix,

    /// cwd generators and path templates run in (Go Completion's cwd param).
    /// Empty = ".". The offline CLI sets it from --cwd; the session worker
    /// passes the tracked cwd per request via completionCwd.
    cwd: []const u8 = "",

    /// In-memory history snapshot (Go Engine.History.Entries()); null =
    /// offline, which also suppresses the history template.
    history: ?[]const []const u8 = null,

    /// Computes suggestions for a command line.
    ///
    /// KEY: matching is case-insensitive everywhere, but the final sort puts
    /// EXACT-case prefix matches above higher-priority case-mismatched ones,
    /// so typing -l ranks -l above -L — the ghost is always the spelling you
    /// typed.
    pub fn completion(e: Engine, alloc: Allocator, line: []const u8) !Completion {
        return e.completionCwd(alloc, line, e.cwd);
    }

    /// completion with the cwd supplied per request (session workers share
    /// one published Engine, so the tracked cwd cannot live on it).
    pub fn completionCwd(e: Engine, alloc: Allocator, line: []const u8, cwd: []const u8) !Completion {
        const tokens = try parser.parseCommandFor(alloc, line, e.flavor);
        var active_token: ?parser.CommandToken = null;
        if (tokens.len > 0 and !tokens[tokens.len - 1].complete)
            active_token = tokens[tokens.len - 1];
        if (tokens.len == 0) return .{ .active_token = null };

        const trailing_space = endsWithWhitespace(line);
        var suggestions: []model.Suggestion = &.{};
        var arg_desc: ?[]const u8 = null;

        // First-word completion: exactly one token, no trailing space — the
        // user is still typing the command name.
        if (tokens.len == 1 and !trailing_space) {
            suggestions = try e.topLevelNameMatches(alloc, tokens[0].token);
        } else {
            suggestions = try e.suggestionsFor(alloc, line, tokens, trailing_space, &active_token, &arg_desc, cwd);
        }
        return .{ .suggestions = suggestions, .active_token = active_token, .argument_description = arg_desc };
    }

    /// The ghost-text tail for the top suggestion, for UIs that only want
    /// the dim continuation. Offline: no history fallback.
    pub fn ghostTail(e: Engine, alloc: Allocator, line: []const u8) !?[]const u8 {
        if (std.mem.trim(u8, line, " \t").len == 0) return null;
        const c = try e.completion(alloc, line);
        var partial: []const u8 = "";
        if (c.active_token) |t| {
            partial = t.token;
        } else if (!endsWithWhitespace(line)) {
            return null; // offline historyTail
        }
        if (c.suggestions.len > 0) {
            const name = if (c.suggestions[0].match_name) |m| m else c.suggestions[0].name;
            return filter.ciTail(alloc, name, partial) catch null;
        }
        return null;
    }

    fn suggestionsFor(e: Engine, alloc: Allocator, line: []const u8, tokens: []parser.CommandToken, trailing_space: bool, active_token: *?parser.CommandToken, arg_desc: *?[]const u8, cwd: []const u8) ![]model.Suggestion {
        const cmd = tokens[0].token;
        const root = e.registry.getSpec(alloc, cmd) orelse return &.{};

        const result = resolver.resolveWith(alloc, root, tokens, resolver.registryFrom(e.registry), false);
        if (result.active_partial) |p| active_token.* = p;
        const partial = if (result.active_partial) |p| p.token else "";

        var candidates: std.ArrayListUnmanaged(model.Suggestion) = .empty;

        // Offer subcommands while the user is typing a name (or after a
        // space), but never while an option's argument is the active arg.
        const completing_option = !trailing_space and
            (std.mem.startsWith(u8, partial, "-") or partialMatchesOption(result, partial));
        const completing_name = !trailing_space and !completing_option;
        if (result.from_option or !completing_option or result.end_of_options) {
            // the popup shows it when the suggestions carry no description
            if (result.active_arg) |a| {
                if (a.description orelse a.name) |d| arg_desc.* = try alloc.dupe(u8, d);
            }
        }

        if (!result.from_option and (trailing_space or completing_name)) {
            for (result.subcommand.subcommands) |*s| {
                if (s.hidden) continue;
                const name = filter.pickPrimary(s.names, partial) orelse continue;
                try candidates.append(alloc, .{
                    .name = name,
                    .all_names = s.names,
                    .description = s.description,
                    .suggestion_type = .subcommand,
                    .priority = s.priority orelse 50,
                    .display_name = s.display_name,
                    .icon = s.icon,
                    .is_dangerous = s.is_dangerous,
                    .deprecated = s.deprecated,
                });
            }
        }

        if (!result.from_option and (trailing_space or completing_option)) {
            for (result.persistent_options) |opt| {
                if (opt.hidden) continue;
                // repeat / exclusiveOn gates (Microsoft inshellisense shows
                // dependsOn options regardless of whether the dependency is set)
                var times_used: usize = 0;
                for (opt.names) |n| {
                    times_used += filter.countAccepted(result.accepted_option_tokens, n);
                }
                if (times_used >= opt.repeatLimit()) continue;
                var excluded = false;
                for (opt.exclusive_on) |x| {
                    if (filter.optionSatisfied(result.persistent_options, result.accepted_option_tokens, x)) {
                        excluded = true;
                        break;
                    }
                }
                if (excluded) continue;
                if (result.positional_args_consumed and
                    result.subcommand.parser_directives.options_must_precede_arguments) continue;
                const name = filter.pickPrimary(opt.names, partial) orelse continue;
                try candidates.append(alloc, .{
                    .name = name,
                    .all_names = opt.names,
                    .description = opt.description,
                    .suggestion_type = .option,
                    .priority = opt.priority orelse 45,
                    .display_name = opt.display_name,
                    .icon = opt.icon,
                    .deprecated = opt.deprecated,
                });
            }
        }

        // Arg-driven suggestions: arg.suggestions + templates + generators
        // (Go gen.SuggestionsForArg). cwd also feeds filepaths/folders.
        if (result.active_arg) |a| {
            // Token context = (cwd, line before this token) hashed fnv1a64 —
            // keystrokes within one token share it, so a script generator
            // runs once per token, not once per character.
            const typed_token = if (result.active_partial) |p| p.token_length else 0;
            const line_runes = countRunes(line);
            const before_token = line_runes - @min(line_runes, typed_token);
            var h = std.hash.Fnv1a_64.init();
            h.update(cwd);
            h.update(runePrefixBytes(line, before_token));
            const token_context = h.final();

            const help_subs = if (result.parent_subcommand) |p| p.subcommands else result.subcommand.subcommands;
            const gen_out = try gen.suggestionsForArg(alloc, a, cwd, partial, e.history, help_subs, token_context);
            try candidates.appendSlice(alloc, gen_out);

            // isCommand arg with a partial: surface matching command names.
            if (a.is_command and partial.len > 0) {
                for (e.registry.names()) |name| {
                    if (std.mem.startsWith(u8, name, partial) and std.mem.indexOfScalar(u8, name, '/') == null) {
                        try candidates.append(alloc, .{ .name = name, .suggestion_type = .subcommand, .priority = 50 });
                    }
                }
            }
        }

        // Filter by the effective strategy.
        var strategy = model.FilterStrategy.fromJson(result.subcommand.filter_strategy orelse "");
        if (result.active_arg) |a| {
            if (a.filter_strategy) |fs| {
                if (model.FilterStrategy.fromJson(fs) != .default) strategy = model.FilterStrategy.fromJson(fs);
            }
        }
        const path_base = gen.splitPathPrefix(partial).base;
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (candidates.items) |c| {
            if (c.name.len == 0) continue;
            if (c.suggestion_type == .folder or c.suggestion_type == .file) {
                // path slots match by case-insensitive SUBSTRING on the
                // basename (ls fil -> afile.txt), tolerating a dir prefix.
                if (!filter.ciContains(gen.splitPathPrefix(c.name).base, path_base)) continue;
            } else {
                const name = c.match_name orelse c.name;
                if (!filter.matches(strategy, name, partial)) continue;
            }
            try out.append(alloc, c);
        }

        // Stable sort: exact-case prefix first, then priority descending.
        const Ctx = struct { partial: []const u8 };
        std.sort.insertion(model.Suggestion, out.items, Ctx{ .partial = partial }, struct {
            fn lessThan(ctx: Ctx, a: model.Suggestion, b: model.Suggestion) bool {
                const ea = std.mem.startsWith(u8, a.name, ctx.partial);
                const eb = std.mem.startsWith(u8, b.name, ctx.partial);
                if (ea != eb) return ea;
                return priorityOf(b) < priorityOf(a);
            }
        }.lessThan);

        rankMatchingPaths(out.items, partial, path_base);

        return dedupByName(alloc, out.items) catch out.items;
    }

    /// Every registered command whose name starts with the partial,
    /// alphabetical (bundle keys are already sorted).
    fn topLevelNameMatches(e: Engine, alloc: Allocator, partial: []const u8) ![]model.Suggestion {
        if (partial.len == 0) return &.{};
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (e.registry.names()) |name| {
            // Skip nested path-keys like aws/ec2: sub-spec load targets.
            if (std.mem.indexOfScalar(u8, name, '/') != null) continue;
            if (!ciStartsWith(name, partial)) continue;
            const root = e.registry.rootMeta(name) orelse continue;
            try out.append(alloc, .{
                .name = name,
                .all_names = root.names,
                .suggestion_type = .subcommand,
                .priority = root.priority orelse 40,
                .icon = root.icon,
            });
        }
        return dedupByName(alloc, out.items) catch out.items;
    }
};

fn priorityOf(s: model.Suggestion) u8 {
    return s.priorityOr(50);
}

/// Counts UTF-8 runes (Go len([]rune(s))). A continuation byte never starts
/// a rune, so counting non-continuation bytes is the rune count.
pub fn countRunes(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if ((c & 0xC0) != 0x80) n += 1;
    }
    return n;
}

/// The byte prefix of the first `n` runes (Go byteLenOfRuneCount(s, n)):
/// the memo's token context hashes cwd + everything the user typed before
/// the current token.
pub fn runePrefixBytes(s: []const u8, n: usize) []const u8 {
    var runes: usize = 0;
    for (s, 0..) |c, i| {
        if (runes == n) return s[0..i];
        if ((c & 0xC0) != 0x80) runes += 1;
    }
    return s;
}

/// rankMatchingPaths reorders the candidates within each (priority,
/// exact-case-prefix) group: file/folder slots rank exact case-insensitive
/// basename match first, then prefix match, then everything else; within a
/// quality rank, the shorter name wins. Non-path entries keep their place.
fn rankMatchingPaths(candidates: []model.Suggestion, partial: []const u8, query: []const u8) void {
    if (query.len == 0) return;
    var buf: [512]u8 = undefined;
    if (query.len > buf.len) return;
    var query_lower: [512]u8 = undefined;
    for (query, 0..) |c, i| query_lower[i] = std.ascii.toLower(c);
    const query_folded = query_lower[0..query.len];

    var i: usize = 0;
    while (i < candidates.len) {
        var j = i + 1;
        while (j < candidates.len and
            priorityOf(candidates[j]) == priorityOf(candidates[i]) and
            std.mem.startsWith(u8, candidates[j].name, partial) ==
                std.mem.startsWith(u8, candidates[i].name, partial))
        {
            j += 1;
        }
        const quality = struct {
            fn of(c: model.Suggestion, q: []const u8, b: []u8) i32 {
                if (c.suggestion_type != .file and c.suggestion_type != .folder)
                    return -1; // not a path slot: keep position
                const base = gen.splitPathPrefix(c.name).base;
                const folded = lowerIntoBuf(b, base) orelse return 2;
                if (std.mem.eql(u8, folded, q)) return 0;
                if (std.mem.startsWith(u8, folded, q)) return 1;
                return 2;
            }
        };
        const QualityCtx = struct { q: []const u8, buf: *[512]u8 };
        std.sort.insertion(model.Suggestion, candidates[i..j], QualityCtx{
            .q = query_folded,
            .buf = &buf,
        }, struct {
            fn lessThan(ctx: QualityCtx, a: model.Suggestion, b: model.Suggestion) bool {
                const qa = quality.of(a, ctx.q, ctx.buf);
                const qb = quality.of(b, ctx.q, ctx.buf);
                if (qa != qb) {
                    if (qa < 0) return false; // non-path sinks
                    if (qb < 0) return true;
                    return qa < qb;
                }
                if (qa < 0) return false;
                return countRunes(a.name) < countRunes(b.name);
            }
        }.lessThan);
        i = j;
    }
}

fn lowerIntoBuf(buf: []u8, s: []const u8) ?[]const u8 {
    if (s.len > buf.len) return null;
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..s.len];
}

fn ciStartsWith(s: []const u8, prefix: []const u8) bool {
    if (prefix.len > s.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn endsWithWhitespace(s: []const u8) bool {
    return s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t');
}

fn partialMatchesOption(result: resolver.ResolveResult, partial: []const u8) bool {
    if (partial.len == 0) return false;
    for (result.persistent_options) |opt| {
        for (opt.names) |name| {
            if (ciStartsWith(name, partial)) return true;
        }
    }
    return false;
}

/// Dedup keeps the first occurrence of each name, capped.
fn dedupByName(alloc: Allocator, v: []model.Suggestion) ![]model.Suggestion {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (v) |s| {
        if (out.items.len >= max_suggestions_per_request) break;
        if (seen.contains(s.name)) continue;
        try seen.put(alloc, s.name, {});
        try out.append(alloc, s);
    }
    return out.items;
}

test "git ch top suggestion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(std.testing.allocator);
    defer reg.deinit();
    const e = Engine{ .registry = &reg };
    const c = try e.completion(a, "git ch");
    try std.testing.expectEqualStrings("checkout", c.suggestions[0].name);
    try std.testing.expectEqualStrings("ch", c.active_token.?.token);
    try std.testing.expectEqual(@as(usize, 2), c.suggestions.len);
}

test "git trailing space ranks subcommands then options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(std.testing.allocator);
    defer reg.deinit();
    const e = Engine{ .registry = &reg };
    const c = try e.completion(a, "git ");
    try std.testing.expectEqualStrings("archive", c.suggestions[0].name);
    // options only after a subcommand level partial
    const c2 = try e.completion(a, "git status --l");
    try std.testing.expectEqualStrings("--long", c2.suggestions[0].name);
}

test "argument description for the active arg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(std.testing.allocator);
    defer reg.deinit();
    const e = Engine{ .registry = &reg };
    const c = try e.completion(a, "git checkout fe");
    try std.testing.expectEqualStrings("Branch, file, tag or commit to switch to", c.argument_description.?);
    // typing an option is not filling the argument
    const c2 = try e.completion(a, "git checkout --qu");
    try std.testing.expect(c2.argument_description == null);
}

test "first word completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(std.testing.allocator);
    defer reg.deinit();
    const e = Engine{ .registry = &reg };
    const c = try e.completion(a, "gi");
    try std.testing.expectEqualStrings("gibo", c.suggestions[0].name); // bundle-sorted, all priority 40
    for (c.suggestions) |s| {
        try std.testing.expect(std.mem.startsWith(u8, s.name, "gi"));
    }
    const c2 = try e.completion(a, "docker ");
    try std.testing.expect(c2.suggestions.len > 0);
    // alias resolves as a root spec
    const c3 = try e.completion(a, "docker bui");
    try std.testing.expectEqualStrings("build", c3.suggestions[0].name);
}
