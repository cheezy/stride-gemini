# stride-skip-list.ps1 — PowerShell twin of stride-skip-list.sh. The
# session-scoped skip list for continuous mode.
#
# Usage:
#   stride-skip-list.ps1 add <IDENTIFIER> <reason> [recheck]
#   stride-skip-list.ps1 list
#   stride-skip-list.ps1 exclude
#   stride-skip-list.ps1 clear
#
# Same subcommands, file, output lines and exit codes as
# hooks/stride-skip-list.sh — see that file's header for the full contract
# table. In short: .stride/.session-skip holds one line per entry, five
# tab-separated fields <session_id> <IDENTIFIER> <reason> <recheck|0>
# <added>; `add` prints `added` (or `not added`), `list` one
# `<ID> <reason> <recheck>` line per live entry, `exclude` one comma line or
# nothing, `clear` prints `cleared` (or `not cleared`), and a bad argument prints `usage: ...`
# and exits 2.
#
# Dot-sourcing this file defines Get-SkipLive and Format-SkipExclude without
# running a subcommand; stride-wait.ps1 does that, because a value printed
# through [Console]::Out cannot be captured with `& script.ps1`.
# Windows PowerShell 5.1 compatible.
#
# Gemini port (W3328, a port of stride W3323 and W3324): no reason for the
# dispatcher-mode dirty-tree check (stride W3325), since this port has no
# dispatcher mode, and no .stride.md walk for the project root: the root is
# GEMINI_PROJECT_DIR, else CLAUDE_PROJECT_DIR, else the working directory, the
# rule stride-wait.ps1 and stride-continuous.ps1 use, so the skip file always
# sits beside .continuous-mode.

$SkipProjectDir = $env:GEMINI_PROJECT_DIR
if (-not $SkipProjectDir) { $SkipProjectDir = $env:CLAUDE_PROJECT_DIR }
if (-not $SkipProjectDir) { $SkipProjectDir = (Get-Location).Path }
# (D603) A project folder can hold files someone else made, so no write to the
# plugin's state may follow a link out of it.

