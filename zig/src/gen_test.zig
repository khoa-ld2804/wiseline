//! gen.zig tests — port of the internal/gen/gen.go test surface: split,
//! templates, listPaths, script generators + post-processors, glob,
//! file_exists_then, project-file readers and the per-token memo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("spec/model.zig");
const gen = @import("gen.zig");

const sys_io: std.Io = std.Options.debug_io;

/// Root fixture directory; every test creates/destroys only entries under it.
/// Windows: drive-qualified with forward slashes, the one spelling both Zig
/// and Git's sh read as the same directory (sh maps a bare /tmp to its own
/// temp dir, Zig to the current drive's \tmp).
const fixture_root = if (@import("builtin").os.tag == .windows) "C:/tmp/opencode/wis-gen-test" else "/tmp/opencode/wis-gen-test";

fn fixture(alloc: Allocator, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(alloc, fmt, args) catch unreachable;
}

fn writeFile(path: []const u8, data: []const u8) void {
    std.Io.Dir.cwd().writeFile(sys_io, .{ .sub_path = path, .data = data }) catch |err| {
        std.debug.print("writeFile {s}: {any}\n", .{ path, err });
        unreachable;
    };
}

fn mkdir(path: []const u8) void {
    std.Io.Dir.cwd().createDirPath(sys_io, path) catch unreachable;
}

fn mkfile(path: []const u8) void {
    writeFile(path, "");
}

/// Removes a fixture subtree: files first, then the directories in reverse
/// depth order (deleteDir fails on non-empty dirs).
fn rmFile(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(sys_io, path) catch {};
}

fn rmDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteDir(sys_io, path) catch {};
}

/// Recursively deletes every entry under `path` (NOT path itself). Used to
/// reset the fixture between tests: the Zig test runner randomizes test
/// order, so fixtures must be re-created deterministically. Only paths
/// under the fixture root are ever passed in.
fn wipeDir(alloc: Allocator, path: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(sys_io, path, .{ .iterate = true }) catch return;
    defer dir.close(sys_io);
    var it = dir.iterate();
    while (it.next(sys_io) catch null) |e| {
        const child = std.fs.path.join(alloc, &.{ path, e.name }) catch continue;
        if (e.kind == .directory) {
            wipeDir(alloc, child);
            rmDir(child);
        } else {
            rmFile(child);
        }
    }
}

// ----------------------------------------------------------------------------
// SplitPathPrefix

test "splitPathPrefix" {
    const cases = .{
        .{ "", "", "" },
        .{ "a", "", "a" },
        .{ "/a", "/", "a" },
        .{ "/a/b.txt", "/a/", "b.txt" },
        .{ "dir/", "dir/", "" },
        .{ "a\\b", "a\\", "b" },
        .{ "C:\\x\\y", "C:\\x\\", "y" },
    };
    inline for (cases) |c| {
        const sp = gen.splitPathPrefix(c[0]);
        try std.testing.expectEqualStrings(c[1], sp.dir);
        try std.testing.expectEqualStrings(c[2], sp.base);
    }
}

// ----------------------------------------------------------------------------
// listPaths / templates on a fixture dir

const Fixture = struct {
    /// Recreates the whole fixture deterministically:
    ///   .hidden.txt  afile.txt  other.log  zdir/  zdir/deep.txt
    ///   pkg/package.json
    ///   node_modules/.bin/{eslint,tsc,inner/}
    ///   ws/Cargo.toml   ws/sub/deeper/
    fn setup(alloc: Allocator) []const u8 {
        wipeDir(alloc, fixture_root);
        mkdir(fixture_root);
        writeFile(fixture_root ++ "/afile.txt", "x");
        writeFile(fixture_root ++ "/other.log", "x");
        writeFile(fixture_root ++ "/.hidden.txt", "x");
        mkdir(fixture_root ++ "/zdir");
        mkfile(fixture_root ++ "/zdir/deep.txt");
        mkdir(fixture_root ++ "/pkg");
        writeFile(fixture_root ++ "/pkg/package.json",
            \\{"scripts":{"test":"jest","build":"tsc","zeta":"x"}}
        );
        mkdir(fixture_root ++ "/node_modules/.bin/inner");
        mkfile(fixture_root ++ "/node_modules/.bin/eslint");
        mkfile(fixture_root ++ "/node_modules/.bin/tsc");
        mkdir(fixture_root ++ "/ws/sub/deeper");
        writeFile(fixture_root ++ "/ws/Cargo.toml",
            \\[package]
            \\name = "ws"
            \\
            \\[workspace]
            \\members = ["crates/a", 'crates/b', ]
        );
        return fixture_root;
    }
};

