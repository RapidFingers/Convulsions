# Второй проход разметки: оборачивает оставшиеся top-level for/if с проверками в group("...").
# Запускать после tools/wrap-test-groups.ps1.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$p = Join-Path $root 'tests\tester.nim'
$lines = [System.Collections.Generic.List[string]](Get-Content $p -Encoding UTF8)

function Map-Group([string]$title) {
  if ($title -match 'числовые коды fail') { return 'unit' }
  if ($title -match 'integration: sema|^unit:') { return 'unit' }
  if ($title -match 'C-юнит') { return 'c-units' }
  if ($title -match 'негатив|отрицательн|expectCvnError|линт') { return 'negatives' }
  if ($title -match 'POSIX|posix') { return 'posix-rt' }
  if ($title -match 'кэш|--emit-c|кэширован') { return 'cache' }
  if ($title -match 'version|ANSIC|стиль ANSI|CLI|аргументы командной строки|документац') { return 'cli-docs' }
  if ($title -match 'TLS|HTTPS|mbedtls|socket|TCP|HTTP|WebSocket|роутер|router|mime') { return 'e2e-net' }
  if ($title -match 'именованные коды|очистки|происхождение') { return 'e2e-lang' }
  if ($title -match 'fiber|thread|поток|домен|пул|аллокатор|файл|ФС|время|лог|regex|регуляр|случайн|random|crypto|base64|SQLite|shutdown|сигнал|JSON|HTML|static|авар|промышлен|производител|serial|pure|lockfree|атомик|channel|канал|гранулярность') { return 'e2e-runtime' }
  if ($title -match 'e2e|язык|тип|массив|seq|Table|generic|объект|const|enum|case|when|UTF|строк|cast|region|регион|autodestroy|ошибк|block|control|import|export|библиотек|--lib|print|fmt|концепц|for|компилятор|кодоген|codegen|spawn|pragma|модель|модул') { return 'e2e-lang' }
  return ''
}

function BracketDelta([string]$s) {
  $d = 0
  $inStr = $false
  for ($k = 0; $k -lt $s.Length; $k++) {
    $ch = $s[$k]
    if ($ch -eq '"') { $inStr = -not $inStr; continue }
    if ($inStr) { continue }
    if ($ch -eq '[' -or $ch -eq '(' -or $ch -eq '{') { $d++ }
    elseif ($ch -eq ']' -or $ch -eq ')' -or $ch -eq '}') { $d-- }
  }
  return $d
}

$out = New-Object System.Collections.Generic.List[string]
$secGroup = 'e2e-lang'
$wrapped = @{}
$i = 0
while ($i -lt $lines.Count) {
  $ln = $lines[$i]
  if ($ln -match '^\s*#\s*-{3,}\s*(.+?)\s*-*\s*$') {
    $g = Map-Group $Matches[1].Trim()
    if ($g -ne '') { $secGroup = $g }
  }
  $isOpener = ($ln -match '^(if |for |while |withEnv\()')
  if ($isOpener) {
    $bal = BracketDelta $ln
    $k = $i
    while ($bal -gt 0 -and ($k + 1) -lt $lines.Count) {
      $k++
      $bal += BracketDelta $lines[$k]
    }
    $headerEnd = $k
    $j = $headerEnd + 1
    while ($j -lt $lines.Count -and $lines[$j] -notmatch '^\S') { $j++ }
    $body = ''
    for ($t = $i; $t -lt $j; $t++) { $body += $lines[$t] + "`n" }
    $hasCheck = ($body -match '\b(check|checkEq|checkInOrder|xfail|expectCvnError|failures)\b')
    $isInfra = ($body -match 'commandLineParams|groupStats|printTimings|quit\(|KnownTestGroups|"Группы тестов|проверок провалено|устаревших xfail')
    if ($hasCheck -and -not $isInfra) {
      $out.Add(('group("{0}"):' -f $secGroup))
      for ($t = $i; $t -lt $j; $t++) {
        if ($lines[$t].Trim() -eq '') { $out.Add('') }
        else { $out.Add('  ' + $lines[$t]) }
      }
      if (-not $wrapped.ContainsKey($secGroup)) { $wrapped[$secGroup] = 0 }
      $wrapped[$secGroup]++
      $i = $j
      continue
    }
  }
  $out.Add($ln)
  $i++
}
Set-Content -Path $p -Value $out -Encoding UTF8
"lines_in=$($lines.Count) lines_out=$($out.Count) wrapped_total=$(($wrapped.Values | Measure-Object -Sum).Sum)"
$wrapped.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }


