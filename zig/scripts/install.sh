#!/bin/sh
# wiseline-zig installer — download, verify, install, and optionally wire shells.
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
#   5. wires found shells to launch `wis start` (bash/zsh/fish/pwsh 7 +
#      Windows Terminal cmd profile via install.ps1 on Windows)
#
# Flags: --version X  --bin-dir DIR  --wire  --no-wire  --uninstall  -h
# Env:   WIS_VERSION  WIS_BIN_DIR  WIS_NO_WIRE=1  WIS_UNINSTALL=1

set -eu

REPO="khoa-ld2804/wiseline-zig"
RAW_BASE="${WIS_RAW_BASE:-https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts}"
INSTALL_URL="$RAW_BASE/install.sh"
PS_URL="$RAW_BASE/install.ps1"
VERSION="${WIS_VERSION:-}"
BIN_DIR="${WIS_BIN_DIR:-}"
WIRE=1
[ "${WIS_NO_WIRE:-0}" = "1" ] && WIRE=0
UNINSTALL=0
[ "${WIS_UNINSTALL:-0}" = "1" ] && UNINSTALL=1

say()  { printf 'wiseline-zig: %s\n' "$*"; }
warn() { printf 'wiseline-zig: warning: %s\n' "$*" >&2; }
die()  { printf 'wiseline-zig: error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift 2 ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --bin-dir) BIN_DIR="${2:-}"; shift 2 ;;
        --bin-dir=*) BIN_DIR="${1#*=}"; shift ;;
        --wire) WIRE=1; shift ;;
        --no-wire) WIRE=0; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        -h|--help) sed -n '2,23p' "$0" 2>/dev/null || true; exit 0 ;;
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

# ---- shell wiring ------------------------------------------------------
BLOCK_BEGIN="# >>> wiseline >>>"
BLOCK_END="# <<< wiseline <<<"

block_for() { # bash | zsh | fish | pwsh
    case "$1" in
        bash)
            cat <<'EOF'
# >>> wiseline >>>
# No TTY or a -c command (`bash -i -c "cmd; exec bash"` launchers) means a
# tool is running bash: leave it alone so its command runs.
if [[ $- == *i* && -t 0 && -t 1 && -z $BASH_EXECUTION_STRING && -z $WIS_WRAPPED && -z $WIS_OFF ]] && command -v wis >/dev/null; then
  WIS_WRAPPED=1 wis start --shell bash && exit
fi
# <<< wiseline <<<
EOF
            ;;
        zsh)
            cat <<'EOF'
# >>> wiseline >>>
# No TTY or a -c command means a tool is running zsh: leave it alone.
if [[ $- == *i* && -t 0 && -t 1 && -z $ZSH_EXECUTION_STRING && -z $WIS_WRAPPED && -z $WIS_OFF ]] && command -v wis >/dev/null; then
  WIS_WRAPPED=1 wis start --shell zsh && exit
fi
# <<< wiseline <<<
EOF
            ;;
        fish)
            cat <<'EOF'
# >>> wiseline >>>
if status is-interactive; and test -t 0; and test -t 1; and test -z "$WIS_WRAPPED"; and test -z "$WIS_OFF"; and command -q wis
    WIS_WRAPPED=1 wis start --shell fish; and exit
end
# <<< wiseline <<<
EOF
            ;;
        pwsh)
            cat <<'EOF'
# >>> wiseline >>>
# Wrap only a bare console: any argument beyond -NoLogo/-Login (-Command,
# -File, -NonInteractive, ...) or redirected IO means a tool is running
# PowerShell, and wrapping it would swallow that tool's command.
if ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and
    -not ([Environment]::GetCommandLineArgs() | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^-(NoLogo|Login|l)$' }) -and
    -not $env:WIS_WRAPPED -and -not $env:WIS_OFF -and (Get-Command wis -ErrorAction SilentlyContinue)) {
    $env:WIS_WRAPPED = '1'
    & wis start --shell pwsh
    if ($LASTEXITCODE -eq 0) { exit $LASTEXITCODE }
}
# <<< wiseline <<<
EOF
            ;;
    esac
}

