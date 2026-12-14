#!/usr/bin/env bash
# wiseline-zig release builder — hermetic cross-builds inside podman.
#
# The container proves the build needs nothing from the host except the
# toolchain and the source tree: no PATH leakage, no host state. The
# Zig compiler is a static binary, so a minimal image suffices.
#
# Usage: ./release/build.sh          (from the repo root)
# Output: dist/wis-zig_<ver>_<target>, dist/sha256sums.txt

set -euo pipefail
cd "$(dirname "$0")/.."

# Container runtime: docker if present, else podman. Their CLI surface is
# identical for everything this script uses. The build runs as the
# calling user's uid: rootful docker would otherwise leave root-owned
# artifacts (chmod +x fails); rootless podman maps the uid 1:1 anyway.
RUNTIME="$(command -v docker || command -v podman)"
UID_MAP=(--user "$(id -u):$(id -g)")

ZIG_DIR="${ZIG_DIR:-$HOME/.local/lib/zig-0.17.1}"
VERSION="$(grep -o '0\.1\.0[^\"]*' src/main.zig | head -1)"
IMAGE="wiseline-zig-builder"

# One-time builder image: the toolchain baked in, so release builds need
# nothing mounted but the source tree (SELinux-clean on Fedora).
# `image inspect` — docker has no `image exists` subcommand, podman has
# both.
if ! "$RUNTIME" image inspect "$IMAGE" >/dev/null 2>&1; then
  tar -caf release/zig.tar.zst -I zstd -C "$(dirname "$ZIG_DIR")" "$(basename "$ZIG_DIR")"
  "$RUNTIME" build -t "$IMAGE" release
  rm release/zig.tar.zst
fi

TARGETS=(
  "x86_64-linux   linux-amd64"
  "x86_64-windows windows-amd64"
  "aarch64-macos  macos-arm64"
  "x86_64-macos   macos-amd64"
)

mkdir -p dist
rm -f dist/wiseline-zig_* dist/sha256sums.txt

for entry in "${TARGETS[@]}"; do
  set -- $entry
  zig_target="$1"; artifact="$2"
  ext=""
  [[ "$artifact" == windows-* ]] && ext=".exe"

  echo "==> $zig_target (artifact: $artifact)"
  "$RUNTIME" run --rm \
    -v "$PWD:/src:Z" \
    -w /src \
    -e HOME=/tmp \
    -e ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global \
    "${UID_MAP[@]}" \
    "$IMAGE" \
    zig build-exe -OReleaseFast -lc \
      -femit-bin="dist/wiseline-zig_${VERSION}_${artifact}${ext}" \
      -target "$zig_target" src/main.zig

  chmod +x "dist/wiseline-zig_${VERSION}_${artifact}${ext}"
done

cd dist
sha256sum wiseline-zig_* > sha256sums.txt
echo "==> artifacts:"
ls -la
