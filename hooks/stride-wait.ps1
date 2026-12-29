# stride-wait.ps1 — PowerShell twin of stride-wait.sh. Wait for Stride work
# without spending model turns.
#
# Usage:
#   stride-wait.ps1 ready
#   stride-wait.ps1 review <task-id> <completed-at>
#
# Same modes, knobs, output lines and exit codes as hooks/stride-wait.sh — see
# that file's header for the full contract table. In short: one line on stdout
# per exit; `<IDENTIFIER>` / `no task yet` (ready), `approved` /
# `changes_requested` / `rejected` / `no decision yet` (review), `stopped` (0),
# `auth failed (<code>)` (3), `config missing` (4), `error (<code>)` (5),
# `usage: ...` (2).
#
# Ready mode sends the session's skip list the same way (W3328, a port of
# stride W3323): each poll re-reads it through stride-skip-list.ps1
# (dot-sourced) and appends exclude=<IDENTIFIERS> after wait= when it holds
# live entries; a 422 while exclude= was sent drops it for the rest of the
# run, and an answer naming any skipped identifier (the whole live list, not
# only the 50 exclude= carries) reads as "nothing yet".
#
# Ready mode long-polls the same way: wait=<N> (STRIDE_WAIT_LONG_POLL_S,
# default 50, 0 turns it off, clamped to the window), a timeout of N plus
# STRIDE_WAIT_MAX_TIME_S, and no sleep after a "nothing yet" answer that
# carried `x-stride-wait: 1` and was held for at least half of N.
#
# The token is read from .stride_auth.md as stride-hook.ps1 reads it and is
# passed in a -Headers hashtable, never on a command line. Requests use
# -MaximumRedirection 0 because Windows PowerShell 5.1 replays the
# Authorization header across redirects (see stride-stop-gate.ps1 AC7).
# Windows PowerShell 5.1 compatible.
#
# Gemini port (W3006): the default window is 90 s and the activation marker
# refresh is kept — see stride-wait.sh's header.

$ErrorActionPreference = 'Continue'

$ProjectDir = $env:GEMINI_PROJECT_DIR
if (-not $ProjectDir) { $ProjectDir = $env:CLAUDE_PROJECT_DIR }
if (-not $ProjectDir) { $ProjectDir = (Get-Location).Path }
$script:NoExclude = $false
. (Join-Path $PSScriptRoot 'stride-skip-list.ps1')
# The helper resolves its root by the same rule (GEMINI_PROJECT_DIR, else
# CLAUDE_PROJECT_DIR, else the working directory); pin its file to this
# script's root all the same, so the skip list always sits beside
# .continuous-mode.
# (D603) The helper points its folder below a file when .stride is a link.
$StrideDir = $SkipStrideDir
$SkipFile = Join-Path $StrideDir '.session-skip'
$StopFile = Join-Path $StrideDir '.continuous-stop'
$Marker = Join-Path $StrideDir '.orchestrator_active'
$Usage = 'usage: stride-wait.sh ready | review <task-id> <completed-at>'

function Exit-WithLine {
    param([string]$Line, [int]$Code)
    [Console]::Out.WriteLine($Line)
    [Console]::Out.Flush()
    exit $Code
}

function Get-Knob {
    param([string]$Value, [int]$Default)
    if (-not $Value) { return $Default }
    if ($Value -notmatch '\A[0-9]+\z') { Exit-WithLine -Line $Usage -Code 2 }
    if ($Value.Length -gt 9) { Exit-WithLine -Line $Usage -Code 2 }
    return [int]$Value
}

function Resolve-StrideApiUrl {
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    $url = ''
    if (Test-Path -LiteralPath $auth) {
        $line = Get-Content -LiteralPath $auth | Where-Object { $_ -match '\*\*API URL:\*\*' } | Select-Object -First 1
        if ($line -and $line -match '`https?://[^`]*|https?://[^`<>)"\s]+') { $url = $Matches[0].TrimStart('`') }
    }
    return $url
}

function Resolve-StrideApiToken {
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    $token = ''
    if (Test-Path -LiteralPath $auth) {
        $line = Get-Content -LiteralPath $auth | Where-Object { $_ -match '\*\*API Token:\*\*' } | Select-Object -First 1
        if ($line -and $line -match '`([^`]+)`') { $token = $Matches[1] }
    }
    return $token
}

