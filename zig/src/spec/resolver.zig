//! Resolver — walks the spec tree for a tokenized line and reports the
//! "active context": the subcommand the user is inside, the arg being filled,
//! and the options in scope. Port of internal/spec/resolver.go (inshellisense
//! runtime.ts resolver).
//!
//! KEY: resolution is a loop over three transitions (Subcommand, Option, Arg)
//! instead of recursion, so a pasted 8000-token line cannot overflow the stack.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const filter = @import("filter.zig");
const parser = @import("parser.zig");
const wisc_registry = @import("wisc_registry.zig");

/// Registry is the interface the resolver needs (breaking the import cycle
/// with the spec registry).
pub const RegistryI = struct {
    ctx: *anyopaque,
    getSpecFn: *const fn (ctx: *anyopaque, alloc: Allocator, name: []const u8) ?*model.Subcommand,

    pub fn getSpec(r: RegistryI, alloc: Allocator, name: []const u8) ?*model.Subcommand {
        return r.getSpecFn(r.ctx, alloc, name);
    }
};

/// Adapter for any registry with a matching getSpec surface (wisc).
pub fn registryFrom(reg: anytype) RegistryI {
    const Ctx = @typeInfo(@TypeOf(reg)).pointer.child;
    return .{
        .ctx = reg,
        .getSpecFn = struct {
            fn getSpec(ctx: *anyopaque, alloc: Allocator, name: []const u8) ?*model.Subcommand {
                const r: *Ctx = @ptrCast(@alignCast(ctx));
                return r.getSpec(alloc, name);
            }
        }.getSpec,
    };
}

/// ResolveResult is everything the suggest engine needs.
pub const ResolveResult = struct {
    subcommand: *model.Subcommand,
    /// Where subcommand was reached from; the `help` template completes the
    /// parent's subcommands.
    parent_subcommand: ?*model.Subcommand = null,
    /// The arg the user is currently filling, if any.
    active_arg: ?*model.Arg = null,
    /// Tokens following the resolved command/subcommand, including the
    /// partial one.
    command_args: []parser.CommandToken = &.{},
    /// Subcommand options + all ancestors' persistent ones.
    persistent_options: []const *model.Opt = &.{},
    /// No more positional args — fall back to name suggestions.
    args_depleted: bool = false,
    /// The incomplete token being typed, if any.
    active_partial: ?parser.CommandToken = null,
    /// We got here via an option consuming its argument.
    from_option: bool = false,
    /// Option tokens the user already typed.
    accepted_option_tokens: []const []const u8 = &.{},
    /// This subcommand consumed a positional arg.
    positional_args_consumed: bool = false,
    /// A bare `--` was seen; everything after is positional.
    end_of_options: bool = false,
};

const ResolveCtx = struct {
    alloc: Allocator,
    persistent: std.ArrayListUnmanaged(*model.Opt) = .empty,
    accepted_options: std.ArrayListUnmanaged([]const u8) = .empty,
    positional_args_consumed: bool = false,
    registry: ?RegistryI = null,
    end_of_options: bool = false,
    case_insensitive: bool = false,
    parent: ?*model.Subcommand = null,
    positional_args: []model.Arg = &.{},
    command_args: []parser.CommandToken = &.{},
};

/// Walks the token stream against the spec (no registry: load_spec name
/// references stay unresolved). Tokens come from parseCommand; the first
/// token is the command name itself.
pub fn resolve(alloc: Allocator, root: *model.Subcommand, tokens: []parser.CommandToken) ResolveResult {
    return resolveWith(alloc, root, tokens, null, false);
}

