<#
.SYNOPSIS
    Микробенчмарк планировщика: стоимость пары spawn+await.

.DESCRIPTION
    Число воркеров — флаг сборки (--fiber-workers), поэтому бинарник
    пересобирается на каждую точку матрицы. Для каждой точки — медиана из
    повторов; результаты пишутся в results.json и results.md.

    Проверки: все прогоны выдали метрики, ok=1, контрольная сумма совпала с
    ожидаемой и медиана k=1 не растёт с числом воркеров (приёмка этапа 5:
    max <= 2 * median(w=min) + 0.3 µs). До этапа 5 деградация при росте
    воркеров была штатным baseline, теперь это регрессия.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Workers 1,4 -Ns 20000 -Ks 1,8 -Repeats 5
#>
param(
  [object]$Workers = @(1, 2, 4, 12),
  [object]$Ns = @(20000),
  [object]$Ks = @(1, 8),
  [int]$Repeats = 3,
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

$Workers = ConvertTo-IntList $Workers @(1, 2, 4, 12)
$Ns = ConvertTo-IntList $Ns @(20000)
$Ks = ConvertTo-IntList $Ks @(1, 8)

$Here     = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe   = Join-Path $RepoRoot 'bin\cvn.exe'
$Src      = Join-Path $Here 'fiber_spawn.conv'

if (-not (Test-Path $CvnExe)) {
  throw "не найден компилятор Convulsions: $CvnExe (соберите nimble build)"
}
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

# Ожидаемая контрольная сумма: sum_{i<n} ((i % 1000) + 1) либо 36 * (n/8).
function Expected-Sum([int]$n, [int]$k) {
  if ($k -eq 8) {
    return [int64](36 * [math]::Floor($n / 8))
  }
  $cycles = [math]::Floor($n / 1000)
  $rem = $n % 1000
  $s = [int64]($cycles * 500500)
  if ($rem -gt 0) { $s += [int64]($rem * ($rem + 1) / 2) }
  return $s
}

function Get-Exe([int]$workers) {
  return (Join-Path $BuildDir "fiber_spawn_w$workers.exe")
}

$buildInfo = [ordered]@{}
if (-not $SkipBuild) {
  Write-Host "== сборка ==" -ForegroundColor Cyan
  foreach ($w in $Workers) {
    $exe = Get-Exe $w
    $args = @('build', $Src, '-o', ($exe -replace '\.exe$', ''), '--release',
              "--fiber-workers=$w", '--quiet')
    $log = Join-Path $BuildDir "build_w$w.log"
    & $CvnExe @args *>&1 | Tee-Object -FilePath $log
    if ($LASTEXITCODE -ne 0) { throw "сборка w=$w провалилась (см. $log)" }
    $buildInfo["w$w"] = "bin/cvn build bench/fiber_spawn/fiber_spawn.conv --release --fiber-workers=$w"
  }
}

foreach ($w in $Workers) {
  if (-not (Test-Path (Get-Exe $w))) {
    throw "не найден бинарник для w=$w (запустите без -SkipBuild)"
  }
}

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$osInfo = Get-CimInstance Win32_OperatingSystem
$envInfo = [ordered]@{
  os            = $osInfo.Caption
  cpu           = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  physicalCores = [int]$cpuInfo.NumberOfCores
  logicalCores  = [Environment]::ProcessorCount
  workers       = ($Workers -join ',')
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

function Invoke-Run([int]$w, [int]$n, [int]$k, [int]$rep) {
  $env:BENCH_N = "$n"
  $env:BENCH_K = "$k"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $lines = & (Get-Exe $w) 2>&1
  $code = $LASTEXITCODE
  $sw.Stop()
  Remove-Item Env:BENCH_N, Env:BENCH_K -ErrorAction SilentlyContinue

  $kv = @{}
  foreach ($line in @($lines)) {
    $s = ([string]$line).Trim()
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
  }
  $elapsedMs = if ($kv.ContainsKey('elapsed_ms')) { [int64]$kv['elapsed_ms'] } else { [int64]-1 }
  # Дробные µs из elapsed_ms: целое us_per_op после этапа 3 округляется до нуля,
  # то есть упирается в разрешение вывода, а не в измерение.
  $usf = if ($elapsedMs -gt 0 -and $n -gt 0) {
    [double]$elapsedMs * 1000.0 / [double]$n
  } elseif ($kv.ContainsKey('us_per_op')) {
    [double]$kv['us_per_op']   # запасной путь: без NaN в медианах
  } else { [double]::NaN }
  return [pscustomobject]@{
    workers   = $w
    n         = $n
    k         = $k
    mode      = if ($kv.ContainsKey('mode')) { $kv['mode'] } else { '' }
    repeat    = $rep
    exitCode  = $code
    usPerOp   = if ($kv.ContainsKey('us_per_op')) { [int64]$kv['us_per_op'] } else { [int64]-1 }
    usPerOpF  = [math]::Round($usf, 3)
    opsPerSec = if ($kv.ContainsKey('ops_per_sec')) { [int64]$kv['ops_per_sec'] } else { [int64]0 }
    elapsedMs = $elapsedMs
    sum       = if ($kv.ContainsKey('sum')) { $kv['sum'] } else { '' }
    ok        = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
  }
}

Write-Host "== прогоны: workers=$($Workers -join ',') n=$($Ns -join ',') k=$($Ks -join ',') repeats=$Repeats ==" -ForegroundColor Cyan
foreach ($w in $Workers) {
  foreach ($n in $Ns) {
    foreach ($k in $Ks) {
      for ($rep = 1; $rep -le $Repeats; $rep++) {
        $r = Invoke-Run $w $n $k $rep
        $runs.Add($r)
        Write-Host ("  w={0,-2} n={1,-7} k={2} rep={3} {4,10} us/op  elapsed={5} ms" -f `
          $w, $n, $k, $rep, $r.usPerOp, $r.elapsedMs)
      }
    }
  }
}

$allParsed = $true
foreach ($r in $runs) {
  if ($r.usPerOp -lt 0 -or $r.sum -eq '' -or $r.exitCode -ne 0) { $allParsed = $false }
}
Add-Check 'все прогоны завершились и выдали метрики' $allParsed "$($runs.Count) прогонов"

$allOk = $true
foreach ($r in $runs) { if ($r.ok -ne '1') { $allOk = $false } }
Add-Check 'ok=1 во всех прогонах' $allOk 'программа подтвердила выполнение'

$sumBad = @()
foreach ($r in $runs) {
  $want = Expected-Sum $r.n $r.k
  if ([string]$want -ne [string]$r.sum) {
    $sumBad += "w=$($r.workers) n=$($r.n) k=$($r.k) got=$($r.sum) want=$want"
  }
}
$sumDetail = if ($sumBad.Count -eq 0) { 'суммы совпали с ожидаемыми' } else { $sumBad -join '; ' }
Add-Check 'контрольные суммы совпадают с ожидаемыми' ($sumBad.Count -eq 0) $sumDetail

$summary = New-Object System.Collections.Generic.List[object]
foreach ($w in $Workers) {
  foreach ($n in $Ns) {
    foreach ($k in $Ks) {
      $rows = @($runs | Where-Object { $_.workers -eq $w -and $_.n -eq $n -and $_.k -eq $k })
      if ($rows.Count -eq 0) { continue }
      $us = @($rows | ForEach-Object { [double]$_.usPerOpF })
      $summary.Add([pscustomobject]@{
        workers        = $w
        n              = $n
        k              = $k
        mode           = $rows[0].mode
        repeats        = $rows.Count
        usPerOpMedian  = [math]::Round((Get-Median $us), 3)
        usPerOpMin     = ($us | Measure-Object -Minimum).Minimum
        usPerOpMax     = ($us | Measure-Object -Maximum).Maximum
      })
    }
  }
}

# Приёмка этапа 5: цена пары spawn+await не должна зависеть от числа
# воркеров. Порог 2x + 0.3 µs, а не равенство: на этой машине разброс между
# повторами доходит до 2x, и жёсткий порог давал бы ложные провалы. До этапа 5
# стоимость росла в 3 раза (0.8 -> 8.6 µs при 1 -> 12 воркерах).
$k1 = @($summary | Where-Object { $_.k -eq 1 })
if ($k1.Count -ge 2) {
  $minMed = ($k1 | ForEach-Object { [double]$_.usPerOpMedian } | Measure-Object -Minimum).Minimum
  $maxMed = ($k1 | ForEach-Object { [double]$_.usPerOpMedian } | Measure-Object -Maximum).Maximum
  $limit = 2.0 * $minMed + 0.3
  $detail = ($k1 | ForEach-Object { "w=$($_.workers):" + (Format-Inv $_.usPerOpMedian 'N3') }) -join ' '
  Add-Check 'медиана k=1 не растёт с числом воркеров' ($maxMed -le $limit) `
    "$detail, порог $((Format-Inv $limit 'N2')) µs"
} else {
  Add-Check 'медиана k=1 не растёт с числом воркеров' $true `
    'пропущено: нужны ≥2 точек по воркерам'
}

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

$resultObj = [ordered]@{
  tool        = 'fiber_spawn'
  environment = $envInfo
  builds      = $buildInfo
  parameters  = [ordered]@{ ns = $Ns; ks = $Ks; workers = $Workers; repeats = $Repeats }
  runs        = $runs
  summary     = $summary
  checks      = $checks
  ok          = $checksOk
}
$jsonPath = Join-Path $Here 'results.json'
$resultObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

# --- results.md -------------------------------------------------------------
$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: стоимость spawn+await (Convulsions)')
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
$md.Add('## Медианы (µs на пару spawn+await; повторов на точку: ' + $Repeats + ')')
$md.Add('')
$md.Add('| воркеров | N | k | режим | медиана | min | max |')
$md.Add('|---:|---:|---:|---|---:|---:|---:|')
foreach ($s in $summary) {
  $md.Add("| $($s.workers) | $($s.n) | $($s.k) | $($s.mode) | $(Format-Inv $s.usPerOpMedian 'N3') | $(Format-Inv $s.usPerOpMin 'N3') | $(Format-Inv $s.usPerOpMax 'N3') |")
}
$md.Add('')
$md.Add('µs/пара считается из `elapsed_ms` (дробные значения): целое `us_per_op`')
$md.Add('после этапа 3 округляется до нуля и упирается в разрешение вывода.')
$md.Add('')
$md.Add('`k=1` — одна задача в полёте (пинг-понг), `k=8` — пакет из 8 задач.')
$md.Add('Ширина больше 8 недоступна: тип `Task` нельзя сохранить в коллекцию,')
$md.Add('поэтому пакет ограничен локальными переменными.')
$md.Add('')
$md.Add('`k=1` — приёмка этапа 5: медиана не должна расти с числом воркеров')
$md.Add('(порог — в разделе «Проверки»). Рост был до этапа 5: его добавляли')
$md.Add('пробуждение всех воркеров на глобальной постановке и 10-мс опрос в')
$md.Add('простое. Теперь будится один спящий, а простой ждёт до пробуждения со')
$md.Add('страховочным таймаутом 5 с.')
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
