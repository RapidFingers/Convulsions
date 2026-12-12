#requires -version 5.1
<#
  ld-link-test.ps1 — граничный тест этапа 1: объекты cvn линкуются напрямую ld, без cc.

  Порядок:
    1. загружает профиль tools/native/link-profile.json (снят с gcc -###);
    2. собирает пример (по умолчанию examples\hello.conv) через
       `cvn build --backend=c --no-cache --keep-temp --verbose` и находит временный
       каталог с .o в выводе --verbose;
    3. линкует эти .o напрямую ld по профилю (CRT-объекты, -L, порядок библиотек,
       флаги) — cc в линковке не участвует;
    4. запускает результат и сравнивает stdout и код возврата с обычной cc-сборкой
       того же примера;
    5. печатает PASS/FAIL, при провале — вывод ld и расхождение по stdout/коду.

  Коды выхода: 0 — PASS, 1 — FAIL, 2 — ошибка окружения (нет профиля/компилятора).
#>
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [string]$ProfilePath,
  [string]$Example = 'hello',
  [string]$OutDir,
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
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  [void]$proc.Start()
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  $exited = $proc.WaitForExit($TimeoutSec * 1000)
  if (-not $exited) { try { $proc.Kill() } catch { }; try { [void]$proc.WaitForExit(5000) } catch { } }
  $sw.Stop()
  $stdout = ''; $stderr = ''
  try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
  try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }
  $exitCode = -1
  if ($exited) { try { $exitCode = $proc.ExitCode } catch { $exitCode = -1 } }
  $proc.Dispose()
  return [pscustomobject]@{
    ExitCode = $exitCode
    TimedOut = (-not $exited)
    Seconds  = [math]::Round($sw.Elapsed.TotalSeconds, 3)
    Stdout   = $stdout
    Stderr   = $stderr
  }
}

function Normalize-Stdout {
  param([string]$Text)
  if ($null -eq $Text) { return '' }
  return (($Text -replace "`r`n", "`n").TrimEnd())
}

# --- пути и профиль ---------------------------------------------------------

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath
if (-not $ProfilePath) { $ProfilePath = Join-Path $RepoRoot 'tools\native\link-profile.json' }
if (-not (Test-Path -LiteralPath $ProfilePath)) {
  Write-Host "FAIL: профиль линковки не найден: $ProfilePath" -ForegroundColor Red
  exit 2
}
$profile = Get-Content -LiteralPath $ProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'build\native-ld-test' }
$work = Join-Path $OutDir 'work'
New-Item -ItemType Directory -Force -Path $OutDir, $work | Out-Null

$cvn = Join-Path $RepoRoot 'bin\cvn.exe'
if (-not (Test-Path -LiteralPath $cvn)) { Write-Host "FAIL: нет компилятора $cvn" -ForegroundColor Red; exit 2 }
$src = Join-Path $RepoRoot "examples\$Example.conv"
if (-not (Test-Path -LiteralPath $src)) { Write-Host "FAIL: нет примера $src" -ForegroundColor Red; exit 2 }
$copy = Join-Path $work "$Example.conv"
Copy-Item -LiteralPath $src -Destination $copy -Force

$ldExe = $profile.ld.path
if (-not (Test-Path -LiteralPath $ldExe)) {
  Write-Host "FAIL: из профиля не существует ld: $ldExe" -ForegroundColor Red
  exit 2
}

# --- 1. сборка через cvn (cc) с сохранением временного каталога -------------

$ccExe = Join-Path $OutDir "$Example-cc.exe"
$build = Invoke-Exe -FilePath $cvn -TimeoutSec $TimeoutSec -Arguments @(
  'build', $copy, '-o', $ccExe, '--backend=c', '--no-cache', '--keep-temp', '--verbose')
if ($build.ExitCode -ne 0) {
  Write-Host "FAIL: cvn build вернул $($build.ExitCode)" -ForegroundColor Red
  Write-Host $build.Stderr
  exit 1
}

$tempDir = $null
foreach ($line in ($build.Stderr -split "`r?`n")) {
  if ($line -match 'временный каталог:\s*(.+)$') { $tempDir = $Matches[1].Trim() }
}
if (-not $tempDir -or -not (Test-Path -LiteralPath $tempDir)) {
  Write-Host 'FAIL: не удалось определить временный каталог из --verbose' -ForegroundColor Red
  exit 1
}

$objects = @(Get-ChildItem -LiteralPath $tempDir -Filter *.o | Sort-Object Name | ForEach-Object { $_.FullName })
if ($objects.Count -eq 0) {
  Write-Host "FAIL: во временном каталоге нет .o: $tempDir" -ForegroundColor Red
  exit 1
}

# --- 2. линковка напрямую ld по профилю ------------------------------------

