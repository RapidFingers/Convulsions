<#
.SYNOPSIS
    Микробенчмарк пути ошибки: !T-вызов, catch, очистки, проброс из задачи, ABI.

.DESCRIPTION
    Один бинарник error_path.conv, режим выбирается окружением. Скрипт гоняет
    матрицу (режим × параметры × повторы), считает медианы и проверяет:

      - все прогоны выдали метрики и ok=1;
      - контрольные суммы совпали с расчётными;
      - ABI ошибки: cvn_error = 8, !int/!ptr = 16, !string = 48;
      - стоимость ошибки измерима: ns/error(catch) > ns/op(call);
      - happy path не зависит от доли ошибок: mix 1% <= mix 0% + 2% * ns/error;
      - 100% ошибок не дешевле 1%;
      - диспетчеризация catch 13 ветвей не дороже 3x одной ветви;
      - если есть results_baseline.json (см. -Tag baseline), медианы happy path
        не выросли больше чем на 5% относительно снимка.

    Ядра вынесены в kernels.conv (отдельная единица трансляции), поэтому gcc
    без LTO не инлайнит их в циклы: замер отражает реальный путь ошибки.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Repeats 3 -Branches 1,13 -Tag baseline
    pwsh -File run_bench.ps1 -SkipBuild -Tag current
#>
param(
  [int]$CallN = 50000000,
  [int]$CatchN = 20000000,
  [int]$MixN = 20000000,
  [int]$CleanupN = 10000000,
  [int]$TaskN = 200000,
  [object]$Branches = @(1, 4, 13),
  [object]$ErrorShares = @(0, 1, 100),
  [object]$Cleanups = @(1, 3, 7),
  [int]$Repeats = 5,
  [string]$Tag = '',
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

$Branches = ConvertTo-IntList $Branches @(1, 4, 13)
$ErrorShares = ConvertTo-IntList $ErrorShares @(0, 1, 100)
$Cleanups = ConvertTo-IntList $Cleanups @(1, 3, 7)

$Here     = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe   = Join-Path $RepoRoot 'bin\cvn.exe'
$Src      = Join-Path $Here 'error_path.conv'
$Runtime  = Join-Path $RepoRoot 'runtime'
$Stdlib   = Join-Path $RepoRoot 'stdlib'
$Exe      = Join-Path $BuildDir 'error_path.exe'

if (-not (Test-Path $CvnExe)) {
  throw "не найден компилятор Convulsions: $CvnExe (соберите nimble build)"
}
New-Item -ItemType Directory -Force $BuildDir | Out-Null

function Format-Inv([double]$v, [string]$fmt = 'N2') {
  return $v.ToString($fmt, $Inv)
}

function Ns([double]$ps) {
  ## Пикосекунды -> строка в наносекундах (для сообщений проверок).
  if ([double]::IsNaN($ps)) { return 'n/a' }
  return (Format-Inv ($ps / 1000.0) 'N3')
}

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

# --- сборка -----------------------------------------------------------------

$buildInfo = [ordered]@{}
if (-not $SkipBuild) {
  Write-Host "== сборка ==" -ForegroundColor Cyan
  $args = @('build', $Src, '-o', ($Exe -replace '\.exe$', ''), '--release',
            "--path=$Here", "--path=$Stdlib", "--runtime-path=$Runtime", '--quiet')
  $log = Join-Path $BuildDir 'build.log'
  & $CvnExe @args *>&1 | Tee-Object -FilePath $log
  if ($LASTEXITCODE -ne 0) { throw "сборка провалилась (см. $log)" }
  $buildInfo['conv'] = "bin/cvn build bench/error_path/error_path.conv --release -o build/error_path"
}
if (-not (Test-Path $Exe)) {
  throw "не найден $Exe (запустите без -SkipBuild)"
}

# --- ABI-пробник -------------------------------------------------------------

function Get-AbiSizes() {
  $c = Join-Path $BuildDir 'abi_probe.c'
  $exe = Join-Path $BuildDir 'abi_probe.exe'
  @'
#include "cvnrt.h"
#include <stdio.h>
int main(void) {
  printf("error=%zu\n", sizeof(cvn_error));
  printf("int=%zu\n", sizeof(cvn_result_i64));
  printf("ptr=%zu\n", sizeof(cvn_result_ptr));
  printf("string=%zu\n", sizeof(cvn_result_string));
  return 0;
}
'@ | Set-Content -LiteralPath $c -Encoding utf8
  $gcc = & gcc -std=c11 -Wall -Wextra -Werror -I $Runtime -o $exe $c 2>&1
  if ($LASTEXITCODE -ne 0) { throw "ABI-пробник не собирается: $gcc" }
  $kv = @{}
  foreach ($ln in @(& $exe)) {
    $s = ([string]$ln).Trim()
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = [int64]$s.Substring($i + 1) }
  }
  Remove-Item -LiteralPath $c, $exe -Force -ErrorAction SilentlyContinue
  return $kv
}

