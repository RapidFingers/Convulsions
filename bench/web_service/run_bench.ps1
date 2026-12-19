<#
.SYNOPSIS
    Сравнение производительности веб-сервиса на Convulsions и на Go.

.DESCRIPTION
    Собирает оба сервера (bench/web_service/convulsions/web_service.conv,
    bench/web_service/go/main.go), общий нагрузчик (loadgen/main.go) и
    прогоняет матрицу conns x repeats для каждого эндпоинта. Пишет результаты
    в results.tsv / results.json / results.md.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Conns 1,64,256 -Msgs 200 -Repeats 3
#>
param(
  [object]$Conns = @(1, 64, 256),
  [int]$Msgs = 200,
  [int]$Repeats = 3,
  [string]$Paths = '/ping,/json',
  [int]$PortConv = 18081,
  [int]$PortGo = 18082,
  [int]$Workers = 0,
  [int]$Domains = 4,
  [switch]$SkipBuild,
  [int]$Loadgens = 1,
  [switch]$PinCores,
  [int]$StackKb = 128,
  [int]$LoopWorkers = 0,
  [switch]$StealingLanes,
  [switch]$SkipPoolCross,
  [switch]$RawLoadgen
)

if ($Workers -le 0) { $Workers = [Environment]::ProcessorCount }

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
$Conns = ConvertTo-IntList $Conns @(1, 64, 256)
$PathList = @($Paths.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })

$Here = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe = Join-Path $RepoRoot 'bin\cvn.exe'
$GoExe = 'C:\golang\bin\go.exe'
$ConvExe = Join-Path $BuildDir 'web_service_conv.exe'
$GoSrvExe = Join-Path $BuildDir 'web_service_go.exe'
$LoadExe = Join-Path $BuildDir 'loadgen.exe'
if ($RawLoadgen) { $LoadExe = Join-Path $BuildDir 'loadgen_raw.exe' }

New-Item -ItemType Directory -Force $BuildDir | Out-Null

if (-not $SkipBuild) {
  Write-Host '== сборка ==' -ForegroundColor Cyan
  $buildArgs = @("build", (Join-Path $Here 'convulsions\web_service.conv'), "-o", (Join-Path $BuildDir 'web_service_conv'), "--release", "--quiet", "--fiber-workers=$Workers")
  if ($StackKb -gt 0) { $buildArgs += "--stack-size=$StackKb" }
  if ($LoopWorkers -gt 0) { $buildArgs += "--fiber-loop-workers=$LoopWorkers" }
  if ($StealingLanes) { $buildArgs += "--fiber-stealing-lanes" }
  & $CvnExe @buildArgs
  if ($LASTEXITCODE -ne 0) { throw 'сборка Convulsions-сервера провалилась' }
  & $GoExe build -o $GoSrvExe (Join-Path $Here 'go\main.go')
  if ($LASTEXITCODE -ne 0) { throw 'сборка Go-сервера провалилась' }
  if ($RawLoadgen) {
    & $GoExe build -o $LoadExe (Join-Path $Here 'loadgen_raw\main.go')
  } else {
    & $GoExe build -o $LoadExe (Join-Path $Here 'loadgen\main.go')
  }
  if ($LASTEXITCODE -ne 0) { throw 'сборка нагрузчика провалилась' }
}

