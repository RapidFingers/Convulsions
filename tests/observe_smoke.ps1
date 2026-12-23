# Smoke-???????? ?????????? ????????????? ? ???? ??????????.
# Run: powershell -NoProfile -File tests\observe_smoke.ps1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Cvn = Join-Path $Root 'bin\cvn.exe'
$Build = Join-Path $Root 'build'
$Demo = Join-Path $Root 'examples\observe_demo.conv'
$Fixed = Join-Path $Root 'tests\fixtures\observe_fixed.conv'
$LeakFix = Join-Path $Root 'tests\fixtures\observe_leak_fix.conv'
$Heap = Join-Path $Root 'tests\fixtures\observe_heap.conv'
$OutDemo = Join-Path $Build 'obs-smoke-demo'
$OutFixed = Join-Path $Build 'obs-smoke-fixed'
$OutThree = Join-Path $Build 'obs-smoke-three'
$OutHeap = Join-Path $Build 'obs-smoke-heap'

if (-not (Test-Path -LiteralPath $Cvn)) {
  throw "compiler missing: $Cvn"
}
New-Item -ItemType Directory -Force -Path $OutDemo, $OutFixed | Out-Null
if (Test-Path -LiteralPath $OutThree) { Remove-Item -LiteralPath $OutThree -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutThree | Out-Null
if (Test-Path -LiteralPath $OutHeap) { Remove-Item -LiteralPath $OutHeap -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutHeap | Out-Null

function Invoke-Cvn {
  param([string[]]$Arguments)
  & $Cvn @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw ("cvn exited with code {0}: {1}" -f $LASTEXITCODE, ($Arguments -join ' '))
  }
}

function Read-Json {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { throw "artifact missing: $Path" }
  return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Assert-Schema {
  param($Doc, [string]$Schema, [string]$Name)
  if ($Doc.schema -ne $Schema) { throw "${Name}: expected schema $Schema, got $($Doc.schema)" }
}

$env:CVN_SNAPSHOT_FULL = '1'
$env:CVN_REPORT_DIR = $OutDemo
$env:CVN_DEBUG_LEAK_JSON = '1'
Invoke-Cvn @('run', $Demo, '--observe', '--mem=T0,T1', '--profile', '--analyze')
$mem0 = Read-Json (Join-Path $OutDemo 'cvn-mem-1.T0.json')
$mem1 = Read-Json (Join-Path $OutDemo 'cvn-mem-1.T1.json')
$analysis = Read-Json (Join-Path $OutDemo 'cvn-analysis-1.json')
$prof = Read-Json (Join-Path $OutDemo 'cvn-prof-1.json')
Assert-Schema $mem0 'cvn-mem-1' 'cvn-mem-1.T0.json'
Assert-Schema $mem1 'cvn-mem-1' 'cvn-mem-1.T1.json'
Assert-Schema $analysis 'cvn-analysis-1' 'cvn-analysis-1.json'
Assert-Schema $prof 'cvn-prof-1' 'cvn-prof-1.json'
if ($mem0.phase -ne 'T0' -or $mem1.phase -ne 'T1') { throw 'T0/T1 phase mismatch' }
if (-not ($mem0.consistent -eq $true -and $mem1.consistent -eq $true)) { throw 'demo fixture: snapshots are not consistent (stop-the-world barrier)' }
if ($mem0.barrierPauseUs -gt 5000 -or $mem1.barrierPauseUs -gt 5000) { throw ("demo fixture: stop-the-world pause exceeds 5 ms (T0={0} us, T1={1} us)" -f $mem0.barrierPauseUs, $mem1.barrierPauseUs) }
if ($mem0.totals.liveBytes -ge $mem1.totals.liveBytes) { throw 'demo fixture: liveBytes did not grow' }
if (-not ($mem0.PSObject.Properties.Name -contains 'blocks')) { throw 'CVN_SNAPSHOT_FULL=1: blocks[] missing' }
$growth = @($analysis.hypotheses | Where-Object { $_.id -eq 'mem-growth' })
if ($growth.Count -eq 0) { throw 'cvn analyze: mem-growth not found in observe_demo' }
if (-not ($growth[0].action -and $growth[0].suggestionEn)) { throw 'cvn analyze: hypothesis missing action/suggestionEn' }

$exitSnap = Read-Json (Join-Path $OutDemo 'cvn-mem-1.exit.json')
Assert-Schema $exitSnap 'cvn-mem-1' 'cvn-mem-1.exit.json'
if ($exitSnap.label -ne 'exit') { throw 'exit snapshot: label is not exit' }
$leak = Read-Json (Join-Path $OutDemo 'cvn-leak.json')
Assert-Schema $leak 'cvn-leak-1' 'cvn-leak.json'
if ($leak.blocks -le 0) { throw 'cvn-leak.json: expected leaked blocks from observe_demo' }
$idxPath = Join-Path $OutDemo 'cvn-artifacts.jsonl'
if (-not (Test-Path -LiteralPath $idxPath)) { throw 'cvn-artifacts.jsonl missing' }
$idxFirst = (Get-Content -LiteralPath $idxPath -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
if ($idxFirst.schema -ne 'cvn-artifacts-1') { throw 'cvn-artifacts.jsonl: header schema mismatch' }
# Повторный запуск в тот же каталог: прежний cvn-leak.json архивируется, индекс растёт.
Invoke-Cvn @('run', $Demo, '--observe') | Out-Null
$idxLines = @(Get-Content -LiteralPath $idxPath -Encoding UTF8 | Where-Object { $_.Trim() })
if ($idxLines.Count -lt 3) { throw ("cvn-artifacts.jsonl: expected header + 2 records, got {0}" -f $idxLines.Count) }
if (@(Get-ChildItem -LiteralPath $OutDemo -Filter 'cvn-leak.*.json').Count -lt 1) { throw 'cvn-artifacts: archived cvn-leak.*.json not found' }
$ex = (& $Cvn explain 'E-PARSE' '--json' | ConvertFrom-Json)
if ($ex.schema -ne 'cvn-explain-1' -or $ex.code -ne 'E-PARSE' -or @($ex.sites).Count -eq 0) { throw 'explain --json: unexpected document' }
$exAll = (& $Cvn explain '--all' '--json' | ConvertFrom-Json)
if ($exAll.schema -ne 'cvn-explain-1' -or @($exAll.codes).Count -lt 10) { throw 'explain --all --json: unexpected document' }
Remove-Item Env:CVN_DEBUG_LEAK_JSON -ErrorAction SilentlyContinue

$env:CVN_REPORT_DIR = $OutFixed
Invoke-Cvn @('run', $Fixed, '--observe', '--mem=T0,T1')
$f0 = Read-Json (Join-Path $OutFixed 'cvn-mem-1.T0.json')
$f1 = Read-Json (Join-Path $OutFixed 'cvn-mem-1.T1.json')
Assert-Schema $f0 'cvn-mem-1' 'fixed cvn-mem-1.T0.json'
Assert-Schema $f1 'cvn-mem-1' 'fixed cvn-mem-1.T1.json'
if (-not ($f0.consistent -eq $true -and $f1.consistent -eq $true)) { throw 'fixed fixture: snapshots are not consistent' }
if ($f0.totals.liveBytes -ne $f1.totals.liveBytes) { throw 'fixed fixture: liveBytes grew' }
Invoke-Cvn @('memdiff', (Join-Path $OutFixed 'cvn-mem-1.T0.json'), (Join-Path $OutFixed 'cvn-mem-1.T1.json'), ('--out=' + (Join-Path $OutFixed 'cvn-mem-diff-1.json')))
$diff = Read-Json (Join-Path $OutFixed 'cvn-mem-diff-1.json')
Assert-Schema $diff 'cvn-mem-diff-1' 'fixed cvn-mem-diff-1.json'
if (@($diff.growth).Count -ne 0) { throw 'fixed fixture: growth[] is not empty' }

# M1: три снимка в одном процессе — до T1 утечка, после T1 объекты
# освобождаются; диф T0->T1 указывает рост, диф T1->T2 даёт deltaBytes = 0.
$env:CVN_REPORT_DIR = $OutThree
Invoke-Cvn @('run', $LeakFix, '--observe', '--mem=T0,T1,T2') | Out-Null
$t0 = Read-Json (Join-Path $OutThree 'cvn-mem-1.T0.json')
$t1 = Read-Json (Join-Path $OutThree 'cvn-mem-1.T1.json')
$t2 = Read-Json (Join-Path $OutThree 'cvn-mem-1.T2.json')
Assert-Schema $t0 'cvn-mem-1' 'three cvn-mem-1.T0.json'
Assert-Schema $t1 'cvn-mem-1' 'three cvn-mem-1.T1.json'
Assert-Schema $t2 'cvn-mem-1' 'three cvn-mem-1.T2.json'
if (-not ($t0.consistent -eq $true -and $t1.consistent -eq $true -and $t2.consistent -eq $true)) { throw 'three-snapshot fixture: snapshots are not consistent' }
if ($t1.totals.liveBytes -le $t0.totals.liveBytes) { throw 'three-snapshot fixture: no growth before the fix (T0->T1)' }
if ($t2.totals.liveBytes -ne $t1.totals.liveBytes) { throw 'three-snapshot fixture: liveBytes changed after the fix (T1->T2)' }
Invoke-Cvn @('memdiff', (Join-Path $OutThree 'cvn-mem-1.T0.json'), (Join-Path $OutThree 'cvn-mem-1.T1.json'), ('--out=' + (Join-Path $OutThree 'cvn-mem-diff-1.T0-T1.json')))
Invoke-Cvn @('memdiff', (Join-Path $OutThree 'cvn-mem-1.T1.json'), (Join-Path $OutThree 'cvn-mem-1.T2.json'), ('--out=' + (Join-Path $OutThree 'cvn-mem-diff-1.T1-T2.json')))
$d01 = Read-Json (Join-Path $OutThree 'cvn-mem-diff-1.T0-T1.json')
$d12 = Read-Json (Join-Path $OutThree 'cvn-mem-diff-1.T1-T2.json')
Assert-Schema $d01 'cvn-mem-diff-1' 'three cvn-mem-diff-1.T0-T1.json'
Assert-Schema $d12 'cvn-mem-diff-1' 'three cvn-mem-diff-1.T1-T2.json'
if (@($d01.growth).Count -eq 0) { throw 'three-snapshot fixture: T0->T1 growth[] is empty' }
$growthBytes = ($d01.growth | Measure-Object -Property deltaBytes -Sum).Sum
if ($growthBytes -le 0) { throw 'three-snapshot fixture: T0->T1 deltaBytes is not positive' }
if (@($d12.growth).Count -ne 0) { throw 'three-snapshot fixture: T1->T2 growth[] is not empty after the fix' }

# M1: нагрузочная проверка на большой куче (25 000 -> 50 000 живых блоков):
# снимок под барьером остаётся консистентным, пауза барьера не больше 5 мс.
# Проверяем агрегатный снимок (без blocks[]: CVN_SNAPSHOT_FULL=1 пишет до
# CVN_SNAPSHOT_MAX записей блоков и держит барьер дольше).
Remove-Item Env:CVN_SNAPSHOT_FULL -ErrorAction SilentlyContinue
$env:CVN_REPORT_DIR = $OutHeap
Invoke-Cvn @('run', $Heap, '--observe', '--mem=T0,T1') | Out-Null
$h0 = Read-Json (Join-Path $OutHeap 'cvn-mem-1.T0.json')
$h1 = Read-Json (Join-Path $OutHeap 'cvn-mem-1.T1.json')
Assert-Schema $h0 'cvn-mem-1' 'heap cvn-mem-1.T0.json'
Assert-Schema $h1 'cvn-mem-1' 'heap cvn-mem-1.T1.json'
if (-not ($h0.consistent -eq $true -and $h1.consistent -eq $true)) { throw 'heap fixture: snapshots are not consistent' }
if ($h0.totals.liveBlocks -lt 25000 -or $h1.totals.liveBlocks -lt 50000) { throw ("heap fixture: unexpected liveBlocks T0={0} T1={1}" -f $h0.totals.liveBlocks, $h1.totals.liveBlocks) }
if ($h0.barrierPauseUs -gt 5000 -or $h1.barrierPauseUs -gt 5000) { throw ("heap fixture: stop-the-world pause exceeds 5 ms (T0={0} us, T1={1} us)" -f $h0.barrierPauseUs, $h1.barrierPauseUs) }

$OutLimit = Join-Path $Build 'obs-smoke-limit'
if (Test-Path -LiteralPath $OutLimit) { Remove-Item -LiteralPath $OutLimit -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutLimit | Out-Null
$env:CVN_REPORT_DIR = $OutLimit
$env:CVN_SNAPSHOT_FULL = '1'
$env:CVN_SNAPSHOT_BLOCKS_MAX = '2'
$env:CVN_ARTIFACT_KEEP = '5'
Invoke-Cvn @('run', $Demo, '--observe', '--mem=T0,T1') | Out-Null
$lim0 = Read-Json (Join-Path $OutLimit 'cvn-mem-1.T0.json')
if (@($lim0.blocks).Count -eq 0) { throw 'CVN_SNAPSHOT_BLOCKS_MAX: blocks[] unexpectedly empty' }
if (@($lim0.blocks).Count -gt 2) { throw 'CVN_SNAPSHOT_BLOCKS_MAX: blocks[] exceeds limit' }
if (-not ($lim0.PSObject.Properties.Name -contains 'truncated')) { throw 'CVN_SNAPSHOT_BLOCKS_MAX: truncated missing' }
if ($lim0.truncated.blocks -le 0) { throw 'CVN_SNAPSHOT_BLOCKS_MAX: truncated.blocks is not positive' }
$limFiles = @(Get-ChildItem -LiteralPath $OutLimit -Filter 'cvn-mem-1*.json')
if ($limFiles.Count -lt 3) { throw ("CVN_ARTIFACT_KEEP: expected T0,T1,exit snapshots, got {0}" -f $limFiles.Count) }
Remove-Item Env:CVN_SNAPSHOT_BLOCKS_MAX -ErrorAction SilentlyContinue
Remove-Item Env:CVN_ARTIFACT_KEEP -ErrorAction SilentlyContinue

$Echo = Join-Path $Root 'bench\echo_server\echo_server.conv'
$EchoExe = Join-Path $Build 'obs-smoke-echo.exe'
$OutProf = Join-Path $Build 'obs-smoke-prof'
if (Test-Path -LiteralPath $OutProf) { Remove-Item -LiteralPath $OutProf -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutProf | Out-Null
Invoke-Cvn @('build', $Echo, '--debug', '-o', $EchoExe, '--quiet', '--no-cache')
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $EchoExe
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.EnvironmentVariables['CVN_SNAPSHOT_ENABLE'] = '1'
$psi.EnvironmentVariables['CVN_PROF'] = '1'
$psi.EnvironmentVariables['CVN_REPORT_DIR'] = $OutProf
$psi.EnvironmentVariables['CVN_ARTIFACT_KEEP'] = '2'
$proc = [System.Diagnostics.Process]::Start($psi)
try {
  $pidFile = Join-Path $OutProf 'cvn-pid.txt'
  $deadline = (Get-Date).AddSeconds(8)
  while (-not (Test-Path -LiteralPath $pidFile)) {
    if ($proc.HasExited) { throw 'echo_server exited before pid file' }
    if ((Get-Date) -gt $deadline) { throw 'echo_server pid file timeout' }
    Start-Sleep -Milliseconds 50
  }
  $serverPid = (Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8).Trim()
  Start-Sleep -Milliseconds 400
  Invoke-Cvn @('snapshot', $serverPid, 'mem', '--label=m0', ('--report-dir=' + $OutProf), '--timeout=8000') | Out-Null
  Invoke-Cvn @('snapshot', $serverPid, 'mem', '--label=m1', ('--report-dir=' + $OutProf), '--timeout=8000') | Out-Null
  Invoke-Cvn @('snapshot', $serverPid, 'mem', '--label=m2', ('--report-dir=' + $OutProf), '--timeout=8000') | Out-Null
  $memFiles = @(Get-ChildItem -LiteralPath $OutProf -Filter 'cvn-mem-1*.json')
  if ($memFiles.Count -ne 2) { throw ("snapshot rotation: expected 2 mem snapshots, got {0}" -f $memFiles.Count) }
  if (-not (Test-Path -LiteralPath (Join-Path $OutProf 'cvn-mem-1.m2.json'))) { throw 'snapshot rotation: newest mem snapshot missing' }
  if (Test-Path -LiteralPath (Join-Path $OutProf 'cvn-mem-1.m0.json')) { throw 'snapshot rotation: oldest mem snapshot not removed' }
  $liveMem = Read-Json (Join-Path $OutProf 'cvn-mem-1.m2.json')
  Assert-Schema $liveMem 'cvn-mem-1' 'live cvn-mem-1.m2.json'
  if (-not ($liveMem.consistent -eq $true)) { throw 'live mem snapshot of echo_server is not consistent (stop-the-world barrier)' }
  Invoke-Cvn @('snapshot', $serverPid, 'prof', '--label=P0', ('--report-dir=' + $OutProf), '--timeout=8000') | Out-Null
  Invoke-Cvn @('snapshot', $serverPid, 'prof', '--label=P1', ('--report-dir=' + $OutProf), '--reset', '--timeout=8000') | Out-Null
  $p0 = Read-Json (Join-Path $OutProf 'cvn-prof-1.P0.json')
  $p1 = Read-Json (Join-Path $OutProf 'cvn-prof-1.P1.json')
  Assert-Schema $p0 'cvn-prof-1' 'live cvn-prof-1.P0.json'
  Assert-Schema $p1 'cvn-prof-1' 'live cvn-prof-1.P1.json'
  if ($p0.label -ne 'P0' -or $p1.label -ne 'P1') { throw 'live prof: label mismatch' }
  if (@($p0.procs).Count -eq 0) { throw 'live prof: P0 has no procs' }
} finally {
  if (-not $proc.HasExited) { $proc.Kill() }
  $proc.WaitForExit()
}

$Py = Get-Command python -ErrorAction SilentlyContinue
if ($Py) {
  & $Py.Source (Join-Path $PSScriptRoot 'observe_mcp_smoke.py') $EchoExe
  if ($LASTEXITCODE -ne 0) { throw 'observe_mcp_smoke.py failed' }
  & $Py.Source (Join-Path $PSScriptRoot 'observe_mcp_start_smoke.py')
  if ($LASTEXITCODE -ne 0) { throw 'observe_mcp_start_smoke.py failed' }
} else {
  Write-Warning 'python not found; MCP smoke skipped'
}

Write-Output 'observe-smoke: ok (cvn-mem-1, cvn-prof-1, cvn-analysis-1, cvn-mem-diff-1, stop-the-world consistent snapshots, three snapshots T0->T1->T2 with deltaBytes=0 after fix, large-heap 25k->50k blocks pause<=5ms, live prof P0/P1 with reset, exit snapshot, leak JSON + cvn-artifacts.jsonl history, truncated, CVN_SNAPSHOT_BLOCKS_MAX + CVN_ARTIFACT_KEEP, explain --json, action/suggestionEn)'