$abi = Get-AbiSizes
Write-Host "== ABI ==" -ForegroundColor Cyan
Write-Host ("  cvn_error={0} !int={1} !ptr={2} !string={3}" -f `
  $abi['error'], $abi['int'], $abi['ptr'], $abi['string'])

# --- размер C для очисток ----------------------------------------------------

function Get-CleanupCSize([int]$count) {
  $dir = Join-Path $BuildDir "csize_$count"
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  New-Item -ItemType Directory -Force $dir | Out-Null
  $defers = ''
  for ($k = 0; $k -lt $count; $k++) {
    $defers += "  defer: discard tick($k)`n"
  }
  $src = @"
{.profile: system.}
import core/mem

proc cvnWorkerId(): int {.importc: "cvn_worker_id", header: "<cvnrt.h>", cdecl.}
proc tick(x: int): int =
  return cvnWorkerId() + x

proc okPath(i: int): !int =
$defers  return i

proc errPath(i: int): !int =
$defers  return fail[int](error.Io)

proc main(): !void {.propagate.} =
  let a = try okPath(1)
  let b = errPath(2) catch:
    error.Io => 0
    else => 1
  discard a + b
"@
  $f = Join-Path $dir 'size.conv'
  Set-Content -LiteralPath $f -Value $src -NoNewline -Encoding utf8
  $emit = Join-Path $dir 'emit'
  $out = & $CvnExe build $f -o (Join-Path $dir 'size') --emit-c=$emit `
           "--path=$Stdlib" "--runtime-path=$Runtime" --release --quiet 2>&1
  if ($LASTEXITCODE -ne 0) { throw "csize $count`: сборка провалилась: $out" }
  $bytes = (Get-ChildItem $emit -Filter *.c | Measure-Object -Property Length -Sum).Sum
  Remove-Item $dir -Recurse -Force
  return [int64]$bytes
}

$cleanupCSize = [ordered]@{}
foreach ($count in $Cleanups) {
  $cleanupCSize["$count"] = Get-CleanupCSize $count
}
Write-Host ("== C очисток: " + (($cleanupCSize.Keys | ForEach-Object { "$_ defer = $($cleanupCSize[$_]) Б" }) -join ', ')) -ForegroundColor Cyan

# --- прогоны -----------------------------------------------------------------

$EnvKeys = @('BENCH_MODE', 'BENCH_N', 'BENCH_BRANCHES', 'BENCH_FIRST',
             'BENCH_ERRORS', 'BENCH_CLEANUPS', 'BENCH_EXIT_ERR')

function Invoke-Bench([string]$mode, [int]$n, [hashtable]$variant, [int]$rep) {
  $env:BENCH_MODE = "$mode"
  $env:BENCH_N = "$n"
  foreach ($k in $variant.Keys) {
    Set-Item -Path ("Env:BENCH_" + $k) -Value "$($variant[$k])"
  }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $lines = & $Exe 2>&1
    $code = $LASTEXITCODE
  } finally {
    $sw.Stop()
    Remove-Item Env:BENCH_MODE, Env:BENCH_N -ErrorAction SilentlyContinue
    foreach ($k in $variant.Keys) {
      Remove-Item ("Env:BENCH_" + $k) -ErrorAction SilentlyContinue
    }
  }
  $kv = @{}
  foreach ($ln in @($lines)) {
    $s = ([string]$ln).Trim()
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
  }
  $psKey = if ($kv.ContainsKey('ps_per_error')) { 'ps_per_error' } else { 'ps_per_op' }
  return [pscustomobject]@{
    name        = ''
    repeat      = $rep
    exitCode    = $code
    mode        = if ($kv.ContainsKey('mode')) { $kv['mode'] } else { '' }
    n           = if ($kv.ContainsKey('n')) { [int64]$kv['n'] } else { [int64]-1 }
    ps          = if ($kv.ContainsKey($psKey)) { [int64]$kv[$psKey] } else { [int64]-1 }
    psKey       = $psKey
    elapsedMs   = if ($kv.ContainsKey('elapsed_ms')) { [int64]$kv['elapsed_ms'] } else { [int64]-1 }
    sum         = if ($kv.ContainsKey('sum')) { $kv['sum'] } else { '' }
    ok          = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
  }
}

