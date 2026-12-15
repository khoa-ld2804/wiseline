//! corpus-compiler — build-time tool: emits the WISC1 compact corpus
//! (per-spec zlib blobs, binary records) from a base corpus plus patches.
//!
//! Base: the extractor's combined spec JSON (`bundle.json`: registry key ->
//! spec) or an existing wisc.bin (decoded losslessly). KEY: the shipped
//! corpus is richer than what tools/spec-extractor gets out of withfig today
//! (it drops generators whose postProcess is a JS closure: git branches,
//! brew services, ... in 17 specs), so patches are applied on top of the
//! shipped wisc.bin until the extractor reaches parity.
//! Patches: the curated generators below, then each crawled Cobra CLI
//! (corpus/native/<tool>.json, tools/spec-extractor/crawl-cobra.mjs).
//!
//! JSON is parsed here, at BUILD time, and nowhere else: the runtime reads
//! WISC and decodes one tiny blob per lookup.
//!
//! Usage: zig build corpus-compiler && ./zig-out/bin/corpus-compiler \
//!          <out.bin> <bundle.json | wisc.bin> [corpus/native/<tool>.json ...]
//!   scripts/update-corpus.sh runs both, writing internal/spec/corpus/wisc.bin

const std = @import("std");
const model = @import("spec/model.zig");
const wisc = @import("spec/wisc.zig");

