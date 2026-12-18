#!/bin/sh
# wiseline installer — download, verify, install, and wire your shells.
#
#   curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --impl zig      # the Zig build instead
#
# Two builds of the same tool, same corpus, same flags:
#   go  (default) — the stable one
#   zig           — faster and leaner (~20 vs ~31 ms per cold completion on
#                   Windows, ~6 vs ~13 MB), newer
#
# Linux, macOS, and Git Bash / MSYS2 / Cygwin (which hand off to install.ps1).
#
# What it does:
#   1. picks the release asset for your OS/CPU (linux-amd64, macos-amd64/arm64)
#   2. downloads it + sha256sums.txt from the latest GitHub release
#      (or WIS_VERSION=x.y.z / --version x.y.z) and verifies the checksum
#   3. installs the binary as <bin-dir>/wis (default ~/.local/bin)
#   4. adds <bin-dir> to PATH in existing bash/zsh/fish rc files when missing
#   5. asks which shells (bash/zsh/fish/pwsh 7) should launch `wis start`
#      (a terminal shows a checklist: Up/Down move, Enter ticks, Enter on
#      Submit finishes; --shells / WIS_SHELLS answers up front;
#      no terminal: the shells wired now, or on a first install every shell
#      found) and wires them in a
#      `# >>> wiseline >>>` block (backed up; older blocks are replaced).
#      Shells not chosen are unwired, so re-running changes the choice.
#   6. notices inshellisense's `is -s ...` hook: warns, or with
#      --replace-inshellisense comments it out (backup kept)
#
# Flags: --impl go|zig  --version X  --bin-dir DIR  --shells LIST  --wire
#        --no-wire  --uninstall  --replace-inshellisense  -h
#        (LIST: comma-separated bash,zsh,fish,pwsh, or none)
# Env:   WIS_IMPL  WIS_VERSION  WIS_BIN_DIR  WIS_SHELLS  WIS_NO_WIRE=1
#        WIS_UNINSTALL=1  WIS_REPLACE_INSHELLISENSE=1

set -eu

REPO="khoa-ld2804/wiseline"
RAW_BASE="${WIS_RAW_BASE:-https://raw.githubusercontent.com/$REPO/main/scripts}"
INSTALL_URL="$RAW_BASE/install.sh"
IMPL="${WIS_IMPL:-go}"
VERSION="${WIS_VERSION:-}"
BIN_DIR="${WIS_BIN_DIR:-}"
SHELLS="${WIS_SHELLS:-}"
WIRE=1
{ [ "${WIS_NO_WIRE:-0}" = "1" ] || [ "${WIS_NO_INIT:-0}" = "1" ]; } && WIRE=0
UNINSTALL=0
[ "${WIS_UNINSTALL:-0}" = "1" ] && UNINSTALL=1
REPLACE_IS=0
[ "${WIS_REPLACE_INSHELLISENSE:-0}" = "1" ] && REPLACE_IS=1

say()  { printf 'wiseline: %s\n' "$*"; }
warn() { printf 'wiseline: warning: %s\n' "$*" >&2; }
die()  { printf 'wiseline: error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --impl) IMPL="${2:-}"; shift 2 ;;
        --impl=*) IMPL="${1#*=}"; shift ;;
        --version) VERSION="${2:-}"; shift 2 ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --bin-dir) BIN_DIR="${2:-}"; shift 2 ;;
        --bin-dir=*) BIN_DIR="${1#*=}"; shift ;;
        --shells) SHELLS="${2:-}"; shift 2 ;;
        --shells=*) SHELLS="${1#*=}"; shift ;;
        --wire) WIRE=1; shift ;;
        --no-wire|--no-init) WIRE=0; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --replace-inshellisense) REPLACE_IS=1; shift ;;
        -h|--help) sed -n '2,33p' "$0" 2>/dev/null || true; exit 0 ;;
        *) die "unknown flag: $1 (try --help)" ;;
    esac
done
case "$IMPL" in
    go|zig) ;;
    *) die "--impl must be go or zig, got '$IMPL'" ;;
esac

