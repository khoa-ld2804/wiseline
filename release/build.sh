#!/usr/bin/env bash
# wiseline release builder — hermetic cross-builds of both implementations
# inside a container: the proof that nothing leaks from the host but the
# source tree.
#   go:  golang image, vendored deps (no network), CGO off → static binaries
#   zig: one-time builder image with the Zig toolchain baked in
#
# Usage: ./release/build.sh [all|go|zig]      (default all)
#   ZIG_DIR=~/.local/lib/zig-0.17.1 (Linux toolchain for the builder image)
# Output: dist/wiseline-{go,zig}_<ver>_<target>[.exe], dist/sha256sums.txt
#         (one checksum file for both: the installers pick by --impl)

set -euo pipefail
cd "$(dirname "$0")/.."
WHAT="${1:-all}"

# Container runtime: docker if present, else podman. Their CLI surface is
# identical for everything this script uses. The build must run as the
# calling user: rootful docker would otherwise leave root-owned artifacts
# (chmod +x fails). A rootless daemon (podman, or docker pointed at a
# podman socket) already maps the caller as container root — --user there
# lands on an unwritable subuid, so ask the daemon, don't guess.
RUNTIME="$(command -v docker || command -v podman)"
UID_MAP=()
case "$(basename "$RUNTIME")" in
  docker)
    if ! "$RUNTIME" info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
      UID_MAP=(--user "$(id -u):$(id -g)")
    fi ;;
  podman) UID_MAP=(--userns=keep-id) ;;
esac

# One release, one version: both binaries must say the same thing.
VERSION="$(grep -o '0\.1\.0[^"]*' cmd/wis/main.go | head -1)"
ZIG_VERSION="$(grep -o '0\.1\.0[^"]*' zig/src/main.zig | head -1)"
if [[ "$VERSION" != "$ZIG_VERSION" ]]; then
  echo "version mismatch: cmd/wis/main.go=$VERSION zig/src/main.zig=$ZIG_VERSION" >&2
  exit 1
fi

#        GOOS    GOARCH  zig target       artifact
TARGETS=(
  "linux   amd64   x86_64-linux     linux-amd64"
  "windows amd64   x86_64-windows   windows-amd64"
  "darwin  amd64   x86_64-macos     macos-amd64"
  "darwin  arm64   aarch64-macos    macos-arm64"
)

mkdir -p dist
rm -f dist/sha256sums.txt

build_go() {
  rm -f dist/wiseline-go_*
  for entry in "${TARGETS[@]}"; do
    set -- $entry
    local goos="$1" goarch="$2" artifact="$4" ext=""
    [[ "$goos" == "windows" ]] && ext=".exe"
    echo "==> go $goos/$goarch (artifact: $artifact)"
    "$RUNTIME" run --rm -v "$PWD:/src:Z" -w /src \
      -e GOOS="$goos" -e GOARCH="$goarch" -e CGO_ENABLED=0 \
      -e HOME=/tmp -e GOCACHE=/tmp/gocache \
      "${UID_MAP[@]}" docker.io/library/golang:1.27-alpine \
      go build -trimpath -ldflags "-s -w" -mod=vendor \
        -o "dist/wiseline-go_${VERSION}_${artifact}${ext}" ./cmd/wis
    chmod +x "dist/wiseline-go_${VERSION}_${artifact}${ext}"
  done
}

build_zig() {
  local image="wiseline-zig-builder"
  local zig_dir="${ZIG_DIR:-$HOME/.local/lib/zig-0.17.1}"
  # One-time builder image: the toolchain baked in, so release builds need
  # nothing mounted but the source tree (SELinux-clean on Fedora).
  # `image inspect` — docker has no `image exists` subcommand.
  if ! "$RUNTIME" image inspect "$image" >/dev/null 2>&1; then
    tar -caf release/zig.tar.zst -I zstd -C "$(dirname "$zig_dir")" "$(basename "$zig_dir")"
    "$RUNTIME" build -t "$image" -f release/Dockerfile.zig release
    rm release/zig.tar.zst
  fi
  rm -f dist/wiseline-zig_*
  for entry in "${TARGETS[@]}"; do
    set -- $entry
    local zig_target="$3" artifact="$4" ext=""
    [[ "$artifact" == windows-* ]] && ext=".exe"
    echo "==> zig $zig_target (artifact: $artifact)"
    # `zig build`, not build-exe: build.zig generates the module that embeds
    # the shared corpus and shell scripts from the Go tree.
    "$RUNTIME" run --rm -v "$PWD:/src:Z" -w /src/zig \
      -e HOME=/tmp -e ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global \
      "${UID_MAP[@]}" "$image" \
      sh -c "zig build -Dtarget=$zig_target -Drelease=true --cache-dir /tmp/zig-local --prefix /tmp/out \
             && cp /tmp/out/bin/wis$ext /src/dist/wiseline-zig_${VERSION}_${artifact}${ext}"
    chmod +x "dist/wiseline-zig_${VERSION}_${artifact}${ext}"
  done
}

case "$WHAT" in
  all) build_go; build_zig ;;
  go) build_go ;;
  zig) build_zig ;;
  *) echo "usage: release/build.sh [all|go|zig]" >&2; exit 2 ;;
esac

cd dist
sha256sum wiseline-go_* wiseline-zig_* 2>/dev/null > sha256sums.txt || true
echo "==> artifacts:"
ls -la