$ldExeOut = Join-Path $OutDir "$Example-ld.exe"
$expanded = @()
foreach ($item in $profile.ldArgsTemplate) {
  switch ($item) {
    '{output}'   { $expanded += $ldExeOut; continue }
    '{crt2}'     { $expanded += $profile.crt.crt2; continue }
    '{crtbegin}' { $expanded += $profile.crt.crtbegin; continue }
    '{crtend}'   { $expanded += $profile.crt.crtend; continue }
    '{objects}'  { $expanded += $objects; continue }
    default      { $expanded += $item; continue }
  }
}

Write-Host "профиль: $ProfilePath"
Write-Host "ld: $ldExe"
Write-Host "временный каталог: $tempDir ($($objects.Count) .o)"
Write-Host ("команда ld: `"{0}`" {1}" -f $ldExe, (ConvertTo-ArgString $expanded))

$link = Invoke-Exe -FilePath $ldExe -Arguments $expanded -TimeoutSec $TimeoutSec
$linkOk = ($link.ExitCode -eq 0) -and (Test-Path -LiteralPath $ldExeOut)

# --- 3. прогон и сравнение с cc-сборкой ------------------------------------

$ccRun = Invoke-Exe -FilePath $ccExe -TimeoutSec $TimeoutSec
$ldRun = if ($linkOk) { Invoke-Exe -FilePath $ldExeOut -TimeoutSec $TimeoutSec } else { $null }

$ccOut = Normalize-Stdout $ccRun.Stdout
$ldOut = if ($ldRun) { Normalize-Stdout $ldRun.Stdout } else { '' }
$stdoutMatch = ($ccOut -eq $ldOut) -and ($ldOut.Length -gt 0)
$exitMatch = $ldRun -and ($ccRun.ExitCode -eq $ldRun.ExitCode)
$pass = $linkOk -and $stdoutMatch -and $exitMatch

$result = [pscustomobject]@{
  schema      = 1
  createdAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
  example     = "examples/$Example.conv"
  profile     = $ProfilePath
  ld          = $ldExe
  tempDir     = $tempDir
  objectCount = $objects.Count
  ldArgs      = $expanded
  link        = [pscustomobject]@{ exit = $link.ExitCode; seconds = $link.Seconds; stderr = $link.Stderr; stdout = $link.Stdout; exeCreated = (Test-Path -LiteralPath $ldExeOut) }
  ccBuild     = [pscustomobject]@{ exit = $build.ExitCode; seconds = $build.Seconds }
  ccRun       = [pscustomobject]@{ exit = $ccRun.ExitCode; seconds = $ccRun.Seconds; stdout = $ccRun.Stdout }
  ldRun       = if ($ldRun) { [pscustomobject]@{ exit = $ldRun.ExitCode; seconds = $ldRun.Seconds; stdout = $ldRun.Stdout } } else { $null }
  verdict     = [pscustomobject]@{ pass = $pass; linkOk = $linkOk; stdoutMatch = $stdoutMatch; exitMatch = [bool]$exitMatch }
}
Write-Utf8File -Path (Join-Path $OutDir 'ld-link-test-result.json') -Text ($result | ConvertTo-Json -Depth 8)

Write-Host ''
if ($pass) {
  Write-Host 'PASS: объекты cvn слинкованы ld по профилю, stdout и код возврата совпали с cc-сборкой' -ForegroundColor Green
  Write-Host ("  stdout: `"$ldOut`"  exit: {0}" -f $ldRun.ExitCode)
  Write-Host ("  cc: {0:N2} с, ld-линковка: {1:N2} с" -f $ccRun.Seconds, $link.Seconds)
  exit 0
}

Write-Host 'FAIL' -ForegroundColor Red
if (-not $linkOk) {
  Write-Host ("  ld вернул {0}, exe создан: {1}" -f $link.ExitCode, (Test-Path -LiteralPath $ldExeOut))
  Write-Host '  --- вывод ld (stderr) ---'
  Write-Host $link.Stderr
  if ($link.Stdout) { Write-Host '  --- вывод ld (stdout) ---'; Write-Host $link.Stdout }
} else {
  if (-not $stdoutMatch) {
    Write-Host '  расхождение stdout'
    Write-Host ("    cc: `"$ccOut`"")
    Write-Host ("    ld: `"$ldOut`"")
  }
  if (-not $exitMatch) {
    Write-Host ("  расхождение кода возврата: cc={0}, ld={1}" -f $ccRun.ExitCode, $(if ($ldRun) { $ldRun.ExitCode } else { 'нет запуска' }))
  }
  if ($ldRun -and $ldRun.Stderr) { Write-Host '  --- stderr ld-exe ---'; Write-Host $ldRun.Stderr }
}
exit 1
