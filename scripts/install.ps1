# wiseline installer for Windows — download, verify, install, wire shells.
#
#   powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
#   ... -c "$env:WIS_IMPL='zig'; irm .../install.ps1 | iex"    # the Zig build instead
#
# Two builds of the same tool, same corpus, same flags:
#   go  (default) — the stable one
#   zig           — faster and leaner (~20 vs ~31 ms per cold completion,
#                   ~6 vs ~13 MB), newer; wraps PowerShell 7 only
#
# What it does:
#   1. downloads wiseline-<impl>_<ver>_windows-amd64.exe + sha256sums.txt from
#      the latest release (or -Version x.y.z / $env:WIS_VERSION) and verifies
#      the SHA-256 checksum
#   2. installs wis.exe to %LOCALAPPDATA%\Programs\wis (or -BinDir)
#   3. adds it to your user PATH
#   4. wires shells found (marked `# >>> wiseline >>>` blocks, backed up;
#      older blocks, including `wis init` ones, are replaced):
#      - PowerShell 7 and Windows PowerShell 5.1 profiles, Git Bash
#        (~/.bashrc), zsh/fish if present
#      - Windows Terminal Command Prompt profile commandline (not AutoRun)
#   5. notices inshellisense lines in PowerShell profiles: warns, or with
#      -ReplaceInshellisense comments them out (backup kept)
#   6. -NoWire skips wiring; -Uninstall removes the blocks + WT change
#
# Flags: -Impl go|zig  -Version X  -BinDir DIR  -Wire  -NoWire  -Uninstall
#        -ReplaceInshellisense
# Env:   WIS_IMPL  WIS_VERSION  WIS_BIN_DIR  WIS_WIRE=1  WIS_NO_WIRE=1
#        WIS_UNINSTALL=1  WIS_REPLACE_INSHELLISENSE=1

