#requires -version 5.1
<#
  import-map.ps1 — таблица symbol -> DLL для будущего линкера (Ф1).

  Источник: импорт-библиотеки MinGW из tools/native/link-profile.json.
  Символы читаются `nm -g --defined-only`; DLL берётся из имени библиотеки
  (libmsvcrt.a -> msvcrt.dll), для libpthread.dll.a — libwinpthread-1.dll.

  Запуск:
    powershell -NoProfile -File tools\native\import-map.ps1
    powershell -NoProfile -File tools\native\import-map.ps1 -Check

  -Check сверяет карту с фактическими импортами baseline (Ф0):
  каждая функция из PE .idata обязана иметь запись в карте.
#>
[CmdletBinding()]
param(
  [string]$RepoRoot = '',
  [string]$OutFile,
  [string]$LibraryDir,
  [switch]$Check,
  [int]$TimeoutSec = 120
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Fail([string]$Message, [int]$Code = 1) {
  Write-Host "FAIL: $Message" -ForegroundColor Red
  exit $Code
}

function Write-Utf8File([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function ConvertTo-ArgString([string[]]$Arguments) {
  $parts = @()
  foreach ($a in $Arguments) {
    if ($null -eq $a) { continue }
    if ($a -match '[\s"]') { $parts += '"' + ($a -replace '"', '\"') + '"' }
    else { $parts += $a }
  }
  return ($parts -join ' ')
}

function Invoke-Exe {
  param([string]$FilePath, [string[]]$Arguments = @(), [int]$TimeoutSec = 120)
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
  try { [void]$proc.Start() } catch {
    return [pscustomobject]@{ ExitCode = -1; Stdout = ''; Stderr = $_.Exception.Message; Seconds = 0 }
  }
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  $exited = $proc.WaitForExit($TimeoutSec * 1000)
  if (-not $exited) { try { $proc.Kill() } catch { } }
  $proc.WaitForExit(5000) | Out-Null
  $sw.Stop()
  $stdout = ''
  $stderr = ''
  try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
  try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }
  $exitCode = if ($exited) { $proc.ExitCode } else { -1 }
  $proc.Dispose()
  [pscustomobject]@{ ExitCode = $exitCode; Stdout = $stdout; Stderr = $stderr; Seconds = $sw.Elapsed.TotalSeconds }
}

function Get-FirstLine([string]$Text) {
  if ($null -eq $Text) { return '' }
  $line = ($Text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1)
  if ($null -eq $line) { return '' }
  return $line.Trim()
}

if (-not $RepoRoot) {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
  $RepoRoot = (Resolve-Path (Join-Path $here '..\..')).Path
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath
if (-not $OutFile) { $OutFile = Join-Path $RepoRoot 'tools\native\import-map.json' }
$profilePath = Join-Path $RepoRoot 'tools\native\link-profile.json'
if (-not (Test-Path -LiteralPath $profilePath)) { Fail "нет профиля: $profilePath" 2 }
$profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json

try { $gcc = (Get-Command gcc -ErrorAction Stop).Source } catch { Fail 'gcc не найден в PATH' 2 }
$nm = (& $gcc -print-prog-name=nm)
if (-not (Test-Path -LiteralPath $nm)) { Fail "nm не найден: $nm" 2 }

if (-not $LibraryDir) {
  foreach ($dir in @($profile.libraryDirs)) {
    if ($dir -and (Test-Path -LiteralPath (Join-Path $dir 'libmsvcrt.a'))) {
      $LibraryDir = $dir
      break
    }
  }
}
if (-not $LibraryDir) { Fail 'каталог импорт-библиотек не найден; задайте -LibraryDir' 2 }
$LibraryDir = (Resolve-Path -LiteralPath $LibraryDir).ProviderPath

$libraries = @(
  [ordered]@{ archive = 'libmsvcrt.a'; dll = 'msvcrt.dll' },
  [ordered]@{ archive = 'libkernel32.a'; dll = 'kernel32.dll' },
  [ordered]@{ archive = 'libws2_32.a'; dll = 'ws2_32.dll' },
  [ordered]@{ archive = 'libpthread.dll.a'; dll = 'libwinpthread-1.dll' },
  [ordered]@{ archive = 'libadvapi32.a'; dll = 'advapi32.dll' },
  [ordered]@{ archive = 'libuser32.a'; dll = 'user32.dll' },
  [ordered]@{ archive = 'libshell32.a'; dll = 'shell32.dll' }
)

$symbols = @{}
$archiveInfo = New-Object System.Collections.Generic.List[object]
$collisions = New-Object System.Collections.Generic.List[object]
foreach ($lib in $libraries) {
  $path = Join-Path $LibraryDir $lib.archive
  if (-not (Test-Path -LiteralPath $path)) {
    Write-Host "WARN: нет библиотеки $path" -ForegroundColor Yellow
    continue
  }
  $r = Invoke-Exe $nm @('-g', '--defined-only', $path) $TimeoutSec
  if ($r.ExitCode -ne 0) { Fail "nm упал на $($lib.archive)`n$($r.Stderr)" 2 }
  $count = 0
  foreach ($line in ($r.Stdout -split "`r?`n")) {
    if ($line -match '^\s*[0-9a-fA-F]+\s+([A-Za-z])\s+(\S+)\s*$') {
      $type = $Matches[1]
      $name = $Matches[2]
      if ($type -eq 'U') { continue }
      if ($name.StartsWith('_head_') -or $name.StartsWith('__lib')) { continue }
      if ($symbols.ContainsKey($name)) {
        if ($symbols[$name].dll -ne $lib.dll) {
          # Один импортный символ может быть объявлен в нескольких библиотеках.
          # Для линкера важен порядок библиотек, поэтому первый вариант остаётся
          # основным, остальные сохраняются как допустимые альтернативы.
          $alt = [ordered]@{ dll = $lib.dll; library = $lib.archive }
          $exists = @($symbols[$name].alternatives | Where-Object { $_.dll -eq $lib.dll }).Count -gt 0
          if (-not $exists) {
            $symbols[$name].alternatives += $alt
            $collisions.Add([ordered]@{
              symbol = $name
              primary = $symbols[$name].dll
              alternative = $lib.dll
            })
          }
        }
        continue
      }
      $symbols[$name] = [ordered]@{
        dll = $lib.dll
        library = $lib.archive
        alternatives = @()
      }
      $count++
      # Для данных MinGW объявляет __imp_X, а PE импортирует X. Линкеру нужны
      # оба имени, иначе __initenv/_commode/_fmode останутся «неизвестными».
      if ($name.StartsWith('__imp_') -and $name.Length -gt 6) {
        $alias = $name.Substring(6)
        if (-not $symbols.ContainsKey($alias)) {
          $symbols[$alias] = [ordered]@{
            dll = $lib.dll
            library = $lib.archive
            alternatives = @()
          }
          $count++
        } elseif ($symbols[$alias].dll -ne $lib.dll) {
          $exists = @($symbols[$alias].alternatives | Where-Object { $_.dll -eq $lib.dll }).Count -gt 0
          if (-not $exists) {
            $symbols[$alias].alternatives += [ordered]@{ dll = $lib.dll; library = $lib.archive }
            $collisions.Add([ordered]@{
              symbol = $alias
              primary = $symbols[$alias].dll
              alternative = $lib.dll
            })
          }
        }
      }
    }
  }
  $archiveInfo.Add([ordered]@{ archive = $lib.archive; dll = $lib.dll; symbols = $count })
  Write-Host ("{0,-18} {1,-22} {2} символов" -f $lib.archive, $lib.dll, $count)
}

$ordered = [ordered]@{}
foreach ($key in ($symbols.Keys | Sort-Object)) { $ordered[$key] = $symbols[$key] }
$gccVersion = Get-FirstLine (Invoke-Exe $gcc @('--version') 60).Stdout
$nmVersion = Get-FirstLine (Invoke-Exe $nm @('--version') 60).Stdout
$doc = [ordered]@{
  schema = 1
  generator = 'tools/native/import-map.ps1'
  gccVersion = $gccVersion
  nmVersion = $nmVersion
  libraryDir = $LibraryDir
  libraries = $archiveInfo.ToArray()
  symbols = $ordered
}
$json = ConvertTo-Json $doc -Depth 8
Write-Utf8File $OutFile $json
Write-Host "PASS: $($ordered.Count) символов -> $OutFile"

if ($Check) {
  $baseline = Join-Path $RepoRoot 'build\native-linker\baseline'
  if (-not (Test-Path -LiteralPath $baseline)) { Fail "нет baseline: $baseline" 2 }
  $canons = @(Get-ChildItem -LiteralPath $baseline -Filter '*.canon.json' -File -Recurse | Sort-Object FullName)
  if ($canons.Count -eq 0) { Fail "в baseline нет *.canon.json" 2 }
  $missing = New-Object System.Collections.Generic.List[string]
  $checked = 0
  foreach ($file in $canons) {
    $canon = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($dllProp in $canon.pe.imports.PSObject.Properties) {
      $dll = [string]$dllProp.Name
      foreach ($fn in @($dllProp.Value)) {
        $checked++
        if (-not $ordered.Contains($fn)) {
          $missing.Add("E-LINK-IMPORT: $($file.BaseName): $fn ($dll)")
        } elseif ([string]$ordered[$fn].dll -ine $dll) {
          $missing.Add("E-LINK-IMPORT: $($file.BaseName): $fn -> $($ordered[$fn].dll), а PE импортирует $dll")
        }
      }
    }
  }
  if ($missing.Count -gt 0) {
    foreach ($m in $missing) { Write-Host "FAIL: $m" -ForegroundColor Red }
    Fail "карта не покрывает $($missing.Count) импорт(ов) из $checked"
  }
  Write-Host "PASS: покрыты все $checked импортов из baseline"
}
