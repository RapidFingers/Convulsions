#requires -version 5.1
<#
  native-diff.ps1 — дифф-матрица «C против native» по набору программ.

  Для каждой программы: сборка C-бэкендом и нативным, запуск обоих,
  сравнение кода возврата и stdout. Собранный native-образ дополнительно
  проверяется pe-validate.ps1.

  Классификация:
    MATCH        — вывод и код совпали, образ валиден;
    DIFF         — оба собрались, но поведение разошлось: это дефект;
    NATIVE-LIMIT — native отказался собирать с E-NATIVE-*/E-LINK-*:
                   громкое ограничение, не дефект;
    NATIVE-FAIL  — native упал с другим кодом: разбирать;
    C-FAIL       — не собрался C: проблема входа, не бэкенда.

  Запуск:
    powershell -NoProfile -File tools/native/native-diff.ps1
    powershell -NoProfile -File tools/native/native-diff.ps1 -Filter "examples/*.conv"
    powershell -NoProfile -File tools/native/native-diff.ps1 -Filter "tests/fixtures/*.conv" -Max 40
#>
[CmdletBinding()]
param(
  [string]$Root = '',
  [string]$Filter = 'examples/*.conv',
  [int]$Max = 0,
  [string]$Variant = 'fiber',
  [switch]$SkipValidator,
  [string[]]$Extra = @('tests/fixtures/float_scalar.conv',
                       'tests/fixtures/args_count.conv'),
  [int]$TimeoutSec = 60,
  [string]$ReportPath = '' 
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8

if (-not $Root) {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
  $Root = (Resolve-Path (Join-Path $here '..\..')).Path
}
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
$cvn = Join-Path $Root 'bin\cvn.exe'
if (-not (Test-Path $cvn)) { Write-Host 'FAIL: нет bin\cvn.exe'; exit 1 }
$batch = Join-Path $Root "build\native-rt\$Variant"
if (-not (Test-Path $batch)) { Write-Host "FAIL: нет пачки рантайма $batch"; exit 1 }
$env:CVN_NATIVE_RT = $batch

$outDir = Join-Path $Root 'build\native-diff'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$validator = Join-Path $Root 'tools\native\pe-validate.ps1'

$targets = @()
$pattern = Join-Path $Root $Filter
Get-ChildItem -Path $pattern -File | ForEach-Object { $targets += $_.FullName }
foreach ($e in $Extra) {
  $p = Join-Path $Root $e
  if (Test-Path -LiteralPath $p) { $targets += $p }
}
$targets = $targets | Select-Object -Unique
if ($Max -gt 0 -and $targets.Count -gt $Max) { $targets = $targets[0..($Max - 1)] }
if ($targets.Count -eq 0) { Write-Host 'FAIL: нечего проверять'; exit 1 }

function Invoke-Tool([string[]]$argv, [string]$exe) {
  # Внешняя программа пишет диагностику в stderr: при ErrorActionPreference=Stop
  # PowerShell превращает это в исключение, хотя код возврата — штатный сигнал.
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $out = & $exe @argv 2>&1 | Out-String } finally { $ErrorActionPreference = $old }
  [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out.Trim() }
}
function Normalize-Text([string]$text, [string]$exe) {
  # Адреса, время и путь к самому exe не относятся к поведению программы:
  # без нормализации любая программа с ptr= или меткой времени даёт «DIFF».
  $s = $text
  if ($exe) { $s = $s.Replace($exe, '<exe>') }
  $s = [regex]::Replace($s, 'ptr=[0-9A-Fa-f]+', 'ptr=<addr>')
  $s = [regex]::Replace($s, '\b[0-9A-Fa-f]{8,16}\b', '<addr>')
  $s = [regex]::Replace($s, '\d{4}-\d{2}-\d{2}T[\d:.\-]+Z?', '<time>')
  $s = [regex]::Replace($s, '\b\d{1,2}:\d{2}:\d{2}(\.\d+)?\b', '<time>')
  return $s
}
function Run-Program([string]$exe) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.WorkingDirectory = $outDir
  $p = [System.Diagnostics.Process]::Start($psi)
  if (-not $p.WaitForExit($TimeoutSec * 1000)) {
    try { $p.Kill() } catch { }
    return [pscustomobject]@{ Code = -1; Text = '<timeout>'; TimedOut = $true }
  }
  $stdout = $p.StandardOutput.ReadToEnd()
  $stderr = $p.StandardError.ReadToEnd()
  [pscustomobject]@{
    Code = $p.ExitCode
    Text = (($stdout + $stderr) -replace "`r`n", "`n").Trim()
    TimedOut = $false
  }
}

