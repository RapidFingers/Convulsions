#requires -version 5.1
<#
  cycle-bench.ps1 — харнесс отладочного цикла cvn (этап 1 плана «свой кодоген»).

  Что делает:
    - копирует минимальный набор примеров в рабочий каталог (сами examples\ не трогает);
    - между итерациями дописывает строку-комментарий в копию примера;
    - на каждой итерации собирает все пять примеров через
        bin\cvn.exe build <copy> -o build\native-bench\<name>.exe --backend=c --quiet
      и запускает каждый exe, проверяя код возврата 0 и непустой stdout;
    - меряет секунды на итерацию (сборка + прогон всех пяти) и секунды сборки
      каждого примера отдельно;
    - пишет build\native-bench\results.json (все итерации, итог, среднее, медиана,
      версия gcc, дата, состояние кэша).

  Кэш cc не отключается: мерим обычный режим. Перед измерениями делается прогретый
  прогон (по одному build+run на пример), а факт прогрева фиксируется в results.json
  отдельным замером кэша в --verbose.

  Скрипт работает из корня репозитория (RepoRoot по умолчанию — два уровня выше
  tools\native), кодировка вывода — UTF-8.
#>
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [int]$Iterations = 20,
  [string[]]$ExampleNames = @('hello', 'objects', 'error_levels', 'fibers', 'threads'),
  [string]$OutDir,
  [string]$CvnExe,
  [int]$TimeoutSec = 300
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)

function Write-Utf8File {
  param([string]$Path, [string]$Text)
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Read-TextFileUtf8 {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  $bytes = [System.IO.File]::ReadAllBytes($Path)
  if ($bytes.Length -eq 0) { return '' }
  try {
    return $script:Utf8Strict.GetString($bytes)
  } catch {
    return [System.Text.Encoding]::GetEncoding(1251).GetString($bytes)
  }
}

function ConvertTo-ArgString {
  param([string[]]$Arguments)
  $parts = @()
  foreach ($a in $Arguments) {
    if ($null -eq $a) { continue }
    if ($a -match '[\s"]') {
      $parts += '"' + ($a -replace '"', '\"') + '"'
    } else {
      $parts += $a
    }
  }
  return ($parts -join ' ')
}

function Invoke-Exe {
  # Start-Process -PassThru в PowerShell 5.1 отдаёт пустой ExitCode при
  # перенаправлении вывода, поэтому процесс запускается через .NET напрямую.
  param(
    [string]$FilePath,
    [string[]]$Arguments = @(),
    [int]$TimeoutSec = 300
  )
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
  if (-not $exited) {
    try { $proc.Kill() } catch { }
    try { [void]$proc.WaitForExit(5000) } catch { }
  }
  $sw.Stop()
  $stdout = ''
  $stderr = ''
  try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
  try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }
  $exitCode = -1
  if ($exited) {
    try { $exitCode = $proc.ExitCode } catch { $exitCode = -1 }
  }
  $proc.Dispose()
  return [pscustomobject]@{
    ExitCode = $exitCode
    TimedOut = (-not $exited)
    Seconds  = [math]::Round($sw.Elapsed.TotalSeconds, 3)
    Stdout   = $stdout
    Stderr   = $stderr
  }
}