# The attributes of what is at $Path itself, a link (a dangling one too) never
# followed; -1 when nothing is there.
function Get-StridePathAttribute {
    param([string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    return [int](New-Object System.IO.FileInfo($full)).Attributes
}

function Test-StrideLink {
    param([string]$Path)
    $a = Get-StridePathAttribute -Path $Path
    return ($a -ne -1 -and ($a -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# Removes a link and leaves what it points at alone. Anything else stays.
function Remove-StrideLink {
    param([string]$Path)
    if (-not (Test-StrideLink -Path $Path)) { return }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    try { [System.IO.File]::Delete($full) } catch { }
    # Windows removes a link to a directory only as a directory.
    if (Test-StrideLink -Path $Path) { try { [System.IO.Directory]::Delete($full, $false) } catch { } }
}


# (D603) A .stride that is a link is never used: below a file, no path exists.
$SkipStrideDir = Join-Path $SkipProjectDir '.stride'
if (Test-StrideLink -Path $SkipStrideDir) {
    if ($env:OS -eq 'Windows_NT') { $SkipStrideDir = Join-Path $PSCommandPath '.stride' } else { $SkipStrideDir = '/dev/null/.stride' }
}
$SkipFile = Join-Path $SkipStrideDir '.session-skip'
$SkipUsage = 'usage: stride-skip-list.sh add <IDENTIFIER> <reason> [+seconds|epoch] | list | exclude | clear'
$SkipReasons = @('failed', 'review_blocked', 'abandoned', 'hook_blocked', 'not_implementable', 'claim_blocked', 'waiting_external')
$SkipMaxRecheck = 86400
$SkipMaxExclude = 50

function Exit-SkipLine {
    param([string]$Line, [int]$Code)
    [Console]::Out.WriteLine($Line)
    [Console]::Out.Flush()
    exit $Code
}

function Get-SkipSid {
    $sid = $env:GEMINI_SESSION_ID
    if (-not $sid) { $sid = $env:CLAUDE_SESSION_ID }
    if ($sid -and ($sid -cmatch '\A[A-Za-z0-9_-]+\z')) { return $sid }
    return 'unknown'
}

function Test-SkipIdent {
    param([string]$Value)
    return ($Value -cmatch '\A[A-Za-z]{1,10}[0-9]{1,10}\z')
}

function Test-SkipEpoch {
    param([string]$Value)
    return ($Value -cmatch '\A[0-9]{1,12}\z')
}

function Get-SkipNow {
    if ($env:STRIDE_SKIP_NOW -and (Test-SkipEpoch $env:STRIDE_SKIP_NOW)) { return [long]$env:STRIDE_SKIP_NOW }
    return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

# Get-SkipLive — the live entries, in the order they were added, as objects
# with Id, Reason and Recheck. Malformed lines are skipped, never repaired.
function Get-SkipLive {
    $out = @()
    if (-not (Test-Path -LiteralPath $SkipFile -PathType Leaf)) { return $out }
    try { $text = [IO.File]::ReadAllText($SkipFile) } catch { return $out }
    $me = Get-SkipSid
    $now = Get-SkipNow
    foreach ($raw in ($text -split "`n")) {
        $line = $raw.TrimEnd("`r")
        # Tabs are field separators; runs of them collapse, as bash's read does.
        $f = @($line -split "`t+" | Where-Object { $_ -ne '' })
        if ($f.Count -ne 5) { continue }
        # Ordinal, not -cne/-cnotcontains: those compare by culture and ignore
        # NUL, U+00AD, U+200B and U+FEFF, which bash's exact match rejects (W3324).
        if (-not [string]::Equals($f[0], $me, [StringComparison]::Ordinal)) { continue }
        if (-not (Test-SkipIdent $f[1])) { continue }
        if (-not (Test-SkipReason $f[2])) { continue }
        if (-not (Test-SkipEpoch $f[3]) -or -not (Test-SkipEpoch $f[4])) { continue }
        $recheck = [long]$f[3]
        if ($recheck -ne 0 -and $recheck -le $now) { continue }
        $out += New-Object PSObject -Property @{ Id = $f[1].ToUpperInvariant(); Reason = $f[2]; Recheck = $recheck }
    }
    return $out
}

# Format-SkipExclude — the 50 most recently added distinct live identifiers,
# comma-separated, or an empty string.
function Format-SkipExclude {
    $live = @(Get-SkipLive)
    $seen = @{}
    $kept = @()
    for ($i = $live.Count - 1; $i -ge 0; $i--) {
        $id = $live[$i].Id
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        if ($kept.Count -ge $SkipMaxExclude) { break }
        $kept = @($id) + $kept
    }
    return ($kept -join ',')
}

function Get-SkipDefaultRecheck {
    param([string]$Reason)
    if ($Reason -ceq 'waiting_external') { return '+3600' }
    if ($Reason -ceq 'claim_blocked') { return '+900' }
    return '0'
}

# One of the reason vocabulary, compared ordinally as bash's exact match does.
function Test-SkipReason {
    param([string]$Value)
    foreach ($r in $SkipReasons) { if ([string]::Equals($r, $Value, [StringComparison]::Ordinal)) { return $true } }
    return $false
}

function Invoke-SkipAdd {
    param([string]$Id, [string]$Reason, [string]$RecheckArg)
    # Validate before upper-casing (W3328): the invariant mapping turns U+0131
    # into I and U+017F into S, so a refused letter could pass afterwards.
    if (-not (Test-SkipIdent $Id)) { Exit-SkipLine -Line $SkipUsage -Code 2 }
    $Id = $Id.ToUpperInvariant()
    # Ordinal (W3328): -cnotcontains compares by culture and would accept a
    # reason carrying an ignorable code point such as U+00AD.
    if (-not (Test-SkipReason $Reason)) { Exit-SkipLine -Line $SkipUsage -Code 2 }
    if (-not $RecheckArg) { $RecheckArg = Get-SkipDefaultRecheck -Reason $Reason }
    $now = Get-SkipNow
    $recheck = $null
    # Ordinal (W3328): -ceq compares by culture and would read '0' padded with
    # an ignorable code point such as U+00AD as '0', a session-long skip.
    if ([string]::Equals($RecheckArg, '0', [StringComparison]::Ordinal)) {
        $recheck = [long]0
    } elseif ($RecheckArg.StartsWith('+')) {
        $n = $RecheckArg.Substring(1)
        if ((Test-SkipEpoch $n) -and [long]$n -ge 1 -and [long]$n -le $SkipMaxRecheck) { $recheck = $now + [long]$n }
    } elseif ((Test-SkipEpoch $RecheckArg) -and [long]$RecheckArg -gt $now -and [long]$RecheckArg -le ($now + $SkipMaxRecheck)) {
        $recheck = [long]$RecheckArg
    }
    if ($null -eq $recheck) { Exit-SkipLine -Line $SkipUsage -Code 2 }
    $line = (Get-SkipSid) + "`t" + $Id + "`t" + $Reason + "`t" + $recheck + "`t" + $now + "`n"
    try {
        if (-not (Test-Path -LiteralPath $SkipStrideDir -PathType Container)) {
            New-Item -ItemType Directory -Path $SkipStrideDir -Force -ErrorAction Stop | Out-Null
        }
        # (D603) A link in the file's place is removed, never appended through.
        Remove-StrideLink -Path $SkipFile
        if (Test-StrideLink -Path $SkipFile) { throw 'the skip file is a link' }
        # An exclusive open is the lock: a second writer gets an IOException
        # and retries, so two adds at once both land, each line whole.
        $bytes = (New-Object System.Text.UTF8Encoding $false).GetBytes($line)
        $written = $false
        for ($try = 0; $try -lt 100 -and -not $written; $try++) {
            try {
                $fs = New-Object IO.FileStream($SkipFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
                $written = $true
            } catch [System.IO.IOException] {
                Start-Sleep -Milliseconds 20
            }
        }
        if (-not $written) { throw 'the skip file stayed locked' }
    } catch {
        [Console]::Error.WriteLine("stride-skip-list: could not write .stride/.session-skip; $Id is not on the skip list")
        Exit-SkipLine -Line 'not added' -Code 0
    }
    Exit-SkipLine -Line 'added' -Code 0
}

if ($MyInvocation.InvocationName -ne '.') {
    $cmd = ''
    if ($args.Count -ge 1) { $cmd = [string]$args[0] }
    switch -CaseSensitive ($cmd) {
        'add' {
            if ($args.Count -ne 3 -and $args.Count -ne 4) { Exit-SkipLine -Line $SkipUsage -Code 2 }
            $rc = ''
            if ($args.Count -eq 4) { $rc = [string]$args[3] }
            Invoke-SkipAdd -Id ([string]$args[1]) -Reason ([string]$args[2]) -RecheckArg $rc
        }
        'list' {
            if ($args.Count -ne 1) { Exit-SkipLine -Line $SkipUsage -Code 2 }
            foreach ($e in @(Get-SkipLive)) { [Console]::Out.WriteLine($e.Id + ' ' + $e.Reason + ' ' + $e.Recheck) }
            [Console]::Out.Flush()
            exit 0
        }
        'exclude' {
            if ($args.Count -ne 1) { Exit-SkipLine -Line $SkipUsage -Code 2 }
            $x = Format-SkipExclude
            if ($x) { [Console]::Out.WriteLine($x) }
            [Console]::Out.Flush()
            exit 0
        }
        'clear' {
            if ($args.Count -ne 1) { Exit-SkipLine -Line $SkipUsage -Code 2 }
            # Never a directory (W3328): Remove-Item would prompt on stdout and,
            # given a newline, delete it recursively; bash's rm -f refuses it.
            if (-not (Test-Path -LiteralPath $SkipFile -PathType Container)) {
                Remove-Item -LiteralPath $SkipFile -Force -Confirm:$false -ErrorAction SilentlyContinue
            }
            # A file that is still there was not cleared (W3328).
            if (Test-Path -LiteralPath $SkipFile) {
                [Console]::Error.WriteLine('stride-skip-list: could not remove .stride/.session-skip')
                Exit-SkipLine -Line 'not cleared' -Code 0
            }
            Exit-SkipLine -Line 'cleared' -Code 0
        }
        default { Exit-SkipLine -Line $SkipUsage -Code 2 }
    }
}