$rows = @()
$fatal = 0
foreach ($src in $targets) {
  $name = [IO.Path]::GetFileNameWithoutExtension($src)
  $kind = [IO.Path]::GetFileName((Split-Path -Parent $src))
  $cExe = Join-Path $outDir "$kind-$name-c.exe"
  $nExe = Join-Path $outDir "$kind-$name-n.exe"

  $cBuild = Invoke-Tool @('build', $src, '-o', $cExe, '--backend=c', '--quiet') $cvn
  if ($cBuild.Code -ne 0) {
    $rows += [pscustomobject]@{ Name = "$kind/$name"; Result = 'C-FAIL'; Detail = $cBuild.Text }
    continue
  }

  $nBuild = Invoke-Tool @('build', $src, '-o', $nExe, '--backend=native', '--quiet') $cvn
  if ($nBuild.Code -ne 0) {
    $text = $nBuild.Text
    $limit = $text -match 'E-NATIVE-[A-Z]+|E-LINK-[A-Z]+'
    $rows += [pscustomobject]@{
      Name = "$kind/$name"; Result = $(if ($limit) { 'NATIVE-LIMIT' } else { 'NATIVE-FAIL' });
      Detail = $text }
    if (-not $limit) { $fatal++ }
    continue
  }

  if (-not $SkipValidator -and (Test-Path $validator)) {
    $v = & powershell -NoProfile -File $validator $nExe 2>&1
    if ($LASTEXITCODE -ne 0) {
      $rows += [pscustomobject]@{ Name = "$kind/$name"; Result = 'IMAGE-INVALID'; Detail = ($v -join ' ') }
      $fatal++
      continue
    }
  }

  $c = Run-Program $cExe
  $n = Run-Program $nExe
  if ($c.TimedOut -or $n.TimedOut) {
    $rows += [pscustomobject]@{ Name = "$kind/$name"; Result = 'TIMEOUT'; Detail = 'процесс не завершился за $TimeoutSec с' }
    continue
  }
  $cNorm = Normalize-Text $c.Text $cExe
  $nNorm = Normalize-Text $n.Text $nExe
  if ($c.Code -eq $n.Code -and $cNorm -eq $nNorm) {
    $rows += [pscustomobject]@{ Name = "$kind/$name"; Result = 'MATCH'; Detail = "exit=$($c.Code)" }
  } else {
    $rows += [pscustomobject]@{
      Name = "$kind/$name"; Result = 'DIFF';
      Detail = ("C exit={0} [{1}] | native exit={2} [{3}]" -f $c.Code, $c.Text, $n.Code, $n.Text) }
    $fatal++
  }
}

if (-not $ReportPath) { $ReportPath = Join-Path $outDir 'report.txt' }
$rows | Format-List Name, Result, Detail | Out-String -Width 400 |
  ForEach-Object { $_ -replace "`r`n", "`n" } | Set-Content -LiteralPath $ReportPath -Encoding UTF8
$rows | Format-Table -AutoSize Name, Result | Out-String -Width 120 | Write-Host
$summary = $rows | Group-Object Result | Sort-Object Name |
  ForEach-Object { "{0}={1}" -f $_.Name, $_.Count }
Write-Host ("ИТОГО: " + ($summary -join ', ') + "; проверено " + $rows.Count)
if ($fatal -gt 0) {
  Write-Host "FAIL: $fatal расхождений или ошибок" -ForegroundColor Red
  exit 1
}
Write-Host 'OK: расхождений нет'
