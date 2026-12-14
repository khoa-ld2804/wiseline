//! Port of internal/history/history.go — parses shell history files and ranks
//! past commands by usage, so the tools you actually run float to the top of
//! completion.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

/// File IO and the wall clock both go through the process-wide debug Io
/// (statically initialized single-threaded instance).
const sys_io: std.Io = std.Options.debug_io;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

fn envValue(alloc: Allocator, name: [*:0]const u8) Allocator.Error!?[]u8 {
    const v = getenv(name) orelse return null;
    const s = std.mem.span(v);
    if (s.len == 0) return null;
    return try alloc.dupe(u8, s);
}

/// Shell identifies the wrapped shell.
pub const Shell = enum {
    bash,
    zsh,
    fish,
    pwsh,
    powershell,
    xonsh,
    nu,
    cmd,

    pub fn name(s: Shell) []const u8 {
        return @tagName(s);
    }

    pub fn fromString(s: []const u8) ?Shell {
        const info = @typeInfo(Shell).@"enum";
        inline for (info.field_names, 0..) |fname, i| {
            if (std.mem.eql(u8, s, fname)) return @enumFromInt(info.field_values[i]);
        }
        return null;
    }
};

/// maxEntries caps the in-memory snapshot (newest kept).
const max_entries = 10000;

/// maxFileBytes: carried from Go, where it is declared but never enforced —
/// parseFile reads unbounded (bufio.Scanner has no byte cap). The port reads
/// unbounded too; per-LINE caps (256 KiB history / 1 MiB usage) are enforced
/// by splitLines like Go's Scanner.
const max_file_bytes = 16 << 20;

/// halfLifeDays: usage score halves every 14 days since last use.
const half_life_days: f64 = 14.0;

const UsageRecord = struct {
    count: i64 = 0,
    /// Unix milliseconds of the last use.
    last_ms: i64 = 0,
};

