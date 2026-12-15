//! WISC registry — the runtime corpus loader over the compiled format.
//!
//! KEY (the whole point): serving one spec costs ONE small flate blob
//! (~50 KB zlib stream, 64 KiB scratch window) plus the spec's bytes.
//! No 8 MiB zstd frame, no JSON parser, no cross-spec cost. The corpus
//! is embedded (data section, demand-paged by the OS — only the pages
//! you touch load into RAM).

const std = @import("std");
const model = @import("model.zig");
const wisc = @import("wisc.zig");

// The shared corpus (internal/spec/corpus/wisc.bin), via build.zig's assets module.
pub const corpus_bytes = @import("assets").wisc;

pub const RootMeta = struct {
    names: []const []const u8,
    icon: ?[]const u8,
    priority: ?u8,
};

const EntryMap = std.StringHashMapUnmanaged(wisc.Entry);

pub const Registry = struct {
    gpa: std.mem.Allocator,
    /// name -> entry; primary and alias names both map to the same blob.
    entries: EntryMap,
    /// primary names only, sorted — first-word completion iterates these.
    sorted_primaries: []const []const u8,
    /// alias -> primary name.
    alias_of: std.StringHashMapUnmanaged([]const u8),
    /// all names sharing one blob, keyed by primary — rootMeta without decode.
    root_names: std.StringHashMapUnmanaged([]const []const u8),
    /// flate scratch (64 KiB) reused across lookups.
    scratch: []u8,
    /// parsed specs cached here; blobs decode into this arena.
    parsed_arena: std.heap.ArenaAllocator,
    parsed: std.StringHashMapUnmanaged(*model.Subcommand),
    /// KEY: guards getSpec's lazy decode. Completion workers overlap (the
    /// next keystroke's worker starts before the previous one is joined)
    /// and the engine builder warms specs on its own thread; unguarded, two
    /// decodes at once share `scratch`, the arena and `parsed`. Yield-spin
    /// like session.zig's Spin — 0.17 has no blocking std.Thread.Mutex.
    lock: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator) !Registry {
        var r = Registry{
            .gpa = gpa,
            .entries = .empty,
            .sorted_primaries = &.{},
            .alias_of = .empty,
            .root_names = .empty,
            .scratch = &.{},
            .parsed_arena = std.heap.ArenaAllocator.init(gpa),
            .parsed = .empty,
        };
        const parsed = try wisc.Index.parse(corpus_bytes);
        var rest = parsed.entries;
        var primaries = std.ArrayListUnmanaged([]const u8).empty;
        defer primaries.deinit(gpa);
        for (0..parsed.count) |_| {
            const nx = try wisc.Index.next(rest);
            rest = nx.rest;
            const e = nx.e;
            // KEY: primaries win. A nested spec (gcloud/docker) may claim an
            // alias that IS a primary elsewhere ("docker"); letting the
            // alias overwrite the primary silently swaps the spec.
            if (r.entries.get(e.name)) |existing| {
                if (existing.is_primary != 0) continue; // primary stays
                if (e.is_primary == 0) continue; // first alias stays
            }
            try r.entries.put(gpa, e.name, e);
            if (e.is_primary != 0) {
                try primaries.append(gpa, e.name);
            }
        }
        std.mem.sort([]const u8, primaries.items, {}, strLessThan);
        r.sorted_primaries = try gpa.dupe([]const u8, primaries.items);

        // Second pass: group all names by blob so rootMeta can list
        // aliases without decoding anything. O(n): one blob-keyed map
        // (the first-cut version scanned the whole entries map per
        // entry — 4.8M hash-map steps, 7.6ms of startup).
        var groups: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged([]const u8)) = .empty;
        defer {
            var git = groups.iterator();
            while (git.next()) |kv| kv.value_ptr.deinit(gpa);
            groups.deinit(gpa);
        }
        var primary_by_blob: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
        defer primary_by_blob.deinit(gpa);
        var it = r.entries.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr.*;
            const key = (@as(u64, e.blob_off) << 32) | e.blob_len;
            const gop = try groups.getOrPut(gpa, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, e.name);
            if (e.is_primary != 0) {
                // First primary in the blob wins (a blob has exactly one).
                if (!primary_by_blob.contains(key))
                    try primary_by_blob.put(gpa, key, e.name);
            }
        }
        var pit = groups.iterator();
        while (pit.next()) |kv| {
            const primary = primary_by_blob.get(kv.key_ptr.*) orelse continue;
            try r.root_names.put(gpa, primary, try gpa.dupe([]const u8, kv.value_ptr.items));
            for (kv.value_ptr.items) |name| {
                if (!std.mem.eql(u8, name, primary))
                    try r.alias_of.put(gpa, name, primary);
            }
        }
        return r;
    }

    pub fn deinit(r: *Registry) void {
        r.gpa.free(r.sorted_primaries);
        var rn = r.root_names.iterator();
        while (rn.next()) |kv| r.gpa.free(kv.value_ptr.*);
        r.root_names.deinit(r.gpa);
        r.alias_of.deinit(r.gpa);
        r.entries.deinit(r.gpa);
        r.parsed.deinit(r.gpa);
        r.parsed_arena.deinit();
        if (r.scratch.len > 0) r.gpa.free(r.scratch);
    }

    fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// KEY: returns the registry-owned (corpus) key, never `name` itself.
    /// getSpec caches parsed specs under this key, and in a live session
    /// `name` is a token in the completion worker's arena, freed once the
    /// request is answered. A cached key pointing there dangles: the next
    /// insert rehashes freed bytes, which froze `aws --profile ` /
    /// `git checkout ` at 100% CPU (release) or panicked in HashMap.grow
    /// (safe builds). One-shot `wis complete` never noticed.
    fn primaryOf(r: *Registry, name: []const u8) ?[]const u8 {
        if (r.entries.getEntry(name)) |kv| {
            if (kv.value_ptr.is_primary != 0) return kv.key_ptr.*;
            return r.alias_of.get(name);
        }
        return null;
    }

    /// Every primary spec name, sorted.
    pub fn names(r: *Registry) []const []const u8 {
        return r.sorted_primaries;
    }

    /// Root-level facts of a spec, available without decompressing anything.
    pub fn rootMeta(r: *Registry, name: []const u8) ?RootMeta {
        const primary = r.primaryOf(name) orelse return null;
        return .{
            .names = r.root_names.get(primary) orelse return null,
            .icon = null, // corpus v1: icons live in the blob; index carries names only
            .priority = null,
        };
    }

    pub fn has(r: *Registry, name: []const u8) bool {
        return r.primaryOf(name) != null;
    }

    /// Returns a parsed spec by name, decompressing exactly one small flate
    /// blob on first lookup and caching the result.
    pub fn getSpec(r: *Registry, allocator: std.mem.Allocator, name: []const u8) ?*model.Subcommand {
        _ = allocator; // cached specs live in the registry's arena
        while (r.lock.swap(true, .acquire)) std.Thread.yield() catch {};
        defer r.lock.store(false, .release);
        const primary = r.primaryOf(name) orelse return null;
        if (r.parsed.get(primary)) |s| return s;
        const e = r.entries.get(primary).?;

        const blob = corpus_bytes[e.blob_off .. e.blob_off + e.blob_len];
        if (r.scratch.len == 0)
            r.scratch = r.gpa.alloc(u8, std.compress.flate.max_window_len) catch return null;
        var input = std.Io.Reader.fixed(blob);
        var dec = std.compress.flate.Decompress.init(&input, .zlib, r.scratch);
        const a = r.parsed_arena.allocator();
        const raw = dec.reader.allocRemaining(a, .limited(64 * 1024 * 1024)) catch return null;

        const heap = a.create(model.Subcommand) catch return null;
        heap.* = wisc.decodeSpec(a, raw) catch return null;
        r.parsed.put(r.gpa, primary, heap) catch return null;
        return heap;
    }

    pub fn loadSpecByPath(r: *Registry, allocator: std.mem.Allocator, name: []const u8) ?*model.Subcommand {
        return r.getSpec(allocator, name);
    }
};

test "wisc registry: git loads, aliases resolve, docker works" {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    var r = try Registry.init(gpa);
    defer r.deinit();
    const git = r.getSpec(gpa, "git") orelse return error.TestUnexpectedResult;
    try std.testing.expect(git.subcommands.len >= 30);
    try std.testing.expect(r.has("docker"));
    const docker = r.getSpec(gpa, "docker") orelse return error.TestUnexpectedResult;
    try std.testing.expect(docker.subcommands.len > 5);
    // rootMeta without any decompression
    const meta = r.rootMeta("git") orelse return error.TestUnexpectedResult;
    try std.testing.expect(meta.names.len >= 1);
}