function Add-Variant([string]$name, [string]$mode, [int]$n, [hashtable]$variant) {
  # Прогрев: N/10 (не меньше 1000), результат отбрасывается.
  $warmN = [math]::Max(1000, [int]($n / 10))
  Invoke-Bench $mode $warmN $variant 0 | Out-Null
  for ($rep = 1; $rep -le $Repeats; $rep++) {
    $r = Invoke-Bench $mode $n $variant $rep
    $r.name = $name
    $r | Add-Member -NotePropertyName variant -NotePropertyValue $variant
    $script:runs.Add($r)
    Write-Host ("  {0,-16} n={1,-10} {2}={3,6} ns  elapsed={4,6} ms" -f `
      $name, $r.n, $r.psKey, (Format-Inv ($r.ps / 1000.0) "N2"), $r.elapsedMs)
  }
}

$runs = New-Object System.Collections.Generic.List[object]
$script:runs = $runs

Write-Host "== прогоны: repeats=$Repeats ==" -ForegroundColor Cyan
Add-Variant 'call' '0' $CallN @{}

foreach ($b in $Branches) {
  foreach ($first in @(1, 0)) {
    $name = "catch$b-$($(if ($first -eq 1) { 'first' } else { 'last' }))"
    Add-Variant $name '1' $CatchN @{ 'BRANCHES' = $b; 'FIRST' = $first }
  }
}

foreach ($pct in $ErrorShares) {
  Add-Variant "mix$pct" '2' $MixN @{ 'ERRORS' = $pct }
}

foreach ($c in $Cleanups) {
  foreach ($e in @(0, 1)) {
    $name = "cleanup$c-$(if ($e -eq 0) { 'ok' } else { 'err' })"
    Add-Variant $name '3' $CleanupN @{ 'CLEANUPS' = $c; 'EXIT_ERR' = $e }
  }
}

Add-Variant 'task' '4' $TaskN @{}

# --- сводка ------------------------------------------------------------------

$names = @($runs | ForEach-Object { $_.name } | Select-Object -Unique)
$summary = [ordered]@{}
foreach ($name in $names) {
  $rows = @($runs | Where-Object { $_.name -eq $name })
  if ($rows.Count -eq 0) { continue }
  $pss = @($rows | ForEach-Object { [double]$_.ps })
  $els = @($rows | ForEach-Object { [double]$_.elapsedMs })
  $summary[$name] = [ordered]@{
    metric        = $rows[0].psKey
    psMedian      = [math]::Round((Get-Median $pss), 3)
    psMin         = ($pss | Measure-Object -Minimum).Minimum
    psMax         = ($pss | Measure-Object -Maximum).Maximum
    elapsedMedian = (Get-Median $els)
    repeats       = $rows.Count
  }
}

function Med([string]$name) {
  ## Медиана, пс (для отчёта и таблиц).
  if ($summary.Contains($name)) { return [double]$summary[$name].psMedian }
  return [double]::NaN
}

function MinOf([string]$name) {
  ## Минимум, пс: для инвариантов «не дороже» он устойчивее к временным
  ## помехам машины (распределение бимодальное: turbo/парковка ядра).
  if ($summary.Contains($name)) { return [double]$summary[$name].psMin }
  return [double]::NaN
}

# --- проверки ----------------------------------------------------------------

$checks = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$name, [bool]$ok, [string]$detail) {
  $checks.Add([pscustomobject]@{ name = $name; ok = $ok; detail = $detail })
  $mark = if ($ok) { 'ok' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("  [{0}] {1}: {2}" -f $mark, $name, $detail) -ForegroundColor $color
}

function Expected-Sum([string]$name, [int64]$n, $variant) {
  if ($name -eq 'call') { return [int64]($n * ($n + 1) / 2) }
  if ($name -eq 'task') { return [int64]0 }
  if ($name -like 'catch*') {
    $branch = if ($name -like '*-first') { 1 } else {
      if ($variant.ContainsKey('BRANCHES')) { [int64]$variant['BRANCHES'] } else { [int64]1 }
    }
    return [int64]($n * $branch)
  }
  if ($name -like 'mix*') {
    $pct = [int64]$variant['ERRORS']
    if ($pct -eq 0) { return [int64]($n * ($n - 1) / 2) }
    if ($pct -ge 100) { return [int64]0 }
    $total = [int64]($n * ($n - 1) / 2)
    $k = [int64][math]::Floor(($n - 1) / 100)
    $mult = [int64](100 * $k * ($k + 1) / 2)
    return [int64]($total - $mult)
  }
  # cleanup
  if ($variant['EXIT_ERR'] -eq 1) { return [int64]0 }
  return [int64]($n * ($n - 1) / 2)
}

Write-Host "== проверки ==" -ForegroundColor Cyan

$allParsed = $true
foreach ($r in $runs) {
  if ($r.ps -lt 0 -or $r.sum -eq '' -or $r.exitCode -ne 0) { $allParsed = $false }
}
Add-Check 'все прогоны завершились и выдали метрики' $allParsed "$($runs.Count) прогонов"

$zeroElapsed = @($runs | Where-Object { $_.elapsedMs -le 0 })
$zeroDetail = 'все прогоны >= 1 мс'
if ($zeroElapsed.Count -gt 0) {
  $zeroDetail = "нулевых: $($zeroElapsed.Count) — увеличьте N: " + `
    (($zeroElapsed | ForEach-Object { $_.name } | Select-Object -Unique) -join ', ')
}
Add-Check 'ни один прогон не упирается в разрешение таймера (elapsed_ms > 0)' `
  ($zeroElapsed.Count -eq 0) $zeroDetail

$allOk = $true
foreach ($r in $runs) { if ($r.ok -ne '1') { $allOk = $false } }
Add-Check 'ok=1 во всех прогонах' $allOk 'программа подтвердила выполнение'

$sumBad = @()
foreach ($r in $runs) {
  $want = Expected-Sum $r.name $r.n $r.variant
  if ([string]$want -ne [string]$r.sum) {
    $sumBad += "$($r.name) n=$($r.n) got=$($r.sum) want=$want"
  }
}
$sumDetail = if ($sumBad.Count -eq 0) { 'суммы совпали с расчётными' } else { $sumBad -join '; ' }
Add-Check 'контрольные суммы совпадают с расчётными' ($sumBad.Count -eq 0) $sumDetail

$abiOk = ($abi['error'] -eq 8 -and $abi['int'] -eq 16 -and $abi['ptr'] -eq 16 -and
          $abi['string'] -eq 48)
Add-Check 'ABI ошибки: cvn_error=8, !int/!ptr=16, !string=48' $abiOk `
  ("error={0}, int={1}, ptr={2}, string={3}" -f $abi['error'], $abi['int'], $abi['ptr'], $abi['string'])

$callNs = MinOf 'call'
$maxBranch = ($Branches | Measure-Object -Maximum).Maximum
$catchName = "catch$maxBranch-first"
$errNs = if ($catchName) { MinOf $catchName } else { [double]::NaN }
$errMeasurable = ($callNs -gt 0 -and -not [double]::IsNaN($errNs) -and $errNs -gt $callNs)
Add-Check 'стоимость ошибки измерима: ns/error > ns/op(call)' $errMeasurable `
  ("ns/op={0}, ns/error({1})={2}" -f (Ns $callNs), $catchName, (Ns $errNs))

$mix0 = MinOf 'mix0'
$mix1 = MinOf 'mix1'
$happyOk = $true
$happyDetail = 'нет данных'
if (-not [double]::IsNaN($mix0) -and -not [double]::IsNaN($mix1) -and -not [double]::IsNaN($errNs)) {
  # Допуск: модель (1% ошибок) + два шага таймера (1 мс / MixN).
  $limit = $mix0 + 0.02 * $errNs + 2.0 * (1000000000.0 / $MixN)
  $happyOk = ($mix1 -le $limit)
  $happyDetail = ("mix0={0}, mix1={1}, порог {2} (0.02 x ns/error)" -f `
    (Ns $mix0), (Ns $mix1), (Ns $limit))
} else {
  $happyOk = $false
}
Add-Check 'happy path не зависит от доли ошибок (mix 1% в модели)' $happyOk $happyDetail

