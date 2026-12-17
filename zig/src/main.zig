//! wis-zig — IDE-style shell autocomplete CLI (Zig port of wiseline).
//! Simple text output first; JSON `complete` output comes later.

const std = @import("std");
const builtin = @import("builtin");
const wisc_registry = @import("spec/wisc_registry.zig");
const suggest = @import("suggest.zig");
const parser = @import("spec/parser.zig");
const config_mod = @import("config.zig");
const platform = @import("platform/platform.zig");

const version = "0.1.0-alpha.11";

const usage =
    \\wis-zig — IDE-style shell autocomplete (Zig port)
    \\
    \\Usage:
    \\  wis-zig start [--shell bash|zsh|fish|pwsh|cmd] [--ui ghost|popup|hybrid]  wrap a shell session
    \\  wis-zig complete '<line>' [--text] [--cwd DIR]  offline completion query
    \\  wis-zig specs list [--plain]            list bundled spec names
    \\  wis-zig --version | -v                  print version
    \\  wis-zig --help | -h                     this help
    \\
;

pub fn main(init: std.process.Init.Minimal) !u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const argv = init.args.toSlice(alloc) catch return 1;
    var args = argv[if (argv.len > 0) 1 else 0..]; // skip program name

    // Go main(): no args means `start` (bare wis wraps a session).
    if (args.len == 0) {
        args = &.{"start"};
    }
    if (std.mem.eql(u8, args[0], "-v") or std.mem.eql(u8, args[0], "--version")) {
        print("wis-zig " ++ version ++ "\n");
        return 0;
    }
    if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        print(usage);
        return 0;
    }
    if (std.mem.eql(u8, args[0], "complete")) {
        return cmdComplete(alloc, args[1..]);
    }
    if (std.mem.eql(u8, args[0], "specs")) {
        if (args.len > 1 and std.mem.eql(u8, args[1], "list")) {
            return cmdSpecsList(alloc, args[2..]);
        }
        eprint("wis-zig: unknown specs subcommand\n");
        return 2;
    }
    if (std.mem.eql(u8, args[0], "start")) {
        return cmdStart(alloc, args[1..]);
    }
    eprint("wis-zig: unknown command\n");
    print(usage);
    return 2;
}

/// flagValue scans for `--name value` / `--name=value`, returning the value
/// and the remaining args (Go flagValue).
fn flagValue(args: []const []const u8, names: []const []const u8) struct { value: ?[]const u8, rest: []const []const u8 } {
    for (args, 0..) |a, i| {
        for (names) |n| {
            if (std.mem.eql(u8, a, n) and i + 1 < args.len) {
                var rest: std.ArrayListUnmanaged([]const u8) = .empty;
                rest.appendSlice(std.heap.c_allocator, args[0..i]) catch return .{ .value = null, .rest = args };
                rest.appendSlice(std.heap.c_allocator, args[i + 2 ..]) catch return .{ .value = null, .rest = args };
                return .{ .value = args[i + 1], .rest = rest.items };
            }
            if (std.mem.startsWith(u8, a, n) and a.len > n.len and a[n.len] == '=') {
                var rest: std.ArrayListUnmanaged([]const u8) = .empty;
                rest.appendSlice(std.heap.c_allocator, args[0..i]) catch return .{ .value = null, .rest = args };
                rest.appendSlice(std.heap.c_allocator, args[i + 1 ..]) catch return .{ .value = null, .rest = args };
                return .{ .value = a[n.len + 1 ..], .rest = rest.items };
            }
        }
    }
    return .{ .value = null, .rest = args };
}

/// detectShell — Go cmd/wis detectShell: the running shell's version env,
/// then $SHELL, then the platform default.
fn detectShell() platform.ShellKind {
    if (envNonEmpty("FISH_VERSION")) return .fish;
    if (envNonEmpty("ZSH_VERSION")) return .zsh;
    if (envNonEmpty("BASH_VERSION")) return .bash;
    var buf: [128]u8 = undefined;
    if (getEnv("SHELL", &buf)) |sh| {
        var base = std.fs.path.basename(sh);
        if (std.mem.endsWith(u8, base, ".exe")) base = base[0 .. base.len - 4];
        if (std.ascii.eqlIgnoreCase(base, "bash")) return .bash;
        if (std.ascii.eqlIgnoreCase(base, "zsh")) return .zsh;
        if (std.ascii.eqlIgnoreCase(base, "fish")) return .fish;
        if (std.ascii.eqlIgnoreCase(base, "pwsh")) return .pwsh;
    }
    if (builtin.os.tag == .windows) return .pwsh;
    return .bash;
}