# --- проверка pool_cross на accepting-пути (CVN_STATS=1, штатное завершение) ---
$poolCross = $null
$poolDepthTotal = $null
$poolCrossOk = $true
if (-not $SkipPoolCross) {
  Write-Host '== проверка pool_cross ==' -ForegroundColor Cyan
  $pcOut = Join-Path $BuildDir 'pool_cross.out'
  $pcErr = Join-Path $BuildDir 'pool_cross.err'
  Remove-Item $pcOut, $pcErr -ErrorAction SilentlyContinue
  $pcPort = $PortConv + 3
  $env:BENCH_PORT = "$pcPort"
  $env:BENCH_DOMAINS = "$Domains"
  $env:BENCH_LIFETIME_MS = '2500'
  $env:CVN_STATS = '1'
  $pc = Start-Process -FilePath $ConvExe -RedirectStandardOutput $pcOut -RedirectStandardError $pcErr -PassThru -NoNewWindow
  Remove-Item Env:BENCH_PORT, Env:BENCH_DOMAINS, Env:BENCH_LIFETIME_MS, Env:CVN_STATS -ErrorAction SilentlyContinue
  $pcReady = $false
  $pcDeadline = (Get-Date).AddSeconds(10)
  while ((Get-Date) -lt $pcDeadline) {
    Start-Sleep -Milliseconds 50
    if (Test-Path $pcOut) {
      $pcReadyText = Get-Content -LiteralPath $pcOut -Raw -ErrorAction SilentlyContinue
      if ($pcReadyText -match 'ready=1') { $pcReady = $true; break }
    }
    if ($pc.HasExited) { break }
  }
  if ($pcReady) {
    & $LoadExe -url "http://127.0.0.1:$pcPort/ping" -c 4 -n 25 | Out-Null
  }
  $pc.WaitForExit(10000) | Out-Null
  try { if (-not $pc.HasExited) { $pc.Kill() } } catch {}
  $pcText = if (Test-Path $pcErr) { [string](Get-Content -LiteralPath $pcErr -Raw -ErrorAction SilentlyContinue) } else { '' }
  $mCross = [regex]::Match($pcText, 'pool_cross=(\d+)')
  if ($mCross.Success) { $poolCross = [int]$mCross.Groups[1].Value }
  $mDepth = [regex]::Match($pcText, 'pool_depth_total=(\d+)')
  if ($mDepth.Success) { $poolDepthTotal = [int]$mDepth.Groups[1].Value }
  # Ожидание: pool_cross == Domains — ровно стартовые acceptor-спавны из main
  # (spawn in lane[i]), на каждое соединение — ноль (spawn без in наследует домен).
  $poolCrossOk = ($pcReady -and $null -ne $poolCross -and $poolCross -eq $Domains)
  $pcStatus = if ($poolCrossOk) { 'ok' } else { 'FAIL' }
  Write-Host ("  ready={0} pool_cross={1} domains={2} pool_depth_total={3} -> {4}" -f $pcReady, $poolCross, $Domains, $poolDepthTotal, $pcStatus) -ForegroundColor $(if ($poolCrossOk) { 'DarkGray' } else { 'Red' })
}

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}
function Format-Inv([double]$v, [string]$fmt = 'N1') {
  return $v.ToString($fmt, $Inv)
}

function Get-AffinityMask([int]$start, [int]$count) {
  $mask = 0
  for ($k = 0; $k -lt $count; $k++) { $mask = $mask -bor (1 -shl ($start + $k)) }
  return [IntPtr]$mask
}

