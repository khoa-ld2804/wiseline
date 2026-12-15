//! Command-line tokenizer — line-for-line port of internal/spec/parser.go.
//!
//! KEY: four active states (reading-quoted, reading-quote-continued,
//! reading-flag, reading-cmd) preserve upstream's state machine exactly, so
//! the parity tests hold. Long options split at `=` ONLY while a flag is
//! being read — splitting any word at `=` would break `env FOO=bar git ch`.
//!
//! All indexing is by UNICODE CODE POINT (Go `rune`), not byte. The input is
//! decoded once into an offset table so token text is still a zero-copy
//! slice of the original line.
//!
//! The allocator is expected to be an arena: token strings borrow from
//! `line`, but list/sanitized strings come from it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// ShellFlavor selects which family of escape/quote rules tokenizes a line.
pub const ShellFlavor = enum {
    /// bash/zsh/xonsh/nushell: ' " ` quote, \ escapes
    posix,
    /// ' " quote; backslash escapes inside single quotes too
    fish,
    /// ' " quote, ` escapes (NOT a quote char)
    powershell,
    /// " quotes, ^ escapes
    cmd,

    pub fn esc(f: ShellFlavor) u21 {
        return switch (f) {
            .posix, .fish => '\\',
            .powershell => '`',
            .cmd => '^',
        };
    }

    pub fn isQuote(f: ShellFlavor, ch: u21) bool {
        return switch (f) {
            .posix => ch == '\'' or ch == '"' or ch == '`',
            .fish, .powershell => ch == '\'' or ch == '"',
            .cmd => ch == '"',
        };
    }
};

/// UnsplitToken is the pre-split word an attached-value token came from.
pub const UnsplitToken = struct {
    word: []const u8,
    offset: usize,
    token_length: usize,
    complete: bool,
    parts: usize,

    /// Reconstructs the token as it appeared before `=` splitting.
    pub fn wholeToken(u: *UnsplitToken) CommandToken {
        return .{
            .token = u.word[u.offset..],
            .complete = u.complete,
            .token_length = u.token_length,
        };
    }
};

/// CommandToken is one word of the tokenized command line.
pub const CommandToken = struct {
    token: []const u8 = "",
    complete: bool = false,
    is_option: bool = false,
    is_quoted: bool = false,
    is_quote_continued: bool = false,
    is_persistent: bool = false,
    /// Marks every token after a bare `--`: positional-only.
    is_raw: bool = false,
    /// How many CHARACTERS this token occupies on the command line,
    /// including surrounding quote chars ("checkout -> 9, "a b" -> 5).
    token_length: usize = 0,
    /// Marks an option token whose value was attached with `=`
    /// (--opt=value). The resolver must not confuse it with --opt value.
    separated: bool = false,
    /// Retains the whole shell word before `=` splitting, so a required
    /// option value can consume it as one unit.
    unsplit: ?*UnsplitToken = null,
};

const Span = struct { start: usize, end: usize }; // rune indexes into the lexed segment

/// Parses a command line with POSIX rules, taking only the last pipeline
/// segment (`a | b && c` completes `c`).
pub fn parseCommand(alloc: Allocator, line: []const u8) ![]CommandToken {
    return parseCommandFor(alloc, line, .posix);
}

/// Parses with a specific shell's escape/quote rules.
pub fn parseCommandFor(alloc: Allocator, line: []const u8, flavor: ShellFlavor) ![]CommandToken {
    const last = try lastSegment(alloc, line, flavor);
    const trimmed = std.mem.trimStart(u8, last, " \t");
    const lexed = try lex(alloc, trimmed, flavor);
    try sanitize(alloc, lexed.tokens.items, flavor);
    try retainUnsplitWords(alloc, lexed.tokens.items, lexed.spans.items, trimmed);
    markRawAfterDashdash(lexed.tokens.items);
    return lexed.tokens.items;
}

/// Rune-offset table: `offs[i]` is the byte offset of code point `i`, and
/// `offs[n]` is `s.len`. Invalid UTF-8 bytes count as one rune each.
pub fn decodeOffsets(alloc: Allocator, s: []const u8) ![]const usize {
    var offs = try alloc.alloc(usize, s.len + 1);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        offs[n] = i;
        n += 1;
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + len <= s.len) len else 1;
    }
    offs[n] = s.len;
    return offs[0 .. n + 1];
}

