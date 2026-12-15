# wiseline installer for Windows — download, verify, install, wire PowerShell + Git Bash.
#
#   powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
#
# What it does:
#   1. downloads wiseline-go_<ver>_windows-amd64.exe + sha256sums.txt from the latest release
#      (or -Version x.y.z / $env:WIS_VERSION) and verifies the SHA-256 checksum
#   2. installs wis.exe to %LOCALAPPDATA%\Programs\wis (or -BinDir)
#   3. adds it to your user PATH
#   4. runs `wis.exe init pwsh --install-rc` (auto-wraps every PowerShell window —
#      PowerShell 7 and Windows PowerShell 5.1 profiles) and Git Bash if installed
#
# Flags: -Version X  -BinDir DIR  -NoInit  -ReplaceInshellisense
# Env:   WIS_VERSION  WIS_BIN_DIR  WIS_NO_INIT=1  WIS_REPLACE_INSHELLISENSE=1

param(
    [string]$Version = $(if ($env:WIS_VERSION) { $env:WIS_VERSION } else { "" }),
    [string]$BinDir = $(if ($env:WIS_BIN_DIR) { $env:WIS_BIN_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\wis" }),
    [switch]$NoInit,
    [switch]$ReplaceInshellisense
)

$ErrorActionPreference = "Stop"
$repo = "khoa-ld2804/wiseline"
if ($env:WIS_NO_INIT -eq "1") { $NoInit = $true }
if ($env:WIS_REPLACE_INSHELLISENSE -eq "1") { $ReplaceInshellisense = $true }

function Say($m) { Write-Host "wiseline: $m" }
function Warn($m) { Write-Host "wiseline: warning: $m" -ForegroundColor Yellow }

if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X64" -and
    [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X86") {
    Warn "non-x64 Windows detected — installing the windows-amd64 build (runs under x64 emulation on ARM64)"
}

if (-not $Version) {
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing
    $Version = $rel.tag_name.TrimStart("v")
}
Say "version $Version (windows-amd64)"
$asset = "wiseline-go_${Version}_windows-amd64.exe"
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
    $dest = Join-Path $BinDir "wis.exe"
    # KEY: every wrapped terminal runs wis.exe, and a running exe is locked
    # against overwrite ("being used by another process"), but Windows does
    # allow renaming it. Move it aside so the copy succeeds; open sessions keep
    # running from the renamed file, which the next install clears.
    Get-ChildItem $BinDir -Filter "wis.exe.old-*" -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    if (Test-Path $dest) { Move-Item $dest "$dest.old-$(Get-Date -Format yyyyMMddHHmmss)" -Force }
    Copy-Item -Path $exePath -Destination $dest -Force
    $wis = $dest
    Say "installed $(& $wis --version) -> $wis"

    # user PATH
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not $userPath) { $userPath = "" }
    $entries = $userPath -split ";" | Where-Object { $_ }
    if ($entries -notcontains $BinDir) {
        $newPath = (($entries + $BinDir) -join ";")
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
        $env:Path = "$BinDir;$env:Path"
        Say "added $BinDir to your user PATH"
    }

    if (-not $NoInit) {
        # PowerShell: both PS7 and Windows PowerShell 5.1 profiles the machine reads
        & $wis init pwsh --install-rc
        # Git Bash: wire its ~/.bashrc only when Git Bash is actually installed
        $bash = Get-Command bash.exe -ErrorAction SilentlyContinue
        if (-not $bash) {
            foreach ($p in @("$env:ProgramFiles\Git\bin\bash.exe", "${env:ProgramFiles(x86)}\Git\bin\bash.exe")) {
                if (Test-Path $p) { $bash = @{ Source = $p }; break }
            }
        }
        if ($bash) {
            & $wis init bash --install-rc
        } else {
            Say "Git Bash not found — skipped its ~/.bashrc hook (re-run after installing Git for Windows)"
        }

        # inshellisense leftover hooks wrap the shell before wiseline can
        $profiles = @()
        foreach ($ed in @("PowerShell", "WindowsPowerShell")) {
            foreach ($docs in @((Join-Path $env:USERPROFILE "Documents"),
                                (Join-Path $env:USERPROFILE "OneDrive\Documents"))) {
                $profiles += Join-Path $docs "$ed\Microsoft.PowerShell_profile.ps1"
            }
        }
        foreach ($pf in ($profiles | Select-Object -Unique)) {
            if (-not (Test-Path $pf)) { continue }
            $txt = Get-Content $pf -Raw
            if ($txt -match "inshellisense") {
                if ($ReplaceInshellisense) {
                    Copy-Item $pf "$pf.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
                    # comment every line mentioning inshellisense's is wrapper
                    $lines = Get-Content $pf | ForEach-Object {
                        if ($_ -match "^\s*#" -or $_ -notmatch "inshellisense|\bis\s+init") { $_ } else { "# [disabled by wiseline] $_" }
                    }
                    Set-Content -Path $pf -Value $lines -Encoding UTF8
                    Say "disabled inshellisense lines in $pf (backup kept)"
                } else {
                    Warn "found inshellisense references in $pf — it may wrap PowerShell before wiseline."
                    Warn "  re-run with -ReplaceInshellisense to comment them out (backup kept)."
                }
            }
        }
    }

    Say "done. Open a NEW PowerShell window (or Git Bash) to try it — type 'git ch' for the 'eckout' ghost."
}
finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