function Invoke-ServerRun([string]$exe, [int]$port, [string]$path, [int]$conns, [int]$rep) {
  $out = Join-Path $BuildDir ("srv_{0}_{1}_{2}.out" -f (Split-Path $exe -Leaf), $path.Trim('/'), $rep)
  $err = $out -replace '\.out$', '.err'
  Remove-Item $out, $err -ErrorAction SilentlyContinue
  $env:BENCH_PORT = "$port"
  $p = Start-Process -FilePath $exe -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -NoNewWindow
  Remove-Item Env:BENCH_PORT -ErrorAction SilentlyContinue

  $ready = $false
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 50
    if (Test-Path $out) {
      $text = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
      if ($text -match 'ready=1') { $ready = $true; break }
    }
    if ($p.HasExited) { break }
  }
  if (-not $ready) {
    try { if (-not $p.HasExited) { $p.Kill() } } catch {}
    throw "Сервер $exe не поднялся (см. $err)"
  }

  $lgCount = [Math]::Min([Math]::Max(1, $Loadgens), [Math]::Max(1, $conns))
  $serverMask = $null
  $lgMasks = @()
  if ($PinCores) {
    $logical = [Environment]::ProcessorCount
    $srvCores = [Math]::Max(1, [int]($logical * 2 / 3))
    if ($srvCores -ge $logical) { $srvCores = [Math]::Max(1, $logical - 1) }
    $serverMask = Get-AffinityMask 0 $srvCores
    $rest = [Math]::Max($lgCount, $logical - $srvCores)
    for ($j = 0; $j -lt $lgCount; $j++) {
      $st = $srvCores + [int][Math]::Floor($j * $rest / $lgCount)
      $en = $srvCores + [int][Math]::Floor(($j + 1) * $rest / $lgCount)
      if ($en -le $st) { $en = $st + 1 }
      $lgMasks += Get-AffinityMask $st ($en - $st)
    }
    try { $p.ProcessorAffinity = $serverMask } catch {}
  }

  $partConns = @()
  $baseC = [int][Math]::Floor($conns / $lgCount)
  $remC = $conns % $lgCount
  for ($j = 0; $j -lt $lgCount; $j++) {
    $n = $baseC
    if ($j -lt $remC) { $n = $n + 1 }
    $partConns += $n
  }

  $outputs = @()
  $code = 0
  if ($lgCount -eq 1 -and -not $PinCores) {
    $lines = & $LoadExe -url "http://127.0.0.1:$port$path" -c $conns -n $Msgs 2>&1
    $code = $LASTEXITCODE
    $outputs += ,@($lines)
  } else {
    $jobs = @()
    for ($j = 0; $j -lt $lgCount; $j++) {
      if ($partConns[$j] -le 0) { continue }
      $lo = Join-Path $BuildDir ("lg_{0}_{1}_{2}_{3}_{4}.out" -f (Split-Path $exe -Leaf), $path.Trim('/'), $conns, $rep, $j)
      $le = $lo -replace '\.out$', '.err'
      Remove-Item $lo, $le -ErrorAction SilentlyContinue
      $lp = Start-Process -FilePath $LoadExe -ArgumentList @("-url", "http://127.0.0.1:$port$path", "-c", "$($partConns[$j])", "-n", "$Msgs") -RedirectStandardOutput $lo -RedirectStandardError $le -PassThru -NoNewWindow
      if ($PinCores -and $j -lt $lgMasks.Count) { try { $lp.ProcessorAffinity = $lgMasks[$j] } catch {} }
      $jobs += [pscustomobject]@{ p = $lp; out = $lo; err = $le }
    }
    foreach ($job in $jobs) {
      $job.p.WaitForExit() | Out-Null
      # Windows PowerShell 5.1 может отдавать ExitCode = $null у Start-Process -PassThru.
      $jobExit = 0
      try { if ($null -ne $job.p.ExitCode) { $jobExit = [int]$job.p.ExitCode } } catch {}
      if ($jobExit -ne 0) { $code = $jobExit }
      $lines = @()
      if (Test-Path $job.out) { $lines += Get-Content -LiteralPath $job.out }
      if (Test-Path $job.err) { $lines += Get-Content -LiteralPath $job.err }
      $outputs += ,@($lines)
    }
  }
  try { if (-not $p.HasExited) { $p.Kill() } } catch {}
  $p.WaitForExit(5000) | Out-Null

  $msgs = [int64]0
  $errors = [int64]0
  $qps = [double]0
  $p50 = [int64]-1
  $p99 = [int64]-1
  $mx = [int64]-1
  $ok = '1'
  foreach ($lines in $outputs) {
    $kv = @{}
    foreach ($line in @($lines)) {
      $s = ([string]$line).Trim()
      $i = $s.IndexOf('=')
      if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
    }
    if ($kv.ContainsKey('msgs')) { $msgs += [int64]$kv['msgs'] }
    if ($kv.ContainsKey('errors')) { $errors += [int64]$kv['errors'] } else { $errors += -1 }
    if ($kv.ContainsKey('qps')) { $qps += [double]$kv['qps'] }
    if ($kv.ContainsKey('p50_us')) { $v = [int64]$kv['p50_us']; if ($v -gt $p50) { $p50 = $v } }
    if ($kv.ContainsKey('p99_us')) { $v = [int64]$kv['p99_us']; if ($v -gt $p99) { $p99 = $v } }
    if ($kv.ContainsKey('max_us')) { $v = [int64]$kv['max_us']; if ($v -gt $mx) { $mx = $v } }
    if (-not $kv.ContainsKey('ok') -or $kv['ok'] -ne '1') { $ok = '0' }
  }
  return [pscustomobject]@{
    path     = $path
    conns    = $conns
    repeat   = $rep
    exitCode = $code
    msgs     = $msgs
    errors   = $errors
    qps      = $qps
    p50      = $p50
    p99      = $p99
    max      = $mx
    ok       = $ok
    loadgens = $lgCount
  }
}

$rows = New-Object System.Collections.Generic.List[object]
$env:BENCH_DOMAINS = "$Domains"

