# wiseline PowerShell integration — loaded via `pwsh -NoExit -Command`
# in a wrapped session. Speaks the same OSC 6973 markers as the bash
# script: PS (prompt start), PE (prompt end), CWD;<path> (cwd beacon).
# Works on PowerShell 7 (pwsh) and Windows PowerShell 5.1: only [char]
# escapes, no PS7-only backtick sequences.

if ($env:WIS_INTEGRATION_LOADED) { return }
$env:WIS_INTEGRATION_LOADED = '1'

# PSReadLine's inline prediction (on by default since PS 7.2) paints grey
# history text right after the cursor. The tracker reads that paint as typed
# text: after `g` the line looks like `git --version`, the cursor is no longer
# at the end, and every wiseline redraw is skipped (no popup), while the user
# sees a second, competing ghost. Inside a wrapped session wiseline owns
# suggestions, so the prediction is turned off here. PSReadLine 2.0 (stock
# Windows PowerShell 5.1) has no PredictionSource, hence the try.
try { Set-PSReadLineOption -PredictionSource None -ErrorAction Stop } catch {}

# Keep the user's prompt: wrap it in our markers instead of replacing it.
$global:__wisOriginalPrompt = if ($function:prompt) { $function:prompt } else { $null }

function global:__wisEscapePath([string]$p) {
    # OSC payload escaping, matching the bash integration: backslash,
    # semicolon, ESC, BEL. PowerShell -replace uses regex patterns.
    $p = $p -replace '\\', '\\\\'
    $p = $p -replace ';', '\x3b'
    $p = $p -replace ([string][char]27), '\x1b'
    $p = $p -replace ([string][char]7), '\x07'
    return $p
}

$global:__wisESC = [string][char]27
$global:__wisBEL = [string][char]7

function global:prompt {
    $cwd = (Get-Location).ProviderPath
    $esc = __wisEscapePath $cwd

    $text = if ($global:__wisOriginalPrompt) {
        & $global:__wisOriginalPrompt
    } else {
        "PS $($executionContext.SessionState.Path.CurrentLocation)$('>' * ($nestedPromptLevel + 1)) "
    }

    # CWD beacon first, then the prompt wrapped in PS/PE markers — the
    # exact ordering the bash integration uses.
    return "$($global:__wisESC)]6973;CWD;$esc$($global:__wisBEL)$($global:__wisESC)]6973;PS$($global:__wisBEL)$text$($global:__wisESC)]6973;PE$($global:__wisBEL)"
}