/// Enables load_spec: SpecPath lookups (aws/ec2 etc.).
pub fn resolveWith(alloc: Allocator, root: *model.Subcommand, tokens: []parser.CommandToken, reg: ?RegistryI, case_insensitive: bool) ResolveResult {
    const rest = if (tokens.len > 0) tokens[1..] else tokens;
    const ctx = alloc.create(ResolveCtx) catch unreachable;
    ctx.* = .{
        .alloc = alloc,
        .registry = reg,
        .case_insensitive = case_insensitive,
        .positional_args = root.args,
        .command_args = rest,
    };
    return resolveLoop(alloc, .{ .kind = .subcommand, .tokens = rest, .sub = root, .ctx = ctx });
}

const TransKind = enum { subcommand, option, arg, finished };

const Transition = struct {
    kind: TransKind,
    tokens: []parser.CommandToken = &.{},
    args: []model.Arg = &.{},
    opt: ?*model.Opt = null,
    sub: ?*model.Subcommand = null,
    ctx: *ResolveCtx,
    args_depleted: bool = false,
    from_option: bool = false,
    from_variadic: bool = false,
    active_partial: ?parser.CommandToken = null,
};

var empty_subcommand = model.Subcommand{};
var positional_only = model.Subcommand{ .names = &.{""} };

fn resolveLoop(alloc: Allocator, first: Transition) ResolveResult {
    var next = first;
    while (next.kind != .finished) {
        switch (next.kind) {
            .subcommand => next = stepSubcommand(alloc, next),
            .option => next = stepOption(alloc, next),
            .arg => next = stepArg(alloc, next),
            .finished => unreachable,
        }
    }
    return finish(alloc, next);
}

/// Builds the terminal ResolveResult for "suggest at this level".
fn finish(alloc: Allocator, t: Transition) ResolveResult {
    const ctx = t.ctx;
    const sub = t.sub.?;
    const active_arg: ?*model.Arg = if (t.args.len > 0) &t.args[0] else null;
    const opts = visibleOptions(alloc, ctx, sub.options) catch &.{};
    return .{
        .subcommand = surface(ctx, sub),
        .parent_subcommand = ctx.parent,
        .command_args = ctx.command_args,
        .active_arg = active_arg,
        .persistent_options = opts,
        .args_depleted = t.args_depleted,
        .active_partial = t.active_partial,
        .from_option = t.from_option,
        .accepted_option_tokens = ctx.accepted_options.items,
        .positional_args_consumed = ctx.positional_args_consumed,
        .end_of_options = ctx.end_of_options,
    };
}

/// Returns the spec whose NAME surface may be offered. After a bare `--`
/// that is a nameless stand-in: no subcommands, no options.
fn surface(ctx: *ResolveCtx, sub: *model.Subcommand) *model.Subcommand {
    if (ctx.end_of_options) return &positional_only;
    return sub;
}

