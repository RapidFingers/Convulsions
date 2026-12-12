#requires -version 5.1
<#
  hir-coverage.ps1 — карта покрытия HIR-опкодов минимальным набором примеров (этап 1).

  Для каждого примера из набора снимает `cvn build --backend=c --dump-hir --quiet`,
  считает частоты опкодов HirOp, пишет:
    - build\native-coverage\<name>.hir.txt — сырой дамп;
    - docs\native\coverage.md — таблица «опкод → сколько раз в каком примере»,
      итог, список опкодов, которых в наборе нет, и режимы потоков по примерам.

  Полный список опкодов берётся из src\cvnc\hir.nim (enum HirOp), поэтому «нет в наборе»
  считается от реального объявления, а не от догадки.
#>
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [string[]]$ExampleNames = @('hello', 'objects', 'error_levels', 'fibers', 'threads'),
  [string]$OutDir,
  [string]$DocPath,
  [int]$TimeoutSec = 300
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Utf8File {
  param([string]$Path, [string]$Text)
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function ConvertTo-ArgString {
  param([string[]]$Arguments)
  $parts = @()
  foreach ($a in $Arguments) {
    if ($null -eq $a) { continue }
    if ($a -match '[\s"]') { $parts += '"' + ($a -replace '"', '\"') + '"' } else { $parts += $a }
  }
  return ($parts -join ' ')
}

function Invoke-Exe {
  param([string]$FilePath, [string[]]$Arguments = @(), [int]$TimeoutSec = 300)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = (ConvertTo-ArgString $Arguments)
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  [void]$proc.Start()
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  $exited = $proc.WaitForExit($TimeoutSec * 1000)
  if (-not $exited) { try { $proc.Kill() } catch { } }
  $stdout = ''; $stderr = ''
  try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
  try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }
  $exitCode = -1
  if ($exited) { try { $exitCode = $proc.ExitCode } catch { $exitCode = -1 } }
  $proc.Dispose()
  return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = (-not $exited); Stdout = $stdout; Stderr = $stderr }
}

# --- пути -------------------------------------------------------------------

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath
if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'build\native-coverage' }
if (-not $DocPath) { $DocPath = Join-Path $RepoRoot 'docs\native\coverage.md' }
$work = Join-Path $OutDir 'work'
New-Item -ItemType Directory -Force -Path $OutDir, $work | Out-Null

$cvn = Join-Path $RepoRoot 'bin\cvn.exe'
if (-not (Test-Path -LiteralPath $cvn)) { throw "не найден компилятор: $cvn" }

# --- полный список опкодов из hir.nim --------------------------------------

$hirNim = Join-Path $RepoRoot 'src\cvnc\hir.nim'
$universe = @()
$universeSource = ''
if (Test-Path -LiteralPath $hirNim) {
  $text = [System.IO.File]::ReadAllText($hirNim)
  if ($text -match '(?s)HirOp\*\s*=\s*enum(.*?)(\r?\n\s*\r?\n|$)') {
    $block = $Matches[1]
    $universe = @([regex]::Matches($block, '\bhi[A-Za-z0-9_]+\b') | ForEach-Object { $_.Value } | Select-Object -Unique)
  }
  $universeSource = 'src/cvnc/hir.nim (enum HirOp)'
}
if ($universe.Count -eq 0) {
  throw "не удалось прочитать объявление enum HirOp из $hirNim"
}

# --- снятие дампов ----------------------------------------------------------

$perExample = [ordered]@{}
$modes = [ordered]@{}
$procCounts = [ordered]@{}
$failures = @()