/// Returns the substring just past the last top-level compound delimiter
/// (||, &&, ;, |), honoring quote and escape parity.
pub fn lastSegment(alloc: Allocator, line: []const u8, flavor: ShellFlavor) ![]const u8 {
    const offs = try decodeOffsets(alloc, line);
    const n = offs.len - 1; // rune count
    const esc = flavor.esc();
    var best: usize = 0;
    var quote: u21 = 0;
    var in_quote = false;
    var escaped_next = false;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ch: u21 = blk: {
            const bytes = line[offs[i]..offs[i + 1]];
            break :blk std.unicode.utf8Decode(bytes) catch 0xFFFD;
        };
        const escaped = escaped_next;
        escaped_next = ch == esc and !escaped;
        if (in_quote) {
            // POSIX and PowerShell single quotes treat the escape char
            // literally. PowerShell embeds an apostrophe by doubling it.
            if (ch == quote and (!escaped or (quote == '\'' and flavor != .fish))) {
                if (quote == '\'' and flavor == .powershell and i + 1 < n) {
                    const next: u21 = blk: {
                        const bytes = line[offs[i + 1]..offs[i + 2]];
                        break :blk std.unicode.utf8Decode(bytes) catch 0xFFFD;
                    };
                    if (next == '\'') {
                        i += 1;
                        escaped_next = false;
                    } else {
                        in_quote = false;
                    }
                } else {
                    in_quote = false;
                }
            }
            continue;
        }
        if (flavor.isQuote(ch) and !escaped) {
            quote = ch;
            in_quote = true;
            continue;
        }
        if (!escaped) {
            if ((ch == '|' or ch == '&') and i + 1 < n) {
                const next: u21 = blk: {
                    const bytes = line[offs[i + 1]..offs[i + 2]];
                    break :blk std.unicode.utf8Decode(bytes) catch 0xFFFD;
                };
                if (next == ch) {
                    i += 1;
                    best = i + 1;
                    escaped_next = false;
                } else if (ch == ';' or ch == '|') {
                    best = i + 1;
                }
            } else if (ch == ';' or ch == '|') {
                best = i + 1;
            }
        }
    }
    return line[offs[best]..];
}

const Lexed = struct {
    tokens: std.ArrayListUnmanaged(CommandToken),
    spans: std.ArrayListUnmanaged(Span),
};