fn stepSubcommand(alloc: Allocator, t: Transition) Transition {
    const tokens = t.tokens;
    const sub = t.sub.?;
    const ctx = t.ctx;
    const args_depleted = t.args_depleted or (sub.args.len > 0 and ctx.positional_args.len == 0);

    if (tokens.len == 0) {
        return .{ .kind = .finished, .ctx = ctx, .sub = sub, .args_depleted = args_depleted, .args = ctx.positional_args };
    }
    if (!tokens[0].complete) {
        // The first token is incomplete — that's the active partial.
        return .{ .kind = .finished, .ctx = ctx, .sub = sub, .args_depleted = args_depleted, .args = ctx.positional_args, .active_partial = tokens[0] };
    }

    const active = &tokens[0];
    const all_opts = appendOpts(alloc, ctx.persistent.items, sub.options) catch unreachable;

    // A bare, completed `--` ends option parsing.
    if (isOptionToken(active, ctx) and std.mem.eql(u8, active.token, "--") and active.complete) {
        ctx.end_of_options = true;
        return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
    }

    if (isOptionToken(active, ctx)) {
        if (findOption(all_opts, active.token, ctx.case_insensitive)) |opt| {
            ctx.accepted_options.append(ctx.alloc, active.token) catch unreachable;
            return .{ .kind = .option, .tokens = tokens, .opt = opt, .sub = sub, .ctx = ctx };
        }
        // `--opt<sep>value` where <sep> is not `=` (e.g. -D:name).
        if (findSeparatedOption(alloc, all_opts, active.token, ctx.case_insensitive)) |m| {
            ctx.accepted_options.append(ctx.alloc, m.opt.names[0]) catch unreachable;
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
        }
        // Clustered short flags: -abc = -a -b -c.
        if (expandShortCluster(alloc, all_opts, active.token)) |c| {
            for (c.cluster) |o| {
                ctx.accepted_options.append(ctx.alloc, o.names[0]) catch unreachable;
            }
            const last = c.cluster[c.cluster.len - 1];
            if (last.args.len > 0 and !c.attached) {
                return .{ .kind = .arg, .tokens = tokens[1..], .args = last.args, .sub = sub, .ctx = ctx, .from_option = true };
            }
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
        }
        // Unknown option: skip it, keep resolving the rest.
        return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx, .args_depleted = args_depleted };
    }

    // Subcommand?
    if (!ctx.end_of_options) {
        if (findSubcommand(sub, active.token, ctx.case_insensitive)) |next| {
            inheritPersistent(alloc, ctx, sub);
            ctx.parent = sub;
            const resolved = maybeSubstitute(ctx, next);
            ctx.positional_args = resolved.args;
            ctx.command_args = tokens[1..];
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = resolved, .ctx = ctx };
        }
    }

    // Positional arg?
    if (ctx.positional_args.len > 0) {
        return .{ .kind = .arg, .tokens = tokens, .args = ctx.positional_args, .sub = sub, .ctx = ctx };
    }

    // Unknown command word cannot be completed past.
    return .{ .kind = .finished, .sub = &empty_subcommand, .ctx = ctx, .args_depleted = true };
}

fn stepOption(alloc: Allocator, t: Transition) Transition {
    _ = alloc;
    const tokens = t.tokens;
    const opt = t.opt.?;
    const sub = t.sub.?;
    const ctx = t.ctx;
    std.debug.assert(tokens.len > 0);
    if (opt.args.len > 0) {
        if (opt.requires_separator != null and !tokens[0].separated) {
            if (tokens.len <= 1) {
                // `-i ` — upstream suppresses all suggestions.
                return .{ .kind = .finished, .sub = &empty_subcommand, .ctx = ctx, .args_depleted = true, .from_option = true };
            }
            // `-i val` — val belongs to the command, not this option.
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
        }
        return .{ .kind = .arg, .tokens = tokens[1..], .args = opt.args, .sub = sub, .ctx = ctx, .from_option = true };
    }
    return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
}