/// Store is the shell-history snapshot plus the wiseline usage log.
///
/// KEY: upstream inshellisense ranks history purely by recency (newest
/// first). OUR addition is the usage log: every executed command is appended
/// to ~/.local/share/wiseline/usage.jsonl and scores candidates by
/// count × 2^(-daysSinceLastUse/14) — frequent + recent beats merely recent.
pub const Store = struct {
    mu: std.Io.RwLock = std.Io.RwLock.init,
    alloc: Allocator,
    shell: Shell,
    entries_list: []const []const u8 = &.{}, // newest first, deduped; owned
    usage: std.StringHashMapUnmanaged(UsageRecord) = .empty,
    usage_by: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(i64)) = .empty, // dir -> command -> count
    log_path: []u8, // owned

    /// NewStore loads history + usage for a shell. logPath empty = read-only.
    pub fn init(alloc: Allocator, shell: Shell, usage_log_path: []const u8) Allocator.Error!Store {
        var s = Store{
            .alloc = alloc,
            .shell = shell,
            .log_path = try alloc.dupe(u8, usage_log_path),
        };
        errdefer alloc.free(s.log_path);
        s.entries_list = try loadFor(alloc, shell);
        errdefer freeEntries(alloc, s.entries_list);
        try s.loadUsage();
        return s;
    }

    pub fn deinit(s: *Store) void {
        freeEntries(s.alloc, s.entries_list);
        // Inner maps borrow the command keys from `usage` — free only the
        // inner map storage and the outer dir keys.
        var dit = s.usage_by.iterator();
        while (dit.next()) |e| {
            e.value_ptr.deinit(s.alloc);
            s.alloc.free(e.key_ptr.*);
        }
        s.usage_by.deinit(s.alloc);
        var uit = s.usage.iterator();
        while (uit.next()) |e| {
            s.alloc.free(e.key_ptr.*);
        }
        s.usage.deinit(s.alloc);
        s.alloc.free(s.log_path);
        s.* = undefined;
    }

    /// Entries returns the newest-first snapshot.
    pub fn entries(s: *Store) []const []const u8 {
        s.mu.lockSharedUncancelable(sys_io);
        defer s.mu.unlockShared(sys_io);
        return s.entries_list;
    }

    /// Revision is the max mtime over candidate history files (0 if none).
    pub fn revision(s: *Store) i64 {
        var max: i64 = 0;
        const paths = candidates(s.alloc, s.shell) catch return 0;
        defer {
            for (paths) |p| s.alloc.free(p);
            s.alloc.free(paths);
        }
        for (paths) |p| {
            const st = std.Io.Dir.cwd().statFile(sys_io, p, .{}) catch continue;
            const m = st.mtime.toMilliseconds();
            if (m > max) {
                max = m;
            }
        }
        return max;
    }

    /// RefreshReload reloads the history snapshot if its revision moved.
    pub fn refreshReload(s: *Store, last: i64) Allocator.Error!i64 {
        const rev = s.revision();
        if (rev != 0 and rev != last) {
            s.mu.lockUncancelable(sys_io);
            const fresh = loadFor(s.alloc, s.shell) catch |err| {
                s.mu.unlock(sys_io);
                return err;
            };
            freeEntries(s.alloc, s.entries_list);
            s.entries_list = fresh;
            s.mu.unlock(sys_io);
        }
        return rev;
    }

    /// BestTail returns the tail of the highest-scored history entry that
    /// starts with line and is longer than it. The result borrows from the
    /// entries snapshot.
    pub fn bestTail(s: *Store, line: []const u8) ?[]const u8 {
        s.mu.lockSharedUncancelable(sys_io);
        defer s.mu.unlockShared(sys_io);
        var best: ?[]const u8 = null;
        var best_score: f64 = -1.0;
        for (s.entries_list) |h| {
            if (h.len > line.len and std.mem.startsWith(u8, h, line)) {
                const sc = s.score(h);
                if (sc > best_score) {
                    best_score = sc;
                    best = h[line.len..];
                }
            }
        }
        return best;
    }

    /// UsageBoost maps a first-word command name to a boosted popup priority.
    /// Frequent + recent commands outrank the default 40.
    pub fn usageBoost(s: *Store, name: []const u8) ?u8 {
        s.mu.lockSharedUncancelable(sys_io);
        defer s.mu.unlockShared(sys_io);
        const u = s.usage.get(name) orelse return null;
        if (u.count == 0) {
            return null;
        }
        const sc = s.score(name);
        if (sc < 0.5) {
            return null;
        }
        return @intFromFloat(@min(100.0, 41.0 + sc * 4.0));
    }

    /// Caller must hold the lock.
    fn score(s: *const Store, cmd: []const u8) f64 {
        const u = s.usage.get(cmd) orelse {
            // never logged: positional recency, tiny positive so newest wins
            return 0.1;
        };
        const now_ms = std.Io.Timestamp.now(sys_io, .real).toMilliseconds();
        const days = @as(f64, @floatFromInt(now_ms - u.last_ms)) / 86_400_000.0;
        return @as(f64, @floatFromInt(u.count)) * std.math.pow(f64, 0.5, days / half_life_days);
    }

    /// RecordExecution appends one usage record. Called when the session detects
    /// a submitted command line.
    pub fn recordExecution(s: *Store, line: []const u8, dir: []const u8) Allocator.Error!void {
        const cmd = std.mem.trim(u8, line, " \t\r\n\x0b\x0c");
        if (cmd.len == 0) {
            return;
        }
        var first = cmd;
        if (std.mem.indexOfAny(u8, cmd, " \t")) |i| {
            first = cmd[0..i];
        }
        const now_ms = std.Io.Timestamp.now(sys_io, .real).toMilliseconds();
        {
            s.mu.lockUncancelable(sys_io);
            defer s.mu.unlock(sys_io);
            const gop = try s.usage.getOrPut(s.alloc, first);
            if (!gop.found_existing) {
                gop.key_ptr.* = try s.alloc.dupe(u8, first);
                gop.value_ptr.* = .{};
            }
            gop.value_ptr.count += 1;
            gop.value_ptr.last_ms = now_ms;
            const dgop = try s.usage_by.getOrPut(s.alloc, dir);
            if (!dgop.found_existing) {
                dgop.key_ptr.* = try s.alloc.dupe(u8, dir);
                dgop.value_ptr.* = .empty;
            }
            // Inner keys borrow the usage map's duped string.
            const igop = try dgop.value_ptr.getOrPut(s.alloc, gop.key_ptr.*);
            if (!igop.found_existing) igop.value_ptr.* = 0;
            igop.value_ptr.* += 1;
        }

        if (s.log_path.len == 0) {
            return;
        }
        const d = std.Io.Dir.cwd();
        if (std.mem.lastIndexOfScalar(u8, s.log_path, '/')) |slash| {
            if (slash > 0) {
                d.createDirPath(sys_io, s.log_path[0..slash]) catch {};
            }
        }
        var f = d.createFile(sys_io, s.log_path, .{
            .truncate = false,
            // 0o644 (owner rw, world r) is a POSIX mode; the Windows
            // Permissions enum is attribute-based and has no fromMode.
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o644),
        }) catch return;
        defer f.close(sys_io);
        const size = (f.stat(sys_io) catch return).size;

        var line_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer line_buf.deinit(s.alloc);
        appendEscaped(s.alloc, &line_buf, cmd) catch return;
        var num_buf: [24]u8 = undefined;
        const ts_str = std.fmt.bufPrint(&num_buf, "{d}", .{now_ms}) catch unreachable;
        const full = std.mem.concat(s.alloc, u8, &.{
            line_buf.items, &.{0x1f}, dir, &.{0x1f}, ts_str, "\n",
        }) catch return;
        defer s.alloc.free(full);
        f.writePositionalAll(sys_io, full, size) catch return;
    }

    fn loadUsage(s: *Store) Allocator.Error!void {
        if (s.log_path.len == 0) {
            return;
        }
        const content = std.Io.Dir.cwd().readFileAlloc(sys_io, s.log_path, s.alloc, .unlimited) catch return;
        defer s.alloc.free(content);

        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        defer lines.deinit(s.alloc);
        splitLines(s.alloc, content, 1 << 20, &lines) catch return;

        for (lines.items) |text| {
            var parts: [3][]const u8 = undefined;
            var nparts: usize = 0;
            var it = std.mem.splitScalar(u8, text, 0x1f);
            while (it.next()) |part| {
                if (nparts == 3) {
                    nparts += 1;
                    break;
                }
                parts[nparts] = part;
                nparts += 1;
            }
            if (nparts != 3) {
                continue;
            }
            const cmd_raw = parts[0];
            const dir = parts[1];
            var ts: i64 = 0;
            for (parts[2]) |c| {
                if (c < '0' or c > '9') {
                    ts = 0;
                    break;
                }
                ts = ts *% 10 +% (c - '0');
            }
            const cmd = try unescapeUsage(s.alloc, cmd_raw);
            defer s.alloc.free(cmd);
            var first = cmd;
            if (std.mem.indexOfAny(u8, cmd, " \t")) |i| {
                first = cmd[0..i];
            }
            const gop = try s.usage.getOrPut(s.alloc, first);
            if (!gop.found_existing) {
                gop.key_ptr.* = try s.alloc.dupe(u8, first);
                gop.value_ptr.* = .{};
            }
            gop.value_ptr.count += 1;
            if (ts > gop.value_ptr.last_ms) {
                gop.value_ptr.last_ms = ts;
            }
            const dgop = try s.usage_by.getOrPut(s.alloc, dir);
            if (!dgop.found_existing) {
                dgop.key_ptr.* = try s.alloc.dupe(u8, dir);
                dgop.value_ptr.* = .empty;
            }
            const igop = try dgop.value_ptr.getOrPut(s.alloc, gop.key_ptr.*);
            if (!igop.found_existing) igop.value_ptr.* = 0;
            igop.value_ptr.* += 1;
        }
    }
};