test "listPaths: substring on basename, dotfiles first, types" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    // empty needle: everything, alphabetical; Go appends the VISIBLE group
    // first and the HIDDEN group after (the "dotfiles first" comment in
    // gen.go describes the SORT order inside each group, not the output).
    const all = try gen.listPaths(a, fixture_root, "", false, false);
    try std.testing.expectEqual(@as(usize, 7), all.len);
    try std.testing.expectEqualStrings("afile.txt", all[0].name);
    try std.testing.expectEqualStrings("node_modules", all[1].name);
    try std.testing.expectEqualStrings("other.log", all[2].name);
    try std.testing.expectEqualStrings("pkg", all[3].name);
    try std.testing.expectEqualStrings("ws", all[4].name);
    try std.testing.expectEqualStrings("zdir", all[5].name);
    try std.testing.expectEqualStrings(".hidden.txt", all[6].name);
    try std.testing.expectEqual(model.SuggestionType.folder, all[1].suggestion_type);
    for (all) |s| try std.testing.expect(s.external);
    for (all) |s| try std.testing.expectEqual(@as(u8, 55), s.priority.?);

    // upstream-verified: `ls fil` shows `afile.txt` (SUBSTRING, not prefix)
    const fil = try gen.listPaths(a, fixture_root, "fil", false, false);
    try std.testing.expectEqual(@as(usize, 1), fil.len);
    try std.testing.expectEqualStrings("afile.txt", fil[0].name);

    // dir prefix retained on the full name
    const deep = try gen.listPaths(a, fixture_root, "zdir/", false, false);
    try std.testing.expectEqual(@as(usize, 1), deep.len);
    try std.testing.expectEqualStrings("zdir/deep.txt", deep[0].name);

    // dir prefix is part of the match (dir/, i.e. base "" matches all)
    const under = try gen.listPaths(a, fixture_root, "zdir", false, false);
    try std.testing.expectEqual(@as(usize, 1), under.len);
    try std.testing.expectEqualStrings("zdir", under[0].name);
    try std.testing.expectEqual(model.SuggestionType.folder, under[0].suggestion_type);

    // dirsOnly: no files
    const dirs = try gen.listPaths(a, fixture_root, "", true, false);
    try std.testing.expectEqual(@as(usize, 4), dirs.len);
    try std.testing.expectEqualStrings("node_modules", dirs[0].name);
    try std.testing.expectEqualStrings("pkg", dirs[1].name);
    try std.testing.expectEqualStrings("ws", dirs[2].name);
    try std.testing.expectEqualStrings("zdir", dirs[3].name);

    // missing target dir: no suggestions
    const none = try gen.listPaths(a, fixture_root ++ "/nope", "", false, false);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "listPaths: .. only viaGenerator & folders" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    // plain folders template: no ".."
    const plain = try gen.templateSuggestions(a, "folders", fixture_root, "", null, &.{}, false);
    var has_dotdot = false;
    for (plain) |s| {
        if (std.mem.eql(u8, s.name, "..")) has_dotdot = true;
    }
    try std.testing.expect(!has_dotdot);

    // generator form: ".." sorts last (priority 50) and matches the needle
    const via_gen = try gen.templateSuggestions(a, "folders", fixture_root, "", null, &.{}, true);
    try std.testing.expectEqual(@as(usize, 5), via_gen.len); // 4 dirs + ".."
    const last = via_gen[via_gen.len - 1];
    try std.testing.expectEqualStrings("..", last.name);
    try std.testing.expectEqual(model.SuggestionType.folder, last.suggestion_type);
    try std.testing.expectEqual(@as(u8, 50), last.priority.?);

    // needle ".": contains matches "." — only ".." qualifies
    const dot = try gen.templateSuggestions(a, "folders", fixture_root, ".", null, &.{}, true);
    try std.testing.expectEqual(@as(usize, 1), dot.len);
    try std.testing.expectEqualStrings("..", dot[0].name);

    // needle "q": no dir matches and no ".."
    const q = try gen.templateSuggestions(a, "folders", fixture_root, "q", null, &.{}, true);
    try std.testing.expectEqual(@as(usize, 0), q.len);

    // filepaths template never adds "..", even via generator
    const fp = try gen.templateSuggestions(a, "filepaths", fixture_root, "", null, &.{}, true);
    for (fp) |s| try std.testing.expect(!std.mem.eql(u8, s.name, ".."));
}