fn parseShell(name: ?[]const u8) platform.ShellKind {
    const n = name orelse return detectShell();
    if (n.len == 0) return detectShell();
    if (std.ascii.eqlIgnoreCase(n, "bash")) return .bash;
    if (std.ascii.eqlIgnoreCase(n, "zsh")) return .zsh;
    if (std.ascii.eqlIgnoreCase(n, "fish")) return .fish;
    if (std.ascii.eqlIgnoreCase(n, "pwsh")) return .pwsh;
    if (std.ascii.eqlIgnoreCase(n, "powershell")) return .powershell;
    if (std.ascii.eqlIgnoreCase(n, "cmd") or std.ascii.eqlIgnoreCase(n, "cmd.exe")) return .cmd;
    // Go passes unknown names through as history.Shell(name); the Zig
    // ShellKind enum cannot carry arbitrary names — default to bash.
    return .bash;
}

fn getEnv(name: []const u8, buf: []u8) ?[]const u8 {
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

fn envNonEmpty(name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const v = getEnv(name, &buf) orelse return false;
    return v.len > 0;
}

/// cmdStart — Go cmdStart: re-entry guard, flag parsing, config load, run.
fn cmdStart(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    if (config_mod.active()) {
        print("wiseline session [live]\n");
        return 0;
    }
    const ui_r = flagValue(args, &.{"--ui"});
    const shell_r = flagValue(ui_r.rest, &.{ "--shell", "-s" });
    var cfg = config_mod.load(alloc);
    if (ui_r.value) |u| {
        if (u.len > 0) cfg.ui = u;
    }
    const shell = parseShell(shell_r.value);
    if (hasFlag(shell_r.rest, "-V")) {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wis-zig: ui={s} shell={s}\n", .{ cfg.ui, shellNameOf(shell) }) catch "";
        eprint(msg);
    }
    // ConPTY session loop on Windows (session.zig runWindows): pwsh, cmd
    // and Git Bash wrap like the Go reference does.
    const session = @import("session.zig");
    return session.run(alloc, &cfg, shell);
}

fn shellNameOf(shell: platform.ShellKind) []const u8 {
    return @tagName(shell);
}

/// flavorForShell maps the parsed shell to tokenizer rules — the same
/// mapping session.zig applies for wrapped shells.
fn flavorForShell(shell: platform.ShellKind) parser.ShellFlavor {
    return switch (shell) {
        .fish => .fish,
        .pwsh, .powershell => .powershell,
        .cmd => .cmd,
        else => .posix,
    };
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn cmdComplete(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    const text_only = hasFlag(args, "--text");
    // Go: --shell SHELL / -s SHELL pick the tokenizer flavor; --cwd DIR is
    // consumed before the line is assembled so neither becomes part of it.
    const cwd_flag = flagValue(args, &.{"--cwd"});
    const shell_flag = flagValue(cwd_flag.rest, &.{ "--shell", "-s" });
    var cwd: []const u8 = cwd_flag.value orelse "";
    if (cwd.len == 0) {
        // Go: cwd, _ = os.Getwd()
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.c.getcwd(&buf, buf.len)) |p| {
            var len: usize = 0;
            while (p[len] != 0) len += 1;
            cwd = alloc.dupe(u8, p[0..len]) catch "";
        }
    }
    const args_rest = shell_flag.rest;
    // --text is REMOVED before the line is assembled (Go hasFlag strips it) —
    // a trailing --text must not become part of the completed line.
    var no_text: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args_rest) |a| {
        if (std.mem.eql(u8, a, "--text")) continue;
        no_text.append(alloc, a) catch return 1;
    }
    // Go: the line starts at the first arg that is not a flag; everything
    // from there joins the line (later flags belong to it).
    var start: usize = no_text.items.len;
    for (no_text.items, 0..) |a, i| {
        if (!std.mem.startsWith(u8, a, "--")) {
            start = i;
            break;
        }
    }
    const line = std.mem.join(alloc, " ", no_text.items[start..]) catch return 1;
    if (line.len == 0) {
        eprint("wis-zig: complete needs a command line, e.g. wis-zig complete 'git ch'\n");
        return 2;
    }
    var reg = wisc_registry.Registry.init(alloc) catch {
        eprint("wis-zig: bundle load failed\n");
        return 1;
    };
    const e = suggest.Engine{
        .registry = &reg,
        // Tokenizer flavor follows --shell (Go: Shell = parseShell(shellName)).
        .flavor = flavorForShell(parseShell(shell_flag.value)),
        .cwd = cwd,
        // Offline mode: no live history (Go Offline=true).
        .history = null,
    };
    if (text_only) {
        const tail = e.ghostTail(alloc, line) catch null;
        if (tail) |t| print(t);
        print("\n");
        return 0;
    }
    const c = e.completion(alloc, line) catch {
        eprint("wis-zig: completion failed\n");
        return 1;
    };
    if (c.suggestions.len > 0) {
        print(c.suggestions[0].name);
        print("\n");
    }
    return 0;
}

