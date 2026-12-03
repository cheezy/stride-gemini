# test-stride-continuous.ps1 — tests for stride-continuous.ps1, plus bash parity.
#
# Every case runs stride-continuous.ps1 in a fresh temp project and asserts
# its single stdout line, its exit code and what it left in .stride/. When
# bash is on PATH the SAME case is then run through stride-continuous.sh in
# its own fresh project and its stdout, exit code and resulting files must
# match — the bash/PowerShell parity contract.
#
# Run: pwsh -File hooks/test-stride-continuous.ps1

$ErrorActionPreference = 'Continue'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ContPs1 = Join-Path $ScriptDir 'stride-continuous.ps1'
$ContSh = Join-Path $ScriptDir 'stride-continuous.sh'
$PwshExe = (Get-Process -Id $PID).Path
$HaveBash = [bool](Get-Command bash -ErrorAction SilentlyContinue)
$OnWindows = ($env:OS -eq 'Windows_NT')

foreach ($name in 'STRIDE_CONTINUOUS', 'STRIDE_CONTINUOUS_NO_JQ', 'CLAUDE_SESSION_ID', 'CLAUDE_PROJECT_DIR', 'GEMINI_SESSION_ID', 'GEMINI_PROJECT_DIR') {
    Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
}

$script:Pass = 0
$script:Fail = 0
$Usage = 'usage: stride-continuous.sh on <command|words|env> | status | stop | off'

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