foreach ($name in $ExampleNames) {
  $src = Join-Path $RepoRoot "examples\$name.conv"
  if (-not (Test-Path -LiteralPath $src)) { throw "не найден пример: $src" }
  $copy = Join-Path $work "$name.conv"
  Copy-Item -LiteralPath $src -Destination $copy -Force

  $r = Invoke-Exe -FilePath $cvn -TimeoutSec $TimeoutSec -Arguments @(
    'build', $copy, '--backend=c', '--dump-hir', '--quiet')
  $dumpFile = Join-Path $OutDir "$name.hir.txt"
  Write-Utf8File -Path $dumpFile -Text ($r.Stdout + $r.Stderr)
  if ($r.ExitCode -ne 0) {
    $failures += [pscustomobject]@{ example = $name; exit = $r.ExitCode; error = $r.Stderr.Trim() }
    Write-Warning ("{0}: cvn build --dump-hir вернул {1}" -f $name, $r.ExitCode)
    $perExample[$name] = @{}
    continue
  }

  $counts = @{}
  $procs = 0
  foreach ($line in ($r.Stdout -split "`r?`n")) {
    if ($line -match '^\s*proc\s+#') { $procs++; continue }
    if ($line -match '^\s+(hi[A-Za-z0-9_]+)\b') {
      $op = $Matches[1]
      if ($counts.ContainsKey($op)) { $counts[$op]++ } else { $counts[$op] = 1 }
    }
  }
  $perExample[$name] = $counts
  $procCounts[$name] = $procs

  # режим потоков — по прагмам в исходнике примера
  $srcText = [System.IO.File]::ReadAllText($src)
  $mode = 'fiber'
  if ($srcText -match '\{\.threads:\s*threads\.\}') { $mode = 'threads' }
  if ($srcText -match '\{\.profile:\s*([a-z_]+)\.\}') { $mode = "$mode / profile=" + $Matches[1] }
  $modes[$name] = $mode
  Write-Host ("{0,-14} опкодов: {1,3}  инструкций: {2,5}  процедур: {3}" -f `
      $name, $counts.Count, (($counts.Values | Measure-Object -Sum).Sum), $procs)
}

# --- сводка -----------------------------------------------------------------

$totals = @{}
foreach ($op in $universe) {
  $sum = 0
  foreach ($name in $ExampleNames) {
    if ($perExample[$name].ContainsKey($op)) { $sum += [int]$perExample[$name][$op] }
  }
  $totals[$op] = $sum
}

$present = @($universe | Where-Object { $totals[$_] -gt 0 } | Sort-Object -Property @{ Expression = { $totals[$_] }; Descending = $true }, @{ Expression = { $_ } })
$absent = @($universe | Where-Object { $totals[$_] -eq 0 })
$totalInstr = 0
foreach ($op in $universe) { $totalInstr += $totals[$op] }

$sb = New-Object System.Text.StringBuilder
$null = $sb.AppendLine('# Покрытие HIR минимальным набором примеров')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('Этап 1 плана «свой кодоген»: какие опкоды `HirOp` реально встречаются в наборе из пяти')
$null = $sb.AppendLine('примеров, используемом для замера цикла. Это определяет батчи этапа 5: объём кодогена')
$null = $sb.AppendLine('определяют тесты, а остальное закрывается ошибкой `E-NATIVE-OP`.')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('- Дата снятия: {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')))
$null = $sb.AppendLine(('- Компилятор: `{0}` ({1})' -f $cvn, ((Invoke-Exe -FilePath $cvn -Arguments @('version')).Stdout.Trim())))
$null = $sb.AppendLine(('- Команда: `bin\cvn.exe build <copy> --backend=c --dump-hir --quiet`'))
$null = $sb.AppendLine(('- Источник полного списка опкодов: `{0}` — объявлено {1} опкодов' -f $universeSource, $universe.Count))
$null = $sb.AppendLine(('- Сырые дампы: `build/native-coverage/<name>.hir.txt`'))
$null = $sb.AppendLine(('- Скрипт: `tools/native/hir-coverage.ps1`'))
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Итог')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('- В наборе встречается **{0}** из {1} опкодов ({2:N0}%); отсутствует **{3}**.' -f $present.Count, $universe.Count, (100.0 * $present.Count / $universe.Count), $absent.Count))
$null = $sb.AppendLine(('- Всего HIR-инструкций в наборе: **{0}**.' -f $totalInstr))
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Режимы и объём по примерам')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('| Пример | Режим | Процедур в дампе | Инструкций | Уникальных опкодов |')
$null = $sb.AppendLine('|---|---|---|---:|---:|')
foreach ($name in $ExampleNames) {
  $sum = 0
  foreach ($k in $perExample[$name].Keys) { $sum += [int]$perExample[$name][$k] }
  $uniq = $perExample[$name].Keys.Count
  $modeLabel = if ($modes.Contains($name)) { $modes[$name] } else { '—' }
  $procLabel = if ($procCounts.Contains($name)) { $procCounts[$name] } else { '—' }
  $null = $sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} |' -f $name, $modeLabel, $procLabel, $sum, $uniq))
}
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Опкод → сколько раз в каком примере')
$null = $sb.AppendLine('')
$header = '| Опкод | ' + ($ExampleNames -join ' | ') + ' | Всего |'
$null = $sb.AppendLine($header)
$null = $sb.AppendLine('|---' + ('|---:' * $ExampleNames.Count) + '|---:|')
foreach ($op in $present) {
  $cells = @()
  foreach ($name in $ExampleNames) {
    $v = if ($perExample[$name].ContainsKey($op)) { [int]$perExample[$name][$op] } else { 0 }
    $cells += $(if ($v -gt 0) { $v } else { '·' })
  }
  $null = $sb.AppendLine(('| `{0}` | {1} | {2} |' -f $op, ($cells -join ' | '), $totals[$op]))
}
$null = $sb.AppendLine('')
$null = $sb.AppendLine('`·` — опкода в этом примере нет.')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Топ-10 по частоте')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('| # | Опкод | Всего | Доля |')
$null = $sb.AppendLine('|---:|---|---:|---:|')
$rank = 0
foreach ($op in ($present | Select-Object -First 10)) {
  $rank++
  $share = if ($totalInstr -gt 0) { 100.0 * $totals[$op] / $totalInstr } else { 0 }
  $null = $sb.AppendLine(('| {0} | `{1}` | {2} | {3:N1}% |' -f $rank, $op, $totals[$op], $share))
}
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Опкодов в наборе нет')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('Всего {0}. Для них этап 5 обязан отдавать `E-NATIVE-OP`, а не тишину:' -f $absent.Count))
$null = $sb.AppendLine('')
foreach ($op in $absent) { $null = $sb.AppendLine(('- `{0}`' -f $op)) }
if ($failures.Count -gt 0) {
  $null = $sb.AppendLine('')
  $null = $sb.AppendLine('## Провалы снятия дампа')
  $null = $sb.AppendLine('')
  foreach ($f in $failures) {
    $null = $sb.AppendLine(('- `{0}`: код {1} — {2}' -f $f.example, $f.exit, $f.error))
  }
}

Write-Utf8File -Path $DocPath -Text $sb.ToString()

$summary = [pscustomobject]@{
  schema      = 1
  createdAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
  examples    = $ExampleNames
  universe    = $universe.Count
  universeSource = $universeSource
  present     = $present.Count
  absent      = $absent
  totalInstructions = $totalInstr
  opcodeCounts = $totals
  perExample  = $perExample
  modes       = $modes
  procCounts  = $procCounts
  failures    = $failures
  document    = $DocPath
}
Write-Utf8File -Path (Join-Path $OutDir 'coverage.json') -Text ($summary | ConvertTo-Json -Depth 6)

Write-Host ''
Write-Host ("охвачено {0} из {1} опкодов, нет в наборе: {2}" -f $present.Count, $universe.Count, $absent.Count)
Write-Host "отчёт: $DocPath"
