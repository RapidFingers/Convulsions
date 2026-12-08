<#
.SYNOPSIS
    Микробенчмарк таймеров event loop: циклы sleep(1) из многих фибер.

.DESCRIPTION
    Каждая фибра паркуется на sleep(1); loop разбирает истёкшие таймеры пачкой.
    Проверки (приёмка этапа 6):
      * все прогоны ok=1 и sleeps > 0;
      * коалесинг пробуждений: wake_writes * 2 <= loop_cmds
        (до этапа 6 каждая парковка писала в wake-pipe ровно один раз);
      * wake_writes <= loop_rounds + 2 (запись не может опережать разбор);
      * каждая парковка прошла через очередь команд: loop_cmds >= sleeps.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Fibers 64,256 -Ms 2000 -Repeats 5
#>
param(
  [object]$Fibers = @(64, 256),
  [int]$Ms = 2000,
  [int]$Repeats = 3,
  [string]$Baseline = '',
  [string]$Tag = '',
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

function ConvertTo-IntList($value, [int[]]$default) {
  if ($null -eq $value) { return $default }
  if ($value -is [array]) { return @($value | ForEach-Object { [int]$_ }) }
  $parts = ([string]$value).Split([char[]]@(',', ';', ' ', "`t"),
    [StringSplitOptions]::RemoveEmptyEntries)
  if ($parts.Count -eq 0) { return $default }
  return @($parts | ForEach-Object { [int]$_ })
}

$Fibers = ConvertTo-IntList $Fibers @(64, 256)

$Here = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe = Join-Path $RepoRoot 'bin\cvn.exe'
$Src = Join-Path $Here 'timer_churn.conv'
$Exe = Join-Path $BuildDir 'timer_churn.exe'
$Suffix = if ($Tag -ne '') { "_$Tag" } else { '' }
$TsvPath = Join-Path $Here ("results$Suffix.tsv")
$JsonPath = Join-Path $Here ("results$Suffix.json")
$MdPath = Join-Path $Here ("results$Suffix.md")

if (-not (Test-Path $CvnExe)) {
  throw "не найден компилятор Convulsions: $CvnExe (соберите nimble build)"
}
New-Item -ItemType Directory -Force $BuildDir | Out-Null

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

function Format-Inv([double]$v, [string]$fmt = 'N3') {
  return $v.ToString($fmt, $Inv)
}

$buildInfo = ''
if (-not $SkipBuild) {
  Write-Host '== сборка ==' -ForegroundColor Cyan
  $log = Join-Path $BuildDir 'build.log'
  & $CvnExe build $Src -o ($Exe -replace '\.exe$', '') --release `
      --fiber-workers=4 --quiet *>&1 | Tee-Object -FilePath $log
  if ($LASTEXITCODE -ne 0) { throw "сборка провалилась (см. $log)" }
  $buildInfo = 'bin/cvn build bench/timer_churn/timer_churn.conv --release --fiber-workers=4'
}
if (-not (Test-Path $Exe)) { throw "не найден бинарник: $Exe" }

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$envInfo = [ordered]@{
  os          = (Get-CimInstance Win32_OperatingSystem).Caption
  cpu         = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  logicalCores = [Environment]::ProcessorCount
  workers     = 4
  convVersion = (& $CvnExe version) -join ' '
  gccVersion  = ((& gcc --version) | Select-Object -First 1)
  date        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}

$rows = New-Object System.Collections.Generic.List[object]

function Invoke-Run([int]$fibers, [int]$rep) {
  $env:BENCH_FIBERS = "$fibers"
  $env:BENCH_MS = "$Ms"
  $env:CVN_STATS = '1'
  $lines = & $Exe 2>&1
  $code = $LASTEXITCODE
  Remove-Item Env:BENCH_FIBERS, Env:BENCH_MS, Env:CVN_STATS -ErrorAction SilentlyContinue

  $kv = @{}
  $stats = ''
  foreach ($line in @($lines)) {
    $s = ([string]$line).Trim()
    if ($s.StartsWith('cvn-stats ')) { $stats = $s; continue }
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
  }
  function StatInt([string]$line, [string]$key) {
    if ($line -eq '') { return [int64]-1 }
    foreach ($part in $line.Split(' ')) {
      if ($part.StartsWith("$key=")) { return [int64]$part.Substring($key.Length + 1) }
    }
    return [int64]-1
  }
  return [pscustomobject]@{
    fibers       = $fibers
    repeat       = $rep
    exitCode     = $code
    sleeps       = if ($kv.ContainsKey('sleeps')) { [int64]$kv['sleeps'] } else { [int64]0 }
    elapsedMs    = if ($kv.ContainsKey('elapsed_ms')) { [int64]$kv['elapsed_ms'] } else { [int64]0 }
    perSec       = if ($kv.ContainsKey('sleeps_per_sec')) { [int64]$kv['sleeps_per_sec'] } else { [int64]0 }
    ok           = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
    loopCmds     = StatInt $stats 'loop_cmds'
    wakeWrites   = StatInt $stats 'wake_writes'
    loopRounds   = StatInt $stats 'loop_rounds'
    parks        = StatInt $stats 'parks'
    stats        = $stats
  }
}

Write-Host "== прогоны: fibers=$($Fibers -join ',') ms=$Ms repeats=$Repeats ==" -ForegroundColor Cyan
foreach ($f in $Fibers) {
  for ($rep = 1; $rep -le $Repeats; $rep++) {
    $r = Invoke-Run $f $rep
    $rows.Add($r)
    Write-Host ("  fibers={0,-4} rep={1} sleeps={2,-8} {3,-8} sleep/s  wake_writes={4} loop_rounds={5} loop_cmds={6}" -f `
      $f, $rep, $r.sleeps, $r.perSec, $r.wakeWrites, $r.loopRounds, $r.loopCmds)
  }
}
$rows | Out-Null