fn lex(alloc: Allocator, command: []const u8, flavor: ShellFlavor) !Lexed {
    var tokens: std.ArrayListUnmanaged(CommandToken) = .empty;
    var spans: std.ArrayListUnmanaged(Span) = .empty;
    const offs = try decodeOffsets(alloc, command);
    const n = offs.len - 1;

    var reading_quoted = false;
    var reading_quote_continued = false;
    var reading_flag = false;
    var reading_cmd = false;
    var reading_idx: usize = 0;
    var quote_char: u21 = 0;
    const esc = flavor.esc();
    var escaped_next = false;
    var skip_doubled_quote = false;

    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        const ch: u21 = blk: {
            const bytes = command[offs[idx]..offs[idx + 1]];
            break :blk std.unicode.utf8Decode(bytes) catch 0xFFFD;
        };
        const escaped = escaped_next;
        escaped_next = ch == esc and !escaped;
        if (skip_doubled_quote) {
            skip_doubled_quote = false;
            continue;
        }
        const reading = reading_quoted or reading_quote_continued or reading_flag or reading_cmd;

        if (!reading and flavor.isQuote(ch)) {
            reading_quoted = true;
            reading_idx = idx;
            quote_char = ch;
            continue;
        } else if (!reading and ch == '-') {
            reading_flag = true;
            reading_idx = idx;
            continue;
        } else if (!reading and !isSpace(ch)) {
            reading_cmd = true;
            reading_idx = idx;
            continue;
        }

        const has_next = idx + 1 < n;
        const next_char: u21 = if (has_next) blk: {
            const bytes = command[offs[idx + 1]..offs[idx + 2]];
            break :blk std.unicode.utf8Decode(bytes) catch 0xFFFD;
        } else 0;

        if (reading_quoted and ch == quote_char and (!escaped or (quote_char == '\'' and flavor != .fish))) {
            if (quote_char == '\'' and flavor == .powershell and has_next and next_char == '\'') {
                skip_doubled_quote = true;
                continue;
            }
            const next_is_space = !has_next or isSpace(next_char);
            if (!next_is_space) {
                // `"hello"world` — keep reading as quote-continued
                reading_quoted = false;
                reading_quote_continued = true;
            } else {
                reading_quoted = false;
                const complete = has_next and isSpace(next_char);
                try tokens.append(alloc, .{
                    .token = decodeQuoted(alloc, slice(command, offs, reading_idx + 1, idx), flavor, quote_char) catch return error.OutOfMemory,
                    .complete = complete,
                    .is_quoted = true,
                    .token_length = idx - reading_idx + 1,
                });
                try spans.append(alloc, .{ .start = reading_idx, .end = idx + 1 });
            }
        } else if (reading_quote_continued and isSpace(ch) and !escaped) {
            reading_quote_continued = false;
            try tokens.append(alloc, .{
                .token = slice(command, offs, reading_idx, idx),
                .complete = true,
                .is_quoted = true,
                .is_quote_continued = true,
                .token_length = idx - reading_idx,
            });
            try spans.append(alloc, .{ .start = reading_idx, .end = idx });
        } else if (reading_flag and (isSpace(ch) or ch == '=')) {
            reading_flag = false;
            try tokens.append(alloc, .{
                .token = slice(command, offs, reading_idx, idx),
                .complete = true,
                .is_option = true,
                .token_length = idx - reading_idx,
                .separated = ch == '=',
            });
            try spans.append(alloc, .{ .start = reading_idx, .end = idx });
            if (ch == '=' and idx + 1 == n) {
                // `--flag=` with nothing after: an empty in-progress value.
                try tokens.append(alloc, .{});
                try spans.append(alloc, .{ .start = n, .end = n });
            }
        } else if (reading_cmd and isSpace(ch) and !escaped) {
            reading_cmd = false;
            try tokens.append(alloc, .{
                .token = slice(command, offs, reading_idx, idx),
                .complete = true,
                .token_length = idx - reading_idx,
            });
            try spans.append(alloc, .{ .start = reading_idx, .end = idx });
        }
    }

    // Flush a trailing in-progress token.
    if (reading_quoted or reading_quote_continued or reading_flag or reading_cmd) {
        try spans.append(alloc, .{ .start = reading_idx, .end = n });
        if (reading_quoted) {
            try tokens.append(alloc, .{
                .token = decodeQuoted(alloc, slice(command, offs, reading_idx + 1, n), flavor, quote_char) catch return error.OutOfMemory,
                .is_quoted = true,
                .token_length = n - reading_idx,
            });
        } else if (reading_quote_continued) {
            try tokens.append(alloc, .{
                .token = slice(command, offs, reading_idx, n),
                .is_quoted = true,
                .is_quote_continued = true,
                .token_length = n - reading_idx,
            });
        } else {
            try tokens.append(alloc, .{
                .token = slice(command, offs, reading_idx, n),
                .is_option = reading_flag,
                .token_length = n - reading_idx,
            });
        }
    }
    return .{ .tokens = tokens, .spans = spans };
}

fn isSpace(ch: u21) bool {
    return ch == ' ' or ch == '\t';
}

fn slice(command: []const u8, offs: []const usize, start_ch: usize, end_ch: usize) []const u8 {
    const n = offs.len - 1;
    if (end_ch < start_ch or end_ch > n) return "";
    return command[offs[start_ch]..offs[end_ch]];
}

fn decodeQuoted(alloc: Allocator, token: []const u8, flavor: ShellFlavor, quote: u21) ![]const u8 {
    if (flavor == .powershell and quote == '\'')
        return replaceAll(alloc, token, "''", "'");
    return token;
}

/// replaceAll that returns the input slice unchanged when there is no
/// occurrence (no allocation).
fn replaceAll(alloc: Allocator, s: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, s, needle) == null) return s;
    return std.mem.replaceOwned(u8, alloc, s, needle, replacement);
}