foreach ($path in $PathList) {
  foreach ($c in $Conns) {
    for ($rep = 1; $rep -le $Repeats; $rep++) {
      Write-Host ("  {0} conns={1} rep={2}: conv..." -f $path, $c, $rep) -ForegroundColor DarkGray
      $rc = Invoke-ServerRun $ConvExe $PortConv $path $c $rep
      $rc | Add-Member -NotePropertyName impl -NotePropertyValue 'convulsions'
      $rows.Add($rc)
      Write-Host ("  {0} conns={1} rep={2}: go..." -f $path, $c, $rep) -ForegroundColor DarkGray
      $rg = Invoke-ServerRun $GoSrvExe $PortGo $path $c $rep
      $rg | Add-Member -NotePropertyName impl -NotePropertyValue 'go'
      $rows.Add($rg)
    }
  }
}
Remove-Item Env:BENCH_DOMAINS -ErrorAction SilentlyContinue

$summary = New-Object System.Collections.Generic.List[object]
foreach ($path in $PathList) {
  foreach ($c in $Conns) {
    foreach ($impl in @('convulsions', 'go')) {
      $g = @($rows | Where-Object { $_.path -eq $path -and $_.conns -eq $c -and $_.impl -eq $impl })
      if ($g.Count -eq 0) { continue }
      $summary.Add([pscustomobject]@{
        path      = $path
        conns     = $c
        impl      = $impl
        repeats   = $g.Count
        qpsMedian = [math]::Round((Get-Median @($g | ForEach-Object { $_.qps })), 3)
        p50Median = [math]::Round((Get-Median @($g | ForEach-Object { [double]$_.p50 })), 0)
        p99Median = [math]::Round((Get-Median @($g | ForEach-Object { [double]$_.p99 })), 0)
        errors    = ($g | Measure-Object -Property errors -Sum).Sum
      })
    }
  }
}

$rowsOk = (@($rows | Where-Object { $_.exitCode -ne 0 -or $_.errors -ne 0 -or $_.ok -ne '1' }).Count -eq 0)
$checksOk = $rowsOk -and $poolCrossOk

# --- сырые прогоны -----------------------------------------------------------
$tsv = New-Object System.Collections.Generic.List[string]
$tsv.Add("impl`tpath`tconns`trepeat`tmsgs`terrors`tqps`tp50_us`tp99_us`tmax_us`tok")
foreach ($r in $rows) {
  $q = $r.qps.ToString('F3', $Inv)
  $tsv.Add("$($r.impl)`t$($r.path)`t$($r.conns)`t$($r.repeat)`t$($r.msgs)`t$($r.errors)`t$q`t$($r.p50)`t$($r.p99)`t$($r.max)`t$($r.ok)")
}
$tsv | Set-Content -LiteralPath (Join-Path $Here 'results.tsv') -Encoding UTF8

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$envInfo = [ordered]@{
  os          = (Get-CimInstance Win32_OperatingSystem).Caption
  cpu         = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  physicalCores = [int]$cpuInfo.NumberOfCores
  logicalCores = [Environment]::ProcessorCount
  workers     = $Workers
  convDomains = $Domains
  convVersion = (& $CvnExe version) -join ' '
  goVersion   = (& $GoExe version) -join ' '
  gccVersion  = ((& gcc --version) | Select-Object -First 1)
  date        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}
$paramsInfo = [ordered]@{
  endpoints   = $PathList
  conns       = $Conns
  msgsPerConn = $Msgs
  repeats     = $Repeats
  convWorkers = $Workers
  convDomains = $Domains
  loadgens    = $Loadgens
  pinCores    = [bool]$PinCores
  stackKb     = $StackKb
  loopWorkers = $LoopWorkers
  stealingLanes = [bool]$StealingLanes
  rawLoadgen  = [bool]$RawLoadgen
  loadgen     = if ($RawLoadgen) { 'bench/web_service/loadgen_raw/main.go (сырой TCP, предсобранный запрос, Content-Length; qps summed over loadgens)' } else { 'bench/web_service/loadgen/main.go (Go net/http, keep-alive, 1 conn = 1 keep-alive client; qps summed over loadgens)' }
}

