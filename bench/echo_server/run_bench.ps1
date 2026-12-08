<#
.SYNOPSIS
    Windows-прогон bench/echo_server: регресс-контроль этапа 6.

.DESCRIPTION
    На Windows сокеты работают через IOCP, поэтому правки POSIX-loop (6.1) на
    этот путь не влияют. Роль прогона — убедиться, что поведение и цифры не
    деградировали: qps и p99 в пределах +-10 % от baseline.

.EXAMPLE
    pwsh -File run_bench.ps1
    pwsh -File run_bench.ps1 -Tag baseline
    pwsh -File run_bench.ps1 -Baseline results_windows_baseline.tsv
#>
param(
  [object]$Conns = @(1, 64, 512),
  [int]$Msgs = 50,
  [int]$Payload = 64,
  [int]$Repeats = 3,
  [int]$Workers = 1,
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

$Conns = ConvertTo-IntList $Conns @(1, 64, 512)

$Here = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $Here '..\..')).Path
$BuildDir = Join-Path $Here 'build'
$CvnExe = Join-Path $RepoRoot 'bin\cvn.exe'
$Src = Join-Path $Here 'echo_server.conv'
$Server = Join-Path $BuildDir 'echo_server.exe'
$Client = Join-Path $BuildDir 'echo_client.exe'
$Suffix = if ($Tag -ne '') { "_$Tag" } else { '' }
$TsvPath = Join-Path $Here ("results_windows$Suffix.tsv")
$JsonPath = Join-Path $Here ("results_windows$Suffix.json")
$MdPath = Join-Path $Here ("results_windows$Suffix.md")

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

if (-not $SkipBuild) {
  Write-Host '== сборка ==' -ForegroundColor Cyan
  $log = Join-Path $BuildDir 'build.log'
  & $CvnExe build $Src -o ($Server -replace '\.exe$', '') --release `
      --fiber-workers=$Workers --quiet *>&1 | Tee-Object -FilePath $log
  if ($LASTEXITCODE -ne 0) { throw "сборка сервера провалилась (см. $log)" }
  $clog = Join-Path $BuildDir 'build_client.log'
  & gcc -O2 -Wall -Wextra -Werror -o $Client (Join-Path $Here 'client.c') `
      -lws2_32 *>&1 | Tee-Object -FilePath $clog
  if ($LASTEXITCODE -ne 0) { throw "сборка клиента провалилась (см. $clog)" }
}

$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$envInfo = [ordered]@{
  os           = (Get-CimInstance Win32_OperatingSystem).Caption
  cpu          = ($cpuInfo.Name -replace '\s+', ' ').Trim()
  physicalCores = [int]$cpuInfo.NumberOfCores
  logicalCores = [Environment]::ProcessorCount
  workers      = $Workers
  convVersion  = (& $CvnExe version) -join ' '
  gccVersion   = ((& gcc --version) | Select-Object -First 1)
  date         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz', $Inv)
}

$rows = New-Object System.Collections.Generic.List[object]

