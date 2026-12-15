#!/bin/sh
# wiseline-zig installer — download, verify and install.
#
#   curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts/install.sh | sh
#
# Works on Linux, macOS, and Git Bash / MSYS2 / Cygwin (windows-amd64.exe).
#
# What it does:
#   1. picks the release asset for your OS/CPU (linux-amd64, macos-amd64/arm64,
#      windows-amd64.exe)
#   2. downloads it + sha256sums.txt from the latest GitHub release
#      (or WIS_VERSION=x.y.z / --version x.y.z) and verifies the checksum
#   3. installs the binary as <bin-dir>/wis (windows: wis.exe); default
#      ~/.local/bin (windows: %LOCALAPPDATA%\Programs\wis)
#   4. adds <bin-dir> to PATH in existing bash/zsh/fish rc files when missing
#
# Flags: --version X  --bin-dir DIR  -h
# Env:   WIS_VERSION  WIS_BIN_DIR

set -eu

REPO="khoa-ld2804/wiseline-zig"
VERSION="${WIS_VERSION:-}"
BIN_DIR="${WIS_BIN_DIR:-}"

say()  { printf 'wiseline-zig: %s\n' "$*"; }
warn() { printf 'wiseline-zig: warning: %s\n' "$*" >&2; }
die()  { printf 'wiseline-zig: error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift 2 ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --bin-dir) BIN_DIR="${2:-}"; shift 2 ;;
        --bin-dir=*) BIN_DIR="${1#*=}"; shift ;;
        -h|--help) sed -n '2,18p' "$0" 2>/dev/null || true; exit 0 ;;
        *) die "unknown flag: $1 (try --help)" ;;
    esac
done

# ---- platform ----------------------------------------------------------
case "$(uname -s)" in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    MINGW*|MSYS*|CYGWIN*) OS=windows ;;
    *) die "unsupported OS: $(uname -s) — on Windows use scripts/install.ps1" ;;
esac
case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    arm64|aarch64) ARCH=arm64 ;;
    *) die "unsupported CPU: $(uname -m)" ;;
esac
if [ "$OS-$ARCH" != "linux-amd64" ] && [ "$OS-$ARCH" != "macos-amd64" ] && [ "$OS-$ARCH" != "macos-arm64" ] && [ "$OS-$ARCH" != "windows-amd64" ]; then
    die "no prebuilt binary for $OS-$ARCH (available: linux-amd64, macos-amd64, macos-arm64, windows-amd64)"
fi

EXT=""
TARGET_NAME="wis"
if [ "$OS" = "windows" ]; then
    EXT=".exe"
    TARGET_NAME="wis.exe"
    if [ -z "$BIN_DIR" ]; then
        wbase="${LOCALAPPDATA:-$HOME/AppData/Local}"
        if command -v cygpath >/dev/null 2>&1; then
            wbase="$(cygpath -u "$wbase" 2>/dev/null || printf '%s' "$wbase")"
        fi
        BIN_DIR="$wbase/Programs/wis"
    else
        case "$BIN_DIR" in
            [A-Za-z]:[\\/]*)
                if command -v cygpath >/dev/null 2>&1; then
                    BIN_DIR="$(cygpath -u "$BIN_DIR" 2>/dev/null || printf '%s' "$BIN_DIR")"
                fi ;;
        esac
    fi
fi
[ -n "$BIN_DIR" ] || BIN_DIR="$HOME/.local/bin"

# ---- downloader --------------------------------------------------------
if command -v curl >/dev/null 2>&1; then
    get() { curl -fsSL "$1" -o "$2"; }
    get_stdout() { curl -fsSL "$1"; }
elif command -v wget >/dev/null 2>&1; then
    get() { wget -qO "$2" "$1"; }
    get_stdout() { wget -qO- "$1"; }
else
    die "need curl or wget"
fi

if [ -z "$VERSION" ]; then
    VERSION="$(get_stdout "https://api.github.com/repos/$REPO/releases/latest" \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)"
    [ -n "$VERSION" ] || die "could not resolve latest release version (set WIS_VERSION=x.y.z)"
fi
say "version $VERSION ($OS-$ARCH)"

ASSET="wiseline-zig_${VERSION}_${OS}-${ARCH}${EXT}"
BASE="https://github.com/$REPO/releases/download/v${VERSION}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

say "downloading $ASSET"
get "$BASE/$ASSET" "$TMP/$ASSET" || die "download failed: $BASE/$ASSET"
get "$BASE/sha256sums.txt" "$TMP/sha256sums.txt" || die "could not download sha256sums.txt"

# ---- verify ------------------------------------------------------------
EXPECTED="$(sed -n "s/^\([0-9a-fA-F]*\)[[:space:]]*[*]\{0,1\}${ASSET}\$/\1/p" "$TMP/sha256sums.txt" | head -1 | tr 'A-F' 'a-f')"
[ -n "$EXPECTED" ] || die "checksum for $ASSET not found in sha256sums.txt"
if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL="$(sha256sum "$TMP/$ASSET" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
    ACTUAL="$(shasum -a 256 "$TMP/$ASSET" | awk '{print $1}')"
else
    ACTUAL=""
fi
if [ -z "$ACTUAL" ]; then
    warn "no sha256 tool found — skipping checksum verification"
elif [ "$ACTUAL" != "$EXPECTED" ]; then
    die "checksum mismatch for $ASSET (got $ACTUAL, expected $EXPECTED)"
else
    say "checksum ok"
fi

# ---- install -----------------------------------------------------------
mkdir -p "$BIN_DIR"
install -m 0755 "$TMP/$ASSET" "$BIN_DIR/$TARGET_NAME" 2>/dev/null \
    || { cp "$TMP/$ASSET" "$BIN_DIR/$TARGET_NAME" && chmod 0755 "$BIN_DIR/$TARGET_NAME"; }
WIS="$BIN_DIR/$TARGET_NAME"
say "installed $("$WIS" --version) → $WIS"

# ---- PATH --------------------------------------------------------------
add_path_to_rc() { # file, style(bash|fish)
    [ -f "$1" ] || return 0
    if grep -q '>>> wiseline path >>>' "$1" 2>/dev/null; then return 0; fi
    if [ "$2" = "fish" ]; then
        printf '\n# >>> wiseline path >>>\nfish_add_path -g %s\n# <<< wiseline path <<<\n' "$BIN_DIR" >> "$1"
    else
        printf '\n# >>> wiseline path >>>\ncase ":$PATH:" in *":%s:"*) ;; *) export PATH="%s:$PATH" ;; esac\n# <<< wiseline path <<<\n' "$BIN_DIR" "$BIN_DIR" >> "$1"
    fi
    say "added $BIN_DIR to PATH in $1"
}

case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
        touched=0
        if [ "$OS" = "windows" ] && [ ! -f "$HOME/.bashrc" ]; then : > "$HOME/.bashrc"; fi
        for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
            [ -f "$rc" ] || continue
            add_path_to_rc "$rc" bash
            touched=1
        done
        if [ -f "$HOME/.config/fish/config.fish" ]; then
            add_path_to_rc "$HOME/.config/fish/config.fish" fish
            touched=1
        fi
        if [ "$touched" = "0" ]; then
            warn "$BIN_DIR is not on your PATH — add: export PATH=\"$BIN_DIR:\$PATH\""
        fi
        ;;
esac

say "done. Open a new terminal and run 'wis start --shell bash' (or zsh|fish) — type 'git ch' and look for the 'eckout' ghost."