# YYYYMMDDHHMMSS plus a 6-digit fraction (20 chars), or '' when the value is
# not a UTC timestamp. Equal-length digit strings compare ordinally.
function ConvertTo-NormalTimestamp {
    param([string]$Value)
    if (-not $Value) { return '' }
    $m = [regex]::Match($Value, '\A([0-9]{4})-([0-9]{2})-([0-9]{2})[T ]([0-9]{2}):([0-9]{2}):([0-9]{2})(\.([0-9]+))?(Z|\+00:00)?\z')
    if (-not $m.Success) { return '' }
    $base = ''
    for ($i = 1; $i -le 6; $i++) { $base += $m.Groups[$i].Value }
    $frac = $m.Groups[8].Value + '000000'
    return $base + $frac.Substring(0, 6)
}

# The string value of .data.$Key, or ''.
function Get-DataField {
    param([string]$Body, [string]$Key)
    if (-not $Body -or -not $Body.Trim()) { return '' }
    try {
        $obj = $Body | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return ''
    }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return '' }
    if ($obj.PSObject.Properties.Match('data').Count -eq 0) { return '' }
    $data = $obj.data
    if ($null -eq $data -or $data -isnot [System.Management.Automation.PSCustomObject]) { return '' }
    if ($data.PSObject.Properties.Match($Key).Count -eq 0) { return '' }
    $v = $data.$Key
    if ($v -is [string]) { return $v }
    # ConvertFrom-Json on PowerShell 7 turns an ISO string into a DateTime.
    # Only a value that carried an offset (Kind Local) is shifted; a naive or
    # Z-suffixed one is already UTC and is formatted as it stands.
    if ($v -is [datetime]) {
        if ($v.Kind -eq [DateTimeKind]::Local) { $v = $v.ToUniversalTime() }
        return $v.ToString('yyyy-MM-ddTHH:mm:ss.ffffff', [Globalization.CultureInfo]::InvariantCulture)
    }
    return ''
}

