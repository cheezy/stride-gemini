# stride-hook.ps1 — Bridges Gemini CLI hooks to Stride .stride.md hook execution
#
# PowerShell companion to stride-hook.sh for Windows compatibility.
# Called by Gemini CLI's BeforeTool/AfterTool hooks (configured in hooks.json).
# Receives hook JSON on stdin, determines if the shell command is a Stride API call,
# and if so, parses and executes the corresponding .stride.md section.
#
# IMPORTANT: Gemini CLI requires JSON-only stdout. All debug/progress output
# must go to stderr via Write-Host or [Console]::Error. Only the final
# structured JSON result goes to stdout via Write-Output.
#
# Usage: echo '{"tool_input":{"command":"curl ..."}}' | pwsh stride-hook.ps1 <pre|post>
#
# Exit codes:
#   0 — Success (or not a Stride API call)
#   2 — Hook command failed (blocks the tool call in BeforeTool context)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# (W2524) The RAW text of the proven claim's `data` object, kept for the
# attachment download that runs after the before_doing section, and when this
# hook started, so the download's deadline stays inside Gemini's 300 s
# AfterTool timeout however long the section ran. Assigned here because
# StrictMode makes reading an unassigned variable an error.
$script:AttachmentTaskText = $null
$script:HookStartUtc = [DateTime]::UtcNow
# (W3252, port of stride W3188) The claim's claim_id, kept as TASK_CLAIM_ID
# for the heartbeat. Set only inside the claim arm's proven-identity branch.
# Declared here because Set-StrictMode makes reading an unset variable an error.
$script:TaskClaimId = ''
# (W3333) The task id a claim proved, for the claim finished step event; set
# only beside TaskClaimId, in the proven branch.
$script:TaskOwnerId = ''

# --- Arguments and paths ---
$Phase = if ($args.Count -gt 0) { $args[0] } else { '' }
$ProjectDir = if ($env:GEMINI_PROJECT_DIR) { $env:GEMINI_PROJECT_DIR } elseif ($env:CLAUDE_PROJECT_DIR) { $env:CLAUDE_PROJECT_DIR } else { '.' }
$StrideMd = Join-Path $ProjectDir '.stride.md'
$EnvCache = Join-Path $ProjectDir '.stride-env-cache'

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

# True while .stride may be used: a real directory, or absent. A link, or
# anything else of that name, is never used, and nothing is then recorded.
function Test-StrideDirOk {
    $a = Get-StridePathAttribute -Path (Join-Path $ProjectDir '.stride')
    if ($a -eq -1) { return $true }
    return (($a -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0 -and
        ($a -band [int][System.IO.FileAttributes]::Directory) -ne 0)
}

# The state directory. While .stride is not used this names a place below a
# file, where no path can exist: every read finds nothing, every write fails.
function Get-StrideDir {
    if (Test-StrideDirOk) { return (Join-Path $ProjectDir '.stride') }
    if ($env:OS -eq 'Windows_NT') { return (Join-Path $PSCommandPath '.stride') }
    return '/dev/null/.stride'
}

# Writes $Text to the state file $Dest through a temporary file and a rename, as
# UTF-8 with no byte-order mark. -Append adds to it only while it is a regular
# file; anything else is replaced, never written through. $false when it cannot.
function Write-StrideStateFile {
    param([string]$Dest, [string]$Text, [switch]$Append)
    $tmp = $null
    try {
        $dir = Get-StrideDir
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        }
        # Absolute: .NET resolves a relative path against another directory.
        $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
        if ($Append -and (Test-Path -LiteralPath $full -PathType Leaf) -and -not (Test-StrideLink -Path $full)) {
            [System.IO.File]::AppendAllText($full, $Text)
            return $true
        }
        $tmp = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
            (Join-Path $dir ('state.' + [guid]::NewGuid().ToString('N'))))
        [System.IO.File]::WriteAllText($tmp, $Text)
        Move-StrideStateFile -Tmp $tmp -Dest $full
        return $true
    } catch {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

# Creates the empty state file $Path, only where nothing exists: $false when
# something does. The link test is for Windows, where CreateNew follows a link to
# nothing and makes the file it points at.
function New-StrideStateFile {
    param([string]$Path)
    if (Test-StrideLink -Path $Path) { return $false }
    try {
        [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write).Dispose()
        return $true
    } catch { return $false }
}

# The bash twin's stride_agent_links_clear: before every Bash command, removes the
# links in .stride, whatever their names, and those one folder down, since the
# skills' own commands write there with a plain > or tee. Real files stay.
# attachments is left alone: a download through a link there is refused below.
function Clear-StrideAgentLinks {
    param([string]$Dir, [int]$Depth = 2)
    foreach ($n in @([IO.Directory]::GetFileSystemEntries($Dir))) {
        if ($Depth -eq 2 -and [IO.Path]::GetFileName($n) -ceq 'attachments') { continue }
        if (Test-StrideLink -Path $n) { Remove-StrideLink -Path $n }
        elseif ($Depth -gt 1 -and [IO.Directory]::Exists($n)) { Clear-StrideAgentLinks -Dir $n -Depth ($Depth - 1) }
    }
}
if ($Phase -ceq 'pre' -and (Test-StrideDirOk) -and
    (Test-Path -LiteralPath (Join-Path $ProjectDir '.stride') -PathType Container)) {
    try { Clear-StrideAgentLinks -Dir (Get-StrideDir) } catch { }
}
# A cache that is a link would be read through it, and the text of the file it
# points at, such as the credentials, copied into the project.
if (($Phase -ceq 'pre' -or $Phase -ceq 'post') -and (Test-StrideLink -Path $EnvCache)) { Remove-StrideLink -Path $EnvCache }

# (W2144) The loop-state record the Stop/AfterAgent gate reads. THE HOOK writes
# this, never the agent: an agent-written marker is exactly as skippable as the
# instruction it replaces. Path is identical to the bash half and to the Claude
# Code original (W2123) - all three must interoperate on one path.
$LoopStateFile = Join-Path (Get-StrideDir) '.loop-state.json'
# (D603) The claim's cache lines while .stride is not used and none is written.
$script:ClaimCacheLines = $null

# (W1519) Keys the server supplied with an empty value. SetEnvironmentVariable
# with '' DELETES the Process env var, so Invoke-StrideSection re-adds these to
# each bash child's env block to honor the defined-but-empty contract (a
# server-omitted GOAL_* must be visible as empty, never trigger set -u aborts).
$StrideEmptyEnvKeys = @()

# (W1457) Record the set of paths already modified or untracked at claim time,
# each with its current blob hash, so Invoke-ChangedFilesUpload can exclude
# changes that predate the claim. Persisted on disk (claim and completion can
# happen in different sessions), cleaned up with the other hook artifacts.
# Best-effort: failure leaves an absent baseline, which the filter treats as
# "no exclusion".
function Write-DirtyBaseline {
    param([string]$BaseRef)
    $blFile = Join-Path $ProjectDir '.stride-dirty-baseline'
    Remove-Item -Force $blFile -ErrorAction SilentlyContinue
    if (-not $BaseRef) { return }
    try {
        $tracked = @(& git -C $ProjectDir diff --name-only $BaseRef 2>$null)
        if ($LASTEXITCODE -ne 0) { $tracked = @() }
        $untracked = @(& git -C $ProjectDir ls-files --others --exclude-standard 2>$null)
        if ($LASTEXITCODE -ne 0) { $untracked = @() }
        $paths = @(($tracked + $untracked) | Where-Object { $_ } | Select-Object -Unique)
        if ($paths.Count -eq 0) { return }
        $lines = @()
        foreach ($p in $paths) {
            $full = Join-Path $ProjectDir $p
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $h = (& git -C $ProjectDir hash-object -- $p 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or -not $h) { $h = 'unhashable' }
            } else {
                $h = 'absent'
            }
            $lines += "$h $p"
        }
        $null = Write-StrideStateFile -Dest $blFile -Text (($lines -join "`n") + "`n")
    } catch {
        # Best-effort — an absent baseline just means no exclusion.
    }
}

# (W1457) Load the dirty baseline as a path->hash map; $null when absent.
function Read-DirtyBaseline {
    $blFile = Join-Path $ProjectDir '.stride-dirty-baseline'
    if (-not (Test-Path -LiteralPath $blFile -PathType Leaf)) { return $null }
    $map = @{}
    try {
        foreach ($line in Get-Content -Path $blFile -Encoding UTF8) {
            if ($line -match '^(\S+) (.+)$') { $map[$Matches[2]] = $Matches[1] }
        }
    } catch {
        return $null
    }
    if ($map.Count -eq 0) { return $null }
    return $map
}

# --- (W3252) Heartbeat-only path, a port of stride W3188 and W3189 ----------
# Mirror of the block of the same name in stride-hook.sh, which carries the
# full rationale. hooks.json runs `stride-hook.sh heartbeat` before every tool
# call and `stride-hook.sh heartbeat-post` after it (W3189); on native Windows
# that execs this script with the same phase.
#
# THIS PATH NEVER READS STDIN: it is dispatched here, above the StreamReader
# that reads the hook input, and nothing below opens standard input. The tool
# input can hold a token.
#
# The post runs in a child process (`heartbeat-send <task id> <claim id>`) so
# the tool call never waits for it. The child re-reads the token from
# .stride_auth.md itself, so no secret ever rides in a command line. Its request
# matches the bash twin's byte for byte: method, path, Content-Type, User-Agent,
# Authorization and body.

# (W3333, a port of stride W3273) The workflow_steps reason_code values a
# skipped step event may carry: the server's WorkflowSteps.skip_reason_codes/0.
$script:StrideStepReasonCodes = @('decision_matrix_skip', 'ran_inline', 'hook_body_empty',
                                  'subsumed_by_task_spec', 'folded_into_prior_step', 'matrix_deviation')
# (W3280) Hook outcome state for this hook run: the bash twin's
# STRIDE_ACTIVITY_DOWN, STRIDE_REVIEW_HELD_TID and STRIDE_OUTCOME_*.
$script:StrideActivityDown = $false
# The time this hook run's foreground activity posts took together, which
# share one 2-second budget (Invoke-StrideStepPost), and the last post's time.
$script:StrideActivitySpentMs = 0
$script:StrideLastPostMs = 0
# (W3378) The HTTP status of the last activity post, 000 when it got no answer;
# only the waiting signal's worker reads it.
$script:StrideLastPostCode = ''
$script:StrideReviewHeldTid = ''
$script:StrideOutcome = $null
$script:StrideHeartbeatInterval = 60
$script:StrideHeartbeatUa = 'curl/8.0 (stride-heartbeat)'
# (W3189) The fixed stop text, ASCII on purpose (no BOM here, so Windows
# PowerShell 5.1 would misread an em dash); byte-identical to the bash twin.
$script:StrideStopNotice = 'this task is no longer yours - stop and run the next-task step'

# True when STRIDE_LIVE_REPORTING is 0, false, off or no, in any case.
function Test-StrideLiveReportingEnvOff {
    $v = [string]$env:STRIDE_LIVE_REPORTING
    return ($v -in @('0', 'false', 'off', 'no'))
}

# True when .stride.md holds a `live_reporting: off` line (or false, no, 0)
# outside a ``` fence.
function Test-StrideLiveReportingFileOff {
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return $false }
    $fence = $false
    foreach ($l in [IO.File]::ReadAllLines($StrideMd)) {
        if ($l -match '^[ \t]*```') { $fence = -not $fence; continue }
        if ((-not $fence) -and ($l -imatch '^live_reporting:[ \t]*(off|false|no|0)[ \t]*\z')) { return $true }
    }
    return $false
}

# TASK_ID, TASK_CLAIM_ID and AGENT_NAME from the env cache, read the same
# quote-aware way the bash twin reads them: a record starts only outside
# quotes, so a forged line inside a multi-line description is skipped, and only
# single-line values with no embedded quote are taken. The last record wins.
function Read-HeartbeatCache {
    $r = @{ TaskId = ''; ClaimId = ''; Agent = '' }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $r }
    $text = [IO.File]::ReadAllText($EnvCache, [Text.Encoding]::GetEncoding(28591))
    $inq = $false
    $esc = $false
    foreach ($line in ($text -split "`n")) {
        if (-not $inq) {
            foreach ($k in @('TASK_ID', 'TASK_CLAIM_ID', 'AGENT_NAME')) {
                if (-not $line.StartsWith("$k=", [StringComparison]::Ordinal)) { continue }
                $v = $line.Substring($k.Length + 1)
                if ($v.EndsWith("`r")) { $v = $v.Substring(0, $v.Length - 1) }
                $val = ''
                if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) {
                    $inner = $v.Substring(1, $v.Length - 2)
                    if ($inner.IndexOf("'") -lt 0) { $val = $inner }
                }
                switch ($k) {
                    'TASK_ID' { $r.TaskId = $val }
                    'TASK_CLAIM_ID' { $r.ClaimId = $val }
                    'AGENT_NAME' { $r.Agent = $val }
                }
            }
        }
        foreach ($ch in $line.ToCharArray()) {
            if ($inq) { if ($ch -eq [char]39) { $inq = $false } }
            elseif ($esc) { $esc = $false }
            elseif ($ch -eq [char]92) { $esc = $true }
            elseif ($ch -eq [char]39) { $inq = $true }
        }
    }
    return $r
}

# True when a heartbeat is due: the stamp is missing, unreadable, not a number,
# more than 60 seconds old, or in the future.
function Test-HeartbeatDue {
    param([string]$Stamp, [long]$Now)
    if (-not (Test-Path -LiteralPath $Stamp -PathType Leaf)) { return $true }
    $last = ''
    try { $last = ([IO.File]::ReadAllText($Stamp) -split "`n")[0] } catch { return $true }
    if ($last.EndsWith("`r")) { $last = $last.Substring(0, $last.Length - 1) }
    if ($last -notmatch '^[0-9]{1,12}\z') { return $true }
    $age = $Now - [long]$last
    return (($age -gt $script:StrideHeartbeatInterval) -or ($age -lt 0))
}

# The plugin version from gemini-extension.json at the extension root (one level above hooks/), or ''.
function Get-StridePluginVersion {
    try {
        $manifest = Join-Path (Join-Path (Split-Path -Parent $PSCommandPath) '..') 'gemini-extension.json'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { return '' }
        foreach ($l in [IO.File]::ReadAllLines($manifest)) {
            if ($l -match '^\s*"version"\s*:\s*"([^"]*)"') {
                $v = $Matches[1]
                if ($v -cmatch '^[0-9A-Za-z.+-]{1,40}\z') { return $v }
                return ''
            }
        }
    } catch { }
    return ''
}

# The request body, built by hand in the bash twin's fixed key order.
# (W3273) -Events, optional, is the events list without its brackets, for a
# step event; the heartbeat passes none and its bytes are unchanged.
function New-HeartbeatBody {
    param([string]$ClaimId, [string]$Agent, [string]$Version, [string]$Events = '')
    if (-not $Events) { $Events = '{"step":"heartbeat"}' }
    $b = '{"claim_id":' + $ClaimId
    if ($Agent -cmatch '^[A-Za-z0-9 ._:()/+-]{1,255}\z') { $b += ',"agent_name":"' + $Agent + '"' }
    $b += ',"events":[' + $Events + ']'
    if ($Version) { $b += ',"client":{"plugin":"stride-gemini","version":"' + $Version + '"}' }
    return ($b + '}')
}

# The production API URL and token from .stride_auth.md and nothing else: no
# fallback to the tool input, whose text a project can shape. Every request this
# script makes takes them from here (D603), and a caller that gets an empty Url
# or Token sends nothing. Validated so a CR or LF never reaches a header.
function Read-HeartbeatAuth {
    $r = @{ Url = ''; Token = '' }
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    if (-not (Test-Path -LiteralPath $auth -PathType Leaf)) { return $r }
    $url = ''
    $tok = ''
    foreach ($l in [IO.File]::ReadAllLines($auth)) {
        if (-not $url -and $l -match '\*\*API URL:\*\*' -and $l -match '`https?://[^`]*|https?://[^`<>)"\s]+') { $url = $Matches[0].TrimStart('`') }
        if (-not $tok -and $l -match '\*\*API Token:\*\*' -and $l -match '`([^`]+)`') { $tok = $Matches[1] }
    }
    if ($url.EndsWith('/')) { $url = $url.Substring(0, $url.Length - 1) }
    # Plain http only to a loopback API: the token rides in every heartbeat, so
    # it never crosses a network in clear. The host is anchored exactly, as the
    # attachment fetch anchors it, with an optional port and path; a prefix
    # match would admit a DNS name such as 127.0.0.1.example.com.
    if (($url -cmatch '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?\z') -and
        (($url -cmatch '^https://') -or ($url -cmatch '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?(/[A-Za-z0-9._/-]*)?\z'))) { $r.Url = $url }
    if ($tok -cmatch '^[A-Za-z0-9._~+/=-]+\z') { $r.Token = $tok }
    if ($r.Url -like 'http://*' -and $PSVersionTable.PSVersion.Major -ge 6) {
        # (D603) PowerShell 7 sends even a request to this computer through a
        # proxy named in http_proxy; Windows PowerShell never does.
        [System.Net.Http.HttpClient]::DefaultProxy = New-Object System.Net.WebProxy
    }
    return $r
}

# One line to .stride/heartbeat.log, rotated once past 64 KiB. Fixed fields
# only: never the token, a header or a response body.
function Write-HeartbeatLog {
    param([string]$Line)
    try {
        $dir = Get-StrideDir
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $log = Join-Path $dir 'heartbeat.log'
        if ((Test-Path -LiteralPath $log -PathType Leaf) -and ((Get-Item -LiteralPath $log).Length -gt 65536)) {
            Move-StrideStateFile -Tmp $log -Dest "$log.1"
        }
        $ts = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $null = Write-StrideStateFile -Dest $log -Text "$ts $Line`n" -Append
    } catch { }
}

# (W3189) True for the 409 codes that mean this agent no longer holds the
# claim. Any other 409 still stops the heartbeat, with no notice.
function Test-HeartbeatStopCode {
    param([string]$Code)
    return ($Code -cin @('claim_released', 'claim_expired', 'not_claim_holder'))
}

# (W3189) Leaves .stride/.heartbeat-notice holding "tid:cid code", written to a
# temp file and moved so a reader never sees half a line.
function Write-HeartbeatNotice {
    param([string]$TaskId, [string]$ClaimId, [string]$Code)
    $dir = Get-StrideDir
    $null = Write-StrideStateFile -Dest (Join-Path $dir '.heartbeat-notice') -Text "${TaskId}:${ClaimId} $Code`n"
}

# (W3189) The one line the PostToolUse heartbeat prints for a stop notice: exit
# 0 with additionalContext for the model and systemMessage for the user. No
# decision or continue key, so the tool call is never blocked.
function Get-HeartbeatStopJson {
    return ('{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"' + $script:StrideStopNotice +
        '"},"systemMessage":"' + $script:StrideStopNotice + '"}')
}

# (W3189) Hands a pending stop notice to the agent exactly once. Claimed by a
# rename, so of two racing heartbeats only one prints; printed only while the
# env cache still names the same task:claim pair, else dropped. Runs before the
# due check and whatever STRIDE_LIVE_REPORTING says.
function Invoke-HeartbeatNoticeDelivery {
    $dir = Get-StrideDir
    $notice = Join-Path $dir '.heartbeat-notice'
    if (-not (Test-Path -LiteralPath $notice -PathType Leaf)) { return }
    $taken = Join-Path $dir ('.heartbeat-notice-taken.' + $PID)
    try { [IO.File]::Move($notice, $taken) } catch { return }
    $line = ''
    try { $line = ([IO.File]::ReadAllText($taken) -split "`n")[0] } catch { }
    Remove-Item -Force -LiteralPath $taken -ErrorAction SilentlyContinue
    if ($line.EndsWith("`r")) { $line = $line.Substring(0, $line.Length - 1) }
    $pair = ($line -split ' ', 2)[0]
    $c = Read-HeartbeatCache
    if (-not $c.TaskId -or -not $c.ClaimId) { return }
    if ($pair -cne ($c.TaskId + ':' + $c.ClaimId)) { return }
    [Console]::Out.Write((Get-HeartbeatStopJson) + "`n")
    [Console]::Out.Flush()
}

# The post, run in the `heartbeat-send` child. Always returns; never throws.
function Send-StrideHeartbeat {
    param([string]$TaskId, [string]$ClaimId)
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $cache = Read-HeartbeatCache
    $body = New-HeartbeatBody -ClaimId $ClaimId -Agent $cache.Agent -Version (Get-StridePluginVersion)
    Invoke-StrideActivityPost -TaskId $TaskId -ClaimId $ClaimId -Body $body -Url $auth.Url -Token $auth.Token
}

# (W3273) One activity request and its answer, shared by the heartbeat and the
# step events: the bash twin's stride_heartbeat_send. -Label, optional, is the
# step a step event reports (claim or complete): its log lines name it, and an
# accepted step post also refreshes the heartbeat stamp. Never throws.
# (W3280) -NoNotice: a 409 stops the pair as usual but leaves no stop notice,
# for a before_review post after a completion. A post that got no answer sets
# $script:StrideActivityDown, so the rest of this hook run posts no more steps.
# -TimeoutSec is the request's limit (2 unless Invoke-StrideStepPost lowers it),
# and $script:StrideLastPostMs the time the request took.
function Invoke-StrideActivityPost {
    param([string]$TaskId, [string]$ClaimId, [string]$Body, [string]$Url, [string]$Token, [string]$Label = '',
        [switch]$NoNotice, [int]$TimeoutSec = 2)
    $dir = Get-StrideDir
    $who = if ($Label) { "task=$TaskId step=$Label" } else { "task=$TaskId" }
    $code = '000'
    $text = ''
    $transport = ''
    if ($TimeoutSec -lt 1 -or $TimeoutSec -gt 2) { $TimeoutSec = 2 }
    $script:StrideLastPostMs = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = Invoke-WebRequest -Uri ($Url + '/api/tasks/' + $TaskId + '/activity') -Method Post `
            -Headers @{ Authorization = 'Bearer ' + $Token } -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -UserAgent $script:StrideHeartbeatUa `
            -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0 -ErrorAction Stop
        $code = ([int]$resp.StatusCode).ToString()
        $content = $resp.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        $text = [string]$content
    } catch {
        $ex = $_.Exception
        $hasResponse = $false
        try {
            if ($ex.PSObject.Properties.Match('Response').Count -gt 0 -and $null -ne $ex.Response) {
                $code = ([int]$ex.Response.StatusCode).ToString()
                $hasResponse = $true
            }
        } catch { }
        if ($hasResponse) {
            try {
                if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                    $text = [string]$_.ErrorDetails.Message
                } elseif ($ex.Response -is [System.Net.WebResponse]) {
                    $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
                    $text = $reader.ReadToEnd()
                }
            } catch { }
        } else {
            $msg = [string]$ex.Message
            $transport = if ($msg -match '(?i)time(d)?[ -]?out|canceled|cancelled') { 'timeout' } else { 'transport' }
        }
    }
    $sw.Stop()
    $script:StrideLastPostMs = [long]$sw.ElapsedMilliseconds
    $script:StrideLastPostCode = $code
    if ($code -eq '000') { $script:StrideActivityDown = $true }
    $err = ''
    if ($text -match '"error"\s*:\s*"([a-z_]{1,40})"') { $err = $Matches[1] }
    if ($code -match '^2[0-9][0-9]\z') {
        Remove-Item -Force -LiteralPath (Join-Path $dir '.heartbeat-404') -ErrorAction SilentlyContinue
        if ($text -notmatch '"directive"\s*:\s*null') { Write-HeartbeatLog "$who http=$code directive_ignored" }
        if ($Label) {
            $null = Write-HeartbeatStamp -Stamp (Join-Path $dir '.heartbeat-last') -Value ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        }
    } elseif ($code -eq '404') {
        $marker = Join-Path $dir '.heartbeat-404'
        # Test-Path calls a link to nothing an existing file.
        if (-not (Test-Path -LiteralPath $marker) -or (Test-StrideLink -Path $marker)) {
            $null = Write-StrideStateFile -Dest $marker -Text ''
            $e404 = if ($err) { $err } else { 'not_found' }
            Write-HeartbeatLog "$who http=404 error=$e404 (logged once)"
        }
    } elseif ($code -eq '409') {
        # (W3189) The three claim-gone codes also leave a stop notice.
        if ((-not $NoNotice) -and (Test-HeartbeatStopCode -Code $err)) { Write-HeartbeatNotice -TaskId $TaskId -ClaimId $ClaimId -Code $err }
        $null = Write-StrideStateFile -Dest (Join-Path $dir '.heartbeat-stopped') -Text "${TaskId}:${ClaimId}`n"
        $e409 = if ($err) { $err } else { 'conflict' }
        Write-HeartbeatLog "$who http=409 error=$e409 stopped"
    } elseif ($transport) {
        Write-HeartbeatLog "$who http=000 error=$transport"
    } else {
        $suffix = if ($err) { " error=$err" } else { '' }
        Write-HeartbeatLog "$who http=$code$suffix"
    }
}

# (W3261) SHA-256 of a string (UTF-8) as 64 lowercase hex characters.
function Get-StrideSha256Hex {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text))
    } finally { $sha.Dispose() }
    return (($bytes | ForEach-Object { '{0:x2}' -f $_ }) -join '')
}

# (W3261) True when a runtime session id is safe to hash: 1 to 64 characters
# of [A-Za-z0-9_.:-], the loop-state charset.
function Test-StrideSessionIdOk {
    param([string]$Id)
    return ($Id -cmatch '^[A-Za-z0-9_.:-]{1,64}\z')
}

# (W3261) The session key: the SHA-256 hex of the runtime session id, never the
# id itself. GEMINI_SESSION_ID (else CLAUDE_SESSION_ID) wins; else the hash the
# stdin-reading shell-tool path left in .stride/.session-key. This path never
# reads the hook input.
function Get-StrideSessionKey {
    $key = ''
    $envId = [string]$env:GEMINI_SESSION_ID
    if (-not $envId) { $envId = [string]$env:CLAUDE_SESSION_ID }
    if (Test-StrideSessionIdOk -Id $envId) {
        $key = Get-StrideSha256Hex -Text $envId
    } else {
        $file = Join-Path (Get-StrideDir) '.session-key'
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            try { $key = ([IO.File]::ReadAllText($file) -split "`n")[0] } catch { $key = '' }
            if ($key.EndsWith("`r")) { $key = $key.Substring(0, $key.Length - 1) }
        }
    }
    if ($key -cmatch '^[0-9a-f]{64}\z') { return $key }
    return ''
}

# (W3264, a port of stride W3261) Writes the SHA-256 hex of this session's id
# to .stride/.session-key, so the heartbeat path (which never reads stdin) can
# send the session signal. Only session_id is read from the hook input, which
# also carries the tool input; agent_id is never read, so a subagent keeps its
# parent's key. GEMINI_SESSION_ID and then CLAUDE_SESSION_ID are fallbacks, in
# the bash twin's order. Only the hash is stored, only in a Stride project and
# never through a symlinked .stride/ or key file. Best-effort and silent.
# Defined here, above the stdin read that calls it: a PowerShell script can
# only call a function it has already defined.
function Write-StrideSessionKey {
    param([string]$InputJson)
    if (-not (Test-Path -LiteralPath (Join-Path $ProjectDir '.stride.md') -PathType Leaf)) { return }
    $dir = Get-StrideDir
    $file = Join-Path $dir '.session-key'
    foreach ($p in @($dir, $file)) {
        $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    }
    $sid = ''
    try {
        $parsed = $InputJson | ConvertFrom-Json
        if ($parsed -and $parsed.PSObject.Properties.Name -contains 'session_id') { $sid = [string]$parsed.session_id }
    } catch { $sid = '' }
    if (-not $sid) { $sid = [string]$env:GEMINI_SESSION_ID }
    if (-not $sid) { $sid = [string]$env:CLAUDE_SESSION_ID }
    if (-not (Test-StrideSessionIdOk -Id $sid)) { return }
    $key = Get-StrideSha256Hex -Text $sid
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $old = ''
        try { $old = ([IO.File]::ReadAllText($file) -split "`n")[0] } catch { }
        if ($old -ceq $key) { return }
    }
    $tmp = $file + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, "$key`n")
        Move-StrideStateFile -Tmp $tmp -Dest $file
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}

# (W3261) The session-signal body, built by hand in the bash twin's key order.
function New-SessionSignalBody {
    param([string]$Key, [string]$Agent, [string]$Activity, [string]$Version)
    $b = '{"session_key":"' + $Key + '"'
    if ($Agent -cmatch '^[A-Za-z0-9 ._:()/+-]{1,255}\z') { $b += ',"agent_name":"' + $Agent + '"' }
    if ($Activity -ceq 'after_review' -or $Activity -ceq 'after_goal') { $b += ',"activity":"' + $Activity + '"' }
    if ($Version) { $b += ',"client":{"plugin":"stride-gemini","version":"' + $Version + '"}' }
    return ($b + '}')
}

