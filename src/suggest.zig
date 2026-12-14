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

    /// Computes suggestions for a command line.
    ///
    /// KEY: matching is case-insensitive everywhere, but the final sort puts
    /// EXACT-case prefix matches above higher-priority case-mismatched ones,
    /// so typing -l ranks -l above -L — the ghost is always the spelling you
    /// typed.
    pub fn completion(e: Engine, alloc: Allocator, line: []const u8) !Completion {
        const tokens = try parser.parseCommandFor(alloc, line, e.flavor);
        var active_token: ?parser.CommandToken = null;
        if (tokens.len > 0 and !tokens[tokens.len - 1].complete)
            active_token = tokens[tokens.len - 1];
        if (tokens.len == 0) return .{ .active_token = null };

        const trailing_space = endsWithWhitespace(line);
        var suggestions: []model.Suggestion = &.{};

        // First-word completion: exactly one token, no trailing space — the
        // user is still typing the command name.
        if (tokens.len == 1 and !trailing_space) {
            suggestions = try e.topLevelNameMatches(alloc, tokens[0].token);
        } else {
            suggestions = try e.suggestionsFor(alloc, tokens, trailing_space, &active_token);
        }
        return .{ .suggestions = suggestions, .active_token = active_token };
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

    fn suggestionsFor(e: Engine, alloc: Allocator, tokens: []parser.CommandToken, trailing_space: bool, active_token: *?parser.CommandToken) ![]model.Suggestion {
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
            if (result.active_arg) |a| {
                if (a.description orelse a.name) |d| {
                    // argument description (JSON mode uses it)
                    _ = d;
                }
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
                // repeat / exclusiveOn / dependsOn gates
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
                var missing_dep = opt.depends_on.len > 0;
                if (missing_dep) {
                    for (opt.depends_on) |d| {
                        if (filter.optionSatisfied(result.persistent_options, result.accepted_option_tokens, d)) {
                            missing_dep = false;
                            break;
                        }
                    }
                }
                if (missing_dep) continue;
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

        // Arg-driven suggestions. (Generators/file templates are not wired
        // into the text CLI yet; isCommand surfaces matching commands.)
        if (result.active_arg) |a| {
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
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (candidates.items) |c| {
            if (c.name.len == 0) continue;
            if (!filter.matches(strategy, c.name, partial)) continue;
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
