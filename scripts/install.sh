#!/bin/sh
# wiseline installer — download, verify, install, and wire your shells.
#
#   curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh
#
# Linux, macOS, and Git Bash / MSYS2 / Cygwin (which hand off to install.ps1).
#
# What it does:
#   1. picks the release asset for your OS/CPU (linux/macos, amd64/arm64)
#   2. downloads it + sha256sums.txt from the latest GitHub release
#      (or WIS_VERSION=x.y.z / --version x.y.z) and verifies the checksum
#   3. installs the binary as <bin-dir>/wis (default ~/.local/bin)
#   4. runs `wis init <shell> --install-rc` for every shell found on the
#      machine (bash / zsh / fish) — every new terminal wraps itself
#   5. notices inshellisense's `is -s ...` hook in your rc files: warns,
#      or with --replace-inshellisense comments it out (backup kept)
#
# Flags: --version X  --bin-dir DIR  --no-init  --replace-inshellisense  -h
# Env:   WIS_VERSION  WIS_BIN_DIR   WIS_NO_INIT=1  WIS_REPLACE_INSHELLISENSE=1

set -eu

REPO="khoa-ld2804/wiseline"
VERSION="${WIS_VERSION:-}"
BIN_DIR="${WIS_BIN_DIR:-$HOME/.local/bin}"
BIN_DIR_SET=0
[ -n "${WIS_BIN_DIR:-}" ] && BIN_DIR_SET=1
DO_INIT=1
[ "${WIS_NO_INIT:-0}" = "1" ] && DO_INIT=0
REPLACE_IS=0
[ "${WIS_REPLACE_INSHELLISENSE:-0}" = "1" ] && REPLACE_IS=1

say()  { printf 'wiseline: %s\n' "$*"; }
warn() { printf 'wiseline: warning: %s\n' "$*" >&2; }
die()  { printf 'wiseline: error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift 2 ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --bin-dir) BIN_DIR="${2:-}"; BIN_DIR_SET=1; shift 2 ;;
        --bin-dir=*) BIN_DIR="${1#*=}"; BIN_DIR_SET=1; shift ;;
        --no-init) DO_INIT=0; shift ;;
        --replace-inshellisense) REPLACE_IS=1; shift ;;
        -h|--help) sed -n '2,22p' "$0" 2>/dev/null || true; exit 0 ;;
        *) die "unknown flag: $1 (try --help)" ;;
    esac
done

# ---- platform ----------------------------------------------------------
case "$(uname -s)" in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    MINGW*|MSYS*|CYGWIN*)
        # Git Bash / MSYS2 / Cygwin: hand off to install.ps1, the one Windows
        # code path. It sets the user PATH in the registry (so cmd and
        # PowerShell find wis too) and wires the PowerShell profiles and Git
        # Bash's ~/.bashrc — redoing that here would mean two installers to
        # keep in step. Flags travel as the env vars install.ps1 reads;
        # -NoProfile keeps an already-wired PowerShell profile from wrapping
        # the installer itself.
        command -v powershell.exe >/dev/null 2>&1 \
            || die "powershell.exe not found — run scripts/install.ps1 from PowerShell"
        [ -n "$VERSION" ] && export WIS_VERSION="$VERSION"
        if [ "$BIN_DIR_SET" = "1" ]; then
            command -v cygpath >/dev/null 2>&1 && BIN_DIR="$(cygpath -w "$BIN_DIR")"
            export WIS_BIN_DIR="$BIN_DIR"
        fi
        [ "$DO_INIT" = "0" ] && export WIS_NO_INIT=1
        [ "$REPLACE_IS" = "1" ] && export WIS_REPLACE_INSHELLISENSE=1
        say "Windows shell detected — running install.ps1"
        exec powershell.exe -NoProfile -ExecutionPolicy Bypass -Command \
            "irm https://raw.githubusercontent.com/$REPO/main/scripts/install.ps1 | iex"
        ;;
    *) die "unsupported OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    arm64|aarch64) ARCH=arm64 ;;
    *) die "unsupported CPU: $(uname -m)" ;;
esac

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

ASSET="wiseline-go_${VERSION}_${OS}-${ARCH}"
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
install -m 0755 "$TMP/$ASSET" "$BIN_DIR/wis" 2>/dev/null \
    || { cp "$TMP/$ASSET" "$BIN_DIR/wis" && chmod 0755 "$BIN_DIR/wis"; }