fn freeEntries(alloc: Allocator, entries: []const []const u8) void {
    for (entries) |e| alloc.free(e);
    if (entries.len > 0) alloc.free(entries);
}

/// Escapes the command for the usage log: "\\" → "\\\\", "\n" → "\\n",
/// ";" → "\\;". (Go strings.NewReplacer, single pass.)
fn appendEscaped(alloc: Allocator, b: *std.ArrayListUnmanaged(u8), cmd: []const u8) Allocator.Error!void {
    for (cmd) |c| {
        switch (c) {
            '\\' => try b.appendSlice(alloc, "\\\\"),
            '\n' => try b.appendSlice(alloc, "\\n"),
            ';' => try b.appendSlice(alloc, "\\;"),
            else => try b.append(alloc, c),
        }
    }
}

/// Inverse of appendEscaped. Caller owns the result.
fn unescapeUsage(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(alloc);
    try b.ensureTotalCapacity(alloc, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            if (s[i + 1] == '\\') {
                try b.append(alloc, '\\');
                i += 2;
                continue;
            }
            if (s[i + 1] == 'n') {
                try b.append(alloc, '\n');
                i += 2;
                continue;
            }
            if (s[i + 1] == ';') {
                try b.append(alloc, ';');
                i += 2;
                continue;
            }
        }
        try b.append(alloc, s[i]);
        i += 1;
    }
    return b.toOwnedSlice(alloc);
}