$checks = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$name, [bool]$ok, [string]$detail) {
  $checks.Add([pscustomobject]@{ name = $name; ok = $ok; detail = $detail })
  $mark = if ($ok) { 'ok' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("  [{0}] {1}: {2}" -f $mark, $name, $detail) -ForegroundColor $color
}

Add-Check 'все прогоны завершились и ok=1' `
  (@($rows | Where-Object { $_.exitCode -ne 0 -or $_.ok -ne '1' }).Count -eq 0) `
  "$($rows.Count) прогонов"
Add-Check 'сон действительно происходил' `
  (@($rows | Where-Object { $_.sleeps -le 0 }).Count -eq 0) `
  "sleeps > 0 во всех прогонах"
# Проверки коалесинга — приёмка этапа 6. Для снимка baseline до правок они
# заведомо не выполняются (каждая парковка писала в wake-pipe), поэтому при
# -Tag baseline они не выставляются.
if ($Tag -ne 'baseline') {
  Add-Check 'каждая парковка прошла через очередь команд' `
    (@($rows | Where-Object { $_.loopCmds -lt $_.sleeps }).Count -eq 0) `
    'loop_cmds >= sleeps'
  Add-Check 'коалесинг: одна запись на пачку (wake_writes * 2 <= loop_cmds)' `
    (@($rows | Where-Object { $_.wakeWrites * 2 -gt $_.loopCmds }).Count -eq 0) `
    (($rows | ForEach-Object { "f=$($_.fibers):$($_.wakeWrites)/$($_.loopCmds)" }) -join ' ')
  Add-Check 'запись не опережает разбор (wake_writes <= loop_rounds + 2)' `
    (@($rows | Where-Object { $_.wakeWrites -gt $_.loopRounds + 2 }).Count -eq 0) `
    (($rows | ForEach-Object { "f=$($_.fibers):$($_.wakeWrites)/$($_.loopRounds)" }) -join ' ')
}

$summary = New-Object System.Collections.Generic.List[object]
foreach ($f in $Fibers) {
  $group = @($rows | Where-Object { $_.fibers -eq $f })
  if ($group.Count -eq 0) { continue }
  $summary.Add([pscustomobject]@{
    fibers          = $f
    repeats         = $group.Count
    sleepsMedian    = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.sleeps })), 0)
    perSecMedian    = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.perSec })), 0)
    wakeWritesMed   = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.wakeWrites })), 1)
    loopCmdsMed     = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.loopCmds })), 1)
    loopRoundsMed   = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.loopRounds })), 1)
  })
}