$Root = Join-Path ([IO.Path]::GetTempPath()) ('test-stride-continuous-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Root -Force | Out-Null

function New-Project {
    $p = Join-Path $Root ([Guid]::NewGuid().ToString('N').Substring(0, 10))
    New-Item -ItemType Directory -Path (Join-Path $p '.stride') -Force | Out-Null
    return $p
}

# Invoke-Cont <impl> <project> <sid|$null> <STRIDE_CONTINUOUS|$null> <args>
function Invoke-Cont {
    param([string]$Impl, [string]$Proj, $Sid, $Sc, [string[]]$CArgs)
    $env:GEMINI_PROJECT_DIR = $Proj
    if ($null -ne $Sid) { $env:GEMINI_SESSION_ID = $Sid } else { Remove-Item Env:GEMINI_SESSION_ID -ErrorAction SilentlyContinue }
    if ($null -ne $Sc) { $env:STRIDE_CONTINUOUS = $Sc } else { Remove-Item Env:STRIDE_CONTINUOUS -ErrorAction SilentlyContinue }
    if ($Impl -eq 'ps1') {
        $out = & $PwshExe -NoProfile -NonInteractive -File $ContPs1 @CArgs 2>$null
    } else {
        $out = & bash $ContSh @CArgs 2>$null
    }
    $rc = $LASTEXITCODE
    foreach ($n in 'GEMINI_PROJECT_DIR', 'GEMINI_SESSION_ID', 'STRIDE_CONTINUOUS') {
        Remove-Item -Path "Env:$n" -ErrorAction SilentlyContinue
    }
    $lines = @($out)
    return [pscustomobject]@{ Out = ($lines -join "`n"); Lines = $lines.Count; Rc = $rc }
}

function Read-Json {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ([IO.File]::ReadAllText($Path) | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

function Get-Keys {
    param([string]$Path)
    $o = Read-Json $Path
    if ($null -eq $o) { return '' }
    return (@($o.PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
}

# Get-Shape — a comparable summary of what a case left behind.
function Get-Shape {
    param([string]$Proj)
    $s = Join-Path $Proj '.stride'
    $mode = Read-Json (Join-Path $s '.continuous-mode')
    $halt = Read-Json (Join-Path $s '.terminal-state.json')
    $m = 'none'
    if ($null -ne $mode) { $m = "$(Get-Keys (Join-Path $s '.continuous-mode'))|$($mode.session_id)|$($mode.source)" }
    elseif (Test-Path -LiteralPath (Join-Path $s '.continuous-mode')) { $m = 'unparsable' }
    $h = 'none'
    if ($null -ne $halt) { $h = "$(Get-Keys (Join-Path $s '.terminal-state.json'))|$($halt.kind)|$($halt.session_id)" }
    $lp = Test-Path -LiteralPath (Join-Path $s '.loop-state.json')
    $st = Test-Path -LiteralPath (Join-Path $s '.continuous-stop')
    return "mode=$m; halt=$h; loop=$lp; stop=$st"
}

# Each case: a setup step list (run first, results ignored), then the call
# under test. A setup step is @{ Sid; Sc; Args } or @{ Write = '<body>' } or
# @{ StopFile = $true }.
$Cases = @(
    @{ Name = 'on command writes the three keys'; Setup = @(); Sid = 'sess-A'; Sc = $null; Args = @('on', 'command')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|sess-A|command; halt=none; loop=False; stop=False' },
    @{ Name = 'on words'; Setup = @(); Sid = 'sess-A'; Sc = $null; Args = @('on', 'words')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|sess-A|words; halt=none; loop=False; stop=False' },
    @{ Name = 'on env'; Setup = @(); Sid = 'sess-A'; Sc = '1'; Args = @('on', 'env')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|sess-A|env; halt=none; loop=False; stop=False' },
    @{ Name = 'on clears a stale stop file'; Setup = @(@{ StopFile = $true }); Sid = 'sess-A'; Sc = $null; Args = @('on', 'command')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|sess-A|command; halt=none; loop=False; stop=False' },
    @{ Name = 'STRIDE_CONTINUOUS=0 beats the command'; Setup = @(); Sid = 'sess-A'; Sc = '0'; Args = @('on', 'command')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'STRIDE_CONTINUOUS=0 beats env'; Setup = @(); Sid = 'sess-A'; Sc = '0'; Args = @('on', 'env')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'STRIDE_CONTINUOUS=0 removes an own file'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'words') }); Sid = 'sess-A'; Sc = '0'; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, own file'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'command') }); Sid = 'sess-A'; Sc = $null; Args = @('status')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|sess-A|command; halt=none; loop=False; stop=False' },
    @{ Name = 'status, foreign session is removed'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'command') }); Sid = 'sess-B'; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, unknown file vs real id'; Setup = @(@{ Sid = $null; Sc = $null; Args = @('on', 'command') }); Sid = 'sess-B'; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, real-id file vs unknown'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'command') }); Sid = $null; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, unknown vs unknown'; Setup = @(@{ Sid = $null; Sc = $null; Args = @('on', 'command') }); Sid = $null; Sc = $null; Args = @('status')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|unknown|command; halt=none; loop=False; stop=False' },
    @{ Name = 'status, malformed file'; Setup = @(@{ Write = 'not json' }); Sid = 'sess-A'; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, missing session_id'; Setup = @(@{ Write = '{"started_at":"x","source":"command"}' }); Sid = 'sess-A'; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'status, numeric session_id'; Setup = @(@{ Write = '{"session_id":42}' }); Sid = 'sess-A'; Sc = $null; Args = @('status')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'odd session id stored as unknown'; Setup = @(); Sid = 'a"b'; Sc = $null; Args = @('on', 'command')
       Out = 'on'; Rc = 0; Shape = 'mode=session_id,started_at,source|unknown|command; halt=none; loop=False; stop=False' },
    @{ Name = 'stop removes the file and the loop state, no halt record'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'command') }, @{ LoopState = $true }); Sid = 'sess-A'; Sc = $null; Args = @('stop')
       Out = 'stopped'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'off removes the file, no halt record'; Setup = @(@{ Sid = 'sess-A'; Sc = $null; Args = @('on', 'command') }); Sid = 'sess-A'; Sc = $null; Args = @('off')
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'unwritable .stride: on prints off'; Setup = @(@{ ReadOnly = $true }); Sid = 'sess-A'; Sc = $null; Args = @('on', 'command'); Unix = $true
       Out = 'off'; Rc = 0; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'bad source'; Setup = @(); Sid = 'sess-A'; Sc = $null; Args = @('on', 'task')
       Out = $Usage; Rc = 2; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'no subcommand'; Setup = @(); Sid = 'sess-A'; Sc = $null; Args = @()
       Out = $Usage; Rc = 2; Shape = 'mode=none; halt=none; loop=False; stop=False' },
    @{ Name = 'extra argument'; Setup = @(); Sid = 'sess-A'; Sc = $null; Args = @('status', 'x')
       Out = $Usage; Rc = 2; Shape = 'mode=none; halt=none; loop=False; stop=False' }
)