# ---- platform ----------------------------------------------------------
case "$(uname -s)" in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    MINGW*|MSYS*|CYGWIN*)
        # Git Bash / MSYS2 / Cygwin: hand off to install.ps1, the one Windows
        # code path. It sets the user PATH in the registry (so cmd and
        # PowerShell find wis too) and wires the PowerShell profiles, Git
        # Bash's ~/.bashrc and the Windows Terminal cmd profile. Flags travel
        # as the env vars install.ps1 reads; -NoProfile keeps an already-wired
        # PowerShell profile from wrapping the installer itself.
        command -v powershell.exe >/dev/null 2>&1 \
            || die "powershell.exe not found — run scripts/install.ps1 from PowerShell"
        export WIS_IMPL="$IMPL"
        [ -n "$VERSION" ] && export WIS_VERSION="$VERSION"
        if [ -n "$BIN_DIR" ]; then
            command -v cygpath >/dev/null 2>&1 && BIN_DIR="$(cygpath -w "$BIN_DIR")"
            export WIS_BIN_DIR="$BIN_DIR"
        fi
        [ "$WIRE" = "0" ] && export WIS_NO_WIRE=1
        [ -n "$SHELLS" ] && export WIS_SHELLS="$SHELLS"
        [ "$UNINSTALL" = "1" ] && export WIS_UNINSTALL=1
        [ "$REPLACE_IS" = "1" ] && export WIS_REPLACE_INSHELLISENSE=1
        say "Windows shell detected — running install.ps1"
        exec powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "irm $RAW_BASE/install.ps1 | iex"
        ;;
    *) die "unsupported OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    arm64|aarch64) ARCH=arm64 ;;
    *) die "unsupported CPU: $(uname -m)" ;;
esac
if [ "$OS-$ARCH" != "linux-amd64" ] && [ "$OS-$ARCH" != "macos-amd64" ] && [ "$OS-$ARCH" != "macos-arm64" ]; then
    die "no prebuilt binary for $OS-$ARCH (available: linux-amd64, macos-amd64, macos-arm64, windows-amd64)"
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
# `wis init` (Go) wrote its hook under these markers; one hook per shell.
LEGACY_BEGIN="# >>> wiseline init >>>"
LEGACY_END="# <<< wiseline init <<<"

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
    # `exit` here would only end this profile script; Environment.Exit ends
    # PowerShell, so one `exit` in wis closes the window.
    if ($LASTEXITCODE -eq 0) { [Environment]::Exit(0) }
}
# <<< wiseline <<<
EOF
            ;;
    esac
}

backup() { # file — copies it to a backup name that is never reused
    b="$1.bak-wiseline-$(date +%Y%m%d-%H%M%S)"; n=1
    while [ -e "$b" ]; do b="$1.bak-wiseline-$(date +%Y%m%d-%H%M%S)-$n"; n=$((n + 1)); done
    cp "$1" "$b"
    printf '%s' "$b"
}

drop_block() { # file, begin, end — removes one marked block in place
    tmp="$1.wis-tmp.$$"
    awk -v b="$2" -v e="$3" '
        $0 == b { skip = 1; next }
        skip { if ($0 == e) skip = 0; next }
        { print }
    ' "$1" > "$tmp"
    mv "$tmp" "$1"
}

wire_file() { # file, kind
    f="$1"; kind="$2"
    if [ -f "$f" ] && grep -Fqx "$LEGACY_BEGIN" "$f" 2>/dev/null; then
        b="$(backup "$f")"
        drop_block "$f" "$LEGACY_BEGIN" "$LEGACY_END"
        say "replaced the 'wis init' hook in $f (backup: $b)"
    fi
    if [ -f "$f" ] && grep -Fqx "$BLOCK_BEGIN" "$f" 2>/dev/null; then
        # A block from an older install is replaced, not kept: the hook gains
        # guards between releases, and a stale block would run first.
        current="$(awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '$0 == b { p = 1 } p { print } $0 == e { p = 0 }' "$f")"
        [ "$current" = "$(block_for "$kind")" ] && return 0
        unwire_file "$f"
    fi
    mkdir -p "$(dirname "$f")"
    baks=""
    if [ -f "$f" ]; then
        baks="$(backup "$f")"
        [ -s "$f" ] && printf '\n' >> "$f"
    else
        : > "$f"
    fi
    block_for "$kind" >> "$f"
    if [ -n "$baks" ]; then say "wired $f (backup: $baks)"; else say "wired $f"; fi
}

unwire_file() { # file
    f="$1"
    [ -f "$f" ] || return 0
    grep -Eqx '# >>> wiseline( init)? >>>' "$f" 2>/dev/null || return 0
    b="$(backup "$f")"
    found=0
    for pair in "$BLOCK_BEGIN|$BLOCK_END" "$LEGACY_BEGIN|$LEGACY_END"; do
        b="${pair%%|*}"; e="${pair#*|}"
        if grep -Fqx "$b" "$f" 2>/dev/null; then
            drop_block "$f" "$b" "$e"
            found=1
        fi
    done
    [ "$found" = "1" ] || return 0
    say "unwired $f (backup: $b)"
    UNWIRED_ANY=1
}

