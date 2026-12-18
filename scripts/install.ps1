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
#   4. asks which shells should start wis (a console run shows a checklist:
#      Up/Down move, Enter ticks, Enter on Submit finishes;
#      -Shells / WIS_SHELLS answers it up front; with neither and no console
#      it keeps the shells wired now, or on a first install every detected
#      shell except cmd-autorun) and wires them with marked
#      `# >>> wiseline >>>` blocks (backed up; older blocks replaced). Shells
#      not chosen are unwired, so re-running changes the choice:
#        pwsh         PowerShell 7 profile
#        powershell   Windows PowerShell 5.1 profile
#        bash         Git Bash (~/.bashrc);  zsh, fish if present
#        cmd          Windows Terminal's Command Prompt profile
#        cmd-autorun  every cmd.exe, through cmd's AutoRun (HKCU) and a guard
#                     script that skips cmd /c and /k (scripts, tools)
#   5. notices inshellisense lines in PowerShell profiles: warns, or with
#      -ReplaceInshellisense comments them out (backup kept)
#   6. -NoWire skips wiring; -Uninstall removes all of it
#
# Flags: -Impl go|zig  -Version X  -BinDir DIR  -Shells LIST  -NoWire
#        -Uninstall  -ReplaceInshellisense      (LIST: comma-separated keys
#        above, or "none")
# Env:   WIS_IMPL  WIS_VERSION  WIS_BIN_DIR  WIS_SHELLS  WIS_NO_WIRE=1
#        WIS_UNINSTALL=1  WIS_REPLACE_INSHELLISENSE=1