function Invoke-Case {
    param([string]$Impl, $Case)
    $proj = New-Project
    foreach ($step in $Case.Setup) {
        if ($step.ContainsKey('Write')) {
            [IO.File]::WriteAllText((Join-Path $proj '.stride/.continuous-mode'), $step.Write + "`n")
        } elseif ($step.ContainsKey('ReadOnly')) {
            & chmod 555 (Join-Path $proj '.stride')
        } elseif ($step.ContainsKey('LoopState')) {
            [IO.File]::WriteAllText((Join-Path $proj '.stride/.loop-state.json'), "{`"needs_review`":false}`n")
        } elseif ($step.ContainsKey('StopFile')) {
            [IO.File]::WriteAllText((Join-Path $proj '.stride/.continuous-stop'), '')
        } else {
            Invoke-Cont -Impl $Impl -Proj $proj -Sid $step.Sid -Sc $step.Sc -CArgs $step.Args | Out-Null
        }
    }
    $r = Invoke-Cont -Impl $Impl -Proj $proj -Sid $Case.Sid -Sc $Case.Sc -CArgs $Case.Args
    if (-not $OnWindows) { & chmod 755 (Join-Path $proj '.stride') }
    $r | Add-Member -NotePropertyName Leftovers -NotePropertyValue (@(Get-ChildItem -Force -LiteralPath (Join-Path $proj '.stride') | Where-Object { $_.Name -like '*.tmp.*' }).Count)
    $r | Add-Member -NotePropertyName Shape -NotePropertyValue (Get-Shape $proj)
    $mode = Join-Path $proj '.stride/.continuous-mode'
    $iso = $true
    if (Test-Path -LiteralPath $mode) { $iso = ([IO.File]::ReadAllText($mode) -match '"started_at":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"') }
    $r | Add-Member -NotePropertyName Iso -NotePropertyValue $iso
    return $r
}

foreach ($case in $Cases) {
    if ($case.ContainsKey('Unix') -and $OnWindows) { Write-Host "SKIP $($case.Name) (no chmod on Windows)" -ForegroundColor Yellow; continue }
    $p = Invoke-Case -Impl 'ps1' -Case $case
    Assert-Eq "ps1 $($case.Name): no temp file left" 0 $p.Leftovers
    Assert-Eq "ps1 $($case.Name): stdout" $case.Out $p.Out
    Assert-Eq "ps1 $($case.Name): exit" $case.Rc $p.Rc
    Assert-Eq "ps1 $($case.Name): one stdout line" 1 $p.Lines
    Assert-Eq "ps1 $($case.Name): files" $case.Shape $p.Shape
    Assert-True "ps1 $($case.Name): started_at is ISO-8601 UTC" $p.Iso
    if ($HaveBash) {
        $b = Invoke-Case -Impl 'sh' -Case $case
        Assert-Eq "parity $($case.Name): stdout" $p.Out $b.Out
        Assert-Eq "parity $($case.Name): exit" $p.Rc $b.Rc
        Assert-Eq "parity $($case.Name): files" $p.Shape $b.Shape
    }
}

# Gemini port (W3006): session-id and project-dir precedence, both halves.
function Invoke-Precedence {
    param([string]$Impl, [hashtable]$Env)
    $proj = New-Project
    foreach ($k in $Env.Keys) { Set-Item -Path "Env:$k" -Value ($Env[$k] -replace '<PROJ>', $proj) }
    if ($Impl -eq 'ps1') { $null = & $PwshExe -NoProfile -NonInteractive -File $ContPs1 on words 2>$null }
    else { $null = & bash $ContSh on words 2>$null }
    foreach ($k in $Env.Keys) { Remove-Item -Path "Env:$k" -ErrorAction SilentlyContinue }
    $j = Read-Json (Join-Path $proj '.stride/.continuous-mode')
    if ($null -eq $j) { return '<none>' }
    return [string]$j.session_id
}
$PrecCases = @(
    @{ Name = 'GEMINI_SESSION_ID wins over CLAUDE_SESSION_ID'; Env = @{ GEMINI_PROJECT_DIR = '<PROJ>'; GEMINI_SESSION_ID = 'gem-1'; CLAUDE_SESSION_ID = 'cl-1' }; Want = 'gem-1' },
    @{ Name = 'CLAUDE_SESSION_ID is the fallback'; Env = @{ GEMINI_PROJECT_DIR = '<PROJ>'; CLAUDE_SESSION_ID = 'cl-1' }; Want = 'cl-1' },
    @{ Name = 'an invalid GEMINI_SESSION_ID is unknown, not the CLAUDE id'; Env = @{ GEMINI_PROJECT_DIR = '<PROJ>'; GEMINI_SESSION_ID = 'a b'; CLAUDE_SESSION_ID = 'cl-1' }; Want = 'unknown' },
    @{ Name = 'no session id at all is unknown'; Env = @{ GEMINI_PROJECT_DIR = '<PROJ>' }; Want = 'unknown' },
    @{ Name = 'CLAUDE_PROJECT_DIR is the project-dir fallback'; Env = @{ CLAUDE_PROJECT_DIR = '<PROJ>'; GEMINI_SESSION_ID = 'gem-1' }; Want = 'gem-1' }
)
foreach ($pc in $PrecCases) {
    Assert-Eq "ps1 $($pc.Name)" $pc.Want (Invoke-Precedence -Impl 'ps1' -Env $pc.Env)
    if ($HaveBash) { Assert-Eq "sh $($pc.Name)" $pc.Want (Invoke-Precedence -Impl 'sh' -Env $pc.Env) }
}

if (-not $HaveBash) { Write-Host 'SKIP bash parity (bash not on PATH)' -ForegroundColor Yellow }

Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "test-stride-continuous.ps1: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