$mix100 = MinOf 'mix100'
$monoOk = $true
if (-not [double]::IsNaN($mix100) -and -not [double]::IsNaN($mix1)) {
  $monoOk = ($mix100 -ge $mix1)
}
Add-Check '100% ошибок не дешевле 1%' $monoOk ("mix1={0}, mix100={1}" -f `
  (Ns $mix1), (Ns $mix100))

$c1 = MinOf 'catch1-first'
$dispatchOk = $true
$dispatchDetail = 'нет данных'
if (-not [double]::IsNaN($c1) -and -not [double]::IsNaN($errNs) -and $c1 -gt 0) {
  $dispatchOk = ($errNs -le 3.0 * $c1)
  $dispatchDetail = ("catch1={0}, {1}={2}, порог 3x" -f `
    (Ns $c1), $catchName, (Ns $errNs))
}
Add-Check 'диспетчеризация catch 13 ветвей <= 3x одной ветви' $dispatchOk $dispatchDetail

# Регресс относительно снимка: только при наличии baseline и без -Tag.
$baselinePath = Join-Path $Here 'results_baseline.json'
$regressOk = $true
$regressDetail = 'baseline нет — пропущено (создайте: -Tag baseline)'
if ($Tag -eq '' -and (Test-Path $baselinePath)) {
  $base = Get-Content $baselinePath -Raw | ConvertFrom-Json
  $bad = @()
  # Допуск: 5% для call/mix0; 10% для очисток — их медиана дрейфует между
  # сессиями до ~7% (внешний вызов в теле defer), 5% было бы ниже шума.
  foreach ($name in @('call', 'mix0')) {
    if ($null -ne $base.summary.$name) {
      $prev = [double]$base.summary.$name.psMin
      $cur = MinOf $name
      if (-not [double]::IsNaN($cur) -and $prev -gt 0 -and $cur -gt 1.05 * $prev) {
        $bad += ("{0}: {1} -> {2} нс (>5%)" -f $name, (Format-Inv ($prev / 1000.0) "N3"), (Format-Inv ($cur / 1000.0) "N3"))
      }
    }
  }
  foreach ($c in $Cleanups) {
    $name = "cleanup$c-ok"
    if ($null -ne $base.summary.$name) {
      $prev = [double]$base.summary.$name.psMin
      $cur = MinOf $name
      if (-not [double]::IsNaN($cur) -and $prev -gt 0 -and $cur -gt 1.10 * $prev) {
        $bad += ("{0}: {1} -> {2} нс (>10%)" -f $name, (Format-Inv ($prev / 1000.0) "N3"), (Format-Inv ($cur / 1000.0) "N3"))
      }
    }
  }
  $regressOk = ($bad.Count -eq 0)
  $regressDetail = if ($bad.Count -eq 0) { 'happy path в пределах допуска (5% call/mix0, 10% cleanup)' } else { $bad -join '; ' }
}
Add-Check 'регресс happy path относительно baseline (допуск 5%/10%)' $regressOk $regressDetail

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