test "templates: history offline/online, help" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // offline: no history
    const off = try gen.templateSuggestions(a, "history", "/tmp", "", null, &.{}, false);
    try std.testing.expectEqual(@as(usize, 0), off.len);

    const hist = [_][]const u8{ "git status", "ls -la" };
    const on = try gen.templateSuggestions(a, "history", "/tmp", "", &hist, &.{}, false);
    try std.testing.expectEqual(@as(usize, 2), on.len);
    try std.testing.expectEqualStrings("git status", on[0].name);
    try std.testing.expectEqual(@as(u8, 55), on[0].priority.?);

    // unknown template: nothing
    const unk = try gen.templateSuggestions(a, "nope", "/tmp", "", null, &.{}, false);
    try std.testing.expectEqual(@as(usize, 0), unk.len);

    // help: parent's subcommands, hidden skipped, priority default 50
    var subs = [_]model.Subcommand{
        .{ .names = &.{"checkout"}, .priority = 60 },
        .{ .names = &.{"secret"}, .hidden = true },
        .{ .names = &.{"status"} },
    };
    const help = try gen.templateSuggestions(a, "help", "/tmp", "", null, &subs, false);
    try std.testing.expectEqual(@as(usize, 2), help.len);
    try std.testing.expectEqualStrings("checkout", help[0].name);
    try std.testing.expectEqual(@as(u8, 60), help[0].priority.?);
    try std.testing.expectEqualStrings("status", help[1].name);
    try std.testing.expectEqual(@as(u8, 50), help[1].priority.?);
    try std.testing.expectEqual(model.SuggestionType.subcommand, help[0].suggestion_type);
}

// ----------------------------------------------------------------------------
// Script generators

fn scriptGen(input: model.ScriptInput, post: ?model.PostProcess) model.Generator.ScriptGen {
    return .{ .input = input, .post_process = post, .timeout_ms = 5000 };
}

test "script gen: shell + none post-process (clean lines)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const sg = scriptGen(.{ .kind = "shell", .script = "printf '* main\\n  feat\\n\\n  \\n'" }, null);
    const out = gen.runScriptGen(a, &sg, fixture_root) orelse return error.TestUnexpectedResult;
    // cleanRawLine: trims, strips "* ", drops empties
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("main", out[0].name);
    try std.testing.expectEqualStrings("feat", out[1].name);
    try std.testing.expectEqual(@as(u8, 60), out[0].priority.?);
    try std.testing.expectEqual(model.SuggestionType.arg, out[0].suggestion_type);
    try std.testing.expect(out[0].external);
}

// A timed-out generator must not leave its background children running.
// Windows has no process groups and msys shells break the parent chain, so
// this pins the Job Object there (Unix: the process group).
test "script gen: a timeout kills the generator's whole tree" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    var sg = scriptGen(.{ .kind = "shell", .script = "(sleep 2; echo alive > marker) & sleep 15" }, null);
    sg.timeout_ms = 300;
    const t0 = gen.nowMs();
    try std.testing.expect(gen.runScriptGen(a, &sg, fixture_root) == null);
    try std.testing.expect(gen.nowMs() - t0 < 3000);
    try sys_io.sleep(.fromSeconds(3), .awake); // past the child's 2 s: it must be dead
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(sys_io, fixture_root ++ "/marker", .{}));
}

