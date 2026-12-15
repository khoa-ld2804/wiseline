# wiseline-zig installer for Windows — download, verify and install.
#
#   powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts/install.ps1 | iex"
#
# What it does:
#   1. downloads wiseline-zig_<ver>_windows-amd64.exe + sha256sums.txt from the
#      latest release (or -Version x.y.z / $env:WIS_VERSION) and verifies the
#      SHA-256 checksum
#   2. installs wis.exe to %LOCALAPPDATA%\Programs\wis (or -BinDir)
#   3. adds it to your user PATH
#
# Flags: -Version X  -BinDir DIR
# Env:   WIS_VERSION  WIS_BIN_DIR

param(
    [string]$Version = $(if ($env:WIS_VERSION) { $env:WIS_VERSION } else { "" }),
    [string]$BinDir = $(if ($env:WIS_BIN_DIR) { $env:WIS_BIN_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\wis" })
)

$ErrorActionPreference = "Stop"
$repo = "khoa-ld2804/wiseline-zig"

function Say($m) { Write-Host "wiseline-zig: $m" }
function Warn($m) { Write-Host "wiseline-zig: warning: $m" -ForegroundColor Yellow }

if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X64" -and
    [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne "X86") {
    Warn "non-x64 Windows detected — installing the windows-amd64 build (runs under x64 emulation on ARM64)"
}

if (-not $Version) {
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing
    $Version = $rel.tag_name.TrimStart("v")
}
Say "version $Version (windows-amd64)"
$asset = "wiseline-zig_${Version}_windows-amd64.exe"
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

    Say "done. Open a NEW PowerShell window and run 'wis start --shell pwsh' (or cmd) — type 'git ch' for the 'eckout' ghost."
}
finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