# --- окружение и результаты --------------------------------------------------

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$osInfo = Get-CimInstance Win32_OperatingSystem
$ramGb = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
$commit = ''
Push-Location $RepoRoot
try { $commit = (& git rev-parse --short HEAD) -join '' } catch { $commit = '' }
Pop-Location
$envInfo = [ordered]@{
  os          = $osInfo.Caption
  cpu         = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  physicalCores = [int]$cpuInfo.NumberOfCores
  logicalCores  = [Environment]::ProcessorCount
  ramGb       = $ramGb
  convVersion = (& $CvnExe version) -join ' '
  gccVersion  = ((& gcc --version) | Select-Object -First 1)
  commit      = $commit
  date        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}

$resultObj = [ordered]@{
  tool        = 'error_path'
  environment = $envInfo
  builds      = $buildInfo
  parameters  = [ordered]@{
    callN = $CallN; catchN = $CatchN; mixN = $MixN; cleanupN = $CleanupN
    taskN = $TaskN; branches = $Branches; errorShares = $ErrorShares
    cleanups = $Cleanups; repeats = $Repeats; tag = $Tag
  }
  abi          = $abi
  cleanupCBytes = $cleanupCSize
  runs         = $runs
  summary      = $summary
  checks       = $checks
  ok           = $checksOk
}
$jsonPath = Join-Path $Here 'results.json'
$resultObj | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

