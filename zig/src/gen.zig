//! gen — dynamic suggestion sources: script generators, built-in templates
//! (filepaths, folders, history, help), glob expansion and project-file
//! readers. Port of internal/gen/gen.go.
//!
//! DEVIATIONS from Go (kept intentionally, same rule as spec/filter.zig):
//! - Lowercasing folds ASCII only; non-ASCII compares byte-exact.
//! - TrimSpace folds ASCII whitespace only.
//! - The token memo keys a script generator by the spec's generator pointer
//!   (Go: fmt.Sprintf("%p", g.Script)); both are stable per loaded spec.
//! - runCommand wraps sh/exec with fork+execvp and reaps via waitpid; Go
//!   treats a non-zero exit as failure (cmd.Output() errors), so we do too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const model = @import("spec/model.zig");
const win = if (builtin.os.tag == .windows) @import("platform/windows.zig") else struct {};

/// Blocking debug io (repo pattern: history.zig / session.zig).
const sys_io: std.Io = std.Options.debug_io;

/// MAX generator output accepted from one script (over the cap → discarded).
pub const max_generator_output: usize = 4 << 20; // 4 MiB

const ascii_ws = " \t\r\n\x0c\x0b";

// ----------------------------------------------------------------------------
// Token memo — keystrokes within one token share a context, so a generator
// runs once per token, not once per character.

const memo_max_contexts = 4;
const memo_max_entries = 32;
/// var so the test suite can shrink the TTL.
var memo_max_age_ms: i64 = 30_000;

const memo_gpa = std.heap.c_allocator;

const MemoEntry = struct {
    gen_id: usize,
    /// Lives in the entry's own arena.
    value: []model.Suggestion,
    arena: *std.heap.ArenaAllocator,
    created_at_ms: i64,
};

const MemoCtx = struct {
    key: u64,
    touched_ms: i64,
    entries: std.ArrayListUnmanaged(MemoEntry) = .empty,
};

var memo_ctxs: std.ArrayListUnmanaged(*MemoCtx) = .empty;

/// Spinlock — 0.17 has no blocking std.Thread.Mutex (session.zig's Spin
/// idiom); memo critical sections are pointer stores.
var memo_mu: std.atomic.Value(bool) = .init(false);

fn memoLock() void {
    while (memo_mu.swap(true, .acquire)) {
        std.Thread.yield() catch {};
    }
}

fn memoUnlock() void {
    memo_mu.store(false, .release);
}

pub fn nowMs() i64 {
    return std.Io.Timestamp.now(sys_io, .real).toMilliseconds();
}

/// withTokenContext memoizes one generator's output per token context:
/// keystrokes within one token share (cwd, line-before-token), so a script
/// runs once per token, not once per character.
///
/// `run` must allocate its result from the allocator it is handed — the
/// memo's own arena on a hit-or-store path, the caller's allocator when the
/// memo structures could not be created. The returned slice is always duped
/// into `alloc` so callers never share memo-owned memory.
pub fn withTokenContext(
    alloc: Allocator,
    token_ctx: u64,
    gen_id: usize,
    ctx: anytype,
    comptime run: fn (@TypeOf(ctx), Allocator) ?[]model.Suggestion,
) ![]model.Suggestion {
    const now = nowMs();
    memoLock();
    dropStaleContexts(now);
    var mctx: ?*MemoCtx = findOrCreateCtx(token_ctx, now) catch {
        memoUnlock();
        return run(ctx, alloc) orelse &.{};
    };
    mctx.?.touched_ms = now;
    for (mctx.?.entries.items) |e| {
        if (e.gen_id == gen_id and now - e.created_at_ms < memo_max_age_ms) {
            const v = e.value;
            memoUnlock();
            return dupeSuggestions(alloc, v);
        }
    }
    memoUnlock();

    // MISS: run the generator in a fresh memo-owned arena.
    const arena = memo_gpa.create(std.heap.ArenaAllocator) catch
        return run(ctx, alloc) orelse &.{};
    arena.* = std.heap.ArenaAllocator.init(memo_gpa);
    const value: []model.Suggestion = run(ctx, arena.allocator()) orelse &.{};
    const duped = try dupeSuggestions(alloc, value);

    {
        memoLock();
        defer memoUnlock();
        // re-find the context (it may have been evicted while we were unlocked)
        var mc: ?*MemoCtx = null;
        for (memo_ctxs.items) |c| {
            if (c.key == token_ctx) mc = c;
        }
        if (mc == null) {
            mc = findOrCreateCtx(token_ctx, now) catch null;
        }
        if (mc != null and mc.?.entries.items.len < memo_max_entries) {
            // replace an existing entry for the same generator (Go overwrites)
            var i: usize = 0;
            while (i < mc.?.entries.items.len) {
                if (mc.?.entries.items[i].gen_id == gen_id) {
                    freeMemoEntry(mc.?.entries.items[i]);
                    _ = mc.?.entries.orderedRemove(i);
                } else i += 1;
            }
            mc.?.entries.append(memo_gpa, .{
                .gen_id = gen_id,
                .value = value,
                .arena = arena,
                .created_at_ms = now,
            }) catch {
                arena.deinit();
                memo_gpa.destroy(arena);
            };
            return duped;
        }
        // no room: the arena dies; the caller keeps its dupe.
        arena.deinit();
        memo_gpa.destroy(arena);
        return duped;
    }
}

fn dropStaleContexts(now: i64) void {
    var alive: usize = 0;
    for (memo_ctxs.items) |c| {
        if (now - c.touched_ms < memo_max_age_ms) {
            memo_ctxs.items[alive] = c;
            alive += 1;
        } else {
            freeMemoCtx(c);
        }
    }
    memo_ctxs.shrinkRetainingCapacity(alive);
}