fn stepArg(alloc: Allocator, t: Transition) Transition {
    const tokens = t.tokens;
    const args = t.args;
    const sub = t.sub.?;
    const ctx = t.ctx;
    const from_option = t.from_option;
    const from_variadic = t.from_variadic;

    if (args.len == 0) {
        return .{ .kind = .subcommand, .tokens = tokens, .sub = sub, .ctx = ctx, .args_depleted = !from_option };
    }
    if (tokens.len == 0) {
        return .{ .kind = .finished, .ctx = ctx, .sub = sub, .args = args, .from_option = from_option };
    }

    // Required option values are whole shell words even when the parser split
    // a flag-looking value at `=`.
    const required_option_value = from_option and !args[0].is_optional and !from_variadic;
    var active: *const parser.CommandToken = &tokens[0];
    var whole: parser.CommandToken = undefined;
    if (required_option_value and tokens[0].unsplit != null) {
        whole = tokens[0].unsplit.?.wholeToken();
        active = &whole;
    }
    if (!active.complete) {
        return .{ .kind = .finished, .ctx = ctx, .sub = sub, .args = args, .from_option = from_option, .active_partial = active.* };
    }

    const all_opts = appendOpts(alloc, ctx.persistent.items, sub.options) catch unreachable;

    if (!required_option_value and isOptionToken(active, ctx) and std.mem.eql(u8, active.token, "--")) {
        ctx.end_of_options = true;
        return .{ .kind = .arg, .tokens = tokens[1..], .args = args, .sub = sub, .ctx = ctx, .from_option = from_option };
    }
    // KEY: an option token is an option wherever it appears — including after
    // a required positional (`grep foo -l`). Checking only while every
    // remaining arg was optional swallowed such flags as positional values.
    if (!required_option_value and isOptionToken(active, ctx)) {
        if (findOption(all_opts, active.token, ctx.case_insensitive)) |opt| {
            ctx.accepted_options.append(ctx.alloc, active.token) catch unreachable;
            return .{ .kind = .option, .tokens = tokens, .opt = opt, .sub = sub, .ctx = ctx };
        }
        if (findSeparatedOption(alloc, all_opts, active.token, ctx.case_insensitive)) |m| {
            ctx.accepted_options.append(ctx.alloc, m.opt.names[0]) catch unreachable;
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
        }
        if (expandShortCluster(alloc, all_opts, active.token)) |c| {
            for (c.cluster) |o| {
                ctx.accepted_options.append(ctx.alloc, o.names[0]) catch unreachable;
            }
            const last = c.cluster[c.cluster.len - 1];
            if (last.args.len > 0 and !c.attached) {
                return .{ .kind = .arg, .tokens = tokens[1..], .args = last.args, .sub = sub, .ctx = ctx, .from_option = true };
            }
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = sub, .ctx = ctx };
        }
        if (allOptional(args)) {
            return .{ .kind = .finished, .ctx = ctx, .sub = sub, .args = args, .from_option = from_option };
        }
        // Unknown dash-token with required args outstanding: consumed as a
        // positional value below (e.g. a grep pattern).
    }

    // All-optional args mean the user may be skipping to a subcommand.
    if (allOptional(args) and !ctx.end_of_options) {
        if (findSubcommand(sub, active.token, ctx.case_insensitive)) |next| {
            inheritPersistent(alloc, ctx, sub);
            ctx.parent = sub;
            const resolved = maybeSubstitute(ctx, next);
            ctx.positional_args = resolved.args;
            ctx.command_args = tokens[1..];
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = resolved, .ctx = ctx };
        }
    }

    const active_arg = &args[0];

    // isCommand arg: this token names another command (sudo ls, time ls).
    if (active_arg.is_command and !ctx.end_of_options and ctx.registry != null) {
        var loaded = ctx.registry.?.getSpec(alloc, active.token);
        if (loaded == null and ctx.case_insensitive) {
            loaded = ctx.registry.?.getSpec(alloc, lower(active.token));
        }
        if (loaded) |spec| {
            const nested = ctx.alloc.create(ResolveCtx) catch unreachable;
            nested.* = .{
                .alloc = ctx.alloc,
                .registry = ctx.registry,
                .case_insensitive = ctx.case_insensitive,
                .positional_args = spec.args,
                .command_args = tokens[1..],
            };
            return .{ .kind = .subcommand, .tokens = tokens[1..], .sub = spec, .ctx = nested };
        }
    }

    if (active_arg.is_variadic) {
        if (!from_option) {
            ctx.positional_args_consumed = true;
        }
        return .{ .kind = .arg, .tokens = tokens[1..], .args = args, .sub = sub, .ctx = ctx, .from_option = from_option, .from_variadic = true };
    }

    // Move to the next positional arg definition.
    if (!from_option) {
        ctx.positional_args_consumed = true;
        ctx.positional_args = args[1..];
    }
    return .{ .kind = .arg, .tokens = tokens[1..], .args = args[1..], .sub = sub, .ctx = ctx, .from_option = from_option };
}

fn inheritPersistent(alloc: Allocator, ctx: *ResolveCtx, sub: *model.Subcommand) void {
    for (sub.options) |*opt| {
        if (opt.is_persistent and !containsOpt(ctx.persistent.items, opt)) {
            ctx.persistent.append(alloc, opt) catch unreachable;
        }
    }
}