/// Unescapes `<esc> ` → ` ` in non-quoted tokens and unwraps
/// quote-continued tokens (strips their embedded quote characters).
fn sanitize(alloc: Allocator, tokens: []CommandToken, flavor: ShellFlavor) !void {
    const esc = flavor.esc();
    var buf: [4]u8 = undefined;
    const esc_space = try encodeRune(&buf, esc);
    const esc_space_pair = try std.mem.concat(alloc, u8, &.{ esc_space, " " });
    var quote_buf: [4]u8 = undefined;
    for (tokens) |*t| {
        if (!t.is_quoted) {
            if (std.mem.indexOf(u8, t.token, esc_space_pair) != null)
                t.token = try replaceAll(alloc, t.token, esc_space_pair, " ");
        }
        if (t.is_quote_continued and t.token.len > 0) {
            const quote = t.token[0]; // quote chars are always ASCII
            const qs = try encodeRune(&quote_buf, quote);
            // \" -> sentinel -> "" -> unchanged -> sentinel -> "
            const sentinel = "\x1b";
            var protected: []const u8 = undefined;
            if (flavor == .powershell and quote == '\'') {
                protected = try replaceAll(alloc, t.token, "''", sentinel);
            } else if (quote == '\'' and flavor != .fish) {
                protected = t.token;
            } else {
                const pair = try std.mem.concat(alloc, u8, &.{ esc_space, qs });
                protected = try replaceAll(alloc, t.token, pair, sentinel);
            }
            t.token = try replaceAll(alloc, try replaceAll(alloc, protected, qs, ""), sentinel, qs);
        }
    }
}

fn encodeRune(buf: []u8, ch: u21) ![]const u8 {
    const n = try std.unicode.utf8Encode(ch, buf);
    return buf[0..n];
}

/// Reattaches the whole pre-split word to every token of an `--opt=value`
/// group, so a REQUIRED option value can consume it as one unit.
fn retainUnsplitWords(alloc: Allocator, tokens: []CommandToken, spans: []const Span, command: []const u8) !void {
    const offs = try decodeOffsets(alloc, command);
    const n = offs.len - 1;
    var start: usize = 0;
    while (start < tokens.len) {
        if (!tokens[start].separated) {
            start += 1;
            continue;
        }
        var end = start;
        var word: std.ArrayListUnmanaged(u8) = .empty;
        while (true) {
            try word.appendSlice(alloc, tokens[end].token);
            if (!tokens[end].separated) break;
            try word.append(alloc, '=');
            if (end + 1 >= tokens.len or spans[end + 1].start != spans[end].end + 1) break;
            end += 1;
        }
        var raw_end = spans[end].end;
        if (tokens[end].separated) raw_end += 1;
        var complete = tokens[end].complete;
        if (tokens[end].separated and raw_end < n) {
            complete = true;
        } else if (tokens[end].separated) {
            complete = false;
        }
        if (raw_end > n) raw_end = n;
        var token_length = raw_end - spans[start].start;
        const full = try word.toOwnedSlice(alloc);
        var offset: usize = 0;
        const group_len = end - start + 1;
        for (0..group_len) |part| {
            const t = &tokens[start + part];
            if (t.separated) {
                const u = try alloc.create(UnsplitToken);
                u.* = .{
                    .word = full,
                    .offset = offset,
                    .token_length = token_length,
                    .complete = complete,
                    .parts = group_len - part,
                };
                t.unsplit = u;
            }
            offset += t.token.len;
            if (t.separated) offset += 1;
            const sub = t.token_length + @as(usize, if (t.separated) 1 else 0);
            if (sub > token_length) {
                token_length = 0;
            } else {
                token_length -= sub;
            }
        }
        start = end + 1;
    }
}

fn markRawAfterDashdash(tokens: []CommandToken) void {
    var after = false;
    for (tokens) |*t| {
        if (after) {
            t.is_raw = true;
            t.is_option = false;
        } else if (std.mem.eql(u8, t.token, "--") and t.complete) {
            after = true;
        }
    }
}

// ---------------------------------------------------------------------------
// The 63-case upstream parser parity suite, ported from upstream
// inshellisense's parser.test.ts (as mirrored in inshellisense-rs).

fn toks(a: Allocator, line: []const u8) ![]const []const u8 {
    const tokens = try parseCommand(a, line);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (tokens) |tk| try out.append(a, tk.token);
    return out.items;
}