# (W3261) The child half of the session signal. It never writes a stop notice
# and never stops anything: a session has no claim to lose.
function Send-StrideSessionSignal {
    param([string]$Key, [string]$Activity)
    if ($Key -cnotmatch '^[0-9a-f]{64}\z') { return }
    if ($Activity -cne 'after_review' -and $Activity -cne 'after_goal') { $Activity = '' }
    $dir = Get-StrideDir
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $cache = Read-HeartbeatCache
    $body = New-SessionSignalBody -Key $Key -Agent $cache.Agent -Activity $Activity -Version (Get-StridePluginVersion)
    $code = '000'
    $text = ''
    $transport = ''
    try {
        $resp = Invoke-WebRequest -Uri ($auth.Url + '/api/agent_sessions/signal') -Method Post `
            -Headers @{ Authorization = 'Bearer ' + $auth.Token } -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -UserAgent $script:StrideHeartbeatUa `
            -UseBasicParsing -TimeoutSec 2 -MaximumRedirection 0 -ErrorAction Stop
        $code = ([int]$resp.StatusCode).ToString()
        $content = $resp.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        $text = [string]$content
    } catch {
        $ex = $_.Exception
        $hasResponse = $false
        try {
            if ($ex.PSObject.Properties.Match('Response').Count -gt 0 -and $null -ne $ex.Response) {
                $code = ([int]$ex.Response.StatusCode).ToString()
                $hasResponse = $true
            }
        } catch { }
        if ($hasResponse) {
            try {
                if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                    $text = [string]$_.ErrorDetails.Message
                } elseif ($ex.Response -is [System.Net.WebResponse]) {
                    $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
                    $text = $reader.ReadToEnd()
                }
            } catch { }
        } else {
            $msg = [string]$ex.Message
            $transport = if ($msg -match '(?i)time(d)?[ -]?out|canceled|cancelled') { 'timeout' } else { 'transport' }
        }
    }
    $err = ''
    if ($text -match '"error"\s*:\s*"([a-z_]{1,40})"') { $err = $Matches[1] }
    if ($code -match '^2[0-9][0-9]\z') {
        Remove-Item -Force -LiteralPath (Join-Path $dir '.session-signal-404') -ErrorAction SilentlyContinue
        if ($text -notmatch '"directive"\s*:\s*null') { Write-HeartbeatLog "signal http=$code directive_ignored" }
    } elseif ($code -eq '404') {
        $marker = Join-Path $dir '.session-signal-404'
        if (-not (Test-Path -LiteralPath $marker)) {
            # Through a temp file and a rename, so a planted symlink is replaced.
            try { $null = Write-HeartbeatStamp -Stamp $marker -Value 1 } catch { }
            $e404 = if ($err) { $err } else { 'not_found' }
            Write-HeartbeatLog "signal http=404 error=$e404 (logged once)"
        }
    } elseif ($transport) {
        Write-HeartbeatLog "signal http=000 error=$transport"
    } else {
        $suffix = if ($err) { " error=$err" } else { '' }
        Write-HeartbeatLog "signal http=$code$suffix"
    }
}

# (W3261) Writes $Value to the stamp file through a temp file and a rename;
# $false when it cannot, so the caller sends nothing.
function Write-HeartbeatStamp {
    param([string]$Stamp, [long]$Value)
    $dir = Split-Path -Parent $Stamp
    $tmp = $Stamp + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, "$Value`n")
        Move-StrideStateFile -Tmp $tmp -Dest $Stamp
        return $true
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return $false
    }
}

# (W3261) Starts this script again as a detached child running $ChildArgs.
# (W3273) -Name names its output files, so a step child started beside a
# heartbeat child never shares them.
function Start-HeartbeatChild {
    param([string[]]$ChildArgs, [string]$Name = 'heartbeat-child')
    $dir = Get-StrideDir
    $sp = @{
        FilePath               = (Get-Process -Id $PID).Path
        ArgumentList           = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
            ('"' + $PSCommandPath + '"')) + $ChildArgs
        RedirectStandardOutput = (Join-Path $dir ('.' + $Name + '.out'))
        RedirectStandardError  = (Join-Path $dir ('.' + $Name + '.err'))
    }
    if ($env:OS -eq 'Windows_NT') { $sp.WindowStyle = 'Hidden' }
    # (D603) Start-Process opens these two itself, and would follow a link.
    Remove-StrideLink -Path $sp.RedirectStandardOutput
    Remove-StrideLink -Path $sp.RedirectStandardError
    Start-Process @sp | Out-Null
}

# (W3273) The workflow_steps names a skipped step event may carry: the steps the
# server accepts. after_doing and before_review are hook steps, refused until
# design Phase 8, and one refused event refuses the whole request.
# The reason codes are $script:StrideStepReasonCodes, the D484 guard's list.
$script:StrideStepEventNames = @('explorer', 'planner', 'implementation', 'reviewer')

# (W3273) The first $Max code points of $Text, as the server counts them and as
# jq slices: a surrogate pair is one code point, never split.
function Get-StrideCodePointPrefix {
    param([string]$Text, [int]$Max)
    $n = 0
    $i = 0
    while ($i -lt $Text.Length -and $n -lt $Max) {
        if ([char]::IsHighSurrogate($Text[$i]) -and ($i + 1) -lt $Text.Length -and [char]::IsLowSurrogate($Text[$i + 1])) {
            $i += 2
        } else {
            $i += 1
        }
        $n++
    }
    return $Text.Substring(0, $i)
}

# (W3273) The workflow_steps entries of completion payload file $Path as
# @{ Name; Dispatched; Code; Reason } records, each value $null unless it has
# the right JSON type. PowerShell 7's ConvertFrom-Json turns a string that looks
# like a date into a [datetime], which would change a reason's bytes, so 7 reads
# through System.Text.Json; 5.1's ConvertFrom-Json leaves such strings alone.
function Read-StrideWorkflowSteps {
    param([string]$Path)
    $out = New-Object System.Collections.ArrayList
    $text = [IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $doc = [System.Text.Json.JsonDocument]::Parse($text)
        try {
            $root = $doc.RootElement
            if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return , $out }
            $ws = $null
            $found = $false
            foreach ($p in $root.EnumerateObject()) { if ($p.Name -ceq 'workflow_steps') { $ws = $p.Value; $found = $true } }
            if (-not $found -or $ws.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return , $out }
            foreach ($e in $ws.EnumerateArray()) {
                $rec = @{ IsObject = $false; Name = $null; Dispatched = $null; Code = $null; Reason = $null }
                if ($e.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                    $rec.IsObject = $true
                    foreach ($p in $e.EnumerateObject()) {
                        $k = $p.Value.ValueKind
                        $isStr = ($k -eq [System.Text.Json.JsonValueKind]::String)
                        switch -CaseSensitive ($p.Name) {
                            'name' { $rec.Name = if ($isStr) { $p.Value.GetString() } else { $null } }
                            'dispatched' { $rec.Dispatched = if ($k -eq [System.Text.Json.JsonValueKind]::False) { $false } elseif ($k -eq [System.Text.Json.JsonValueKind]::True) { $true } else { $null } }
                            'reason_code' { $rec.Code = if ($isStr) { $p.Value.GetString() } else { $null } }
                            'reason' { $rec.Reason = if ($isStr) { $p.Value.GetString() } else { $null } }
                        }
                    }
                }
                [void]$out.Add($rec)
            }
        } finally { $doc.Dispose() }
        return , $out
    }
    $obj = $text | ConvertFrom-Json
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return , $out }
    $wsProp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'workflow_steps' } | Select-Object -Last 1
    if ($null -eq $wsProp -or $wsProp.Value -isnot [array]) { return , $out }
    foreach ($e in $wsProp.Value) {
        $rec = @{ IsObject = $false; Name = $null; Dispatched = $null; Code = $null; Reason = $null }
        if ($e -is [System.Management.Automation.PSCustomObject]) {
            $rec.IsObject = $true
            foreach ($p in $e.PSObject.Properties) {
                switch -CaseSensitive ($p.Name) {
                    'name' { $rec.Name = if ($p.Value -is [string]) { $p.Value } else { $null } }
                    'dispatched' { $rec.Dispatched = if ($p.Value -is [bool]) { $p.Value } else { $null } }
                    'reason_code' { $rec.Code = if ($p.Value -is [string]) { $p.Value } else { $null } }
                    'reason' { $rec.Reason = if ($p.Value -is [string]) { $p.Value } else { $null } }
                }
            }
        }
        [void]$out.Add($rec)
    }
    return , $out
}

# (W3273) The skipped events for completion payload file $Path, joined by
# commas, or '': the bash twin's stride_step_skipped_events, byte for byte. One
# per workflow_steps entry with dispatched false whose name is an accepted step,
# in payload order, at most 19; keys step, state, reason_code (one of the six
# codes only), reason (a string only, cut by Get-StrideWordCut).
function Get-StrideSkippedStepEvents {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $steps = $null
    try { $steps = Read-StrideWorkflowSteps -Path $Path } catch { return '' }
    $events = New-Object System.Collections.ArrayList
    foreach ($r in $steps) {
        if ($events.Count -ge 19) { break }
        if (-not $r.IsObject -or $r.Dispatched -ne $false -or $null -eq $r.Dispatched) { continue }
        if ($null -eq $r.Name -or -not ($script:StrideStepEventNames -ccontains $r.Name)) { continue }
        $ev = '{"step":"' + $r.Name + '","state":"skipped"'
        if ($null -ne $r.Code -and ($script:StrideStepReasonCodes -ccontains $r.Code)) { $ev += ',"reason_code":"' + $r.Code + '"' }
        if ($null -ne $r.Reason) {
            # (D603) Left out when no whole word fits: half a secret would pass
            # the server's redaction.
            $cut = Get-StrideWordCut -Text $r.Reason
            if ($cut -or -not $r.Reason) { $ev += ',"reason":' + (ConvertTo-StrideJsonString -Text $cut) }
        }
        [void]$events.Add($ev + '}')
    }
    return ($events -join ',')
}

# (W3273) Creates the sent marker for step $Step of task $TaskId, claim
# $ClaimId; $false when it already exists, so of two racing tool calls only one
# sends the step. A planted link counts as existing.
function New-StrideStepMarker {
    param([string]$TaskId, [string]$ClaimId, [string]$Step)
    try {
        $dir = Get-StrideDir
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $m = Join-Path $dir ('.step-sent.' + $TaskId + '.' + $ClaimId + '.' + $Step)
        return (New-StrideStateFile -Path $m)
    } catch { return $false }
}

# (W3273) Posts one step event request: the bash twin's stride_step_post, with
# the same gates in the same order. -Mode bg hands the post to a `step-send`
# child (only the claim, whose events are fixed); otherwise it is posted here,
# bounded by the 2-second limit. Never throws.
# (W3274) -Mark names the sent marker, the step by default; '-' makes none.
# -ChildExtra, an agent step's state and duration ('-' for none), travels to
# the child, which rebuilds the events from them: no free text on a command line.
# (W3280) -Review: a before_review outcome after a needs_review completion,
# which passes the completed-claim gate and whose 409 leaves no stop notice.
function Invoke-StrideStepPost {
    param([string]$Want, [string]$Step, [string]$Events, [string]$Mode, [string]$WantClaim = '',
        [string]$Mark = '', [string[]]$ChildExtra = @(), [switch]$Review)
    $c = Get-StrideStepPair -Want $Want -WantClaim $WantClaim -Review:$Review
    if ($null -eq $c) { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    if (-not $Mark) { $Mark = $Step }
    if ($Mark -cne '-') {
        if (-not (New-StrideStepMarker -TaskId $c.TaskId -ClaimId $c.ClaimId -Step $Mark)) { return }
    }
    if ($Mode -ceq 'bg') {
        # An agent step's child gets output files of its own, so parallel
        # dispatches never share them; a claim pruning removes them.
        $childName = 'step-child'
        if ($ChildExtra.Count -gt 0) { $childName = 'agent-child.' + $Step + '.' + [guid]::NewGuid().ToString('N') }
        Start-HeartbeatChild -ChildArgs (@('step-send', $c.TaskId, $c.ClaimId, $Step) + $ChildExtra) -Name $childName
        return
    }
    # A step post names no agent (the heartbeat already does): it carries the
    # claim id, the events and the plugin version only.
    $body = New-HeartbeatBody -ClaimId $c.ClaimId -Agent '' -Version (Get-StridePluginVersion) -Events $Events
    # (W3280) The foreground posts of one hook run share one 2-second budget:
    # each may take the whole seconds left of it (at most 2), and once less
    # than one second is left the run posts no more steps, as in the bash twin.
    $left = [int][math]::Floor((2000 - $script:StrideActivitySpentMs) / 1000)
    if ($left -gt 2) { $left = 2 }
    Invoke-StrideActivityPost -TaskId $c.TaskId -ClaimId $c.ClaimId -Body $body -Url $auth.Url -Token $auth.Token `
        -Label $Step -NoNotice:$Review -TimeoutSec $left
    $script:StrideActivitySpentMs += $script:StrideLastPostMs
    if ((2000 - $script:StrideActivitySpentMs) -lt 1000) { $script:StrideActivityDown = $true }
}

# (W3280) The gates every step post passes, in the bash twin's
# stride_step_gate order: a .stride.md, no env opt-out, no post earlier in
# this hook run that got no answer or used up the 2-second budget, an env cache with numeric task and claim ids
# matching -Want and -WantClaim when given, a pair no 409 stopped and (unless
# -Review) no completion recorded, no file opt-out, and an auth file with a URL
# and token. Returns the cache's TaskId and ClaimId, or $null. Never throws.
function Get-StrideStepPair {
    param([string]$Want = '', [string]$WantClaim = '', [switch]$Review)
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return $null }
    if (Test-StrideLiveReportingEnvOff) { return $null }
    if ($script:StrideActivityDown) { return $null }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $null }
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return $null }
    if ($Want -and $Want -cne $c.TaskId) { return $null }
    if ($WantClaim -and $WantClaim -cne $c.ClaimId) { return $null }
    $dir = Get-StrideDir
    $pair = $c.TaskId + ':' + $c.ClaimId
    $files = @('.heartbeat-stopped', '.heartbeat-completed')
    if ($Review) { $files = @('.heartbeat-stopped') }
    foreach ($f in $files) {
        $pf = Join-Path $dir $f
        if (Test-Path -LiteralPath $pf -PathType Leaf) {
            $seen = ''
            try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
            if ($seen -ceq $pair) { return $null }
        }
    }
    if (Test-StrideLiveReportingFileOff) { return $null }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return $null }
    return $c
}

# (W3273) The `step-send` child: posts the claim step the parent already
# gated and marked. Only the claim travels this way, so no free text is ever
# on a command line. Always returns; never throws.
# (W3274) Or an agent step: explorer, planner or reviewer, state started or
# finished, and a duration of up to 2147483647 ms or '-' for none, each
# checked here again and rebuilt into the event.
function Send-StrideStepChild {
    param([string]$TaskId, [string]$ClaimId, [string]$Step, [string]$State = '', [string]$Dur = '')
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $events = ''
    if ($Step -ceq 'claim') {
        $events = '{"step":"claim","state":"finished"}'
    } elseif (@('explorer', 'planner', 'reviewer') -ccontains $Step -and @('started', 'finished') -ccontains $State) {
        $ms = ''
        if ($Dur -cne '-') {
            if ($Dur -cnotmatch '^[0-9]{1,10}\z' -or [long]$Dur -gt 2147483647) { return }
            $ms = [string][long]$Dur
        }
        if ($State -ceq 'started' -and $ms) { return }
        $events = New-StrideAgentStepEvent -Step $Step -State $State -DurationMs $ms
    } else { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $body = New-HeartbeatBody -ClaimId $ClaimId -Agent '' -Version (Get-StridePluginVersion) `
        -Events $events
    Invoke-StrideActivityPost -TaskId $TaskId -ClaimId $ClaimId -Body $body -Url $auth.Url -Token $auth.Token -Label $Step
}

# (W3273) After a successful claim: {step: claim, state: finished}, in the
# background. Sent markers of any other task:claim pair are removed first.
# (W3274) So are the dispatch stamps of any other pair, and every agent step
# child's output files.
function Invoke-StrideStepClaim {
    param([string]$TaskId, [string]$ClaimId)
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    if (Test-Path -LiteralPath $dir -PathType Container) {
        $keep = '.step-sent.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.step-sent.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keep, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        $keepStamp = '.agent-step.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.agent-step.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keepStamp, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        foreach ($m in [IO.Directory]::GetFiles($dir, '.agent-child.*')) {
            Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
        }
        # (W3280) And the hook outcome attempt files of any other pair, so a
        # new claim counts its attempts from 1 again.
        $keepAttempt = '.hook-attempt.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.hook-attempt.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keepAttempt, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        # (W3378) And its waiting records, with every worker's output files.
        $waitPair = $TaskId + '.' + $ClaimId
        foreach ($m in @([IO.Directory]::GetFiles($dir, '.user-wait*')) + @([IO.Directory]::GetFiles($dir, '.turn-wait.*'))) {
            $n = [IO.Path]::GetFileName($m)
            if ($n.StartsWith('.user-wait.' + $waitPair + '.', [StringComparison]::Ordinal)) { continue }
            if ($n.StartsWith('.turn-wait.' + $waitPair + '.', [StringComparison]::Ordinal)) { continue }
            if (@(('.user-wait-on.' + $waitPair), ('.user-wait-lock.' + $waitPair), ('.user-wait-refused.' + $waitPair)) -ccontains $n) { continue }
            Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
        }
    }
    Invoke-StrideStepPost -Want $TaskId -Step 'claim' -Events '{"step":"claim","state":"finished"}' -Mode 'bg' -WantClaim $ClaimId
}

# (W3273) Just before a completion goes out, once after_doing passed: complete
# started and the skipped events from payload file $PayloadFile, in one
# request, in the foreground so it lands while the claim is still held.
function Invoke-StrideStepComplete {
    param([string]$TaskId, [string]$PayloadFile)
    # A completion URL with no numeric task id (an identifier or a variable)
    # cannot be matched to the cached claim, so it sends nothing.
    if ($TaskId -cnotmatch '^[0-9]+$') { return }
    $events = '{"step":"complete","state":"started"}'
    $skipped = Get-StrideSkippedStepEvents -Path $PayloadFile
    if ($skipped) { $events += ',' + $skipped }
    Invoke-StrideStepPost -Want $TaskId -Step 'complete' -Events $events -Mode 'fg'
}

# --- (W3280) Hook outcomes ---------------------------------------------------
# The bash twin's stride_hook_outcome_*, gate for gate and byte for byte. While
# the claim is held, the after_doing section and (on a needs_review completion)
# the before_review section report {step, state: started, attempt} before the
# first command, {state: finished, attempt, duration_ms} when every command
# passed, and {state: failed, attempt, duration_ms[, reason_code: timed_out],
# failed_command} on the command that failed or ran out of budget, posted
# before the hook returns its failure. Every post is in the foreground, and the
# foreground posts of one hook run share one 2-second budget: the first that
# gets no answer, or leaves less than a second of it, stops the rest for this
# hook run. Never stdout, stderr or any output: the command line only, cut to
# at most 200 code points at a word boundary. Nothing here changes the hook's
# exit code or output.

# A duration as the server takes it: a whole number from 0 to 2147483647.
function ConvertTo-StrideOutcomeMs {
    param($Value)
    $v = [string]$Value
    if ($v -cnotmatch '^[0-9]+\z') { return '0' }
    $v = $v.TrimStart('0')
    if (-not $v) { return '0' }
    if ($v.Length -gt 10 -or [long]$v -gt 2147483647) { return '2147483647' }
    return $v
}

# A failing command or a skip reason as an event sends it, the bash twin's
# word_cut: a text over 200 code points keeps its first 200 back to the end of the last whole
# word in them (a word being a run with no space, tab, CR or LF), so a token
# straddling the cut is dropped whole rather than sent in part, where the
# server's redaction could no longer recognise it. '' when no whole word is left.
function Get-StrideWordCut {
    param([string]$Text)
    $p = Get-StrideCodePointPrefix -Text $Text -Max 200
    if ($p.Length -lt $Text.Length) {
        if ($Text.Substring($p.Length, 1) -cnotmatch '^[ \t\r\n]') { $p = $p -creplace '[^ \t\r\n]+\z', '' }
        $p = $p -creplace '[ \t\r\n]+\z', ''
    }
    return $p
}

# One outcome event, keys in the bash twin's fixed order: step, state,
# attempt, duration_ms, reason_code, failed_command.
function New-StrideHookOutcomeEvent {
    param([string]$Step, [string]$State, [string]$Attempt, $DurationMs = 0, [bool]$TimedOut = $false,
        [string]$Command = '')
    $ev = '{"step":"' + $Step + '","state":"' + $State + '","attempt":' + $Attempt
    if ($State -cne 'started') { $ev += ',"duration_ms":' + (ConvertTo-StrideOutcomeMs -Value $DurationMs) }
    if ($State -ceq 'failed') {
        if ($TimedOut) { $ev += ',"reason_code":"timed_out"' }
        $cut = ''
        if ($Command) { $cut = Get-StrideWordCut -Text $Command }
        if ($cut) { $ev += ',"failed_command":' + (ConvertTo-StrideJsonString $cut) }
    }
    return $ev + '}'
}

# The next attempt number for hook $Hook of the pair: the first n from 1 whose
# .stride/.hook-attempt.<task>.<claim>.<hook>.<n> this call creates
# (CreateNew, so racing runs get different numbers). '' when .stride/ is
# unusable, and then nothing is posted.
function New-StrideHookAttempt {
    param([string]$TaskId, [string]$ClaimId, [string]$Hook)
    $dir = Get-StrideDir
    try { New-Item -ItemType Directory -Force -Path $dir | Out-Null } catch { return '' }
    for ($n = 1; $n -le 999; $n++) {
        $f = Join-Path $dir ('.hook-attempt.' + $TaskId + '.' + $ClaimId + '.' + $Hook + '.' + $n)
        if (New-StrideStateFile -Path $f) { return [string]$n }
        if (-not (Test-Path -LiteralPath $f) -and -not (Test-StrideLink -Path $f)) { return '' }
    }
    return ''
}

# Before section $Section's first command: decides whether this run reports,
# takes the attempt number and posts started.
function Start-StrideHookOutcome {
    param([string]$Section)
    $script:StrideOutcome = $null
    if ($HookName -cne $Section) { return }
    if ($null -eq $StrideRoute -or $StrideRoute.Endpoint -cne 'complete') { return }
    $want = ''
    $review = $false
    if ($Phase -ceq 'pre' -and $Section -ceq 'after_doing') {
        $want = [string]$StrideRoute.TaskId
    } elseif ($Phase -ceq 'post' -and $Section -ceq 'before_review') {
        $want = [string]$script:StrideReviewHeldTid
        $review = $true
    } else { return }
    if ($want -cnotmatch '^[0-9]+\z') { return }
    $c = Get-StrideStepPair -Want $want -Review:$review
    if ($null -eq $c) { return }
    $attempt = New-StrideHookAttempt -TaskId $c.TaskId -ClaimId $c.ClaimId -Hook $Section
    if (-not $attempt) { return }
    $script:StrideOutcome = @{ Step = $Section; TaskId = $c.TaskId; ClaimId = $c.ClaimId; Attempt = $attempt; Review = $review }
    $ev = New-StrideHookOutcomeEvent -Step $Section -State 'started' -Attempt $attempt
    Invoke-StrideStepPost -Want $c.TaskId -Step $Section -Events $ev -Mode 'fg' -WantClaim $c.ClaimId -Mark '-' -Review:$review
}

# After section $Section ended: finished, or with -Failed, failed with the
# budget flag and the command. Only the run Start-StrideHookOutcome began
# reports, once.
function Complete-StrideHookOutcome {
    param([string]$Section, $DurationMs, [switch]$Failed, [bool]$TimedOut = $false, [string]$Command = '')
    $o = $script:StrideOutcome
    if ($null -eq $o -or $o.Step -cne $Section) { return }
    $script:StrideOutcome = $null
    if ($Failed) {
        $ev = New-StrideHookOutcomeEvent -Step $Section -State 'failed' -Attempt $o.Attempt -DurationMs $DurationMs `
            -TimedOut $TimedOut -Command $Command
    } else {
        $ev = New-StrideHookOutcomeEvent -Step $Section -State 'finished' -Attempt $o.Attempt -DurationMs $DurationMs
    }
    Invoke-StrideStepPost -Want $o.TaskId -Step $Section -Events $ev -Mode 'fg' -WantClaim $o.ClaimId -Mark '-' -Review:$o.Review
}

# --- (W3284) Hook outcomes: this port's deadline -----------------------------
# Gemini has no section budget: the host kills the hook at its 300-second
# timeout. So timed_out is reported without killing anything, as in the bash
# twin: a command still running when the hook is $script:GeminiOutcomeDeadline
# seconds old posts failed with reason_code timed_out, and runs on.
$script:GeminiOutcomeDeadline = 290
$script:GeminiOutcomeTimedOut = $false

# The deadline in seconds of hook age. STRIDE_HOOK_TIMEOUT_OVERRIDE may only
# shorten it.
function Get-GeminiOutcomeDeadline {
    $o = [string]$env:STRIDE_HOOK_TIMEOUT_OVERRIDE
    if ($o -cmatch '^[0-9]{1,3}\z' -and [int]$o -lt $script:GeminiOutcomeDeadline) { return [int]$o }
    return $script:GeminiOutcomeDeadline
}

# Waits for command process $Proc. While section $Section reports and has not
# timed out, a command that outlasts the deadline posts timed_out first.
function Wait-GeminiSectionCommand {
    param($Proc, [string]$Section, [long]$StartMs, [string]$Command)
    $o = $script:StrideOutcome
    if ($null -ne $o -and $o.Step -ceq $Section -and -not $script:GeminiOutcomeTimedOut) {
        $age = ([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds
        $left = [int][math]::Max(0, (Get-GeminiOutcomeDeadline) * 1000 - $age)
        if (-not $Proc.WaitForExit($left)) {
            $script:GeminiOutcomeTimedOut = $true
            $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $StartMs
            # Completing ends the run's report, so keep it for the real outcome.
            # The bash twin posts timed_out from a subshell, so its time and a
            # missing answer never reach the run's post budget: restore both.
            $spent = $script:StrideActivitySpentMs
            $down = $script:StrideActivityDown
            try {
                $null = Complete-StrideHookOutcome -Section $Section -DurationMs $ms -Failed -TimedOut $true -Command $Command
            } catch { }
            $script:StrideOutcome = $o
            $script:StrideActivitySpentMs = $spent
            $script:StrideActivityDown = $down
        }
    }
    $Proc.WaitForExit()
}

# --- (W3274) Explorer, planner and reviewer step events ----------------------
# (W3333) hooks.json runs `agent-step` before and `agent-step-post` after every
# invoke_agent call (registered for the bash twin; this twin carries the same
# path): the bash twin's stride_agent_step_main, gate for gate and byte for
# byte. While a task is claimed, a dispatch of task-explorer, of the generic
# Plan subagent (the planner) or of task-reviewer (or their stride:-prefixed
# names) posts {step, state: started} before and {state: finished,
# duration_ms} after. Any other agent, or a dispatch with no claimed task,
# posts nothing.
#
# This path reads stdin, which carries the invoke_agent prompt: it takes only
# tool_input.agent_name (tool_input.subagent_type when agent_name is not a
# string) and the top-level tool_use_id, each only as a string in its charset,
# and nothing else leaves the parser. Gemini sends no tool_use_id today, so the
# key is `_`. tool_use_id is only a local file key: it is never sent.

# The step a subagent type reports, or '' for any other type: exact,
# case-sensitive matches only.
function Get-StrideAgentStepName {
    param([string]$Type)
    switch -CaseSensitive ($Type) {
        'task-explorer' { return 'explorer' }
        'stride:task-explorer' { return 'explorer' }
        'Plan' { return 'planner' }
        'task-reviewer' { return 'reviewer' }
        'stride:task-reviewer' { return 'reviewer' }
    }
    return ''
}

# One agent step event, the bash twin's stride_agent_step_events: step,
# state, and duration_ms only when given.
function New-StrideAgentStepEvent {
    param([string]$Step, [string]$State, [string]$DurationMs = '')
    $ev = '{"step":"' + $Step + '","state":"' + $State + '"'
    if ($DurationMs) { $ev += ',"duration_ms":' + $DurationMs }
    return $ev + '}'
}

# @{ Type; Key } from hook input text $Text, each '' unless it is a string in
# its charset. PowerShell 7 reads through System.Text.Json, so a string that
# looks like a date stays a string, as jq reads it; 5.1's ConvertFrom-Json
# leaves such strings alone.
function Read-StrideAgentStepInput {
    param([string]$Text)
    $r = @{ Type = ''; Key = '' }
    $type = $null
    $key = $null
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $doc = [System.Text.Json.JsonDocument]::Parse($Text)
        try {
            $root = $doc.RootElement
            if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $r }
            foreach ($p in $root.EnumerateObject()) {
                if ($p.Name -ceq 'tool_use_id') {
                    $key = if ($p.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $p.Value.GetString() } else { $null }
                } elseif ($p.Name -ceq 'tool_input') {
                    $type = $null
                    if ($p.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                        # (W3333) agent_name wins when it is a string, as the
                        # bash twin's jq reads it; else subagent_type. The last
                        # duplicate of each key wins, as in jq.
                        $an = $null
                        $st = $null
                        foreach ($q in $p.Value.EnumerateObject()) {
                            if ($q.Name -ceq 'agent_name') {
                                $an = if ($q.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $q.Value.GetString() } else { $null }
                            } elseif ($q.Name -ceq 'subagent_type') {
                                $st = if ($q.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $q.Value.GetString() } else { $null }
                            }
                        }
                        $type = if ($null -ne $an) { $an } else { $st }
                    }
                }
            }
        } finally { $doc.Dispose() }
    } else {
        $obj = $Text | ConvertFrom-Json
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { return $r }
        $kp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'tool_use_id' } | Select-Object -Last 1
        if ($null -ne $kp -and $kp.Value -is [string]) { $key = $kp.Value }
        $tp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'tool_input' } | Select-Object -Last 1
        if ($null -ne $tp -and $tp.Value -is [System.Management.Automation.PSCustomObject]) {
            $ap = $tp.Value.PSObject.Properties | Where-Object { $_.Name -ceq 'agent_name' } | Select-Object -Last 1
            $sp = $tp.Value.PSObject.Properties | Where-Object { $_.Name -ceq 'subagent_type' } | Select-Object -Last 1
            if ($null -ne $ap -and $ap.Value -is [string]) { $type = $ap.Value }
            elseif ($null -ne $sp -and $sp.Value -is [string]) { $type = $sp.Value }
        }
    }
    if ($type -is [string] -and $type -cmatch '^[A-Za-z0-9:_.-]{1,64}\z') { $r.Type = $type }
    if ($key -is [string] -and $key -cmatch '^[A-Za-z0-9_-]{1,64}\z') { $r.Key = $key }
    return $r
}

# -Mode pre or post. Every cheap gate runs before stdin is read; Invoke-
# StrideStepPost then applies all of its own gates again. Never throws.
function Invoke-StrideAgentStep {
    param([string]$Mode)
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return }
    if (Test-StrideLiveReportingEnvOff) { return }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return }
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    $pair = $c.TaskId + ':' + $c.ClaimId
    foreach ($f in @('.heartbeat-stopped', '.heartbeat-completed')) {
        $pf = Join-Path $dir $f
        if (Test-Path -LiteralPath $pf -PathType Leaf) {
            $seen = ''
            try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
            if ($seen -ceq $pair) { return }
        }
    }
    if (Test-StrideLiveReportingFileOff) { return }
    if (-not [Console]::IsInputRedirected) { return }
    $text = ''
    try {
        $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
        $text = $reader.ReadToEnd()
    } catch { return }
    if (-not $text) { return }
    $in = $null
    try { $in = Read-StrideAgentStepInput -Text $text } catch { return }
    $text = $null
    $step = Get-StrideAgentStepName -Type $in.Type
    if (-not $step) { return }
    $key = if ($in.Key) { $in.Key } else { '_' }
    $stamp = Join-Path $dir ('.agent-step.' + $c.TaskId + '.' + $c.ClaimId + '.' + $step + '.' + $key)
    if ($Mode -ceq 'pre') {
        # The start stamp, written before the post. Without a tool_use_id the
        # last start wins and no sent marker is made.
        [void](Write-HeartbeatStamp -Stamp $stamp -Value ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()))
        $mark = if ($key -ceq '_') { '-' } else { $step + '-s-' + $key }
        Invoke-StrideStepPost -Want $c.TaskId -Step $step -Events (New-StrideAgentStepEvent -Step $step -State 'started') `
            -Mode 'bg' -WantClaim $c.ClaimId -Mark $mark -ChildExtra @('started', '-')
        return
    }
    # Take the stamp with a rename, so of two racing posts only one reads it.
    $start = ''
    try {
        $it = Get-Item -LiteralPath $stamp -Force -ErrorAction Stop
        if (-not ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not $it.PSIsContainer) {
            $taken = $stamp + '.taken.' + $PID
            [IO.File]::Move($stamp, $taken)
            try { $start = ([IO.File]::ReadAllText($taken) -split "`n")[0] } catch { $start = '' }
            Remove-Item -Force -LiteralPath $taken -ErrorAction SilentlyContinue
        }
    } catch { $start = '' }
    $start = $start.TrimEnd("`r")
    $dur = ''
    if ($start -cmatch '^[0-9]{1,15}\z') {
        # The server takes 0..2147483647: a clock step back reads 0.
        $d = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - [long]$start
        if ($d -lt 0) { $d = 0 }
        if ($d -gt 2147483647) { $d = 2147483647 }
        $dur = [string]$d
    }
    # No start stamp (a lost PreToolUse): finished with no duration.
    $mark = if ($key -ceq '_') { '-' } else { $step + '-f-' + $key }
    $childDur = if ($dur) { $dur } else { '-' }
    Invoke-StrideStepPost -Want $c.TaskId -Step $step -Events (New-StrideAgentStepEvent -Step $step -State 'finished' -DurationMs $dur) `
        -Mode 'bg' -WantClaim $c.ClaimId -Mark $mark -ChildExtra @('finished', $childDur)
}

# The foreground half: decide, stamp, spawn the child, return. -Activity, the
# hook section running now, is passed only by the between-commands call; the
# `heartbeat` phases pass none, so an inherited HOOK_NAME never names one.
function Invoke-StrideHeartbeat {
    param([string]$Activity = '')
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return }
    if (Test-StrideLiveReportingEnvOff) { return }
    $dir = Get-StrideDir
    $stamp = Join-Path $dir '.heartbeat-last'
    $sstamp = Join-Path $dir '.session-signal-last'
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not (Test-HeartbeatDue -Stamp $stamp -Now $now) -and -not (Test-HeartbeatDue -Stamp $sstamp -Now $now)) { return }
    $c = Read-HeartbeatCache
    # (W3261) The no-claim rule, as in the bash twin.
    $claimed = ($c.TaskId -match '^[0-9]{1,18}\z' -and $c.ClaimId -match '^[0-9]{1,18}\z')
    if ($claimed) {
        $pair = $c.TaskId + ':' + $c.ClaimId
        foreach ($f in @('.heartbeat-stopped', '.heartbeat-completed')) {
            $pf = Join-Path $dir $f
            if (Test-Path -LiteralPath $pf -PathType Leaf) {
                $seen = ''
                try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
                if ($seen -eq $pair) { $claimed = $false }
            }
        }
    }
    if ($claimed) {
        if (-not (Test-HeartbeatDue -Stamp $stamp -Now $now)) { return }
        if (Test-StrideLiveReportingFileOff) { return }
        $auth = Read-HeartbeatAuth
        if (-not $auth.Url -or -not $auth.Token) { return }
        # Stamp BEFORE sending, and send nothing when the stamp cannot be written.
        if (-not (Write-HeartbeatStamp -Stamp $stamp -Value $now)) { return }
        Start-HeartbeatChild -ChildArgs @('heartbeat-send', $c.TaskId, $c.ClaimId)
        return
    }
    # (W3261) No claim: the session signal, at most once a minute.
    if (-not (Test-HeartbeatDue -Stamp $sstamp -Now $now)) { return }
    if (Test-StrideLiveReportingFileOff) { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $key = Get-StrideSessionKey
    if (-not $key) { return }
    $act = 'none'
    if ($Activity -ceq 'after_review' -or $Activity -ceq 'after_goal') { $act = $Activity }
    if (-not (Write-HeartbeatStamp -Stamp $sstamp -Value $now)) { return }
    Start-HeartbeatChild -ChildArgs @('session-signal-send', $key, $act)
}

# (W3189) PostToolUse runs `heartbeat-post`, the only phase that delivers a
# stop notice; PreToolUse runs `heartbeat`.
if ($Phase -eq 'heartbeat-post') {
    try { Invoke-HeartbeatNoticeDelivery } catch { }
    try { Invoke-StrideHeartbeat } catch { }
    exit 0
}
if ($Phase -eq 'heartbeat') {
    try { Invoke-StrideHeartbeat } catch { }
    exit 0
}
# (W3333, a port of stride W3274) BeforeTool and AfterTool of invoke_agent
# only. Silent, exit 0, the post in a background child: it never blocks or
# fails the dispatch.
if ($Phase -eq 'agent-step') {
    try { Invoke-StrideAgentStep -Mode 'pre' | Out-Null } catch { }
    exit 0
}
if ($Phase -eq 'agent-step-post') {
    try { Invoke-StrideAgentStep -Mode 'post' | Out-Null } catch { }
    exit 0
}
if ($Phase -eq 'session-signal-send') {
    $ssKey = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $ssAct = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    try { Send-StrideSessionSignal -Key $ssKey -Activity $ssAct } catch { }
    exit 0
}
if ($Phase -eq 'step-send') {
    $stTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $stClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    $stStep = if ($args.Count -gt 3) { [string]$args[3] } else { '' }
    $stState = if ($args.Count -gt 4) { [string]$args[4] } else { '' }
    $stDur = if ($args.Count -gt 5) { [string]$args[5] } else { '' }
    try { Send-StrideStepChild -TaskId $stTask -ClaimId $stClaim -Step $stStep -State $stState -Dur $stDur } catch { }
    exit 0
}
if ($Phase -eq 'heartbeat-send') {
    $hbTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $hbClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    try { Send-StrideHeartbeat -TaskId $hbTask -ClaimId $hbClaim } catch { }
    exit 0
}

# --- (W3391) The waiting signal, a port of stride W3378 ----------------------
# The bash twin's stride_user_wait_*, with the same files and the same bytes;
# the design is described there. `user-wait Notification` runs when Gemini CLI
# is about to ask the user something and `user-wait-end <event>` on the events
# that mean the agent went on; `user-wait-stop AfterAgent` runs when a turn
# ended (W3409). Each changes small files under .stride/ and
# starts a `user-wait-sync` child, which posts the difference between the open
# prompts and what the server was told, under a lock. What is
# read from the input is the bash twin's too: names, types, a flag, a reason and
# whether a result holds a fixed phrase. Never prints: Gemini reads the output.

# The first line of a plain file, or ''.
function Read-StrideUserWaitFile {
    param([string]$Path)
    try {
        $it = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($it.PSIsContainer -or ($it.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return '' }
        return ([IO.File]::ReadAllText($Path) -split "`n")[0].TrimEnd("`r")
    } catch { return '' }
}

# Writes one line through a temp file and a rename; $false when it cannot.
function Write-StrideUserWaitFile {
    param([string]$Path, [string]$Text)
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        [IO.File]::WriteAllText($tmp, "$Text`n")
        Move-StrideStateFile -Tmp $tmp -Dest $Path
        return $true
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return $false
    }
}