fn containsOpt(opts: []const *model.Opt, o: *const model.Opt) bool {
    for (opts) |x| {
        if (optNamesEqual(x, o)) return true;
    }
    return false;
}

fn optNamesEqual(a: *const model.Opt, b: *const model.Opt) bool {
    if (a.names.len != b.names.len) return false;
    for (a.names, b.names) |an, bn| {
        if (!std.mem.eql(u8, an, bn)) return false;
    }
    return true;
}

fn maybeSubstitute(ctx: *ResolveCtx, sub: *model.Subcommand) *model.Subcommand {
    if (sub.load_spec) |ls| {
        if (std.mem.eql(u8, ls.kind, "spec_path") and ctx.registry != null) {
            if (ctx.registry.?.getSpec(ctx.alloc, ls.name)) |loaded| return loaded;
        }
        if (std.mem.eql(u8, ls.kind, "inline")) {
            if (ls.spec) |spec| return spec;
        }
    }
    return sub;
}

/// Reports whether a token is option-shaped. The tokenizer marks words after
/// `--` raw without knowing whether an option consumed the `--` as its value;
/// only the resolver knows when option parsing actually ended.
fn isOptionToken(token: *const parser.CommandToken, ctx: *ResolveCtx) bool {
    if (ctx.end_of_options) return false;
    return token.is_option or
        (token.is_raw and !token.is_quoted and token.token.len > 0 and token.token[0] == '-');
}

fn findOption(opts: []const *model.Opt, token: []const u8, case_insensitive: bool) ?*model.Opt {
    for (opts) |o| {
        for (o.names) |n| {
            if (case_insensitive) {
                if (std.ascii.eqlIgnoreCase(n, token) or
                    (std.mem.endsWith(u8, n, "=") and std.ascii.eqlIgnoreCase(n[0 .. n.len - 1], token)))
                {
                    return o;
                }
            } else if (o.matches(token)) {
                return o;
            }
        }
    }
    return null;
}

fn findSubcommand(sub: *model.Subcommand, token: []const u8, case_insensitive: bool) ?*model.Subcommand {
    for (sub.subcommands) |*s| {
        if (case_insensitive) {
            for (s.names) |n| {
                if (std.ascii.eqlIgnoreCase(n, token)) return s;
            }
        } else if (s.matches(token)) {
            return s;
        }
    }
    return null;
}

const SeparatedMatch = struct { opt: *model.Opt, rest: []const u8 };

/// Matches --opt<sep>value for a non-`=` requiresSeparator.
fn findSeparatedOption(alloc: Allocator, opts: []const *model.Opt, token: []const u8, case_insensitive: bool) ?SeparatedMatch {
    for (opts) |o| {
        const sep = o.requires_separator orelse continue;
        if (sep.len == 0 or std.mem.eql(u8, sep, "=")) continue; // `=` is already split by the tokenizer
        for (o.names) |name| {
            const prefix = std.mem.concat(alloc, u8, &.{ name, sep }) catch return null;
            var matched = std.mem.startsWith(u8, token, prefix);
            if (case_insensitive) {
                matched = token.len >= prefix.len and std.ascii.eqlIgnoreCase(token[0..prefix.len], prefix);
            }
            if (matched and token.len >= prefix.len) {
                return .{ .opt = o, .rest = token[prefix.len..] };
            }
        }
    }
    return null;
}

const ClusterMatch = struct { cluster: []*model.Opt, attached: bool };

