//! Lazy spec registry — port of internal/spec/bundle.go.
//!
//! ISHBNDL1 format: 8-byte magic, u32 LE compressed-index-len, u32 LE
//! raw-index-len, the zstd index frame, then one zstd frame per group of
//! specs. The index maps every primary name (and, through `names[]`,
//! every alias) to a byte range inside a frame; a lookup decompresses only
//! its frame.

const std = @import("std");
const model = @import("model.zig");

const magic = "ISHBNDL1";

const bundle: []const u8 = @embedFile("corpus/bundle.bin");

pub const FrameRef = struct {
    off: u32,
    comp: u32,
    raw_len: u32,
};

pub const IndexedSpec = struct {
    frame: u32,
    offset: u32,
    length: u32,
    names: []const []const u8 = &.{},
    icon: ?[]const u8 = null,
    priority: ?u8 = null,
};

pub const RootMeta = struct {
    names: []const []const u8,
    icon: ?[]const u8,
    priority: ?u8,
};

pub const Registry = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator, // index structures (names, aliases, maps)
    parsed_arena: std.heap.ArenaAllocator, // cached parsed specs
    bundle_: []const u8,
    frame_end: usize,
    frames: []FrameRef = &.{},
    indexed: std.StringHashMapUnmanaged(IndexedSpec) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    parsed: std.StringHashMapUnmanaged(*model.Subcommand) = .empty,
    sorted_names: []const []const u8 = &.{}, // sorted primary names
    scratch: []u8 = &.{}, // 8 MiB + 128 KiB zstd window buffer, reused

    /// Loads the embedded bundle index (nothing decompressed but the index
    /// frame itself).
    pub fn init(gpa: std.mem.Allocator) !Registry {
        var r = Registry{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .parsed_arena = std.heap.ArenaAllocator.init(gpa),
            .bundle_ = bundle,
            .frame_end = 0,
        };
        errdefer {
            r.parsed_arena.deinit();
            r.arena.deinit();
        }
        try r.loadIndex();
        return r;
    }

    pub fn deinit(r: *Registry) void {
        r.parsed_arena.deinit();
        r.arena.deinit();
        r.gpa.free(r.scratch);
        r.* = undefined;
    }

    fn loadIndex(r: *Registry) !void {
        const a = r.arena.allocator();
        if (r.bundle_.len < magic.len + 8 or !std.mem.eql(u8, r.bundle_[0..magic.len], magic))
            return error.BadBundle;
        const head = r.bundle_[magic.len..];
        const index_comp = std.mem.readInt(u32, head[0..4], .little);
        const index_raw = std.mem.readInt(u32, head[4..8], .little);
        const index_bytes = head[8 .. 8 + index_comp];
        r.frame_end = magic.len + 8 + index_comp;

        const raw = try r.decompress(index_bytes, index_raw);
        if (raw.len != index_raw) return error.CorruptIndex;
        defer r.gpa.free(raw);

        // alloc_always: Value strings must not borrow `raw` (freed below).
        const idx = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always });
        if (idx != .object) return error.CorruptIndex;
        if (idx.object.get("version")) |vv| {
            if (vv != .integer or vv.integer != 1) return error.BadVersion;
        } else return error.CorruptIndex;

        // frames: array of [off, comp, raw_len]
        var frames: std.ArrayListUnmanaged(FrameRef) = .empty;
        if (idx.object.get("frames")) |fv| {
            if (fv != .array) return error.CorruptIndex;
            for (fv.array.items) |e| {
                if (e != .array or e.array.items.len != 3) return error.BadFrameEntry;
                frames.append(a, .{
                    .off = try jsonU32(e.array.items[0]),
                    .comp = try jsonU32(e.array.items[1]),
                    .raw_len = try jsonU32(e.array.items[2]),
                }) catch return error.OutOfMemory;
            }
        }
        r.frames = frames.items;

        // specs: map name -> [frame, offset, length, names[], icon?, priority?]
        var name_list: std.ArrayListUnmanaged([]const u8) = .empty;
        if (idx.object.get("specs")) |sv| {
            if (sv != .object) return error.CorruptIndex;
            const obj = sv.object;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                const val = entry.value_ptr.*;
                if (val != .array or val.array.items.len < 4) continue;
                var is = IndexedSpec{
                    .frame = try jsonU32(val.array.items[0]),
                    .offset = try jsonU32(val.array.items[1]),
                    .length = try jsonU32(val.array.items[2]),
                };
                if (val.array.items[3] == .array) {
                    var name_buf: std.ArrayListUnmanaged([]const u8) = .empty;
                    for (val.array.items[3].array.items) |nv| {
                        if (nv == .string) try name_buf.append(a, nv.string);
                    }
                    is.names = name_buf.items;
                }
                if (val.array.items.len > 4 and val.array.items[4] == .string)
                    is.icon = val.array.items[4].string;
                if (val.array.items.len > 5 and val.array.items[5] == .integer)
                    is.priority = @intCast(@max(val.array.items[5].integer, 0));
                try r.indexed.put(a, name, is);
                try name_list.append(a, name);
                for (is.names) |alias| {
                    if (!std.mem.eql(u8, alias, name))
                        try r.aliases.put(a, alias, name);
                }
            }
        }
        std.mem.sort([]const u8, name_list.items, {}, strLessThan);
        r.sorted_names = name_list.items;
    }

    fn jsonU32(v: std.json.Value) !u32 {
        if (v != .integer) return error.CorruptIndex;
        if (v.integer < 0 or v.integer > std.math.maxInt(u32)) return error.CorruptIndex;
        return @intCast(v.integer);
    }

    fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Decompress one zstd frame with the shared window buffer.
    fn decompress(r: *Registry, frame: []const u8, expected_raw: usize) ![]u8 {
        if (r.scratch.len == 0)
            r.scratch = try r.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        var input = std.Io.Reader.fixed(frame);
        var dec = std.compress.zstd.Decompress.init(&input, r.scratch, .{});
        const raw = try dec.reader.allocRemaining(r.gpa, .limited(expected_raw + 1));
        return raw;
    }

    fn primaryNameOf(r: *Registry, name: []const u8) ?[]const u8 {
        if (r.indexed.contains(name)) return name;
        if (r.aliases.get(name)) |primary| return primary;
        return null;
    }

    /// Every primary spec name, sorted.
    pub fn names(r: *Registry) []const []const u8 {
        return r.sorted_names;
    }

    /// Root-level facts of a spec, available without parsing it.
    pub fn rootMeta(r: *Registry, name: []const u8) ?RootMeta {
        const primary = r.primaryNameOf(name) orelse return null;
        const is = r.indexed.get(primary).?;
        return .{ .names = is.names, .icon = is.icon, .priority = is.priority };
    }

    /// Reports whether a spec name (or alias) is registered.
    pub fn has(r: *Registry, name: []const u8) bool {
        return r.primaryNameOf(name) != null;
    }

    /// Returns a parsed spec by name, lazily decompressing the frame that
    /// holds it and caching the result. The spec lives until `deinit`.
    pub fn getSpec(r: *Registry, allocator: std.mem.Allocator, name: []const u8) ?*model.Subcommand {
        _ = allocator; // specs cache into the registry's parsed arena
        if (r.parsed.get(name)) |s| return s;
        const primary = r.primaryNameOf(name) orelse return null;
        const s = r.decode(r.indexed.get(primary).?) orelse return null;
        r.parsed.put(r.parsed_arena.allocator(), primary, s) catch return null;
        return s;
    }

    /// Resolves a load_spec: SpecPath reference (e.g. aws/ec2).
    pub fn loadSpecByPath(r: *Registry, allocator: std.mem.Allocator, name: []const u8) ?*model.Subcommand {
        return r.getSpec(allocator, name);
    }

    fn decode(r: *Registry, is: IndexedSpec) ?*model.Subcommand {
        if (is.frame >= r.frames.len) return null;
        const f = r.frames[is.frame];
        const start = r.frame_end + f.off;
        const end = start + f.comp;
        if (end > r.bundle_.len) return null;
        const raw = r.decompress(r.bundle_[start..end], f.raw_len) catch return null;
        defer r.gpa.free(raw);
        if (is.offset > raw.len or is.offset + is.length > raw.len) return null;
        const a = r.parsed_arena.allocator();
        const heap = a.create(model.Subcommand) catch return null;
        // KEY: `allocate = .alloc_always` — the default `.alloc_if_needed`
        // borrows string slices from the decompress buffer, which is freed.
        heap.* = std.json.parseFromSliceLeaky(model.Subcommand, a, raw[is.offset .. is.offset + is.length], .{ .allocate = .alloc_always }) catch return null;
        return heap;
    }
};

test "bundle index and git/docker lookups" {
    const t = std.testing;
    var reg = try Registry.init(t.allocator);
    defer reg.deinit();

    try t.expect(reg.names().len > 10);
    try t.expect(reg.has("git"));
    try t.expect(reg.has("docker"));

    const git = reg.getSpec(t.allocator, "git") orelse return error.TestUnexpectedResult;
    try t.expect(git.subcommands.len >= 30);

    const docker = reg.getSpec(t.allocator, "docker") orelse return error.TestUnexpectedResult;
    try t.expect(docker.subcommands.len >= 10);

    const meta = reg.rootMeta("git").?;
    try t.expect(meta.names.len >= 1);
    try t.expect(!reg.has("definitely-not-a-spec"));
}