# How long a turn must have ended before it counts as a wait, in seconds.
# STRIDE_TURN_WAIT_SECS can only shorten it, for tests.
function Get-StrideTurnWaitSecs {
    if ([string]$env:STRIDE_TURN_WAIT_SECS -cmatch '^([1-9]|1[0-5])\z') { return [int]$env:STRIDE_TURN_WAIT_SECS }
    return 15
}

# True when the turn's record counts: it is old enough, the gate has refused
# nothing since, and no command was left running. The gate deletes its line when
# it permits, so no line is no refusal.
function Test-StrideTurnWaitCounts {
    param([string]$Dir, [string]$Path)
    $l = Read-StrideUserWaitFile -Path $Path
    if ($l -cnotmatch '^([1-9][0-9]{0,11}) (.*)\z') { return $false }
    $at = [long]$Matches[1]
    $was = [string]$Matches[2]
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $at) -lt (Get-StrideTurnWaitSecs)) { return $false }
    $shell = [IO.Path]::GetFileName($Path) -creplace '^\.user-wait\.(.*)turn\z', '.turn-wait.$1shell'
    if (Test-Path -LiteralPath (Join-Path $Dir $shell)) { return $false }
    $gate = Read-StrideUserWaitFile -Path (Join-Path $Dir '.stop-gate-blocks')
    return ((-not $gate) -or ($gate -ceq $was))
}

# The agents (main or sub-<id>) with a prompt open under -Prefix. A name with a
# dot after the prefix is a temp file still being written.
function Get-StrideUserWaitAgents {
    param([string]$Dir, [string]$Prefix)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    foreach ($f in [IO.Directory]::GetFiles($Dir, $Prefix + '*')) {
        $n = [IO.Path]::GetFileName($f)
        if (-not $n.StartsWith($Prefix, [StringComparison]::Ordinal)) { continue }
        $a = $n.Substring($Prefix.Length)
        if ($a -ceq 'main' -or $a -ceq 'turn' -or $a -cmatch '^sub-[A-Za-z0-9_-]{1,64}\z') { $a }
    }
}

# question when any open prompt is one, else permission, or '' with none open.
function Get-StrideUserWaitKind {
    param([string]$Dir, [string]$Prefix)
    $want = ''
    foreach ($a in @(Get-StrideUserWaitAgents -Dir $Dir -Prefix $Prefix)) {
        if ($a -ceq 'turn') {
            if (Test-StrideTurnWaitCounts -Dir $Dir -Path (Join-Path $Dir ($Prefix + $a))) { return 'question' }
            continue
        }
        $k = Read-StrideUserWaitFile -Path (Join-Path $Dir ($Prefix + $a))
        if ($k -ceq 'question') { return 'question' }
        if ($k -ceq 'permission') { $want = 'permission' }
    }
    return $want
}

function Remove-StrideUserWaitRecords {
    param([string]$Dir, [string]$Prefix)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    foreach ($f in [IO.Directory]::GetFiles($Dir, $Prefix + '*')) {
        if (([IO.Path]::GetFileName($f)).StartsWith($Prefix, [StringComparison]::Ordinal)) {
            Remove-Item -Force -LiteralPath $f -ErrorAction SilentlyContinue
        }
    }
}

# Takes the lock file, waiting up to 30 seconds. A holder makes one post of at
# most 2 seconds, so an owner unchanged for 5 is dead.
function Lock-StrideUserWait {
    param([string]$Path, [string]$Me)
    $prev = ''
    $same = 0
    for ($i = 0; $i -lt 150; $i++) {
        Remove-StrideLink -Path $Path
        try {
            $fs = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try {
                $b = [Text.Encoding]::ASCII.GetBytes("$Me`n")
                $fs.Write($b, 0, $b.Length)
            } finally { $fs.Dispose() }
            return $true
        } catch { }
        $seen = Read-StrideUserWaitFile -Path $Path
        if ($seen -ceq $prev) { $same++ } else { $prev = $seen; $same = 0 }
        if ($same -ge 25) {
            try { [IO.File]::Delete($Path) } catch { return $false }
            $same = 0
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

# The `user-wait-sync` child: posts what the server has not been told yet.
function Sync-StrideUserWait {
    param([string]$TaskId, [string]$ClaimId, [string]$Delay = '0')
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    $pair = $TaskId + '.' + $ClaimId
    $prefix = '.user-wait.' + $pair + '.'
    $on = Join-Path $dir ('.user-wait-on.' + $pair)
    $lock = Join-Path $dir ('.user-wait-lock.' + $pair)
    $refused = Join-Path $dir ('.user-wait-refused.' + $pair)
    # A little over: a turn's record is dated in whole seconds.
    if ($Delay -cmatch '^([1-9]|1[0-5])\z') { Start-Sleep -Milliseconds (1000 * [int]$Delay + 100) }
    # The folder may have become a link meanwhile.
    if (-not (Test-StrideDirOk)) { return }
    $me = [string]$PID + '.' + [guid]::NewGuid().ToString('N')
    if (-not (Lock-StrideUserWait -Path $lock -Me $me)) { return }
    try {
        $want = Get-StrideUserWaitKind -Dir $dir -Prefix $prefix
        $was = Read-StrideUserWaitFile -Path $on
        if ($want -cne $was -and -not (Test-Path -LiteralPath $refused)) {
            $ev = '{"step":"user_wait","state":"finished"}'
            if ($want) { $ev = '{"step":"user_wait","state":"started","kind":"' + $want + '"}' }
            # A start is noted before it goes out: one that got no answer may
            # still have arrived, so its end must be sent too.
            if (-not $want -or (Write-StrideUserWaitFile -Path $on -Text $want)) {
                $script:StrideLastPostCode = ''
                Invoke-StrideStepPost -Want $TaskId -Step 'user_wait' -Events $ev -Mode 'fg' -WantClaim $ClaimId -Mark '-'
                $code = $script:StrideLastPostCode
                if ($code -ceq '404' -or $code -ceq '422') {
                    # A server that does not know the signal. The heartbeats go on.
                    [void](Write-StrideUserWaitFile -Path $refused -Text '1')
                    Remove-StrideUserWaitRecords -Dir $dir -Prefix $prefix
                    Remove-Item -Force -LiteralPath $on -ErrorAction SilentlyContinue
                } elseif (-not $want -and $code -cmatch '^[0-9]{3}\z' -and $code -cnotmatch '^(000|429|5[0-9][0-9])\z') {
                    # With no answer an end is tried again at the next ending event.
                    Remove-Item -Force -LiteralPath $on -ErrorAction SilentlyContinue
                }
            }
        }
    } finally {
        if ((Read-StrideUserWaitFile -Path $lock) -ceq $me) { Remove-Item -Force -LiteralPath $lock -ErrorAction SilentlyContinue }
    }
}

# permission or question from hook input text, or '' when it is not a prompt.
function Read-StrideUserWaitInput {
    param([string]$Text)
    $type = $null
    $what = $null
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $kinds = [System.Text.Json.JsonValueKind]
        $doc = [System.Text.Json.JsonDocument]::Parse($Text)
        try {
            if ($doc.RootElement.ValueKind -ne $kinds::Object) { return '' }
            foreach ($p in $doc.RootElement.EnumerateObject()) {
                if ($p.Name -ceq 'notification_type') {
                    $type = if ($p.Value.ValueKind -eq $kinds::String) { $p.Value.GetString() } else { $null }
                } elseif ($p.Name -ceq 'details') {
                    $what = $null
                    if ($p.Value.ValueKind -ne $kinds::Object) { continue }
                    foreach ($q in $p.Value.EnumerateObject()) {
                        if ($q.Name -cne 'type') { continue }
                        $what = if ($q.Value.ValueKind -eq $kinds::String) { $q.Value.GetString() } else { $null }
                    }
                }
            }
        } finally { $doc.Dispose() }
    } else {
        $obj = $Text | ConvertFrom-Json
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { return '' }
        foreach ($p in $obj.PSObject.Properties) {
            if ($p.Name -ceq 'notification_type' -and $p.Value -is [string]) { $type = $p.Value }
            if ($p.Name -ceq 'details' -and $p.Value -is [System.Management.Automation.PSCustomObject]) {
                foreach ($q in $p.Value.PSObject.Properties) {
                    if ($q.Name -ceq 'type' -and $q.Value -is [string]) { $what = $q.Value }
                }
            }
        }
    }
    if ($type -cne 'ToolPermission' -or -not $what) { return '' }
    if ($what -ceq 'ask_user') { return 'question' }
    return 'permission'
}

# True when the record was opened less than 2 seconds ago, counted in whole
# seconds; the bash twin says why. One with no readable time counts as old.
function Test-StrideUserWaitFresh {
    param([string]$Path)
    try {
        $at = ([IO.File]::ReadAllText($Path) -split "`n")[1].TrimEnd("`r")
        if ($at -cnotmatch '^[0-9]{1,12}\z') { return $false }
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$at
        return ($age -ge 0 -and $age -lt 2)
    } catch { return $false }
}

function Start-StrideUserWaitSync {
    param([string]$TaskId, [string]$ClaimId, [string]$Delay)
    # Output files of its own, so parallel workers never share them. Those of
    # earlier workers go first; Windows keeps the ones still in use.
    Remove-StrideUserWaitRecords -Dir (Get-StrideDir) -Prefix '.user-wait-child.'
    Start-HeartbeatChild -ChildArgs @('user-wait-sync', $TaskId, $ClaimId, $Delay) `
        -Name ('user-wait-child.' + [guid]::NewGuid().ToString('N'))
}

# True when standard input is a SessionEnd that /clear caused.
function Test-StrideUserWaitCleared {
    if (-not [Console]::IsInputRedirected) { return $false }
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
    try { return (($reader.ReadToEnd() | ConvertFrom-Json).reason -ceq 'clear') } catch { return $false }
}

# True when standard input says that a shell command runs on in the background;
# see the bash twin. No part of the command or its output is kept.
function Test-StrideUserWaitLeftRunning {
    if (-not [Console]::IsInputRedirected) { return $false }
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
    try {
        $o = $reader.ReadToEnd() | ConvertFrom-Json
        if ($o.tool_name -cne 'run_shell_command') { return $false }
        if ($o.tool_input.is_background -is [bool] -and $o.tool_input.is_background) { return $true }
        $said = @(foreach ($n in @('llmContent', 'returnDisplay')) {
                $f = $o.tool_response.PSObject.Properties[$n]
                if ($null -ne $f -and $f.Value -is [string]) { $f.Value } }) -join "`n"
        return ($said -cmatch '(\A|\n)(Command is running in background\. PID|Command moved to background \(PID|Background PIDs): ')
    } catch { return $false }
}

# True when standard input is the input of an AfterAgent hook. Only the event's
# name is read, never the prompt or the agent's answer beside it.
function Test-StrideUserWaitTurnEnded {
    if (-not [Console]::IsInputRedirected) { return $false }
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
    $text = $reader.ReadToEnd()
    try {
        if ('System.Text.Json.JsonDocument' -as [type]) {
            $kinds = [System.Text.Json.JsonValueKind]
            $doc = [System.Text.Json.JsonDocument]::Parse($text)
            try {
                if ($doc.RootElement.ValueKind -ne $kinds::Object) { return $false }
                $name = $null
                foreach ($q in $doc.RootElement.EnumerateObject()) {
                    if ($q.Name -ceq 'hook_event_name') { $name = if ($q.Value.ValueKind -eq $kinds::String) { $q.Value.GetString() } else { $null } }
                }
                return ($name -ceq 'AfterAgent')
            } finally { $doc.Dispose() }
        }
        $obj = $text | ConvertFrom-Json
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { return $false }
        foreach ($q in $obj.PSObject.Properties) {
            if ($q.Name -ceq 'hook_event_name') { return ($q.Value -is [string] -and $q.Value -ceq 'AfterAgent') }
        }
        return $false
    } catch { return $false }
}

# -Mode start, end or stop, -EventName the event. BeforeTool and BeforeAgent
# read no stdin. Never
# throws past the dispatch.
function Invoke-StrideUserWait {
    param([string]$Mode, [string]$EventName)
    $events = @('BeforeTool', 'AfterTool', 'BeforeAgent', 'SessionEnd')
    if ($Mode -ceq 'start') { $events = @('Notification') } elseif ($Mode -ceq 'stop') { $events = @('AfterAgent') }
    if ($events -cnotcontains $EventName) { return }
    $dir = Get-StrideDir
    $gate = ''
    $at = 0
    if ($Mode -ceq 'stop') {
        # First of all: the gate runs beside this hook and may refuse at any moment.
        $gate = Read-StrideUserWaitFile -Path (Join-Path $dir '.stop-gate-blocks')
        $at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    }
    if ($Mode -ceq 'end' -and $EventName -cne 'AfterTool') {
        # Nothing open, the usual case: leave before the cache is read.
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return }
        $open = @([IO.Directory]::GetFiles($dir, '.*-wait*') | Where-Object {
                ([IO.Path]::GetFileName($_)) -cmatch '^\.(user-wait(-on)?|turn-wait)\.' })
        if ($open.Count -eq 0) { return }
    }
    $c = Get-StrideStepPair
    if ($null -eq $c) {
        # The claim ended or reporting is off: forget the wait, send nothing.
        if ($Mode -cne 'start') {
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.user-wait.'
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.user-wait-on.'
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.turn-wait.'
        }
        return
    }
    $pair = $c.TaskId + '.' + $c.ClaimId
    $prefix = '.user-wait.' + $pair + '.'
    $on = Join-Path $dir ('.user-wait-on.' + $pair)
    $mine = Join-Path $dir ($prefix + 'main')
    if ($Mode -ceq 'start') {
        if (Test-Path -LiteralPath (Join-Path $dir ('.user-wait-refused.' + $pair))) { return }
        if (-not [Console]::IsInputRedirected) { return }
        $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
        $kind = Read-StrideUserWaitInput -Text $reader.ReadToEnd()
        if (-not $kind) { return }
        if (-not (Write-StrideUserWaitFile -Path $mine -Text ($kind + "`n" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()))) { return }
        # A second later, so a prompt answered at once is not shown.
        Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay '1'
        return
    }
    $gone = $false
    $turn = Join-Path $dir ($prefix + 'turn')
    # A command left running keeps the wait after a turn back. Nothing says when
    # it ends, so it does until the session or the claim ends.
    if ($EventName -ceq 'AfterTool' -and (Test-StrideUserWaitLeftRunning)) {
        [void](Write-StrideUserWaitFile -Path (Join-Path $dir ('.turn-wait.' + $pair + '.shell')) -Text '1')
    }
    # /clear ends the session too, and leaves such a command running.
    if ($EventName -ceq 'SessionEnd' -and -not (Test-StrideUserWaitCleared)) { Remove-StrideUserWaitRecords -Dir $dir -Prefix ('.turn-wait.' + $pair + '.') }
    if ($Mode -ceq 'end' -and (Test-Path -LiteralPath $turn)) {
        # Whatever comes after the end of a turn is the agent going on.
        Remove-Item -Force -LiteralPath $turn -ErrorAction SilentlyContinue
        $gone = $true
    }
    if ($EventName -ceq 'BeforeTool' -and -not $gone -and (Test-StrideUserWaitFresh -Path $mine)) { return }
    # After a completion call the bash twin lets `post` record it first; so here.
    $after = if ($EventName -ceq 'AfterTool') { '1' } else { '0' }
    if (Test-Path -LiteralPath $mine) {
        Remove-Item -Force -LiteralPath $mine -ErrorAction SilentlyContinue
        $gone = $true
    }
    # The turn is over and the task is not: only the user can go on. One that
    # counts already is the same wait and keeps its start.
    if ($Mode -ceq 'stop' -and -not (Test-Path -LiteralPath (Join-Path $dir ('.user-wait-refused.' + $pair))) -and
        (Test-StrideUserWaitTurnEnded) -and -not (Test-StrideTurnWaitCounts -Dir $dir -Path $turn) -and
        (Write-StrideUserWaitFile -Path $turn -Text "$at $gate")) {
        Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay ([string](Get-StrideTurnWaitSecs))
    }
    # The record went away, or an earlier end got no answer.
    if ($gone -or ((Test-Path -LiteralPath $on) -and -not (Get-StrideUserWaitKind -Dir $dir -Prefix $prefix))) {
        Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay $after
    }
}

if ($Phase -eq 'user-wait' -or $Phase -eq 'user-wait-end' -or $Phase -eq 'user-wait-stop') {
    try {
        $uwEvent = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
        $uwMode = if ($Phase -eq 'user-wait') { 'start' } elseif ($Phase -eq 'user-wait-stop') { 'stop' } else { 'end' }
        Invoke-StrideUserWait -Mode $uwMode -EventName $uwEvent | Out-Null
    } catch { }
    exit 0
}
if ($Phase -eq 'user-wait-sync') {
    $uwTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $uwClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    $uwDelay = if ($args.Count -gt 3) { [string]$args[3] } else { '0' }
    try { Sync-StrideUserWait -TaskId $uwTask -ClaimId $uwClaim -Delay $uwDelay | Out-Null } catch { }
    exit 0
}

# Exit early if no phase argument or no .stride.md
if (-not $Phase) { exit 0 }
if (-not (Test-Path $StrideMd)) { exit 0 }

# Read Gemini CLI hook input from stdin, as UTF-8 (Gemini CLI writes UTF-8
# JSON). The automatic $input decodes with the console code page, which on
# Windows PowerShell 5.1 is the OEM one, and turned a non-ASCII attachment
# filename into mojibake and a different local name than the bash half's
# (W2524). $input must not appear at this script's top level at all: a
# reference to it makes the host drain stdin before the first line runs.
# Lines are re-joined with LF exactly as @($input) -join "`n" did; a console
# (not redirected) stdin reads as empty, as $input did.
$RawInput = ''
if ([Console]::IsInputRedirected) {
    try {
        $stdinReader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
        $stdinLines = [regex]::Split($stdinReader.ReadToEnd(), "\r\n|\r|\n")
        $stdinCount = $stdinLines.Count
        if ($stdinCount -gt 0 -and $stdinLines[$stdinCount - 1] -eq '') { $stdinCount-- }
        if ($stdinCount -gt 0) { $RawInput = $stdinLines[0..($stdinCount - 1)] -join "`n" }
    } catch { $RawInput = '' }
}
if (-not $RawInput) { exit 0 }

# --- Extract the Bash command from hook JSON ---
$Command = ''
try {
    $json = $RawInput | ConvertFrom-Json
    $Command = $json.tool_input.command
} catch {
    # Fallback: simple string extraction for "command" : "value"
    if ($RawInput -match '"command"\s*:\s*"([^"]*)"') {
        $Command = $Matches[1]
    }
}

if (-not $Command) { exit 0 }

# (W3264) Before either phase's guard, so both pre and post refresh the key.
try { Write-StrideSessionKey -InputJson $RawInput } catch { }

# =========================================================================
# The stdout-preservation guard (W2183) — Windows half
# =========================================================================
#
# The bash half carries the full rationale. The short version: this port reads a
# Stride response off a `run_shell_command` call's stdout and NOWHERE ELSE -- there is no canonical
# response file here -- so every hiding form is refused, with no target
# exemption. A file-first sibling permits `--output <its canonical file>`; that
# reasoning does not transfer and must not be imported. (W2524) The one -o
# allowed is unrelated to it: a GET of a task attachment into this project's
# .stride/attachments/ (Test-GeminiGuardAttachmentExempt), whose body is not a
# Stride response, for an operator's manual re-fetch only.
#
# THIS HALF EXISTS BECAUSE THE OTHER ONE CANNOT RUN HERE: stride-hook.sh execs
# this script on native Windows BEFORE it reads stdin, so a bash-only guard
# would leave every Windows session unguarded while looking complete.
#
# The four refusal messages are BYTE-IDENTICAL to the bash half's, and the suite
# asserts that. They are fixed literals selected by a switch: the command text
# carries a Bearer token and nothing derived from it may reach a message.
#
# The token is `deny` -- not `block`, which belongs to other runtimes in this
# fleet. Both documented BeforeTool forms are emitted (stdout document and exit
# 2), because neither has been measured against a live CLI from this repository.

$GeminiGuardMaxScan = 65536

function Get-GeminiGuardCmdWord {
    param([string]$Stage)
    foreach ($w in ($Stage -split '\s+')) {
        if ($w -eq '') { continue }
        if ($w -match '=') { continue }
        if ($w -in @('env','command','builtin','exec','nohup','time')) { continue }
        # Compound-command keywords, so a curl inside `if`/`while`/`( )`/`{ }`
        # is still found. Without these the whole segment was skipped.
        if ($w -in @('if','then','elif','else','fi','while','until','do','done','!')) { continue }
        return ($w -split '[\\/]')[-1]
    }
    return ''
}

# Quote blanking with state carried ACROSS NEWLINES, honouring the shell's
# escape asymmetry. Length-preserving, so the raw and blanked views can be cut
# at shared offsets.
function Get-GeminiGuardBlanked {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    $q = ''; $i = 0; $n = $Text.Length
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($q -eq '') {
            if ($c -eq '\') {
                [void]$sb.Append(' ')
                if ($i + 1 -lt $n) { [void]$sb.Append(' '); $i += 2 } else { $i += 1 }
                continue
            }
            if ($c -eq '"' -or $c -eq "'") { $q = $c; [void]$sb.Append(' '); $i += 1; continue }
            [void]$sb.Append($c); $i += 1; continue
        }
        if ($q -eq '"' -and $c -eq '\') {
            [void]$sb.Append(' ')
            if ($i + 1 -lt $n) { [void]$sb.Append(' '); $i += 2 } else { $i += 1 }
            continue
        }
        if ($c -eq $q) { $q = ''; [void]$sb.Append(' '); $i += 1; continue }
        [void]$sb.Append(' '); $i += 1
    }
    return $sb.ToString()
}

