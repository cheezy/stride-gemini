# stride-continuous.ps1 — PowerShell twin of stride-continuous.sh. The
# session-scoped continuous-mode state file.
#
# Usage:
#   stride-continuous.ps1 on <command|words|env>
#   stride-continuous.ps1 status
#   stride-continuous.ps1 stop
#   stride-continuous.ps1 off
#
# Same subcommands, file, output lines and exit codes as
# hooks/stride-continuous.sh — see that file's header for the full contract
# table. In short: one line on stdout per call; `on`, `off` or `stopped`
# (exit 0), `usage: ...` (exit 2). .stride/.continuous-mode carries exactly
# {session_id, started_at, source}; STRIDE_CONTINUOUS=0 wins over everything;
# a file whose session_id is not the current one is treated as absent and
# removed; the session id is GEMINI_SESSION_ID when set, else
# CLAUDE_SESSION_ID, kept when it matches ^[A-Za-z0-9_-]+$, else the literal
# `unknown`. Gemini port (W3006): `stop` removes .stride/.loop-state.json
# instead of writing stride's halt record.
# Windows PowerShell 5.1 compatible.

$ErrorActionPreference = 'Continue'

$ProjectDir = $env:GEMINI_PROJECT_DIR
if (-not $ProjectDir) { $ProjectDir = $env:CLAUDE_PROJECT_DIR }
if (-not $ProjectDir) { $ProjectDir = (Get-Location).Path }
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

# Renames the finished temporary file $Tmp onto the state file $Dest. A link
# there is removed first: Move-Item would move INTO a linked directory. Throws
# when it cannot, so the caller's catch cleans up.
function Move-StrideStateFile {
    param([string]$Tmp, [string]$Dest)
    Remove-StrideLink -Path $Dest
    if ((Test-StrideLink -Path $Dest) -or (Test-Path -LiteralPath $Dest -PathType Container)) {
        throw 'the state path is not a file'
    }
    Move-Item -LiteralPath $Tmp -Destination $Dest -Force -ErrorAction Stop
}

# (D603) A .stride that is a link is never used: below a file, no path exists.
$StrideDir = Join-Path $ProjectDir '.stride'
if (Test-StrideLink -Path $StrideDir) {
    [Console]::Error.WriteLine('stride-continuous: .stride is a link, so it is not used')
    if ($env:OS -eq 'Windows_NT') { $StrideDir = Join-Path $PSCommandPath '.stride' } else { $StrideDir = '/dev/null/.stride' }
}
$ModeFile = Join-Path $StrideDir '.continuous-mode'
$StopFile = Join-Path $StrideDir '.continuous-stop'
$LoopStateFile = Join-Path $StrideDir '.loop-state.json'
$Usage = 'usage: stride-continuous.sh on <command|words|env> | status | stop | off'

function Exit-WithLine {
    param([string]$Line, [int]$Code)
    [Console]::Out.WriteLine($Line)
    [Console]::Out.Flush()
    exit $Code
}

function Test-Ident {
    param([string]$Value)
    return ($Value -cmatch '\A[A-Za-z0-9_-]+\z')
}

function Get-CurrentSid {
    $sid = $env:GEMINI_SESSION_ID
    if (-not $sid) { $sid = $env:CLAUDE_SESSION_ID }
    if ($sid -and (Test-Ident $sid)) { return $sid }
    return 'unknown'
}

function Test-ForcedOff {
    return ($env:STRIDE_CONTINUOUS -ceq '0')
}

function Remove-ModeFile {
    Remove-Item -LiteralPath $ModeFile -Force -ErrorAction SilentlyContinue
}

function Write-Atomic {
    param([string]$Path, [string]$Content)
    # (D603) A name nobody can have made a link of beforehand.
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($tmp, $Content + "`n", (New-Object System.Text.UTF8Encoding $false))
        Move-StrideStateFile -Tmp $tmp -Dest $Path
        return $true
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        return $false
    }
}

function Get-FileSid {
    if (-not (Test-Path -LiteralPath $ModeFile -PathType Leaf)) { return '' }
    try {
        $raw = [IO.File]::ReadAllText($ModeFile)
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return ''
    }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return '' }
    $prop = $obj.PSObject.Properties['session_id']
    if ($null -eq $prop -or $prop.Value -isnot [string]) { return '' }
    if (Test-Ident $prop.Value) { return $prop.Value }
    return ''
}

function Get-UtcStamp {
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

function Invoke-On {
    param([string]$Source)
    if ($Source -cnotmatch '\A(command|words|env)\z') { Exit-WithLine -Line $Usage -Code 2 }
    if (Test-ForcedOff) {
        Remove-ModeFile
        Exit-WithLine -Line 'off' -Code 0
    }
    try {
        New-Item -ItemType Directory -Path $StrideDir -Force -ErrorAction Stop | Out-Null
    } catch {
        Exit-WithLine -Line 'off' -Code 0
    }
    Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue
    $json = '{"session_id":"' + (Get-CurrentSid) + '","started_at":"' + (Get-UtcStamp) + '","source":"' + $Source + '"}'
    # A mode the file does not record is not on: the stop gate reads only the file.
    if (-not (Write-Atomic -Path $ModeFile -Content $json)) {
        [Console]::Error.WriteLine('stride-continuous: could not write .stride/.continuous-mode; continuous mode stays off')
        Exit-WithLine -Line 'off' -Code 0
    }
    Exit-WithLine -Line 'on' -Code 0
}

function Invoke-Status {
    if (Test-ForcedOff) {
        Remove-ModeFile
        Exit-WithLine -Line 'off' -Code 0
    }
    if (-not (Test-Path -LiteralPath $ModeFile -PathType Leaf)) { Exit-WithLine -Line 'off' -Code 0 }
    $sid = Get-FileSid
    if ($sid -and ($sid -ceq (Get-CurrentSid))) { Exit-WithLine -Line 'on' -Code 0 }
    Remove-ModeFile
    Exit-WithLine -Line 'off' -Code 0
}

function Invoke-Stop {
    Remove-ModeFile
    Remove-Item -LiteralPath $LoopStateFile -Force -ErrorAction SilentlyContinue
    Exit-WithLine -Line 'stopped' -Code 0
}

$cmd = ''
if ($args.Count -ge 1) { $cmd = [string]$args[0] }

switch -CaseSensitive ($cmd) {
    'on' {
        if ($args.Count -ne 2) { Exit-WithLine -Line $Usage -Code 2 }
        Invoke-On -Source ([string]$args[1])
    }
    'status' {
        if ($args.Count -ne 1) { Exit-WithLine -Line $Usage -Code 2 }
        Invoke-Status
    }
    'stop' {
        if ($args.Count -ne 1) { Exit-WithLine -Line $Usage -Code 2 }
        Invoke-Stop
    }
    'off' {
        if ($args.Count -ne 1) { Exit-WithLine -Line $Usage -Code 2 }
        Remove-ModeFile
        Exit-WithLine -Line 'off' -Code 0
    }
    default { Exit-WithLine -Line $Usage -Code 2 }
}