function Update-Marker {
    if (-not (Test-Path -LiteralPath $Marker) -or (Test-StrideLink -Path $Marker)) { return }
    try {
        $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $text = [IO.File]::ReadAllText($Marker)
        $new = [regex]::Replace($text, '"started_at"\s*:\s*"[^"]*"', ('"started_at":"' + $now + '"'))
        if ($new -eq $text -or $new.IndexOf('"started_at":"' + $now + '"') -lt 0) { return }
        $tmp = $Marker + '.' + [Guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($tmp, $new, (New-Object System.Text.UTF8Encoding $false))
        Move-Item -LiteralPath $tmp -Destination $Marker -Force
    } catch {
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# True when a response carries `x-stride-wait: 1` — the server's sign that it
# long-polls. Reads the three header shapes this script can meet: PowerShell
# 7's HttpResponseMessage headers (TryGetValues) on an error status, its
# string-array dictionary on success, and Windows PowerShell 5.1's string
# collections on either. Anything unreadable is "no header".
function Test-LongPollHeader {
    param($Response)
    if ($null -eq $Response) { return $false }
    $vals = @()
    try {
        $h = $Response.Headers
        if ($null -eq $h) { return $false }
        if ($h.PSObject.Methods.Match('TryGetValues').Count -gt 0) {
            $found = $null
            if ($h.TryGetValues('x-stride-wait', [ref]$found)) { $vals = @($found) }
        } else {
            $v = $h['x-stride-wait']
            if ($null -ne $v) { $vals = @($v) }
        }
    } catch {
        return $false
    }
    foreach ($v in $vals) {
        foreach ($part in ([string]$v -split ',')) { if ($part.Trim() -eq '1') { return $true } }
    }
    return $false
}

# Returns @{ Code = '<3 digits>' or '000'; Body = '<text>'; LongPolled = bool }.
# $TimeoutSec covers the long-poll wait as well as the request itself.
function Invoke-StrideGet {
    param([string]$Uri, [int]$TimeoutSec)
    $result = @{ Code = '000'; Body = ''; LongPolled = $false }
    try {
        $resp = Invoke-WebRequest -Uri $Uri -Method Get -Headers @{ Authorization = "Bearer $script:Token" } `
            -UserAgent 'curl/8.0 (stride-wait.ps1)' -UseBasicParsing -TimeoutSec $TimeoutSec `
            -MaximumRedirection 0 -ErrorAction Stop
        $result.Code = ([int]$resp.StatusCode).ToString()
        $result.LongPolled = Test-LongPollHeader -Response $resp
        $content = $resp.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        $result.Body = [string]$content
    } catch {
        # The usual long-poll answer is a 404, which Invoke-WebRequest throws
        # on, so the header has to be read from the exception's response.
        $code = 0
        try {
            if ($_.Exception.PSObject.Properties.Match('Response').Count -gt 0 -and
                $null -ne $_.Exception.Response) {
                $code = [int]$_.Exception.Response.StatusCode
                $result.LongPolled = Test-LongPollHeader -Response $_.Exception.Response
            }
        } catch {
            $code = 0
        }
        if ($code -gt 0) { $result.Code = $code.ToString() }
    }
    return $result
}

# --- arguments ---------------------------------------------------------------
$Mode = ''
if ($args.Count -ge 1) { $Mode = [string]$args[0] }
$Completed = ''
if ($Mode -eq 'ready') {
    if ($args.Count -ne 1) { Exit-WithLine -Line $Usage -Code 2 }
    $PathQ = '/api/tasks/next?response_view=slim'
    $TimeoutLine = 'no task yet'
} elseif ($Mode -eq 'review') {
    if ($args.Count -ne 3) { Exit-WithLine -Line $Usage -Code 2 }
    $TaskId = [string]$args[1]
    # \A..\z, not ^..$: in .NET '$' also matches before a trailing newline.
    if ($TaskId -cnotmatch '\A[A-Za-z0-9_-]+\z') { Exit-WithLine -Line $Usage -Code 2 }
    $Completed = ConvertTo-NormalTimestamp -Value ([string]$args[2])
    if (-not $Completed) { Exit-WithLine -Line $Usage -Code 2 }
    $PathQ = "/api/tasks/$TaskId" + '?fields=review_status,reviewed_at'
    $TimeoutLine = 'no decision yet'
} else {
    Exit-WithLine -Line $Usage -Code 2
}

$Window = Get-Knob -Value $env:STRIDE_WAIT_WINDOW_S -Default 90
$Interval = Get-Knob -Value $env:STRIDE_WAIT_INTERVAL_S -Default 60
$Jitter = Get-Knob -Value $env:STRIDE_WAIT_JITTER_S -Default 10
$script:MaxTime = Get-Knob -Value $env:STRIDE_WAIT_MAX_TIME_S -Default 15
$LongPoll = Get-Knob -Value $env:STRIDE_WAIT_LONG_POLL_S -Default 50
# The server takes wait=1..50 and answers anything else with a 422.
if ($Window -lt 1 -or $Window -gt 3600 -or $Interval -lt 1 -or $script:MaxTime -lt 1 -or $LongPoll -gt 50) {
    Exit-WithLine -Line $Usage -Code 2
}
if ($Mode -ne 'ready') { $LongPoll = 0 }

# --- configuration -----------------------------------------------------------
$Api = Resolve-StrideApiUrl
$Api = $Api.TrimEnd('/')
$script:Token = Resolve-StrideApiToken
$protoOk = $false
if ($Api -match '^https://.+') { $protoOk = $true }
elseif ($Api -cmatch '^http://(localhost|127\.0\.0\.1)(:[0-9]*)?$') { $protoOk = $true }
# (D603) The same rules as the hooks: a value with any other character is
# refused whole, never cut short to something else.
if ($Api -cnotmatch '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?\z') { $protoOk = $false }
if ($script:Token -cnotmatch '^[A-Za-z0-9._~+/=-]+\z') { $script:Token = '' }
if ($Api -like 'http://*' -and $PSVersionTable.PSVersion.Major -ge 6) {
    # (D603) PowerShell 7 sends even a request to this computer through a
    # proxy named in http_proxy; Windows PowerShell never does.
    [System.Net.Http.HttpClient]::DefaultProxy = New-Object System.Net.WebProxy
}
if (-not $script:Token -or -not $protoOk) { Exit-WithLine -Line 'config missing' -Code 4 }

# --- one poll: 'none' (nothing yet), 'transient' (back off); exits on a result
function Invoke-Poll {
    $path = $PathQ
    $timeout = $script:MaxTime
    $script:WaitS = 0
    if ($LongPoll -gt 0) {
        # Never ask the server to hold the request past the window.
        $w = $Window - [int][Math]::Floor($clock.Elapsed.TotalSeconds)
        if ($w -gt $LongPoll) { $w = $LongPoll }
        if ($w -lt 1) { $w = 1 }
        $script:WaitS = $w
        $path = $PathQ + '&wait=' + $w
        $timeout = $script:MaxTime + $w
    }
    $excl = ''
    if ($Mode -eq 'ready' -and -not $script:NoExclude -and (Test-Path -LiteralPath $SkipFile -PathType Leaf)) {
        $excl = [string](Format-SkipExclude)
        # Identifiers and commas only, or nothing: a stray value must never
        # reach the URL, where the server would answer it with a 422.
        if ($excl -cnotmatch '\A[A-Za-z0-9,]*\z') { $excl = '' }
        if ($excl) { $path = $path + '&exclude=' + $excl }
    }
    $r = Invoke-StrideGet -Uri ($Api + $path) -TimeoutSec $timeout
    $script:LastCode = $r.Code
    $script:LongPolled = $r.LongPolled
    $c = $r.Code
    if ($c -eq '000' -or $c -eq '429' -or $c -match '^5[0-9][0-9]$') { return 'transient' }
    if ($c -eq '401' -or $c -eq '403') { Exit-WithLine -Line "auth failed ($c)" -Code 3 }
    if ($c -eq '404') {
        if ($Mode -eq 'ready') { return 'none' }
        Exit-WithLine -Line "error ($c)" -Code 5
    }
    if ($c -eq '422' -and $excl) {
        $script:NoExclude = $true
        [Console]::Error.WriteLine('stride-wait: the server refused exclude (422); polling without it')
        return 'none'
    }
    if ($c -notmatch '^2[0-9][0-9]$') { Exit-WithLine -Line "error ($c)" -Code 5 }
    if ($Mode -eq 'ready') {
        $id = Get-DataField -Body $r.Body -Key 'identifier'
        if ($id -cmatch '\A[A-Za-z0-9_-]+\z') {
            # An older server ignores exclude=, and exclude= carries only the 50
            # most recent: check the whole live list, so a skipped task is never
            # printed before its recheck time.
            if (Test-Path -LiteralPath $SkipFile -PathType Leaf) {
                $up = $id.ToUpperInvariant()
                foreach ($e in @(Get-SkipLive)) { if ($e.Id -ceq $up) { return 'none' } }
            }
            Exit-WithLine -Line $id -Code 0
        }
        return 'none'
    }
    $status = Get-DataField -Body $r.Body -Key 'review_status'
    if (@('approved', 'changes_requested', 'rejected') -cnotcontains $status) { return 'none' }
    $at = ConvertTo-NormalTimestamp -Value (Get-DataField -Body $r.Body -Key 'reviewed_at')
    if (-not $at) { return 'none' }
    if ([string]::CompareOrdinal($at, $Completed) -gt 0) { Exit-WithLine -Line $status -Code 0 }
    return 'none'
}

# --- loop: first poll immediately, never sleep past the window ---------------
$clock = [Diagnostics.Stopwatch]::StartNew()
$fails = 0
while ($true) {
    if (Test-Path -LiteralPath $StopFile) { Exit-WithLine -Line 'stopped' -Code 0 }
    Update-Marker
    $pollStart = $clock.Elapsed.TotalSeconds
    $outcome = Invoke-Poll
    if ($outcome -eq 'none') {
        $fails = 0
        $delay = $Interval
        # The server held the request and found nothing: ask again at once. An
        # answer faster than half the wait keeps the interval, so a server or a
        # proxy that answers at once every time can never make this loop spin.
        $held = $clock.Elapsed.TotalSeconds - $pollStart
        # Only a poll that asked for a hold counts (see stride-wait.sh).
        if ($script:WaitS -gt 0 -and $script:LongPolled -and $held -ge [Math]::Floor(($script:WaitS + 1) / 2)) { $delay = 0 }
    } else {
        $fails++
        $step = $fails - 1
        if ($step -gt 3) { $step = 3 }
        $delay = $Interval * [int][Math]::Pow(2, $step)
        [Console]::Error.WriteLine("stride-wait: transient error ($script:LastCode), backing off ${delay}s")
    }
    $left = $Window - [int][Math]::Floor($clock.Elapsed.TotalSeconds)
    if ($left -le 0) { Exit-WithLine -Line $TimeoutLine -Code 0 }
    if ($Jitter -gt 0 -and $delay -gt 0) { $delay += Get-Random -Minimum 0 -Maximum ($Jitter + 1) }
    if ($delay -gt $left) { $delay = $left }
    while ($delay -gt 0) {
        if (Test-Path -LiteralPath $StopFile) { Exit-WithLine -Line 'stopped' -Code 0 }
        Start-Sleep -Seconds 1
        $delay--
    }
}