/// Splits content on '\n' the way Go's bufio.Scanner (ScanLines) does:
/// trailing '\r' dropped, scanning stops at a line longer than max_line_bytes.
fn splitLines(alloc: Allocator, content: []const u8, max_line_bytes: usize, out: *std.ArrayListUnmanaged([]const u8)) Allocator.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= content.len) : (i += 1) {
        if (i == content.len or content[i] == '\n') {
            var line = content[start..i];
            if (line.len > 0 and line[line.len - 1] == '\r') {
                line = line[0 .. line.len - 1];
            }
            if (line.len > max_line_bytes) {
                return; // scanner errors out and stops
            }
            try out.append(alloc, line);
            start = i + 1;
        }
    }
}

// ---- shell history file parsing ----

/// candidates lists history file paths for a shell, $HISTFILE first.
/// Caller owns the returned paths. (pub for the test suite.)
pub fn candidates(alloc: Allocator, shell: Shell) Allocator.Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    if (try envValue(alloc, "HISTFILE")) |hf| {
        try out.append(alloc, hf);
    }
    const home = (try envValue(alloc, "HOME")) orelse return try out.toOwnedSlice(alloc);
    defer alloc.free(home);
    switch (shell) {
        .zsh => try appendJoined(alloc, &out, &.{ home, ".zsh_history" }),
        .pwsh, .powershell => {
            // PSReadLine writes plain-line history here (both pwsh 7 and
            // Windows PowerShell 5.1); parsePosix handles the format.
            if (try userConfigDir(alloc)) |cfg| {
                defer alloc.free(cfg);
                try appendJoined(alloc, &out, &.{ cfg, "Microsoft", "Windows", "PowerShell", "PSReadLine", "ConsoleHost_history.txt" });
            }
        },
        .fish => {
            if (try envValue(alloc, "XDG_DATA_HOME")) |xdg| {
                defer alloc.free(xdg);
                try appendJoined(alloc, &out, &.{ xdg, "fish", "fish_history" });
            }
            try appendJoined(alloc, &out, &.{ home, ".local", "share", "fish", "fish_history" });
            try appendJoined(alloc, &out, &.{ home, ".config", "fish", "fish_history" });
        },
        else => try appendJoined(alloc, &out, &.{ home, ".bash_history" }), // bash and everything posix-ish
    }
    return try out.toOwnedSlice(alloc);
}

/// filepath.Join equivalent for these always-clean components (empty parts
/// skipped, joined with '/'). Caller owns the result.
fn joinPath(alloc: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(alloc);
    for (parts) |p| {
        if (p.len == 0) continue;
        if (b.items.len > 0 and b.items[b.items.len - 1] != '/') {
            try b.append(alloc, '/');
        }
        try b.appendSlice(alloc, p);
    }
    return b.toOwnedSlice(alloc);
}

fn appendJoined(alloc: Allocator, out: *std.ArrayListUnmanaged([]const u8), parts: []const []const u8) Allocator.Error!void {
    try out.append(alloc, try joinPath(alloc, parts));
}

/// os.UserConfigDir equivalent: %AppData% on Windows, else $XDG_CONFIG_HOME
/// (must be absolute) or $HOME/.config. null on error (entry is skipped).
fn userConfigDir(alloc: Allocator) Allocator.Error!?[]u8 {
    if (builtin.os.tag == .windows) {
        return envValue(alloc, "APPDATA");
    }
    if (try envValue(alloc, "XDG_CONFIG_HOME")) |xdg| {
        if (std.fs.path.isAbsolute(xdg)) return xdg;
        alloc.free(xdg); // Go returns an error for a relative XDG path
        return null;
    }
    const home = (try envValue(alloc, "HOME")) orelse return null;
    defer alloc.free(home);
    return try joinPath(alloc, &.{ home, ".config" });
}