test "script gen: argv is exec'd literally (never re-serialized)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A single shell word that would glob/must not be re-quoted: printf with
    // a literal `*` and a `$` expansion that must reach sh untouched.
    const argv = [_][]const u8{ "sh", "-c", "printf 'a*b $HOME='" };
    const sg = scriptGen(.{ .kind = "argv", .argv = &argv }, null);
    const out = gen.runScriptGen(a, &sg, fixture_root) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("a*b $HOME=", out[0].name);
}

test "script gen: split_on and split post-process override" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // split_on ","
    var sg = scriptGen(.{ .kind = "shell", .script = "printf 'x, y, z'" }, null);
    sg.split_on = ",";
    const out = gen.runScriptGen(a, &sg, fixture_root) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("x", out[0].name);
    try std.testing.expectEqualStrings("y", out[1].name);
    try std.testing.expectEqualStrings("z", out[2].name);

    // post_process split with sep="|" OVERRIDES split_on
    var sg2 = scriptGen(.{ .kind = "shell", .script = "printf 'p|q'" }, .{ .kind = "split", .sep = "|" });
    sg2.split_on = ",";
    const out2 = gen.runScriptGen(a, &sg2, fixture_root) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), out2.len);
    try std.testing.expectEqualStrings("p", out2[0].name);
    try std.testing.expectEqualStrings("q", out2[1].name);
}

test "post-processors: split_lines / filtered" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_][]const u8{ "alpha", "  skip me", "", "beta" };

    const sl = try gen.applyPostProcessKind(a, &lines, .{ .kind = "split_lines" });
    // Go keeps non-empty lines as-is: whitespace-only lines survive
    // split_lines (only the empty string is dropped).
    try std.testing.expectEqual(@as(usize, 3), sl.len);
    try std.testing.expectEqualStrings("alpha", sl[0].name);
    try std.testing.expectEqualStrings("  skip me", sl[1].name);
    try std.testing.expectEqualStrings("beta", sl[2].name);

    const flt = try gen.applyPostProcessKind(a, &lines, .{
        .kind = "split_lines_filtered",
        .skip_prefixes = &.{"  skip"},
    });
    try std.testing.expectEqual(@as(usize, 2), flt.len);
    try std.testing.expectEqualStrings("alpha", flt[0].name);
    try std.testing.expectEqualStrings("beta", flt[1].name);
}

test "post-processors: json_parse / json_path" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc2 = [_][]const u8{"{\"packages\":[{\"name\":\"npm\",\"description\":\"the manager\"},{\"name\":\"yarn\"},{\"description\":\"no name\"}]}"};
    const out = try gen.applyPostProcessKind(a, &doc2, .{ .kind = "json_parse" });
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("npm", out[0].name);
    try std.testing.expectEqualStrings("the manager", out[0].description.?);
    try std.testing.expectEqualStrings("yarn", out[1].name);
    try std.testing.expect(out[0].external);

    // json_path: object walk (dotted path is accepted too)
    const obj = [_][]const u8{"{\"apps\":{\"deploy\":{\"name\":\"kubectl\"}}}"};
    const pathed = try gen.applyPostProcessKind(a, &obj, .{ .kind = "json_path", .path = "apps/deploy" });
    try std.testing.expectEqual(@as(usize, 1), pathed.len);
    try std.testing.expectEqualStrings("kubectl", pathed[0].name);

    // broken json: no suggestions
    const bad = [_][]const u8{"{oops"};
    const none = try gen.applyPostProcessKind(a, &bad, .{ .kind = "json_parse" });
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "post-processors: git_branches / git_branch_list" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = [_][]const u8{ "* main", "  feature", "HEAD", "remotes/origin/main" };
    const br = try gen.applyPostProcessKind(a, &lines, .{ .kind = "git_branches" });
    try std.testing.expectEqual(@as(usize, 3), br.len);
    try std.testing.expectEqualStrings("main", br[0].name);
    try std.testing.expectEqualStrings("feature", br[1].name);
    try std.testing.expectEqualStrings("origin/main", br[2].name); // remotes/ stripped

    const list = try gen.applyPostProcessKind(a, &lines, .{ .kind = "git_branch_list" });
    // git_branch_list keeps HEAD (not "remotes/" style), no "-> " skip here
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("main", list[0].name);
    try std.testing.expectEqual(@as(u8, 100), list[0].priority.?); // current
    try std.testing.expectEqualStrings("feature", list[1].name);
    try std.testing.expectEqual(@as(u8, 75), list[1].priority.?);
}