function Invoke-Run([int]$conns, [int]$rep) {
  $out = Join-Path $BuildDir "server_${conns}_${rep}.out"
  $err = Join-Path $BuildDir "server_${conns}_${rep}.err"
  Remove-Item $out, $err -ErrorAction SilentlyContinue

  $env:BENCH_CONNS = "$conns"
  $env:BENCH_PAYLOAD = "$Payload"
  $env:BENCH_PORT = '0'
  $env:BENCH_WAIT_MS = '180000'
  $p = Start-Process -FilePath $Server -RedirectStandardOutput $out `
      -RedirectStandardError $err -PassThru -NoNewWindow
  Remove-Item Env:BENCH_CONNS, Env:BENCH_PAYLOAD, Env:BENCH_PORT, Env:BENCH_WAIT_MS -ErrorAction SilentlyContinue

  $port = 0
  $deadline = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 50
    if (Test-Path $out) {
      $text = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
      if ($text -match 'port=(\d+)') { $port = [int]$Matches[1]; break }
    }
  }
  if ($port -le 0) {
    try { $p.Kill() } catch { }
    throw "сервер не сообщил port (conns=$conns rep=$rep)"
  }

  $env:BENCH_CONNS = "$conns"
  $env:BENCH_MSGS = "$Msgs"
  $env:BENCH_PAYLOAD = "$Payload"
  $env:BENCH_PORT = "$port"
  $cliLines = & $Client 2>&1
  $cliCode = $LASTEXITCODE
  Remove-Item Env:BENCH_CONNS, Env:BENCH_MSGS, Env:BENCH_PAYLOAD, Env:BENCH_PORT -ErrorAction SilentlyContinue
  if (-not $p.WaitForExit(180000)) { try { $p.Kill() } catch { } }

  $kv = @{}
  foreach ($line in @($cliLines)) {
    $s = ([string]$line).Trim()
    $i = $s.IndexOf('=')
    if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
  }
  $srv = @{}
  if (Test-Path $out) {
    foreach ($line in (Get-Content -LiteralPath $out)) {
      $s = ([string]$line).Trim()
      $i = $s.IndexOf('=')
      if ($i -gt 0) { $srv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
    }
  }
  return [pscustomobject]@{
    conns     = $conns
    repeat    = $rep
    exitCode  = $cliCode
    msgs      = if ($kv.ContainsKey('msgs')) { [int64]$kv['msgs'] } else { [int64]0 }
    errors    = if ($kv.ContainsKey('errors')) { [int64]$kv['errors'] } else { [int64]-1 }
    qps       = if ($kv.ContainsKey('qps')) { [double]$kv['qps'] } else { [double]0 }
    p50       = if ($kv.ContainsKey('p50_us')) { [int64]$kv['p50_us'] } else { [int64]-1 }
    p99       = if ($kv.ContainsKey('p99_us')) { [int64]$kv['p99_us'] } else { [int64]-1 }
    max       = if ($kv.ContainsKey('max_us')) { [int64]$kv['max_us'] } else { [int64]-1 }
    ok        = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
    serverMsgs = if ($srv.ContainsKey('msgs')) { [int64]$srv['msgs'] } else { [int64]-1 }
    serverOk  = if ($srv.ContainsKey('ok')) { $srv['ok'] } else { '' }
  }
}

Write-Host "== прогоны: conns=$($Conns -join ',') msgs=$Msgs repeats=$Repeats ==" -ForegroundColor Cyan
foreach ($c in $Conns) {
  for ($rep = 1; $rep -le $Repeats; $rep++) {
    $r = Invoke-Run $c $rep
    $rows.Add($r)
    Write-Host ("  conns={0,-4} rep={1} qps={2,10} p50={3,7} us p99={4,7} us errors={5}" -f `
      $c, $rep, (Format-Inv $r.qps 'N1'), $r.p50, $r.p99, $r.errors)
  }
}

$checks = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$name, [bool]$ok, [string]$detail) {
  $checks.Add([pscustomobject]@{ name = $name; ok = $ok; detail = $detail })
  $mark = if ($ok) { 'ok' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("  [{0}] {1}: {2}" -f $mark, $name, $detail) -ForegroundColor $color
}

Add-Check 'все прогоны без ошибок и ok=1' `
  (@($rows | Where-Object { $_.exitCode -ne 0 -or $_.errors -ne 0 -or $_.ok -ne '1' }).Count -eq 0) `
  "$($rows.Count) прогонов"
Add-Check 'клиент и сервер согласны по числу сообщений' `
  (@($rows | Where-Object { $_.msgs -ne $_.conns * $Msgs -or $_.serverMsgs -ne $_.msgs }).Count -eq 0) `
  'msgs == conns*Msgs == server_msgs'
Add-Check 'qps и p99 измеримы' `
  (@($rows | Where-Object { $_.qps -le 0 -or $_.p99 -le 0 }).Count -eq 0) `
  'метрики есть во всех прогонах'

$summary = New-Object System.Collections.Generic.List[object]
foreach ($c in $Conns) {
  $group = @($rows | Where-Object { $_.conns -eq $c })
  if ($group.Count -eq 0) { continue }
  $summary.Add([pscustomobject]@{
    conns       = $c
    repeats     = $group.Count
    qpsMedian   = [math]::Round((Get-Median @($group | ForEach-Object { $_.qps })), 3)
    p50Median   = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.p50 })), 0)
    p99Median   = [math]::Round((Get-Median @($group | ForEach-Object { [double]$_.p99 })), 0)
  })
}

