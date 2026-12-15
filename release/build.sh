#!/usr/bin/env bash
# wiseline release builder — hermetic cross-builds inside a container.
#
# Deps are vendored (vendor/), so the build needs no network: the
# container proves nothing leaks from the host but the source tree.
# CGO off → static binaries, pure-Go cross-compile for every target.
#
# Usage: ./release/build.sh          (from the repo root)
# Output: dist/wis_<ver>_<target>, dist/sha256sums.txt

set -euo pipefail
cd "$(dirname "$0")/.."

# Container runtime: docker if present, else podman. Their CLI surface is
# identical for everything this script uses. The build runs as the
# calling user's uid: rootful docker would otherwise leave root-owned
# artifacts (chmod +x fails); rootless podman maps the uid 1:1 anyway.
RUNTIME="$(command -v docker || command -v podman)"
# Map the build to the calling uid: rootful docker would otherwise leave
# root-owned artifacts (chmod +x fails). A rootless daemon (podman, or
# docker pointed at a podman socket) already maps the caller as container
# root — --user there lands on an unwritable subuid, so pass nothing.
UID_MAP=()
case "$(basename "$RUNTIME")" in
  docker)
    if ! "$RUNTIME" info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
      UID_MAP=(--user "$(id -u):$(id -g)")
    fi ;;
  podman) UID_MAP=(--userns=keep-id) ;;
esac
VERSION="$(grep -o '0\.1\.0[^"]*' cmd/wis/main.go | head -1)"
IMAGE="docker.io/library/golang:1.27-alpine"

TARGETS=(
  "linux  amd64  linux-amd64"
  "windows amd64 windows-amd64"
  "darwin amd64  macos-amd64"
  "darwin arm64  macos-arm64"
)

mkdir -p dist
rm -f dist/wiseline-go_* dist/sha256sums.txt

for entry in "${TARGETS[@]}"; do
  set -- $entry
  goos="$1"; goarch="$2"; artifact="$3"
  ext=""
  [[ "$goos" == "windows" ]] && ext=".exe"

  echo "==> $goos/$goarch (artifact: $artifact)"
  "$RUNTIME" run --rm \
    -v "$PWD:/src:Z" \
    -w /src \
    -e GOOS="$goos" \
    -e GOARCH="$goarch" \
    -e CGO_ENABLED=0 \
    -e HOME=/tmp \
    -e GOCACHE=/tmp/gocache \
    "${UID_MAP[@]}" \
    "$IMAGE" \
    go build -trimpath -ldflags "-s -w" -mod=vendor \
      -o "dist/wiseline-go_${VERSION}_${artifact}${ext}" ./cmd/wis

  chmod +x "dist/wiseline-go_${VERSION}_${artifact}${ext}"
done

cd dist
sha256sum wiseline-go_* > sha256sums.txt
echo "==> artifacts:"
ls -la