fn findOrCreateCtx(key: u64, now: i64) !*MemoCtx {
    for (memo_ctxs.items) |c| {
        if (c.key == key) return c;
    }
    const fresh = try memo_gpa.create(MemoCtx);
    fresh.* = .{ .key = key, .touched_ms = now };
    memo_ctxs.append(memo_gpa, fresh) catch |err| {
        memo_gpa.destroy(fresh);
        return err;
    };
    while (memo_ctxs.items.len > memo_max_contexts) {
        const evicted = memo_ctxs.orderedRemove(0);
        freeMemoCtx(evicted);
    }
    return fresh;
}

fn freeMemoEntry(e: MemoEntry) void {
    e.arena.deinit();
    memo_gpa.destroy(e.arena);
}

fn freeMemoCtx(c: *MemoCtx) void {
    for (c.entries.items) |e| freeMemoEntry(e);
    c.entries.deinit(memo_gpa);
    memo_gpa.destroy(c);
}

/// Test hook: clears every memoized generator result.
pub fn memoClear() void {
    memoLock();
    defer memoUnlock();
    for (memo_ctxs.items) |c| freeMemoCtx(c);
    memo_ctxs.clearRetainingCapacity();
}

/// Deep-dupes strings a memo-owned suggestion set may carry so the result is
/// safe in the caller's allocator.
fn dupeSuggestions(alloc: Allocator, v: []model.Suggestion) ![]model.Suggestion {
    const out = try alloc.alloc(model.Suggestion, v.len);
    for (v, 0..) |s, i| {
        var c = s;
        c.name = try alloc.dupe(u8, s.name);
        if (s.description) |d| c.description = try alloc.dupe(u8, d);
        if (s.match_name) |m| c.match_name = try alloc.dupe(u8, m);
        if (s.all_names.len > 0) {
            const names = try alloc.alloc([]const u8, s.all_names.len);
            for (s.all_names, 0..) |n, j| names[j] = try alloc.dupe(u8, n);
            c.all_names = names;
        }
        out[i] = c;
    }
    return out;
}

// ----------------------------------------------------------------------------
// Arg assembly

pub fn suggestionsForArg(
    alloc: Allocator,
    arg: *const model.Arg,
    cwd: []const u8,
    partial: []const u8,
    history: ?[]const []const u8,
    help_subcommands: []const model.Subcommand,
    token_ctx: u64,
) ![]model.Suggestion {
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    try out.appendSlice(alloc, arg.suggestions);

    // templates field: plain strings, never adds ".."
    for (arg.templates) |tmpl| {
        try out.appendSlice(alloc, try templateSuggestions(
            alloc, tmpl, cwd, partial, history, help_subcommands, false,
        ));
    }

    for (arg.generators) |*g| {
        if (std.mem.eql(u8, g.kind, "script")) {
            const sc = &(g.script orelse continue);
            const Ctx = struct { s: *const model.Generator.ScriptGen, cwd: []const u8 };
            const got = try withTokenContext(
                alloc, token_ctx, @intFromPtr(g),
                Ctx{ .s = sc, .cwd = cwd },
                struct {
                    fn run(c: Ctx, a: Allocator) ?[]model.Suggestion {
                        return runScriptGen(a, c.s, c.cwd);
                    }
                }.run,
            );
            try out.appendSlice(alloc, got);
        } else if (std.mem.eql(u8, g.kind, "template")) {
            // generator form of a template: folders adds ".."
            try out.appendSlice(alloc, try templateSuggestionsExt(
                alloc, g.template, cwd, partial, history, help_subcommands, true, g.extensions,
            ));
        } else if (std.mem.eql(u8, g.kind, "glob")) {
            try out.appendSlice(alloc, runGlob(alloc, g.pattern, cwd));
        } else if (std.mem.eql(u8, g.kind, "file_exists_then")) {
            try out.appendSlice(alloc, try fileExistsThen(alloc, g, cwd));
        } else if (std.mem.eql(u8, g.kind, "project_file")) {
            try out.appendSlice(alloc, try projectFile(alloc, g.reader, cwd));
        } else {
            // zoxide, docker_images, npm_* … curated-only for now
        }
    }
    return out.items;
}

// ----------------------------------------------------------------------------
// Built-in templates

/// TemplateSuggestions produces one template's suggestions. via_generator is
/// true when the template came from arg.generators (only then folders adds
/// `..`, matching upstream's two call sites).
pub fn templateSuggestions(
    alloc: Allocator,
    tmpl: []const u8,
    cwd: []const u8,
    partial: []const u8,
    history: ?[]const []const u8,
    help_subcommands: []const model.Subcommand,
    via_generator: bool,
) ![]model.Suggestion {
    return templateSuggestionsExt(alloc, tmpl, cwd, partial, history, help_subcommands, via_generator, &.{});
}

/// templateSuggestionsExt adds the generator-level extension filter
/// (Fig's filepaths({extensions}) generator, e.g. node's js/mjs/cjs args).
pub fn templateSuggestionsExt(
    alloc: Allocator,
    tmpl: []const u8,
    cwd: []const u8,
    partial: []const u8,
    history: ?[]const []const u8,
    help_subcommands: []const model.Subcommand,
    via_generator: bool,
    extensions: []const []const u8,
) ![]model.Suggestion {
    if (std.mem.eql(u8, tmpl, "filepaths")) {
        if (extensions.len > 0) return try listExtensionFilepaths(alloc, cwd, partial, extensions);
        return try listPaths(alloc, cwd, partial, false, false);
    }
    if (std.mem.eql(u8, tmpl, "folders"))
        return try listPaths(alloc, cwd, partial, true, via_generator);
    if (std.mem.eql(u8, tmpl, "history")) {
        const hist = history orelse return &.{}; // offline: no live session history
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (hist) |h| {
            try out.append(alloc, .{ .name = h, .suggestion_type = .arg, .priority = 55 });
        }
        return out.items;
    }
    if (std.mem.eql(u8, tmpl, "help")) {
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (help_subcommands) |s| {
            if (s.hidden or s.names.len == 0) continue;
            try out.append(alloc, .{
                .name = s.names[0],
                .all_names = s.names,
                .description = s.description,
                .suggestion_type = .subcommand,
                .priority = s.priority orelse 50,
                .icon = s.icon,
                .deprecated = s.deprecated,
            });
        }
        return out.items;
    }
    return &.{};
}

