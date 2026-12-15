const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        // ReleaseFast for -Drelease=true: the Go reference ships without
        // runtime checks either — that is the fair bench comparison.
        // (ReleaseSafe costs ~1 MB RSS and ~3 ms on the cold path.)
        .preferred_optimize_mode = .ReleaseFast,
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "wis",
        .root_module = mod,
    });
    b.installArtifact(exe);

    // corpus-compiler: rebuilds src/spec/corpus/wisc.bin from a base corpus
    // (the shipped wisc.bin or the extractor's bundle.json) plus the crawled
    // corpus/native/*.json (scripts/update-corpus.sh). Build-time only — the
    // runtime binary never parses JSON.
    const cc_mod = b.createModule(.{
        .root_source_file = b.path("src/corpus_compiler.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    });
    const cc = b.addExecutable(.{
        .name = "corpus-compiler",
        .root_module = cc_mod,
    });
    const cc_step = b.step("corpus-compiler", "Build the wisc corpus compiler");
    cc_step.dependOn(&b.addInstallArtifact(cc, .{}).step);

    const tests = b.addTest(.{
        .root_module = mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