wire_file() { # file, kind
    f="$1"; kind="$2"
    if [ -f "$f" ] && grep -Fq "$BLOCK_BEGIN" "$f" 2>/dev/null; then
        # A block from an older install is replaced, not kept: the hook gains
        # guards between releases, and a stale block would run first.
        current="$(awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '$0 == b { p = 1 } p { print } $0 == e { p = 0 }' "$f")"
        [ "$current" = "$(block_for "$kind")" ] && return 0
        unwire_file "$f"
    fi
    mkdir -p "$(dirname "$f")"
    baks=""
    if [ -f "$f" ]; then
        baks="$f.bak-wiseline-$(date +%Y%m%d-%H%M%S)"
        cp "$f" "$baks"
        [ -s "$f" ] && printf '\n' >> "$f"
    else
        : > "$f"
    fi
    block_for "$kind" >> "$f"
    if [ -n "$baks" ]; then say "wired $f (backup: $baks)"; else say "wired $f"; fi
    WIRED_ANY=1
}

unwire_file() { # file
    f="$1"
    [ -f "$f" ] || return 0
    grep -Fq "$BLOCK_BEGIN" "$f" 2>/dev/null || return 0
    tmp="$f.wis-tmp.$$"
    awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
        $0 == b { skip = 1; next }
        skip { if ($0 == e) skip = 0; next }
        { print }
    ' "$f" > "$tmp"
    mv "$tmp" "$f"
    say "unwired $f"
    UNWIRED_ANY=1
}

native_wire() { # action: wire | unwire
    action="$1"
    if [ "$action" = "wire" ]; then WIRED_ANY=0; else UNWIRED_ANY=0; fi

    # bash
    if [ "$OS" = "windows" ] || command -v bash >/dev/null 2>&1 || [ -f "$HOME/.bashrc" ]; then
        f="$HOME/.bashrc"
        if [ "$action" = "wire" ]; then wire_file "$f" bash; else unwire_file "$f"; fi
    fi
    # zsh
    if command -v zsh >/dev/null 2>&1 || [ -f "$HOME/.zshrc" ]; then
        f="$HOME/.zshrc"
        if [ "$action" = "wire" ]; then wire_file "$f" zsh; else unwire_file "$f"; fi
    fi
    # fish
    f="$HOME/.config/fish/config.fish"
    if command -v fish >/dev/null 2>&1 || [ -f "$f" ]; then
        if [ "$action" = "wire" ]; then wire_file "$f" fish; else unwire_file "$f"; fi
    fi
    # pwsh 7 (non-Windows; Windows wiring goes through install.ps1 for its $PROFILE)
    if [ "$OS" != "windows" ] && command -v pwsh >/dev/null 2>&1; then
        prof="$(pwsh -NoProfile -Command 'Write-Output $PROFILE' 2>/dev/null | tr -d '\r' | head -1 || true)"
        if [ -n "$prof" ]; then
            if [ "$action" = "wire" ]; then wire_file "$prof" pwsh; else unwire_file "$prof"; fi
        fi
    fi

    if [ "$action" = "wire" ]; then return 0; fi
    return 0
}

print_wire_hint() {
    if [ "$OS" = "windows" ]; then
        say "shells not wired. To wire, run:"
        say "  powershell -ExecutionPolicy Bypass -c \"& ([scriptblock]::Create((irm $PS_URL))) -Wire\""
    else
        say "shells not wired. To wire, run:"
        say "  curl -fsSL $INSTALL_URL | sh -s -- --wire"
    fi
}