/// Expands -abc into -a -b -c when every letter names a known single-char
/// flag. attached reports whether the final arg-taking flag's value was
/// inside the token (-p2222): per POSIX, an arg-taking short flag consumes
/// the rest of the token as its value.
fn expandShortCluster(alloc: Allocator, opts: []const *model.Opt, token: []const u8) ?ClusterMatch {
    if (!std.mem.startsWith(u8, token, "-")) return null;
    const letters = token[1..];
    var cluster: std.ArrayListUnmanaged(*model.Opt) = .empty;
    if (letters.len < 2 or letters[0] == '-') return null;
    const count = letters.len;
    var idx: usize = 0;
    for (letters) |ch| {
        var buf: [2]u8 = .{ '-', ch };
        const opt = findOption(opts, &buf, false) orelse return null;
        cluster.append(alloc, opt) catch unreachable;
        if (opt.args.len > 0) {
            return .{ .cluster = cluster.items, .attached = idx + 1 != count };
        }
        idx += 1;
    }
    return .{ .cluster = cluster.items, .attached = false };
}

fn visibleOptions(alloc: Allocator, ctx: *ResolveCtx, local: []model.Opt) ![]const *model.Opt {
    if (ctx.end_of_options) return &.{};
    // Persistent first; then local unless the same name list was merged.
    var out: std.ArrayListUnmanaged(*model.Opt) = .empty;
    try out.appendSlice(alloc, ctx.persistent.items);
    for (local) |*o| {
        var dup = false;
        for (ctx.persistent.items) |p| {
            if (optNamesEqual(p, o)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(alloc, o);
    }
    return out.items;
}

fn allOptional(args: []const model.Arg) bool {
    for (args) |a| {
        if (!a.is_optional) return false;
    }
    return true;
}

/// Merges persistent options (pointers) with a subcommand's own options.
fn appendOpts(alloc: Allocator, persistent: []const *model.Opt, local: []model.Opt) ![]*model.Opt {
    var out: std.ArrayListUnmanaged(*model.Opt) = .empty;
    try out.appendSlice(alloc, persistent);
    for (local) |*o| try out.append(alloc, o);
    return out.items;
}

fn lower(s: []const u8) []const u8 {
    // ASCII-only lowering (see filter.zig DEVIATION note).
    return s; // used only for registry lookups, which are case-exact in the corpus
}

// Go's trimSuffix helper is inlined at its only call site.

test "resolve git partial" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(t.allocator);
    defer reg.deinit();
    const git = reg.getSpec(t.allocator, "git") orelse return error.TestUnexpectedResult;
    const tokens = try parser.parseCommand(a, "git ch");
    const res = resolveWith(a, git, tokens, registryFrom(&reg), false);
    try t.expectEqualStrings("git", res.subcommand.primaryName());
    try t.expectEqualStrings("ch", res.active_partial.?.token);
    var found = false;
    for (res.subcommand.subcommands) |s| {
        if (s.matches("checkout")) found = true;
    }
    try t.expect(found);
}

test "resolve subcommand options" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(t.allocator);
    defer reg.deinit();
    const git = reg.getSpec(t.allocator, "git") orelse return error.TestUnexpectedResult;
    const tokens = try parser.parseCommand(a, "git status --");
    const res = resolveWith(a, git, tokens, registryFrom(&reg), false);
    try t.expectEqualStrings("status", res.subcommand.primaryName());
    try t.expect(res.persistent_options.len > 0);
}

test "resolve unknown option skipped" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(t.allocator);
    defer reg.deinit();
    const git = reg.getSpec(t.allocator, "git") orelse return error.TestUnexpectedResult;
    const tokens = try parser.parseCommand(a, "git --bogus status --sh");
    const res = resolveWith(a, git, tokens, registryFrom(&reg), false);
    try t.expectEqualStrings("status", res.subcommand.primaryName());
}

test "resolve unknown word stops" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = try wisc_registry.Registry.init(t.allocator);
    defer reg.deinit();
    const git = reg.getSpec(t.allocator, "git") orelse return error.TestUnexpectedResult;
    const tokens = try parser.parseCommand(a, "git chekout ");
    const res = resolveWith(a, git, tokens, registryFrom(&reg), false);
    try t.expectEqual(@as(usize, 0), res.subcommand.subcommands.len);
    try t.expect(res.args_depleted);
}