test "post-processors: key_value_colon / first_token_rest / table_column" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const kv = [_][]const u8{ "name: The Name", "novalue:", "nocolon" };
    const kvs = try gen.applyPostProcessKind(a, &kv, .{ .kind = "key_value_colon" });
    try std.testing.expectEqual(@as(usize, 2), kvs.len);
    try std.testing.expectEqualStrings("name", kvs[0].name);
    try std.testing.expectEqualStrings("The Name", kvs[0].description.?);
    try std.testing.expectEqualStrings("novalue", kvs[1].name);
    try std.testing.expect(kvs[1].description == null);

    const ft = [_][]const u8{ "git push origin main", "   ", "solo" };
    const fts = try gen.applyPostProcessKind(a, &ft, .{ .kind = "first_token_rest" });
    try std.testing.expectEqual(@as(usize, 2), fts.len);
    try std.testing.expectEqualStrings("git", fts[0].name);
    try std.testing.expectEqualStrings("push origin main", fts[0].description.?);
    try std.testing.expectEqualStrings("solo", fts[1].name);
    try std.testing.expect(fts[1].description == null);

    const tb = [_][]const u8{ "a b c", "p q", "solo", "x y z w" };
    const tbs = try gen.applyPostProcessKind(a, &tb, .{ .kind = "table_column", .index = 1 });
    try std.testing.expectEqual(@as(usize, 3), tbs.len);
    try std.testing.expectEqualStrings("b", tbs[0].name);
    try std.testing.expectEqualStrings("q", tbs[1].name);
    try std.testing.expectEqualStrings("y", tbs[2].name);
}

test "post-process: pattern wraps an inner transform" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inner = model.PostProcess{ .kind = "git_branch_list" };
    const pp = model.PostProcess{ .kind = "pattern", .inner = &inner };
    const lines = [_][]const u8{ "* main", "  feature" };
    const out = try gen.applyPostProcess(a, &lines, pp);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("main", out[0].name);
    try std.testing.expectEqual(@as(u8, 100), out[0].priority.?);
}

test "script gen: non-zero exit and unknown input kind yield nothing" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sg = scriptGen(.{ .kind = "shell", .script = "exit 3" }, null);
    try std.testing.expectEqual(@as(?[]model.Suggestion, null), gen.runScriptGen(a, &sg, fixture_root));

    const sg2 = scriptGen(.{ .kind = "unknown" }, null);
    try std.testing.expectEqual(@as(?[]model.Suggestion, null), gen.runScriptGen(a, &sg2, fixture_root));
}

// ----------------------------------------------------------------------------
// Glob

test "runGlob expands via sh ls" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const out = gen.runGlob(a, fixture_root ++ "/*.log", fixture_root);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings(fixture_root ++ "/other.log", out[0].name);
    try std.testing.expectEqual(model.SuggestionType.file, out[0].suggestion_type);
    try std.testing.expectEqual(@as(u8, 60), out[0].priority.?);
    try std.testing.expect(out[0].external);

    // no matches: nothing
    const none = gen.runGlob(a, fixture_root ++ "/*.nomatch", fixture_root);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    // empty pattern: nothing
    const empty = gen.runGlob(a, "", fixture_root);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

// ----------------------------------------------------------------------------
// file_exists_then