# shell_choices: one "key|rc file" line per shell this machine has (or that
# a past install wired).
shell_choices() {
    if command -v bash >/dev/null 2>&1 || [ -f "$HOME/.bashrc" ]; then printf '%s\n' "bash|$HOME/.bashrc"; fi
    if command -v zsh >/dev/null 2>&1 || [ -f "$HOME/.zshrc" ]; then printf '%s\n' "zsh|$HOME/.zshrc"; fi
    f="$HOME/.config/fish/config.fish"
    if command -v fish >/dev/null 2>&1 || [ -f "$f" ]; then printf '%s\n' "fish|$f"; fi
    if command -v pwsh >/dev/null 2>&1; then
        prof="$(pwsh -NoProfile -Command 'Write-Output $PROFILE' 2>/dev/null | tr -d '\r' | head -1 || true)"
        if [ -n "$prof" ]; then printf '%s\n' "pwsh|$prof"; fi
    fi
}

choice_keys() { # choices — " k1 k2 "
    printf ' %s' "$(printf '%s\n' "$1" | cut -d'|' -f1 | tr '\n' ' ')"
}

# starting_keys: the shells wired now, so re-running keeps the setup; on a
# first install (nothing wired), every shell found.
starting_keys() { # choices
    wired="$(printf '%s\n' "$1" | while IFS='|' read -r k f; do
        if [ -n "$k" ] && grep -Eqx '# >>> wiseline( init)? >>>' "$f" 2>/dev/null; then printf '%s ' "$k"; fi
    done)"
    if [ -n "$wired" ]; then printf ' %s' "$wired"; else choice_keys "$1"; fi
}

# draw_choices: the checklist under the title: the shells, a gap, Submit, a
# gap, the key hint. The pointer sits on row $2 (Submit is the row after the
# shells); rows are cut to $3 columns.
draw_choices() { # choices, at, width, on
    printf '%s\n' "$1" | awk -F'|' -v at="$2" -v w="$3" -v on="$4" '
        function ptr(i) { return i == at ? "\033[36m> \033[0m" : "  " }
        NF {
            n++
            mark = index(on, " " $1 " ") ? "\033[32m[x]\033[0m" : "\033[90m[ ]\033[0m"
            label = sprintf(" %-5s   ", $1)
            if (n == at) label = "\033[36m" label "\033[0m"
            room = w - 4 - 2 - 3 - 9
            where = room > 0 ? substr($2, 1, room) : ""
            printf "    %s%s%s\033[90m%s\033[0m\033[K\n", ptr(n), mark, label, where
        }
        END {
            printf "\033[K\n"
            printf "    %s%sSubmit\033[0m\033[K\n", ptr(n + 1), (n + 1 == at ? "\033[36m" : "")
            printf "\033[K\n"
            printf "  \033[90mUp/Down move    Enter tick/untick    Enter on Submit to finish\033[0m\033[K\n"
        }'
}

