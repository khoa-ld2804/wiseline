#!/bin/sh
# crawl-native.sh — re-crawl every CLI whose completions come from the tool
# itself, from the pinned binaries/sources in corpus/tools.json, into
# corpus/native/; then rebuild the corpus with scripts/update-corpus.sh.
#
#   Cobra CLIs (kubectl helm gh docker podman): official release binaries for
#     this OS/CPU, sha256-checked, crawled via `<cli> __complete` + `--help`
#   aws: the aws-cli source tarball (sha256-checked) installed in a
#     throwaway venv; crawl-aws.py loads its command tables offline
#   Every crawl is sandboxed: empty configs, no tokens, unreachable proxy.
#   corpus/native/docker-desktop.json is NOT redone here: Docker Desktop's
#   extra plugins are not downloadable; re-crawl it on a Desktop machine:
#     node tools/spec-extractor/crawl-cobra.mjs corpus/native docker \
#          --as docker-desktop --minus corpus/native/docker.json
#
# Requirements: node >= 20, python >= 3.9, curl. Bump a tool: edit its
# version/urls/sha256 in corpus/tools.json, re-run this.
#
# Usage: sh scripts/crawl-native.sh [cobra|aws|all]   (default all)
# Env:   WORK  scratch dir (default: mktemp -d)

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WHAT="${1:-all}"
WORK="${WORK:-$(mktemp -d)}"
TOOLS="$ROOT/corpus/tools.json"
EXTRACTOR="$ROOT/tools/spec-extractor"

say() { printf 'crawl-native: %s\n' "$*" >&2; }
die() { printf 'crawl-native: error: %s\n' "$*" >&2; exit 1; }

command -v node >/dev/null 2>&1 || die "need node >= 20"

crawl_cobra() {
    say "Cobra CLIs (pinned binaries)"
    node "$EXTRACTOR/crawl-cobra.mjs" "$ROOT/corpus/native" --manifest "$TOOLS"
}

crawl_aws() {
    PY="$(command -v python3 || command -v python || true)"
    [ -n "$PY" ] || die "need python >= 3.9 for the aws crawl"
    url="$(node -e 'console.log(require(process.argv[1]).aws.source.url)' "$TOOLS")"
    sum="$(node -e 'console.log(require(process.argv[1]).aws.source.sha256)' "$TOOLS")"
    say "aws ($url)"
    curl -fsSL "$url" -o "$WORK/aws-cli.tar.gz"
    got="$(node -e 'const c=require("crypto"),f=require("fs");console.log(c.createHash("sha256").update(f.readFileSync(process.argv[1])).digest("hex"))' "$WORK/aws-cli.tar.gz")"
    [ "$got" = "$sum" ] || die "aws-cli source sha256 mismatch (got $got)"
    "$PY" -m venv "$WORK/awsenv"
    if [ -x "$WORK/awsenv/bin/python" ]; then VPY="$WORK/awsenv/bin/python"; else VPY="$WORK/awsenv/Scripts/python.exe"; fi
    "$VPY" -m pip install -q --disable-pip-version-check "$WORK/aws-cli.tar.gz" >&2
    "$VPY" -I "$EXTRACTOR/crawl-aws.py" "$ROOT/corpus/native/aws.json.gz"
}

case "$WHAT" in
    cobra) crawl_cobra ;;
    aws) crawl_aws ;;
    all) crawl_cobra; crawl_aws ;;
    *) die "usage: crawl-native.sh [cobra|aws|all]" ;;
esac
say "done — now run: sh scripts/update-corpus.sh"