test "file_exists_then: present / content miss / absent" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const sub = a.create(model.Subcommand) catch unreachable;
    sub.* = .{ .names = &.{ "manage.py", "manage" }, .description = "Django" };
    var g = model.Generator{
        .kind = "file_exists_then",
        .path = "afile.txt",
        .subcommand = sub,
    };
    const out = try gen.fileExistsThen(a, &g, fixture_root);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("manage.py", out[0].name);
    try std.testing.expectEqualStrings("Django", out[0].description.?);
    try std.testing.expectEqual(@as(u8, 60), out[0].priority.?);
    try std.testing.expectEqual(model.SuggestionType.subcommand, out[0].suggestion_type);
    try std.testing.expect(!out[0].external); // spec-authored, not external

    // content_contains hit (file content is "x")
    g.content_contains = "x";
    const hit = try gen.fileExistsThen(a, &g, fixture_root);
    try std.testing.expectEqual(@as(usize, 2), hit.len);

    // content_contains miss
    g.content_contains = "django-does-not-appear";
    const miss = try gen.fileExistsThen(a, &g, fixture_root);
    try std.testing.expectEqual(@as(usize, 0), miss.len);

    // absent file
    g.content_contains = null;
    g.path = "definitely-missing-file.xyz";
    const absent = try gen.fileExistsThen(a, &g, fixture_root);
    try std.testing.expectEqual(@as(usize, 0), absent.len);

    // no subcommand payload: nothing
    var g2 = model.Generator{ .kind = "file_exists_then", .path = "afile.txt" };
    const nosub = try gen.fileExistsThen(a, &g2, fixture_root);
    try std.testing.expectEqual(@as(usize, 0), nosub.len);
}

test "file_exists_then: only the first 256 KiB is searched" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    // 300 KiB file: needle inside the cap, needle past the cap (Go truncates
    // data to 256<<10 before strings.Contains).
    const cap = 256 << 10;
    var big: std.ArrayListUnmanaged(u8) = .empty;
    big.appendSlice(a, "needle-early\n") catch unreachable;
    big.appendNTimes(a, 'x', cap) catch unreachable;
    big.appendSlice(a, "\nneedle-late\n") catch unreachable;
    writeFile(fixture_root ++ "/big.txt", big.items);

    const sub = a.create(model.Subcommand) catch unreachable;
    sub.* = .{ .names = &.{"manage.py"} };
    var g = model.Generator{
        .kind = "file_exists_then",
        .path = "big.txt",
        .subcommand = sub,
    };
    g.content_contains = "needle-early";
    try std.testing.expectEqual(@as(usize, 1), (try gen.fileExistsThen(a, &g, fixture_root)).len);

    g.content_contains = "needle-late"; // beyond the 256 KiB cap
    try std.testing.expectEqual(@as(usize, 0), (try gen.fileExistsThen(a, &g, fixture_root)).len);
    rmFile(fixture_root ++ "/big.txt");
}

// ----------------------------------------------------------------------------
// Project-file readers

test "project_file: package_json_scripts" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const out = try gen.projectFile(a, "package_json_scripts", fixture_root ++ "/pkg");
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("build", out[0].name); // sorted
    try std.testing.expectEqualStrings("tsc", out[0].description.?);
    try std.testing.expectEqualStrings("test", out[1].name);
    try std.testing.expectEqualStrings("zeta", out[2].name);
    try std.testing.expectEqual(@as(u8, 70), out[0].priority.?);
    try std.testing.expectEqual(model.SuggestionType.arg, out[0].suggestion_type);

    // broken/absent json: nothing
    writeFile(fixture_root ++ "/pkg/package.json", "{broken");
    const none = try gen.projectFile(a, "package_json_scripts", fixture_root ++ "/pkg");
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const missing = try gen.projectFile(a, "package_json_scripts", fixture_root);
    try std.testing.expectEqual(@as(usize, 0), missing.len);

    // a non-string script value fails Go's map[string]string decode → none
    writeFile(fixture_root ++ "/pkg/package.json",
        \\{"scripts":{"build":"tsc","broken":123}}
    );
    const nonstring = try gen.projectFile(a, "package_json_scripts", fixture_root ++ "/pkg");
    try std.testing.expectEqual(@as(usize, 0), nonstring.len);
}

test "project_file: node_modules_binaries walks up" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const deep = fixture_root ++ "/node_modules/.bin/inner";
    const out = try gen.projectFile(a, "node_modules_binaries", deep);
    try std.testing.expectEqual(@as(usize, 3), out.len); // 2 files + inner dir
    try std.testing.expectEqualStrings("eslint", out[0].name);
    try std.testing.expectEqualStrings("Run eslint from node_modules", out[0].description.?);
    try std.testing.expectEqual(@as(u8, 65), out[0].priority.?);
    try std.testing.expectEqual(model.SuggestionType.subcommand, out[0].suggestion_type);
}

