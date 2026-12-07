<#
.SYNOPSIS
    Микробенчмарк латентности канала и CPU «спящей» пары.

.DESCRIPTION
    Одна пара продюсер/консьюмер, N передач через канал заданной ёмкости.
    Ёмкость 1 — это режим, в котором обе стороны блокируются на каждой передаче
    и сегодня крутят cvn_task_yield() (полный круг через event loop).

    Скрипт дополнительно снимает CPU-время процесса: именно оно показывает,
    что «заблокированная» пара не спит, а жжёт ядро. Это метрика, которую
    должен убрать этап 4 (парковка вместо опроса).

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Caps 1,16 -Pairs 5000 -Repeats 5
#>
param(
  [object]$Caps = @(1, 16, 1024),
  # 20 000, а не 2 000: CPU% считается по всему процессу, и на коротком прогоне
  # его разбавляет запуск процесса — доля «жжения» получается недостоверной.
  [object]$Pairs = @(20000),
  [int]$Repeats = 3,
  [int]$Workers = 4,
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

function ConvertTo-IntList($value, [int[]]$default) {
  if ($null -eq $value) { return $default }
  if ($value -is [array]) { return @($value | ForEach-Object { [int]$_ }) }
  $sep = [char[]]@(',', ';', ' ', "`t")
  $parts = ([string]$value).Split($sep, [StringSplitOptions]::RemoveEmptyEntries)
  if ($parts.Count -eq 0) { return $default }
  return @($parts | ForEach-Object { [int]$_ })
}

$Caps = ConvertTo-IntList $Caps @(1, 16, 1024)
$Pairs = ConvertTo-IntList $Pairs @(20000)

$Here     = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe   = Join-Path $RepoRoot 'bin\cvn.exe'
$Src      = Join-Path $Here 'channel_pingpong.conv'
$Bin      = Join-Path $BuildDir 'channel_pingpong'

if (-not (Test-Path $CvnExe)) {
  throw "не найден компилятор Convulsions: $CvnExe (соберите nimble build)"
}
New-Item -ItemType Directory -Force $BuildDir | Out-Null

function Format-Inv([double]$v, [string]$fmt = 'N1') { return $v.ToString($fmt, $Inv) }

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

$buildInfo = [ordered]@{}
if (-not $SkipBuild) {
  Write-Host "== сборка ==" -ForegroundColor Cyan
  $bargs = @('build', $Src, '-o', $Bin, '--release', "--fiber-workers=$Workers", '--quiet')
  $blog = Join-Path $BuildDir 'build.log'
  & $CvnExe @bargs *>&1 | Tee-Object -FilePath $blog
  if ($LASTEXITCODE -ne 0) { throw "сборка провалилась (см. $blog)" }
  $buildInfo['conv'] = "bin/cvn build bench/channel_pingpong/channel_pingpong.conv --release --fiber-workers=$Workers"
}
$Exe = "$Bin.exe"
if (-not (Test-Path $Exe)) { throw "не найден бинарник: $Exe (запустите без -SkipBuild)" }

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$osInfo = Get-CimInstance Win32_OperatingSystem
$envInfo = [ordered]@{
  os            = $osInfo.Caption
  cpu           = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  physicalCores = [int]$cpuInfo.NumberOfCores
  logicalCores  = [Environment]::ProcessorCount
  workers       = $Workers
  convVersion   = (& $CvnExe version) -join ' '
  gccVersion    = ((& gcc --version) | Select-Object -First 1)
  date          = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}

$runs = New-Object System.Collections.Generic.List[object]
$checks = New-Object System.Collections.Generic.List[object]

function Add-Check([string]$name, [bool]$ok, [string]$detail) {
  $checks.Add([pscustomobject]@{ name = $name; ok = $ok; detail = $detail })
  $mark = if ($ok) { 'ok' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("  [{0}] {1}: {2}" -f $mark, $name, $detail) -ForegroundColor $color
}

function Invoke-Run([int]$cap, [int]$n, [int]$rep) {
  $env:BENCH_N = "$n"
  $env:BENCH_CAP = "$cap"
  $outFile = Join-Path $BuildDir ("out_cap{0}_n{1}_r{2}.txt" -f $cap, $n, $rep)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process -FilePath $Exe -NoNewWindow -PassThru `
        -RedirectStandardOutput $outFile
  $p.WaitForExit()
  $sw.Stop()
  $cpuSec = $p.TotalProcessorTime.TotalSeconds
  $code = $p.ExitCode
  Remove-Item Env:BENCH_N, Env:BENCH_CAP -ErrorAction SilentlyContinue

  $kv = @{}
  if (Test-Path $outFile) {
    foreach ($line in @(Get-Content $outFile)) {
      $s = ([string]$line).Trim()
      $i = $s.IndexOf('=')
      if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
    }
  }
  $wall = $sw.Elapsed.TotalSeconds
  $cpuPct = if ($wall -gt 0) { [math]::Round(100.0 * $cpuSec / $wall, 1) } else { [double]::NaN }
  $elapsedUs = if ($kv.ContainsKey('elapsed_us')) { [int64]$kv['elapsed_us'] } else { [int64]-1 }
  # Дробные µs из микросекундного таймера программы: целое us_per_pair на
  # быстром канале округляется до нуля.
  $usf = if ($elapsedUs -gt 0 -and $n -gt 0) {
    [double]$elapsedUs / [double]$n
  } else { [double]::NaN }
  return [pscustomobject]@{
    cap       = $cap
    pairs     = $n
    repeat    = $rep
    exitCode  = $code
    usPerPair = if ($kv.ContainsKey('us_per_pair')) { [int64]$kv['us_per_pair'] } else { [int64]-1 }
    usPerPairF = [math]::Round($usf, 3)
    elapsedUs = $elapsedUs
    sum       = if ($kv.ContainsKey('sum')) { $kv['sum'] } else { '' }
    ok        = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
    cpuPercent = $cpuPct
    wallMs    = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
  }
}

Write-Host "== прогоны: caps=$($Caps -join ',') pairs=$($Pairs -join ',') repeats=$Repeats ==" -ForegroundColor Cyan
foreach ($cap in $Caps) {
  foreach ($n in $Pairs) {
    for ($rep = 1; $rep -le $Repeats; $rep++) {
      $r = Invoke-Run $cap $n $rep
      $runs.Add($r)
      Write-Host ("  cap={0,-5} pairs={1,-7} rep={2} {3,10} us/пара  cpu={4,6} %" -f `
        $cap, $n, $rep, $r.usPerPair, $r.cpuPercent)
    }
  }
}