# Git Bash / MSYS: Windows Terminal cmd + PowerShell 7 + Git Bash wiring lives
# in install.ps1. Run it without re-installing (WIS_NO_INSTALL=1).
windows_ps1_hook() { # action extra args via env
    action="$1"
    command -v powershell.exe >/dev/null 2>&1 || return 1
    ps_tmp="$(mktemp -d)"
    if ! get "$PS_URL" "$ps_tmp/install.ps1" 2>/dev/null; then
        rm -rf "$ps_tmp"
        return 1
    fi
    wbindir="$BIN_DIR"
    if command -v cygpath >/dev/null 2>&1; then
        wbindir="$(cygpath -w "$BIN_DIR" 2>/dev/null || printf '%s' "$BIN_DIR")"
    fi
    rc=0
    if [ "$action" = "uninstall" ]; then
        WIS_VERSION="$VERSION" WIS_BIN_DIR="$wbindir" WIS_NO_INSTALL=1 WIS_UNINSTALL=1 \
            powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$ps_tmp/install.ps1" || rc=$?
    elif [ "$action" = "nowire" ]; then
        WIS_VERSION="$VERSION" WIS_BIN_DIR="$wbindir" WIS_NO_INSTALL=1 WIS_NO_WIRE=1 \
            powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$ps_tmp/install.ps1" || rc=$?
    else
        WIS_VERSION="$VERSION" WIS_BIN_DIR="$wbindir" WIS_NO_INSTALL=1 WIS_WIRE=1 \
            powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$ps_tmp/install.ps1" || rc=$?
    fi
    rm -rf "$ps_tmp"
    return "$rc"
}

if [ "$UNINSTALL" = "1" ]; then
    if [ "$OS" = "windows" ] && windows_ps1_hook uninstall; then
        say "done. Shell wiring removed."
        exit 0
    fi
    native_wire unwire
    if [ "${UNWIRED_ANY:-0}" = "0" ]; then say "no wiseline blocks found to remove"; fi
    say "done. Shell wiring removed."
    exit 0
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
if [ "$OS" = "windows" ] && [ -f "$BIN_DIR/$TARGET_NAME" ]; then
    # KEY: every wrapped terminal runs wis.exe, and Windows locks a running
    # exe against overwrite but allows renaming it. Move it aside so the
    # copy succeeds; open sessions keep running from the renamed file.
    rm -f "$BIN_DIR"/wis.exe.old-* 2>/dev/null || true
    mv -f "$BIN_DIR/$TARGET_NAME" "$BIN_DIR/$TARGET_NAME.old-$(date +%Y%m%d%H%M%S)"
fi
install -m 0755 "$TMP/$ASSET" "$BIN_DIR/$TARGET_NAME" 2>/dev/null \
    || { cp "$TMP/$ASSET" "$BIN_DIR/$TARGET_NAME" && chmod 0755 "$BIN_DIR/$TARGET_NAME"; }
WIS="$BIN_DIR/$TARGET_NAME"
say "installed $("$WIS" --version) → $WIS"

# ---- PATH --------------------------------------------------------------
add_path_to_rc() { # file, style(bash|fish)
    [ -f "$1" ] || return 0
    if grep -Fq '>>> wiseline path >>>' "$1" 2>/dev/null; then return 0; fi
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

# ---- shell wiring ------------------------------------------------------
if [ "$OS" = "windows" ]; then
    if [ "$WIRE" = "1" ]; then
        if windows_ps1_hook wire; then
            say "done. Open a new terminal (Git Bash / Command Prompt / PowerShell 7) — wis is wired to launch automatically."
            exit 0
        fi
        warn "install.ps1 unavailable — wiring Git Bash only; run install.ps1 for cmd/PowerShell"
        native_wire wire
    else
        if windows_ps1_hook nowire; then exit 0; fi
        print_wire_hint
    fi
    say "done. Run 'wis start --shell bash' (Git Bash) to try it — type 'git ch' for the 'eckout' ghost."
    exit 0
fi

if [ "$WIRE" = "1" ]; then
    native_wire wire
    say "done. Open a new terminal — wis is wired to launch automatically (WIS_OFF=1 skips it)."
    say "To unwire: curl -fsSL $INSTALL_URL | sh -s -- --uninstall"
else
    print_wire_hint
    say "done. Run 'wis start --shell <shell>' to try it — type 'git ch' for the 'eckout' ghost."
fi