test "project_file: cargo_workspace_members walks up" {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    // BUG-FAITHFUL (verified with `go run` against the copied Go code): Go's
    // parseCargoMembers calls extractTomlTable(section, "members"), but a
    // `members = [...]` line is a VALUE, not a [members] table header, so
    // the nested lookup is always empty and Go yields NOTHING for any
    // canonical Cargo workspace. We replicate that exactly.
    const out = try gen.projectFile(a, "cargo_workspace_members", fixture_root ++ "/ws/sub/deeper");
    try std.testing.expectEqual(@as(usize, 0), out.len);

    // no Cargo.toml anywhere up the tree: nothing
    const none = try gen.projectFile(a, "cargo_workspace_members", fixture_root ++ "/zdir");
    try std.testing.expectEqual(@as(usize, 0), none.len);

    // unknown reader: nothing
    const unk = try gen.projectFile(a, "unknown_reader", fixture_root);
    try std.testing.expectEqual(@as(usize, 0), unk.len);
}

// ----------------------------------------------------------------------------
// Token memo

test "memo: two calls with same context + generator run the fn once" {
    gen.memoClear();

    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Counter = struct {
        runs: usize = 0,
        fn run(self: *@This(), alloc: Allocator) ?[]model.Suggestion {
            self.runs += 1;
            var out = alloc.alloc(model.Suggestion, 1) catch return null;
            out[0] = .{ .name = "once", .suggestion_type = .arg, .priority = 60, .external = true };
            return out;
        }
    };
    var counter = Counter{};
    const ctx = &counter;

    const v1 = gen.withTokenContext(a, 0xCAFE, 0xBEEF, ctx, Counter.run) catch return error.TestUnexpectedResult;
    // A DIFFERENT arena must still hit the memo (copies out of the store).
    var arena2 = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena2.deinit();
    const v2 = gen.withTokenContext(arena2.allocator(), 0xCAFE, 0xBEEF, ctx, Counter.run) catch return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(usize, 1), counter.runs);
    try std.testing.expectEqualStrings("once", v1[0].name);
    try std.testing.expectEqualStrings("once", v2[0].name);

    // A different token context (or gen id) runs again.
    const v3 = gen.withTokenContext(a, 0xCAFF, 0xBEEF, ctx, Counter.run) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), counter.runs);
    try std.testing.expectEqualStrings("once", v3[0].name);

    gen.memoClear();
}

// ----------------------------------------------------------------------------
// suggestionsForArg assembly order

test "suggestionsForArg: spec suggestions + templates + generators" {
    gen.memoClear();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = Fixture.setup(a);

    const spec_sugg = [_]model.Suggestion{.{ .name = "from-spec" }};
    var gens = [_]model.Generator{
        .{ .kind = "template", .template = "folders" },
        .{ .kind = "glob", .pattern = fixture_root ++ "/*.log" },
    };
    const arg = model.Arg{
        .suggestions = @constCast(&spec_sugg),
        .templates = &.{"history"},
        .generators = &gens,
    };
    const hist = [_][]const u8{"hist-entry"};
    const out = try gen.suggestionsForArg(a, &arg, fixture_root, "", &hist, &.{}, 0x1);

    // order: spec suggestions, then templates (never ".."), then generators
    // (generator folders ADDS ".." before the glob generator's output).
    try std.testing.expectEqualStrings("from-spec", out[0].name);
    try std.testing.expectEqualStrings("hist-entry", out[1].name);
    var found_glob = false;
    var found_dotdot = false;
    for (out[2..]) |s| {
        if (std.mem.eql(u8, s.name, fixture_root ++ "/other.log")) found_glob = true;
        if (std.mem.eql(u8, s.name, "..")) found_dotdot = true;
    }
    try std.testing.expect(found_glob);
    try std.testing.expect(found_dotdot);
    gen.memoClear();
}

// ----------------------------------------------------------------------------
// Fixture cleanup

test "cleanup fixture tree" {
    // wipe everything the suite created (test runner order is random, so
    // every test re-creates what it needs; this is best-effort final cleanup)
    wipeDir(std.heap.c_allocator, fixture_root);
    rmDir(fixture_root);
}