fn loadFor(alloc: Allocator, shell: Shell) Allocator.Error![]const []const u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var entries: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    const paths = try candidates(a, shell);
    outer: for (paths) |p| {
        for (try parseFile(a, p, shell)) |e| {
            if (seen.contains(e)) {
                continue;
            }
            try seen.put(a, e, {});
            // newest first: Go prepends; append + final reverse is the same list
            try entries.append(alloc, try alloc.dupe(u8, e));
            if (entries.items.len >= max_entries) {
                break :outer;
            }
        }
    }
    const owned = try entries.toOwnedSlice(alloc);
    std.mem.reverse([]const u8, owned);
    return owned;
}

pub fn parseFile(a: Allocator, path: []const u8, shell: Shell) Allocator.Error![][]const u8 {
    const st = std.Io.Dir.cwd().statFile(sys_io, path, .{}) catch return &.{};
    if (st.kind != .file) {
        return &.{};
    }
    const content = std.Io.Dir.cwd().readFileAlloc(sys_io, path, a, .unlimited) catch return &.{};

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    try splitLines(a, content, 256 * 1024, &lines);
    switch (shell) {
        .zsh => return parseZsh(a, lines.items),
        .fish => return parseFish(a, lines.items),
        else => return parsePosix(a, lines.items),
    }
}

/// parsePosix: one command per line; an odd trailing backslash run continues
/// to the next line (joined with a space); `#`-prefixed HISTTIMEFORMAT
/// stamps are skipped.
pub fn parsePosix(a: Allocator, lines: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var carry: ?[]const u8 = null;
    for (lines) |l_in| {
        var l = l_in;
        if (carry) |c| {
            l = try std.mem.concat(a, u8, &.{ c, " ", l });
            carry = null;
        }
        if (std.mem.startsWith(u8, l, "#")) {
            continue;
        }
        if (backslashRun(l) % 2 == 1) {
            // Go TrimSuffix removes exactly one trailing backslash.
            carry = l[0 .. l.len - 1];
            continue;
        }
        if (l.len != 0) {
            try out.append(a, l);
        }
    }
    if (carry) |c| {
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn backslashRun(s: []const u8) usize {
    var n: usize = 0;
    var i = s.len;
    while (i > 0 and s[i - 1] == '\\') {
        n += 1;
        i -= 1;
    }
    return n;
}

/// parseZsh: extended format `: <start>:<elapsed>;<cmd>` (plain lines pass
/// through) after unmetafy — zsh stores 0x83 as Meta + byte^0x20.
pub fn parseZsh(a: Allocator, lines: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (lines) |l_in| {
        var l = try unmetafy(a, l_in);
        if (std.mem.startsWith(u8, l, ":")) {
            if (std.mem.indexOfScalar(u8, l, ';')) |i| {
                l = l[i + 1 ..];
            }
        }
        if (l.len != 0) {
            try out.append(a, l);
        }
    }
    return out.toOwnedSlice(a);
}

fn unmetafy(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0x83) == null) {
        return s;
    }
    var b: std.ArrayListUnmanaged(u8) = .empty;
    errdefer b.deinit(a);
    try b.ensureTotalCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x83 and i + 1 < s.len) {
            i += 1;
            try b.append(a, s[i] ^ 0x20);
        } else {
            try b.append(a, s[i]);
        }
    }
    return b.toOwnedSlice(a);
}

/// parseFish: YAML-ish `- cmd: <text>` records; literal "\n" joins lines.
pub fn parseFish(a: Allocator, lines: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (lines) |l| {
        if (std.mem.startsWith(u8, l, "- cmd: ")) {
            var cmd: []const u8 = l["- cmd: ".len..];
            cmd = try std.mem.replaceOwned(u8, a, cmd, "\\n", " ");
            if (cmd.len != 0) {
                try out.append(a, cmd);
            }
        }
    }
    return out.toOwnedSlice(a);
}