fn toks2(a: Allocator, line: []const u8, flavor: ShellFlavor) ![]const []const u8 {
    const tokens = try parseCommandFor(a, line, flavor);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (tokens) |tk| try out.append(a, tk.token);
    return out.items;
}

fn expectToks(got: []const []const u8, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (got, want) |g, w| try std.testing.expectEqualStrings(w, g);
}

test "simple split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectToks(try toks(arena.allocator(), "git status"), &.{ "git", "status" });
}

test "long option with equals splits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectToks(try toks(arena.allocator(), "cargo build --target=wasm32"), &.{ "cargo", "build", "--target", "wasm32" });
}

test "equals in plain word stays whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tk = try parseCommand(a, "env FOO=bar git ch ");
    try expectToks(try toks(a, "env FOO=bar git ch "), &.{ "env", "FOO=bar", "git", "ch" });
    try std.testing.expect(tk[1].complete);
    try std.testing.expect(!tk[1].is_option);
}

test "combined shorts stay joined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectToks(try toks(arena.allocator(), "tar -xzf a.tar.gz"), &.{ "tar", "-xzf", "a.tar.gz" });
}

test "unclosed quote is incomplete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try parseCommand(arena.allocator(), "git commit -m \"hello");
    const last = got[got.len - 1];
    try std.testing.expectEqualStrings("hello", last.token);
    try std.testing.expect(!last.complete);
}

test "trailing space emits no tail token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ts = try parseCommand(arena.allocator(), "git ");
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    try std.testing.expect(ts[0].complete);
}

test "partial word incomplete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ts = try parseCommand(arena.allocator(), "git ch");
    try std.testing.expectEqual(@as(usize, 2), ts.len);
    try std.testing.expect(!ts[1].complete);
}

test "pipe takes last segment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectToks(try toks(arena.allocator(), "ls -la | grep foo"), &.{ "grep", "foo" });
}

test "quoted separator does not split segment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectToks(try toks(a, "git commit -m \"a;b\" --am"), &.{ "git", "commit", "-m", "a;b", "--am" });
    try expectToks(try toks(a, "echo \"a|b\" x"), &.{ "echo", "a|b", "x" });
    try expectToks(try toks(a, "echo \"a;b\" | grep foo"), &.{ "grep", "foo" });
}

test "escaped backslash lets quote close" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectToks(try toks(a, "git commit -m \"a\\\\\" --am"), &.{ "git", "commit", "-m", "a\\\\", "--am" });
    const ts = try parseCommand(a, "git commit -m \"a\\\" --am");
    try std.testing.expect(!ts[ts.len - 1].complete);
}

test "double dash marks raw" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ts = try parseCommand(arena.allocator(), "git log -- file1 file2");
    var raw1 = false;
    var raw2 = false;
    for (ts) |x| {
        if (std.mem.eql(u8, x.token, "file1")) raw1 = x.is_raw;
        if (std.mem.eql(u8, x.token, "file2")) raw2 = x.is_raw;
    }
    try std.testing.expect(raw1);
    try std.testing.expect(raw2);
}

test "quoted string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ts = try parseCommand(arena.allocator(), "git commit -m \"hello world\"");
    const msg = ts[ts.len - 1];
    try std.testing.expectEqualStrings("hello world", msg.token);
    try std.testing.expect(msg.is_quoted);
}

