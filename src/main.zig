//! wis-zig — IDE-style shell autocomplete CLI (Zig port of wiseline).
//! Simple text output first; JSON `complete` output comes later.

const std = @import("std");
const wisc_registry = @import("spec/wisc_registry.zig");
const suggest = @import("suggest.zig");

const version = "0.1.0-alpha.2";

const usage =
    \\wis-zig — IDE-style shell autocomplete (Zig port)
    \\
    \\Usage:
    \\  wis-zig complete '<line>' [--text]      offline completion query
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
    const args = argv[if (argv.len > 0) 1 else 0..]; // skip program name

    if (args.len == 0) {
        print(usage);
        return 0;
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
    eprint("wis-zig: unknown command\n");
    print(usage);
    return 2;
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn cmdComplete(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    const text_only = hasFlag(args, "--text");
    // KEY: flags are stripped FIRST (Go semantics) — a trailing --text must
    // not become part of the completed line.
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--")) continue;
        parts.append(alloc, a) catch return 1;
    }
    const line = std.mem.join(alloc, " ", parts.items) catch return 1;
    if (line.len == 0) {
        eprint("wis-zig: complete needs a command line, e.g. wis-zig complete 'git ch'\n");
        return 2;
    }
    var reg = wisc_registry.Registry.init(alloc) catch {
        eprint("wis-zig: bundle load failed\n");
        return 1;
    };
    const e = suggest.Engine{ .registry = &reg };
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
    _ = @import("spec/bundle.zig");
    _ = @import("spec/parser.zig");
    _ = @import("spec/filter.zig");
    _ = @import("spec/resolver.zig");
    _ = @import("suggest.zig");
}
