#!/bin/sh
# update-corpus.sh — rebuild the WISC corpus (src/spec/corpus/wisc.bin).
#
#   FROM=shipped (default): base = the current wisc.bin, decoded losslessly.
#   FROM=withfig: base = withfig/autocomplete source, extracted fresh:
#     1. fetch withfig/autocomplete (pinned commit; override WITHFIG_REF)
#     2. extract TS specs -> JSON with tools/spec-extractor (ts-morph)
#     3. combine them into one bundle.json (registry key -> spec)
#     KEY: not at parity yet — the extractor drops generators whose
#     postProcess is a JS closure (git branch lists, brew services, cf apps,
#     rustup toolchains: 17 specs), which the shipped corpus has. Diff the
#     result before committing it.
#   Then either way: compile with the Zig corpus-compiler, merging every
#   crawled Cobra CLI in corpus/native/*.json (re-crawl: node
#   tools/spec-extractor/crawl-cobra.mjs corpus/native kubectl helm ...),
#   and sync the same wisc.bin into ../wiseline/internal/spec/corpus/.
#
# Requirements: Zig 0.17.1 (`ZIG` or `zig` on PATH); FROM=withfig also needs
# git and node >= 20 + npm. Runtime binaries need neither.
#
# Env:
#   FROM          shipped | withfig (default: shipped)
#   WITHFIG_REF   commit/tag/branch (default: pinned commit below)
#   WITHFIG_REPO  git URL (default: https://github.com/withfig/autocomplete.git)
#   WITHFIG_DIR   use an existing checkout (its src/ dir) instead of cloning
#   WORK          scratch dir (default: mktemp -d)
#   ZIG           zig binary (default: zig)

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FROM="${FROM:-shipped}"
WITHFIG_REPO="${WITHFIG_REPO:-https://github.com/withfig/autocomplete.git}"
WITHFIG_REF="${WITHFIG_REF:-aef52acff84c45edde61ae610cc2c964802b9a38}" # v2.692.3 (2025-05-05)
ZIG="${ZIG:-zig}"
EXTRACTOR="$ROOT/tools/spec-extractor"
WISC="$ROOT/src/spec/corpus/wisc.bin"

say() { printf 'update-corpus: %s\n' "$*" >&2; }
die() { printf 'update-corpus: error: %s\n' "$*" >&2; exit 1; }

case "$FROM" in
shipped)
    BASE="$WISC"
    ;;
withfig)
    command -v git >/dev/null 2>&1 || die "need git"
    command -v node >/dev/null 2>&1 || die "need node >= 20 for the build-time extractor"
    command -v npm >/dev/null 2>&1 || die "need npm for the build-time extractor"

    WORK="${WORK:-$(mktemp -d)}"
    if [ -z "${WITHFIG_DIR:-}" ]; then
        mkdir -p "$WORK/withfig"
        say "fetching $WITHFIG_REPO @ $WITHFIG_REF"
        git -C "$WORK/withfig" init -q
        # LF checkout everywhere: Git for Windows defaults to CRLF, and the
        # extractor then drops multi-line generator scripts (open, brew, ...).
        git -C "$WORK/withfig" config core.autocrlf false
        git -C "$WORK/withfig" remote add origin "$WITHFIG_REPO"
        git -C "$WORK/withfig" sparse-checkout init --cone
        git -C "$WORK/withfig" sparse-checkout set src
        git -C "$WORK/withfig" fetch -q --depth 1 origin "$WITHFIG_REF"
        git -C "$WORK/withfig" checkout -q FETCH_HEAD
        WITHFIG_DIR="$WORK/withfig"
    fi
    [ -d "$WITHFIG_DIR/src" ] || die "no src/ in $WITHFIG_DIR"

    if [ ! -d "$EXTRACTOR/node_modules" ]; then
        say "installing extractor deps (tools/spec-extractor)"
        (cd "$EXTRACTOR" && npm ci --no-audit --no-fund)
    fi

    OUT="$WORK/specs"
    rm -rf "$OUT"
    mkdir -p "$OUT"
    say "extracting specs from $WITHFIG_DIR/src"
    (cd "$EXTRACTOR" && SRC="$WITHFIG_DIR/src" OUT="$OUT" npm run extract --silent) >&2
    node "$EXTRACTOR/combine.mjs" "$OUT" "$WORK/bundle.json"
    BASE="$WORK/bundle.json"
    ;;
*)
    die "FROM must be shipped or withfig, got '$FROM'"
    ;;
esac

say "compiling WISC corpus from $FROM base + corpus/native/*.json"
(cd "$ROOT" && "$ZIG" build corpus-compiler && ./zig-out/bin/corpus-compiler "$BASE" corpus/native/*.json) >&2
say "wrote $WISC"

GO_WISC="$ROOT/../wiseline/internal/spec/corpus/wisc.bin"
if [ -f "$GO_WISC" ]; then
    cp "$WISC" "$GO_WISC"
    say "synced $GO_WISC"
fi
say "done"