pub const SplitPath = struct { dir: []const u8, base: []const u8 };

/// SplitPathPrefix splits a typed path prefix into (kept-dir, needle-basename).
pub fn splitPathPrefix(prefix: []const u8) SplitPath {
    if (prefix.len == 0) return .{ .dir = "", .base = "" };
    var slash: ?usize = null;
    for (prefix, 0..) |c, i| {
        if (c == '/' or c == '\\') slash = i;
    }
    const s = slash orelse return .{ .dir = "", .base = prefix };
    return .{ .dir = prefix[0 .. s + 1], .base = prefix[s + 1 ..] };
}

/// listPaths walks cwd (or the typed dir prefix) and returns file/folder
/// suggestions matched by case-insensitive SUBSTRING on the basename —
/// upstream-verified: `ls fil` shows `afile.txt`.
pub fn listPaths(
    alloc: Allocator,
    cwd: []const u8,
    prefix: []const u8,
    dirs_only: bool,
    add_parent: bool,
) ![]model.Suggestion {
    const sp = splitPathPrefix(prefix);
    const base_lower = try alloc.dupe(u8, sp.base);
    for (base_lower, 0..) |c, i| base_lower[i] = std.ascii.toLower(c);

    var target: []const u8 = cwd;
    if (sp.dir.len != 0) {
        const expanded = try expandTilde(alloc, sp.dir);
        if (std.fs.path.isAbsolute(expanded)) {
            target = expanded;
        } else {
            target = try std.fs.path.join(alloc, &.{ cwd, expanded });
        }
    }

    var dir = std.Io.Dir.cwd().openDir(sys_io, target, .{ .iterate = true }) catch return &.{};
    defer dir.close(sys_io);

    const Row = struct { name: []const u8, is_dir: bool };
    var visible: std.ArrayListUnmanaged(Row) = .empty;
    var hidden: std.ArrayListUnmanaged(Row) = .empty;

    var it = dir.iterate();
    while (it.next(sys_io) catch null) |e| {
        const name = try alloc.dupe(u8, e.name);
        var is_dir = e.kind == .directory;
        if (e.kind == .sym_link) {
            if (dir.statFile(sys_io, name, .{})) |st| {
                is_dir = st.kind == .directory;
            } else |_| {}
        }
        if (dirs_only and !is_dir) continue;
        const lower = try alloc.dupe(u8, name);
        for (lower, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        if (std.mem.indexOf(u8, lower, base_lower) == null) continue;
        // dir prefix retained; no trailing slash on dirs
        const full = try std.fmt.allocPrint(alloc, "{s}{s}", .{ sp.dir, name });
        const r = Row{ .name = full, .is_dir = is_dir };
        if (name.len > 0 and name[0] == '.' and
            !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."))
        {
            try hidden.append(alloc, r);
        } else {
            try visible.append(alloc, r);
        }
    }

    const byName = struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan;
    std.sort.pdq(Row, visible.items, {}, byName);
    std.sort.pdq(Row, hidden.items, {}, byName);

    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (visible.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = if (r.is_dir) .folder else .file,
        .priority = 55,
        .external = true,
    });
    for (hidden.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = if (r.is_dir) .folder else .file,
        .priority = 55,
        .external = true,
    });

    if (add_parent and sp.dir.len == 0) {
        // ".." sorts last (priority 50) and only when it matches the needle
        if (std.mem.indexOf(u8, "..", base_lower) != null) {
            try out.append(alloc, .{
                .name = "..",
                .suggestion_type = .folder,
                .priority = 50,
                .external = true,
            });
        }
    }
    return out.items;
}

