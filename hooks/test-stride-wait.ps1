# test-stride-wait.ps1 — tests for stride-wait.ps1, plus bash parity.
#
# One HttpListener runs in a background job for the whole suite and answers
# each request from a scenario file (`<code> <body>` per line, or `hang` for
# a transport failure (a client timeout); the last line repeats), logging the path and the
# request headers it saw. Every case runs stride-wait.ps1 against it and
# asserts stdout and the exit code. When bash and curl are on PATH the SAME
# case is then run through stride-wait.sh against the same listener and its
# stdout and exit code must match — the bash/PowerShell parity contract.
#
# Run: pwsh -File hooks/test-stride-wait.ps1

$ErrorActionPreference = 'Continue'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WaitPs1 = Join-Path $ScriptDir 'stride-wait.ps1'
$WaitSh = Join-Path $ScriptDir 'stride-wait.sh'
$PwshExe = (Get-Process -Id $PID).Path

foreach ($name in 'STRIDE_WAIT_WINDOW_S', 'STRIDE_WAIT_INTERVAL_S', 'STRIDE_WAIT_JITTER_S',
    'STRIDE_WAIT_MAX_TIME_S', 'STRIDE_WAIT_LONG_POLL_S', 'STRIDE_WAIT_NO_JQ', 'CLAUDE_PROJECT_DIR', 'GEMINI_PROJECT_DIR') {
    Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
}

$script:Pass = 0
$script:Fail = 0
$FakeToken = 'FAKE_wait_token_123'
$Usage = 'usage: stride-wait.sh ready | review <task-id> <completed-at>'

function Assert-Eq {
    param([string]$Label, $Expected, $Actual)
    if ("$Expected" -ceq "$Actual") {
        Write-Host "PASS $Label ($Actual)" -ForegroundColor Green
        $script:Pass++
    } else {
        Write-Host "FAIL $Label (expected '$Expected', got '$Actual')" -ForegroundColor Red
        $script:Fail++
    }
}

function Assert-True {
    param([string]$Label, [bool]$Condition)
    if ($Condition) {
        Write-Host "PASS $Label" -ForegroundColor Green
        $script:Pass++
    } else {
        Write-Host "FAIL $Label" -ForegroundColor Red
        $script:Fail++
    }
}

$Root = Join-Path ([IO.Path]::GetTempPath()) ('test-stride-wait-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Root -Force | Out-Null
$Scen = Join-Path $Root 'scenario'
New-Item -ItemType Directory -Path $Scen -Force | Out-Null

# Pick a free port by binding port 0.
$probe = New-Object System.Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
$probe.Start()
$Port = $probe.LocalEndpoint.Port
$probe.Stop()

$ListenerJob = Start-Job -ArgumentList $Port, $Scen -ScriptBlock {
    param($Port, $Dir)
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$Port/")
    $l.Start()
    while ($l.IsListening) {
        try {
            $ctx = $l.GetContext()
        } catch {
            break
        }
        try {
            $nFile = Join-Path $Dir 'n'
            $n = 0
            if (Test-Path $nFile) { $n = [int](Get-Content -Raw $nFile).Trim() }
            $n++
            Set-Content -Path $nFile -Value $n -NoNewline
            $req = $ctx.Request
            $logLine = $req.HttpMethod + ' ' + $req.Url.PathAndQuery + "`t" + $req.Headers['Authorization'] + "`t" + $req.Headers['User-Agent']
            Add-Content -Path (Join-Path $Dir 'log') -Value $logLine
            $lines = @(Get-Content -Path (Join-Path $Dir 'responses'))
            if ($n -le $lines.Count) { $line = $lines[$n - 1] } else { $line = $lines[$lines.Count - 1] }
            # `hang`: answer nothing until the client's timeout has passed.
            # A reset (Response.Abort) is no use here: .NET's HttpClient
            # silently retries a request whose connection drops before the
            # response, so the client would never see the transport error.
            if ($line -eq 'hang') {
                Start-Sleep -Seconds 3
                $ctx.Response.Abort()
                continue
            }
            # A leading `+` is a long-polling server: it sends
            # `x-stride-wait: 1` and holds the request for the wait= it was
            # asked for. A leading `!` sends the header but answers at once.
            # A leading `~` holds for wait= but sends no header (a slow server
            # or proxy that is not long-polling). A leading `*` holds and sends
            # the header as a folded list, `x-stride-wait: 1, 1`.
            if ($line.StartsWith('+') -or $line.StartsWith('!') -or $line.StartsWith('~') -or $line.StartsWith('*')) {
                if ($line.StartsWith('*')) { $ctx.Response.AddHeader('x-stride-wait', '1, 1') }
                elseif (-not $line.StartsWith('~')) { $ctx.Response.AddHeader('x-stride-wait', '1') }
                if (-not $line.StartsWith('!')) {
                    $wm = [regex]::Match($req.Url.Query, '[?&]wait=([0-9]+)')
                    if ($wm.Success) { Start-Sleep -Seconds ([int]$wm.Groups[1].Value) }
                }
                $line = $line.Substring(1)
            }
            $sp = $line.IndexOf(' ')
            if ($sp -lt 0) { $code = [int]$line; $body = '' } else { $code = [int]$line.Substring(0, $sp); $body = $line.Substring($sp + 1) }
            $bytes = [Text.Encoding]::UTF8.GetBytes($body)
            $ctx.Response.StatusCode = $code
            $ctx.Response.ContentType = 'application/json'
            $ctx.Response.ContentLength64 = $bytes.Length
            if ($bytes.Length -gt 0) { $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length) }
            $ctx.Response.OutputStream.Close()
        } catch {
            try { $ctx.Response.Abort() } catch { }
        }
    }
}

