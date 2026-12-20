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
$OutDemo = Join-Path $Build 'obs-smoke-demo'
$OutFixed = Join-Path $Build 'obs-smoke-fixed'

if (-not (Test-Path -LiteralPath $Cvn)) {
  throw "compiler missing: $Cvn"
}
New-Item -ItemType Directory -Force -Path $OutDemo, $OutFixed | Out-Null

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
if ($mem0.totals.liveBytes -ge $mem1.totals.liveBytes) { throw 'demo fixture: liveBytes did not grow' }
if (-not ($mem0.PSObject.Properties.Name -contains 'blocks')) { throw 'CVN_SNAPSHOT_FULL=1: blocks[] missing' }
$growth = @($analysis.hypotheses | Where-Object { $_.id -eq 'mem-growth' })
if ($growth.Count -eq 0) { throw 'cvn analyze: mem-growth not found in observe_demo' }

$env:CVN_REPORT_DIR = $OutFixed
Invoke-Cvn @('run', $Fixed, '--observe', '--mem=T0,T1')
$f0 = Read-Json (Join-Path $OutFixed 'cvn-mem-1.T0.json')
$f1 = Read-Json (Join-Path $OutFixed 'cvn-mem-1.T1.json')
Assert-Schema $f0 'cvn-mem-1' 'fixed cvn-mem-1.T0.json'
Assert-Schema $f1 'cvn-mem-1' 'fixed cvn-mem-1.T1.json'
if ($f0.totals.liveBytes -ne $f1.totals.liveBytes) { throw 'fixed fixture: liveBytes grew' }
Invoke-Cvn @('memdiff', (Join-Path $OutFixed 'cvn-mem-1.T0.json'), (Join-Path $OutFixed 'cvn-mem-1.T1.json'), ('--out=' + (Join-Path $OutFixed 'cvn-mem-diff-1.json')))
$diff = Read-Json (Join-Path $OutFixed 'cvn-mem-diff-1.json')
Assert-Schema $diff 'cvn-mem-diff-1' 'fixed cvn-mem-diff-1.json'
if (@($diff.growth).Count -ne 0) { throw 'fixed fixture: growth[] is not empty' }

Write-Output 'observe-smoke: ok (cvn-mem-1, cvn-prof-1, cvn-analysis-1, cvn-mem-diff-1)'
