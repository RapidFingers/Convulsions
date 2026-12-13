#requires -version 5.1
<#
  test-native.ps1 — прогон набора tester нативным бэкендом и своим линкером.

  Запускает tests/tester.nim с CVN_TEST_BACKEND=native и CVN_TEST_LINKER=builtin,
  складывает лог в build/native-tester.log и строит
  docs/native/test-exceptions.md: по каждому падению — код причины.

  Скрипт не делает вид, что набор зелёный: падения вне E-NATIVE-* и E-LINK-*
  считаются дефектом и валят прогон. Ожидаемые ограничения бэкенда
  перечисляются поимённо, чтобы их нельзя было потерять.

  Запуск:
    powershell -NoProfile -File tools/native/test-native.ps1
    powershell -NoProfile -File tools/native/test-native.ps1 -SkipRun   # разобрать готовый лог
#>
[CmdletBinding()]
param(
  [string]$Root = '',
  [string]$Variant = 'fiber',
  [string]$LogPath = '',
  [string]$OutDoc = '',
  [switch]$SkipRun
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8

if (-not $Root) {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
  $Root = (Resolve-Path (Join-Path $here '..\..')).Path
}
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
if (-not $LogPath) { $LogPath = Join-Path $Root 'build\native-tester.log' }
if (-not $OutDoc) { $OutDoc = Join-Path $Root 'docs\native\test-exceptions.md' }

$batch = Join-Path $Root "build\native-rt\$Variant"
if (-not (Test-Path -LiteralPath $batch)) {
  throw ("нет пачки рантайма: {0} (соберите: pwsh tools/native/runtime-batch.ps1)" -f $batch)
}

if (-not $SkipRun) {
  $env:CVN_NATIVE_RT = $batch
  $env:CVN_TEST_BACKEND = 'native'
  $env:CVN_TEST_LINKER = 'builtin'
  Push-Location -LiteralPath $Root
  try {
    & nim 'c' '-r' '--path:src' '--hints:off' 'tests/tester.nim' *> $LogPath
    $testExit = $LASTEXITCODE
  } finally {
    Pop-Location
  }
} else {
  if (-not (Test-Path -LiteralPath $LogPath)) {
    throw ("нет лога: {0} (запустите без -SkipRun)" -f $LogPath)
  }
  $testExit = $null
}

$lines = Get-Content -LiteralPath $LogPath -Encoding UTF8

# Разбор: строка FAIL задаёт тест, код причины ищется в ней же или в следующих
# строках (диагностика компилятора многострочная).
$entries = New-Object System.Collections.Generic.List[object]
$current = $null
$summary = ''
foreach ($line in $lines) {
  if ($line -match '^(\d+) проверок провалено \(всего (\d+)\)') {
    $summary = $line.Trim()
  }
  if ($line -match '^FAIL: (.+)$') {
    $testName = $Matches[1].Trim()
    $code = ''
    $detail = ''
    if ($testName -match 'error\[(E-[A-Z0-9-]+)\]:\s*([^)]+)') {
      $code = $Matches[1]
      $detail = $Matches[2].Trim()
    }
    $current = [pscustomobject]@{ Test = $testName; Code = $code; Detail = $detail }
    $entries.Add($current)
    continue
  }
  if ($current -and -not $current.Code -and
      $line -match 'error\[(E-[A-Z0-9-]+)\]:\s*(.+)$') {
    $current.Code = $Matches[1]
    $current.Detail = $Matches[2].Trim()
  }
}

$codes = @($entries | ForEach-Object { if ($_.Code) { $_.Code } else { 'без кода' } } |
    Group-Object | Sort-Object Count -Descending)

$date = (Get-Date).ToString('yyyy-MM-dd')
$checked = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
$sb = New-Object System.Text.StringBuilder
$null = $sb.AppendLine('# Тесты компилятора в native: состояние и исключения')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('Снимок: {0}. Вариант пачки: `{1}`.' -f $checked, $Variant))
$null = $sb.AppendLine('')
$null = $sb.AppendLine('Команда:')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('```console')
$null = $sb.AppendLine('powershell -NoProfile -File tools/native/test-native.ps1')
$null = $sb.AppendLine('```')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('Итог: {0}' -f $(if ($summary) { $summary } else { 'сводка в логе не найдена' })))
$null = $sb.AppendLine('')
$null = $sb.AppendLine('| Причина | Падений | Что это значит |')
$null = $sb.AppendLine('|---|---:|---|')
$meaning = @{
  'E-NATIVE-OP' = 'опкод HIR не реализован нативным бэкендом'
  'E-NATIVE-TYPE' = 'нет раскладки импортированного типа в KnownObjectLayout'
  'E-NATIVE-ABI' = 'расхождение ABI нативного кода с рантаймом'
  'E-NATIVE-UNSUPPORTED' = 'режим вне объёма нативного бэкенда (--lib, DLL)'
  'E-LINK-SYMBOL' = 'символ не разрешён: dynlib-фикстуры вне объёма'
  'E-LINK-IMPORT' = 'импорт не найден в карте'
  'E-NATIVE-BATCH' = 'пачка рантайма не найдена'
}
foreach ($g in $codes) {
  $why = if ($meaning.ContainsKey($g.Name)) { $meaning[$g.Name] } else { 'проверить вручную' }
  $null = $sb.AppendLine(('| `{0}` | {1} | {2} |' -f $g.Name, $g.Count, $why))
}
$null = $sb.AppendLine('')
$null = $sb.AppendLine('## Список по причинам')
$null = $sb.AppendLine('')
foreach ($g in $codes) {
  $null = $sb.AppendLine(('### `{0}` — {1}' -f $g.Name, $g.Count))
  $null = $sb.AppendLine('')
  foreach ($e in ($entries | Where-Object { ($(if ($_.Code) { $_.Code } else { 'без кода' })) -eq $g.Name })) {
    $detail = if ($e.Detail) { ' — ' + $e.Detail } else { '' }
    $null = $sb.AppendLine(('- {0}{1}' -f $e.Test, $detail))
  }
  $null = $sb.AppendLine('')
}
$null = $sb.AppendLine('## Как читать')
$null = $sb.AppendLine('')
$null = $sb.AppendLine('Падение с `E-NATIVE-OP`, `E-NATIVE-TYPE` или `E-NATIVE-ABI` — это не дефект линкера:')
$null = $sb.AppendLine('линкер уже собрал и запустил то, что бэкенд сгенерировал. Такие фикстуры закрываются')
$null = $sb.AppendLine('этапами 5–6 плана кодогенерации. Появление `E-LINK-*` или падения без кода —')
$null = $sb.AppendLine('регрессия линкера, её разбирают до расширения списка.')
$null = $sb.AppendLine('')
$null = $sb.AppendLine(('Файл перезаписывается прогоном; дата выше — {0}.' -f $date))

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutDoc) | Out-Null
[System.IO.File]::WriteAllText($OutDoc, $sb.ToString() + "`n",
  (New-Object System.Text.UTF8Encoding($false)))

Write-Host ("лог:  {0}" -f $LogPath)
Write-Host ("список: {0}" -f $OutDoc)
foreach ($g in $codes) { Write-Host ("  {0}: {1}" -f $g.Name, $g.Count) }
if ($null -ne $testExit -and $testExit -ne 0) { exit 1 }
exit 0