test "upstream parser parity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { name: []const u8, line: []const u8, want: []const []const u8 }{
        .{ .name = "flag_with_value", .line = "cmd --flag value", .want = &.{ "cmd", "--flag", "value" } },
        .{ .name = "flag_equals_value", .line = "cmd --flag=value", .want = &.{ "cmd", "--flag", "value" } },
        .{ .name = "flag_equals_single_quoted", .line = "cmd --flag='value' ", .want = &.{ "cmd", "--flag", "value" } },
        .{ .name = "flag_equals_double_quoted", .line = "cmd --flag=\"value\" ", .want = &.{ "cmd", "--flag", "value" } },
        .{ .name = "single_quoted_arg", .line = "cmd 'value' ", .want = &.{ "cmd", "value" } },
        .{ .name = "bare_value_arg", .line = "cmd value ", .want = &.{ "cmd", "value" } },
        .{ .name = "short_flag_space_value", .line = "cmd -f value ", .want = &.{ "cmd", "-f", "value" } },
        .{ .name = "short_flag_space_single_quoted", .line = "cmd -f 'value' ", .want = &.{ "cmd", "-f", "value" } },
        .{ .name = "short_flag_equals_double_quoted", .line = "cmd -f=\"value\" ", .want = &.{ "cmd", "-f", "value" } },
        .{ .name = "short_flag_equals_incomplete_quote", .line = "cmd -f='val", .want = &.{ "cmd", "-f", "val" } },
        .{ .name = "short_flag_trailing_space", .line = "cmd -f ", .want = &.{ "cmd", "-f" } },
        .{ .name = "single_command_trailing_space", .line = "cmd ", .want = &.{"cmd"} },
        .{ .name = "double_quoted_value", .line = "cmd \"value\" ", .want = &.{ "cmd", "value" } },
        .{ .name = "pipe_two_commands", .line = "cmd1 | cmd2 ", .want = &.{"cmd2"} },
        .{ .name = "empty_single_quotes", .line = "cmd '' ", .want = &.{ "cmd", "" } },
        .{ .name = "empty_double_quotes", .line = "cmd \"\" ", .want = &.{ "cmd", "" } },
        .{ .name = "flag_equals_no_value", .line = "cmd --flag=", .want = &.{ "cmd", "--flag", "" } },
        .{ .name = "flag_equals_empty_single_quotes", .line = "cmd --flag=''", .want = &.{ "cmd", "--flag", "" } },
        .{ .name = "flag_equals_empty_double_quotes", .line = "cmd --flag=\"\"", .want = &.{ "cmd", "--flag", "" } },
        .{ .name = "two_quoted_args", .line = "cmd 'hello' \"world\" ", .want = &.{ "cmd", "hello", "world" } },
        .{ .name = "its_quote", .line = "cmd \"it's\" ", .want = &.{ "cmd", "it's" } },
        .{ .name = "multi_operator_chain", .line = "cmd1 | cmd2 && cmd3 ; cmd4", .want = &.{"cmd4"} },
        .{ .name = "or_then_pipe", .line = "cmd1 || cmd2 | cmd3", .want = &.{"cmd3"} },
    };
    for (cases) |c| {
        const got = try toks(a, c.line);
        expectToks(got, c.want) catch |e| {
            std.debug.print("case {s}: {s}\n", .{ c.name, c.line });
            return e;
        };
    }
}

test "upstream parser properties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // single_command: no trailing space → incomplete
    var ts = try parseCommand(a, "cmd");
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    try std.testing.expect(!ts[0].complete);
    // short_flag_alone is an option
    ts = try parseCommand(a, "cmd -f");
    try std.testing.expectEqual(@as(usize, 2), ts.len);
    try std.testing.expect(ts[1].is_option);
    // command_with_dash
    ts = try parseCommand(a, "cmd1 -");
    try std.testing.expectEqualStrings("-", ts[ts.len - 1].token);
    try std.testing.expect(ts[ts.len - 1].is_option);
    // emoji / empty / whitespace
    ts = try parseCommand(a, "😀");
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    try std.testing.expectEqualStrings("😀", ts[0].token);
    ts = try parseCommand(a, "");
    try std.testing.expectEqual(@as(usize, 0), ts.len);
    ts = try parseCommand(a, "   ");
    try std.testing.expectEqual(@as(usize, 0), ts.len);
    ts = try parseCommand(a, "cmd   ");
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    try std.testing.expect(ts[0].complete);
    // mixed_quotes_double_then_single: unclosed quote stays incomplete
    ts = try parseCommand(a, "cmd \"value' ");
    try std.testing.expect(!ts[ts.len - 1].complete);
    // incomplete quotes
    for ([_][]const u8{ "cmd 'incomplete", "cmd \"incomplete" }) |line| {
        ts = try parseCommand(a, line);
        try std.testing.expect(!ts[ts.len - 1].complete);
    }
    // tab splits
    ts = try parseCommand(a, "cmd\targ");
    try std.testing.expect(ts.len >= 2);
    // quote-continued
    ts = try parseCommand(a, "cmd1 \"item1\"item2");
    try std.testing.expect(ts.len >= 2);
    ts = try parseCommand(a, "cmd1 \"item1\"item2 item3");
    try std.testing.expect(ts.len >= 3);
    // short_flag_equals_value
    try expectToks(try toks(a, "cmd -f=value "), &.{ "cmd", "-f", "value" });
    // short_flag_equals_empty
    ts = try parseCommand(a, "cmd -f=");
    try expectToks(try toks(a, "cmd -f="), &.{ "cmd", "-f", "" });
    try std.testing.expect(!ts[ts.len - 1].complete);
}

