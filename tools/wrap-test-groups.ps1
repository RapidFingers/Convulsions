# Разметка tester.nim: оборачивает top-level block: в group("имя"): и вставляет фильтр групп и лог времени.
# Идемпотентность не нужна: запускать на исходном tester.nim (см. git checkout -- tests/tester.nim).
# Запуск: powershell -NoProfile -ExecutionPolicy Bypass -File tools/wrap-test-groups.ps1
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

$out = New-Object System.Collections.Generic.List[string]
$injected = $false
$secGroup = 'e2e-lang'
$blockCounts = @{}
$i = 0
while ($i -lt $lines.Count) {
  $ln = $lines[$i]
  if ($ln -match '^\s*#\s*-{3,}\s*(.+?)\s*-*\s*$') {
    $g = Map-Group $Matches[1].Trim()
    if ($g -ne '') { $secGroup = $g }
  }
  if (-not $injected -and $ln -match '^block:\s*$') {
    $helper = @(
      '# ---------------------------------------------------------------- группы тестов',
      'const KnownTestGroups = ["unit", "negatives", "e2e-lang", "e2e-runtime",',
      '                         "e2e-net", "cache", "c-units", "cli-docs",',
      '                         "posix-rt", "gates"]',
      'var selectedTestGroups: seq[string] = @[]',
      'for arg in commandLineParams():',
      '  if arg == "--list":',
      '    echo "Группы тестов:"',
      '    for g in KnownTestGroups:',
      '      echo "  ", g',
      '    quit(0)',
      '  if arg.startsWith("--") or arg notin KnownTestGroups:',
      '    stderr.writeLine("неизвестная группа или флаг: " & arg & " (см. --list)")',
      '    quit(1)',
      '  selectedTestGroups.add arg',
      'let fullRun = selectedTestGroups.len == 0',
      'proc groupSelected(name: string): bool = fullRun or name in selectedTestGroups',
      'var groupsExecuted = 0',
      'var groupStats = initTable[string, tuple[checks, failures, xfails, xpasses: int, seconds: float]]()',
      'let timingsLogPath = tmp / "timings.jsonl"',
      'template group(name: string; body: untyped) =',
      '  if groupSelected(name):',
      '    let gStart = epochTime()',
      '    let gChecks = checksRun',
      '    let gFails = failures',
      '    let gXfails = xfails',
      '    let gXpasses = xpasses',
      '    body',
      '    let gDt = epochTime() - gStart',
      '    inc groupsExecuted',
      '    let gCur = groupStats.getOrDefault(name, (0, 0, 0, 0, 0.0))',
      '    groupStats[name] = (checks: gCur.checks + checksRun - gChecks,',
      '                        failures: gCur.failures + failures - gFails,',
      '                        xfails: gCur.xfails + xfails - gXfails,',
      '                        xpasses: gCur.xpasses + xpasses - gXpasses,',
      '                        seconds: gCur.seconds + gDt)',
      ''
    )
    foreach ($h in $helper) { $out.Add($h) }
    $injected = $true
  }
  if ($ln -match '^block:\s*$') {
    $j = $i + 1
    while ($j -lt $lines.Count) {
      if ($lines[$j] -match '^\S') { break }
      $j++
    }
    $out.Add(('group("{0}"):' -f $secGroup))
    for ($k = $i; $k -lt $j; $k++) {
      if ($lines[$k].Trim() -eq '') { $out.Add('') }
      else { $out.Add('  ' + $lines[$k]) }
    }
    if (-not $blockCounts.ContainsKey($secGroup)) { $blockCounts[$secGroup] = 0 }
    $blockCounts[$secGroup]++
    $i = $j
    continue
  }
  $out.Add($ln)
  $i++
}

# дамп per-group таймингов перед итоговой сводкой
$dump = @(
  'if groupsExecuted > 0:',
  '  if not dirExists(tmp):',
  '    createDir(tmp)',
  '  var gf = open(timingsLogPath, fmAppend)',
  '  for name, st in groupStats.pairs:',
  '    let gObj = %*{"ts": epochTime(), "os": hostTag(), "group": name,',
  '                  "seconds": st.seconds, "checks": st.checks,',
  '                  "failures": st.failures, "xfails": st.xfails,',
  '                  "xpasses": st.xpasses,',
  '                  "mode": (if fullRun: "full" else: "part")}',
  '    gf.writeLine($gObj)',
  '  gf.close()',
  ''
)
for ($k = 0; $k -lt $out.Count; $k++) {
  if ($out[$k] -eq 'if timingsEnabled:') {
    $out.InsertRange($k, [string[]]$dump)
    break
  }
}

Set-Content -Path $p -Value $out -Encoding UTF8
"lines_in=$($lines.Count) lines_out=$($out.Count) injected=$injected"
$blockCounts.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }

