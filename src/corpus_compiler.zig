//! corpus-compiler — one-time tool: reads the ISHBNDL1 zstd bundle and
//! emits the WISC1 compact corpus (per-spec zlib blobs, binary records).
//!
//! KEY: this is the only step that ever pays the 8 MiB zstd-frame cost,
//! and it pays it at BUILD time. The runtime binary never touches zstd
//! or JSON again — it reads WISC and decodes one tiny blob per lookup.
//!
//! Usage: zig build corpus-compiler && ./zig-out/bin/corpus-compiler
//!   reads  corpus/bundle.bin  (the vendored ISHBNDL1 file, from disk)
//!   writes src/spec/corpus/wisc.bin

const std = @import("std");
const model = @import("spec/model.zig");
const wisc = @import("spec/wisc.zig");
const bundle = @import("spec/bundle.zig");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var reg = try bundle.Registry.init(gpa);
    defer reg.deinit();

    // Curated generator fixups: upstream Fig specs define a few dynamic
    // completions as inline JS custom generators, which static extraction
    // drops (the corpus never carried them). Re-attach the known ones as
    // ordinary script generators so BOTH runtimes get them from the corpus.
    try patchCuratedGenerators(gpa, &reg);

    var names = std.ArrayListUnmanaged([]const u8).empty;
    defer names.deinit(gpa);
    var total_raw: usize = 0;

    // Serialize every spec into its raw record first.
    var blobs = std.ArrayListUnmanaged([]const u8).empty;
    defer blobs.deinit(gpa);
    for (reg.names()) |name| {
        const spec = reg.getSpec(gpa, name) orelse continue;
        var buf = std.ArrayListUnmanaged(u8).empty;
        errdefer buf.deinit(gpa);
        try wisc.encodeSub(gpa, &buf, spec.*);
        try blobs.append(gpa, try buf.toOwnedSlice(gpa));
        try names.append(gpa, name);
        total_raw += blobs.items[blobs.items.len - 1].len;
    }

    // Compress each blob with flate (zlib) at level 9.
    var compressed = std.ArrayListUnmanaged([]const u8).empty;
    defer compressed.deinit(gpa);
    for (blobs.items) |raw| {
        const z = try wisc.flateCompress(gpa, raw);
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
    // Alias entries: every non-primary root name (from the OLD index's
    // root metadata — no decoding), pointing at the same blob.
    for (names.items, 0..) |name, i| {
        const meta = reg.rootMeta(name) orelse continue;
        for (meta.names) |alias| {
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

    const io = std.Options.debug_io;
    var cwd_dir = std.Io.Dir.cwd();
    try cwd_dir.writeFile(io, .{
        .sub_path = "src/spec/corpus/wisc.bin",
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
fn patchCuratedGenerators(gpa: std.mem.Allocator, reg: *bundle.Registry) !void {
    // node: Microsoft's current spec restricts script filepaths to js/mjs/cjs
    // via Fig's filepaths({extensions}) generator; the rs snapshot lost it.
    if (reg.getSpec(gpa, "node")) |node| {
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
    if (reg.getSpec(gpa, "aws")) |aws| {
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

/// Patches one index entry's off/len placeholder in the assembled output.
fn patchEntry(out: []u8, at: u32, off: u32, len: u32) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u32, b[0..4], off, .little);
    std.mem.writeInt(u32, b[4..8], len, .little);
    @memcpy(out[at .. at + 8], &b);
}
