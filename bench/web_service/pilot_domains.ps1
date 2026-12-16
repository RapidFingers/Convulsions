<#
.SYNOPSIS
    Доменный пилот bench/web_service: N доменов-лейнов (1..64) на 64/256 соединениях.

.EXAMPLE
    pwsh -File pilot_domains.ps1
#>
param(
  [int[]]$Domains = @(1, 2, 4, 8, 16, 32, 64),
  [int[]]$Conns = @(64, 256),
  [int]$Msgs = 200,
  [int]$Repeats = 3,
  [int]$Port = 18131
)

$ErrorActionPreference = 'Stop'
$Here = $PSScriptRoot
$bd = Join-Path $Here 'build'
$exe = Join-Path $bd 'web_service_conv.exe'
$load = Join-Path $bd 'loadgen.exe'

function Get-Median([double[]]$values) {
  if ($values.Count -eq 0) { return [double]::NaN }
  $sorted = @($values | Sort-Object)
  $mid = [int][math]::Floor($sorted.Count / 2)
  if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
  return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

$rows = New-Object System.Collections.Generic.List[object]
foreach ($n in $Domains) {
  foreach ($c in $Conns) {
    for ($r = 1; $r -le $Repeats; $r++) {
      $out = Join-Path $bd ("pilot_{0}_{1}_{2}.out" -f $n, $c, $r)
      $err = Join-Path $bd ("pilot_{0}_{1}_{2}.err" -f $n, $c, $r)
      Remove-Item $out, $err -ErrorAction SilentlyContinue
      $env:BENCH_PORT = "$Port"
      $env:BENCH_DOMAINS = "$n"
      $p = Start-Process -FilePath $exe -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
      Remove-Item Env:BENCH_PORT, Env:BENCH_DOMAINS -ErrorAction SilentlyContinue

      $ready = $false
      $dl = (Get-Date).AddSeconds(15)
      while ((Get-Date) -lt $dl) {
        Start-Sleep -Milliseconds 50
        if (Test-Path $out) {
          $t = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
          if ($t -match 'ready=1') { $ready = $true; break }
        }
        if ($p.HasExited) { break }
      }
      if (-not $ready) {
        try { if (-not $p.HasExited) { $p.Kill() } } catch {}
        throw ("не поднялся: n={0} c={1} r={2}; {3}" -f $n, $c, $r, (Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue))
      }

      $lines = & $load -url "http://127.0.0.1:$Port/ping" -c $c -n $Msgs 2>&1
      $code = $LASTEXITCODE
      try { if (-not $p.HasExited) { $p.Kill() } } catch {}
      $p.WaitForExit(3000) | Out-Null

      $kv = @{}
      foreach ($line in @($lines)) {
        $s = ([string]$line).Trim()
        $i = $s.IndexOf('=')
        if ($i -gt 0) { $kv[$s.Substring(0, $i)] = $s.Substring($i + 1) }
      }
      $row = [pscustomobject]@{
        domains = $n
        conns   = $c
        repeat  = $r
        qps     = if ($kv.ContainsKey('qps')) { [double]$kv['qps'] } else { 0 }
        p50     = if ($kv.ContainsKey('p50_us')) { [int64]$kv['p50_us'] } else { -1 }
        p99     = if ($kv.ContainsKey('p99_us')) { [int64]$kv['p99_us'] } else { -1 }
        errors  = if ($kv.ContainsKey('errors')) { [int64]$kv['errors'] } else { -1 }
        ok      = if ($kv.ContainsKey('ok')) { $kv['ok'] } else { '' }
        exitCode = $code
      }
      $rows.Add($row)
      Write-Host ("n={0,-2} c={1,-3} r={2} qps={3,10:N0} p50={4,6} p99={5,6} err={6} ok={7}" -f `
        $n, $c, $r, $row.qps, $row.p50, $row.p99, $row.errors, $row.ok)
    }
  }
}

Write-Host '--- медианы ---' -ForegroundColor Cyan
$med = New-Object System.Collections.Generic.List[object]
foreach ($n in $Domains) {
  foreach ($c in $Conns) {
    $g = @($rows | Where-Object { $_.domains -eq $n -and $_.conns -eq $c })
    if ($g.Count -eq 0) { continue }
    $qmed = [math]::Round((Get-Median @($g | ForEach-Object { $_.qps })), 1)
    $p99med = [int64](Get-Median @($g | ForEach-Object { [double]$_.p99 }))
    $errSum = ($g | Measure-Object -Property errors -Sum).Sum
    $m = [pscustomobject]@{ domains = $n; conns = $c; qpsMedian = $qmed; p99Median = $p99med; errors = $errSum }
    $med.Add($m)
    Write-Host ("MEDIAN n={0,-2} c={1,-3} qps={2,10:N0} p99={3,6} err={4}" -f $n, $c, $qmed, $p99med, $errSum)
  }
}

$rows | Export-Csv (Join-Path $Here 'pilot_results.csv') -NoTypeInformation -Encoding UTF8
$md = @('# Доменный пилот (Convulsions, /ping)', '', '| Доменов | Соединений | qps (медиана) | p99, µs | ошибок |', '|---:|---:|---:|---:|---:|')
foreach ($m in $med) { $md += "| $($m.domains) | $($m.conns) | $($m.qpsMedian) | $($m.p99Median) | $($m.errors) |" }
$md | Set-Content -LiteralPath (Join-Path $Here 'pilot_results.md') -Encoding UTF8
Remove-Item (Join-Path $bd 'pilot_*.out'), (Join-Path $bd 'pilot_*.err') -ErrorAction SilentlyContinue