/// listExtensionFilepaths mirrors Fig's filepaths generator with extensions:
/// matching files first (visible, hidden), then folders (visible, hidden),
/// then ".."; files 76 / folders 60 matches Microsoft inshellisense.
pub fn listExtensionFilepaths(
    alloc: Allocator,
    cwd: []const u8,
    prefix: []const u8,
    extensions: []const []const u8,
) ![]model.Suggestion {
    const sp = splitPathPrefix(prefix);
    const base_lower = try alloc.dupe(u8, sp.base);
    for (base_lower, 0..) |c, i| base_lower[i] = std.ascii.toLower(c);

    var target: []const u8 = cwd;
    if (sp.dir.len != 0) {
        const expanded = try expandTilde(alloc, sp.dir);
        if (std.fs.path.isAbsolute(expanded)) {
            target = expanded;
        } else {
            target = try std.fs.path.join(alloc, &.{ cwd, expanded });
        }
    }

    var dir = std.Io.Dir.cwd().openDir(sys_io, target, .{ .iterate = true }) catch return &.{};
    defer dir.close(sys_io);

    const Row = struct { name: []const u8, is_dir: bool };
    var file_visible: std.ArrayListUnmanaged(Row) = .empty;
    var file_hidden: std.ArrayListUnmanaged(Row) = .empty;
    var dir_visible: std.ArrayListUnmanaged(Row) = .empty;
    var dir_hidden: std.ArrayListUnmanaged(Row) = .empty;

    var it = dir.iterate();
    while (it.next(sys_io) catch null) |e| {
        const name = try alloc.dupe(u8, e.name);
        var is_dir = e.kind == .directory;
        if (e.kind == .sym_link) {
            if (dir.statFile(sys_io, name, .{})) |st| {
                is_dir = st.kind == .directory;
            } else |_| {}
        }
        if (!is_dir) {
            var ext_ok = false;
            for (extensions) |ext| {
                if (ext.len + 1 <= name.len and name[name.len - ext.len - 1] == '.' and
                    std.mem.eql(u8, name[name.len - ext.len ..], ext))
                {
                    ext_ok = true;
                    break;
                }
            }
            if (!ext_ok) continue;
        }
        const lower = try alloc.dupe(u8, name);
        for (lower, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        // Fig's filepaths generator matches by case-insensitive prefix and
        // hides dotfiles unless the typed basename starts with "." (or is empty).
        if (!std.mem.startsWith(u8, lower, base_lower)) continue;
        const hidden = name.len > 0 and name[0] == '.' and
            !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
        if (hidden and sp.base.len != 0 and sp.base[0] != '.') continue;
        const full = try std.fmt.allocPrint(alloc, "{s}{s}", .{ sp.dir, name });
        const r = Row{ .name = full, .is_dir = is_dir };
        if (is_dir) {
            if (hidden) try dir_hidden.append(alloc, r) else try dir_visible.append(alloc, r);
        } else {
            if (hidden) try file_hidden.append(alloc, r) else try file_visible.append(alloc, r);
        }
    }

    const byName = struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan;
    std.sort.pdq(Row, file_visible.items, {}, byName);
    std.sort.pdq(Row, file_hidden.items, {}, byName);
    std.sort.pdq(Row, dir_visible.items, {}, byName);
    std.sort.pdq(Row, dir_hidden.items, {}, byName);

    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (file_visible.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = .file,
        .priority = 76,
        .external = true,
    });
    for (file_hidden.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = .file,
        .priority = 76,
        .external = true,
    });
    for (dir_visible.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = .folder,
        .priority = 60,
        .external = true,
    });
    for (dir_hidden.items) |r| try out.append(alloc, .{
        .name = r.name,
        .suggestion_type = .folder,
        .priority = 60,
        .external = true,
    });
    if (sp.dir.len == 0 and std.mem.indexOf(u8, "..", base_lower) != null) {
        try out.append(alloc, .{
            .name = "..",
            .suggestion_type = .folder,
            .priority = 60,
            .external = true,
        });
    }
    return out.items;
}

/// Go expandTilde: `~` or `~/...` joins $HOME (os.UserHomeDir); missing HOME
/// leaves the prefix untouched.
pub fn expandTilde(alloc: Allocator, p: []const u8) ![]const u8 {
    if (std.mem.eql(u8, p, "~") or std.mem.startsWith(u8, p, "~/")) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (getEnvDup(&buf, "HOME")) |home| {
            const rest = p[1..];
            const tail = if (std.mem.startsWith(u8, rest, "/")) rest[1..] else rest;
            if (tail.len == 0) return try alloc.dupe(u8, home);
            return std.fs.path.join(alloc, &.{ home, tail });
        }
    }
    return p;
}

/// Reads an env var into a stack buffer (upstream avoids a setenv'd HOME).
fn getEnvDup(buf: []u8, name: []const u8) ?[]const u8 {
    if (name.len >= buf.len) return null;
    var nbuf: [64]u8 = undefined;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    const v = std.c.getenv(nbuf[0..name.len :0].ptr) orelse return null;
    const val = std.mem.span(v);
    if (val.len >= buf.len) return null;
    @memcpy(buf[0..val.len], val);
    return buf[0..val.len];
}

// ----------------------------------------------------------------------------
// Script generators

/// runScriptGen shells out per the generator's input kind and post-processes
/// the output. Splitter precedence: post_process.kind=="split" > split_on.
pub fn runScriptGen(alloc: Allocator, s: *const model.Generator.ScriptGen, cwd: []const u8) ?[]model.Suggestion {
    const timeout_ms: u64 = if (s.timeout_ms == 0) 5000 else s.timeout_ms;
    const raw: ?[]u8 = blk: {
        if (std.mem.eql(u8, s.input.kind, "shell"))
            break :blk runCommand(alloc, &.{ "sh", "-c", s.input.script }, cwd, timeout_ms);
        // KEY: argv generators must never be re-serialized through a shell —
        // literal `*`/`$X` semantics depend on it.
        if (std.mem.eql(u8, s.input.kind, "argv"))
            break :blk runCommand(alloc, s.input.argv, cwd, timeout_ms);
        if (std.mem.eql(u8, s.input.kind, "fn_template"))
            break :blk runCommand(alloc, &.{ "sh", "-c", s.input.template }, cwd, timeout_ms);
        break :blk null;
    };
    const out_bytes = raw orelse return null;

    var sep: []const u8 = "\n";
    if (s.split_on) |so| sep = so;
    if (s.post_process) |pp| {
        if (std.mem.eql(u8, pp.kind, "split")) sep = pp.sep; // split overrides split_on
    }
    // empty separator would loop forever here (Go splits per rune — the
    // corpus never uses it); fall back to line splitting.
    if (sep.len == 0) sep = "\n";
    // normalize CRLF (Go: ReplaceAll(raw, "\r\n", "\n"))
    var rest: []const u8 = normalizeCrLfInPlace(out_bytes);
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    while (true) {
        const idx = std.mem.indexOf(u8, rest, sep) orelse {
            lines.append(alloc, rest) catch return null;
            break;
        };
        lines.append(alloc, rest[0..idx]) catch return null;
        rest = rest[idx + sep.len ..];
    }
    const pp: model.PostProcess = s.post_process orelse model.PostProcess{};
    return applyPostProcess(alloc, lines.items, pp) catch null;
}