# pick_shells: prints the chosen keys as " k1 k2 ". --shells / WIS_SHELLS
# answer up front; otherwise a checklist on the terminal: Up/Down move, Enter
# (or Space) ticks the row under the pointer, Enter on Submit accepts.
# KEY: `curl | sh` gives the script the download as stdin, so keys come from
# /dev/tty; with no terminal, the starting choice stands.
pick_shells() { # choices
    if [ -n "$SHELLS" ]; then
        printf ' %s ' "$(printf '%s' "$SHELLS" | tr ',' ' ')"
        return 0
    fi
    on="$(starting_keys "$1")"
    if ! ( : < /dev/tty && : > /dev/tty ) 2>/dev/null || ! saved="$(stty -g < /dev/tty 2>/dev/null)"; then
        printf '%s' "$on"
        return 0
    fi
    n="$(printf '%s\n' "$1" | grep -c .)"
    rows=$((n + 1)); at=1
    width=$(( $(stty size < /dev/tty | cut -d' ' -f2) - 1 ))
    [ "$width" -ge 20 ] || width=79
    esc="$(printf '\033')"
    trap 'stty "$saved" < /dev/tty; printf "\033[?25h\n" > /dev/tty; exit 130' INT TERM
    stty -icanon -echo min 1 time 0 < /dev/tty
    lines=$((n + 4)) # shells, gap, Submit, gap, key hint
    {
        printf '\n  \033[36mwiseline\033[0m  which shells should start wis automatically?\n\n\033[?25l'
        draw_choices "$1" "$at" "$width" "$on"
    } > /dev/tty
    while :; do
        k="$(dd bs=1 count=1 2>/dev/null < /dev/tty)"
        case "$k" in
            "$esc")
                case "$(dd bs=1 count=2 2>/dev/null < /dev/tty)" in
                    "[A"|OA) at=$(( (at + rows - 2) % rows + 1 )) ;;
                    "[B"|OB) at=$(( at % rows + 1 )) ;;
                esac ;;
            ""|" ")
                # Enter reads as "" (the newline is stripped)
                if [ "$at" -le "$n" ]; then
                    sk="$(printf '%s\n' "$1" | sed -n "${at}p" | cut -d'|' -f1)"
                    case "$on" in
                        *" $sk "*) on="$(printf '%s' "$on" | sed "s/ $sk / /")" ;;
                        *) on="$on$sk " ;;
                    esac
                elif [ -z "$k" ]; then
                    break
                fi ;;
        esac
        { printf '\033[%dA' "$lines"; draw_choices "$1" "$at" "$width" "$on"; } > /dev/tty
    done
    stty "$saved" < /dev/tty
    printf '\033[?25h\n' > /dev/tty
    trap - INT TERM
    printf '%s' "$on"
}

native_wire() { # action: wire | unwire
    action="$1"
    UNWIRED_ANY=0
    choices="$(shell_choices)"
    keys="$(choice_keys "$choices")"
    CHOSEN=" "
    if [ "$action" = "wire" ]; then
        CHOSEN="$(pick_shells "$choices")"
        for k in $CHOSEN; do
            case "$keys" in
                *" $k "*) ;;
                *) [ "$k" = "none" ] || warn "no '$k' shell here (choices:$keys)" ;;
            esac
        done
    fi
    printf '%s\n' "$choices" > "${TMPDIR:-/tmp}/wis-choices.$$"
    while IFS='|' read -r k f; do
        [ -n "$k" ] || continue
        case "$CHOSEN" in
            *" $k "*) wire_file "$f" "$k" ;;
            *) unwire_file "$f" ;;
        esac
    done < "${TMPDIR:-/tmp}/wis-choices.$$"
    rm -f "${TMPDIR:-/tmp}/wis-choices.$$"
}

# inshellisense's own hook (is -s bash / is -s zsh) wraps the shell too;
# whichever runs first wins, so a leftover hook shadows wiseline's.
disable_inshellisense_block() { # rc file
    f="$1"
    [ -f "$f" ] || return 0
    grep -q 'is -s ' "$f" 2>/dev/null || return 0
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
}

if [ "$UNINSTALL" = "1" ]; then
    native_wire unwire
    if [ "$UNWIRED_ANY" = "0" ]; then say "no wiseline blocks found to remove"; fi
    say "done. Shell wiring removed (binary left in place)."
    exit 0
fi

if [ -z "$VERSION" ]; then
    VERSION="$(get_stdout "https://api.github.com/repos/$REPO/releases/latest" \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)"
    [ -n "$VERSION" ] || die "could not resolve latest release version (set WIS_VERSION=x.y.z)"
fi
say "version $VERSION, $IMPL build ($OS-$ARCH)"

ASSET="wiseline-${IMPL}_${VERSION}_${OS}-${ARCH}"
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
if [ "$WIRE" = "1" ]; then
    native_wire wire
    disable_inshellisense_block "$HOME/.bashrc"
    disable_inshellisense_block "$HOME/.zshrc"
    wired=""
    for k in $CHOSEN; do
        case "$keys" in *" $k "*) wired="$wired $k" ;; esac
    done
    if [ -n "$wired" ]; then
        say "done. wis starts automatically in:$wired. Open a new terminal (WIS_OFF=1 skips it)."
    else
        say "done. No shell starts wis automatically; run 'wis start --shell <shell>' to try it."
    fi
    say "To change the shells, run the installer again (or --shells bash,zsh,...)."
    say "To unwire all: curl -fsSL $INSTALL_URL | sh -s -- --uninstall"
else
    say "shells not wired. To wire: curl -fsSL $INSTALL_URL | sh -s -- --wire"
    say "done. Run 'wis start --shell <shell>' to try it — type 'git ch' for the 'eckout' ghost."
fi