fn cmdSpecsList(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    var reg = wisc_registry.Registry.init(alloc) catch {
        eprint("wis-zig: bundle load failed\n");
        return 1;
    };
    if (hasFlag(args, "--plain")) {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        for (reg.names()) |n| {
            if (std.mem.indexOfScalar(u8, n, '/') != null) continue;
            buf.appendSlice(alloc, n) catch return 1;
            buf.append(alloc, '\n') catch return 1;
        }
        print(buf.items);
        return 0;
    }
    // JSON array of names
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    buf.append(alloc, '[') catch return 1;
    for (reg.names(), 0..) |n, i| {
        if (i > 0) buf.append(alloc, ',') catch return 1;
        buf.append(alloc, '"') catch return 1;
        for (n) |ch| {
            switch (ch) {
                '"', '\\' => {
                    buf.append(alloc, '\\') catch return 1;
                    buf.append(alloc, ch) catch return 1;
                },
                else => buf.append(alloc, ch) catch return 1,
            }
        }
        buf.append(alloc, '"') catch return 1;
    }
    buf.append(alloc, ']') catch return 1;
    buf.append(alloc, '\n') catch return 1;
    print(buf.items);
    return 0;
}

/// Simple blocking fd write, portable across targets (KEY: 0.17 moved
/// file IO behind the async Io machinery; a line-oriented CLI writes
/// fd 1/2 directly — via libc on POSIX, WriteFile on Windows).
fn rawWrite(fd: i32, bytes: []const u8) void {
    if (@import("builtin").os.tag == .windows) {
        const W = struct {
            extern "kernel32" fn GetStdHandle(nStdHandle: i32) callconv(.winapi) ?*anyopaque;
            extern "kernel32" fn WriteFile(
                h: ?*anyopaque,
                buf: [*]const u8,
                n: u32,
                written: *u32,
                overlapped: ?*anyopaque,
            ) callconv(.winapi) i32;
        };
        // KEY: GetStdHandle takes the pseudo-constants -10/-11/-12, NOT
        // Unix fds — passing 1/2 yields an invalid handle and WriteFile
        // silently writes nothing. That was the "prints nothing on
        // Windows" bug.
        const h = W.GetStdHandle(if (fd == 1) -11 else -12) orelse return;
        var off: usize = 0;
        while (off < bytes.len) {
            var n: u32 = 0;
            if (W.WriteFile(h, bytes.ptr + off, @intCast(bytes.len - off), &n, null) == 0 or n == 0) return;
            off += n;
        }
        return;
    }
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn print(bytes: []const u8) void {
    rawWrite(1, bytes);
}

fn eprint(bytes: []const u8) void {
    rawWrite(2, bytes);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spec/model.zig");
    _ = @import("spec/parser.zig");
    _ = @import("spec/filter.zig");
    _ = @import("spec/resolver.zig");
    _ = @import("suggest.zig");
    _ = @import("gen.zig");
    _ = @import("gen_test.zig");
    _ = @import("render_test.zig");
    _ = @import("term/term_test.zig");
    _ = @import("config.zig");
    _ = @import("session.zig");
}
