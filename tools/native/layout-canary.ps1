<#
.SYNOPSIS
  Канарейка раскладки ABI: собирает tools\native\layout-canary.c, запускает её
  и сверяет sizeof/offsetof с таблицей в docs\native\abi.md.

.DESCRIPTION
  Источник истины — фактический вывод канарейки против блока CVN_LAYOUT в
  docs\native\abi.md. Расхождение, лишняя или отсутствующая строка валят скрипт
  (throw, код возврата 1): это единственная проверка, которая ловит ошибку
  «не тот offset» до того, как она станет порчей памяти в проде.

  Обновить таблицу из фактического вывода:
    build\native-rt\layout-canary.exe --emit-abi-block

.EXAMPLE
  powershell -NoProfile -File tools\native\layout-canary.ps1
#>
[CmdletBinding()]
param(
  [int]$Jobs = 1
)

$ErrorActionPreference = 'Stop'

if (-not $PSScriptRoot) {
  throw 'запускайте скрипт файлом: powershell -NoProfile -File tools\native\layout-canary.ps1'
}

$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$RuntimeDir = Join-Path $Root 'runtime'
$SourcePath = Join-Path $PSScriptRoot 'layout-canary.c'
$AbiPath = Join-Path $Root 'docs\native\abi.md'
$BuildDir = Join-Path $Root 'build\native-rt'
$ExePath = Join-Path $BuildDir 'layout-canary.exe'

if (-not (Test-Path -LiteralPath $SourcePath)) {
  throw ("нет исходника канарейки: {0}" -f $SourcePath)
}

$Gcc = Get-Command -Name 'gcc' -CommandType Application -ErrorAction SilentlyContinue
if (-not $Gcc) {
  # gcc вне PATH: пробуем каталог, который уже знает сборочный скрипт пачки.
  throw 'gcc не найден в PATH: канарейку нужно компилировать MinGW-w64 gcc'
}
$GccPath = @($Gcc)[0].Source

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$flags = @(
  '-std=c11', '-Wall', '-Wextra', '-Werror',
  '-Wno-discarded-qualifiers',
  '-I', $RuntimeDir,
  '-O0', '-g3', '-fno-omit-frame-pointer'
)

Write-Output ("gcc: {0}" -f $GccPath)
Write-Output ("канарейка: {0}" -f $SourcePath)

$argLine = (($flags + @($SourcePath, '-o', $ExePath)) | ForEach-Object {
    if ($_ -match '\s') { '"' + $_ + '"' } else { $_ }
  }) -join ' '

