<#
.SYNOPSIS
    Бенчмарк: параллельная сортировка слиянием на Convulsions и Nim.

.DESCRIPTION
    Собирает оба бинарника (release), прогоняет матрицу размеров и глубин,
    проверяет корректность (sorted=ok и совпадение контрольных сумм между
    языками), считает медианы и пишет results.json + results.md.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Sizes 1048576,16777216 -Depths 0,4 -Repeats 5
#>
param(
  [object]$Sizes = @(1048576, 4194304, 16777216),
  [object]$Depths = @(0, 4),
  [int]$Repeats = 3,
  [int]$Workers = 0,
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

# Принимаем и `-Sizes 1048576,16777216`, и `-Sizes @(1048576,16777216)`:
# при запуске через `pwsh -File` значение приходит одной строкой.
function ConvertTo-IntList($value, [int[]]$default) {
  if ($null -eq $value) { return $default }
  if ($value -is [array]) { return @($value | ForEach-Object { [int]$_ }) }
  $sep = [char[]]@(',', ';', ' ', "`t")
  $parts = ([string]$value).Split($sep, [StringSplitOptions]::RemoveEmptyEntries)
  if ($parts.Count -eq 0) { return $default }
  return @($parts | ForEach-Object { [int]$_ })
}

$Sizes = ConvertTo-IntList $Sizes @(1048576, 4194304, 16777216)
$Depths = ConvertTo-IntList $Depths @(0, 4)

$Here     = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe   = Join-Path $RepoRoot 'bin\cvn.exe'
$SrcConv  = Join-Path $Here 'parallel_sort.conv'
$SrcNim   = Join-Path $Here 'parallel_sort.nim'
$BinConv  = Join-Path $BuildDir 'parallel_sort_conv'
$BinNim   = Join-Path $BuildDir 'parallel_sort_nim'
$NimCache = Join-Path $BuildDir 'nimcache'

if ($Workers -le 0) { $Workers = [Environment]::ProcessorCount }

New-Item -ItemType Directory -Force $BuildDir | Out-Null

function Format-Inv([double]$v, [string]$fmt = 'N1') {
  return $v.ToString($fmt, $Inv)
}

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

# --- Сборка -----------------------------------------------------------------

$buildInfo = [ordered]@{}

if (-not $SkipBuild) {
  Write-Host "== сборка ==" -ForegroundColor Cyan

  if (-not (Test-Path $CvnExe)) {
    throw "не найден компилятор Convulsions: $CvnExe (соберите nimble build)"
  }

  $convArgs = @('build', '--release', "--workers=$Workers", $SrcConv,
                '-o', $BinConv, '--quiet')
  $convLog = Join-Path $BuildDir 'build_conv.log'
  & $CvnExe @convArgs *>&1 | Tee-Object -FilePath $convLog
  if ($LASTEXITCODE -ne 0) { throw "сборка Convulsions провалилась (см. $convLog)" }
  Write-Host "conv: bin/cvn $($convArgs -join ' ')"

  $nimArgs = @('c', '-d:release', '--checks:off', '--threads:on', '--opt:speed',
               '--passC:-march=native', '--hints:off',
               "--nimcache:$NimCache", "-o:$BinNim.exe", $SrcNim)
  $nimLog = Join-Path $BuildDir 'build_nim.log'
  & nim @nimArgs *>&1 | Tee-Object -FilePath $nimLog
  if ($LASTEXITCODE -ne 0) { throw "сборка Nim провалилась (см. $nimLog)" }
  Write-Host "nim: nim $($nimArgs -join ' ')"
}

$binList = @("$BinConv.exe", "$BinNim.exe")
foreach ($p in $binList) {
  if (-not (Test-Path $p)) { throw "не найден бинарник: $p (запустите без -SkipBuild)" }
}
$buildInfo['conv'] = "bin/cvn build --release --workers=$Workers parallel_sort.conv"
$buildInfo['nim'] = 'nim c -d:release --checks:off --threads:on --opt:speed --passC:-march=native parallel_sort.nim'

# --- Окружение --------------------------------------------------------------

$osInfo = Get-CimInstance Win32_OperatingSystem
$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$envInfo = [ordered]@{
  os           = $osInfo.Caption
  cpu          = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  logicalCores = [Environment]::ProcessorCount
  physicalCores = [int]$cpuInfo.NumberOfCores
  ramGb        = [math]::Round($osInfo.TotalVisibleMemorySize / 1MB, 1)
  workers      = $Workers
  convVersion  = (& $CvnExe version) -join ' '
  nimVersion   = ((& nim --version) | Select-Object -First 1)
  gccVersion   = ((& gcc --version) | Select-Object -First 1)
  date         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}

# --- Прогоны ----------------------------------------------------------------

$langs = @('conv', 'nim')
$runs = New-Object System.Collections.Generic.List[object]
$checks = New-Object System.Collections.Generic.List[object]

Write-Host "== прогоны: sizes=$($Sizes -join ',') depths=$($Depths -join ',') repeats=$Repeats ==" -ForegroundColor Cyan

function Invoke-Run([string]$lang, [int]$n, [int]$depth, [int]$rep) {
  $exe = if ($lang -eq 'conv') { "$BinConv.exe" } else { "$BinNim.exe" }
  $env:BENCH_N = "$n"
  $env:BENCH_DEPTH = "$depth"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $lines = & $exe 2>&1
  $code = $LASTEXITCODE
  $sw.Stop()
  Remove-Item Env:BENCH_N, Env:BENCH_DEPTH -ErrorAction SilentlyContinue

  $kv = @{}
  foreach ($line in @($lines)) {
    $s = ([string]$line).Trim()
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
  }

  return [pscustomobject]@{
    n         = $n
    depth     = $depth
    lang      = $lang
    repeat    = $rep
    exitCode  = $code
    sortUs    = if ($kv.ContainsKey('sort_us')) { [int64]$kv['sort_us'] } else { [int64]-1 }
    genUs     = if ($kv.ContainsKey('gen_us')) { [int64]$kv['gen_us'] } else { [int64]-1 }
    verifyUs  = if ($kv.ContainsKey('verify_us')) { [int64]$kv['verify_us'] } else { [int64]-1 }
    sum       = if ($kv.ContainsKey('sum')) { $kv['sum'] } else { '' }
    sorted    = if ($kv.ContainsKey('sorted')) { $kv['sorted'] } else { '' }
    wallMs    = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
  }
}

foreach ($n in $Sizes) {
  foreach ($depth in $Depths) {
    for ($rep = 1; $rep -le $Repeats; $rep++) {
      # Чередуем порядок языков, чтобы дрейф частоты не благоприятствовал одному.
      $order = if ($rep % 2 -eq 1) { $langs } else { @('nim', 'conv') }
      foreach ($lang in $order) {
        $r = Invoke-Run $lang $n $depth $rep
        $runs.Add($r)
        Write-Host ("  n={0,-9} depth={1} {2,-5} rep={3} sort={4,8} us  wall={5,8} ms  {6}" -f `
          $n, $depth, $lang, $rep, $r.sortUs, $r.wallMs, $r.sorted)
      }
    }
  }
}

# --- Проверки ---------------------------------------------------------------

function Add-Check([string]$name, [bool]$ok, [string]$detail) {
  $checks.Add([pscustomobject]@{ name = $name; ok = $ok; detail = $detail })
  $mark = if ($ok) { 'ok' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("  [{0}] {1}: {2}" -f $mark, $name, $detail) -ForegroundColor $color
}

$allParsed = $true
foreach ($r in $runs) {
  if ($r.sortUs -lt 0 -or $r.sum -eq '' -or $r.exitCode -ne 0) { $allParsed = $false }
}
Add-Check 'все прогоны завершились и выдали метрики' $allParsed `
  "$($runs.Count) прогонов"

$allSorted = $true
foreach ($r in $runs) { if ($r.sorted -ne 'ok') { $allSorted = $false } }
Add-Check 'сортировка корректна (sorted=ok)' $allSorted 'проверка возрастания в программе'

# Контрольные суммы: между языками и между глубинами.
$sumMismatch = @()
$byKey = @{}
foreach ($r in $runs) {
  $k = "$($r.n)|$($r.depth)|$($r.lang)"
  if (-not $byKey.ContainsKey($k)) { $byKey[$k] = @() }
  $byKey[$k] += $r.sum
}
foreach ($n in $Sizes) {
  foreach ($depth in $Depths) {
    $sums = @()
    foreach ($lang in $langs) {
      $k = "$n|$depth|$lang"
      if ($byKey.ContainsKey($k)) {
        $uniq = @($byKey[$k] | Sort-Object -Unique)
        if ($uniq.Count -ne 1) { $sumMismatch += "n=$n depth=$depth $lang нестабильна: $($uniq -join ',')" }
        $sums += $uniq[0]
      }
    }
    if ($sums.Count -eq 2 -and $sums[0] -ne $sums[1]) {
      $sumMismatch += "n=$n depth=$depth conv=$($sums[0]) nim=$($sums[1])"
    }
  }
}
foreach ($n in $Sizes) {
  foreach ($lang in $langs) {
    $perDepth = @()
    foreach ($depth in $Depths) {
      $k = "$n|$depth|$lang"
      if ($byKey.ContainsKey($k)) { $perDepth += (@($byKey[$k] | Sort-Object -Unique))[0] }
    }
    $uniq = @($perDepth | Sort-Object -Unique)
    if ($uniq.Count -gt 1) { $sumMismatch += "n=$n ${lang}: sum зависит от depth ($($uniq -join ','))" }
  }
}
$sumDetail = if ($sumMismatch.Count -eq 0) { 'sum идентичен для conv/nim и depth=0/4' } else { $sumMismatch -join '; ' }
Add-Check 'контрольные суммы совпадают (языки и режимы)' ($sumMismatch.Count -eq 0) $sumDetail

# --- Сводка -----------------------------------------------------------------

$summary = New-Object System.Collections.Generic.List[object]
foreach ($n in $Sizes) {
  foreach ($depth in $Depths) {
    foreach ($lang in $langs) {
      $rows = @($runs | Where-Object { $_.n -eq $n -and $_.depth -eq $depth -and $_.lang -eq $lang })
      if ($rows.Count -eq 0) { continue }
      $sortMs = @($rows | ForEach-Object { [double]$_.sortUs / 1000.0 })
      $wallMs = @($rows | ForEach-Object { [double]$_.wallMs })
      $genMs  = @($rows | ForEach-Object { [double]$_.genUs / 1000.0 })
      $verMs  = @($rows | ForEach-Object { [double]$_.verifyUs / 1000.0 })
      $summary.Add([pscustomobject]@{
        n              = $n
        depth          = $depth
        lang           = $lang
        runs           = $rows.Count
        sortMsMedian   = [math]::Round((Get-Median $sortMs), 3)
        sortMsMin      = [math]::Round((($sortMs | Measure-Object -Minimum).Minimum), 3)
        genMsMedian    = [math]::Round((Get-Median $genMs), 3)
        verifyMsMedian = [math]::Round((Get-Median $verMs), 3)
        wallMsMedian   = [math]::Round((Get-Median $wallMs), 3)
        sum            = $rows[0].sum
      })
    }
  }
}

# Ускорение от параллельности: максимальная глубина против depth=0.
$parDepth = ($Depths | Sort-Object -Descending | Select-Object -First 1)
$hasSeq = ($Depths -contains 0) -and ($null -ne $parDepth) -and ($parDepth -ne 0)
$speedups = @{}
if ($hasSeq) {
  foreach ($n in $Sizes) {
    foreach ($lang in $langs) {
      $seq = $summary | Where-Object { $_.n -eq $n -and $_.depth -eq 0 -and $_.lang -eq $lang }
      $par = $summary | Where-Object { $_.n -eq $n -and $_.depth -eq $parDepth -and $_.lang -eq $lang }
      if ($seq -and $par) {
        $speedups["$n|$lang"] = $seq.sortMsMedian / $par.sortMsMedian
      }
    }
  }

  $badSpeedup = @()
  foreach ($n in $Sizes) {
    $conv = $speedups["$n|conv"]
    $nim = $speedups["$n|nim"]
    if ($n -ge 1048576) {
      if ($null -ne $conv -and $conv -lt 1.2) { $badSpeedup += "conv n=$n speedup=" + (Format-Inv $conv 'N2') }
      if ($null -ne $nim -and $nim -lt 1.2) { $badSpeedup += "nim n=$n speedup=" + (Format-Inv $nim 'N2') }
    }
  }
  $speedupDetail = if ($badSpeedup.Count -eq 0) { "ускорение есть у обоих языков (depth=0 -> $parDepth)" } else { $badSpeedup -join '; ' }
  Add-Check 'параллельный режим быстрее последовательного (>=1.2x на 1M+)' `
    ($badSpeedup.Count -eq 0) $speedupDetail
} else {
  Add-Check 'параллельный режим быстрее последовательного' $false `
    'нужны depth=0 и хотя бы одна глубина > 0 — ускорение не проверить'
}

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

# --- results.json -----------------------------------------------------------

$resultObj = [ordered]@{
  tool        = 'parallel_sort'
  environment = $envInfo
  builds      = $buildInfo
  parameters  = [ordered]@{ sizes = $Sizes; depths = $Depths; repeats = $Repeats }
  runs        = $runs
  summary     = $summary
  speedup     = @($speedups.GetEnumerator() | Sort-Object Name | ForEach-Object {
    [ordered]@{ size = [int]($_.Key -split '\|')[0]; lang = ($_.Key -split '\|')[1]; value = [math]::Round($_.Value, 3) }
  })
  checks      = $checks
  ok          = $checksOk
}
$jsonPath = Join-Path $Here 'results.json'
$resultObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

# --- results.md -------------------------------------------------------------

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: параллельная сортировка слиянием (Convulsions vs Nim)')
$md.Add('')
$md.Add("Сгенерировано: $($envInfo.date)")
$md.Add('')
$md.Add('## Окружение')
$md.Add('')
$md.Add('| Параметр | Значение |')
$md.Add('|---|---|')
foreach ($k in $envInfo.Keys) { $md.Add("| $k | $($envInfo[$k]) |") }
$md.Add('')
$md.Add('## Сборка')
$md.Add('')
$md.Add('- Convulsions: `' + $buildInfo['conv'] + '`')
$md.Add('- Nim: `' + $buildInfo['nim'] + '`')
$md.Add('')
$md.Add('## Замеры (медиана, мс; повторов на точку: ' + $Repeats + ')')
$md.Add('')
$md.Add('| N | режим | depth | Convulsions | Nim | conv seq/par | nim seq/par | Nim/Conv |')
$md.Add('|---:|---|---:|---:|---:|---:|---:|---:|')
foreach ($n in $Sizes) {
  foreach ($depth in $Depths) {
    $c = $summary | Where-Object { $_.n -eq $n -and $_.depth -eq $depth -and $_.lang -eq 'conv' }
    $m = $summary | Where-Object { $_.n -eq $n -and $_.depth -eq $depth -and $_.lang -eq 'nim' }
    if (-not $c -or -not $m) { continue }
    $mode = if ($depth -eq 0) { 'посл.' } else { 'парал.' }
    $cs = if ($speedups.ContainsKey("$n|conv")) { Format-Inv $speedups["$n|conv"] 'N2' + 'x' } else { '—' }
    $ns = if ($speedups.ContainsKey("$n|nim")) { Format-Inv $speedups["$n|nim"] 'N2' + 'x' } else { '—' }
    $ratio = Format-Inv ($m.sortMsMedian / $c.sortMsMedian) 'N2'
    $md.Add("| $n | $mode | $depth | $(Format-Inv $c.sortMsMedian) | $(Format-Inv $m.sortMsMedian) | $cs | $ns | $ratio |")
  }
}
$md.Add('')
$md.Add('`conv seq/par` и `nim seq/par` — ускорение параллельного режима относительно')
$md.Add('последовательного в том же языке (`depth=0 / depth=4`). `Nim/Conv` — отношение')
$md.Add('медиан при одном и том же режиме: < 1 значит Convulsions быстрее.')
$md.Add('')
$md.Add('## Вспомогательные фазы (медиана, мс)')
$md.Add('')
$md.Add('| N | режим | язык | генерация | проверка | wall time процесса |')
$md.Add('|---:|---|---|---:|---:|---:|')
foreach ($s in $summary) {
  $mode = if ($s.depth -eq 0) { 'посл.' } else { 'парал.' }
  $md.Add("| $($s.n) | $mode | $($s.lang) | $(Format-Inv $s.genMsMedian) | $(Format-Inv $s.verifyMsMedian) | $(Format-Inv $s.wallMsMedian) |")
}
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