$allParsed = $true
foreach ($r in $runs) {
  if ($r.usPerPair -lt 0 -or $r.sum -eq '' -or $r.exitCode -ne 0) { $allParsed = $false }
}
Add-Check 'все прогоны завершились и выдали метрики' $allParsed "$($runs.Count) прогонов"

$allOk = $true
foreach ($r in $runs) { if ($r.ok -ne '1') { $allOk = $false } }
Add-Check 'ok=1 во всех прогонах' $allOk 'программа подтвердила приём всех сообщений'

$sumBad = @()
foreach ($r in $runs) {
  if ([string]$r.sum -ne [string]$r.pairs) {
    $sumBad += "cap=$($r.cap) pairs=$($r.pairs) got=$($r.sum)"
  }
}
$sumDetail = if ($sumBad.Count -eq 0) { 'получено ровно столько сообщений, сколько отправлено' } else { $sumBad -join '; ' }
Add-Check 'все сообщения дошли' ($sumBad.Count -eq 0) $sumDetail

$summary = New-Object System.Collections.Generic.List[object]
foreach ($cap in $Caps) {
  foreach ($n in $Pairs) {
    $rows = @($runs | Where-Object { $_.cap -eq $cap -and $_.pairs -eq $n })
    if ($rows.Count -eq 0) { continue }
    $us = @($rows | ForEach-Object { [double]$_.usPerPairF })
    $cpu = @($rows | ForEach-Object { [double]$_.cpuPercent })
    $summary.Add([pscustomobject]@{
      cap            = $cap
      pairs          = $n
      repeats        = $rows.Count
      usPerPairMedian = [math]::Round((Get-Median $us), 2)
      usPerPairMin   = ($us | Measure-Object -Minimum).Minimum
      usPerPairMax   = ($us | Measure-Object -Maximum).Maximum
      cpuPercentMedian = [math]::Round((Get-Median $cpu), 1)
    })
  }
}

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