$cmpStatus = 'skipped'
$cmpDetail = 'baseline не задан (-Baseline)'
if ($Baseline -ne '' -and (Test-Path $Baseline)) {
  $base = Import-Csv -Delimiter "`t" $Baseline
  $ok = $true
  $parts = @()
  $gateConns = ($Conns | Measure-Object -Maximum).Maximum
  foreach ($s in $summary) {
    $btsv = @($base | Where-Object { [int]$_.conns -eq $s.conns })
    if ($btsv.Count -eq 0) { continue }
    $bq = Get-Median @($btsv | ForEach-Object { [double]$_.qps })
    $bp = Get-Median @($btsv | ForEach-Object { [double]$_.p99_us })
    $parts += "c=$($s.conns): qps $(Format-Inv $bq 'N0')->$(Format-Inv $s.qpsMedian 'N0'), p99 $(Format-Inv $bp 'N0')->$(Format-Inv $s.p99Median 'N0') us"
    if ($s.qpsMedian -lt 0.9 * $bq) { $ok = $false }
    # p99 сравниваем только на максимальном числе соединений: на 1 соединении
    # это единичная выборка из 50 сообщений, её разброс больше эффекта.
    if ($s.conns -eq $gateConns -and $s.p99Median -gt 1.1 * $bp) { $ok = $false }
  }
  $cmpStatus = if ($ok) { 'ok' } else { 'FAIL' }
  $cmpDetail = ($parts -join '; ')
  Add-Check 'нет регрессии против baseline (qps >= 0.9x везде, p99 <= 1.1x на максимуме)' $ok $cmpDetail
}

$checksOk = (@($checks | Where-Object { -not $_.ok }).Count -eq 0)

$tsv = New-Object System.Collections.Generic.List[string]
$tsv.Add("conns`trepeat`tmsgs`terrors`tqps`tp50_us`tp99_us`tmax_us`tserver_msgs`tok")
foreach ($r in $rows) {
  $q = $r.qps.ToString('F3', $Inv)
  $tsv.Add("$($r.conns)`t$($r.repeat)`t$($r.msgs)`t$($r.errors)`t$q`t$($r.p50)`t$($r.p99)`t$($r.max)`t$($r.serverMsgs)`t$($r.ok)")
}
$tsv | Set-Content -LiteralPath $TsvPath -Encoding UTF8

[ordered]@{
  tool        = 'echo_server'
  platform    = 'windows'
  environment = $envInfo
  parameters  = [ordered]@{ conns = $Conns; msgs = $Msgs; payload = $Payload; repeats = $Repeats }
  runs        = $rows
  summary     = $summary
  checks      = $checks
  baseline    = $cmpStatus
  ok          = $checksOk
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $JsonPath -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Результаты: echo_server на Windows (регресс-контроль)')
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
$md.Add('| соединений | повторов | qps | p50, µs | p99, µs |')
$md.Add('|---:|---:|---:|---:|---:|')
foreach ($s in $summary) {
  $md.Add("| $($s.conns) | $($s.repeats) | $(Format-Inv $s.qpsMedian 'N1') | $(Format-Inv $s.p50Median 'N0') | $(Format-Inv $s.p99Median 'N0') |")
}
$md.Add('')
$md.Add('Сокеты на Windows обслуживает IOCP, поэтому правки POSIX-loop здесь не')
$md.Add('ожидаются: цель прогона — отсутствие регрессии.')
$md.Add('')
$md.Add('## Проверки')
$md.Add('')
foreach ($c in $checks) { $md.Add("- [$(if ($c.ok) { 'x' } else { ' ' })] $($c.name) — $($c.detail)") }
$md.Add('')
$md.Add("Сравнение с baseline: $cmpStatus ($cmpDetail).")
$md.Add('')
$md.Add('Сырые прогоны: `results_windows' + $Suffix + '.tsv`.')
$md | Set-Content -LiteralPath $MdPath -Encoding UTF8

Write-Host ''
Write-Host "results: $MdPath" -ForegroundColor Cyan
Write-Host "results: $JsonPath" -ForegroundColor Cyan
if (-not $checksOk) { exit 1 }
exit 0