const SpecMap = std.StringArrayHashMapUnmanaged(model.Subcommand);

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    // Parsed specs (and every string they reference) live until exit.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try init.args.toSlice(arena);
    if (argv.len < 3) {
        std.debug.print("usage: corpus-compiler <out.bin> <bundle.json | wisc.bin> [native/<tool>.json ...]\n", .{});
        return error.Usage;
    }
    const out_path = argv[1];
    const io = std.Options.debug_io;
    const data = try std.Io.Dir.cwd().readFileAlloc(io, argv[2], arena, .unlimited);
    var specs = try loadBase(arena, data);
    // Byte-wise sorted keys: the order the WISC index has always used.
    const keys = try arena.dupe([]const u8, specs.keys());
    std.mem.sort([]const u8, keys, {}, strLessThan);

    // Curated generator fixups: upstream Fig specs define a few dynamic
    // completions as inline JS custom generators, which static extraction
    // drops (the corpus never carried them). Re-attach the known ones as
    // ordinary script generators so BOTH runtimes get them from the corpus.
    try patchCuratedGenerators(arena, &specs);
    for (argv[3..]) |path| {
        var native = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        // Big crawls are committed gzipped (aws: 11 MB of JSON -> 1.3 MB).
        if (std.mem.startsWith(u8, native, "\x1f\x8b")) {
            var input = std.Io.Reader.fixed(native);
            var dec = std.compress.flate.Decompress.init(&input, .gzip, try arena.alloc(u8, std.compress.flate.max_window_len));
            native = try dec.reader.allocRemaining(arena, .unlimited);
        }
        try mergeNative(arena, &specs, native);
    }

    var names = std.ArrayListUnmanaged([]const u8).empty;
    defer names.deinit(gpa);
    var total_raw: usize = 0;

    // Serialize every spec into its raw record first.
    var blobs = std.ArrayListUnmanaged([]const u8).empty;
    defer blobs.deinit(gpa);
    for (keys) |name| {
        const spec = specs.getPtr(name).?;
        // Records and their compressed blobs live in the arena: freed at
        // exit together (gpa copies leaked thousands of reports per build).
        var buf = std.ArrayListUnmanaged(u8).empty;
        try wisc.encodeSub(arena, &buf, spec.*);
        try blobs.append(gpa, try buf.toOwnedSlice(arena));
        try names.append(gpa, name);
        total_raw += blobs.items[blobs.items.len - 1].len;
    }

    // Compress each blob with flate (zlib) at level 9.
    var compressed = std.ArrayListUnmanaged([]const u8).empty;
    defer compressed.deinit(gpa);
    for (blobs.items) |raw| {
        const z = try wisc.flateCompress(arena, raw);
        try compressed.append(gpa, z);
    }

    // Assemble wisc.bin: magic, version, index, blobs.
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, wisc.magic);
    try out.append(gpa, wisc.version);

    // index_len placeholder — rewritten after the index is laid out.
    const index_len_pos = out.items.len;
    try out.appendNTimes(gpa, 0, 4);
    const count_pos = out.items.len;
    var count_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_buf, @intCast(names.items.len), .little);
    try out.appendSlice(gpa, &count_buf);

    const index_start = out.items.len;
    const BlobRef = struct { placeholder_at: u32, primary: usize };
    var primary_refs = std.ArrayListUnmanaged(u32).empty;
    defer primary_refs.deinit(gpa);
    var alias_refs = std.ArrayListUnmanaged(BlobRef).empty;
    defer alias_refs.deinit(gpa);

    // Primary entries: one per spec, off/len patched after blobs are placed.
    for (names.items) |name| {
        var nb: [2]u8 = undefined;
        std.mem.writeInt(u16, &nb, @intCast(name.len), .little);
        try out.appendSlice(gpa, &nb);
        try out.appendSlice(gpa, name);
        try out.append(gpa, 1); // primary marker
        try primary_refs.append(gpa, @intCast(out.items.len));
        try out.appendNTimes(gpa, 0, 8);
    }
    // Alias entries: every non-primary root name of a spec, pointing at
    // the same blob.
    for (names.items, 0..) |name, i| {
        for (specs.getPtr(name).?.names) |alias| {
            if (std.mem.eql(u8, alias, name)) continue;
            var nb: [2]u8 = undefined;
            std.mem.writeInt(u16, &nb, @intCast(alias.len), .little);
            try out.appendSlice(gpa, &nb);
            try out.appendSlice(gpa, alias);
            try out.append(gpa, 0); // alias marker
            try alias_refs.append(gpa, .{ .placeholder_at = @intCast(out.items.len), .primary = i });
            try out.appendNTimes(gpa, 0, 8);
        }
    }
    const index_len = out.items.len - index_start;
    var il_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &il_buf, @intCast(index_len), .little);
    @memcpy(out.items[index_len_pos .. index_len_pos + 4], &il_buf);

    const entry_count: u32 = @intCast(primary_refs.items.len + alias_refs.items.len);
    var cb: [4]u8 = undefined;
    std.mem.writeInt(u32, &cb, entry_count, .little);
    @memcpy(out.items[count_pos .. count_pos + 4], &cb);

    // Blob region; patch every entry placeholder with its blob's off/len.
    var blob_positions = try gpa.alloc(u32, compressed.items.len);
    defer gpa.free(blob_positions);
    for (compressed.items, 0..) |z, i| {
        blob_positions[i] = @intCast(out.items.len);
        try out.appendSlice(gpa, z);
    }
    for (primary_refs.items, 0..) |ph, i| {
        patchEntry(out.items, ph, blob_positions[i], @intCast(compressed.items[i].len));
    }
    for (alias_refs.items) |ref| {
        patchEntry(out.items, ref.placeholder_at, blob_positions[ref.primary], @intCast(compressed.items[ref.primary].len));
    }

    var cwd_dir = std.Io.Dir.cwd();
    try cwd_dir.writeFile(io, .{
        .sub_path = out_path,
        .data = out.items,
    });

    var msg_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&msg_buf);
    try w.print("wisc.bin: {d} specs, raw {d} KB, packed {d} KB\n", .{
        names.items.len,
        total_raw / 1024,
        out.items.len / 1024,
    });
    const stdout = std.Io.File.stdout();
    _ = stdout.writeStreamingAll(io, w.buffered()) catch {};
}