# Сравнение с baseline: не деградировали ни sleep/s, ни коалесинг.
$cmpStatus = 'skipped'
$cmpDetail = 'baseline не задан (-Baseline)'
if ($Baseline -ne '' -and (Test-Path $Baseline)) {
  $base = Import-Csv -Delimiter "`t" $Baseline
  $ok = $true
  $parts = @()
  foreach ($s in $summary) {
    $btsv = @($base | Where-Object { [int]$_.fibers -eq $s.fibers })
    if ($btsv.Count -eq 0) { continue }
    $bMed = Get-Median @($btsv | ForEach-Object { [double]$_.per_sec })
    $parts += "f=$($s.fibers): $(Format-Inv $bMed 'N0') -> $($s.perSecMedian) sleep/s"
    if ([double]$s.perSecMedian -lt 0.9 * $bMed) { $ok = $false }
  }
  $cmpStatus = if ($ok) { 'ok' } else { 'FAIL' }
  $cmpDetail = ($parts -join '; ')
  Add-Check 'timer churn не деградировал против baseline' $ok $cmpDetail
}

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

# --- результаты -------------------------------------------------------------
$tsv = New-Object System.Collections.Generic.List[string]
$tsv.Add("fibers`trepeat`tsleeps`tper_sec`twake_writes`tloop_rounds`tloop_cmds`tok")
foreach ($r in $rows) {
  $tsv.Add("$($r.fibers)`t$($r.repeat)`t$($r.sleeps)`t$($r.perSec)`t$($r.wakeWrites)`t$($r.loopRounds)`t$($r.loopCmds)`t$($r.ok)")
}
$tsv | Set-Content -LiteralPath $TsvPath -Encoding UTF8

[ordered]@{
  tool        = 'timer_churn'
  environment = $envInfo
  build       = $buildInfo
  parameters  = [ordered]@{ fibers = $Fibers; ms = $Ms; repeats = $Repeats }
  runs        = $rows
  summary     = $summary
  checks      = $checks
  baseline    = $cmpStatus
  ok          = $checksOk
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $JsonPath -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: таймеры event loop (timer_churn)')
$md.Add('')
$md.Add("Сгенерировано: $($envInfo.date)")
$md.Add('')
$md.Add('## Окружение')
$md.Add('')
$md.Add('| Параметр | Значение |')
$md.Add('|---|---|')
foreach ($key in $envInfo.Keys) { $md.Add("| $key | $($envInfo[$key]) |") }
$md.Add('')
$md.Add('## Медианы')
$md.Add('')
$md.Add('| фибер | повторов | sleeps | sleep/s | wake_writes | loop_cmds | loop_rounds |')
$md.Add('|---:|---:|---:|---:|---:|---:|---:|')
foreach ($s in $summary) {
  $md.Add("| $($s.fibers) | $($s.repeats) | $(Format-Inv $s.sleepsMedian 'N0') | $(Format-Inv $s.perSecMedian 'N0') | $(Format-Inv $s.wakeWritesMed 'N1') | $(Format-Inv $s.loopCmdsMed 'N1') | $(Format-Inv $s.loopRoundsMed 'N1') |")
}
$md.Add('')
$md.Add('`sleep/s` — сколько пар `sleep(1)`+пробуждение фибра успевает сделать за секунду;')
$md.Add('`wake_writes` до этапа 6 было равно числу парковок, теперь — числу пачек.')
$md.Add('')
$md.Add('## Проверки')
$md.Add('')
foreach ($c in $checks) { $md.Add("- [$(if ($c.ok) { 'x' } else { ' ' })] $($c.name) — $($c.detail)") }
$md.Add('')
$md.Add("Сравнение с baseline: $cmpStatus ($cmpDetail).")
$md.Add('')
$md.Add('Сырые прогоны: `results' + $Suffix + '.tsv`.')
$md | Set-Content -LiteralPath $MdPath -Encoding UTF8

Write-Host ''
Write-Host "results: $MdPath" -ForegroundColor Cyan
Write-Host "results: $JsonPath" -ForegroundColor Cyan
if (-not $checksOk) { exit 1 }
exit 0