$compile = Start-Process -FilePath $GccPath -ArgumentList $argLine -NoNewWindow -Wait -PassThru `
  -RedirectStandardError (Join-Path $BuildDir 'layout-canary.compile.txt')
$compileLog = Join-Path $BuildDir 'layout-canary.compile.txt'
if ($compile.ExitCode -ne 0) {
  if (Test-Path -LiteralPath $compileLog) {
    Get-Content -LiteralPath $compileLog | Where-Object { $_ -ne '' } | Select-Object -Last 20 | ForEach-Object { Write-Output ("    " + $_) }
  }
  throw ("канарейка не собралась (gcc exit {0})" -f $compile.ExitCode)
}
if (-not (Test-Path -LiteralPath $ExePath)) {
  throw ("gcc не создал {0}" -f $ExePath)
}

$actualLines = @(& $ExePath 2>&1 | ForEach-Object { [string]$_ })
$canaryExit = $LASTEXITCODE
if ($canaryExit -ne 0) {
  $actualLines | ForEach-Object { Write-Output ("    " + $_) }
  throw ("канарейка вернула {0}: нарушен инвариант заголовка" -f $canaryExit)
}

# --- фактические значения ---------------------------------------------

function ConvertFrom-LayoutLines {
  param([string[]]$Lines, [string]$Prefix = '')
  $map = [ordered]@{}
  foreach ($line in $Lines) {
    if (-not $line) { continue }
    $text = $line.Trim()
    if ($Prefix) {
      if (-not $text.StartsWith($Prefix)) { continue }
      $text = $text.Substring($Prefix.Length).Trim()
    }
    $m = [regex]::Match($text, '^(sizeof|offsetof)\s+(?<key>[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?)\s+(?<size>\d+)$')
    if (-not $m.Success) { continue }
    $map[$m.Groups['key'].Value] = [int]$m.Groups['size'].Value
  }
  return $map
}

$actual = ConvertFrom-LayoutLines -Lines $actualLines
$actualNotes = @($actualLines | Where-Object { $_ -match '^note ' })

if ($actual.Count -eq 0) {
  throw 'канарейка не напечатала ни одной строки sizeof/offsetof'
}

# --- таблица в документации -------------------------------------------

if (-not (Test-Path -LiteralPath $AbiPath)) {
  throw ("нет таблицы раскладки: {0}. Сгенерируйте блок командой: {1} --emit-abi-block" -f $AbiPath, $ExePath)
}

$docLines = @(Get-Content -LiteralPath $AbiPath -Encoding UTF8)
$begin = '<!-- CVN_LAYOUT:BEGIN -->'
$end = '<!-- CVN_LAYOUT:END -->'
$blockLines = New-Object System.Collections.Generic.List[string]
$inside = $false
$foundBlock = $false
foreach ($line in $docLines) {
  if ($line -match [regex]::Escape($begin)) { $inside = $true; $foundBlock = $true; continue }
  if ($line -match [regex]::Escape($end)) { $inside = $false; continue }
  if ($inside) { $blockLines.Add($line) }
}
if (-not $foundBlock) {
  throw ("в {0} нет блока {1} … {2}" -f $AbiPath, $begin, $end)
}

$expected = ConvertFrom-LayoutLines -Lines $blockLines.ToArray() -Prefix 'CVN_LAYOUT'
if ($expected.Count -eq 0) {
  throw ("блок CVN_LAYOUT в {0} пуст: заполните его выводом {1} --emit-abi-block" -f $AbiPath, $ExePath)
}

# --- сверка -----------------------------------------------------------

$problems = New-Object System.Collections.Generic.List[string]

foreach ($key in $expected.Keys) {
  if (-not $actual.Contains($key)) {
    $problems.Add(("нет в выводе канарейки: {0} (в таблице {1})" -f $key, $expected[$key]))
  } elseif ($actual[$key] -ne $expected[$key]) {
    $problems.Add(("расхождение {0}: таблица {1}, фактически {2}" -f $key, $expected[$key], $actual[$key]))
  }
}
foreach ($key in $actual.Keys) {
  if (-not $expected.Contains($key)) {
    $problems.Add(("нет в таблице abi.md: {0} = {1}" -f $key, $actual[$key]))
  }
}

Write-Output ''
Write-Output ("сверено записей: {0} (в таблице {1}, в выводе {2})" -f $expected.Count, $expected.Count, $actual.Count)
Write-Output ("канарейка: sizeof {0}, offsetof {1}" -f `
    @($actual.Keys | Where-Object { $_ -notlike '*.*' }).Count, `
    @($actual.Keys | Where-Object { $_ -like '*.*' }).Count)
foreach ($note in $actualNotes) { Write-Output ("  " + $note) }

if ($problems.Count -gt 0) {
  Write-Output ''
  Write-Output ("FAIL раскладка: {0} расхождени(й)" -f $problems.Count)
  foreach ($p in $problems) { Write-Output ("  " + $p) }
  throw ("канарейка раскладки не совпала с {0}: {1} замечание(й)" -f $AbiPath, $problems.Count)
}

Write-Output ''
Write-Output ("PASS канарейка раскладки: {0} записей совпали с {1}" -f $expected.Count, $AbiPath)