test "powershell flavor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ts = try parseCommandFor(a, "Get-ChildItem my` file", .powershell);
    const last = ts[ts.len - 1];
    try std.testing.expectEqualStrings("my file", last.token);
    try std.testing.expect(!last.complete);
    ts = try parseCommandFor(a, "echo `x", .powershell);
    try std.testing.expectEqualStrings("`x", ts[ts.len - 1].token);
}

test "single quoted escape char is literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "echo 'a\\' | git ch", "echo 'a\\' ; git ch" }) |line| {
        try expectToks(try toks(a, line), &.{ "git", "ch" });
    }
    try expectToks(try toks(a, "echo 'a\\' next"), &.{ "echo", "a\\", "next" });
}

test "fish flavor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectToks(try toks2(a, "echo 'a\\'|b' | git ch", .fish), &.{ "git", "ch" });
    var ts = try parseCommandFor(a, "echo 'a\\' | git ch", .fish);
    try std.testing.expectEqualStrings("echo", ts[0].token);
    ts = try parseCommandFor(a, "echo `literal | git ch", .fish);
    try std.testing.expectEqualStrings("git", ts[0].token);
}

test "cmd flavor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ts = try parseCommandFor(a, "dir my^ file", .cmd);
    const last = ts[ts.len - 1];
    try std.testing.expectEqualStrings("my file", last.token);
    try std.testing.expect(!last.complete);
    try expectToks(try toks2(a, "dir 'a b'", .cmd), &.{ "dir", "'a", "b'" });
}

test "attached word provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { line: []const u8, value: []const u8, length: usize, parts: usize, complete: bool }{
        .{ .line = "cmd --flag=va", .value = "--flag=va", .length = 9, .parts = 2, .complete = false },
        .{ .line = "cmd --flag=\"va lue\" ", .value = "--flag=va lue", .length = 15, .parts = 2, .complete = true },
        .{ .line = "cmd --flag= value", .value = "--flag=", .length = 7, .parts = 1, .complete = true },
        .{ .line = "cmd --outer=--flag=va", .value = "--outer=--flag=va", .length = 17, .parts = 3, .complete = false },
    };
    for (cases) |c| {
        const tokens = try parseCommand(a, c.line);
        const u = tokens[1].unsplit orelse {
            std.debug.print("case {s}: expected unsplit word\n", .{c.line});
            return error.TestUnexpectedResult;
        };
        const wt = u.wholeToken();
        try std.testing.expectEqualStrings(c.value, wt.token);
        try std.testing.expectEqual(c.length, wt.token_length);
        try std.testing.expectEqual(c.parts, u.parts);
        try std.testing.expectEqual(c.complete, wt.complete);
    }
}

test "long escape runs preserve parity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flavors = [_]struct { esc: u8, flavor: ShellFlavor }{
        .{ .esc = '\\', .flavor = .posix },
        .{ .esc = '`', .flavor = .powershell },
        .{ .esc = '^', .flavor = .cmd },
    };
    for (flavors) |tc| {
        const run_even = try a.alloc(u8, 16000);
        @memset(run_even, tc.esc);
        const run_odd = try a.alloc(u8, 16001);
        @memset(run_odd, tc.esc);
        const even = try std.mem.concat(a, u8, &.{ "echo ", run_even, "| git ch" });
        try std.testing.expectEqualStrings("git", (try parseCommandFor(a, even, tc.flavor))[0].token);
        const odd = try std.mem.concat(a, u8, &.{ "echo ", run_odd, "| git ch" });
        try std.testing.expectEqualStrings("echo", (try parseCommandFor(a, odd, tc.flavor))[0].token);
    }
}