/// Re-attaches dynamic generators that upstream Fig defines as inline JS
/// functions (custom generators the static extraction could not carry).
fn patchCuratedGenerators(gpa: std.mem.Allocator, specs: *SpecMap) !void {
    // node: Microsoft's current spec restricts script filepaths to js/mjs/cjs
    // via Fig's filepaths({extensions}) generator; the rs snapshot lost it.
    if (specs.getPtr("node")) |node| {
        for (node.args) |*a| {
            for (a.generators) |*gen| {
                if (std.mem.eql(u8, gen.kind, "template") and std.mem.eql(u8, gen.template, "filepaths")) {
                    gen.extensions = try gpa.dupe([]const u8, &[_][]const u8{ "mjs", "js", "cjs" });
                }
            }
        }
    }
    // aws --profile: upstream awsProfileGenerator =
    //   script ["aws", "configure", "list-profiles"], split lines, fuzzy.
    if (specs.getPtr("aws")) |aws| {
        for (aws.options) |*o| {
            if (o.names.len == 0 or !std.mem.eql(u8, o.names[0], "--profile")) continue;
            for (o.args) |*a| {
                a.filter_strategy = "fuzzy";
                const gen: @import("spec/model.zig").Generator = .{
                    .kind = "script",
                    .script = .{
                        .input = .{ .kind = "shell", .script = "aws configure list-profiles" },
                        .post_process = .{ .kind = "split_lines" },
                        .timeout_ms = 5000,
                    },
                };
                a.generators = try gpa.dupe(@import("spec/model.zig").Generator, &[_]@import("spec/model.zig").Generator{gen});
            }
        }
    }
}

fn loadBase(a: std.mem.Allocator, data: []const u8) !SpecMap {
    if (!std.mem.startsWith(u8, data, wisc.magic)) {
        // alloc_always: spec strings must not borrow `data` slices that the
        // parser may rewrite (escapes).
        const parsed = try std.json.parseFromSliceLeaky(std.json.ArrayHashMap(model.Subcommand), a, data, .{ .allocate = .alloc_always });
        return parsed.map;
    }
    var specs: SpecMap = .empty;
    const idx = try wisc.Index.parse(data);
    const scratch = try a.alloc(u8, std.compress.flate.max_window_len);
    var rest = idx.entries;
    for (0..idx.count) |_| {
        const nx = try wisc.Index.next(rest);
        rest = nx.rest;
        if (nx.e.is_primary != 1) continue; // aliases come back from spec.names
        var input = std.Io.Reader.fixed(data[nx.e.blob_off..][0..nx.e.blob_len]);
        var dec = std.compress.flate.Decompress.init(&input, .zlib, scratch);
        const raw = try dec.reader.allocRemaining(a, .unlimited);
        try specs.put(a, nx.e.name, try wisc.decodeSpec(a, raw));
    }
    return specs;
}

/// corpus/native/<tool>.json, written by tools/spec-extractor/crawl-cobra.mjs.
const Native = struct {
    tool: []const u8,
    defs: []const struct {
        names: []const []const u8,
        description: []const u8 = "",
        takes_arg: bool = false,
        /// Accepted at every level (aws --region): persistent at the root.
        global: bool = false,
    },
    /// "" = root, "config view" = a subcommand path; crawl (BFS) order, so
    /// every parent comes before its children.
    commands: std.json.ArrayHashMap(struct {
        description: ?[]const u8 = null,
        flags: []const u32 = &.{},
    }),
};