function Get-Median {
  param([double[]]$Values)
  if (-not $Values -or $Values.Count -eq 0) { return 0 }
  $sorted = @($Values | Sort-Object)
  $n = $sorted.Count
  if ($n % 2 -eq 1) { return [math]::Round($sorted[([int](($n - 1) / 2))], 3) }
  return [math]::Round((($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2.0), 3)
}

# --- пути -------------------------------------------------------------------

if (-not $RepoRoot) {
  $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath
if (-not $CvnExe) { $CvnExe = Join-Path $RepoRoot 'bin\cvn.exe' }
$CvnExe = (Resolve-Path -LiteralPath $CvnExe).ProviderPath
if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'build\native-bench' }
$work = Join-Path $OutDir 'work'

if (-not (Test-Path -LiteralPath $CvnExe)) { throw "не найден компилятор: $CvnExe" }
$examplesDir = Join-Path $RepoRoot 'examples'
foreach ($name in $ExampleNames) {
  $src = Join-Path $examplesDir "$name.conv"
  if (-not (Test-Path -LiteralPath $src)) { throw "не найден пример: $src" }
}

New-Item -ItemType Directory -Force -Path $OutDir, $work | Out-Null

# --- окружение --------------------------------------------------------------

$cvnVersion = (Invoke-Exe -FilePath $CvnExe -Arguments @('version')).Stdout.Trim()
$gccPath = $null
try { $gccPath = (Get-Command gcc -ErrorAction Stop).Source } catch { $gccPath = 'gcc (не найден в PATH)' }
$gccVersion = ''
if ($gccPath -and $gccPath -ne 'gcc (не найден в PATH)') {
  $gcc = Invoke-Exe -FilePath 'gcc' -Arguments @('--version')
  $gccVersion = ($gcc.Stdout -split "`r?`n")[0].Trim()
}

$startedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')

# копии примеров в рабочем каталоге
foreach ($name in $ExampleNames) {
  Copy-Item -LiteralPath (Join-Path $examplesDir "$name.conv") -Destination (Join-Path $work "$name.conv") -Force
}

function Build-Example {
  param([string]$Name)
  $copy = Join-Path $work "$Name.conv"
  $exe = Join-Path $OutDir "$Name.exe"
  $build = Invoke-Exe -FilePath $CvnExe -TimeoutSec $TimeoutSec `
    -Arguments @('build', $copy, '-o', $exe, '--backend=c', '--quiet')
  if ($build.ExitCode -ne 0) {
    return [pscustomobject]@{
      Name = $Name; BuildSeconds = $build.Seconds; BuildExit = $build.ExitCode
      RunSeconds = 0; RunExit = $null; StdoutBytes = 0; Ok = $false
      Error = ('build exit {0}: {1}' -f $build.ExitCode, $build.Stderr.Trim())
    }
  }
  if (-not (Test-Path -LiteralPath $exe)) {
    return [pscustomobject]@{
      Name = $Name; BuildSeconds = $build.Seconds; BuildExit = 0
      RunSeconds = 0; RunExit = $null; StdoutBytes = 0; Ok = $false
      Error = 'сборка вернула 0, но exe не создан'
    }
  }
  $run = Invoke-Exe -FilePath $exe -TimeoutSec $TimeoutSec
  $stdout = $run.Stdout.Trim()
  $ok = ($run.ExitCode -eq 0) -and ($stdout.Length -gt 0)
  $err = ''
  if ($run.TimedOut) { $err = 'прогон не уложился в таймаут' }
  elseif ($run.ExitCode -ne 0) { $err = ('код возврата {0}: {1}' -f $run.ExitCode, $run.Stderr.Trim()) }
  elseif ($stdout.Length -eq 0) { $err = 'пустой stdout' }
  return [pscustomobject]@{
    Name = $Name; BuildSeconds = $build.Seconds; BuildExit = $build.ExitCode
    RunSeconds = $run.Seconds; RunExit = $run.ExitCode; StdoutBytes = $stdout.Length
    Ok = $ok; Error = $err
  }
}

# --- прогрев кэша -----------------------------------------------------------

Write-Host ("прогрев кэша: по одному build+run на пример ({0}) ..." -f ($ExampleNames -join ', '))
$warmUp = @()
foreach ($name in $ExampleNames) {
  $r = Build-Example -Name $name
  $warmUp += [pscustomobject]@{ name = $r.Name; buildSeconds = $r.BuildSeconds; buildExit = $r.BuildExit; runExit = $r.RunExit; ok = $r.Ok; error = $r.Error }
  if (-not $r.Ok) { Write-Warning ("прогрев: {0} — {1}" -f $name, $r.Error) }
}

# замер состояния кэша: --verbose печатает "кэш: N hit / M miss"
$probe = $null
$probeBuild = Invoke-Exe -FilePath $CvnExe -TimeoutSec $TimeoutSec -Arguments @(
  'build', (Join-Path $work 'hello.conv'), '-o', (Join-Path $OutDir 'hello.exe'), '--backend=c', '--verbose')
$probeLine = ''
foreach ($line in ($probeBuild.Stderr -split "`r?`n")) {
  if ($line -match 'кэш:\s*(\d+)\s*hit\s*/\s*(\d+)\s*miss') {
    $probe = [pscustomobject]@{
      hits   = [int]$Matches[1]
      misses = [int]$Matches[2]
      source = '--verbose build of hello.conv сразу после прогрева'
      line   = $line.Trim()
    }
    $probeLine = $line.Trim()
    break
  }
}
if (-not $probe) {
  Write-Warning 'не удалось разобрать статистику кэша из --verbose'
} else {
  Write-Host ("кэш прогретый: {0}" -f $probeLine)
}

# --- измеряемый цикл --------------------------------------------------------

$iterationRows = @()
$failures = @()
for ($i = 1; $i -le $Iterations; $i++) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $perExample = @()
  foreach ($name in $ExampleNames) {
    $copy = Join-Path $work "$name.conv"
    $edit = '# bench-edit iter={0} at={1}' -f $i, (Get-Date).ToString('HH:mm:ss.fff')
    [System.IO.File]::AppendAllText($copy, "`r`n$edit`r`n", $script:Utf8NoBom)
    $r = Build-Example -Name $name
    $perExample += [pscustomobject]@{
      name         = $r.Name
      buildSeconds = $r.BuildSeconds
      buildExit    = $r.BuildExit
      runSeconds   = $r.RunSeconds
      runExit      = $r.RunExit
      stdoutBytes  = $r.StdoutBytes
      ok           = $r.Ok
      error        = $r.Error
    }
    if (-not $r.Ok) {
      $failures += [pscustomobject]@{ iteration = $i; example = $name; error = $r.Error }
    }
  }
  $sw.Stop()
  $total = [math]::Round($sw.Elapsed.TotalSeconds, 3)
  $iterationRows += [pscustomobject]@{
    iteration = $i
    seconds   = $total
    examples  = $perExample
  }
  $status = if (@($perExample | Where-Object { -not $_.ok }).Count -eq 0) { 'ok' } else { 'ОШИБКА' }
  Write-Host ("итерация {0,2}/{1}: {2,7:N2} с  {3}" -f $i, $Iterations, $total, $status)
}

# --- статистика -------------------------------------------------------------

$iterSeconds = @($iterationRows | ForEach-Object { $_.seconds })
$totalSeconds = [math]::Round((($iterSeconds | Measure-Object -Sum).Sum), 3)
$meanSeconds = if ($iterSeconds.Count -gt 0) { [math]::Round($totalSeconds / $iterSeconds.Count, 3) } else { 0 }
$medianSeconds = Get-Median -Values $iterSeconds

$perExampleStats = @{}
foreach ($name in $ExampleNames) {
  $builds = @()
  foreach ($it in $iterationRows) {
    $e = $it.examples | Where-Object { $_.name -eq $name } | Select-Object -First 1
    if ($e) { $builds += [double]$e.buildSeconds }
  }
  $perExampleStats[$name] = [pscustomobject]@{
    builds           = $builds.Count
    buildTotalSeconds = if ($builds.Count -gt 0) { [math]::Round((($builds | Measure-Object -Sum).Sum), 3) } else { 0 }
    buildMeanSeconds = if ($builds.Count -gt 0) { [math]::Round((($builds | Measure-Object -Average).Average), 3) } else { 0 }
    buildMedianSeconds = Get-Median -Values $builds
    buildMinSeconds  = if ($builds.Count -gt 0) { [math]::Round((($builds | Measure-Object -Minimum).Minimum), 3) } else { 0 }
    buildMaxSeconds  = if ($builds.Count -gt 0) { [math]::Round((($builds | Measure-Object -Maximum).Maximum), 3) } else { 0 }
    buildSeconds     = $builds
  }
}

$result = [pscustomobject]@{
  schema     = 1
  harness    = 'tools/native/cycle-bench.ps1'
  createdAt  = $startedAt
  finishedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
  host       = [pscustomobject]@{
    computer = $env:COMPUTERNAME
    os       = [System.Environment]::OSVersion.VersionString
    psVersion = $PSVersionTable.PSVersion.ToString()
    cpu      = if ($env:PROCESSOR_IDENTIFIER) { $env:PROCESSOR_IDENTIFIER } else { '' }
  }
  compiler   = [pscustomobject]@{ path = $CvnExe; version = $cvnVersion }
  cc         = [pscustomobject]@{ path = $gccPath; version = $gccVersion }
  cache      = [pscustomobject]@{
    enabled        = $true
    disabled       = $false
    warmUpPerformed = $true
    warmUp         = $warmUp
    probe          = $probe
  }
  protocol   = [pscustomobject]@{
    iterations    = $Iterations
    examples      = $ExampleNames
    edit          = 'дописывание строки "# bench-edit iter=N at=HH:mm:ss.fff" в копию примера в рабочем каталоге'
    workDir       = $work
    buildCommand  = 'bin\cvn.exe build <copy> -o build\native-bench\<name>.exe --backend=c --quiet'
    runCheck      = 'код возврата 0 и непустой stdout'
    measurements  = 'секунды на итерацию = сборка + прогон пяти примеров; отдельно секунды сборки каждого примера'
  }
  totals     = [pscustomobject]@{
    totalSeconds        = $totalSeconds
    meanSecondsPerCycle = $meanSeconds
    medianSecondsPerCycle = $medianSeconds
    minSeconds          = if ($iterSeconds.Count -gt 0) { [math]::Round((($iterSeconds | Measure-Object -Minimum).Minimum), 3) } else { 0 }
    maxSeconds          = if ($iterSeconds.Count -gt 0) { [math]::Round((($iterSeconds | Measure-Object -Maximum).Maximum), 3) } else { 0 }
    failureCount        = $failures.Count
  }
  perExample = $perExampleStats
  failures   = $failures
  iterations = $iterationRows
}

$jsonPath = Join-Path $OutDir 'results.json'
Write-Utf8File -Path $jsonPath -Text ($result | ConvertTo-Json -Depth 8)

Write-Host ''
Write-Host ("итог: {0} итераций, {1:N2} с всего, {2:N2} с среднее, {3:N2} с медиана" -f `
    $Iterations, $totalSeconds, $meanSeconds, $medianSeconds)
Write-Host ("одна сборка hello.conv в цикле: среднее {0:N2} с, медиана {1:N2} с" -f `
    $perExampleStats['hello'].buildMeanSeconds, $perExampleStats['hello'].buildMedianSeconds)
if ($failures.Count -gt 0) {
  Write-Warning ("провалов: {0}" -f $failures.Count)
  foreach ($f in $failures) { Write-Warning ("  итерация {0}, {1}: {2}" -f $f.iteration, $f.example, $f.error) }
}
Write-Host "результат: $jsonPath"