param(
    [ValidateSet("go", "zig")]
    [string]$Impl = $(if ($env:WIS_IMPL) { $env:WIS_IMPL } else { "go" }),
    [string]$Version = $(if ($env:WIS_VERSION) { $env:WIS_VERSION } else { "" }),
    [string]$BinDir = $(if ($env:WIS_BIN_DIR) { $env:WIS_BIN_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\wis" }),
    [string]$Shells = $(if ($env:WIS_SHELLS) { $env:WIS_SHELLS } else { "" }),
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
    # `exit` here would only end this profile script; Environment.Exit ends
    # PowerShell, so one `exit` in wis closes the window.
    if ($LASTEXITCODE -eq 0) { [Environment]::Exit(0) }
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

# ---- cmd AutoRun ----------------------------------------------------------
# cmd runs HKCU\...\Command Processor\AutoRun for EVERY cmd.exe, also the ones
# scripts and tools start; the guard script lets wis start only for a plain
# interactive prompt.
$script:AutoRunKey = "HKCU:\Software\Microsoft\Command Processor"
$script:AutoRunMark = "wis-cmd-autorun.cmd"

function Get-AutoRunHelper { return (Join-Path $BinDir $script:AutoRunMark) }

# KEY: every line starts with @ instead of `@echo off`: echo off would stick
# to the interactive prompt this runs in and hide it.
$script:AutoRunScript = @'
@rem wiseline: cmd's AutoRun runs this for every cmd.exe. wis starts only for
@rem a plain interactive prompt; a cmd running a command or a script (/c, /k)
@rem is left alone, so batch files, installers and build tools work as before.
@if defined WIS_WRAPPED goto :eof
@if defined WIS_OFF goto :eof
@setlocal EnableDelayedExpansion
@set "wis_cl=!CMDCMDLINE!"
@if not "!wis_cl:/c=!"=="!wis_cl!" goto :eof
@if not "!wis_cl:/k=!"=="!wis_cl!" goto :eof
@endlocal
@set WIS_WRAPPED=1
@"%~dp0wis.exe" start --shell cmd && exit
'@

function Get-CmdAutoRun {
    $v = (Get-ItemProperty -Path $script:AutoRunKey -Name AutoRun -ErrorAction SilentlyContinue).AutoRun
    if ($null -eq $v) { return "" }
    return [string]$v
}

function Set-CmdAutoRun([string]$action) {
    $helper = Get-AutoRunHelper
    $cur = Get-CmdAutoRun
    $ours = [regex]::Escape($script:AutoRunMark)
    # our entry wherever it sits, with the & that joined it to another tool's
    $rest = ([regex]::Replace($cur, '\s*&?\s*"[^"]*' + $ours + '"\s*&?', ' & ')).Trim(' ', '&')
    if ($action -eq "unwire") {
        if ($cur -match $ours) {
            if ($rest) { Set-ItemProperty -Path $script:AutoRunKey -Name AutoRun -Value $rest }
            else { Remove-ItemProperty -Path $script:AutoRunKey -Name AutoRun }
            Say "unwired every Command Prompt (cmd AutoRun was: $cur)"
        }
        if (Test-Path -LiteralPath $helper) { Remove-Item -LiteralPath $helper -Force }
        return
    }
    New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
    [System.IO.File]::WriteAllText($helper, ($script:AutoRunScript -replace "`r?`n", "`r`n") + "`r`n", (New-Object System.Text.ASCIIEncoding))
    $want = '"' + $helper + '"'
    if ($rest) { $want = $rest + ' & ' + $want }
    if ($cur -eq $want) { return }
    if (-not (Test-Path $script:AutoRunKey)) { New-Item -Path $script:AutoRunKey -Force | Out-Null }
    Set-ItemProperty -Path $script:AutoRunKey -Name AutoRun -Value $want
    if ($rest) { Warn "kept the cmd AutoRun that was there ($rest); wis starts after it" }
    if ($cur) { Say "wired every Command Prompt: cmd AutoRun -> $helper (was: $cur)" }
    else { Say "wired every Command Prompt: cmd AutoRun -> $helper" }
}

# ---- shells -----------------------------------------------------------------
function Test-WtCmdWired {
    $path = Get-WtSettingsPath
    if (-not $path) { return $false }
    return ([System.IO.File]::ReadAllText($path) -match 'wis\.exe\s+start\s+--shell\s+cmd')
}

function Test-HasBlock([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $false }
    return ([System.IO.File]::ReadAllText($path) -match '(?m)^# >>> wiseline( init)? >>>\s*$')
}

# Get-ShellChoices lists the shells this machine has (or that a past install
# wired): key, label, where it's wired, whether it's on by default.
function Get-ShellChoices {
    $homeDir = $env:USERPROFILE
    $list = New-Object System.Collections.ArrayList
    foreach ($exe in @(@("pwsh", "pwsh.exe", "PowerShell 7"), @("powershell", "powershell.exe", "Windows PowerShell 5.1"))) {
        $cmd = Get-Command $exe[1] -ErrorAction SilentlyContinue
        if (-not $cmd) { continue }
        $prof = Get-PwshProfile $cmd.Source
        if (-not $prof) { Warn "could not determine the $($exe[1]) `$PROFILE — wire it manually if needed"; continue }
        [void]$list.Add(@{ Key = $exe[0]; Label = $exe[2]; Where = $prof; Default = $true; Kind = "pwsh" })
    }
    $bashRc = Join-Path $homeDir ".bashrc"
    $bash = (Get-Command bash.exe -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath (Join-Path $env:ProgramFiles "Git\bin\bash.exe"))
    if ($bash -or (Test-HasBlock $bashRc)) { [void]$list.Add(@{ Key = "bash"; Label = "Git Bash"; Where = $bashRc; Default = $true; Kind = "bash" }) }
    $zshRc = Join-Path $homeDir ".zshrc"
    if ((Get-Command zsh.exe -ErrorAction SilentlyContinue) -or (Test-HasBlock $zshRc)) { [void]$list.Add(@{ Key = "zsh"; Label = "zsh"; Where = $zshRc; Default = $true; Kind = "zsh" }) }
    $fishRc = Join-Path $homeDir ".config\fish\config.fish"
    if ((Get-Command fish.exe -ErrorAction SilentlyContinue) -or (Test-HasBlock $fishRc)) { [void]$list.Add(@{ Key = "fish"; Label = "fish"; Where = $fishRc; Default = $true; Kind = "fish" }) }
    $wt = Get-WtSettingsPath
    if ($wt) { [void]$list.Add(@{ Key = "cmd"; Label = "Command Prompt in Windows Terminal"; Where = $wt; Default = $true; Kind = "wt-cmd" }) }
    [void]$list.Add(@{ Key = "cmd-autorun"; Label = "every Command Prompt"; Where = "Win+R and Start menu too, via cmd AutoRun; scripts skipped"; Default = $false; Kind = "autorun" })
    return $list
}

function Test-Wired($c) {
    switch ($c.Kind) {
        "wt-cmd" { return (Test-WtCmdWired) }
        "autorun" { return ((Get-CmdAutoRun) -match [regex]::Escape($script:AutoRunMark)) }
        default { return (Test-HasBlock $c.Where) }
    }
}

# Get-StartingChoice: what is wired now, so re-running keeps the setup; on a
# first install (nothing wired), the defaults.
function Get-StartingChoice($choices) {
    $wired = @($choices | Where-Object { Test-Wired $_ } | ForEach-Object { $_.Key })
    if ($wired.Count) { return $wired }
    return @($choices | Where-Object { $_.Default } | ForEach-Object { $_.Key })
}

# Read-ShellChoice asks which shells to wire: a checklist driven by the
# keyboard, redrawn in place. Up/Down move, Enter (or Space) ticks the row
# under the pointer, and Enter on Submit, set apart below the shells, accepts.
function Read-ShellChoice($choices) {
    $on = @{}
    $start = Get-StartingChoice $choices
    foreach ($c in $choices) { $on[$c.Key] = $start -contains $c.Key }
    $n = $choices.Count # the pointer's rows: the shells, then Submit at $n
    $at = 0
    $lines = $n + 4     # shells, gap, Submit, gap, key hint
    $width = [Math]::Max([Console]::WindowWidth - 1, 40)
    $labelW = ($choices | ForEach-Object { $_.Label.Length } | Measure-Object -Maximum).Maximum
    $indent = "    "
    function Put([string]$text, $color) {
        if ($color) { Write-Host $text -NoNewline -ForegroundColor $color } else { Write-Host $text -NoNewline }
    }
    Write-Host ""
    Put "  wiseline" Cyan
    Write-Host "  which shells should start wis automatically?"
    Write-Host ""
    for ($i = 0; $i -lt $lines; $i++) { Write-Host "" }
    # KEY: the top row is read after the blank rows are printed, so a buffer
    # that scrolled while printing them still lines up.
    $top = [Console]::CursorTop - $lines
    try { [Console]::CursorVisible = $false } catch {}
    try {
        $done = $false
        while (-not $done) {
            for ($i = 0; $i -lt $n; $i++) {
                $c = $choices[$i]
                $sel = $i -eq $at
                [Console]::SetCursorPosition(0, $top + $i)
                Put $indent $null
                Put $(if ($sel) { "> " } else { "  " }) Cyan
                Put $(if ($on[$c.Key]) { "[x]" } else { "[ ]" }) $(if ($on[$c.Key]) { "Green" } else { "DarkGray" })
                Put (" " + $c.Label.PadRight($labelW) + "   ") $(if ($sel) { "Cyan" } else { $null })
                $room = $width - ($indent.Length + 2 + 3 + 1 + $labelW + 3)
                $where = if ($room -le 0) { "" } elseif ($c.Where.Length -gt $room) { $c.Where.Substring(0, $room) } else { $c.Where }
                Put $where.PadRight([Math]::Max($room, 0)) DarkGray
            }
            [Console]::SetCursorPosition(0, $top + $n + 1)
            $sel = $at -eq $n
            Put $indent $null
            Put $(if ($sel) { "> " } else { "  " }) Cyan
            Put "Submit".PadRight($width - $indent.Length - 2) $(if ($sel) { "Cyan" } else { $null })
            [Console]::SetCursorPosition(0, $top + $n + 3)
            Put "  Up/Down move    Enter tick/untick    Enter on Submit to finish" DarkGray
            $k = [Console]::ReadKey($true)
            switch ($k.Key) {
                "UpArrow" { $at = ($at + $n) % ($n + 1) }
                "DownArrow" { $at = ($at + 1) % ($n + 1) }
                { $_ -eq "Enter" -or $_ -eq "Spacebar" } {
                    if ($at -lt $n) { $key = $choices[$at].Key; $on[$key] = -not $on[$key] }
                    elseif ($k.Key -eq "Enter") { $done = $true }
                }
            }
        }
    } finally {
        [Console]::SetCursorPosition(0, $top + $lines)
        try { [Console]::CursorVisible = $true } catch {}
    }
    Write-Host ""
    return @($choices | Where-Object { $on[$_.Key] } | ForEach-Object { $_.Key })
}

function Invoke-Wiring([string]$action) {
    $choices = Get-ShellChoices
    $keys = @($choices | ForEach-Object { $_.Key })
    if ($action -eq "unwire") {
        $chosen = @()
    } elseif ($Shells) {
        $chosen = @($Shells -split '[\s,]+' | Where-Object { $_ -and $_ -ne "none" } | ForEach-Object { $_.ToLowerInvariant() })
        foreach ($k in $chosen) { if ($keys -notcontains $k) { Warn "no '$k' shell on this machine (choices: $($keys -join ', '))" } }
    } elseif ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
        $chosen = Read-ShellChoice $choices
    } else {
        $chosen = Get-StartingChoice $choices
    }
    foreach ($c in $choices) {
        $do = if ($chosen -contains $c.Key) { "wire" } else { "unwire" }
        switch ($c.Kind) {
            "wt-cmd" { Set-WtCmdProfile $do }
            "autorun" { Set-CmdAutoRun $do }
            default { if ($do -eq "wire") { Set-WisBlock $c.Where $c.Kind } else { Remove-WisBlock $c.Where } }
        }
    }
    return $chosen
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
    [void](Invoke-Wiring "unwire")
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
    $wired = Invoke-Wiring "wire"
    Disable-Inshellisense
    if ($wired.Count) {
        Say "done. wis starts automatically in: $($wired -join ', '). Open a NEW terminal to use it (WIS_OFF=1 skips it)."
    } else {
        Say "done. No shell starts wis automatically; run 'wis start --shell $hintShell' to try it."
    }
    Say "To change the shells, run the installer again (or -Shells pwsh,bash,...)."
    Say "To unwire all: powershell -ExecutionPolicy Bypass -c `"& ([scriptblock]::Create((irm $installUrl))) -Uninstall`""
} else {
    Say "shells not wired. To wire, run:"
    Say "  powershell -ExecutionPolicy Bypass -c `"irm $installUrl | iex`""
    Say "done. Run 'wis start --shell $hintShell' to try it — type 'git ch' for the 'eckout' ghost."
}