[ordered]@{
  tool        = 'web_service'
  platform    = 'windows'
  environment = $envInfo
  parameters  = $paramsInfo
  poolCrossCheck = [ordered]@{
    checked        = (-not $SkipPoolCross)
    poolCross      = $poolCross
    poolDepthTotal = $poolDepthTotal
    ok             = $poolCrossOk
  }
  runs        = $rows
  summary     = $summary
  ok          = $checksOk
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Here 'results.json') -Encoding UTF8

# --- отчёт -------------------------------------------------------------------
$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Сравнение производительности: веб-сервис на Convulsions vs Go')
$md.Add('')
$md.Add("Сгенерировано: $($envInfo.date)")
$md.Add('')
$md.Add('## Условия замера')
$md.Add('')
$md.Add('Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),')
if ($RawLoadgen) {
  $md.Add('нагрузчик `loadgen_raw` (Go, сырой TCP: один предсобранный запрос, keep-alive, разбор Content-Length вручную),')
} else {
  $md.Add('одинаковый нагрузчик (`loadgen`, Go net/http, keep-alive, 1 соединение = 1 keep-alive клиент),')
}
$md.Add("по $Repeats повтора, медианы. Число одновременных соединений: $($Conns -join ', ').")
$md.Add("Запросов на соединение: $Msgs. Конкурентные сервисы не запускаются одновременно.")
$md.Add('')
$md.Add('| Параметр | Значение |')
$md.Add('|---|---|')
foreach ($key in $envInfo.Keys) { $md.Add("| $key | $($envInfo[$key]) |") }
$md.Add("| repeats | $Repeats |")
$md.Add("| loadgens | $Loadgens |")
$md.Add("| rawLoadgen | $([bool]$RawLoadgen) |")
$md.Add("| pinCores | $([bool]$PinCores) |")
$md.Add("| stackKb | $StackKb |")
$md.Add("| loopWorkers | $LoopWorkers |")
$md.Add("| stealingLanes | $([bool]$StealingLanes) |")
$md.Add("| poolCross | $poolCross |")
$md.Add("| poolDepthTotal | $poolDepthTotal |")
$md.Add('')
$md.Add('## Медианы')
$md.Add('')
$md.Add('| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |')
$md.Add('|---|---:|---|---:|---:|---:|---:|')
foreach ($s in $summary) {
  $md.Add("| $($s.path) | $($s.conns) | $($s.impl) | $(Format-Inv $s.qpsMedian 'N1') | $(Format-Inv $s.p50Median 'N0') | $(Format-Inv $s.p99Median 'N0') | $($s.errors) |")
}
$md.Add('')
$md.Add('## Отношение qps (Convulsions / Go)')
$md.Add('')
$md.Add('| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |')
$md.Add('|---|---:|---:|---:|---:|')
foreach ($path in $PathList) {
  foreach ($c in $Conns) {
    $cv = $summary | Where-Object { $_.path -eq $path -and $_.conns -eq $c -and $_.impl -eq 'convulsions' } | Select-Object -First 1
    $go = $summary | Where-Object { $_.path -eq $path -and $_.conns -eq $c -and $_.impl -eq 'go' } | Select-Object -First 1
    if ($null -eq $cv -or $null -eq $go) { continue }
    $ratio = if ($go.qpsMedian -gt 0) { $cv.qpsMedian / $go.qpsMedian } else { 0 }
    $md.Add("| $path | $c | $(Format-Inv $cv.qpsMedian 'N1') | $(Format-Inv $go.qpsMedian 'N1') | $(Format-Inv $ratio 'N2') |")
  }
}
$md.Add('')
$md.Add('## Проверки')
$md.Add('')
$md.Add("- [$(if ($poolCrossOk) { 'x' } else { ' ' })] pool_cross = domains, на соединение 0 (pool_cross=$poolCross, domains=$Domains, pool_depth_total=$poolDepthTotal)")
$md.Add("- [$(if ($rowsOk) { 'x' } else { ' ' })] все прогоны без ошибок и ok=1 ($($rows.Count) прогонов)")
$md.Add("- [$(if ($checksOk) { 'x' } else { ' ' })] все проверки пройдены")
$md.Add('')
$md.Add('Сырые прогоны: `results.tsv`, `results.json`.')
$md | Set-Content -LiteralPath (Join-Path $Here 'results.md') -Encoding UTF8

Write-Host ''
Write-Host "results: $(Join-Path $Here 'results.md')" -ForegroundColor Cyan
if (-not $checksOk) { exit 1 }
exit 0