/// Adds what the real CLI has and the spec lacks — subcommands and flags.
/// Removes nothing; the one change to an existing entry is marking a root
/// option persistent when the real CLI accepts it everywhere.
fn mergeNative(a: std.mem.Allocator, specs: *SpecMap, data: []const u8) !void {
    const n = try std.json.parseFromSliceLeaky(Native, a, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    const root = specs.getPtr(n.tool) orelse return;
    const cmds = n.commands.map;
    // No root entry: a crawl reduced with --minus (only commands to add).
    const root_flags: []const u32 = if (cmds.get("")) |c| c.flags else &.{};

    // KEY: a root flag that the crawl also lists below the root is a global
    // flag (kubectl --context, aws --region): it lives ONCE, at the root,
    // marked persistent — both resolvers inherit persistent options downward
    // (also across load_spec). A spec root option of that name is marked
    // persistent rather than copied into every subcommand (aws: ~15k copies).
    var persistent: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (root_flags) |id| {
        const d = n.defs[id];
        var below = d.global;
        if (!below) for (cmds.keys(), cmds.values()) |path, c| {
            if (path.len > 0 and std.mem.indexOfScalar(u32, c.flags, id) != null) below = true;
        };
        if (below) try persistent.put(a, id, {});
        if (findOpt(root.options, d.names)) |o| {
            if (below) o.is_persistent = true;
            continue;
        }
        try addFlag(a, root, d.names, d.description, d.takes_arg, below);
    }

    var chain: std.ArrayListUnmanaged(*model.Subcommand) = .empty;
    for (cmds.keys(), cmds.values()) |path, c| {
        if (path.len == 0) continue;
        chain.clearRetainingCapacity();
        try chain.append(a, root);
        var node = root;
        var it = std.mem.splitScalar(u8, path, ' ');
        while (it.next()) |seg| {
            node = try childOrAdd(a, node, seg, if (it.peek() == null) c.description else null);
            // KEY: follow a load_spec stub into the spec it loads (aws s3api
            // -> aws/s3api): the resolver substitutes that spec, so anything
            // merged into the stub would never be seen.
            if (node.load_spec) |ls| {
                if (std.mem.eql(u8, ls.kind, "spec_path")) {
                    if (specs.getPtr(ls.name)) |loaded| node = loaded;
                }
            }
            try chain.append(a, node);
        }
        flags: for (c.flags) |id| {
            if (persistent.contains(id)) continue;
            const d = n.defs[id];
            // Already inherited from a spec ancestor's persistent option?
            for (chain.items[0 .. chain.items.len - 1]) |anc| {
                if (findOpt(anc.options, d.names)) |o| if (o.is_persistent) continue :flags;
            }
            try addFlag(a, node, d.names, d.description, d.takes_arg, false);
        }
    }
}

fn findOpt(opts: []model.Opt, names: []const []const u8) ?*model.Opt {
    for (opts) |*o| for (names) |nm| if (o.matches(nm)) return o;
    return null;
}

fn addFlag(a: std.mem.Allocator, node: *model.Subcommand, names: []const []const u8, description: []const u8, takes_arg: bool, persistent: bool) !void {
    if (findOpt(node.options, names) != null) return;
    const long = names[names.len - 1];
    const args: []model.Arg = if (takes_arg)
        try a.dupe(model.Arg, &.{.{ .name = std.mem.trimStart(u8, long, "-") }})
    else
        &.{};
    node.options = try appendOne(a, model.Opt, node.options, .{
        .names = names,
        .description = if (description.len > 0) description else null,
        .args = args,
        .is_persistent = persistent,
    });
}

fn childOrAdd(a: std.mem.Allocator, node: *model.Subcommand, seg: []const u8, description: ?[]const u8) !*model.Subcommand {
    for (node.subcommands) |*s| for (s.names) |nm| if (std.mem.eql(u8, nm, seg)) return s;
    node.subcommands = try appendOne(a, model.Subcommand, node.subcommands, .{
        .names = try a.dupe([]const u8, &.{seg}),
        .description = description,
    });
    return &node.subcommands[node.subcommands.len - 1];
}

fn appendOne(a: std.mem.Allocator, comptime T: type, xs: []T, x: T) ![]T {
    const out = try a.alloc(T, xs.len + 1);
    @memcpy(out[0..xs.len], xs);
    out[xs.len] = x;
    return out;
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Patches one index entry's off/len placeholder in the assembled output.
fn patchEntry(out: []u8, at: u32, off: u32, len: u32) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u32, b[0..4], off, .little);
    std.mem.writeInt(u32, b[4..8], len, .little);
    @memcpy(out[at .. at + 8], &b);
}