param(
    [ValidateSet("go", "zig")]
    [string]$Impl = $(if ($env:WIS_IMPL) { $env:WIS_IMPL } else { "go" }),
    [string]$Version = $(if ($env:WIS_VERSION) { $env:WIS_VERSION } else { "" }),
    [string]$BinDir = $(if ($env:WIS_BIN_DIR) { $env:WIS_BIN_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\wis" }),
    [switch]$Wire,
    [Alias("NoInit")][switch]$NoWire,
    [switch]$Uninstall,
    [switch]$NoInstall,
    [switch]$ReplaceInshellisense
)

$ErrorActionPreference = "Stop"
# No progress bar: it flickers over the output and makes Invoke-WebRequest
# several times slower on Windows PowerShell 5.1.
$ProgressPreference = "SilentlyContinue"
$repo = "khoa-ld2804/wiseline"
$rawBase = if ($env:WIS_RAW_BASE) { $env:WIS_RAW_BASE } else { "https://raw.githubusercontent.com/$repo/main/scripts" }
$installUrl = "$rawBase/install.ps1"

if ($env:WIS_WIRE -eq "1") { $Wire = $true }
if ($env:WIS_NO_WIRE -eq "1" -or $env:WIS_NO_INIT -eq "1") { $NoWire = $true }
if ($env:WIS_REPLACE_INSHELLISENSE -eq "1") { $ReplaceInshellisense = $true }
if ($env:WIS_UNINSTALL -eq "1") { $Uninstall = $true }
if ($env:WIS_NO_INSTALL -eq "1") { $NoInstall = $true }
$doWire = (-not $NoWire) -and (-not $Uninstall)

function Say($m) { Write-Host "wiseline: $m" }
function Warn($m) { Write-Host "wiseline: warning: $m" -ForegroundColor Yellow }

# ---- shell wiring helpers ---------------------------------------------
$script:BlockBegin = "# >>> wiseline >>>"
$script:BlockEnd = "# <<< wiseline <<<"

function Get-Block([string]$kind) {
    switch ($kind) {
        "bash" {
            return @'
# >>> wiseline >>>
# No TTY or a -c command (`bash -i -c "cmd; exec bash"` launchers) means a
# tool is running bash: leave it alone so its command runs.
if [[ $- == *i* && -t 0 && -t 1 && -z $BASH_EXECUTION_STRING && -z $WIS_WRAPPED && -z $WIS_OFF ]] && command -v wis >/dev/null; then
  WIS_WRAPPED=1 wis start --shell bash && exit
fi
# <<< wiseline <<<
'@
        }
        "zsh" {
            return @'
# >>> wiseline >>>
# No TTY or a -c command means a tool is running zsh: leave it alone.
if [[ $- == *i* && -t 0 && -t 1 && -z $ZSH_EXECUTION_STRING && -z $WIS_WRAPPED && -z $WIS_OFF ]] && command -v wis >/dev/null; then
  WIS_WRAPPED=1 wis start --shell zsh && exit
fi
# <<< wiseline <<<
'@
        }
        "fish" {
            return @'
# >>> wiseline >>>
if status is-interactive; and test -t 0; and test -t 1; and test -z "$WIS_WRAPPED"; and test -z "$WIS_OFF"; and command -q wis
    WIS_WRAPPED=1 wis start --shell fish; and exit
end
# <<< wiseline <<<
'@
        }
        "pwsh" {
            return @'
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
'@
        }
    }
    return ""
}

function Backup-File([string]$path) {
    # Never overwrite a backup: two steps on one file within the same second
    # (old-hook removal, then wiring) would otherwise lose the original.
    $stamp = Get-Date -Format yyyyMMdd-HHmmss
    $bak = "$path.bak-wiseline-$stamp"
    for ($n = 1; Test-Path -LiteralPath $bak; $n++) { $bak = "$path.bak-wiseline-$stamp-$n" }
    Copy-Item -LiteralPath $path -Destination $bak
    return $bak
}

# `wis init` (Go) wrote its hook under these markers; one hook per shell.
$script:LegacyPattern = '(?ms)^# >>> wiseline init >>>\r?\n.*?^# <<< wiseline init <<<\r?\n?'

function Remove-LegacyInitBlock([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    $text = [System.IO.File]::ReadAllText($path)
    if ($text -notmatch '(?m)^# >>> wiseline init >>>\s*$') { return }
    $bak = Backup-File $path
    [System.IO.File]::WriteAllText($path, [regex]::Replace($text, $script:LegacyPattern, ''), (New-Object System.Text.UTF8Encoding($false)))
    Say "replaced the 'wis init' hook in $path (backup: $bak)"
}

function Set-WisBlock([string]$path, [string]$kind) {
    Remove-LegacyInitBlock $path
    if (Test-Path -LiteralPath $path) {
        $text = [System.IO.File]::ReadAllText($path)
        if ($text -match '(?m)^# >>> wiseline >>>\s*$') {
            # A block from an older install is replaced, not kept: the hook
            # gains guards between releases, and a stale block would run first.
            $current = [regex]::Match($text, '(?ms)^# >>> wiseline >>>\r?\n.*?^# <<< wiseline <<<').Value -replace "`r", ''
            if ($current -eq ((Get-Block $kind).TrimEnd() -replace "`r", '')) { return }
            Remove-WisBlock $path
            $text = [System.IO.File]::ReadAllText($path)
        }
    } else {
        $parent = Split-Path -Parent $path
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        $text = ""
    }
    $bak = $null
    if (Test-Path -LiteralPath $path) { $bak = Backup-File $path }
    $block = (Get-Block $kind).TrimEnd()
    $sep = ""
    if ($text.Length -gt 0) { if (-not $text.EndsWith("`n")) { $sep = "`n" } ; $sep = $sep + "`n" }
    $newText = $text + $sep + $block + "`n"
    [System.IO.File]::WriteAllText($path, $newText, (New-Object System.Text.UTF8Encoding($false)))
    if ($bak) { Say "wired $path (backup: $bak)" } else { Say "wired $path" }
}

function Remove-WisBlock([string]$path) {
    Remove-LegacyInitBlock $path
    if (-not (Test-Path -LiteralPath $path)) { return }
    $text = [System.IO.File]::ReadAllText($path)
    if ($text -notmatch '(?m)^# >>> wiseline >>>\s*$') { return }
    $bak = Backup-File $path
    $pattern = '(?ms)^# >>> wiseline >>>\r?\n.*?^# <<< wiseline <<<\r?\n?'
    $newText = [regex]::Replace($text, $pattern, '')
    [System.IO.File]::WriteAllText($path, $newText, (New-Object System.Text.UTF8Encoding($false)))
    Say "unwired $path (backup: $bak)"
}

function Find-AnyFile([string[]]$paths) {
    foreach ($p in $paths) { if (Test-Path -LiteralPath $p) { return $p } }
    return $null
}

function Get-WtSettingsPath {
    $cands = @(
        (Join-Path $env:LOCALAPPDATA "Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json"),
        (Join-Path $env:LOCALAPPDATA "Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\Windows Terminal\settings.json"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\Windows Terminal Preview\settings.json")
    )
    return (Find-AnyFile $cands)
}

function Find-EnclosingObject([string]$text, [int]$at) {
    $stack = New-Object 'System.Collections.Generic.Stack[int]'
    $inStr = $false; $esc = $false; $start = -1
    for ($i = 0; $i -le $text.Length; $i++) {
        if ($i -eq $at -and $stack.Count -gt 0) { $start = $stack.Peek() }
        if ($i -ge $text.Length) { break }
        $ch = $text[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($ch -eq '\') { $esc = $true }
            elseif ($ch -eq '"') { $inStr = $false }
            continue
        }
        if ($ch -eq '"') { $inStr = $true }
        elseif ($ch -eq '{') { $stack.Push($i) }
        elseif ($ch -eq '}') {
            if ($stack.Count -gt 0) {
                $s = $stack.Pop()
                if ($start -ge 0 -and $s -eq $start) { return @{ Start = $s; End = $i } }
            }
        }
    }
    return $null
}

function Set-WtCmdProfile([string]$action) {
    $path = Get-WtSettingsPath
    if (-not $path) {
        Warn "Windows Terminal settings.json not found — set the Command Prompt profile commandline to 'wis.exe start --shell cmd' manually"
        return
    }
    $text = [System.IO.File]::ReadAllText($path)
    # KEY: find the built-in cmd profile by its fixed GUID — the name is
    # localized (Japanese Windows: "コマンド プロンプト").
    $m = [regex]::Match($text, '"guid"\s*:\s*"\{0caa0dad-35be-5f56-a8ff-afceeeaa6101\}"')
    if (-not $m.Success) { $m = [regex]::Match($text, '"name"\s*:\s*"Command Prompt"') }
    if (-not $m.Success) {
        Warn "Command Prompt profile not found in $path — set its commandline to 'wis.exe start --shell cmd' manually"
        return
    }
    $span = Find-EnclosingObject $text $m.Index
    if (-not $span) { Warn "could not parse Command Prompt profile in $path"; return }
    $obj = $text.Substring($span.Start, $span.End - $span.Start + 1)
    $cmdRe = [regex]'"commandline"\s*:\s*"(?:[^"\\]|\\.)*"'
    $cm = $cmdRe.Match($obj)
    $cur = if ($cm.Success) { $cm.Value } else { "" }

    if ($action -eq "unwire") {
        if ($cur -notmatch 'wis\.exe\s+start\s+--shell\s+cmd') { return }
        $repl = '"commandline": "%SystemRoot%\\System32\\cmd.exe"'
        $newObj = $obj.Substring(0, $cm.Index) + $repl + $obj.Substring($cm.Index + $cm.Length)
        $newText = $text.Substring(0, $span.Start) + $newObj + $text.Substring($span.End + 1)
        $bak = Backup-File $path
        [System.IO.File]::WriteAllText($path, $newText, (New-Object System.Text.UTF8Encoding($false)))
        Say "restored Windows Terminal cmd profile in $path (backup: $bak)"
        return
    }

    if ($cur -match 'wis\.exe\s+start\s+--shell\s+cmd') { return }
    $wantJson = '"commandline": "wis.exe start --shell cmd"'
    if ($cm.Success) {
        $newObj = $obj.Substring(0, $cm.Index) + $wantJson + $obj.Substring($cm.Index + $cm.Length)
    } else {
        $newObj = '{' + "`n" + '        ' + $wantJson + ',' + $obj.Substring(1)
    }
    $newText = $text.Substring(0, $span.Start) + $newObj + $text.Substring($span.End + 1)
    $bak = Backup-File $path
    [System.IO.File]::WriteAllText($path, $newText, (New-Object System.Text.UTF8Encoding($false)))
    Say "wired Windows Terminal cmd profile in $path (backup: $bak)"
}

function Get-PwshProfile([string]$pwshExe) {
    try {
        $out = & $pwshExe -NoProfile -Command 'Write-Output $PROFILE' 2>$null
        if ($out) { return (($out | Out-String).Trim() -split "`r?`n")[0].Trim() }
    } catch {}
    return $null
}

function Invoke-Wiring([string]$action) {
    $homeDir = $env:USERPROFILE

    # Git Bash / bash
    $bashRc = Join-Path $homeDir ".bashrc"
    $bash = Get-Command bash.exe -ErrorAction SilentlyContinue
    if (-not $bash) {
        if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles "Git\bin\bash.exe")) { $bash = $true }
    }
    if ($bash -or (Test-Path -LiteralPath $bashRc)) {
        if ($action -eq "unwire") { Remove-WisBlock $bashRc } else { Set-WisBlock $bashRc "bash" }
    }

    # zsh / fish if present on Windows
    $zshRc = Join-Path $homeDir ".zshrc"
    if ((Get-Command zsh.exe -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $zshRc)) {
        if ($action -eq "unwire") { Remove-WisBlock $zshRc } else { Set-WisBlock $zshRc "zsh" }
    }
    $fishRc = Join-Path $homeDir ".config\fish\config.fish"
    if ((Get-Command fish.exe -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $fishRc)) {
        if ($action -eq "unwire") { Remove-WisBlock $fishRc } else { Set-WisBlock $fishRc "fish" }
    }

    # PowerShell 7 and Windows PowerShell 5.1: each reads its own profile.
    # (The Zig build wraps PowerShell 7 only; from 5.1 its `wis start` exits
    # non-zero and the hook falls through to the plain shell.)
    foreach ($exe in @("pwsh.exe", "powershell.exe")) {
        $cmd = Get-Command $exe -ErrorAction SilentlyContinue
        if (-not $cmd) { continue }
        $prof = Get-PwshProfile $cmd.Source
        if ($prof) {
            if ($action -eq "unwire") { Remove-WisBlock $prof } else { Set-WisBlock $prof "pwsh" }
        } else {
            Warn "could not determine the $exe `$PROFILE — wire it manually if needed"
        }
    }

    # cmd: Windows Terminal Command Prompt profile (never the AutoRun registry key)
    Set-WtCmdProfile $action
}

function Update-UserPath {
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not $userPath) { $userPath = "" }
    $entries = $userPath -split ";" | Where-Object { $_ }
    if ($entries -notcontains $BinDir) {
        $newPath = (($entries + $BinDir) -join ";")
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
        $env:Path = "$BinDir;$env:Path"
        Say "added $BinDir to your user PATH"
    }
}

function Get-HintShell {
    if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { return "pwsh" }
    if (Get-Command cmd.exe -ErrorAction SilentlyContinue) { return "cmd" }
    if (Get-Command bash.exe -ErrorAction SilentlyContinue) { return "bash" }
    return "cmd"
}

if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X64" -and
    [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X86") {
    Warn "non-x64 Windows detected — installing the windows-amd64 build (runs under x64 emulation on ARM64)"
}

# ---- uninstall shell wiring only --------------------------------------
if ($Uninstall) {
    Invoke-Wiring "unwire"
    Say "done. Shell wiring removed (binary left in place)."
    exit 0
}

# ---- download + verify + install --------------------------------------
$wis = Join-Path $BinDir "wis.exe"
if (-not $NoInstall) {
    if (-not $Version) {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing
        $Version = $rel.tag_name.TrimStart("v")
    }
    Say "version $Version, $Impl build (windows-amd64)"
    $asset = "wiseline-${Impl}_${Version}_windows-amd64.exe"
    $base = "https://github.com/$repo/releases/download/v$Version"

    $tmp = Join-Path $env:TEMP ("wis-install-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        Say "downloading $asset"
        $exePath = Join-Path $tmp $asset
        $sumsPath = Join-Path $tmp "sha256sums.txt"
        Invoke-WebRequest -Uri "$base/$asset" -OutFile $exePath -UseBasicParsing
        Invoke-WebRequest -Uri "$base/sha256sums.txt" -OutFile $sumsPath -UseBasicParsing

        $line = Get-Content $sumsPath | Where-Object { $_ -match "\s\*?$([regex]::Escape($asset))\s*$" } | Select-Object -First 1
        if (-not $line) { throw "checksum for $asset not found in sha256sums.txt" }
        $expected = ($line -split "\s+")[0].ToLowerInvariant()
        $actual = (Get-FileHash -Path $exePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) { throw "checksum mismatch for $asset (got $actual, expected $expected)" }
        Say "checksum ok"

        New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
        # KEY: every wrapped terminal runs wis.exe, and a running exe is locked
        # against overwrite ("being used by another process"), but Windows does
        # allow renaming it. Move it aside so the copy succeeds; open sessions
        # keep running from the renamed file, which the next install clears.
        Get-ChildItem $BinDir -Filter "wis.exe.old-*" -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
        if (Test-Path $wis) { Move-Item $wis "$wis.old-$(Get-Date -Format yyyyMMddHHmmss)" -Force }
        Copy-Item -Path $exePath -Destination $wis -Force
        Say "installed $(& $wis --version) -> $wis"
    }
    finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
} else {
    if (-not (Test-Path -LiteralPath $wis)) { Warn "wis.exe not found at $wis" }
}

Update-UserPath

# inshellisense lines in a PowerShell profile wrap the shell before wiseline can.
function Disable-Inshellisense {
    $profiles = @()
    foreach ($ed in @("PowerShell", "WindowsPowerShell")) {
        foreach ($docs in @((Join-Path $env:USERPROFILE "Documents"), (Join-Path $env:USERPROFILE "OneDrive\Documents"))) {
            $profiles += Join-Path $docs "$ed\Microsoft.PowerShell_profile.ps1"
        }
    }
    foreach ($pf in ($profiles | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $pf)) { continue }
        if ([System.IO.File]::ReadAllText($pf) -notmatch "inshellisense") { continue }
        if ($ReplaceInshellisense) {
            $bak = Backup-File $pf
            $lines = Get-Content $pf | ForEach-Object {
                if ($_ -match "^\s*#" -or $_ -notmatch "inshellisense|\bis\s+init") { $_ } else { "# [disabled by wiseline] $_" }
            }
            Set-Content -Path $pf -Value $lines -Encoding UTF8
            Say "disabled inshellisense lines in $pf (backup: $bak)"
        } else {
            Warn "found inshellisense references in $pf — it may wrap PowerShell before wiseline."
            Warn "  re-run with -ReplaceInshellisense to comment them out (backup kept)."
        }
    }
}

# ---- wiring ------------------------------------------------------------
$hintShell = Get-HintShell
if ($doWire) {
    Invoke-Wiring "wire"
    Disable-Inshellisense
    Say "done. Open a NEW terminal (PowerShell 7 / Command Prompt / Git Bash) — wis is wired to launch automatically (WIS_OFF=1 skips it)."
    Say "To unwire: powershell -ExecutionPolicy Bypass -c `"& ([scriptblock]::Create((irm $installUrl))) -Uninstall`""
} else {
    Say "shells not wired. To wire, run:"
    Say "  powershell -ExecutionPolicy Bypass -c `"& ([scriptblock]::Create((irm $installUrl))) -Wire`""
    Say "done. Run 'wis start --shell $hintShell' to try it — type 'git ch' for the 'eckout' ghost."
}