WIS="$BIN_DIR/wis"
say "installed $("$WIS" --version) → $WIS"

# ---- PATH --------------------------------------------------------------
case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
        warn "$BIN_DIR is not on your PATH"
        # Make the rc hooks able to find wis: add a guarded PATH line to
        # each rc file we touch (once — marker checked below).
        path_line_bash() {
            printf '\n# >>> wiseline path >>>\ncase ":$PATH:" in *":%s:"*) ;; *) export PATH="%s:$PATH" ;; esac\n# <<< wiseline path <<<\n' "$BIN_DIR" "$BIN_DIR"
        }
        ;;
esac

# ---- wire shells -------------------------------------------------------
add_path_to_rc() { # file, style(bash|fish)
    g=""
    [ -f "$1" ] && g="$(cat "$1")"
    case "$g" in
        *">>> wiseline path >>>"*) return 0 ;;
    esac
    if [ "$2" = "fish" ]; then
        printf '\n# >>> wiseline path >>>\nfish_add_path -g %s\n# <<< wiseline path <<<\n' "$BIN_DIR" >> "$1"
    else
        printf '\n# >>> wiseline path >>>\ncase ":$PATH:" in *":%s:"*) ;; *) export PATH="%s:$PATH" ;; esac\n# <<< wiseline path <<<\n' "$BIN_DIR" "$BIN_DIR" >> "$1"
    fi
}

wire() { # shell
    sh_name="$1"
    if "$WIS" init "$sh_name" --install-rc; then :; else warn "init $sh_name failed"; fi
}

if [ "$DO_INIT" = "1" ]; then
    case ":$PATH:" in
        *":$BIN_DIR:"*) ;;
        *)
            # PATH line is added by add_path_to_rc per shell below.
            ;;
    esac

    # bash
    if command -v bash >/dev/null 2>&1 || [ -f "$HOME/.bashrc" ]; then
        [ -f "$HOME/.bashrc" ] || : > "$HOME/.bashrc"
        wire bash
        case ":$PATH:" in *":$BIN_DIR:"*) ;; *) add_path_to_rc "$HOME/.bashrc" bash ;; esac
    fi
    # zsh
    if command -v zsh >/dev/null 2>&1 || [ -f "$HOME/.zshrc" ]; then
        [ -f "$HOME/.zshrc" ] || : > "$HOME/.zshrc"
        wire zsh
        case ":$PATH:" in *":$BIN_DIR:"*) ;; *) add_path_to_rc "$HOME/.zshrc" bash ;; esac
    fi
    # fish
    if command -v fish >/dev/null 2>&1 || [ -f "$HOME/.config/fish/config.fish" ]; then
        mkdir -p "$HOME/.config/fish"
        [ -f "$HOME/.config/fish/config.fish" ] || : > "$HOME/.config/fish/config.fish"
        wire fish
        case ":$PATH:" in *":$BIN_DIR:"*) ;; *) add_path_to_rc "$HOME/.config/fish/config.fish" fish ;; esac
    fi
fi

# ---- inshellisense coexistence ------------------------------------------
# inshellisense's own hook (is -s bash / is -s zsh) wraps the shell too;
# whichever runs first wins, so a leftover hook shadows wiseline's.
disable_inshellisense_block() { # rc file
    f="$1"
    [ -f "$f" ] || return 0
    if grep -q 'is -s ' "$f" 2>/dev/null; then
        if [ "$REPLACE_IS" = "1" ]; then
            cp "$f" "$f.bak-$(date +%Y%m%d-%H%M%S)"
            awk '
                /^[[:space:]]*#[[:space:]]*inshellisense/ { inblk = 1 }
                inblk {
                    if ($0 ~ /^[[:space:]]*#[[:space:]]*\[disabled by wiseline/) { print; next }
                    print "# [disabled by wiseline] " $0
                    if ($0 ~ /^[[:space:]]*fi[[:space:]]*$/) { inblk = 0 }
                    next
                }
                { print }
            ' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
            say "disabled inshellisense hook in $f (backup: $f.bak-*)"
        else
            warn "inshellisense hook found in $f (is -s ...) — it wraps your shell first and hides wiseline."
            warn "  re-run with --replace-inshellisense to comment it out (backup kept), or remove it yourself."
        fi
    fi
}
disable_inshellisense_block "$HOME/.bashrc"
disable_inshellisense_block "$HOME/.zshrc"

say "done. Open a NEW terminal to try it — type 'git ch' and look for the 'eckout' ghost."