function Wait-ForListener {
    param([int]$Port, [int]$TimeoutSeconds = 15)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Port)
            if ($client.Connected) { return $true }
        } catch {
            Start-Sleep -Milliseconds 100
        } finally {
            $client.Dispose()
        }
    }
    return $false
}

$HaveBash = $false
if ((Get-Command bash -ErrorAction SilentlyContinue) -and (Get-Command curl -CommandType Application -ErrorAction SilentlyContinue)) {
    $HaveBash = $true
} else {
    Write-Host 'NOTICE: bash or curl not on PATH — the bash parity half of each case is skipped'
}

function New-Project {
    param([string]$AuthText)
    $proj = Join-Path $Root ('proj-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path (Join-Path $proj '.stride') -Force | Out-Null
    # A [string] parameter turns $null into '', so "not given" is empty.
    if (-not $AuthText) {
        $AuthText = "# Stride API Authentication`n- **API URL:** ``http://127.0.0.1:$Port```n- **API Token:** ``$FakeToken```n"
    }
    if ($AuthText -ne '-') { Set-Content -Path (Join-Path $proj '.stride_auth.md') -Value $AuthText -NoNewline }
    return $proj
}

function Set-Responses {
    param([string[]]$Lines)
    Set-Content -Path (Join-Path $Scen 'responses') -Value $Lines
}

function Reset-Scenario {
    Remove-Item -Path (Join-Path $Scen 'n'), (Join-Path $Scen 'log') -Force -ErrorAction SilentlyContinue
}

function Get-Calls {
    $nFile = Join-Path $Scen 'n'
    if (Test-Path $nFile) { return [int](Get-Content -Raw $nFile).Trim() }
    return 0
}

# Runs one implementation; returns @{ Out; Code; Calls; Elapsed; Err }.
function Invoke-Wait {
    param([string]$Impl, [string]$Proj, [string[]]$WaitArgs, [hashtable]$Env)
    Reset-Scenario
    $envVals = @{
        GEMINI_PROJECT_DIR     = $Proj
        STRIDE_WAIT_INTERVAL_S = '1'
        STRIDE_WAIT_JITTER_S   = '0'
        STRIDE_WAIT_WINDOW_S   = '3'
        STRIDE_WAIT_MAX_TIME_S = '5'
    }
    if ($Env) { foreach ($k in $Env.Keys) { $envVals[$k] = $Env[$k] } }
    foreach ($k in $envVals.Keys) { Set-Item -Path "Env:$k" -Value $envVals[$k] }
    $errFile = Join-Path $Root 'stderr.txt'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if ($Impl -eq 'ps1') {
        $out = & $PwshExe -NoProfile -File $WaitPs1 @WaitArgs 2> $errFile
    } else {
        $out = & bash $WaitSh @WaitArgs 2> $errFile
    }
    $code = $LASTEXITCODE
    $clock.Stop()
    foreach ($k in $envVals.Keys) { Remove-Item -Path "Env:$k" -ErrorAction SilentlyContinue }
    $lines = @($out | Where-Object { $null -ne $_ })
    return @{
        Out     = ($lines -join "`n")
        Lines   = $lines.Count
        Code    = $code
        Calls   = (Get-Calls)
        Elapsed = $clock.Elapsed.TotalSeconds
        Err     = [string](Get-Content -Raw $errFile -ErrorAction SilentlyContinue)
        # This run's own request log: Test-Case runs ps1 then sh, and the next
        # run resets the shared log, so a read after Test-Case sees only sh.
        Log     = [string](Get-Content -Raw (Join-Path $Scen 'log') -ErrorAction SilentlyContinue)
    }
}

# Runs a case through ps1 (asserted against the expectation) and, when bash
# is available, through sh (asserted equal to the ps1 result).
function Test-Case {
    param(
        [string]$Label, [string[]]$Responses, [string[]]$WaitArgs,
        [string]$ExpectOut, [int]$ExpectCode, [int]$ExpectCalls = -1,
        [hashtable]$Env, [string]$AuthText, [scriptblock]$Before
    )
    $results = @{}
    foreach ($impl in 'ps1', 'sh') {
        if ($impl -eq 'sh' -and -not $HaveBash) { continue }
        Set-Responses -Lines $Responses
        $proj = New-Project -AuthText $AuthText
        if ($Before) { & $Before $proj }
        $r = Invoke-Wait -Impl $impl -Proj $proj -WaitArgs $WaitArgs -Env $Env
        $r.Proj = $proj
        $results[$impl] = $r
    }
    $p = $results['ps1']
    Assert-Eq "$Label`: stdout" $ExpectOut $p.Out
    Assert-Eq "$Label`: exit" $ExpectCode $p.Code
    Assert-True "$Label`: one line" ($p.Lines -eq 1)
    if ($ExpectCalls -ge 0) { Assert-Eq "$Label`: calls" $ExpectCalls $p.Calls }
    if ($results.ContainsKey('sh')) {
        $s = $results['sh']
        Assert-Eq "$Label`: bash prints the same line" $p.Out $s.Out
        Assert-Eq "$Label`: bash exits the same" $p.Code $s.Code
        if ($ExpectCalls -ge 0) { Assert-Eq "$Label`: bash makes the same calls" $ExpectCalls $s.Calls }
    }
    return $results
}

try {
    if (-not (Wait-ForListener -Port $Port)) { throw "listener on port $Port did not start" }

    $c = 'ready mode prints the identifier when /api/tasks/next returns one'
    $null = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W42' -ExpectCode 0 -ExpectCalls 3 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '10' } `
        -Responses '404 {"error":"none"}', '404 {"error":"none"}', '200 {"data":{"identifier":"W42","type":"work"}}'

    $c = 'ready mode prints `no task yet` after the window with nothing claimable'
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '404 {"error":"none"}'
    Assert-True "$c`: ends within the window plus startup" ($r['ps1'].Elapsed -lt 6)
    $null = Test-Case -Label "$c (empty 200 body)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200'
    $null = Test-Case -Label "$c (200 without .data.identifier)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{}}'
    $null = Test-Case -Label "$c (unsafe identifier never printed)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{"identifier":"W1;rm -rf"}}'
    $null = Test-Case -Label "$c (identifier with a trailing newline never printed)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{"identifier":"W1\n"}}'
    $null = Test-Case -Label "$c (window shorter than one interval)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -ExpectCalls 2 -Env @{ STRIDE_WAIT_WINDOW_S = '3'; STRIDE_WAIT_INTERVAL_S = '30' } -Responses '404 {}'

    $c = 'review mode prints approved only when reviewed_at is after the completion time'
    $r = Test-Case -Label $c -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'approved' -ExpectCode 0 -ExpectCalls 3 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '10' } -Responses `
        '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:02:54"}}', `
        '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:02:55"}}', `
        '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:05:00Z"}}'
    $log = [string](Get-Content -Raw (Join-Path $Scen 'log') -ErrorAction SilentlyContinue)
    Assert-True "$c`: requests the projected fields" ($log -match [regex]::Escape('/api/tasks/W5?fields=review_status,reviewed_at'))
    $null = Test-Case -Label "$c (a fractional second later counts)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55Z' `
        -ExpectOut 'rejected' -ExpectCode 0 -Responses '200 {"data":{"review_status":"rejected","reviewed_at":"2026-12-03T00:02:55.5"}}'

    $c = 'review mode ignores a stale changes_requested from an earlier round'
    $null = Test-Case -Label $c -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'no decision yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{"review_status":"changes_requested","reviewed_at":"2026-12-01T09:00:00"}}'
    $null = Test-Case -Label "$c (null reviewed_at)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'no decision yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{"review_status":"approved","reviewed_at":null}}'
    $null = Test-Case -Label "$c (unknown status)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'no decision yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '2' } -Responses '200 {"data":{"review_status":"pending","reviewed_at":"2026-12-09T00:00:00"}}'

    $c = 'the stop file makes either mode exit at the next poll'
    $makeStop = { param($p) Set-Content -Path (Join-Path $p '.stride/.continuous-stop') -Value '' }
    $null = Test-Case -Label "$c (ready)" -WaitArgs 'ready' -ExpectOut 'stopped' -ExpectCode 0 -ExpectCalls 0 `
        -Responses '404 {}' -Before $makeStop
    $null = Test-Case -Label "$c (review)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'stopped' -ExpectCode 0 `
        -ExpectCalls 0 -Responses '200 {"data":{}}' -Before $makeStop
    # Created while waiting: a job drops the stop file 3 s in, during a 20 s sleep.
    $proj = New-Project
    Set-Responses -Lines '404 {}'
    $stopJob = Start-Job -ArgumentList (Join-Path $proj '.stride/.continuous-stop') -ScriptBlock {
        param($f) Start-Sleep -Seconds 3; Set-Content -Path $f -Value ''
    }
    $r = Invoke-Wait -Impl 'ps1' -Proj $proj -WaitArgs @('ready') -Env @{ STRIDE_WAIT_WINDOW_S = '60'; STRIDE_WAIT_INTERVAL_S = '20' }
    Remove-Job -Job $stopJob -Force -ErrorAction SilentlyContinue
    Assert-Eq "$c (created while waiting)" 'stopped' $r.Out
    Assert-True "$c (created while waiting ends promptly)" ($r.Elapsed -lt 12)

    $c = '401 exits non-zero without retrying'
    $null = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'auth failed (401)' -ExpectCode 3 -ExpectCalls 1 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '10' } -Responses '401 {"error":"Invalid API token"}'
    $null = Test-Case -Label "$c (403)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'auth failed (403)' -ExpectCode 3 `
        -ExpectCalls 1 -Env @{ STRIDE_WAIT_WINDOW_S = '10' } -Responses '403 {}'
    $null = Test-Case -Label "$c (review 404 not retried)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'error (404)' `
        -ExpectCode 5 -ExpectCalls 1 -Env @{ STRIDE_WAIT_WINDOW_S = '10' } -Responses '404 {}'
    $null = Test-Case -Label "$c (422 not retried)" -WaitArgs 'ready' -ExpectOut 'error (422)' -ExpectCode 5 -ExpectCalls 1 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '10' } -Responses '422 {}'

    $c = '5xx and connection errors back off and keep polling'
    # Long poll off: `hang` relies on the 1 s request timeout firing before the
    # listener gives up at 3 s, and a wait= would stretch that timeout.
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W7' -ExpectCode 0 -ExpectCalls 4 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '30'; STRIDE_WAIT_MAX_TIME_S = '1'; STRIDE_WAIT_LONG_POLL_S = '0' } -Responses '503 {}', 'hang', '429 {}', '200 {"data":{"identifier":"W7"}}'
    Assert-True "$c`: delays grow 1+2+4s" ($r['ps1'].Elapsed -ge 7)
    Assert-Eq "$c`: three backoff notices on stderr" 3 ([regex]::Matches($r['ps1'].Err, 'backing off')).Count
    Assert-True "$c`: stderr never names the URL" ($r['ps1'].Err -notmatch '127\.0\.0\.1')

    $c = "each poll refreshes the orchestrator marker's started_at"
    $proj = New-Project
    Set-Responses -Lines '404 {}'
    $markerPath = Join-Path $proj '.stride/.orchestrator_active'
    [IO.File]::WriteAllText($markerPath, "{`"session_id`":`"sess-1`",`"started_at`":`"2020-01-01T00:00:00Z`",`"pid`":4242}`n")
    $null = Invoke-Wait -Impl 'ps1' -Proj $proj -WaitArgs @('ready') -Env @{ STRIDE_WAIT_WINDOW_S = '2' }
    $m = [IO.File]::ReadAllText($markerPath)
    $today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    Assert-True "$c`: started_at moved to a current UTC stamp" ($m -match ('"started_at":"' + $today + 'T[0-9:]{8}Z"'))
    Assert-True "$c`: session_id and pid kept" ($m -match '"session_id":"sess-1"' -and $m -match '"pid":4242')
    $bytes = [IO.File]::ReadAllBytes($markerPath)
    Assert-True "$c`: no BOM written" (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF))
    Assert-Eq "$c`: no temp file left" 1 @(Get-ChildItem -Force (Join-Path $proj '.stride') | Where-Object { $_.Name -like '.orchestrator_active*' }).Count
    $proj = New-Project
    $null = Invoke-Wait -Impl 'ps1' -Proj $proj -WaitArgs @('ready') -Env @{ STRIDE_WAIT_WINDOW_S = '1' }
    Assert-True "$c`: no marker is never created" (-not (Test-Path (Join-Path $proj '.stride/.orchestrator_active')))
    $proj = New-Project
    [IO.File]::WriteAllText((Join-Path $proj '.stride/.orchestrator_active'), "{`"session_id`":`"x`"}`n")
    $null = Invoke-Wait -Impl 'ps1' -Proj $proj -WaitArgs @('ready') -Env @{ STRIDE_WAIT_WINDOW_S = '1' }
    Assert-Eq "$c`: marker without started_at left alone" "{`"session_id`":`"x`"}`n" ([IO.File]::ReadAllText((Join-Path $proj '.stride/.orchestrator_active')))

    $c = 'end-to-end: empty queue -> wait -> claim -> review decided -> loop continues'
    $null = Test-Case -Label "$c (first window ends empty)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '1' } -Responses '404 {"error":"none"}'
    $null = Test-Case -Label "$c (re-run prints the new task)" -WaitArgs 'ready' -ExpectOut 'W77' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '1' } -Responses '200 {"data":{"identifier":"W77"}}'
    $null = Test-Case -Label "$c (stale decision waits)" -WaitArgs 'review', 'W77', '2026-12-03T00:00:00Z' -ExpectOut 'no decision yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '1' } -Responses '200 {"data":{"review_status":"changes_requested","reviewed_at":"2026-12-01T00:00:00Z"}}'
    $null = Test-Case -Label "$c (re-run prints the decision)" -WaitArgs 'review', 'W77', '2026-12-03T00:00:00Z' -ExpectOut 'approved' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '1' } -Responses '200 {"data":{"review_status":"approved","reviewed_at":"2026-12-03T00:10:00Z"}}'
    $null = Test-Case -Label "$c (the loop goes back to waiting)" -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = '1' } -Responses '404 {"error":"none"}'

    $c = 'Gemini port: 90 s default window'
    Assert-True "$c`: ps1 default window is 90" ((Get-Content -Raw $WaitPs1) -match 'STRIDE_WAIT_WINDOW_S -Default 90\r?\n')
    Assert-True "$c`: bash default window is 90" ((Get-Content -Raw $WaitSh) -match 'knob "\$\{STRIDE_WAIT_WINDOW_S:-\}" 90;')
    Assert-True "$c`: ps1 reads GEMINI_PROJECT_DIR before CLAUDE_PROJECT_DIR" ((Get-Content -Raw $WaitPs1) -match '\$ProjectDir = \$env:GEMINI_PROJECT_DIR\r?\nif \(-not \$ProjectDir\) \{ \$ProjectDir = \$env:CLAUDE_PROJECT_DIR \}')

    $c = 'with the header, the script polls again without sleeping'
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W9' -ExpectCode 0 -ExpectCalls 3 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '2'; STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '20' } `
        -Responses '+404 {}', '+404 {}', '200 {"data":{"identifier":"W9"}}'
    Assert-True "$c`: two held polls, no 30 s sleep" ($r['ps1'].Elapsed -lt 9)
    if ($r.ContainsKey('sh')) { Assert-True "$c`: bash too" ($r['sh'].Elapsed -lt 9) }
    foreach ($k in $r.Keys) {
        Assert-True "$c`: asks the server to hold the request ($k)" ($r[$k].Log -match [regex]::Escape('/api/tasks/next?response_view=slim&wait=2'))
    }

    $c = 'without the header, the script sleeps the interval as before'
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W9' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_INTERVAL_S = '3'; STRIDE_WAIT_WINDOW_S = '20' } `
        -Responses '404 {}', '200 {"data":{"identifier":"W9"}}'
    Assert-True "$c`: slept the 3 s interval" ($r['ps1'].Elapsed -ge 3)
    $null = Test-Case -Label "$c (one interval-bound poll after the first)" -WaitArgs 'ready' -ExpectOut 'no task yet' `
        -ExpectCode 0 -ExpectCalls 2 -Env @{ STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '3' } -Responses '404 {}'
    # A server or proxy that holds the request but sends no header is not
    # long-polling: the interval is still slept even though the hold guard
    # alone would skip it. This is the case that pins the header check.
    $r = Test-Case -Label "$c (held with no header still sleeps the interval)" -WaitArgs 'ready' -ExpectOut 'W9' -ExpectCode 0 `
        -ExpectCalls 2 -Env @{ STRIDE_WAIT_LONG_POLL_S = '2'; STRIDE_WAIT_INTERVAL_S = '4'; STRIDE_WAIT_WINDOW_S = '30' } `
        -Responses '~404 {}', '200 {"data":{"identifier":"W9"}}'
    Assert-True "$c (held with no header: held 2 s plus the 4 s interval)" ($r['ps1'].Elapsed -ge 6)
    $null = Test-Case -Label "$c (held with no header polls no more than the interval allows)" -WaitArgs 'ready' `
        -ExpectOut 'no task yet' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '2'; STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '5' } -Responses '~404 {}'

    $c = 'a folded x-stride-wait: 1, 1 header counts as long-polling in both twins'
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W9' -ExpectCode 0 -ExpectCalls 3 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '2'; STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '20' } `
        -Responses '*404 {}', '*404 {}', '200 {"data":{"identifier":"W9"}}'
    Assert-True "$c`: no 30 s sleep" ($r['ps1'].Elapsed -lt 9)
    if ($r.ContainsKey('sh')) { Assert-True "$c`: bash too" ($r['sh'].Elapsed -lt 9) }

    $c = 'a header with an instant answer never makes the loop spin'
    $null = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'no task yet' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '4'; STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '3' } -Responses '!404 {}'
    $r = Test-Case -Label "$c (429 with the header still backs off)" -WaitArgs 'ready' -ExpectOut 'W7' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_INTERVAL_S = '2'; STRIDE_WAIT_WINDOW_S = '20' } -Responses '!429 {}', '200 {"data":{"identifier":"W7"}}'
    Assert-Eq "$c (429 with the header logs the backoff)" 1 ([regex]::Matches($r['ps1'].Err, 'backing off')).Count
    $r = Test-Case -Label "$c (5xx with the header still backs off)" -WaitArgs 'ready' -ExpectOut 'W7' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_INTERVAL_S = '2'; STRIDE_WAIT_WINDOW_S = '20' } -Responses '!503 {}', '200 {"data":{"identifier":"W7"}}'
    Assert-Eq "$c (5xx with the header logs the backoff)" 1 ([regex]::Matches($r['ps1'].Err, 'backing off')).Count
    Assert-True "$c (5xx with the header waits the backoff)" ($r['ps1'].Elapsed -ge 2)
    # Held for the whole wait, so only the success branch's skip rule could let
    # it through: a 5xx never skips the backoff, however long it was held.
    $r = Test-Case -Label "$c (a held 5xx with the header still backs off)" -WaitArgs 'ready' -ExpectOut 'W7' -ExpectCode 0 -ExpectCalls 2 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '2'; STRIDE_WAIT_INTERVAL_S = '4'; STRIDE_WAIT_WINDOW_S = '30' } -Responses '+503 {}', '200 {"data":{"identifier":"W7"}}'
    Assert-True "$c (a held 5xx with the header waits the backoff)" ($r['ps1'].Elapsed -ge 6)
    if ($r.ContainsKey('sh')) { Assert-True "$c (a held 5xx with the header waits the backoff in bash too)" ($r['sh'].Elapsed -ge 6) }
    # With no hold requested (a zero knob, or review mode) the header alone never
    # skips the interval: the server sends it on every /next answer.
    $null = Test-Case -Label "$c (a zero knob with the header keeps the interval)" -WaitArgs 'ready' -ExpectOut 'no task yet' `
        -ExpectCode 0 -ExpectCalls 2 -Env @{ STRIDE_WAIT_LONG_POLL_S = '0'; STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '3' } `
        -Responses '!404 {}'
    $null = Test-Case -Label "$c (review mode with the header keeps the interval)" -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' `
        -ExpectOut 'no decision yet' -ExpectCode 0 -ExpectCalls 2 -Env @{ STRIDE_WAIT_INTERVAL_S = '30'; STRIDE_WAIT_WINDOW_S = '3' } `
        -Responses '!200 {"data":{"identifier":"W5"}}'

    $c = 'review mode and a zero knob never long-poll'
    $r = Test-Case -Label $c -WaitArgs 'review', 'W5', '2026-12-03T00:02:55' -ExpectOut 'approved' -ExpectCode 0 `
        -Responses '200 {"data":{"review_status":"approved","reviewed_at":"2026-12-04T00:00:00Z"}}'
    foreach ($k in $r.Keys) {
        Assert-True "$c`: review sends no wait= ($k)" ($r[$k].Log -match '/api/tasks/W5' -and $r[$k].Log -notmatch 'wait=')
    }
    $r = Test-Case -Label "$c (STRIDE_WAIT_LONG_POLL_S=0)" -WaitArgs 'ready' -ExpectOut 'W1' -ExpectCode 0 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '0' } -Responses '200 {"data":{"identifier":"W1"}}'
    foreach ($k in $r.Keys) {
        Assert-True "$c`: a zero knob sends no wait= ($k)" ($r[$k].Log -match '/api/tasks/next' -and $r[$k].Log -notmatch 'wait=')
    }
    $null = Test-Case -Label "$c (a wait above the server's 50 is a usage error)" -WaitArgs 'ready' -ExpectOut $Usage `
        -ExpectCode 2 -ExpectCalls 0 -Env @{ STRIDE_WAIT_LONG_POLL_S = '51' } -Responses '200 {}'
    $r = Test-Case -Label "$c (a window shorter than 50 s clamps the wait)" -WaitArgs 'ready' -ExpectOut 'W1' -ExpectCode 0 `
        -Responses '200 {"data":{"identifier":"W1"}}'
    foreach ($k in $r.Keys) {
        Assert-True "$c (the 3 s window asks for wait=3, $k)" ($r[$k].Log -match [regex]::Escape('&wait=3'))
    }

    # The request timeout must outlast the wait: a server holding the request
    # for 3 s answers a script whose own timeout is 1 s, and it still gets
    # the task rather than a transport error.
    $c = "the request timeout is longer than the wait so the request is not cut off"
    $null = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W3' -ExpectCode 0 -ExpectCalls 1 `
        -Env @{ STRIDE_WAIT_LONG_POLL_S = '3'; STRIDE_WAIT_MAX_TIME_S = '1'; STRIDE_WAIT_WINDOW_S = '20' } `
        -Responses '+200 {"data":{"identifier":"W3"}}'

    $c = 'the token travels in a header, never on a command line'
    $r = Test-Case -Label $c -WaitArgs 'ready' -ExpectOut 'W1' -ExpectCode 0 -Responses '200 {"data":{"identifier":"W1"}}'
    $log = [string](Get-Content -Raw (Join-Path $Scen 'log') -ErrorAction SilentlyContinue)
    Assert-True "$c`: Authorization header received" ($log -match [regex]::Escape("Bearer $FakeToken"))
    Assert-True "$c`: curl-like User-Agent" ($log -match "`tcurl/")
    Assert-True "$c`: slim next endpoint" ($log -match [regex]::Escape('/api/tasks/next?response_view=slim'))
    # Only reads, never claims: two waiters can see the same task, and the
    # claim race is the caller's to handle.
    $methods = @(Get-Content (Join-Path $Scen 'log') | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
    Assert-True "$c`: only GET requests, never a claim" (($methods -join ',') -eq 'GET' -and $log -notmatch '/claim')
    $second = Invoke-Wait -Impl 'ps1' -Proj (New-Project) -WaitArgs @('ready')
    Assert-Eq "$c`: a second waiter sees the same task too" 'W1' $second.Out
    Assert-True "$c`: token absent from stdout and stderr" (($r['ps1'].Out + $r['ps1'].Err) -notmatch $FakeToken)

    $c = 'config and usage errors'
    $null = Test-Case -Label "$c (missing auth file)" -WaitArgs 'ready' -ExpectOut 'config missing' -ExpectCode 4 -ExpectCalls 0 `
        -AuthText '-' -Responses '200 {}'
    $null = Test-Case -Label "$c (token missing from .stride_auth.md)" -WaitArgs 'ready' -ExpectOut 'config missing' -ExpectCode 4 `
        -ExpectCalls 0 -AuthText "- **API URL:** ``http://127.0.0.1:$Port```n" -Responses '200 {}'
    $null = Test-Case -Label "$c (plain http to a non-loopback host)" -WaitArgs 'ready' -ExpectOut 'config missing' -ExpectCode 4 `
        -AuthText "- **API URL:** ``http://example.com```n- **API Token:** ``$FakeToken```n" -Responses '200 {}'
    $null = Test-Case -Label "$c (no args)" -WaitArgs @() -ExpectOut $Usage -ExpectCode 2 -ExpectCalls 0 -Responses '200 {}'
    $null = Test-Case -Label "$c (unknown mode)" -WaitArgs 'bogus' -ExpectOut $Usage -ExpectCode 2 -Responses '200 {}'
    $null = Test-Case -Label "$c (extra arg)" -WaitArgs 'ready', 'extra' -ExpectOut $Usage -ExpectCode 2 -Responses '200 {}'
    $null = Test-Case -Label "$c (bad task id)" -WaitArgs 'review', 'a/b', '2026-12-03T00:02:55' -ExpectOut $Usage -ExpectCode 2 -Responses '200 {}'
    $null = Test-Case -Label "$c (bad completed-at)" -WaitArgs 'review', 'W5', 'yesterday' -ExpectOut $Usage -ExpectCode 2 -Responses '200 {}'
    $null = Test-Case -Label "$c (multi-line task id)" -WaitArgs 'review', "W5`n../x", '2026-12-03T00:02:55' -ExpectOut $Usage -ExpectCode 2 -ExpectCalls 0 -Responses '200 {}'
    $null = Test-Case -Label "$c (task id with a trailing newline)" -WaitArgs 'review', "W5`n", '2026-12-03T00:02:55' -ExpectOut $Usage -ExpectCode 2 -Responses '200 {}'
    $null = Test-Case -Label "$c (knob longer than 9 digits)" -WaitArgs 'ready' -ExpectOut $Usage -ExpectCode 2 -ExpectCalls 0 `
        -Env @{ STRIDE_WAIT_INTERVAL_S = '0000000060' } -Responses '200 {}'
    $null = Test-Case -Label "$c (non-digit window)" -WaitArgs 'ready' -ExpectOut $Usage -ExpectCode 2 -ExpectCalls 0 `
        -Env @{ STRIDE_WAIT_WINDOW_S = 'abc' } -Responses '200 {}'
} finally {
    Stop-Job -Job $ListenerJob -ErrorAction SilentlyContinue
    Remove-Job -Job $ListenerJob -Force -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $Root -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