/// normalizeCrLfInPlace replaces "\r\n" with "\n" in place (same byte count,
/// only ever shrinks) — Go's strings.ReplaceAll at parse time.
fn normalizeCrLfInPlace(bytes: []u8) []const u8 {
    var w: usize = 0;
    var r: usize = 0;
    while (r < bytes.len) : (r += 1) {
        if (bytes[r] == '\r' and r + 1 < bytes.len and bytes[r + 1] == '\n') continue;
        bytes[w] = bytes[r];
        w += 1;
    }
    return bytes[0..w];
}

/// runCommand execs argv with a hard timeout and a 4 MiB output cap; the
/// whole process group is killed on timeout so backgrounded grandchildren
/// cannot hold the pipe. Returns null on any failure (spawn, non-zero exit,
/// signal, timeout, over the cap) — Go's cmd.Output() folds all of these
/// into one error.
fn runCommand(alloc: Allocator, argv: []const []const u8, cwd: []const u8, timeout_ms: u64) ?[]u8 {
    if (builtin.os.tag == .windows) {
        return win.runCaptured(alloc, argv, cwd, timeout_ms, max_generator_output);
    }
    if (argv.len == 0) return null;

    const libc = struct {
        extern "c" fn pipe(fds: *[2]c_int) c_int;
        extern "c" fn fork() c_int;
        extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
        extern "c" fn dup2(old: c_int, new: c_int) c_int;
        extern "c" fn chdir(path: [*:0]const u8) c_int;
        extern "c" fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
        extern "c" fn close(fd: c_int) c_int;
        extern "c" fn killpg(pgid: c_int, sig: c_int) c_int;
        extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
        extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    };
    const sig_kill: c_int = 9; // SIGKILL

    var fds: [2]c_int = undefined;
    if (libc.pipe(&fds) != 0) return null;
    const pid = libc.fork();
    if (pid < 0) {
        _ = libc.close(fds[0]);
        _ = libc.close(fds[1]);
        return null;
    }
    if (pid == 0) {
        // child: own process group, /dev/null stdin+stderr, stdout → pipe
        _ = libc.close(fds[0]);
        _ = libc.setpgid(0, 0);
        const devnull = libc.open("/dev/null", 0, 0);
        if (devnull >= 0) {
            _ = libc.dup2(devnull, 0);
            _ = libc.dup2(devnull, 2);
            _ = libc.close(devnull);
        }
        _ = libc.dup2(fds[1], 1);
        _ = libc.close(fds[1]);
        const s = if (cwd.len == 0) "." else cwd;
        const cwd_z = alloc.allocSentinel(u8, s.len, 0) catch std.c._exit(127);
        @memcpy(cwd_z, s);
        if (libc.chdir(cwd_z.ptr) != 0) std.c._exit(127);
        const argv_z = alloc.alloc(?[*:0]const u8, argv.len + 1) catch std.c._exit(127);
        for (argv, 0..) |a, i| {
            argv_z[i] = (std.fmt.allocPrintSentinel(alloc, "{s}", .{a}, 0) catch std.c._exit(127)).ptr;
        }
        argv_z[argv.len] = null;
        _ = libc.execvp(argv_z[0].?, @ptrCast(argv_z.ptr));
        std.c._exit(127); // exec failed
    }

    // parent
    _ = libc.close(fds[1]);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var failed = false;
    const deadline_ms = nowMs() + @as(i64, @intCast(timeout_ms));
    while (true) {
        var remaining = deadline_ms - nowMs();
        if (remaining <= 0) {
            _ = libc.killpg(pid, sig_kill);
            failed = true;
            break;
        }
        if (remaining > std.math.maxInt(i32)) remaining = std.math.maxInt(i32);
        var pfds = [_]std.posix.pollfd{.{
            .fd = fds[0],
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const nready = std.posix.poll(&pfds, @intCast(remaining)) catch {
            _ = libc.killpg(pid, sig_kill);
            failed = true;
            break;
        };
        if (nready == 0) {
            _ = libc.killpg(pid, sig_kill);
            failed = true;
            break;
        }
        var chunk: [8192]u8 = undefined;
        const n = std.posix.read(fds[0], &chunk) catch {
            _ = libc.killpg(pid, sig_kill);
            failed = true;
            break;
        };
        if (n == 0) break; // EOF
        buf.appendSlice(alloc, chunk[0..n]) catch {
            failed = true; // OOM: treat like any other failure
            break;
        };
        // keep draining so the child cannot block forever, but remember
        // that the output is over the cap and must be discarded.
        if (buf.items.len > max_generator_output) failed = true;
    }
    // reap the child (robust to EINTR)
    var status: c_int = 0;
    while (libc.waitpid(pid, &status, 0) < 0) {
        if (std.c._errno().* != @intFromEnum(std.posix.E.INTR)) break;
    }
    _ = libc.close(fds[0]);
    if (failed) {
        // Failure paths own the buffer; on success the caller frees it
        // (runScriptGen). Freeing here is fine — nothing still points into
        // buf after `return null`.
        buf.deinit(alloc);
        return null;
    }
    // Go cmd.Output(): a non-zero exit or a signal is an error.
    if (status & 0x7f == 0) {
        const code: u8 = @intCast((status >> 8) & 0xff);
        if (code != 0) {
            buf.deinit(alloc);
            return null;
        }
    } else {
        buf.deinit(alloc);
        return null;
    }
    // NOTE: buf.items is returned UNfreed — the caller's
    // `defer alloc.free(out_bytes)` owns it. A deinit here would roll an
    // arena's end index back under the returned slice, and the next
    // allocation would alias it (@memcpy alias panic, seen in tests).
    return buf.items;
}

// ----------------------------------------------------------------------------
// Post-processing

/// applyPostProcess turns raw script lines into suggestions.
pub fn applyPostProcess(
    alloc: Allocator,
    lines: []const []const u8,
    post: model.PostProcess,
) ![]model.Suggestion {
    if (std.mem.eql(u8, post.kind, "pattern")) {
        if (post.inner) |inner|
            return try applyPostProcessKind(alloc, lines, inner.*);
        // kind=="pattern" with no inner falls through to the default branch
    }
    // none | split: each line trimmed, leading "* " (git current marker)
    // stripped, empties dropped.
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (lines) |l| {
        const name = cleanRawLine(l);
        if (name.len == 0) continue;
        try out.append(alloc, .{
            .name = name,
            .suggestion_type = .arg,
            .priority = 60,
            .external = true,
        });
    }
    return out.items;
}

/// cleanRawLine trims, strips a leading "* " (git's current-marker), trims.
pub fn cleanRawLine(l: []const u8) []const u8 {
    var t = std.mem.trim(u8, l, ascii_ws);
    if (std.mem.startsWith(u8, t, "* ")) t = std.mem.trim(u8, t[2..], ascii_ws);
    return t;
}

pub fn applyPostProcessKind(
    alloc: Allocator,
    lines: []const []const u8,
    inner: model.PostProcess,
) ![]model.Suggestion {
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    if (std.mem.eql(u8, inner.kind, "split_lines")) {
        for (lines) |l| {
            if (l.len == 0) continue;
            try out.append(alloc, .{
                .name = l, .suggestion_type = .arg, .priority = 60, .external = true,
            });
        }
    } else if (std.mem.eql(u8, inner.kind, "split_lines_filtered")) {
        for (lines) |l| {
            var skip = false;
            for (inner.skip_prefixes) |p| {
                if (std.mem.startsWith(u8, l, p)) {
                    skip = true;
                    break;
                }
            }
            if (skip or l.len == 0) continue;
            try out.append(alloc, .{
                .name = l, .suggestion_type = .arg, .priority = 60, .external = true,
            });
        }
    } else if (std.mem.eql(u8, inner.kind, "json_parse") or std.mem.eql(u8, inner.kind, "json_path")) {
        const doc = try std.mem.join(alloc, "\n", lines);
        const node = std.json.parseFromSliceLeaky(std.json.Value, alloc, doc, .{}) catch return out.items;
        var target = node;
        if (std.mem.eql(u8, inner.kind, "json_path"))
            target = selectJSONPath(alloc, node, inner.path) orelse return out.items;
        return try suggestionsFromJSON(alloc, target);
    } else if (std.mem.eql(u8, inner.kind, "git_branches")) {
        for (lines) |l| {
            // Go: TrimSpace(TrimPrefix(TrimSpace(l), "*")) — one leading "*".
            var name = std.mem.trim(u8, l, ascii_ws);
            if (std.mem.startsWith(u8, name, "*")) name = name[1..];
            name = std.mem.trim(u8, name, ascii_ws);
            if (name.len == 0 or std.mem.eql(u8, name, "HEAD")) continue;
            if (std.mem.startsWith(u8, name, "remotes/")) name = name["remotes/".len..];
            try out.append(alloc, .{
                .name = name, .suggestion_type = .arg, .priority = 60, .external = true,
            });
        }
    } else if (std.mem.eql(u8, inner.kind, "key_value_colon")) {
        for (lines) |l| {
            const ci = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const k = std.mem.trim(u8, l[0..ci], ascii_ws);
            const v = std.mem.trim(u8, l[ci + 1 ..], ascii_ws);
            var s = model.Suggestion{
                .name = k, .suggestion_type = .arg, .priority = 60, .external = true,
            };
            if (v.len != 0) s.description = v;
            try out.append(alloc, s);
        }
    } else if (std.mem.eql(u8, inner.kind, "git_branch_list")) {
        for (lines) |l| {
            const current = std.mem.startsWith(u8, std.mem.trim(u8, l, ascii_ws), "*");
            const name = cleanRawLine(l);
            if (name.len == 0 or
                std.mem.startsWith(u8, name, "-> ") or
                std.mem.startsWith(u8, name, "(HEAD ")) continue;
            try out.append(alloc, .{
                .name = name,
                .suggestion_type = .arg,
                .priority = if (current) 100 else 75,
                .external = true,
            });
        }
    } else if (std.mem.eql(u8, inner.kind, "first_token_rest")) {
        for (lines) |l| {
            const t = std.mem.trim(u8, l, ascii_ws);
            if (t.len == 0) continue;
            const si = std.mem.indexOfScalar(u8, t, ' ');
            const name = si orelse t.len;
            var s = model.Suggestion{
                .name = t[0..name], .suggestion_type = .arg, .priority = 60, .external = true,
            };
            if (si) |i| {
                const d = std.mem.trim(u8, t[i + 1 ..], ascii_ws);
                if (d.len != 0) s.description = d;
            }
            try out.append(alloc, s);
        }
    } else if (std.mem.eql(u8, inner.kind, "table_column")) {
        for (lines) |l| {
            const parts = tokenizeAny(l, ascii_ws);
            if (parts.len <= @as(usize, inner.index)) continue;
            try out.append(alloc, .{
                .name = parts[inner.index],
                .suggestion_type = .arg,
                .priority = 60,
                .external = true,
            });
        }
    }
    return out.items;
}

/// selectJSONPath walks a `/a/b` (or dotted `a.b`) path into a JSON value.
pub fn selectJSONPath(alloc: Allocator, node: std.json.Value, path: []const u8) ?std.json.Value {
    if (path.len == 0) return node;
    var p = path;
    if (!std.mem.startsWith(u8, p, "/")) {
        // dots → slashes
        const slash_path = alloc.alloc(u8, p.len) catch return null;
        for (p, 0..) |c, i| slash_path[i] = if (c == '.') '/' else c;
        p = std.fmt.allocPrint(alloc, "/{s}", .{slash_path}) catch return null;
    }
    var cur = node;
    var it = std.mem.splitScalar(u8, p[1..], '/');
    while (it.next()) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

/// suggestionsFromJSON walks a parsed document: arrays of strings or objects
/// with name/description, single objects, and {"packages": [...]} shapes.
pub fn suggestionsFromJSON(alloc: Allocator, node: std.json.Value) ![]model.Suggestion {
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    switch (node) {
        .array => |arr| {
            for (arr.items) |item| switch (item) {
                .string => |s| {
                    if (s.len != 0) {
                        try out.append(alloc, .{
                            .name = s, .suggestion_type = .arg, .priority = 60, .external = true,
                        });
                    }
                },
                .object => |o| {
                    const name = if (o.get("name")) |v|
                        (if (v == .string) v.string else "")
                    else
                        "";
                    if (name.len == 0) continue;
                    var s = model.Suggestion{
                        .name = name, .suggestion_type = .arg, .priority = 60, .external = true,
                    };
                    if (o.get("description")) |d| {
                        if (d == .string and d.string.len != 0) s.description = d.string;
                    }
                    try out.append(alloc, s);
                },
                else => {},
            };
        },
        .object => |o| {
            if (o.get("packages") != null) {
                // {"packages": [...]} shapes
                return try suggestionsFromJSON(alloc, o.get("packages").?);
            }
            if (o.get("name")) |nv| {
                if (nv == .string) {
                    var s = model.Suggestion{
                        .name = nv.string, .suggestion_type = .arg, .priority = 60, .external = true,
                    };
                    if (o.get("description")) |d| {
                        if (d == .string and d.string.len != 0) s.description = d.string;
                    }
                    try out.append(alloc, s);
                }
            }
        },
        else => {},
    }
    return out.items;
}

// ----------------------------------------------------------------------------
// glob / file_exists_then / project files

pub fn runGlob(alloc: Allocator, pattern: []const u8, cwd: []const u8) []model.Suggestion {
    if (pattern.len == 0) return &.{};
    const cmd = std.fmt.allocPrint(alloc, "ls -d {s} 2>/dev/null", .{pattern}) catch return &.{};
    defer alloc.free(cmd);
    const raw = runCommand(alloc, &.{ "sh", "-c", cmd }, cwd, 5000) orelse return &.{};
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    var rest: []const u8 = raw;
    while (true) {
        const i = std.mem.indexOfScalar(u8, rest, '\n') orelse {
            if (rest.len != 0) {
                out.append(alloc, .{
                    .name = rest, .suggestion_type = .file, .priority = 60, .external = true,
                }) catch return out.items;
            }
            break;
        };
        if (i != 0) {
            out.append(alloc, .{
                .name = rest[0..i], .suggestion_type = .file, .priority = 60, .external = true,
            }) catch return out.items;
        }
        rest = rest[i + 1 ..];
    }
    return out.items;
}

/// readFileHead reads at most `max` bytes from the head of `path` — Go's
/// os.ReadFile for files where only a prefix is ever inspected.
fn readFileHead(alloc: Allocator, path: []const u8, max: usize) ?[]u8 {
    var file = std.Io.Dir.cwd().openFile(sys_io, path, .{}) catch return null;
    defer file.close(sys_io);
    const buf = alloc.alloc(u8, max) catch return null;
    const n = file.readPositionalAll(sys_io, buf, 0) catch return null;
    return buf[0..n];
}

pub fn fileExistsThen(alloc: Allocator, g: *const model.Generator, cwd: []const u8) ![]model.Suggestion {
    const sub = g.subcommand orelse return &.{};
    const path = try std.fs.path.join(alloc, &.{ cwd, g.path });
    const st = std.Io.Dir.cwd().statFile(sys_io, path, .{}) catch return &.{};
    if (st.kind == .directory) return &.{};
    if (g.content_contains) |needle| {
        // Go: os.ReadFile + data[:256<<10] — only the first 256 KiB is ever
        // searched, so read exactly that much and stop.
        const capped = readFileHead(alloc, path, 256 << 10) orelse return &.{};
        if (std.mem.indexOf(u8, capped, needle) == null) return &.{};
    }
    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (sub.names) |name| {
        try out.append(alloc, .{
            .name = name,
            .description = sub.description,
            .suggestion_type = .subcommand,
            .priority = 60,
        });
    }
    return out.items;
}

pub fn projectFile(alloc: Allocator, reader: []const u8, cwd: []const u8) ![]model.Suggestion {
    if (std.mem.eql(u8, reader, "package_json_scripts"))
        return try packageJSONScripts(alloc, cwd);
    if (std.mem.eql(u8, reader, "node_modules_binaries"))
        return try nodeModulesBinaries(alloc, cwd);
    if (std.mem.eql(u8, reader, "cargo_workspace_members"))
        return try cargoWorkspaceMembers(alloc, cwd);
    return &.{};
}

fn packageJSONScripts(alloc: Allocator, cwd: []const u8) ![]model.Suggestion {
    const path = try std.fs.path.join(alloc, &.{ cwd, "package.json" });
    // Go reads the whole file (no cap) — parity over the pathological case.
    const data = std.Io.Dir.cwd().readFileAlloc(sys_io, path, alloc, .unlimited) catch return &.{};
    const pkg = std.json.parseFromSliceLeaky(std.json.Value, alloc, data, .{}) catch return &.{};
    if (pkg != .object) return &.{};
    const scripts = pkg.object.get("scripts") orelse return &.{};
    if (scripts != .object) return &.{};

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = scripts.object.iterator();
    while (it.next()) |kv| {
        // Go unmarshals into map[string]string: one non-string value fails
        // the WHOLE decode, so no scripts are suggested at all.
        if (kv.value_ptr.* != .string) return &.{};
        try names.append(alloc, kv.key_ptr.*);
    }
    const byName = struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan;
    std.sort.pdq([]const u8, names.items, {}, byName);

    var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
    for (names.items) |n| {
        const v = scripts.object.get(n) orelse continue;
        try out.append(alloc, .{
            .name = n,
            .description = if (v == .string) v.string else "",
            .suggestion_type = .arg,
            .priority = 70,
        });
    }
    return out.items;
}

fn nodeModulesBinaries(alloc: Allocator, cwd: []const u8) ![]model.Suggestion {
    var dir = cwd;
    while (true) {
        const bin = try std.fs.path.join(alloc, &.{ dir, "node_modules", ".bin" });
        const st = std.Io.Dir.cwd().statFile(sys_io, bin, .{}) catch {
            dir = std.fs.path.dirname(dir) orelse return &.{};
            continue;
        };
        if (st.kind != .directory) {
            dir = std.fs.path.dirname(dir) orelse return &.{};
            continue;
        }
        var bin_dir = std.Io.Dir.cwd().openDir(sys_io, bin, .{ .iterate = true }) catch return &.{};
        defer bin_dir.close(sys_io);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = bin_dir.iterate();
        while (it.next(sys_io) catch null) |e| {
            try names.append(alloc, try alloc.dupe(u8, e.name));
        }
        // Go os.ReadDir sorts by name; Zig's iterate does not.
        const byName = struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan;
        std.sort.pdq([]const u8, names.items, {}, byName);
        var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
        for (names.items) |name| {
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const desc = try std.fmt.allocPrint(alloc, "Run {s} from node_modules", .{name});
            try out.append(alloc, .{
                .name = name,
                .description = desc,
                .suggestion_type = .subcommand,
                .priority = 65,
            });
        }
        return out.items;
    }
}

fn cargoWorkspaceMembers(alloc: Allocator, cwd: []const u8) ![]model.Suggestion {
    // walk up to the workspace root
    var dir = cwd;
    while (true) {
        const path = try std.fs.path.join(alloc, &.{ dir, "Cargo.toml" });
        if (std.Io.Dir.cwd().readFileAlloc(sys_io, path, alloc, .unlimited)) |data| {
            if (try parseCargoMembers(alloc, data)) |members| {
                var out: std.ArrayListUnmanaged(model.Suggestion) = .empty;
                for (members) |m| {
                    try out.append(alloc, .{
                        .name = m, .suggestion_type = .arg, .priority = 60,
                    });
                }
                return out.items;
            }
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse return &.{};
    }
}

fn parseCargoMembers(alloc: Allocator, toml: []const u8) !?[]const []const u8 {
    const section = try extractTomlTable(alloc, toml, "workspace");
    if (section.len == 0) return null;
    const members_section = try extractTomlTable(alloc, section, "members");
    return try extractTomlStringArray(alloc, members_section);
}

/// extractTomlTable returns the body of `[name]` / `[a.b]` sections (first
/// occurrence, until the next table header). Deliberately tiny: Cargo.toml
/// only needs [workspace.members] here.
fn extractTomlTable(alloc: Allocator, toml: []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var in = false;
    var rest = toml;
    while (rest.len > 0) {
        const l = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| rest[0..i] else rest;
        rest = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| rest[i + 1 ..] else "";
        const trimmed = std.mem.trim(u8, l, ascii_ws);
        if (std.mem.startsWith(u8, trimmed, "[")) {
            if (in) break;
            const header = std.mem.trim(u8, trimmed, "[] \t");
            if (std.mem.eql(u8, header, name)) in = true;
            continue;
        }
        if (in) try out.append(alloc, l);
    }
    return try std.mem.join(alloc, "\n", out.items);
}

/// extractTomlStringArray pulls the strings out of a `members = [...]` value.
/// Returns null when no `members` line exists (Go returns nil → keep walking).
fn extractTomlStringArray(alloc: Allocator, section: []const u8) !?[]const []const u8 {
    var rest = section;
    while (rest.len > 0) {
        const l = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| rest[0..i] else rest;
        rest = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| rest[i + 1 ..] else "";
        const trimmed = std.mem.trim(u8, l, ascii_ws);
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..eq], ascii_ws);
        if (!std.mem.eql(u8, key, "members")) continue;
        var value = std.mem.trim(u8, trimmed[eq + 1 ..], ascii_ws);
        if (std.mem.startsWith(u8, value, "[")) {
            if (std.mem.endsWith(u8, value, "]")) value = value[0 .. value.len - 1];
        }
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        var vrest = value;
        while (vrest.len > 0) {
            const part0 = if (std.mem.indexOfScalar(u8, vrest, ',')) |i| vrest[0..i] else vrest;
            vrest = if (std.mem.indexOfScalar(u8, vrest, ',')) |i| vrest[i + 1 ..] else "";
            const part = std.mem.trim(u8, std.mem.trim(u8, part0, ascii_ws), "\"'");
            if (part.len != 0) try out.append(alloc, part);
        }
        return try out.toOwnedSlice(alloc);
    }
    return null;
}

/// tokenizeAny splits on any ASCII whitespace char (Go strings.Fields minus
/// its unicode folds — generator output in the corpus is ASCII).
fn tokenizeAny(s: []const u8, ws: []const u8) [][]const u8 {
    var parts: [256][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and std.mem.indexOfScalar(u8, ws, s[i]) != null) i += 1;
        if (i >= s.len) break;
        const start = i;
        while (i < s.len and std.mem.indexOfScalar(u8, ws, s[i]) == null) i += 1;
        if (n < parts.len) {
            parts[n] = s[start..i];
            n += 1;
        }
    }
    return parts[0..n];
}