$resultObj = [ordered]@{
  tool        = 'channel_pingpong'
  environment = $envInfo
  builds      = $buildInfo
  parameters  = [ordered]@{ caps = $Caps; pairs = $Pairs; repeats = $Repeats }
  runs        = $runs
  summary     = $summary
  checks      = $checks
  ok          = $checksOk
}
$jsonPath = Join-Path $Here 'results.json'
$resultObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: латентность канала (Convulsions)')
$md.Add('')
$md.Add("Сгенерировано: $($envInfo.date)")
$md.Add('')
$md.Add('## Окружение')
$md.Add('')
$md.Add('| Параметр | Значение |')
$md.Add('|---|---|')
foreach ($key in $envInfo.Keys) { $md.Add("| $key | $($envInfo[$key]) |") }
$md.Add('')
$md.Add('## Сборка')
$md.Add('')
if ($buildInfo.Keys.Count -eq 0) {
  $md.Add('- сборка не выполнялась (`-SkipBuild`)')
} else {
  foreach ($key in $buildInfo.Keys) { $md.Add("- $key`: ``$($buildInfo[$key])``") }
}
$md.Add('')
$md.Add('## Медианы (повторов на точку: ' + $Repeats + ')')
$md.Add('')
$md.Add('| ёмкость | передач | µs/пара | min | max | CPU, % процесса |')
$md.Add('|---:|---:|---:|---:|---:|---:|')
foreach ($s in $summary) {
  $md.Add("| $($s.cap) | $($s.pairs) | $(Format-Inv $s.usPerPairMedian 'N3') | $(Format-Inv $s.usPerPairMin 'N3') | $(Format-Inv $s.usPerPairMax 'N3') | $(Format-Inv $s.cpuPercentMedian) |")
}
$md.Add('')
$md.Add('µs/пара считается из микросекундного `elapsed_us` (QueryPerformanceCounter),')
$md.Add('поэтому дробные значения разрешены: целое `us_per_pair` на быстром канале')
$md.Add('округлилось бы до нуля.')
$md.Add('')
$md.Add('CPU — доля одного ядра, занятая процессом за всё время работы (включая')
$md.Add('поток event loop). На ёмкости 1 обе стороны блокируются на каждой')
$md.Add('передаче и крутят `cvn_task_yield()`, поэтому процесс занимает заметную')
$md.Add('долю ядра; на ёмкости 1024 блокировок нет и CPU близок к нулю. Именно')
$md.Add('эту разницу должен убрать этап 4 (парковка вместо опроса).')
$md.Add('')
$md.Add('## Проверки')
$md.Add('')
foreach ($c in $checks) { $md.Add("- [$(if ($c.ok) { 'x' } else { ' ' })] $($c.name) — $($c.detail)") }
$md.Add('')
$md.Add('## Итог')
$md.Add('')
$md.Add($(if ($checksOk) { 'Все проверки пройдены.' } else { 'Есть провалившиеся проверки — см. раздел выше.' }))
$md.Add('')
$mdPath = Join-Path $Here 'results.md'
$md | Set-Content -LiteralPath $mdPath -Encoding UTF8

Write-Host ''
Write-Host "results: $mdPath" -ForegroundColor Cyan
Write-Host "results: $jsonPath" -ForegroundColor Cyan
if (-not $checksOk) { exit 1 }
exit 0
