#!/bin/sh
# update-corpus.sh — rebuild the WISC corpus directly from withfig/autocomplete.
#
#   1. fetch withfig/autocomplete source (pinned commit; override WITHFIG_REF)
#   2. extract TS specs -> JSON with tools/spec-extractor (ts-morph, build-time only)
#   3. pack bundle.bin (ISHBNDL1) and write corpus/bundle.bin
#   4. rebuild src/spec/corpus/wisc.bin with the Zig corpus-compiler
#   5. sync the same wisc.bin into ../wiseline/internal/spec/corpus/ if present
#
# Requirements: git, node >= 20 + npm (first run installs extractor deps),
# Zig 0.17.1 (`ZIG` or `zig` on PATH). Runtime binaries still need no Node.
#
# Env:
#   WITHFIG_REF   commit/tag/branch (default: pinned commit below)
#   WITHFIG_REPO  git URL (default: https://github.com/withfig/autocomplete.git)
#   WITHFIG_DIR   use an existing checkout (its src/ dir) instead of cloning
#   WORK          scratch dir (default: mktemp -d)
#   ZIG           zig binary (default: zig)

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WITHFIG_REPO="${WITHFIG_REPO:-https://github.com/withfig/autocomplete.git}"
WITHFIG_REF="${WITHFIG_REF:-aef52acff84c45edde61ae610cc2c964802b9a38}" # v2.692.3 (2025-05-05)
ZIG="${ZIG:-zig}"
EXTRACTOR="$ROOT/tools/spec-extractor"

say() { printf 'update-corpus: %s\n' "$*" >&2; }
die() { printf 'update-corpus: error: %s\n' "$*" >&2; exit 1; }

command -v git >/dev/null 2>&1 || die "need git"
command -v node >/dev/null 2>&1 || die "need node >= 20 for the build-time extractor"
command -v npm >/dev/null 2>&1 || die "need npm for the build-time extractor"

WORK="${WORK:-$(mktemp -d)}"
if [ -z "${WITHFIG_DIR:-}" ]; then
    mkdir -p "$WORK/withfig"
    say "fetching $WITHFIG_REPO @ $WITHFIG_REF"
    git -C "$WORK/withfig" init -q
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
    (cd "$EXTRACTOR" && npm install --no-audit --no-fund)
fi

OUT="$WORK/specs"
rm -rf "$OUT"
mkdir -p "$OUT"
say "extracting specs from $WITHFIG_DIR/src"
(cd "$EXTRACTOR" && SRC="$WITHFIG_DIR/src" OUT="$OUT" npm run extract --silent) >&2
node "$EXTRACTOR/combine.mjs" "$OUT" "$WORK/bundle.json"
say "packing ISHBNDL1 bundle"
(cd "$EXTRACTOR" && npm run bundle --silent -- "$WORK/bundle.json" "$WORK/bundle.bin") >&2

cp "$WORK/bundle.bin" "$ROOT/corpus/bundle.bin"
say "wrote $ROOT/corpus/bundle.bin"

say "rebuilding WISC corpus"
(cd "$ROOT" && "$ZIG" build corpus-compiler && ./zig-out/bin/corpus-compiler) >&2
say "wrote $ROOT/src/spec/corpus/wisc.bin"

GO_WISC="$ROOT/../wiseline/internal/spec/corpus/wisc.bin"
if [ -f "$GO_WISC" ]; then
    cp "$ROOT/src/spec/corpus/wisc.bin" "$GO_WISC"
    say "synced $GO_WISC"
fi
say "done"