# Raw text with every redirect TARGET blanked, for the scope test only: without
# it, `curl https://x/y > /tmp/api/tasks/9/complete` is refused because the
# endpoint appears -- but only where the output was going, never where the
# request was.
function Get-GeminiGuardScopeText {
    param([string]$Raw, [string]$Blanked)
    $out = [System.Text.StringBuilder]::new($Raw)
    $n = $Blanked.Length
    $i = 0
    while ($i -lt $n) {
        if ($Blanked[$i] -ne '>') { $i++; continue }
        $j = $i + 1
        while ($j -lt $n -and ($Blanked[$j] -eq '>' -or $Blanked[$j] -eq '|' -or $Blanked[$j] -eq '&')) { $j++ }
        while ($j -lt $n -and ($Blanked[$j] -eq ' ' -or $Blanked[$j] -eq "`t")) { $j++ }
        while ($j -lt $n -and $Blanked[$j] -notmatch '[\s;|&]') {
            if ($j -lt $out.Length) { $out[$j] = ' ' }
            $j++
        }
        $i = $j
    }
    return $out.ToString()
}

function Get-GeminiGuardEscapedGtBlanked {
    # A `>` the shell never reads as an operator, neutralised so no walk reads it
    # as one either. `--data-urlencode n=a\>` hands curl a LITERAL `>` and
    # redirects nothing; the scope walk used to blank the word after it (the URL,
    # when it stands there) and the redirect rule used to call it a redirect.
    #
    # ODD/EVEN is the distinction a `-replace` cannot make: `\>` is a literal
    # `>`, while `\\>` is an escaped BACKSLASH followed by a real operator. Only
    # an odd run of backslashes escapes the `>`, so the run has to be counted.
    #
    # Length-preserving, like every other pass over this view: the escaping
    # backslash and the `>` become two spaces, so the raw/blanked pairing offsets
    # still line up. Quote state is untouched -- a backslash is blanked only when
    # a `>` follows it, never when a quote does.
    param([string]$Text)
    $out = [System.Text.StringBuilder]::new($Text)
    $n = $Text.Length
    $i = 0
    while ($i -lt $n) {
        if ($Text[$i] -ne '\') { $i++; continue }
        $k = 0
        while ($i + $k -lt $n -and $Text[$i + $k] -eq '\') { $k++ }
        if (($k % 2) -eq 1 -and $i + $k -lt $n -and $Text[$i + $k] -eq '>') {
            $out[$i + $k - 1] = ' '
            $out[$i + $k]     = ' '
        }
        $i = $i + $k
    }
    return $out.ToString()
}

function Get-GeminiGuardRedirectKind {
    param([string]$Segment)
    $n = $Segment.Length
    for ($i = 0; $i -lt $n; $i++) {
        if ($Segment[$i] -ne '>') { continue }
        # The stderr-only exemption is tested FIRST, for the reason given on the
        # bash half: the other order refuses `2>&2`, which leaves the body on
        # stdout.
        $prev = if ($i -gt 0) { $Segment[$i - 1] } else { ' ' }
        if ($prev -eq '>') { continue }
        if ($prev -eq '2') {
            $before = if ($i -gt 1) { $Segment[$i - 2] } else { ' ' }
            if ($before -eq ' ' -or $before -eq "`t" -or $i -eq 1) { continue }
        }
        if ($i + 2 -lt $n -and $Segment.Substring($i, 3) -eq '>&2') { return 'redirect' }
        if ($prev -eq '&') { return 'redirect' }
        return 'redirect'
    }
    return ''
}

# (W2524) The ONE exemption from the -o/--output refusal -- the twin of
# stride-hook.sh's gemini_guard_attachment_exempt, rule for rule; read that
# comment for why each rule exists. Ported from stride's
# Test-StrideAttachmentCurlExempt (W2522) and, like the bash twin,
# deliberately narrower than it (no -w, no @file header, manifest.json in any
# case, no link target, .gitignore required). Defined here, above the guard call,
# because the guard runs before the rest of this script's functions exist. A GET of /api/tasks/<id>/attachments/<id>,
# one simple curl and nothing else (no operator, substitution, unquoted glob or
# $, double-quoted $ other than a plain $NAME or ${NAME}, or empty word),
# every option on the allowlist, exactly one -o/--output, whose target is an
# absolute literal path under this project's .stride/attachments/<dir>/<file>
# (never manifest.json in any case, never a link, and only once the claim
# hook's .gitignore exists). No -w/--write-out and no -H @file (W2524
# exploratory findings). Returns $true only for an exempt command.
function Test-GeminiGuardAttachmentExempt {
    param([string]$Cmd)
    if ($Cmd.Length -gt 4000) { return $false }
    # Quote-aware tokeniser. Any operator, substitution, backtick, newline,
    # unquoted glob or brace character, or unterminated quote means a shape
    # this exemption never admits.
    $words = New-Object System.Collections.ArrayList
    $w = New-Object System.Text.StringBuilder
    $have = $false
    $q = ''
    $n = $Cmd.Length
    for ($i = 0; $i -lt $n; $i++) {
        $c = $Cmd[$i]
        if ($c -eq [char]"`n" -or $c -eq [char]"`r" -or $c -eq [char]'`') { return $false }
        if ($q -eq 's') {
            if ($c -eq [char]"'") { $q = '' } else { [void]$w.Append($c) }
            continue
        }
        if ($q -eq 'd') {
            if ($c -eq [char]'"') { $q = ''; continue }
            if ($c -eq [char]'\' -and ($i + 1) -lt $n) {
                $d = $Cmd[$i + 1]
                if ($d -eq [char]'"' -or $d -eq [char]'\' -or $d -eq [char]'$') { [void]$w.Append($d); $i++; continue }
            }
            # Inside double quotes only a plain $NAME or ${NAME} is one word
            # for certain; "$@", "${a[@]}", "$*" and the rest are refused.
            if ($c -eq [char]'$' -and -not ([regex]'\G(?:[A-Za-z_]|\{[A-Za-z_][A-Za-z0-9_]*\})').Match($Cmd, $i + 1).Success) { return $false }
            [void]$w.Append($c)
            continue
        }
        if ($c -eq [char]' ' -or $c -eq [char]"`t") {
            # An empty word ('' or "") is refused, as in the bash twin.
            if ($have -and $w.Length -eq 0) { return $false }
            if ($have) { [void]$words.Add($w.ToString()); [void]$w.Clear(); $have = $false }
            continue
        }
        $have = $true
        if ($c -eq [char]"'") { $q = 's'; continue }
        if ($c -eq [char]'"') { $q = 'd'; continue }
        if ($c -eq [char]'\') {
            if (($i + 1) -lt $n) { [void]$w.Append($Cmd[$i + 1]); $i++ }
            continue
        }
        # An unquoted $ is refused: the shell would split its expansion into
        # words this function never sees. A variable base must be quoted.
        if ('|&;<>()*?[]{}~$'.IndexOf($c) -ge 0) { return $false }
        [void]$w.Append($c)
    }
    if ($q -ne '') { return $false }
    if ($have -and $w.Length -eq 0) { return $false }
    if ($have) { [void]$words.Add($w.ToString()) }
    if ($words.Count -lt 1 -or $words[0] -cne 'curl') { return $false }

    $outs = 0; $api = 0; $pos = 0; $urlOk = $false; $target = ''; $expect = ''
    $urlRe = '\A(https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})/api/tasks/[0-9]{1,20}/attachments/[0-9]{1,20}\z'
    $flagLong = @('--silent', '--show-error', '--fail', '--fail-with-body', '--globoff',
        '--no-progress-meter', '--compressed', '--create-dirs')
    # No --write-out/-w: its %output{} directive writes a second file
    # anywhere. No @file header value: curl would read headers from a file
    # (W2524 exploratory findings; the bash twin's rule).
    $valueLong = @('--user-agent', '--max-time', '--connect-timeout',
        '--retry', '--max-filesize', '--proto')
    for ($k = 1; $k -lt $words.Count; $k++) {
        $word = [string]$words[$k]
        if ($word -clike '*/api/*') { $api++ }
        if ($expect) {
            if ($expect -eq 'output') { $target = $word }
            elseif ($expect -eq 'method' -and $word -cne 'GET') { return $false }
            elseif ($expect -eq 'header' -and $word.StartsWith('@')) { return $false }
            $expect = ''
            continue
        }
        $eq = $word.IndexOf('=')
        $longName = if ($eq -gt 0) { $word.Substring(0, $eq) } else { $word }
        if ($word -ceq '--output') { $outs++; $expect = 'output' }
        elseif ($word -clike '--output=*') { $outs++; $target = $word.Substring(9) }
        elseif ($word -ceq '--header') { $expect = 'header' }
        elseif ($word -clike '--header=*') { if ($word.Substring(9).StartsWith('@')) { return $false } }
        elseif ($word -ceq '--request') { $expect = 'method' }
        elseif ($word -clike '--request=*') { if ($word.Substring(10) -cne 'GET') { return $false } }
        elseif ($flagLong -ccontains $word) { }
        elseif ($valueLong -ccontains $word) { $expect = 'value' }
        elseif ($eq -gt 0 -and ($valueLong -ccontains $longName)) { }
        elseif ($word -ceq '-' -or $word -clike '--*') { return $false }
        elseif ($word.Length -ge 2 -and $word[0] -eq [char]'-') {
            $cluster = $word.Substring(1)
            for ($j = 0; $j -lt $cluster.Length; $j++) {
                $ch = $cluster[$j]
                $restOf = $cluster.Substring($j + 1)
                if ('sSfg'.IndexOf($ch) -ge 0) { continue }
                if ($ch -ceq [char]'o') {
                    $outs++
                    if ($restOf) { $target = $restOf } else { $expect = 'output' }
                    break
                }
                if ($ch -ceq [char]'X') {
                    if ($restOf) { if ($restOf -cne 'GET') { return $false } } else { $expect = 'method' }
                    break
                }
                # A value-taking short option consumes the rest of the cluster,
                # or the next word, so a value is never read as an option.
                if ($ch -ceq [char]'H') {
                    if ($restOf.StartsWith('@')) { return $false }
                    if (-not $restOf) { $expect = 'header' }
                    break
                }
                if ('Am'.IndexOf($ch) -ge 0) {
                    if (-not $restOf) { $expect = 'value' }
                    break
                }
                return $false
            }
        }
        else {
            $pos++
            if ($word -cmatch $urlRe) { $urlOk = $true }
        }
    }
    if ($expect -or $outs -ne 1 -or $api -ne 1 -or $pos -ne 1 -or -not $urlOk) { return $false }

    try { $root = ([System.IO.Path]::GetFullPath($ProjectDir)).TrimEnd('\', '/') } catch { return $false }
    # A backslash separates path parts only on Windows. Elsewhere it is an
    # ordinary filename character, so a backslash-spelled target would land
    # outside .stride/attachments/ (and its .gitignore): refused there, as the
    # bash twin refuses it (W2524 exploratory finding).
    if ([System.IO.Path]::DirectorySeparatorChar -eq [char]'/' -and $target.Contains('\')) { return $false }
    $t = $target.Replace('\', '/')
    $prefix = $root.Replace('\', '/') + '/.stride/attachments/'
    if (-not $t.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $false }
    $rest = $t.Substring($prefix.Length)
    $slash = $rest.IndexOf('/')
    if ($slash -lt 0) { return $false }
    $dir = $rest.Substring(0, $slash)
    $file = $rest.Substring($slash + 1)
    if ($dir -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { return $false }
    # manifest.json in any letter case: APFS and NTFS fold case.
    if ($file -cnotmatch '\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,163}\z' -or $file -ieq 'manifest.json') { return $false }
    $strideDir = Join-Path $root '.stride'
    $adir = Join-Path $strideDir 'attachments'
    # No link anywhere on the path, the target file included. FileInfo reads
    # the link itself (a dangling one too) on both editions; -1 is "absent".
    foreach ($p in @($strideDir, $adir, (Join-Path $adir $dir), (Join-Path (Join-Path $adir $dir) $file))) {
        $attr = (New-Object System.IO.FileInfo($p)).Attributes
        if ([int]$attr -ne -1 -and ($attr -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
    }
    # A re-fetch only lands in a tree the claim hook made: its .gitignore must
    # already be a regular file, so the download can never be committed.
    $gi = Join-Path $adir '.gitignore'
    $giAttr = (New-Object System.IO.FileInfo($gi)).Attributes
    if ([int]$giAttr -eq -1 -or ($giAttr -band [System.IO.FileAttributes]::ReparsePoint) -or ($giAttr -band [System.IO.FileAttributes]::Directory)) { return $false }
    return $true
}

function Get-GeminiGuardReason {
    param([string]$Raw)
    if ($Raw -notmatch '/api/tasks/') { return '' }
    if ($Raw -notmatch 'curl') { return '' }

    # (W2524) The one sanctioned -o: a manual re-fetch of a task attachment
    # into .stride/attachments/. Judged on the RAW whole command, and only a
    # single simple curl with no pipe or redirect passes, so the rules below
    # have nothing left to judge when this returns early.
    if (Test-GeminiGuardAttachmentExempt $Raw) { return '' }

    $joined = ($Raw -replace "\\\r?\n", ' ')
    $whole = $false
    if ([System.Text.Encoding]::UTF8.GetByteCount($joined) -le $GeminiGuardMaxScan) {
        $scan = Get-GeminiGuardBlanked -Text $joined
    } else {
        # Above the ceiling: stateless AND judged as one unit. Segmenting
        # unblanked text shatters the command on the `;` inside its own payload.
        $scan = $joined
        $whole = $true
    }
    # Neutralise the grouping characters, length-preservingly.
    $scan = ($scan -replace '[()`{}]', ' ')
    # An escaped `>` goes the same way, but it needs a backslash-run count to
    # tell `\>` from `\\>`, so it cannot ride on the -replace above.
    $scan = Get-GeminiGuardEscapedGtBlanked -Text $scan
    if ($scan.Length -ne $joined.Length) { $scan = $joined; $whole = $true }

    $pairs = @()
    if ($whole) {
        $pairs += ,@($joined, $scan)
    } else {
        $start = 0; $i = 0; $n = $scan.Length
        while ($i -lt $n) {
            $two = if ($i + 1 -lt $n) { $scan.Substring($i, 2) } else { '' }
            if ($two -eq '&&' -or $two -eq '||') {
                if ($i -gt $start) { $pairs += ,@($joined.Substring($start, $i - $start), $scan.Substring($start, $i - $start)) }
                $i += 2; $start = $i; continue
            }
            if ($scan[$i] -eq ';' -or $scan[$i] -eq "`n") {
                if ($i -gt $start) { $pairs += ,@($joined.Substring($start, $i - $start), $scan.Substring($start, $i - $start)) }
                $i += 1; $start = $i; continue
            }
            $i += 1
        }
        if ($n -gt $start) { $pairs += ,@($joined.Substring($start, $n - $start), $scan.Substring($start, $n - $start)) }
    }

    foreach ($pair in $pairs) {
        $segRaw = $pair[0]
        $seg    = $pair[1]
        # In WHOLE mode $seg is the unblanked command, so a `>` in a live payload
        # reads as an operator and the token after it -- possibly the URL -- would
        # be blanked out of the scope view, permitting the call on the branch that
        # exists to over-refuse. There the raw text is the scope text. The bash
        # half cuts at the same place, as do both sibling ports (W2184).
        $scopeText = if ($whole) { $segRaw } else { Get-GeminiGuardScopeText -Raw $segRaw -Blanked $seg }
        if ($scopeText -notmatch '/api/tasks/') { continue }

        $sawCurl = $false
        $first = $true
        foreach ($stage in ($seg -split '\|')) {
            $word = Get-GeminiGuardCmdWord -Stage $stage
            $isCurl = ($word -eq 'curl') -or ($whole -and ($stage -match '(^|\s)curl(\s|$)'))
            if ($isCurl) {
                $sawCurl = $true
                $tokens = @($stage -split '\s+' | Where-Object { $_ -ne '' })
                foreach ($tok in $tokens) {
                    # -ceq / -cmatch throughout: PowerShell's default matching is
                    # case-insensitive, and -o versus -O is the whole of this
                    # rule's two kinds.
                    if ($tok -ceq '-O' -or $tok -ceq '--remote-name') { return 'remote' }
                    # Named before the generic --* skip below, for the reason
                    # given on the bash half.
                    if ($tok -ceq '--remote-name-all') { return 'remote' }
                    if ($tok -ceq '-o' -or $tok -ceq '--output') { return 'flag' }
                    if ($tok.StartsWith('--output=')) { return 'flag' }
                    if ($tok.StartsWith('--')) { continue }
                    if ($tok.StartsWith('-')) {
                        if ($tok -cmatch 'O') { return 'remote' }
                        if ($tok -cmatch 'o') { return 'flag' }
                    }
                }
                $first = $false
                continue
            }
            # An ALLOWLIST: anything downstream of curl that is not `tee`
            # consumes the body, and a fixed list silently permits every
            # consumer nobody named. `tee` earns no follow-on exemption here,
            # because nothing reads the file it writes.
            if (-not $first -and $sawCurl -and $word -ne '' -and $word -ne 'tee') {
                return 'pipe'
            }
            $first = $false
        }
        if (-not $sawCurl) { continue }
        $kind = Get-GeminiGuardRedirectKind -Segment $seg
        if ($kind -ne '') { return $kind }
    }
    return ''
}

function Deny-GeminiGuard {
    param([string]$Kind)
    # BYTE-IDENTICAL to the bash half. Fixed strings; the command is never
    # interpolated, because it carries a Bearer token.
    switch ($Kind) {
        'flag'     { $msg = 'Refused by Gemini BeforeTool deny: this writes the Stride response to a file with -o/--output, so it never reaches stdout. This port reads a response off the tool stdout and nowhere else -- there is no canonical response file here to fall back to -- so hiding it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, none of it with an error. Let the body print.' }
        'remote'   { $msg = 'Refused by Gemini BeforeTool deny: -O/--remote-name writes the Stride response to a local file named after the URL, so it never reaches stdout. This port reads a response off the tool stdout and nowhere else -- there is no canonical response file here to fall back to -- so hiding it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, none of it with an error. Let the body print.' }
        'pipe'     { $msg = 'Refused by Gemini BeforeTool deny: piping the Stride response into another command consumes it before this hook reads it. This port reads a response off the tool stdout and nowhere else, so a consumer leaves nothing behind: no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, silently. tee is the only pipe permitted here, because it passes stdout through unchanged; every other command is refused rather than matched against a list of known ones. To inspect a field, let the body print and read it from the response you already have.' }
        'redirect' { $msg = 'Refused by Gemini BeforeTool deny: this redirect takes the Stride response off stdout. This port reads a response off the tool stdout and nowhere else, so redirecting it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, with no error anywhere. A stderr-only redirect (2>, 2>>, 2>&1) is fine and is NOT refused, because it leaves the body where this hook reads it. Let the body print.' }
        default    { return }
    }
    $doc = [ordered]@{ decision = 'deny'; reason = $msg } | ConvertTo-Json -Compress -Depth 3
    [Console]::Out.Write($doc + "`n")
    [Console]::Error.Write($msg + "`n")
    exit 2
}

if ($Phase -eq 'pre') {
    $GeminiGuardHit = Get-GeminiGuardReason -Raw $Command
    if ($GeminiGuardHit -ne '') { Deny-GeminiGuard -Kind $GeminiGuardHit }
}


# --- Determine which Stride hook to run ---
# Routing:
#   post + /api/tasks/claim        → before_doing
#   pre  + /api/tasks/:id/complete → after_doing  (blocks completion if it fails)
#   post + /api/tasks/:id/complete → before_review
#   post + /api/tasks/:id/mark_reviewed → after_review

$HookName = ''
$StrideRoute = $null

# (D516) Whether a command only READS text that names the claim endpoint. The
# twin of gemini_claim_only_read, whose comment holds the reasons.
function Test-ClaimOnlyRead {
    param([string]$Text)
    if ($Text.Length -gt 4096 -or $Text -match '[({`]|\\>') { return $false }
    $readers = @('cd', 'echo', 'grep', 'egrep', 'fgrep', 'rg', 'ag', 'git', 'cat', 'sed', 'head', 'tail', 'less', 'wc', 'sort', 'ls', 'Get-Content', 'Select-String')
    foreach ($part in ($Text.Replace('>&', ' ').Replace('&>', ' ') -split '[;|&\n]')) {
        $word = ($part.Trim() -split '\s+')[0]
        if ($word -and $readers -cnotcontains $word) { return $false }
    }
    return $true
}

switch ($Phase) {
    'post' {
        if ($Command -match '/api/tasks/claim') {
            if (-not (Test-ClaimOnlyRead -Text $Command)) { $HookName = 'before_doing' }
        } elseif ($Command -match '/api/tasks/[^/]+/mark_reviewed') {
            $HookName = 'after_review'
        } elseif ($Command -match '/api/tasks/[^/]+/complete') {
            $HookName = 'before_review'
        }
    }
    'pre' {
        if ($Command -match '/api/tasks/[^/]+/complete') {
            $HookName = 'after_doing'
        }
    }
}

# Not a Stride API call — exit cleanly
if (-not $HookName) { exit 0 }

# --- The claimed task file (W2463, the port of stride W2248) --------------
# Twin of the bash half's task_file_stem / claim_identity_proven /
# write_task_file; the comments there explain why the file exists and what
# proves a response belongs to this claim. Everything below writes to stderr
# only - Gemini parses this script's stdout as its control document.

# The text of the top-level member $Name of the JSON document $Text, with the
# whitespace outside strings dropped. The file has to hold the server's own
# text rather than a ConvertTo-Json re-serialisation: PowerShell 7 turns ISO
# timestamps into DateTime and rewrites them on the way back out, and 5.1
# escapes <, > and &. For the compact JSON the API sends, the result equals the
# bash half's `jq -c '.data'` byte for byte, apart from the letter case of a
# \u escape (jq writes them in lower case), so compare the two files as JSON.
# Returns $null when the member is absent or is not an object.
function Get-TopLevelMemberJson {
    param([string]$Text, [string]$Name)
    if (-not $Text) { return $null }
    $sb = New-Object System.Text.StringBuilder
    $depth = 0; $inStr = $false; $esc = $false
    $wantKey = $false; $strIsKey = $false; $strStart = -1; $pendingKey = $null
    $capturing = $false; $capDepth = 0
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($capturing) {
            if ($inStr) {
                [void]$sb.Append($c)
                if ($esc) { $esc = $false }
                elseif ($c -eq [char]'\') { $esc = $true }
                elseif ($c -eq [char]'"') { $inStr = $false }
                continue
            }
            if ([char]::IsWhiteSpace($c)) { continue }
            if ($capDepth -eq 0 -and $c -ne [char]'{') { return $null }
            [void]$sb.Append($c)
            if ($c -eq [char]'"') { $inStr = $true }
            elseif ($c -eq [char]'{' -or $c -eq [char]'[') { $capDepth++ }
            elseif ($c -eq [char]'}' -or $c -eq [char]']') {
                $capDepth--
                if ($capDepth -eq 0) { return $sb.ToString() }
            }
            continue
        }
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq [char]'\') { $esc = $true }
            elseif ($c -eq [char]'"') {
                $inStr = $false
                if ($strIsKey) { $pendingKey = $Text.Substring($strStart, $i - $strStart); $wantKey = $false }
            }
            continue
        }
        if ($c -eq [char]'"') {
            $inStr = $true; $strIsKey = ($depth -eq 1 -and $wantKey); $strStart = $i + 1
        } elseif ($c -eq [char]'{' -or $c -eq [char]'[') {
            $depth++
            if ($depth -eq 1) { $wantKey = ($c -eq [char]'{') }
        } elseif ($c -eq [char]'}' -or $c -eq [char]']') {
            $depth--
        } elseif ($c -eq [char]',' -and $depth -eq 1) {
            $wantKey = $true
        } elseif ($c -eq [char]':' -and $depth -eq 1) {
            if ($pendingKey -ceq $Name) { $capturing = $true }
            $pendingKey = $null
        }
    }
    return $null
}

# Env-cache value encoding. Both halves read .stride-env-cache as data and take
# only the names in $script:StrideCacheKeys. The claim's title is task-author
# text, so every value this side writes is single-quoted with embedded quotes as '\'' (the bash twin's sq_escape) and
# flattened to one line first. Flattening is the defence for THIS side's
# loader: it splits the file with Get-Content, which treats CR, LF, NEL, LINE
# SEPARATOR and PARAGRAPH SEPARATOR as line ends, so a title carrying any of
# them would otherwise become extra KEY=VALUE records (PATH, BASH_ENV, ...)
# that the loader exports. Port of stride's D280 helpers.
#
# .Replace(), not -replace: -replace's replacement string treats $ specially.
function ConvertTo-ShSingleQuoted {
    param([string]$Value)
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function ConvertTo-FlatEnvValue {
    param([string]$Value)
    return ($Value -replace '[\r\n\u0085\u2028\u2029]', ' ')
}

# The quoted, flattened right-hand side of one cache record.
function ConvertTo-EnvCacheValue {
    param($Value)
    return (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value ([string]$Value)))
}

# The exact inverse of ConvertTo-ShSingleQuoted, for the bulk loader. Not a
# .Trim("'"), which would leave an interior '\'' intact and eat a value's own
# trailing quote. A value without surrounding quotes is returned verbatim; the
# loader refuses such a value before it gets here (D603).
function ConvertFrom-ShSingleQuoted {
    param([string]$Value)
    if ($Value.Length -lt 2) { return $Value }
    if ($Value[0] -ne "'" -or $Value[$Value.Length - 1] -ne "'") { return $Value }
    return $Value.Substring(1, $Value.Length - 2).Replace("'\''", "'")
}

# (D603) The names .stride-env-cache may hold, as in the bash twin's
# STRIDE_CACHE_KEYS. Any other name in it is ignored.
$script:StrideCacheKeys = @(
    'TASK_ID', 'TASK_IDENTIFIER', 'TASK_TITLE', 'TASK_DESCRIPTION', 'TASK_STATUS',
    'TASK_COMPLEXITY', 'TASK_PRIORITY', 'TASK_NEEDS_REVIEW', 'TASK_CLAIM_ID',
    'TASK_BASE_REF', 'TASK_BASE_REF_TRUSTED',
    'BOARD_ID', 'BOARD_NAME', 'COLUMN_ID', 'COLUMN_NAME', 'AGENT_NAME',
    'GOAL_ID', 'GOAL_IDENTIFIER', 'GOAL_TITLE', 'GOAL_DESCRIPTION'
)

# Parse .stride-env-cache lines into Key/Value records for the bulk loader, as
# the bash twin's filter_cache_records does. A record is a known name and one
# complete quoted value, which can span lines; any other is left out, and a
# "KEY=value" line inside a quoted title is never a record of its own. Lines that
# end inside a quote give no records at all.
function Get-EnvCacheRecords {
    param([string[]]$Lines)
    $records = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines) { return @() }
    $inq = $false
    $esc = $false
    $rec = ''
    foreach ($raw in $Lines) {
        $line = ([string]$raw).TrimEnd([char]13)
        if ($inq) { $rec = $rec + "`n" + $line } else { $rec = $line }
        foreach ($ch in $line.ToCharArray()) {
            if ($inq) { if ($ch -eq [char]39) { $inq = $false } }
            elseif ($esc) { $esc = $false }
            elseif ($ch -eq [char]92) { $esc = $true }
            elseif ($ch -eq [char]39) { $inq = $true }
        }
        if ($inq) { continue }
        $eq = $rec.IndexOf('=')
        if ($eq -lt 1) { continue }
        $key = $rec.Substring(0, $eq)
        $value = $rec.Substring($eq + 1)
        if ($script:StrideCacheKeys -cnotcontains $key) { continue }
        if ($value -cnotmatch "\A'[^']*(?:'\\''[^']*)*'\z") { continue }
        # git takes a base that starts with a dash as an option.
        if ($key -ceq 'TASK_BASE_REF' -and $value.StartsWith("'-")) { continue }
        $records.Add([pscustomobject]@{ Key = $key; Value = (ConvertFrom-ShSingleQuoted -Value $value) })
    }
    if ($inq) {
        [Console]::Error.WriteLine('stride-hook: env cache could not be read (unterminated quote); continuing without cached values')
        return @()
    }
    return $records.ToArray()
}

# File-name stem: the identifier when it is 1-64 characters of [A-Za-z0-9_-]
# (-cmatch with \A...\z: a whole-string, case-sensitive test), else the
# non-negative integer id, else '' (write nothing).
function Get-TaskFileStem {
    param($Task)
    if ($null -eq $Task) { return '' }
    $props = $Task.PSObject.Properties.Name
    if (($props -contains 'identifier') -and ($Task.identifier -is [string]) -and
        ($Task.identifier -cmatch '\A[A-Za-z0-9_-]{1,64}\z')) {
        return $Task.identifier
    }
    if ($props -contains 'id') {
        $id = $Task.id
        if (($id -is [int] -or $id -is [long]) -and $id -ge 0) { return [string]$id }
        if (($id -is [string]) -and ($id -cmatch '\A[0-9]{1,20}\z')) { return $id }
    }
    return ''
}

# One spelling of the requested-identifier key: $null when the key does not
# occur, else whether every occurrence carries a clean string value equal to
# $Rid. [ \t\r\n] rather than \s, so this half and jq agree on whitespace.
function Get-ClaimIdentityTier {
    param([string]$Text, [string]$KeyPattern, [string]$ValuePattern, $Rid)
    $k = [regex]::Matches($Text, $KeyPattern).Count
    if ($k -eq 0) { return $null }
    $vals = @([regex]::Matches($Text, $ValuePattern) | ForEach-Object { $_.Groups[1].Value })
    if ($vals.Count -ne $k) { return $false }
    if ($Rid -isnot [string]) { return $false }
    foreach ($v in $vals) { if (-not ($v -ceq $Rid)) { return $false } }
    return $true
}

# Twin of claim_identity_proven: the plain spelling first, the escaped one only
# when the plain one is absent, and with neither the response itself is the
# proof unless $Require is set (the persisted-output path).
function Test-ClaimIdentityProven {
    param($Task, [string]$CommandText, [bool]$Require)
    if ($null -eq $Task) { return $false }
    $rid = $null
    if ($Task.PSObject.Properties.Name -contains 'identifier') { $rid = $Task.identifier }
    if ($null -eq $CommandText) { $CommandText = '' }
    $plain = Get-ClaimIdentityTier -Text $CommandText `
        -KeyPattern '"identifier"[ \t\r\n]*:' `
        -ValuePattern '"identifier"[ \t\r\n]*:[ \t\r\n]*"([^"\\]*)"' -Rid $rid
    if ($null -ne $plain) { return $plain }
    $escaped = Get-ClaimIdentityTier -Text $CommandText `
        -KeyPattern '\\"identifier\\"[ \t\r\n]*:' `
        -ValuePattern '\\"identifier\\"[ \t\r\n]*:[ \t\r\n]*\\"([^"\\]*)\\"' -Rid $rid
    if ($null -ne $escaped) { return $escaped }
    return (-not $Require)
}

# Write $Text (the task's raw JSON text) to .stride/.task-<stem>.json, using
# Write-LoopState's mechanics: staged beside the destination, a BOM-less UTF-8
# encoder and a literal LF, File::Replace / File::Move for the rename with
# Move-Item as the fallback, no temp left behind, never fatal.
function Write-TaskFile {
    param($Task, [string]$Text)
    $stem = Get-TaskFileStem $Task
    if (-not $stem) {
        [Console]::Error.WriteLine('stride-hook: the claimed task has no usable identifier or id; not writing the task file')
        return
    }
    if (-not $Text) {
        [Console]::Error.WriteLine('stride-hook: could not isolate the claimed task text; not writing the task file')
        return
    }
    $_dir = Get-StrideDir
    $dest = Join-Path $_dir (".task-{0}.json" -f $stem)
    try {
        if ((Test-Path -LiteralPath $dest) -and -not (Test-Path -LiteralPath $dest -PathType Leaf)) {
            [Console]::Error.WriteLine('stride-hook: task-file path is not a regular file; not writing the task file')
            return
        }
    } catch { return }
    # Assigned before the try: StrictMode Latest throws on reading an
    # unassigned variable in the catch.
    $_tmp = $null
    try {
        if (-not (Test-Path -LiteralPath $_dir)) {
            New-Item -ItemType Directory -Path $_dir -Force -ErrorAction Stop | Out-Null
        }
        $_tmp = Join-Path $_dir ('task-file.{0}.tmp' -f [System.IO.Path]::GetRandomFileName())
        [System.IO.File]::WriteAllText($_tmp, $Text + "`n", (New-Object System.Text.UTF8Encoding $false))
        Remove-StrideLink -Path $dest
        try {
            if (Test-Path -LiteralPath $dest -PathType Leaf) {
                [System.IO.File]::Replace($_tmp, $dest, $null)
            } else {
                [System.IO.File]::Move($_tmp, $dest)
            }
        } catch {
            Move-StrideStateFile -Tmp $_tmp -Dest $dest
        }
    } catch {
        [Console]::Error.WriteLine('stride-hook: could not write the task file; continuing')
        if ($_tmp) {
            try { Remove-Item -LiteralPath $_tmp -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

# ============================================================================
# (W2524) Task attachments -- the twin of stride-hook.sh's
# download_task_attachments, ported from stride's stride-hook.ps1 (W2522), the
# source of record. The contract is stride's docs/porting-attachments.md; every
# name, cap, reason code and manifest field below comes from it, and the two
# halves write byte-identical manifest.json files for the same claim.
#
# Field values come from the RAW claim text through ConvertFrom-StrideJsonText,
# never ConvertFrom-Json: pwsh 7 turns an ISO 8601 string such as uploaded_at
# into a DateTime, and neither host round-trips a number literal, so a
# re-serialised value would not match what jq writes. Numbers keep their
# literal text; objects keep their key order (a duplicate key keeps its first
# position and its last value, as jq does).
#
# Windows PowerShell 5.1 is the shipping host: no ternary, no ??, no
# -SkipHttpErrorCheck. Requests go through System.Net.HttpWebRequest, which
# behaves the same on 5.1 and 7 for what this needs: AllowAutoRedirect off (a
# 3xx is recorded as http_<code>, so the token never follows a redirect), an
# explicit curl-like UserAgent, and a counted body copy that stops past
# byte_size.
# ============================================================================
$script:AttachmentFileBytes = 26214400
$script:AttachmentMaxFiles = 20
$script:AttachmentTotalBytes = 104857600
$script:AttachmentBudgetSeconds = 120

# Minimal JSON reader. Returns OrderedDictionary for objects, object[] for
# arrays, [string], $true/$false/$null, and a number as a PSCustomObject whose
# one property, StrideJsonNumber, holds the literal text. Throws on malformed
# input; the caller treats a throw as "no attachment list".
$script:StrideJsonNumberRe = New-Object System.Text.RegularExpressions.Regex('\G-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?')
$script:StrideJsonStopChars = [char[]]@([char]'"', [char]'\')

function ConvertFrom-StrideJsonText {
    param([string]$Text)
    $state = @{ s = $Text; i = 0 }
    $value = Read-StrideJsonValue $state
    Skip-StrideJsonSpace $state
    if ($state.i -ne $state.s.Length) { throw 'trailing data' }
    return , $value
}

function Skip-StrideJsonSpace {
    param($State)
    while ($State.i -lt $State.s.Length) {
        $c = $State.s[$State.i]
        if ($c -eq [char]' ' -or $c -eq [char]"`t" -or $c -eq [char]"`n" -or $c -eq [char]"`r") { $State.i++ } else { break }
    }
}

function Read-StrideJsonValue {
    param($State)
    Skip-StrideJsonSpace $State
    if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
    $c = $State.s[$State.i]
    if ($c -eq [char]'{') {
        $State.i++
        $obj = New-Object System.Collections.Specialized.OrderedDictionary
        Skip-StrideJsonSpace $State
        if ($State.i -lt $State.s.Length -and $State.s[$State.i] -eq [char]'}') { $State.i++; return , $obj }
        while ($true) {
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length -or $State.s[$State.i] -ne [char]'"') { throw 'expected key' }
            $key = Read-StrideJsonString $State
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length -or $State.s[$State.i] -ne [char]':') { throw 'expected colon' }
            $State.i++
            $val = Read-StrideJsonValue $State
            $obj[$key] = $val
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
            if ($State.s[$State.i] -eq [char]',') { $State.i++; continue }
            if ($State.s[$State.i] -eq [char]'}') { $State.i++; return , $obj }
            throw 'expected , or }'
        }
    }
    if ($c -eq [char]'[') {
        $State.i++
        $list = New-Object System.Collections.ArrayList
        Skip-StrideJsonSpace $State
        if ($State.i -lt $State.s.Length -and $State.s[$State.i] -eq [char]']') { $State.i++; return , ($list.ToArray()) }
        while ($true) {
            $val = Read-StrideJsonValue $State
            [void]$list.Add($val)
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
            if ($State.s[$State.i] -eq [char]',') { $State.i++; continue }
            if ($State.s[$State.i] -eq [char]']') { $State.i++; return , ($list.ToArray()) }
            throw 'expected , or ]'
        }
    }
    if ($c -eq [char]'"') { return (Read-StrideJsonString $State) }
    # Compare in place rather than taking a Substring of the rest of the text,
    # which would make every scalar cost the length of the document.
    if ([string]::CompareOrdinal($State.s, $State.i, 'true', 0, 4) -eq 0) { $State.i += 4; return $true }
    if ([string]::CompareOrdinal($State.s, $State.i, 'false', 0, 5) -eq 0) { $State.i += 5; return $false }
    if ([string]::CompareOrdinal($State.s, $State.i, 'null', 0, 4) -eq 0) { $State.i += 4; return $null }
    $m = $script:StrideJsonNumberRe.Match($State.s, $State.i)
    if (-not $m.Success -or $m.Length -eq 0) { throw 'unexpected character' }
    $State.i += $m.Length
    return [pscustomobject]@{ StrideJsonNumber = $m.Value }
}

function Read-StrideJsonString {
    param($State)
    $State.i++
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        if ($State.i -ge $State.s.Length) { throw 'unterminated string' }
        # Copy the run up to the next quote or backslash in one call.
        $stop = $State.s.IndexOfAny($script:StrideJsonStopChars, $State.i)
        if ($stop -lt 0) { throw 'unterminated string' }
        if ($stop -gt $State.i) {
            [void]$sb.Append($State.s, $State.i, $stop - $State.i)
            $State.i = $stop
        }
        $c = $State.s[$State.i]
        if ($c -eq [char]'"') { $State.i++; return $sb.ToString() }
        if ($c -eq [char]'\') {
            if ($State.i + 1 -ge $State.s.Length) { throw 'bad escape' }
            $e = $State.s[$State.i + 1]
            $State.i += 2
            switch -CaseSensitive ([string]$e) {
                '"' { [void]$sb.Append('"') }
                '\' { [void]$sb.Append('\') }
                '/' { [void]$sb.Append('/') }
                'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) }
                'n' { [void]$sb.Append([char]10) }
                'r' { [void]$sb.Append([char]13) }
                't' { [void]$sb.Append([char]9) }
                'u' {
                    if ($State.i + 4 -gt $State.s.Length) { throw 'bad unicode escape' }
                    $hex = $State.s.Substring($State.i, 4)
                    if ($hex -notmatch '\A[0-9A-Fa-f]{4}\z') { throw 'bad unicode escape' }
                    [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
                    $State.i += 4
                }
                default { throw 'bad escape' }
            }
            continue
        }
    }
}

function Test-StrideJsonNumber {
    param($Value)
    return ($null -ne $Value -and $Value -is [System.Management.Automation.PSCustomObject] -and
        ($Value.PSObject.Properties.Name -contains 'StrideJsonNumber'))
}

# A JSON number's value as [decimal] when it is integral, else $null. jq's
# `. == floor` test, applied to the literal.
function Get-StrideJsonInteger {
    param($Value)
    if (-not (Test-StrideJsonNumber $Value)) { return $null }
    $d = [decimal]0
    $styles = [System.Globalization.NumberStyles]::Float
    if (-not [decimal]::TryParse($Value.StrideJsonNumber, $styles, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $null }
    if ($d -ne [decimal]::Floor($d)) { return $null }
    return $d
}

# jq -c's string escaping, exactly: \" \\ \b \f \n \r \t, every other control
# character and DEL as \u00xx in lowercase hex, everything else literal.
# ConvertTo-Json cannot be used: 5.1 escapes < > & ' and 7 does not.
function ConvertTo-StrideJsonString {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($code -eq 34) { [void]$sb.Append('\"') }
        elseif ($code -eq 92) { [void]$sb.Append('\\') }
        elseif ($code -eq 8) { [void]$sb.Append('\b') }
        elseif ($code -eq 12) { [void]$sb.Append('\f') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32 -or $code -eq 127) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-StrideJson {
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [string]) { return (ConvertTo-StrideJsonString $Value) }
    if (Test-StrideJsonNumber $Value) { return $Value.StrideJsonNumber }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [decimal]) {
        return $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($k in $Value.Keys) {
            [void]$parts.Add((ConvertTo-StrideJsonString ([string]$k)) + ':' + (ConvertTo-StrideJson $Value[$k]))
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [System.Array]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($v in $Value) { [void]$parts.Add((ConvertTo-StrideJson $v)) }
        return '[' + ($parts -join ',') + ']'
    }
    return (ConvertTo-StrideJsonString ([string]$Value))
}

# The saved name, one '_' per Unicode code point outside A-Za-z0-9._- (a
# surrogate pair is one code point, as jq's explode sees it).
function Get-AttachmentSafeName {
    param($Filename)
    $name = ''
    if ($Filename -is [string]) { $name = $Filename }
    $cut = [Math]::Max($name.LastIndexOf('/'), $name.LastIndexOf('\'))
    if ($cut -ge 0) { $name = $name.Substring($cut + 1) }
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $name.Length) {
        $ch = $name[$i]
        if ([char]::IsHighSurrogate($ch) -and ($i + 1) -lt $name.Length -and [char]::IsLowSurrogate($name[$i + 1])) {
            [void]$sb.Append('_'); $i += 2; continue
        }
        if (($ch -ge [char]'0' -and $ch -le [char]'9') -or ($ch -ge [char]'A' -and $ch -le [char]'Z') -or
            ($ch -ge [char]'a' -and $ch -le [char]'z') -or $ch -eq [char]'-' -or $ch -eq [char]'.' -or $ch -eq [char]'_') {
            [void]$sb.Append($ch)
        } else {
            [void]$sb.Append('_')
        }
        $i++
    }
    $name = $sb.ToString().TrimStart([char]'.')
    if ($name.Length -gt 100) {
        $d = $name.LastIndexOf('.')
        if ($d -gt 0 -and ($name.Length - $d) -le 16) {
            $ext = $name.Substring($d)
            $name = $name.Substring(0, 100 - $ext.Length) + $ext
        } else {
            $name = $name.Substring(0, 100)
        }
    }
    if ($name.Length -eq 0) { $name = 'attachment' }
    return $name
}

# The id as jq's tostring renders it, when it passes the id rule; else ''.
function Get-AttachmentIdString {
    param($Id)
    $s = $null
    if ($Id -is [string]) { $s = $Id }
    elseif (Test-StrideJsonNumber $Id) {
        # A number id must be written as plain digits: jq 1.7 renders 1e3 as
        # "1E+3" where this half keeps the literal, so both halves refuse it.
        if ($Id.StrideJsonNumber -cmatch '\A[0-9]{1,64}\z') { $s = $Id.StrideJsonNumber }
    }
    if ($null -ne $s -and $s -cmatch '\A[A-Za-z0-9-]{1,64}\z') { return $s }
    return ''
}

function Get-AttachmentBudgetSeconds {
    $b = [string]$env:STRIDE_ATTACHMENT_BUDGET_SECONDS
    if ($b -cmatch '\A[0-9]{1,3}\z') {
        $n = [int]$b
        if ($n -le $script:AttachmentBudgetSeconds) { return $n }
    }
    return $script:AttachmentBudgetSeconds
}

function Test-AttachmentDirOk {
    param([string]$Path)
    # FileInfo reads the link itself, a dangling one included, on both
    # editions, where Test-Path can report a dangling link as absent (W2524).
    $attr = (New-Object System.IO.FileInfo($Path)).Attributes
    if ([int]$attr -eq -1) { return $true }
    if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
    return [bool]($attr -band [System.IO.FileAttributes]::Directory)
}

# Remove a task's attachment directory, manifest.json first. Called only after
# Test-AttachmentDirOk passed, so $Path is a real directory and not a link;
# [IO.Directory]::Delete does not follow links inside it on either edition.
function Remove-AttachmentTaskDir {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    try { [System.IO.File]::Delete((Join-Path $Path 'manifest.json')) } catch { }
    try { [System.IO.Directory]::Delete($Path, $true) } catch { }
}

# Write text as UTF-8 without a BOM, staged in $Dir and renamed onto $Dest.
function Write-AttachmentFileAtomic {
    param([string]$Dir, [string]$Dest, [string]$Text)
    $tmp = Join-Path $Dir ('.stage.{0}' -f ([System.IO.Path]::GetRandomFileName()))
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Dest -Force -ErrorAction Stop
        return $true
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

# One GET. Returns the manifest reason, or $null when the body was saved to
# $PartPath with exactly $Size bytes. The token travels only in this request's
# header; a 3xx is not followed.
function Invoke-AttachmentRequest {
    param([string]$Url, [string]$Token, [string]$PartPath, [decimal]$Size, [int]$TimeoutMs, [DateTime]$Deadline)
    $resp = $null
    $stream = $null
    $out = $null
    try {
        # Windows PowerShell 5.1 on an older .NET may not offer TLS 1.2 by
        # default, and the hosted API requires it. Adding it is harmless on 7.
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
        } catch { }
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'curl/8.0 (stride-hook.ps1)'
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        if ($Token) { $req.Headers.Add('Authorization', "Bearer $Token") }
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $code = [int]$_.Exception.Response.StatusCode
                $_.Exception.Response.Close()
                return ('http_{0}' -f $code)
            }
            if ($_.Exception.Status -eq [System.Net.WebExceptionStatus]::Timeout -or
                [DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
            return 'transport'
        }
        $code = [int]$resp.StatusCode
        if ($code -ne 200) { return ('http_{0}' -f $code) }
        if ($resp.ContentLength -gt 0 -and [decimal]$resp.ContentLength -gt $Size) { return 'size_mismatch' }
        $stream = $resp.GetResponseStream()
        $out = [System.IO.File]::Open($PartPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
        $buf = New-Object byte[] 65536
        $total = [decimal]0
        while ($true) {
            # Each read is held to what is left of the budget, so a server that
            # drips bytes cannot stretch one request past the deadline.
            $waitMs = [int][Math]::Floor(($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
            if ($waitMs -le 0) { $req.Abort(); return 'time_budget' }
            $pending = $stream.ReadAsync($buf, 0, $buf.Length)
            if (-not $pending.Wait($waitMs)) { $req.Abort(); return 'time_budget' }
            $n = $pending.Result
            if ($n -le 0) { break }
            $total += $n
            if ($total -gt $Size) { return 'size_mismatch' }
            $out.Write($buf, 0, $n)
            if ([DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
        }
        if ($total -ne $Size) { return 'size_mismatch' }
        return $null
    } catch {
        # A read that ran past the budget surfaces as an IOException or a
        # WebException depending on the host; the clock decides, not the type.
        if ([DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
        return 'transport'
    } finally {
        if ($out) { $out.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($resp) { $resp.Close() }
    }
}

# Download every attachment the proven claim lists. $TaskText is the RAW text
# of the claim's `data` object (never the canonical response file). Never
# throws, never writes to stdout.
function Invoke-TaskAttachmentDownload {
    param([string]$TaskText)
    try {
        $task = ConvertFrom-StrideJsonText $TaskText
    } catch {
        return
    }
    if (-not ($task -is [System.Collections.IDictionary])) { return }
    $stemObj = [pscustomobject]@{ identifier = $task['identifier']; id = $null }
    $tid = $null
    if ((Test-StrideJsonNumber $task['id']) -and ($task['id'].StrideJsonNumber -cmatch '\A[0-9]{1,20}\z')) { $tid = $task['id'].StrideJsonNumber }
    elseif (($task['id'] -is [string]) -and ($task['id'] -cmatch '\A[0-9]{1,20}\z')) { $tid = $task['id'] }
    # Get-TaskFileStem takes ints; the stem is the identifier, else the id text.
    $stem = ''
    if (($task['identifier'] -is [string]) -and ($task['identifier'] -cmatch '\A[A-Za-z0-9_-]{1,64}\z')) { $stem = $task['identifier'] }
    elseif ($null -ne $tid) { $stem = [string]$tid }
    if (-not $stem) { return }
    $root = Join-Path $ProjectDir '.stride'
    $adir = Join-Path $root 'attachments'
    $tdir = Join-Path $adir $stem
    $list = @()
    if ($task.Contains('attachments') -and ($task['attachments'] -is [System.Array])) { $list = $task['attachments'] }
    if (-not (Test-AttachmentDirOk $root) -or -not (Test-AttachmentDirOk $adir) -or -not (Test-AttachmentDirOk $tdir)) {
        if ($list.Count -gt 0) {
            [Console]::Error.WriteLine(('stride: attachments {0}: a .stride, .stride/attachments or task directory is a symlink or not a directory; nothing written' -f $stem))
        }
        return
    }
    if ($list.Count -eq 0) {
        # No attachments: create nothing. A directory left by an EARLIER claim
        # of this task is removed, manifest first, so its manifest can never
        # describe this claim.
        Remove-AttachmentTaskDir $tdir
        return
    }

    # The plan: the five pre-download checks, in the contract's order.
    $entries = New-Object System.Collections.ArrayList
    $accepted = 0
    $acceptedBytes = [decimal]0
    $seenIds = @{}
    $seenNames = @{}
    foreach ($raw in $list) {
        $o = New-Object System.Collections.Specialized.OrderedDictionary
        if ($raw -is [System.Collections.IDictionary]) { $o = $raw }
        $sid = Get-AttachmentIdString $o['id']
        $path = $null
        $url = $o['download_url']
        if ($null -ne $tid -and ($url -is [string]) -and
            ($url -cmatch ('\A/api/tasks/' + $tid + '/attachments/[0-9]{1,20}\z'))) { $path = $url }
        # A byte_size must be written as plain digits, as in the bash half:
        # 64.0 or 64.00000000000000001 is refused in both (W2524).
        $size = $null
        if ((Test-StrideJsonNumber $o['byte_size']) -and ($o['byte_size'].StrideJsonNumber -cmatch '\A[0-9]{1,20}\z')) {
            $size = Get-StrideJsonInteger $o['byte_size']
        }
        $reason = $null
        # An id, or a saved name, an accepted entry already took,
        # case-insensitively, would give two entries one local file, so it is
        # refused as unsafe_id (W2524). The name matters on its own: id "a"
        # with "b-x" and id "a-b" with "x" both save as a-b-x.
        $local = $null
        if ($sid) { $local = $sid + '-' + (Get-AttachmentSafeName $o['filename']) }
        if (-not $sid -or $seenIds.ContainsKey($sid.ToLowerInvariant()) -or $seenNames.ContainsKey($local.ToLowerInvariant())) { $reason = 'unsafe_id' }
        elseif ($null -eq $path) { $reason = 'unsafe_url' }
        elseif ($null -eq $size -or $size -gt $script:AttachmentFileBytes) { $reason = 'too_large' }
        elseif ($accepted -ge $script:AttachmentMaxFiles) { $reason = 'count_cap' }
        elseif (($acceptedBytes + $size) -gt $script:AttachmentTotalBytes) { $reason = 'total_cap' }
        $status = 'skipped'
        if ($null -eq $reason) {
            $status = 'pending'
            $accepted++
            $acceptedBytes += $size
            $seenIds[$sid.ToLowerInvariant()] = $true
            $seenNames[$local.ToLowerInvariant()] = $true
        } else {
            $local = $null
        }
        $sha = $o['sha256']
        $e = New-Object System.Collections.Specialized.OrderedDictionary
        $e['id'] = $o['id']
        $e['filename'] = $o['filename']
        $e['local_file'] = $local
        $e['content_type'] = $o['content_type']
        $e['byte_size'] = $o['byte_size']
        $e['sha256'] = $sha
        $e['comment_id'] = $o['comment_id']
        $e['uploaded_at'] = $o['uploaded_at']
        $e['download_path'] = $path
        $e['status'] = $status
        $e['reason'] = $reason
        [void]$entries.Add([pscustomobject]@{ Entry = $e; Size = $size })
    }

    try {
        if (-not (Test-Path -LiteralPath $adir)) { New-Item -ItemType Directory -Force -Path $adir -ErrorAction Stop | Out-Null }
    } catch {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not create .stride/attachments; nothing written' -f $stem))
        return
    }
    if (-not (Test-AttachmentDirOk $adir)) { return }
    # A .gitignore that is a link is removed rather than renamed onto (a move
    # onto a link to a directory would put the stage file INTO that
    # directory); one that is a directory refuses the run. The bash twin's rule.
    $gitignore = Join-Path $adir '.gitignore'
    $giItem = Get-Item -LiteralPath $gitignore -Force -ErrorAction SilentlyContinue
    if ($null -ne $giItem -and ($giItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        try { [System.IO.File]::Delete($gitignore) } catch { }
        if (Get-Item -LiteralPath $gitignore -Force -ErrorAction SilentlyContinue) {
            try { [System.IO.Directory]::Delete($gitignore) } catch { }
        }
    }
    if ((Test-Path -LiteralPath $gitignore) -and -not (Test-Path -LiteralPath $gitignore -PathType Leaf)) {
        [Console]::Error.WriteLine(('stride: attachments {0}: .stride/attachments/.gitignore is not a regular file; nothing downloaded' -f $stem))
        return
    }
    # A staging file an interrupted earlier run left is not ignored until the
    # .gitignore exists, so a later git add -A would commit it: sweep both
    # halves' staging names, regular files only (never a link).
    foreach ($old in @(Get-ChildItem -LiteralPath $adir -Force -File -ErrorAction SilentlyContinue)) {
        if ($old.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
        if ($old.Name -cmatch '\A\.gitignore\.[A-Za-z0-9]{6}\z' -or $old.Name -cmatch '\A\.stage\.[a-z0-9]{8}\.[a-z0-9]{3}\z') {
            try { [System.IO.File]::Delete($old.FullName) } catch { }
        }
    }
    # A missing .gitignore is created in place, exclusively (CreateNew), so no
    # staging file exists in the window before it; one already holding exactly
    # '*' is left alone. Only a wrong one is staged and renamed.
    $giBytes = [byte[]](42, 10)
    if (-not (Test-Path -LiteralPath $gitignore)) {
        $fs = $null
        try {
            $fs = New-Object System.IO.FileStream($gitignore, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
            $fs.Write($giBytes, 0, 2)
        } catch { } finally { if ($null -ne $fs) { $fs.Dispose() } }
    }
    $giOk = $false
    try {
        $giNow = Get-Item -LiteralPath $gitignore -Force -ErrorAction Stop
        if (-not ($giNow.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and -not $giNow.PSIsContainer) {
            $have = [System.IO.File]::ReadAllBytes($gitignore)
            $giOk = ($have.Length -eq 2 -and $have[0] -eq 42 -and $have[1] -eq 10)
        }
    } catch { $giOk = $false }
    if (-not $giOk -and -not (Write-AttachmentFileAtomic -Dir $adir -Dest $gitignore -Text "*`n")) {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not write .stride/attachments/.gitignore; nothing downloaded' -f $stem))
        return
    }
    # A re-claim replaces the directory, the old manifest FIRST, so a reader
    # never sees a manifest naming files that are already gone.
    Remove-AttachmentTaskDir $tdir
    try {
        New-Item -ItemType Directory -Path $tdir -ErrorAction Stop | Out-Null
    } catch {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not create the task directory; nothing downloaded' -f $stem))
        return
    }
    if (-not (Test-AttachmentDirOk $tdir)) { return }

    # The URL and token come from .stride_auth.md only. Plain http is allowed
    # only for a loopback API URL; anything else, or no token, fetches nothing.
    $auth = Read-HeartbeatAuth
    $api = $auth.Url
    $token = $auth.Token
    $apiOk = $false
    if ($api -cmatch '\Ahttps://.') { $apiOk = $true }
    elseif ($api -cmatch '\Ahttp://(localhost|127\.0\.0\.1)(:[0-9]*)?\z') { $apiOk = $true }
    if (-not $token) { $apiOk = $false }
    $budget = Get-AttachmentBudgetSeconds
    # The manifest reports the contract budget; the deadline is ALSO held
    # inside Gemini's 300 s AfterTool timeout (hooks/hooks.json), measured from
    # this hook's start, because a hook killed mid-download loses its stdout.
    $left = 285 - [int][Math]::Floor(([DateTime]::UtcNow - $script:HookStartUtc).TotalSeconds)
    if ($left -gt $budget) { $left = $budget }
    $deadline = [DateTime]::UtcNow.AddSeconds($left)
    foreach ($item in $entries) {
        $e = $item.Entry
        if ($e['status'] -ne 'pending') { continue }
        $leftMs = [int][Math]::Floor(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if ($leftMs -le 0) { $e['status'] = 'skipped'; $e['reason'] = 'time_budget'; $e['local_file'] = $null; continue }
        $part = Join-Path $tdir ('.part.{0}' -f ([System.IO.Path]::GetRandomFileName()))
        $reason = 'transport'
        if ($apiOk) {
            $reason = Invoke-AttachmentRequest -Url ($api + $e['download_path']) -Token $token -PartPath $part `
                -Size $item.Size -TimeoutMs $leftMs -Deadline $deadline
        }
        if ($null -eq $reason) {
            $want = $e['sha256']
            $got = ''
            try { $got = (Get-FileHash -LiteralPath $part -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant() } catch { $got = '' }
            if (-not ($want -is [string]) -or -not $got -or ($got -cne $want)) { $reason = 'sha256_mismatch' }
        }
        if ($null -eq $reason) {
            try {
                Move-Item -LiteralPath $part -Destination (Join-Path $tdir $e['local_file']) -Force -ErrorAction Stop
                $e['status'] = 'downloaded'
                continue
            } catch { $reason = 'transport' }
        }
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        $e['status'] = 'failed'; $e['reason'] = $reason; $e['local_file'] = $null
    }

    $taskMeta = New-Object System.Collections.Specialized.OrderedDictionary
    if (Test-StrideJsonNumber $task['id']) { $taskMeta['id'] = $task['id'] } else { $taskMeta['id'] = $null }
    if ($task['identifier'] -is [string]) { $taskMeta['identifier'] = $task['identifier'] } else { $taskMeta['identifier'] = $null }
    $caps = New-Object System.Collections.Specialized.OrderedDictionary
    $caps['file_bytes'] = $script:AttachmentFileBytes
    $caps['files'] = $script:AttachmentMaxFiles
    $caps['total_bytes'] = $script:AttachmentTotalBytes
    $caps['budget_seconds'] = $budget
    $manifest = New-Object System.Collections.Specialized.OrderedDictionary
    $manifest['manifest_version'] = 1
    $manifest['task'] = $taskMeta
    $manifest['caps'] = $caps
    $manifest['attachments'] = [object[]]@($entries | ForEach-Object { $_.Entry })
    if (-not (Write-AttachmentFileAtomic -Dir $tdir -Dest (Join-Path $tdir 'manifest.json') -Text ((ConvertTo-StrideJson $manifest) + "`n"))) {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not write manifest.json' -f $stem))
        return
    }
    $ok = @($entries | Where-Object { $_.Entry['status'] -eq 'downloaded' }).Count
    $sk = @($entries | Where-Object { $_.Entry['status'] -eq 'skipped' }).Count
    $fl = @($entries | Where-Object { $_.Entry['status'] -eq 'failed' }).Count
    [Console]::Error.WriteLine(('stride: attachments {0}: {1} downloaded, {2} skipped, {3} failed' -f $stem, $ok, $sk, $fl))
}

# --- (D516) The claim reply inside a claim command's mixed output ---
# The twin of the same section in stride-hook.sh, whose comments hold the
# reasons: find the one claim reply in what THIS call printed, before anything
# reads it, and warn when the claim ends without its id. Never reads a response
# an earlier call saved.

# Byte-identical to STRIDE_CLAIM_WARNING in stride-hook.sh.
$script:StrideClaimWarning = "Stride: the hook could not save a claim id from this claim command. If the claim succeeded, it gets no heartbeats and no step events, so it can expire during the work, and its .stride/.task-<IDENTIFIER>.json may be missing. To repair it, append two lines to .stride-env-cache, TASK_ID='<data.id>' and TASK_CLAIM_ID='<claim_id>', with both values from this claim's own reply, only if each is a whole number (digits only). Next time, let the claim command print nothing but the reply."

# Walks the object whose first key opens after part $Index of the text split on
# `"`. Returns the part it closes in and the offset just past it; Part is 0
# when it is not JSON and -1 when the text ends first.
function Find-ClaimObjectEnd {
    param([string[]]$Parts, [int]$Index)
    $last = $Parts.Count - 1
    $depth = 1
    $k = $Index
    while ($true) {
        # A string: parts $k+1 on, up to the first quote that is not escaped.
        for ($k++; $k -lt $last; $k++) {
            if ($Parts[$k].IndexOf([char]10) -ge 0) { return @{ Part = 0; End = 0; At = $k } }
            $slashes = $Parts[$k].Length - $Parts[$k].TrimEnd([char]92).Length
            if ($slashes % 2 -eq 0) { break }
        }
        if ($k -ge $last) { return @{ Part = -1; End = 0; At = $k } }
        $k++
        $t = $Parts[$k]
        if ($t -cnotmatch '\A[ \t\r\n]*[\]:,}]') {
            $atEnd = ($k -eq $last -and $t -cmatch '\A[ \t\r\n]*\z')
            return @{ Part = $(if ($atEnd) { -1 } else { 0 }); End = 0; At = $k }
        }
        for ($j = 0; $j -lt $t.Length; $j++) {
            $c = $t[$j]
            if ($c -eq '{' -or $c -eq '[') { $depth++ }
            elseif ($c -eq '}' -or $c -eq ']') {
                $depth--
                if ($depth -eq 0) { return @{ Part = $k; End = $j + 1; At = $k } }
            }
            elseif ("-+0123456789.eEtrufalsn:, `t`r`n".IndexOf($c) -lt 0) { return @{ Part = 0; End = 0; At = $k } }
        }
        if ($k -ge $last) { return @{ Part = -1; End = 0; At = $k } }
        if ($t -cnotmatch '[{,:\[][ \t\r\n]*\z') { return @{ Part = 0; End = 0; At = $k } }
    }
}

# Every top-level JSON object in the text, raw, and whether one was broken.
# An object inside a broken or cut-off one is never returned. CutAt is how many
# objects came before the last broken one.
function Get-ClaimJsonObject {
    param([string]$Text)
    $parts = $Text.Split([char]34)
    $found = @()
    $cut = $false
    $cutAt = -1
    $strict = $false
    $spent = 0
    $limit = 20 * $parts.Count
    $i = 0
    while ($i -lt $parts.Count - 1) {
        $m = [regex]::Match($parts[$i], '\{[ \t\r\n]*\z')
        if ($m.Success) {
            $pre = $parts[$i].Substring(0, $m.Index)
            $lineStart = if ($pre) { $pre.EndsWith("`n", [StringComparison]::Ordinal) } else { $i -eq 0 }
            $nested = ($pre -cmatch '[:,\[][ \t\r\n]*\z' -and $pre -cmatch '\A[\]\[{},:+0-9.eEtrufalsn \t\r\n-]*\z')
            if ($nested) { $strict = $true; $cut = $true; $cutAt = $found.Count }
            elseif ($lineStart -or -not $strict) {
                $end = Find-ClaimObjectEnd -Parts $parts -Index $i
                if ($end.Part -gt 0 -and $parts[$end.Part].Substring($end.End) -cmatch '\A[ \t\r\n]*[\]},:]') {
                    $strict = $true
                    $cut = $true
                    $cutAt = $found.Count
                    $parts[$end.Part] = $parts[$end.Part].Substring($end.End)
                    $i = $end.Part
                    continue
                }
                if ($end.Part -gt 0) {
                    $raw = @($parts[$i].Substring($m.Index))
                    if ($end.Part - $i -gt 1) { $raw += $parts[($i + 1)..($end.Part - 1)] }
                    $raw += $parts[$end.Part].Substring(0, $end.End)
                    $found += ($raw -join '"')
                    $parts[$end.Part] = $parts[$end.Part].Substring($end.End)
                    $i = $end.Part
                    continue
                }
                $strict = $true
                $cut = $true
                $cutAt = $found.Count
                # A failed walk may read far, so stop once such walks have read
                # the text 20 times over.
                $spent += $end.At - $i
                if ($spent -gt $limit) { break }
            }
        }
        $i++
    }
    return @{ Objects = $found; Cut = $cut; CutAt = $cutAt }
}

# A named member of a parsed object, or $null when it is absent. The names are
# piped because {} has none, and the comma keeps a one-item array an array.
function Get-ClaimMember {
    param($Object, [string]$Name)
    if ($Object -isnot [PSCustomObject]) { return $null }
    if (@($Object.PSObject.Properties | ForEach-Object { $_.Name }) -cnotcontains $Name) { return $null }
    if ($Object.$Name -is [array]) { return , $Object.$Name }
    return $Object.$Name
}

# Whether the object reports an error: a null, false or empty member does not.
function Test-ClaimFailed {
    param($Object)
    foreach ($name in @('error', 'errors')) {
        $v = Get-ClaimMember $Object $name
        if ($null -eq $v -or (($v -is [bool] -or $v -is [string]) -and -not $v)) { continue }
        if ($v -is [array] -and $v.Count -eq 0) { continue }
        if ($v -is [PSCustomObject] -and @($v.PSObject.Properties).Count -eq 0) { continue }
        return $true
    }
    return $false
}

function Test-ClaimNumber {
    param($Value)
    return (($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or ($Value -is [decimal]))
}

# Reads a claim command's whole output. Kind is one of reply (it carries a
# claim_id), reply-old (an older server's), refused (the server's error body)
# and unreadable; Raw is the JSON to keep; Clean says the output was that one
# document and nothing else.
function Get-ClaimOutputKind {
    param([string]$Text)
    $doc = $null
    $clean = $false
    if ($Text -and $Text.Trim()) { try { $doc = $Text | ConvertFrom-Json; $clean = $true } catch { $clean = $false } }
    # The pipeline unwraps a one-item array, which jq does not read as a reply.
    if ($clean -and $Text.TrimStart().StartsWith('[', [StringComparison]::Ordinal)) {
        return @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' }
    }
    if ($clean) {
        $kind = 'unreadable'
        $dataId = Get-ClaimMember (Get-ClaimMember $doc 'data') 'id'
        $bareId = Get-ClaimMember $doc 'id'
        $cid = Get-ClaimMember $doc 'claim_id'
        if ($null -ne $cid -and ($null -ne $dataId -or $null -ne $bareId)) { $kind = 'reply' }
        elseif ($null -ne $dataId) { $kind = 'reply-old' }
        elseif ($null -eq $bareId -and $null -eq $cid -and (Test-ClaimFailed $doc)) { $kind = 'refused' }
        return @{ Kind = $kind; Raw = $Text; Clean = $true; ClaimId = [string]$cid }
    }
    # Mixed output is judged more strictly than a lone document; see the bash
    # twin. The same reply printed twice is one reply, and an error body after
    # the reply means the reply is not this call's.
    $none = @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' }
    $scan = Get-ClaimJsonObject -Text $Text
    $reply = $null
    $replyKey = ''
    $replyAt = 0
    $at = 0
    $lastError = $null
    $refusedLast = $false
    foreach ($raw in $scan.Objects) {
        $at++
        $o = $null
        $refusedLast = $false
        try { $o = $raw | ConvertFrom-Json } catch { continue }
        $id = Get-ClaimMember (Get-ClaimMember $o 'data') 'id'
        $cid = Get-ClaimMember $o 'claim_id'
        if ((Test-ClaimNumber $id) -and
            ((Test-ClaimNumber $cid) -or ((Get-ClaimMember (Get-ClaimMember $o 'hook') 'name') -ceq 'before_doing'))) {
            $key = "$id $cid"
            if ($null -ne $reply -and $key -cne $replyKey) { return $none }
            if ($null -eq $reply) {
                $replyKey = $key
                $replyAt = $at
                $reply = @{ Kind = $(if ($null -eq $cid) { 'reply-old' } else { 'reply' }); Raw = $raw; Clean = $false; ClaimId = [string]$cid }
            }
            $lastError = $null
        } elseif ($null -eq $cid -and (Test-ClaimFailed $o)) {
            $lastError = $raw
            $refusedLast = $true
        }
    }
    # A broken object after the reply may be this call's own reply, cut off, and
    # the whole one an earlier claim's: see claim_cut_after in the bash twin.
    if ($null -ne $reply) { if ($null -eq $lastError -and $scan.CutAt -lt $replyAt) { return $reply } else { return $none } }
    if ($refusedLast -and -not $scan.Cut) { return @{ Kind = 'refused'; Raw = $lastError; Clean = $false; ClaimId = '' } }
    return $none
}

# The file the host moved this call's large output to, or ''. Only a notice that
# OPENS the output is believed; its words are read as loosely as
# the claim branch's Shape 4 reads them.
function Get-ClaimPersistedOutputFile {
    param([string]$Text)
    foreach ($line in ($Text -split "`n")) {
        if ($line -cmatch '\A[ \t]*(<persisted-output>)?[ \t\r]*\z') { continue }
        if ($line -match '\A[^/\\]*saved to[^/\\]*?(/.*?|[A-Za-z]:[\\/].*?)"?[ \t\r]*\z') {
            $path = $Matches[1]
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }
        return ''
    }
    return ''
}

# Sets $script:ClaimOutputKind and returns the hook input to use from here on:
# the same input, or one holding the claim reply alone when other text
# surrounded it. The identity gate is untouched and still decides; a reply read
# out of a saved-output file sets $script:ClaimFromFile, because the input then
# no longer shows the notice that makes the gate ask for a named identifier.
$script:ClaimOutputKind = ''
$script:ClaimFromFile = $false
$script:ClaimWarningDue = $false
$script:ClaimProven = $false
function Convert-ClaimHookInput {
    param([string]$InputJson)
    $script:ClaimOutputKind = 'unreadable'
    $in = $InputJson | ConvertFrom-Json
    $resp = Get-ClaimMember $in 'tool_response'
    $out = $resp
    # Moved: the reply is not where the claim branch below looks for it.
    $moved = $false
    if ($resp -is [PSCustomObject]) {
        if (@($resp.PSObject.Properties | ForEach-Object { $_.Name }) -ccontains 'stdout') { $out = $resp.stdout; $moved = ($out -isnot [string]) }
        # Gemini's documented shape; see the bash twin.
        elseif ((Get-ClaimMember $resp 'llmContent') -is [string]) { $out = $resp.llmContent; $moved = $true }
    }
    $text = ''
    if ($out -is [string]) { $text = $out }
    elseif ($null -ne $out) { $text = $out | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue }
    # No output still goes through the claim branch, which clears the earlier
    # claim's id from the cache.
    if (-not $text) {
        $in | Add-Member -Force -NotePropertyName 'tool_response' -NotePropertyValue ([PSCustomObject]@{ stdout = '' })
        return ($in | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue)
    }
    $file = Get-ClaimPersistedOutputFile -Text $text
    if ($file) {
        $script:ClaimFromFile = $true
        $moved = $true
        $text = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
    }
    $found = Get-ClaimOutputKind -Text $text
    if ($found.Kind -ceq 'reply') {
        # A new claim always has a new id: the cached one means the command
        # printed an earlier claim's reply and none of its own.
        $known = (Read-HeartbeatCache).ClaimId
        if ($known -and $known -ceq $found.ClaimId) { $found = @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' } }
    }
    if ($found.Clean) {
        $script:ClaimOutputKind = $found.Kind
        if (-not $moved) { return $InputJson }
    }
    $in.tool_response = [PSCustomObject]@{ stdout = $found.Raw }
    $new = $in | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue
    $script:ClaimOutputKind = $found.Kind
    return $new
}

# Whether this claim ends without its id in the env cache.
function Test-ClaimIdLost {
    param([string]$ClaimId)
    if ($script:ClaimOutputKind -ceq 'reply-old' -or $script:ClaimOutputKind -ceq 'refused') { return $false }
    return (-not ($ClaimId -and (Read-HeartbeatCache).ClaimId -ceq $ClaimId))
}

# The section's JSON with the warning added at its root, or the warning alone
# when no section printed.
function Add-ClaimWarningJson {
    param([string]$SectionJson)
    $head = '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"' + $script:StrideClaimWarning +
        '"},"systemMessage":"' + $script:StrideClaimWarning + '"'
    if ($SectionJson.StartsWith('{', [StringComparison]::Ordinal)) { return ($head + ',' + $SectionJson.Substring(1)) }
    return ($head + '}')
}

# First take the claim reply out of whatever else the command printed, so every
# reader below, the server's hook env included, sees that reply alone.
if ($Phase -eq 'post' -and $HookName -eq 'before_doing') {
    try { $RawInput = Convert-ClaimHookInput -InputJson $RawInput } catch { $script:ClaimOutputKind = 'unreadable' }
}

# --- Environment variable caching ---
# After a successful claim (before_doing), extract task metadata from the API
# response and cache it. All subsequent hooks load the cache so .stride.md
# commands can reference $TASK_IDENTIFIER, $TASK_TITLE, etc.

if ($HookName -eq 'before_doing') {
    try {
        $json = $RawInput | ConvertFrom-Json
        $response = Get-ClaimMember $json 'tool_response'
        if ($response) {
            $taskJson = $null
            # Piped, not .Properties.Name, which throws on an object with no
            # members in strict mode and skipped this whole block (D516).
            $responseProps = @($response.PSObject.Properties | ForEach-Object { $_.Name })
            # (W2463) The raw text $taskJson was parsed from, for the task
            # file; $null when tool_response arrived as an object (Shape 3).
            $taskRawText = $null
            $taskIsBare = $false
            $taskFromPersisted = $false
            # (W3252, port of stride W3188) The root object of THIS call's own
            # response (shapes 1-3), where claim_id sits beside `data`. Shape 4
            # never sets it: a persisted reply that can be read is moved into
            # stdout before this block (D516), as in the bash twin.
            $claimRoot = $null

            # Shape 1: host wraps API JSON inside tool_response.stdout as a string
            if ($response -is [PSCustomObject] -and $responseProps -contains 'stdout') {
                try {
                    $innerObj = $response.stdout | ConvertFrom-Json
                    # (W2463) Property reads guarded by name, as Shape 3 does:
                    # under StrictMode Latest, reading .data on a bare task
                    # object throws, so a bare object never reached the
                    # .id branch here although the bash half accepts it.
                    $innerProps = @()
                    if ($innerObj -is [PSCustomObject]) { $innerProps = $innerObj.PSObject.Properties.Name }
                    if (($innerProps -contains 'data') -and $innerObj.data -and
                        ($innerObj.data -is [PSCustomObject]) -and
                        ($innerObj.data.PSObject.Properties.Name -contains 'id') -and $innerObj.data.id) {
                        $taskJson = $innerObj.data
                        $taskRawText = [string]$response.stdout
                        $claimRoot = $innerObj
                    } elseif (($innerProps -contains 'id') -and $innerObj.id) {
                        $taskJson = $innerObj
                        $taskRawText = [string]$response.stdout
                        $taskIsBare = $true
                        $claimRoot = $innerObj
                    }
                } catch {
                    # stdout not parseable — fall through
                }
            }

            # Shape 2: tool_response is a JSON-encoded string
            if (-not $taskJson -and $response -is [string]) {
                try {
                    $responseObj = $response | ConvertFrom-Json
                    # (W2463) Guarded by name for the same reason as Shape 1.
                    $responseObjProps = @()
                    if ($responseObj -is [PSCustomObject]) { $responseObjProps = $responseObj.PSObject.Properties.Name }
                    if (($responseObjProps -contains 'data') -and $responseObj.data -and
                        ($responseObj.data -is [PSCustomObject]) -and
                        ($responseObj.data.PSObject.Properties.Name -contains 'id') -and $responseObj.data.id) {
                        $taskJson = $responseObj.data
                        $taskRawText = $response
                        $claimRoot = $responseObj
                    } elseif (($responseObjProps -contains 'id') -and $responseObj.id) {
                        $taskJson = $responseObj
                        $taskRawText = $response
                        $taskIsBare = $true
                        $claimRoot = $responseObj
                    }
                } catch {
                    # Response not parseable JSON — skip caching
                }
            }

            # Shape 3: raw API JSON object directly in tool_response.
            # Guard property access by name first — under Set-StrictMode Latest,
            # reading a non-existent property (e.g. .data on the stdout-wrapper
            # object) throws, which would otherwise abort the whole caching block
            # before the persisted-output fallback and base-ref refresh run.
            if (-not $taskJson -and $response -is [PSCustomObject]) {
                if (($responseProps -contains 'data') -and (Get-ClaimMember $response.data 'id')) {
                    $taskJson = $response.data
                    $claimRoot = $response
                } elseif (($responseProps -contains 'id') -and $response.id) {
                    $taskJson = $response
                    $taskIsBare = $true
                    $claimRoot = $response
                }
            }

            # Shape 4: persisted-output file fallback (W1087, mirrors the bash
            # Shape 4). When the claim response is large, the host writes the
            # tool output to a file and leaves only a "Full output saved to:
            # <absolute path>" notice in stdout. Recover the API JSON by reading
            # that file. The path is harness-controlled, so require an existing
            # regular file and parse it with ConvertFrom-Json only — never
            # invoke, dot-source, or write to it.
            if (-not $taskJson) {
                $notice = $null
                if ($response -is [PSCustomObject] -and $responseProps -contains 'stdout') {
                    $notice = $response.stdout
                } elseif ($response -is [string]) {
                    $notice = $response
                }
                if ($notice -and ($notice -imatch 'saved to')) {
                    # Keep the path from its first "/" to end of the notice line so
                    # a path containing spaces survives; tolerate a wrapping quote.
                    $noticeLine = ($notice -split "`n" | Where-Object { $_ -imatch 'saved to' } | Select-Object -First 1)
                    if ($noticeLine) {
                        $persistPath = '/' + ($noticeLine -replace '^[^/]*/', '')
                        $persistPath = ($persistPath.TrimEnd()) -replace '"$', ''
                        if (Test-Path -LiteralPath $persistPath -PathType Leaf) {
                            try {
                                $persistRaw = [string](Get-Content -LiteralPath $persistPath -Raw -ErrorAction SilentlyContinue)
                                $persistObj = $persistRaw | ConvertFrom-Json
                                # Guard property access by name (StrictMode) so an
                                # id-only persisted payload caches identity lines
                                # exactly as the bash reference does, rather than
                                # throwing and falling through to the base-ref-only
                                # refresh.
                                $persistProps = $persistObj.PSObject.Properties.Name
                                if (($persistProps -contains 'data') -and $persistObj.data -and $persistObj.data.id) {
                                    $taskJson = $persistObj.data
                                    $taskRawText = $persistRaw
                                    $taskFromPersisted = $true
                                } elseif (($persistProps -contains 'id') -and $persistObj.id) {
                                    $taskJson = $persistObj
                                    $taskRawText = $persistRaw
                                    $taskIsBare = $true
                                    $taskFromPersisted = $true
                                }
                            } catch {
                                # persisted file not parseable JSON — fall through
                            }
                        }
                    }
                }
            }

            # (D142) This block refreshes IDENTITY only. TASK_BASE_REF is
            # deliberately NOT written here: the ## before_doing section has not
            # run yet, and its `git pull` moves HEAD — a base captured now would
            # anchor the diff at the PRE-pull commit and span another clone's
            # pulled work (D132/W1678). Invoke-FinalizeBeforeDoing writes the
            # base (and the dirty baseline) after the section finishes.
            # A `data` list is no task: .id reads through it, so check the type (D516).
            if ($taskJson -is [PSCustomObject]) {
                # (W2463) The claimed task file - see the bash half's call site.
                # In its own try, ahead of the cache write, so neither failure
                # can skip the other's work.
                try {
                    if (-not (Test-ClaimIdentityProven -Task $taskJson -CommandText $Command -Require ($taskFromPersisted -or $script:ClaimFromFile))) {
                        # (D516) Any other kind gets the claim warning below, which
                        # also names the task file: one line for one cause.
                        if ($script:ClaimOutputKind -ceq 'reply-old' -or $script:ClaimOutputKind -ceq 'refused') {
                            [Console]::Error.WriteLine('stride-hook: the claim response is not proven to be the task this claim asked for; not writing the task file')
                        }
                    } else {
                        $script:ClaimProven = $true
                        # (W3252, port of stride W3188) The claim's claim_id,
                        # kept as TASK_CLAIM_ID for the heartbeat - from THIS
                        # call's own response, and only once it proved the
                        # identity, as the bash twin does. It sits at the
                        # envelope root beside `hook`. Only a positive whole
                        # number counts.
                        if (($claimRoot -is [PSCustomObject]) -and
                            ($claimRoot.PSObject.Properties.Name -contains 'claim_id') -and
                            (($claimRoot.claim_id -is [int]) -or ($claimRoot.claim_id -is [long])) -and
                            ($claimRoot.claim_id -gt 0)) {
                            $script:TaskClaimId = [string]$claimRoot.claim_id
                            # (W3333) The pair the claim finished step event names.
                            $ownId = [string]$taskJson.id
                            if ($ownId -cmatch '^[0-9]{1,18}\z') { $script:TaskOwnerId = $ownId }
                        }
                        $taskText = $null
                        if ($taskRawText) {
                            if ($taskIsBare) {
                                $taskText = Get-TopLevelMemberJson -Text ('{"data":' + $taskRawText + '}') -Name 'data'
                            } else {
                                $taskText = Get-TopLevelMemberJson -Text $taskRawText -Name 'data'
                            }
                        } else {
                            # Shape 3: an object tool_response has no raw text,
                            # so this is the one path that re-serialises (and
                            # can therefore differ from the server's bytes).
                            $taskText = $taskJson | ConvertTo-Json -Depth 100 -Compress
                        }
                        # The scanner takes the FIRST top-level `data`, while
                        # ConvertFrom-Json keeps the last; write only text whose
                        # own id is the parsed task's id, so a duplicated key
                        # cannot file one object under another's name.
                        $textId = ''
                        if ($taskText) {
                            try {
                                $textObj = $taskText | ConvertFrom-Json
                                if ($textObj -is [PSCustomObject] -and ($textObj.PSObject.Properties.Name -contains 'id')) { $textId = [string]$textObj.id }
                            } catch { $textId = '' }
                        }
                        if ($textId -and ($textId -eq [string]$taskJson.id)) {
                            $null = Write-TaskFile -Task $taskJson -Text $taskText
                            # (W2524) The attachment list comes from this same
                            # proven RAW text, never the lossy ConvertTo-Json
                            # fallback (which would re-render numbers and
                            # dates), so an object-shaped tool_response
                            # downloads nothing.
                            if ($taskRawText) { $script:AttachmentTaskText = $taskText }
                        } else {
                            [Console]::Error.WriteLine('stride-hook: the isolated task text does not carry the claimed id; not writing the task file')
                        }
                    }
                } catch {
                    [Console]::Error.WriteLine('stride-hook: could not record the task file; continuing')
                }

                # Identity lines ONLY — overwriting the whole cache here also
                # strips any inherited TASK_BASE_REF / TASK_BASE_REF_TRUSTED.
                # Quoted and flattened: see ConvertTo-EnvCacheValue.
                $cacheLines = @(
                    "TASK_ID=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'id'))
                    "TASK_IDENTIFIER=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'identifier'))
                    "TASK_TITLE=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'title'))
                    "TASK_STATUS=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'status'))
                    "TASK_COMPLEXITY=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'complexity'))
                    "TASK_PRIORITY=" + (ConvertTo-EnvCacheValue (Get-ClaimMember $taskJson 'priority'))
                )
                if ($script:TaskClaimId -match '^[0-9]{1,18}\z') {
                    $cacheLines += "TASK_CLAIM_ID=" + (ConvertTo-ShSingleQuoted -Value $script:TaskClaimId)
                }
                $null = Write-StrideStateFile -Dest $EnvCache -Text (($cacheLines -join "`n") + "`n")
                if (-not (Test-StrideDirOk)) {
                    # The claim's own commands still get its values, from these lines.
                    $script:ClaimCacheLines = $cacheLines
                    [Console]::Error.WriteLine('stride-hook: .stride is a link or not a folder, so it is not used and nothing is recorded')
                }
            } elseif (Test-Path $EnvCache) {
                # (W1086/D142) No parseable response and no usable persisted
                # file: keep the existing TASK_ identity lines (a later
                # completion can still recover TASK_ID) but STRIP the inherited
                # TASK_BASE_REF (and its trust marker) NOW — even if this process
                # dies before Invoke-FinalizeBeforeDoing rewrites it, a base from
                # a previous task or session must never survive a claim.
                $preserved = @(Get-Content $EnvCache -Encoding UTF8 | Where-Object { $_ -notmatch '^TASK_BASE_REF=' -and $_ -notmatch '^TASK_BASE_REF_TRUSTED=' -and $_ -notmatch '^TASK_CLAIM_ID=' })
                if ($preserved.Count -gt 0) {
                    $null = Write-StrideStateFile -Dest $EnvCache -Text (($preserved -join "`n") + "`n")
                } else {
                    Remove-Item -Force $EnvCache -ErrorAction SilentlyContinue
                }
            }

            # A claim always opens a new task window: clear the previous task's
            # snapshot, upload state (W1095 — a stale 2xx would suppress the
            # before_review self-heal retry), and dirty baseline unconditionally.
            Remove-Item -Force (Join-Path $ProjectDir '.stride-changed-files.json') -ErrorAction SilentlyContinue
            Remove-Item -Force (Join-Path $ProjectDir '.stride-diff-upload-state') -ErrorAction SilentlyContinue
            Remove-Item -Force (Join-Path $ProjectDir '.stride-dirty-baseline') -ErrorAction SilentlyContinue
        }
    } catch {
        # Caching failure is non-fatal
    }

    # (D516) Say so when this claim ends without its id: nothing else shows it.
    try { $script:ClaimWarningDue = Test-ClaimIdLost -ClaimId $script:TaskClaimId } catch { $script:ClaimWarningDue = $true }

    # (W2144) Deliberately OUTSIDE the try/catch above: the three sibling
    # clears sit inside it, so an exception anywhere in the env-cache parse
    # skips them. This one must be reached on EVERY claim, including one whose
    # response body is unparsable, which is what makes it match the bash half
    # (where the clears sit under no error trap at all).
    #
    # The clear is UNCONDITIONAL - it runs on a failed claim, an empty-queue
    # claim and an unparsable claim body alike. The most common failed claim is
    # against an empty Ready queue, which is how essentially every session ends;
    # a record preserved there is byte-identical to one left by an agent that
    # completed and never claimed again, yet a gate must refuse in the second
    # case and must not in the first. An over-eager clear costs only a missed
    # gate, and missed is the safe side.
    #
    # Announced on failure, unlike the silent siblings: their staleness is
    # benign, a stale loop state is the one direction this design calls
    # dangerous. Gemini requires JSON-only stdout, so it goes to stderr.
    try {
        if (Test-Path -LiteralPath $LoopStateFile) {
            Remove-Item -LiteralPath $LoopStateFile -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $LoopStateFile) {
                [Console]::Error.WriteLine("stride-hook: could not clear the loop state at $LoopStateFile; a stale completion record remains")
            }
        }
    } catch { }
}

# Load cached env vars if available (all hooks benefit from this)
if ($script:ClaimCacheLines -or (Test-Path $EnvCache)) {
    $cacheText = $script:ClaimCacheLines
    if (-not $cacheText) { $cacheText = @(Get-Content $EnvCache -Encoding UTF8) }
    # (D603) Only known names, each with one complete quoted value.
    foreach ($rec in (Get-EnvCacheRecords -Lines $cacheText)) {
        [System.Environment]::SetEnvironmentVariable($rec.Key, $rec.Value, 'Process')
    }
}

# PUT the on-disk snapshot to /api/tasks/<id>/changed_files as the
# transport-encoded envelope {"changed_files":{"encoding":"base64",
# "data":"<b64>"}} so an edge request filter does not misread a unified code
# diff as an attack and drop the upload (D61). The raw file bytes are
# encoded directly so the wire body carries no recognizable source text.
# Returns the HTTP status code as a string ('000' on transport failure),
# warns on stderr for non-2xx, and never throws. Mirror of stride-hook.sh's
# upload_changed_files_snapshot (W1094) — shared by Invoke-FinalizeAfterDoing
# and the before_review self-heal.
function Invoke-ChangedFilesUpload {
    param([string]$TaskId, [string]$ApiBase, [string]$Token)
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'
    $httpCode = '000'
    try {
        # (D603) What a link of that name points at is never read as the diff.
        if (Test-StrideLink -Path $snapshotPath) { throw 'the snapshot is a link' }
        if (-not (Test-StrideDirOk)) { throw '.stride is not used' }
        $bytes = [System.IO.File]::ReadAllBytes($snapshotPath)
        # D67: defensively strip the hook's OWN root artifacts from the snapshot
        # before upload. The bash capture already excludes them, but this ps1
        # may PUT a snapshot produced by an older/unfiltered capture or one that
        # was committed into the repo. Match only the exact repo-root paths — a
        # same-named file in a subdirectory has a path prefix and is kept. Only
        # re-encode when an artifact was actually dropped, so an already-clean
        # snapshot uploads byte-for-byte as before; an unparseable snapshot
        # falls through to the raw bytes unchanged.
        try {
            $entries = @([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json)
            # (W1457) Hard name exclusions (.stride.md, .stride_auth.md — the
            # auth file must NEVER be uploaded — and the baseline artifact),
            # plus the claim-time dirty-baseline exclusion: entries whose path
            # was already dirty at claim AND whose file is hash-identical now
            # are pre-existing unrelated edits, not task work. Hash mismatch,
            # deletion, or unhashable -> keep (include when in doubt).
            $dirtyBaseline = Read-DirtyBaseline
            # (D142) Paths that differ between TASK_BASE_REF and HEAD are
            # COMMITTED task work — the task's auto-commit contains them, so the
            # baseline filter below must never drop them (D137 silently lost 4
            # tracked edits and an untracked migration whose content matched
            # their claim-time hashes after the auto-commit).
            $committedRange = @()
            $cfBase = [System.Environment]::GetEnvironmentVariable('TASK_BASE_REF', 'Process')
            if ($cfBase) {
                try {
                    $committedRange = @(& git -C $ProjectDir diff --name-only $cfBase HEAD 2>$null)
                    if ($LASTEXITCODE -ne 0) { $committedRange = @() }
                } catch {
                    $committedRange = @()
                }
            }
            $filtered = @($entries | Where-Object {
                if ($_.path -eq '.stride-diff-upload-state' -or
                    $_.path -eq '.stride-changed-files.json' -or
                    $_.path -eq '.stride-dirty-baseline' -or
                    $_.path -eq '.stride-env-cache' -or
                    $_.path -eq '.stride.md') { return $false }
                # (D603) The credentials file at any depth, in any letter case. git
                # quotes a path with special characters, so a quote may follow it.
                if ($_.path -match '(^"?|/)\.stride_auth\.md"?\z') { return $false }
                # And under another name, which a link can give it.
                if ($Token -and ([string]$_.diff).Contains($Token)) { return $false }
                if ($dirtyBaseline -and $dirtyBaseline.ContainsKey($_.path)) {
                    # (D142) Committed-range override: a path the task's commits
                    # contain is task work by definition — never baseline-excluded.
                    if ($committedRange -contains $_.path) { return $true }
                    $blHash = $dirtyBaseline[$_.path]
                    if ($blHash -eq 'unhashable') { return $true }
                    $full = Join-Path $ProjectDir $_.path
                    if (Test-Path -LiteralPath $full -PathType Leaf) {
                        $curHash = (& git -C $ProjectDir hash-object -- $_.path 2>$null | Out-String).Trim()
                        if ($LASTEXITCODE -ne 0 -or -not $curHash) { return $true }
                    } else {
                        $curHash = 'absent'
                    }
                    return ($curHash -ne $blHash)
                }
                return $true
            })
            if ($filtered.Count -ne $entries.Count) {
                # One entry at a time: -AsArray does not exist in Windows
                # PowerShell 5.1, where it threw and the unfiltered snapshot went out.
                $filteredJson = '[' + (@($filtered | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 10 -Compress }) -join ',') + ']'
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($filteredJson)
            }
        } catch {
            # Snapshot not parseable as the expected array — keep the raw bytes,
            # (D603) but never when they may hold the credentials file.
            $raw = [System.Text.Encoding]::UTF8.GetString($bytes)
            if ($raw -match '\.stride_auth\.md' -or ($Token -and $raw.Contains($Token))) { throw }
        }
        $b64 = [System.Convert]::ToBase64String($bytes)
        $body = @{ changed_files = @{ encoding = 'base64'; data = $b64 } } |
            ConvertTo-Json -Depth 5 -Compress
        $resp = Invoke-WebRequest `
            -Uri "$ApiBase/api/tasks/$TaskId/changed_files" `
            -Method Put `
            -Body $body `
            -ContentType 'application/json' `
            -Headers @{ Authorization = "Bearer $Token" } `
            -UseBasicParsing -TimeoutSec 30 -MaximumRedirection 0 -ErrorAction Stop
        $httpCode = "$([int]$resp.StatusCode)"
    } catch {
        # A non-2xx answer throws too, and carries the real status code. A
        # transport failure (connection refused, DNS, timeout) has no answer:
        # '000', matching the bash twin's `|| printf '000'`.
        $_resp = $null
        try { $_resp = $_.Exception.Response } catch { $_resp = $null }
        if ($_resp -and $_resp.StatusCode) {
            $httpCode = "$([int]$_resp.StatusCode)"
        } else {
            $httpCode = '000'
        }
    }
    # Surface a failed upload instead of dropping it silently. The diff is
    # non-fatal to completion, so we warn rather than abort.
    # (W2993) A 2xx means the server holds the diff, so the local copy in the
    # working tree has done its job and is removed. Any other outcome ('000',
    # a non-2xx) keeps it for the before_review retry.
    if ($httpCode -notmatch '^2') {
        [Console]::Error.WriteLine(
            "stride-hook: changed_files upload failed (HTTP $httpCode) for task $TaskId")
    } else {
        Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
    }
    return $httpCode
}

# Record the outcome of a changed_files PUT attempt (W1094) so the
# before_review self-heal can verify it on a fresh timeout budget. Task id
# and HTTP code ONLY — never the URL or bearer token (the file lives
# untracked in the project root alongside the other .stride artifacts).
function Write-DiffUploadState {
    param([string]$TaskId, [string]$HttpCode)
    # Best-effort: a failed state write must never block the hook.
    $null = Write-StrideStateFile -Dest (Join-Path $ProjectDir '.stride-diff-upload-state') `
        -Text "task_id=$TaskId`nhttp_code=$HttpCode`n"
}

# Fire-and-forget upload of the per-file diff snapshot to the Stride server.
# Mirror of stride-hook.sh's finalize_after_doing PUT path. The URL and token
# come from .stride_auth.md only (Read-HeartbeatAuth), never from the agent's
# command (D603). Silently no-ops if any prerequisite
# is missing (snapshot file, URL, token, TASK_ID) so behavior degrades to the
# legacy on-disk-only snapshot.
# (D127) Resolve the authoritative task id for the CURRENT completion from the
# /complete or /mark_reviewed URL in the command, independent of the env cache.
# Mirror of stride-hook.sh's task_id_from_command. Those URLs always carry
# /api/tasks/<id>/<action>, so the changed_files upload targets the task the
# agent is actually completing even when a hidden claim left a STALE TASK_ID in
# the env cache — the confirmed empty-changed_files root cause (G321/D126: the
# diff was PUT to the previous task). Returns '' for the claim path (whose URL
# has no id); callers fall back to the env-cache TASK_ID then.
function Get-TaskIdFromCommand {
    param([string]$CommandText)
    if ($CommandText -match '/api/tasks/([0-9]+)/(?:complete|mark_reviewed)') {
        return $Matches[1]
    }
    return ''
}

# (W2993) Should this completion send no diff at all? True only when the
# server said the task needs no review: TASK_NEEDS_REVIEW is "false" (or "0",
# in any case) in the env cache the claim response wrote, or in the server's
# hook env for this phase, which overrides the cache. An ABSENT or empty flag
# is NOT false: an older server never sends it, and treating that as "skip"
# would guess, so it uploads and the server's own discard rule decides. The
# flag is read only from that environment, never from task text. Mirror of
# stride-hook.sh's task_skips_diff_upload.
#
# -TaskId is the task being completed (the /complete URL's id). The cache holds
# ONE last-write-wins TASK_NEEDS_REVIEW, written beside TASK_ID by the same
# claim, so after a nested claim or a stale one (D127) the flag may be another
# task's. The skip is honoured only when the cache's TASK_ID is that task;
# otherwise this returns $false ("upload"), the safe default.
function Test-TaskSkipsDiffUpload {
    param([string]$TaskId)
    $v = [System.Environment]::GetEnvironmentVariable('TASK_NEEDS_REVIEW', 'Process')
    if (-not $v) { return $false }
    $cacheTask = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process')
    if (-not $TaskId -or $cacheTask -ne $TaskId) { return $false }
    # Blanks and single quotes are stripped from both ends only, never from the
    # middle - the same set the bash twin strips ([[:space:]] plus ').
    $v = $v.Trim([char[]]@(' ', "`t", "`n", "`r", "`v", "`f", "'"))
    return ($v -eq 'false' -or $v -eq '0')
}

function Invoke-FinalizeAfterDoing {
    if ($HookName -ne 'after_doing') { return }
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'

    # (D127) Target the task id from the /complete URL, not the env cache, so a
    # stale TASK_ID from a hidden claim response cannot route the diff to the
    # wrong task. Fall back to the env-cache TASK_ID only if the URL carries no id.
    # (W2993) Resolved first, because the no-review gate below needs it.
    $taskId = Get-TaskIdFromCommand -CommandText $Command
    if (-not $taskId) { $taskId = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process') }

    # (W2993) A task that needs no review sends no diff: no PUT and no
    # upload-state record, and a snapshot left on disk is removed so nothing in
    # the working tree still holds this diff.
    if (Test-TaskSkipsDiffUpload -TaskId $taskId) {
        Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
        return
    }

    if (-not (Test-Path $snapshotPath)) { return }

    $auth = Read-HeartbeatAuth
    $apiBase = $auth.Url
    $token = $auth.Token
    if (-not $apiBase -or -not $token -or -not $taskId) { return }

    $httpCode = Invoke-ChangedFilesUpload -TaskId $taskId -ApiBase $apiBase -Token $token
    # (W1094) Record the outcome after EVERY PUT attempt so the before_review
    # self-heal can verify it on a fresh timeout budget. A skipped PUT
    # (missing preconditions) deliberately writes nothing: missing state
    # means "no healthy upload on record" and the retry re-checks the same
    # preconditions itself.
    Write-DiffUploadState -TaskId $taskId -HttpCode $httpCode
}

# (D142) Rewrite TASK_BASE_REF — and re-record the dirty baseline — AFTER the
# ## before_doing section has run. Mirror of stride-hook.sh's
# finalize_before_doing: the section's `git pull` moves HEAD, so a base captured
# before it anchors the after_doing diff at the PRE-pull commit and the snapshot
# spans another clone's pulled work (the D132/W1678 incident). Called from the
# main flow right after Invoke-StrideSection returns for the before_doing route,
# regardless of the section's exit code (the claim already succeeded — AfterTool
# cannot veto it). Skips silently when HEAD is unresolvable (not a git repo) —
# the pre-section strip already removed any inherited TASK_BASE_REF in that case.
function Invoke-FinalizeBeforeDoing {
    if ($HookName -ne 'before_doing') { return }
    $baseRef = ''
    try {
        $rev = & git -C $ProjectDir rev-parse HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $rev) { $baseRef = ($rev | Out-String).Trim() }
    } catch {
        $baseRef = ''
    }
    if (-not $baseRef) { return }
    try {
        # TASK_BASE_REF_TRUSTED marks a base written by THIS post-before_doing
        # capture (the task branch point by construction) — the bash twin's
        # resolve_snapshot_base skips its branch-point rule for marked bases so a
        # workflow that pushes its own task commits before completing stays safe.
        $preserved = @()
        if (Test-Path $EnvCache) {
            $preserved = @(Get-Content $EnvCache -Encoding UTF8 | Where-Object { $_ -notmatch '^TASK_BASE_REF=' -and $_ -notmatch '^TASK_BASE_REF_TRUSTED=' })
        }
        $newLines = $preserved + ("TASK_BASE_REF=" + (ConvertTo-EnvCacheValue $baseRef)) + "TASK_BASE_REF_TRUSTED='1'"
        $null = Write-StrideStateFile -Dest $EnvCache -Text (($newLines -join "`n") + "`n")
        [System.Environment]::SetEnvironmentVariable('TASK_BASE_REF', $baseRef, 'Process')
        [System.Environment]::SetEnvironmentVariable('TASK_BASE_REF_TRUSTED', '1', 'Process')
        # (W1457→D142) The dirty baseline moves with the base capture: post-pull
        # paths hashed against the post-pull tree, so the exclusion set and the
        # diff anchor can never disagree.
        Write-DirtyBaseline -BaseRef $baseRef
    } catch {
        # Best-effort — a failed rewrite must never block the hook.
    }
}

# (W1094) Self-heal for the changed_files upload — mirror of
# stride-hook.sh's self_heal_changed_files_upload. The after_doing gate can
# burn the whole hook budget, killing the process before or during the
# snapshot PUT — or the PUT itself returned non-2xx. before_review (AfterTool
# on the same completion curl) runs on a FRESH budget, so it verifies the
# recorded outcome and re-PUTs the on-disk snapshot when no healthy upload is
# on record for the current task. Best-effort: never throws, never changes
# the hook's exit semantics. Unlike the bash twin this script has no capture
# step — the on-disk snapshot is the source of truth, so the retry re-uploads
# it as-is.
function Invoke-SelfHealChangedFilesUpload {
    if ($HookName -ne 'before_review') { return }
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'
    if (-not (Test-Path $snapshotPath)) { return }
    # (D127) Prefer the task id from the /complete URL over the env-cache TASK_ID
    # so the self-heal re-PUTs to the CORRECT task even after a stale claim.
    $taskId = Get-TaskIdFromCommand -CommandText $Command
    if (-not $taskId) { $taskId = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process') }
    if (-not $taskId) { return }
    # (W2993) A task that needs no review sends no diff. Checked once the
    # target task is known, so a flag that belongs to another task never
    # suppresses this one's heal. Not optional: the skipped finalize wrote no
    # state file, and a missing state file would otherwise read as a failed
    # upload and send the diff here instead.
    if (Test-TaskSkipsDiffUpload -TaskId $taskId) { return }

    # Healthy 2xx recorded for THIS task → do not re-upload (snapshot
    # semantics anchor at after_doing time; avoid pointless API load).
    # Missing file, different task id, or non-2xx/empty code → retry.
    $stateFile = Join-Path $ProjectDir '.stride-diff-upload-state'
    $stateTask = ''
    $stateCode = ''
    if (Test-Path $stateFile) {
        try {
            foreach ($line in Get-Content -Path $stateFile -Encoding UTF8) {
                if ($line -match '^task_id=(.*)$' -and -not $stateTask) { $stateTask = $Matches[1] }
                if ($line -match '^http_code=(.*)$' -and -not $stateCode) { $stateCode = $Matches[1] }
            }
        } catch {
            # Unreadable state degrades to "retry".
        }
    }
    if ($stateTask -eq $taskId -and $stateCode -match '^2') { return }

    $auth = Read-HeartbeatAuth
    $apiBase = $auth.Url
    $token = $auth.Token
    if (-not $apiBase -or -not $token) { return }

    $httpCode = Invoke-ChangedFilesUpload -TaskId $taskId -ApiBase $apiBase -Token $token
    Write-DiffUploadState -TaskId $taskId -HttpCode $httpCode
    # (W1658) before_review is the LAST retry. A non-2xx here means the diff is
    # definitively lost for this task — surface it loudly (distinct from the
    # per-attempt warning) and mark the state file unresolved so the failure is
    # actionable and never silently swallowed. A later successful PUT overwrites
    # the state file, clearing the mark.
    if ($httpCode -notmatch '^2') {
        [Console]::Error.WriteLine("stride-hook: CHANGED_FILES UPLOAD UNRESOLVED for task $taskId (HTTP $httpCode) after the before_review retry — the review will show NO file diffs. Re-run the changed_files PUT to recover.")
        # Best-effort: a failed marker write must never block the hook.
        $null = Write-StrideStateFile -Dest (Join-Path $ProjectDir '.stride-diff-upload-state') -Text "unresolved=yes`n" -Append
    }
}

# (W1456) Shell-semantics line-continuation check for the bash-section parser
# — mirror of line_continues in stride-hook.sh. Returns $true when the LOGICAL
# line ends in a backslash that escapes the newline: unescaped and not inside
# single quotes. Inside single quotes a backslash is a literal character; a
# trailing `\\` is an escaped backslash, not a continuation. Callers pass the
# accumulated logical line so quote state carries across joins.
function Test-LineContinues {
    param([string]$Line)

    $i = 0
    $state = 'none'
    while ($i -lt $Line.Length) {
        $c = $Line[$i]
        if ($state -eq 'single') {
            if ($c -eq "'") { $state = 'none' }
            $i++
        } elseif ($c -eq '\') {
            if (($i + 1) -eq $Line.Length) { return $true }
            $i += 2
        } elseif ($state -eq 'double') {
            if ($c -eq '"') { $state = 'none' }
            $i++
        } else {
            if ($c -eq "'") { $state = 'single' }
            elseif ($c -eq '"') { $state = 'double' }
            $i++
        }
    }
    return $false
}

# --- Parse and execute one .stride.md hook section ---
# Mirror of stride-hook.sh:run_stride_section. Takes a section name and
# returns 0 on no-op / all-success, 2 on first failure. Emits structured
# success/failed JSON via [Console]::Out.WriteLine so the function's
# return value stays a clean int (PowerShell function output otherwise
# collects pipeline writes into the caller's variable, which would
# pollute `$rc = Invoke-StrideSection ...` and break the -ne 0 gate).
# Get-Content reads wrapped in @() so .Count is safe under
# Set-StrictMode -Version Latest when commands produce no output.
function Invoke-StrideSection {
    param([string]$Section)

    $rawContent = Get-Content $StrideMd -Raw -Encoding UTF8
    $rawContent = $rawContent -replace "`r`n", "`n"
    $sectionLines = $rawContent -split "`n"

    $secCommands = ''
    $secFound = $false
    $secCapture = $false

    foreach ($rawLine in $sectionLines) {
        $line = $rawLine.TrimEnd("`r")

        if ($line -match '^## (.+)$') {
            if ($secFound) { break }
            $heading = $Matches[1].TrimEnd()
            if ($heading -eq $Section) { $secFound = $true }
            continue
        }

        if ($secFound) {
            if ($line -match '^```bash') {
                $secCapture = $true
                continue
            }
            if ($line -match '^```') {
                if ($secCapture) { break }
                continue
            }
            if ($secCapture) {
                $secCommands += $line + "`n"
            }
        }
    }

    if (-not $secCommands.Trim()) {
        Invoke-FinalizeAfterDoing
        return 0
    }

    # (W1456) Join backslash-continued physical lines into logical lines first
    # (the backslash-newline pair is removed, per shell semantics); trimming
    # and comment/blank skipping apply to logical lines AFTER joining. Mirror
    # of the stride-hook.sh loop.
    $secCmdList = @()
    $secPending = ''
    foreach ($cmd in ($secCommands -split "`n")) {
        $cmd = $cmd.TrimEnd("`r")
        if ($secPending) {
            $cmd = $secPending + $cmd
            $secPending = ''
        } else {
            # Comments never continue: '#' lexes to end-of-line in shell, so a
            # trailing backslash on a standalone comment line is inert — skip
            # it here so it cannot swallow the next command.
            if ($cmd.TrimStart().StartsWith('#')) { continue }
        }
        if (Test-LineContinues -Line $cmd) {
            $secPending = $cmd.Substring(0, $cmd.Length - 1)
            continue
        }
        $trimmedCmd = $cmd.TrimStart()
        if (-not $trimmedCmd) { continue }
        if ($trimmedCmd.StartsWith('#')) { continue }
        $secCmdList += $trimmedCmd
    }
    # Trailing backslash on the section's last line — emit the accumulated
    # command with the marker already stripped; never hang or drop it.
    if ($secPending) {
        $trimmedCmd = $secPending.TrimStart()
        if ($trimmedCmd -and -not $trimmedCmd.StartsWith('#')) {
            $secCmdList += $trimmedCmd
        }
    }

    if ($secCmdList.Count -eq 0) {
        Invoke-FinalizeAfterDoing
        return 0
    }

    Set-Location $ProjectDir

    # Early per-file diff snapshot upload (W1093 parity, ported in W1095) —
    # the after_doing section runs the full quality gate, and the hook
    # timeout can kill this process mid-loop, silently losing the diff
    # upload. PUT the snapshot BEFORE the first command executes; the
    # post-loop call below is KEPT as a refresh once the gate succeeds. A
    # bare call is safe: Invoke-FinalizeAfterDoing gates internally on the
    # GLOBAL $HookName (so the after_goal reuse of this function stays
    # inert), emits nothing on stdout, and never throws.
    Invoke-FinalizeAfterDoing

    # (W3284) While the claim is held, after_doing and before_review report
    # started here and finished or failed below. $null keeps the pipeline clean.
    $script:GeminiOutcomeTimedOut = $false
    try { $null = Start-StrideHookOutcome -Section $Section } catch { }

    $secCompletedCmds = @()
    # Parallel to $secCompletedCmds: one object per successful command holding
    # its tail-truncated stdout/stderr, folded into the success JSON's
    # commands_output array (D65). Keeps passing-gate output off Console.Error
    # so the host does not render it under a false hook-error label.
    $secCmdOutputs = @()
    $secStartTime = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    # (W1455) Millisecond wall clock for duration_ms reporting; the seconds
    # clock above stays for any whole-second bookkeeping.
    $secStartMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $secCmdIndex = 0
    $secCmdTotal = $secCmdList.Count

    foreach ($execTrimmed in $secCmdList) {
        # (W3252, port of stride W3189) Between commands - never before the
        # first - heartbeat when one is due by the 60-second rule, as the bash
        # twin's run_stride_section does. It never reads stdin or prints, and
        # never changes the section's output or exit code.
        if ($secCmdIndex -gt 0) { try { $null = Invoke-StrideHeartbeat -Activity $Section } catch { } }
        $secStdoutFile = [System.IO.Path]::GetTempFileName()
        $secStderrFile = [System.IO.Path]::GetTempFileName()

        try {
            # ProcessStartInfo.ArgumentList passes each element as an exact
            # argv entry on every platform. Start-Process -ArgumentList must
            # NOT be used here: it joins the elements into a single string,
            # which .NET on Unix re-splits on whitespace, so a multi-word
            # command reaches bash -c mangled and its output is lost.
            $secPsi = [System.Diagnostics.ProcessStartInfo]::new()
            $secPsi.FileName = 'bash'
            $secPsi.ArgumentList.Add('-c')
            $secPsi.ArgumentList.Add($execTrimmed)
            $secPsi.RedirectStandardOutput = $true
            $secPsi.RedirectStandardError = $true
            $secPsi.UseShellExecute = $false
            $secPsi.WorkingDirectory = (Get-Location).Path
            # (W1519) Re-add empty-valued keys the Process env block cannot
            # hold, so user commands see them defined-but-empty per the Step 6
            # env matrix contract (prevents ${VAR?} / set -u aborts).
            foreach ($emptyKey in $script:StrideEmptyEnvKeys) {
                $secPsi.Environment[$emptyKey] = ''
            }
            $proc = [System.Diagnostics.Process]::Start($secPsi)
            # Drain both pipes concurrently: a synchronous ReadToEnd on
            # stdout would deadlock if the child fills the stderr pipe
            # buffer (~64KB) while its stdout is still open — gate commands
            # like `mix compile` can emit that much warning text.
            $secOutTask = $proc.StandardOutput.ReadToEndAsync()
            $secErrTask = $proc.StandardError.ReadToEndAsync()
            $null = Wait-GeminiSectionCommand -Proc $proc -Section $Section -StartMs $secStartMs -Command $execTrimmed
            $secProcStdout = $secOutTask.Result
            $secProcStderr = $secErrTask.Result
            Set-Content -Path $secStdoutFile -Value $secProcStdout -Encoding UTF8 -NoNewline
            Set-Content -Path $secStderrFile -Value $secProcStderr -Encoding UTF8 -NoNewline

            if ($proc.ExitCode -eq 0) {
                $secCompletedCmds += $execTrimmed
                # Do NOT write the passing command's output to Console.Error:
                # the host renders any hook stderr under a red hook-error label
                # even on exit 0 (D65). Instead capture a tail-truncated copy —
                # same -50 cap as the failure path below — into $secCmdOutputs,
                # folded into the success JSON's commands_output array so agents
                # keep visibility.
                $secOkStdout = ''
                $secOkStderr = ''
                if (Test-Path $secStdoutFile) {
                    # @() guards against $null (empty file) under StrictMode.
                    $allLines = @(Get-Content $secStdoutFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secOkStdout = $allLines -join "`n"
                }
                if (Test-Path $secStderrFile) {
                    $allLines = @(Get-Content $secStderrFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secOkStderr = $allLines -join "`n"
                }
                $secCmdOutputs += [ordered]@{
                    command = $execTrimmed
                    stdout  = $secOkStdout
                    stderr  = $secOkStderr
                }
            } else {
                $secCmdExit = $proc.ExitCode
                $secCmdStdout = ''
                $secCmdStderr = ''
                if (Test-Path $secStdoutFile) {
                    $allLines = @(Get-Content $secStdoutFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secCmdStdout = $allLines -join "`n"
                }
                if (Test-Path $secStderrFile) {
                    $allLines = @(Get-Content $secStderrFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secCmdStderr = $allLines -join "`n"
                }
                Remove-Item -Force $secStdoutFile, $secStderrFile -ErrorAction SilentlyContinue

                $secRemainingCmds = @()
                if (($secCmdIndex + 1) -lt $secCmdTotal) {
                    $secRemainingCmds = $secCmdList[($secCmdIndex + 1)..($secCmdTotal - 1)]
                }

                # (W3284) Report the failure before this hook returns it.
                $secFailMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $secStartMs
                try {
                    $null = Complete-StrideHookOutcome -Section $Section -DurationMs $secFailMs -Failed `
                        -TimedOut $script:GeminiOutcomeTimedOut -Command $execTrimmed
                } catch { }

                $failureResult = [ordered]@{
                    hook              = $Section
                    status            = 'failed'
                    failed_command    = $execTrimmed
                    command_index     = $secCmdIndex
                    exit_code         = $secCmdExit
                    stdout            = $secCmdStdout
                    stderr            = $secCmdStderr
                    commands_completed = $secCompletedCmds
                    commands_remaining = $secRemainingCmds
                }
                [Console]::Out.WriteLine(($failureResult | ConvertTo-Json -Depth 5 -Compress))

                [Console]::Error.WriteLine("Stride $Section hook failed on command $($secCmdIndex + 1)/$($secCmdTotal): $execTrimmed")
                if ($secCmdStderr) { [Console]::Error.WriteLine($secCmdStderr) }

                return 2
            }
        } finally {
            Remove-Item -Force $secStdoutFile, $secStderrFile -ErrorAction SilentlyContinue
        }

        $secCmdIndex++
    }

    # Per-file diff snapshot PUT — no-op outside after_doing (gates on the
    # GLOBAL $HookName, so calling this for "after_goal" does not retrigger).
    # (W1095) This is the REFRESH of the early pre-loop upload — keep it: the
    # gate's commands may rewrite the snapshot, and this re-uploads the
    # final state.
    Invoke-FinalizeAfterDoing

    $secEndTime = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $secDuration = $secEndTime - $secStartTime
    # (W1455) duration_ms is the hook-execution.md contract field; never
    # negative. duration_seconds is DEPRECATED — kept for one release for any
    # consumer still parsing it.
    $secDurationMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $secStartMs
    if ($secDurationMs -lt 0) { $secDurationMs = 0 }
    try { $null = Complete-StrideHookOutcome -Section $Section -DurationMs $secDurationMs } catch { }

    $successResult = [ordered]@{
        hook               = $Section
        status             = 'success'
        commands_completed = $secCompletedCmds
        commands_output    = $secCmdOutputs
        duration_ms        = $secDurationMs
        duration_seconds   = $secDuration
    }
    # Depth 6 so the commands_output array of objects serializes fully.
    [Console]::Out.WriteLine(($successResult | ConvertTo-Json -Depth 6 -Compress))

    return 0
}

# Detect an `after_goal` entry in the response's `hooks` array. Handles
# Gemini's wrapped form (`tool_response.stdout` is a JSON string),
# the raw-API-JSON form, and the JSON-encoded-string form. Returns
# $true when an entry with name == "after_goal" is found, $false otherwise.
function Test-AfterGoalInResponse {
    param([string]$InputJson)

    if (-not $InputJson) { return $false }

    try {
        $parsed = $InputJson | ConvertFrom-Json
    } catch {
        return $false
    }

    if ($parsed.PSObject.Properties.Name -notcontains 'tool_response') {
        return $false
    }

    $resp = $parsed.tool_response
    if (-not $resp) { return $false }

    $payload = $null

    if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -contains 'stdout') {
        try { $payload = $resp.stdout | ConvertFrom-Json } catch { $payload = $null }
    }

    if ($null -eq $payload -and $resp -is [string]) {
        try { $payload = $resp | ConvertFrom-Json } catch { $payload = $null }
    }

    if ($null -eq $payload -and $resp -is [PSCustomObject]) {
        $payload = $resp
    }

    if ($null -eq $payload) { return $false }
    if (-not ($payload.PSObject.Properties.Name -contains 'hooks')) { return $false }
    if ($null -eq $payload.hooks) { return $false }

    foreach ($entry in @($payload.hooks)) {
        if ($entry -and ($entry.PSObject.Properties.Name -contains 'name') -and $entry.name -eq 'after_goal') {
            return $true
        }
    }

    return $false
}

# --- Server-supplied hook env forwarding (W1519, mirrors stride W1453) ---
# The Step 6 env matrix (skills/stride-workflow/SKILL.md) declares the server's
# hook env block the single source of truth for the variables the executor
# exports. The functions below extract the `env` object from the hook entry of
# an intercepted response (singular `.hook` on claim responses, `.hooks[]` on
# /complete and /mark_reviewed), export its keys (Get-HookEnvFromPayload says
# which) into the Process environment
# (inherited by the bash -c children that run the sections), and append it to
# the env cache so follow-up agent commands (e.g. the after_goal PATCH) can
# still read the values. Keys the server omits export as empty strings. Mirrors
# the bash extract_response_payload / extract_hook_env / apply_env_lines /
# export_after_goal_env helpers — both scripts must agree on behavior.

# Peel the API payload out of the Gemini/Claude hook input. Same three shapes
# as Test-AfterGoalInResponse. Returns the parsed payload object, or $null.
function Get-ResponsePayload {
    param([string]$InputJson)

    if (-not $InputJson) { return $null }

    try {
        $parsed = $InputJson | ConvertFrom-Json
    } catch {
        return $null
    }

    # -cnotcontains: bash reads this with jq '.tool_response', which is
    # case-SENSITIVE. Get-CompletionRawBody reads the same two keys, so leaving
    # this case-insensitive would have the two readers of one field disagree.
    if ($parsed.PSObject.Properties.Name -cnotcontains 'tool_response') { return $null }

    $resp = $parsed.tool_response
    if (-not $resp) { return $null }

    $payload = $null

    # Shape 1: {"stdout":"<json>"} wrapper (Bash-tool host)
    if ($resp -is [PSCustomObject] -and @($resp.PSObject.Properties | ForEach-Object { $_.Name }) -ccontains 'stdout') {
        try { $payload = $resp.stdout | ConvertFrom-Json } catch { $payload = $null }
    }

    # Shape 2: tool_response is itself a JSON-encoded string
    if ($null -eq $payload -and $resp -is [string]) {
        try { $payload = $resp | ConvertFrom-Json } catch { $payload = $null }
    }

    # Shape 3: raw API JSON object directly
    if ($null -eq $payload -and $resp -is [PSCustomObject]) {
        $payload = $resp
    }

    return $payload
}

# (W2144) Loop-state helpers - the twin of the bash half's loop_state_safe /
# loop_state_payload_ok / write_loop_state / record_loop_state_for_completion.
# Both halves must produce a BYTE-IDENTICAL record for the same input, so every
# divergence risk is closed deliberately and commented where it is closed.

# Charset gate. \A and \z rather than ^ and $, and -cmatch rather than -match:
# in .NET, $ matches at end-of-string OR immediately before a trailing newline,
# so "abc`n" would pass a $-anchored pattern and be recorded verbatim while the
# bash half's charset glob refuses it. \z admits no such trailing newline.
function Test-LoopStateSafe {
    param([string]$Value)
    if (-not $Value) { return $false }
    if ($Value.Length -gt 64) { return $false }
    return ($Value -cmatch '\A[A-Za-z0-9_.:-]+\z')
}

# Strip trailing LFs, and ONLY trailing LFs. This exists solely because the
# bash half reads both values through $( ), and command substitution strips
# every trailing newline - without this the halves disagree on exactly one
# input class. Deliberately not \r?\n: stripping CRLF would record "abc" for
# "abc`r`n" where bash records "unknown", closing the LF divergence by opening
# a CR one. Interior newlines are untouched and both halves still refuse them.
function ConvertTo-LoopStateValue {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -creplace '\n+\z', '')
}

# A payload describes a SUCCESSFUL completion only when it carries the two
# fields the state file is built from, AT THE RIGHT JSON TYPES. Every
# non-success body the API emits (validation errors, 404s, 422s) lacks .data
# entirely, so this is the discriminator.
#
# -isnot [bool] is the exact mirror of the bash half's jq `type == "boolean"`:
# ConvertFrom-Json maps JSON true to [bool], "true" to [string] and 1 to an
# integer, so a body carrying "needs_review":"true" is refused on both halves
# for the same reason. Set-StrictMode -Version Latest is active file-wide, so
# every property read is existence-guarded first.
#
# -cnotcontains, not -notcontains: jq's `.data.identifier` is CASE-SENSITIVE,
# whereas both -contains and PowerShell property access are case-INSENSITIVE.
# Without the case-sensitive form a body carrying "Data" or "Identifier" would
# be accepted and recorded here and refused by the bash half - the same
# parse-boundary divergence class the task's pitfalls warn about, latent only
# because the Stride API happens to emit lowercase keys.
function Test-LoopStatePayloadOk {
    param($Payload)
    if ($null -eq $Payload) { return $false }
    if ($Payload -isnot [PSCustomObject]) { return $false }
    if ($Payload.PSObject.Properties.Name -cnotcontains 'data') { return $false }
    $d = $Payload.data
    if ($null -eq $d) { return $false }
    if ($d -isnot [PSCustomObject]) { return $false }
    if ($d.PSObject.Properties.Name -cnotcontains 'identifier') { return $false }
    if ($d.PSObject.Properties.Name -cnotcontains 'needs_review') { return $false }
    # [datetime] is accepted because it can only arise from ConvertFrom-Json
    # coercing a JSON STRING - jq's `type == "string"` is true for the original,
    # so refusing it here would diverge from bash. The literal is recovered in
    # Write-LoopStateForCompletion via Get-RawJsonString.
    if (($d.identifier -isnot [string]) -and ($d.identifier -isnot [datetime])) { return $false }
    if (-not $d.identifier) { return $false }
    if ($d.needs_review -isnot [bool]) { return $false }
    return $true
}

# Return the UNPARSED tool_response body, so the unparsable-body diagnostic can
# be decided by an actual parse attempt. This helper has no bash counterpart
# and is required: bash's RESPONSE_PAYLOAD *is* the raw string, so `jq empty`
# can test it directly, whereas Get-ResponsePayload returns $null for four
# distinct reasons of which only one is a parse failure. Without this, an
# ABSENT tool_response would be announced as a body that failed to parse.
function Get-CompletionRawBody {
    param([string]$InputJson)
    if (-not $InputJson) { return '' }
    try { $parsed = $InputJson | ConvertFrom-Json } catch { return '' }
    if ($null -eq $parsed) { return '' }
    if ($parsed -isnot [PSCustomObject]) { return '' }
    if ($parsed.PSObject.Properties.Name -cnotcontains 'tool_response') { return '' }
    $resp = $parsed.tool_response
    if ($null -eq $resp) { return '' }
    if ($resp -is [string]) { return $resp }
    if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -ccontains 'stdout') {
        if ($null -eq $resp.stdout) { return '' }
        return [string]$resp.stdout
    }
    return ''
}

# ConvertFrom-Json silently coerces any ISO-8601-shaped JSON STRING into a
# [DateTime] - on every PowerShell version, and with -AsHashtable too - and the
# original text is NOT recoverable from the resulting object ("2026-01-01T00:00:00Z"
# comes back as 01/01/2026 00:00:00). jq performs no such coercion, so without
# this recovery a date-shaped identifier or session id is recorded by the bash
# half and refused here: one input, two outcomes, which is exactly what AC5
# forbids. Re-read the literal out of the raw JSON text instead.
#
# The pattern deliberately matches only an ESCAPE-FREE literal. Any value
# carrying a backslash or a quote would fail the charset gate regardless, so
# declining to recover it costs nothing and keeps this well clear of having to
# reimplement JSON string unescaping. A $null return means "could not recover",
# which every caller treats as a refusal rather than a fallback.
function Get-RawJsonString {
    param([string]$Raw, [string]$Key)
    if (-not $Raw) { return $null }
    $m = [regex]::Match($Raw, '"' + [regex]::Escape($Key) + '"\s*:\s*"([^"\\]*)"')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

# Atomic and never fatal, mirroring the bash half: the temp is staged in the
# DESTINATION directory so the move is same-volume, a failure at any point
# leaves no temp behind, and the function still returns normally. A completion
# must never fail because a gate input could not be recorded.
function Write-LoopState {
    param([string]$Json)

    # Refuse a destination that exists and is not a regular file, for the same
    # reason the bash half does: a move onto a DIRECTORY relocates the temp
    # inside it and reports success, so the record would land where no reader
    # looks and the temp would survive indefinitely.
    try {
        if ((Test-Path -LiteralPath $LoopStateFile) -and -not (Test-Path -LiteralPath $LoopStateFile -PathType Leaf)) {
            [Console]::Error.WriteLine('stride-hook: loop-state path is not a regular file; not recording')
            return
        }
    } catch { return }

    # Assigned before the try: under Set-StrictMode -Version Latest, reading an
    # unassigned variable in the catch cleanup is itself a terminating error.
    $_tmp = $null
    try {
        $_dir = Split-Path -Parent $LoopStateFile
        if (-not (Test-Path -LiteralPath $_dir)) {
            New-Item -ItemType Directory -Path $_dir -Force -ErrorAction Stop | Out-Null
        }
        $_tmp = Join-Path $_dir ('loop-state.{0}.tmp' -f [System.IO.Path]::GetRandomFileName())

        # WriteAllText with an explicit BOM-less UTF8 encoder and a literal LF.
        # Set-Content and Out-File are BOTH forbidden here: they append
        # [Environment]::NewLine (CRLF on Windows) and, under Windows
        # PowerShell 5.1, -Encoding UTF8 emits a BOM. Either alone breaks
        # byte-identity with the bash half.
        [System.IO.File]::WriteAllText($_tmp, $Json + "`n", (New-Object System.Text.UTF8Encoding $false))

        # Windows PowerShell 5.1 runs on .NET Framework, whose Move-Item -Force
        # is delete-then-move: never partial, but there is a window where the
        # destination is ABSENT. That path is live in this port, not
        # theoretical - stride-hook.sh delegates to powershell.exe (5.1), not
        # pwsh, on native Windows without bash. File::Replace is an atomic
        # overwrite on NTFS; File::Move is an atomic create. Move-Item remains
        # the fallback for the volumes Replace refuses (FAT, some SMB shares).
        # This is an intentional improvement over the reference ps1 - do not
        # "fix" it back on a 1:1 diff.
        Remove-StrideLink -Path $LoopStateFile
        try {
            if (Test-Path -LiteralPath $LoopStateFile -PathType Leaf) {
                [System.IO.File]::Replace($_tmp, $LoopStateFile, $null)
            } else {
                [System.IO.File]::Move($_tmp, $LoopStateFile)
            }
        } catch {
            Move-StrideStateFile -Tmp $_tmp -Dest $LoopStateFile
        }
    } catch {
        [Console]::Error.WriteLine('stride-hook: could not write the loop state; continuing')
        if ($_tmp) {
            try { Remove-Item -LiteralPath $_tmp -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

# (W3264, a port of stride W3261) Records the env cache's task:claim pair in
# .stride/.heartbeat-completed once a completion has succeeded, and only when
# its data.id is the cache's TASK_ID, so the cache kept for after_goal sends a
# session signal rather than a task heartbeat whose 409 would print the stop
# message. The next claim writes a new claim id, so the marker stops matching.
function Write-CompletedClaim {
    param($Payload)
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $id = ''
    try { $id = [string]$Payload.data.id } catch { $id = '' }
    if ($id -cne $c.TaskId) { return }
    $dir = Get-StrideDir
    $file = Join-Path $dir '.heartbeat-completed'
    $tmp = $file + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, ($c.TaskId + ':' + $c.ClaimId + "`n"))
        Move-StrideStateFile -Tmp $tmp -Dest $file
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
    # (W3391) After the marker, so a waiting-signal worker still running is
    # stopped by its gate. No end is sent: completing the task ends the wait.
    $waitPair = $c.TaskId + '.' + $c.ClaimId
    try {
        Remove-StrideUserWaitRecords -Dir $dir -Prefix ('.user-wait.' + $waitPair + '.')
        Remove-StrideUserWaitRecords -Dir $dir -Prefix ('.turn-wait.' + $waitPair + '.')
        Remove-Item -Force -LiteralPath (Join-Path $dir ('.user-wait-on.' + $waitPair)) -ErrorAction SilentlyContinue
    } catch { }
}

# Self-gates on before_review - the hook that fires AFTER a /complete succeeds.
# Never writes to stdout: Gemini CLI parses this script's stdout as one JSON
# document, so every diagnostic goes to stderr.
#
# The Claude Code original's Tier 2 snapshot-recovery branch is deliberately
# NOT ported: this port has neither .stride/.last-api-response.json nor
# STRIDE_ROUTE_TASK_ID, so there is nothing to fall back to. A harness-
# truncated success simply records nothing, which is the safe direction.
function Write-LoopStateForCompletion {
    param([string]$InputJson, $ResponsePayload)

    if ($HookName -ne 'before_review') { return }

    if (-not (Test-LoopStatePayloadOk -Payload $ResponsePayload)) {
        # A 422 legitimately records nothing and is silent - announcing every
        # failed completion would be noise. An UNPARSABLE body is the different
        # case: the completion may well have succeeded server-side and the
        # evidence is simply lost. Decided by an actual parse of the raw body,
        # never by ($null -eq $ResponsePayload), which conflates four causes.
        $raw = Get-CompletionRawBody -InputJson $InputJson
        if ($raw) {
            $parsedOk = $true
            try { $null = $raw | ConvertFrom-Json } catch { $parsedOk = $false }
            if (-not $parsedOk) {
                [Console]::Error.WriteLine('stride-hook: completion response was unparsable; no loop state recorded')
            }
        } else {
            # W2183 overturns the silence here, on the bash half's reasoning: the
            # 422 excuse does not cover an ABSENT body. A 422 arrives WITH a
            # well-formed body that parses and correctly records nothing. An
            # absent body means the response never reached this hook, so the
            # completion may have landed while no loop state exists -- and the
            # AfterAgent gate reads a missing file as "nothing to gate on" and
            # PERMITS. Byte-identical to the bash line.
            [Console]::Error.WriteLine('stride-hook: no completion response reached this hook; no loop state recorded, so the AfterAgent gate cannot tell this task was completed -- send the completion curl with its stdout intact')
        }
        return
    }

    # (W3264) A successful completion: the cache's claim is no longer held, so
    # the heartbeat sends the session signal during after_goal, not a 409.
    try { Write-CompletedClaim -Payload $ResponsePayload } catch { }

    $identRaw = $ResponsePayload.data.identifier
    if ($identRaw -is [datetime]) {
        # Coerced from a JSON string - recover the literal bash would have seen.
        $identRaw = Get-RawJsonString -Raw (Get-CompletionRawBody -InputJson $InputJson) -Key 'identifier'
        if ($null -eq $identRaw) { return }
    }
    $ident = ConvertTo-LoopStateValue -Value ([string]$identRaw)
    if (-not (Test-LoopStateSafe -Value $ident)) { return }

    # The session id is the ONLY field read out of the hook input, which also
    # carries the Bearer token in .tool_input.command - never widen this read.
    # GEMINI_ before CLAUDE_, the same order the bash half uses and the same
    # order $ProjectDir uses at the top of this file.
    $sid = ''
    try {
        $parsedInput = $InputJson | ConvertFrom-Json
        if ($null -ne $parsedInput -and $parsedInput -is [PSCustomObject] -and
            $parsedInput.PSObject.Properties.Name -ccontains 'session_id' -and
            $null -ne $parsedInput.session_id) {
            # The ladder below mirrors `jq -r '.session_id // empty'` exactly. A
            # bare [string] cast does NOT: it unwraps a single-element array to
            # its element (bash renders the array multi-line and refuses it),
            # renders a PSCustomObject as a dotted type name the charset gate
            # would ACCEPT, and capitalises booleans.
            $v = $parsedInput.session_id
            if ($v -is [string]) {
                $sid = $v
            } elseif ($v -is [bool]) {
                # jq's `//` treats `false` as absent, so bash falls through to
                # the environment for a literal false; `true` renders lowercase.
                $sid = if ($v) { 'true' } else { '' }
            } elseif ($v -is [datetime]) {
                # Must precede the [ValueType] arm - DateTime IS a value type,
                # and Convert.ToString would render it "01/01/2026 00:00:00",
                # which the charset gate refuses while bash records the literal.
                $rec = Get-RawJsonString -Raw $InputJson -Key 'session_id'
                $sid = if ($null -eq $rec) { '<non-scalar>' } else { $rec }
            } elseif ($v -is [ValueType]) {
                # InvariantCulture, or a de-DE host renders 1.5 as "1,5" - a
                # string the bash half could never produce.
                $sid = [System.Convert]::ToString($v, [System.Globalization.CultureInfo]::InvariantCulture)
            } else {
                # An array or object. jq renders it multi-line, so bash's gate
                # refuses it WITHOUT falling back to the environment. This
                # sentinel is non-empty (so no fallback) and cannot pass the
                # gate (so it degrades to "unknown") - the same two steps bash
                # performs, in the same order.
                $sid = '<non-scalar>'
            }
        }
    } catch { $sid = '' }
    if (-not $sid) { $sid = [string]$env:GEMINI_SESSION_ID }
    if (-not $sid) { $sid = [string]$env:CLAUDE_SESSION_ID }
    $sid = ConvertTo-LoopStateValue -Value $sid
    if (-not (Test-LoopStateSafe -Value $sid)) { $sid = 'unknown' }

    # [ordered] is load-bearing: a plain @{} is unordered and would scramble the
    # key order against the bash half's jq object literal. InvariantCulture is
    # equally load-bearing and is a deliberate divergence from the reference
    # ps1, which omits it: '-' is the culture's date separator and ':' its time
    # separator, so under th-TH this would write a Buddhist-era year and under
    # a '.'-separator culture it would write 12.30.00. 'Z' is appended as a
    # literal rather than formatted, so no custom-specifier ambiguity arises.
    $ts = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) + 'Z'
    # (W3284, a port of stride W3280) A needs_review task waits in Review still
    # held, so its before_review section reports outcomes.
    if ([bool]$ResponsePayload.data.needs_review -and
        $ResponsePayload.data.PSObject.Properties.Name -ccontains 'id') {
        $script:StrideReviewHeldTid = [string]$ResponsePayload.data.id
    }
    $obj = [ordered]@{
        identifier   = $ident
        needs_review = [bool]$ResponsePayload.data.needs_review
        completed_at = $ts
        session_id   = $sid
    }

    try { $json = $obj | ConvertTo-Json -Compress -Depth 4 } catch { return }
    if (-not $json) { return }

    Write-LoopState -Json $json
}

# Collect the env object of the named hook entry as an ordered map. Keys must
# be valid shell identifiers — anything else is dropped, because the values
# reach a bash -c child via the environment and the cache loader is
# line-based. HOOK_NAME is excluded (the executor routes on its own value; a
# cached HOOK_NAME line would misroute later invocations). TASK_BASE_REF is
# excluded (client-only diff anchor owned by the claim branch), and so is
# TASK_CLAIM_ID, which only the claim branch checks and sets. A claim's reply is
# held to the server's own key names (D516): see extract_hook_env in the bash
# twin.
function Get-HookEnvFromPayload {
    param($Payload, [string]$HookEntryName)

    $envMap = [ordered]@{}
    if ($null -eq $Payload) { return $envMap }

    # Piped: a number or {} has no .Properties.Name, and strict mode then ended
    # the hook before its section (D516).
    $payloadProps = @($Payload.PSObject.Properties | ForEach-Object { $_.Name })
    $entries = @()
    if (($payloadProps -contains 'hooks') -and $Payload.hooks) {
        $entries += @($Payload.hooks)
    }
    if (($payloadProps -contains 'hook') -and $Payload.hook -is [PSCustomObject]) {
        $entries += $Payload.hook
    }

    foreach ($entry in $entries) {
        if (-not ($entry -is [PSCustomObject])) { continue }
        if ($entry.PSObject.Properties.Name -notcontains 'name') { continue }
        if ($entry.name -ne $HookEntryName) { continue }
        if ($entry.PSObject.Properties.Name -notcontains 'env') { continue }
        $envObj = $entry.env
        if (-not ($envObj -is [PSCustomObject])) { continue }
        foreach ($prop in $envObj.PSObject.Properties) {
            $key = $prop.Name
            # (D603) Only the names the cache may hold: any other, such as BASH_ENV
            # or PATH, would change how the section's commands run.
            if ($script:StrideCacheKeys -cnotcontains $key) { continue }
            if ($key -ceq 'TASK_BASE_REF' -or $key -ceq 'TASK_BASE_REF_TRUSTED' -or $key -ceq 'TASK_CLAIM_ID') { continue }
            $envMap[$key] = [string]$prop.Value
        }
        break
    }

    return $envMap
}

# Export a map into the Process environment (inherited by the bash -c children
# that run sections) and append it to the env cache, best-effort, so the
# values survive for follow-up agent commands. The cache loader is line-based,
# so every line terminator (not only CR LF) is collapsed to a space and the
# value single-quoted in the cached copy — see ConvertTo-EnvCacheValue. The
# process env keeps the exact value. SetEnvironmentVariable involves no shell
# parsing, so crafted values have no injection surface. Never echoes values to
# stdout/stderr.
function Set-HookEnv {
    param($EnvMap)

    if ($null -eq $EnvMap -or $EnvMap.Count -eq 0) { return }

    $cacheLines = @()
    foreach ($key in @($EnvMap.Keys)) {
        $value = [string]$EnvMap[$key]
        [System.Environment]::SetEnvironmentVariable($key, $value, 'Process')
        if ($value -eq '') {
            # SetEnvironmentVariable('', 'Process') DELETED the variable —
            # remember the key so sections still see it defined-but-empty.
            if ($script:StrideEmptyEnvKeys -notcontains $key) {
                $script:StrideEmptyEnvKeys += $key
            }
        } else {
            $script:StrideEmptyEnvKeys = @($script:StrideEmptyEnvKeys | Where-Object { $_ -ne $key })
        }
        $cacheLines += "$key=" + (ConvertTo-EnvCacheValue $value)
    }
    # Best-effort cache append — export already succeeded.
    $null = Write-StrideStateFile -Append -Dest $EnvCache -Text (($cacheLines -join "`n") + "`n")
}

# after_goal env: export what the server supplied, default every documented
# GOAL_* key it omitted to an empty string (defined-but-empty, never an
# error), and fall back to the completed task's parent_id from the same
# response payload when GOAL_ID itself is missing or empty. The fallback is
# response-local — the executor still never queries the API for goal state.
function Set-AfterGoalEnv {
    param($Payload)

    $envMap = Get-HookEnvFromPayload -Payload $Payload -HookEntryName 'after_goal'

    foreach ($key in @('GOAL_ID', 'GOAL_IDENTIFIER', 'GOAL_TITLE', 'GOAL_DESCRIPTION')) {
        if (-not $envMap.Contains($key)) { $envMap[$key] = '' }
    }

    # Parent-id fallback: the server built the after_goal env from the
    # completed child task and omitted GOAL_ID (or sent it empty). The parent
    # id in the same response's data object IS the goal id.
    if (-not $envMap['GOAL_ID'] -and $null -ne $Payload) {
        $parentId = $null
        $payloadProps = @($Payload.PSObject.Properties | ForEach-Object { $_.Name })
        if (($payloadProps -contains 'data') -and $Payload.data -and
            ($Payload.data.PSObject.Properties.Name -contains 'parent_id')) {
            $parentId = $Payload.data.parent_id
        } elseif ($payloadProps -contains 'parent_id') {
            $parentId = $Payload.parent_id
        }
        if ($null -ne $parentId -and "$parentId") { $envMap['GOAL_ID'] = "$parentId" }
    }

    Set-HookEnv -EnvMap $envMap
}

# (W1519) Forward the server-supplied hook env for the routed hook. Applied
# AFTER the cache load so server-supplied keys override stale cached values;
# keys the server does not supply keep their cached values. The pre phase has
# no tool_response yet, so this is post-only.
$afterGoalRouted = $false
$responsePayload = $null
if ($Phase -eq 'post') {
    $responsePayload = Get-ResponsePayload -InputJson $RawInput
    # A claim reply the identity gate refused sets nothing here either (D516).
    if ($HookName -ne 'before_doing' -or $script:ClaimProven) {
        Set-HookEnv -EnvMap (Get-HookEnvFromPayload -Payload $responsePayload -HookEntryName $HookName)
    }
}

# (W1094 parity, ported in W1095) Verify-and-retry the changed_files upload
# before the primary before_review section runs — fresh AfterTool budget;
# TASK_ID is in scope from the env cache. Self-gates on
# $HookName == 'before_review'; best-effort, never fails the hook.
try { Invoke-SelfHealChangedFilesUpload } catch { }

# (W2144) Record the loop state for a successful completion. Self-gates on
# $HookName -eq 'before_review' and is best-effort: a failure to record is
# logged to stderr and swallowed, never fatal to the completion. Placed BEFORE
# the primary section because the record is built only from the hook input and
# $responsePayload - nothing the section produces - so a before_review section
# that fails (and exits below) must not cost us the record. The completion
# already succeeded server-side by then; AfterTool cannot un-complete it.
# $responsePayload is $null on the pre phase, where the $HookName gate already
# returns.
try { Write-LoopStateForCompletion -InputJson $RawInput -ResponsePayload $responsePayload } catch { }

# (W3333, a port of stride W3273) A successful claim reports {step: claim,
# state: finished} in the background, before the section runs; only a claim
# whose own response proved the task identity and carried a claim id. Never
# fatal, never on stdout. The bash twin's call site, byte for byte.
if ($Phase -eq 'post' -and $HookName -eq 'before_doing' -and $script:TaskOwnerId -and $script:TaskClaimId) {
    try { Invoke-StrideStepClaim -TaskId $script:TaskOwnerId -ClaimId $script:TaskClaimId | Out-Null } catch { }
}

# --- Execute the primary hook ---
# (W3333) The bash twin's gemini_step_post_complete: the task id and outcomes
# file complete started is sent with, or $null when the command is not a
# completion. The URL segment is $TASK_ID (or ${TASK_ID}, either quoted), read
# from the env cache, or a literal number, which Invoke-StrideStepPost must
# then match to the cache; anything else sends nothing. The outcomes file is
# .stride/.outcomes-<stem>.json, the cached TASK_IDENTIFIER first when it is a
# 1-64 character [A-Za-z0-9_-] token, then the numeric id; a reparse point (a
# symlink) at .stride/ or the file is never read.
function Get-GeminiStepCompleteTarget {
    param([string]$Cmd)
    if ($Cmd -like '*/api/tasks/*/mark_reviewed*') { return $null }
    if ($Cmd -notlike '*/api/tasks/*/complete*') { return $null }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $null }
    $tid = (Read-HeartbeatCache).TaskId
    if ($tid -cnotmatch '^[0-9]+\z') { return $null }
    $seg = $Cmd.Substring($Cmd.IndexOf('/api/tasks/') + 11)
    $slash = $seg.IndexOf('/')
    if ($slash -ge 0) { $seg = $seg.Substring(0, $slash) }
    if (@('$TASK_ID', '${TASK_ID}', '"$TASK_ID"', '"${TASK_ID}"') -ccontains $seg) {
    } elseif ($seg -cmatch '^[0-9]+\z') {
        $tid = $seg
    } else { return $null }
    $ident = [string][Environment]::GetEnvironmentVariable('TASK_IDENTIFIER', 'Process')
    if ($ident -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { $ident = '' }
    $file = ''
    $dir = Join-Path $ProjectDir '.stride'
    $di = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if ($di -and $di.PSIsContainer -and -not ($di.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($stem in @($ident, $tid)) {
            if (-not $stem) { continue }
            $f = Join-Path $dir ('.outcomes-' + $stem + '.json')
            $fi = Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            if ($fi -and -not $fi.PSIsContainer -and -not ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $file = $f
                break
            }
        }
    }
    return @{ TaskId = $tid; File = $file }
}

# (W3284) Which task this completion names, for the after_doing and
# before_review hook outcomes.
$routeTarget = $null
try { $routeTarget = Get-GeminiStepCompleteTarget -Cmd $Command } catch { }
if ($routeTarget) { $StrideRoute = @{ Endpoint = 'complete'; TaskId = $routeTarget.TaskId } }

# (D516) A claim that lost its id adds one fixed line for the agent. Stdout is
# one JSON document, so the line joins the section's, which prints straight to
# [Console]::Out and is held here for that. The host reads that JSON only when
# the hook exits 0, so a failed section also puts the line on stderr. It never
# changes the exit code.
if ($script:ClaimWarningDue) {
    $claimStdout = [Console]::Out
    $claimHeld = New-Object System.IO.StringWriter
    [Console]::SetOut($claimHeld)
    try { $primaryRc = Invoke-StrideSection -Section $HookName } finally { [Console]::SetOut($claimStdout) }
    [Console]::Out.Write((Add-ClaimWarningJson -SectionJson $claimHeld.ToString().Trim()) + "`n")
    if ($primaryRc -ne 0) { [Console]::Error.WriteLine('stride-hook: ' + $script:StrideClaimWarning) }
} else {
    $primaryRc = Invoke-StrideSection -Section $HookName
}

# (D142) Capture TASK_BASE_REF only now — AFTER ## before_doing ran its
# `git pull` / branch checkout — so the base is the post-pull branch point.
# Runs even when the section failed: the claim already succeeded (AfterTool
# cannot veto it) and a partially-run section still leaves HEAD more accurate
# than the pre-pull value. No-op for every other hook route.
try { Invoke-FinalizeBeforeDoing } catch { }

# (W2524) Download the claimed task's attachments only now, after the
# before_doing section finished, whatever it returned; only from a claim whose
# own response proved the task identity. Never fatal, and nothing reaches
# stdout: the summary line goes to stderr. Mirrors stride-hook.sh.
if ($Phase -eq 'post' -and $HookName -eq 'before_doing' -and $script:AttachmentTaskText) {
    try { $null = Invoke-TaskAttachmentDownload -TaskText $script:AttachmentTaskText } catch { }
}

if ($primaryRc -ne 0) {
    exit $primaryRc
}


# (W3333, a port of stride W3273) after_doing passed, so the completion goes
# out next: complete started and the skipped events, in the foreground, so they
# reach the server while the claim is still held.
if ($Phase -eq 'pre' -and $HookName -eq 'after_doing') {
    try {
        $stTarget = Get-GeminiStepCompleteTarget -Cmd $Command
        if ($stTarget) { Invoke-StrideStepComplete -TaskId $stTarget.TaskId -PayloadFile $stTarget.File | Out-Null }
    } catch { }
}

# --- After-goal routing (W784 / mirrors stride v1.17.1 W505) ---
# When the server bundles an `after_goal` entry in the response of /complete
# or /mark_reviewed, run the local `## after_goal` section as a blocking
# hook. Missing `## after_goal` is a clean no-op (back-compat). $null =
# swallows the int return; the JSON the function emits via
# [Console]::Out.WriteLine still reaches the script's stdout for the agent
# to forward via PATCH /api/tasks/:goal_id/after_goal.
if ($Phase -eq 'post' -and ($Command -match '/api/tasks/[^/]+/(complete|mark_reviewed)')) {
    if (Test-AfterGoalInResponse -InputJson $RawInput) {
        $afterGoalRouted = $true
        # (W1519) Export GOAL_* (server-supplied, with the parent-id fallback
        # for GOAL_ID) before the section runs. The section observes
        # HOOK_NAME=after_goal per the documented contract; the prior value is
        # restored afterwards.
        Set-AfterGoalEnv -Payload $responsePayload
        $savedHookNameEnv = [System.Environment]::GetEnvironmentVariable('HOOK_NAME', 'Process')
        [System.Environment]::SetEnvironmentVariable('HOOK_NAME', 'after_goal', 'Process')
        $null = Invoke-StrideSection -Section 'after_goal'
        [System.Environment]::SetEnvironmentVariable('HOOK_NAME', $savedHookNameEnv, 'Process')
    }
}

# Clean up per-lifecycle state after the final hook. after_goal piggy-backs
# on after_review when present, so this gate stays on $HookName ==
# 'after_review'. Mirrors stride-hook.sh, which removes both the env cache and
# the changed-files snapshot here.
if ($HookName -eq 'after_review') {
    # (W1519) Keep the env cache when after_goal rode this response — the agent
    # still needs GOAL_ID from it for the follow-up
    # PATCH /api/tasks/:goal_id/after_goal. The next claim rewrites the cache.
    if (-not $afterGoalRouted) {
        Remove-Item -Force $EnvCache -ErrorAction SilentlyContinue
    }
    Remove-Item -Force (Join-Path $ProjectDir '.stride-changed-files.json') -ErrorAction SilentlyContinue
    # (W1095) Remove the upload state alongside the snapshot at lifecycle end.
    Remove-Item -Force (Join-Path $ProjectDir '.stride-diff-upload-state') -ErrorAction SilentlyContinue
    # (W1457) Clear the claim-time dirty baseline alongside the other artifacts.
    Remove-Item -Force (Join-Path $ProjectDir '.stride-dirty-baseline') -ErrorAction SilentlyContinue
}

exit 0