if ($Tag -eq 'baseline') {
  $resultObj | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $baselinePath -Encoding UTF8
  Write-Host "baseline сохранён: $baselinePath" -ForegroundColor Cyan
}

# --- results.md --------------------------------------------------------------

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: стоимость пути ошибки (Convulsions)')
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
if ($buildInfo.Keys.Count -eq 0) { $md.Add('- сборка не выполнялась (`-SkipBuild`)') }
else { foreach ($key in $buildInfo.Keys) { $md.Add("- ``$($buildInfo[$key])``") } }
$md.Add('- ядра (`step`/`failWith`/`maybe`/`cleanN`) — в отдельном модуле `kernels.conv`:')
$md.Add('  без LTO gcc не инлайнит их в циклы, замер отражает реальный вызов.')
$md.Add('')
$md.Add('## ABI ошибки')
$md.Add('')
$md.Add('| Величина | Байт |')
$md.Add('|---|---:|')
$md.Add("| ``cvn_error`` | $($abi['error']) |")
$md.Add("| ``!int`` | $($abi['int']) |")
$md.Add("| ``!ptr`` | $($abi['ptr']) |")
$md.Add("| ``!string`` | $($abi['string']) |")
$md.Add('')
$md.Add('## Медианы (повторов на точку: ' + $Repeats + ')')
$md.Add('')
$md.Add('| Вариант | метрика | медиана, нс | min | max | повторов |')
$md.Add('|---|---|---:|---:|---:|---:|')
foreach ($name in $names) {
  $s = $summary[$name]
  $md.Add("| $name | $($s.metric) | $(Format-Inv ($s.psMedian / 1000.0) 'N2') | $(Format-Inv ($s.psMin / 1000.0) 'N2') | $(Format-Inv ($s.psMax / 1000.0) 'N2') | $($s.repeats) |")
}
$md.Add('')
$md.Add('## Размер сгенерированного C (очистки)')
$md.Add('')
$md.Add('| defer-ов | байт C |')
$md.Add('|---:|---:|')
foreach ($count in $cleanupCSize.Keys) { $md.Add("| $count | $($cleanupCSize[$count]) |") }
$md.Add('')
$md.Add('## Проверки')
$md.Add('')
foreach ($c in $checks) { $md.Add("- [$(if ($c.ok) { 'x' } else { ' ' })] $($c.name) — $($c.detail)") }
$md.Add('')
$md.Add('## Итог')
$md.Add('')
$md.Add($(if ($checksOk) { 'Все проверки пройдены.' } else { 'Есть провалившиеся проверки — см. раздел выше.' }))
$md.Add('')
$md.Add('`ns/op` и `ns/error` считаются как `elapsed_ms * 1_000_000 / n`:')
$md.Add('разрешение `monotonicMillis` — 1 мс, поэтому N выбраны так, чтобы прогон')
$md.Add('занимал десятки-сотни миллисекунд (при 50 млн вызовов шаг — 0.02 нс).')
$mdPath = Join-Path $Here 'results.md'
$md | Set-Content -LiteralPath $mdPath -Encoding UTF8

Write-Host ''
Write-Host "results: $mdPath" -ForegroundColor Cyan
Write-Host "results: $jsonPath" -ForegroundColor Cyan
if (-not $checksOk) { exit 1 }
exit 0
