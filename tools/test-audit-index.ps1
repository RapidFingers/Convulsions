# Индекс ссылок на фикстуры и предварительная карта групп секций tester.nim.
# Запуск: powershell -NoProfile -File tools/test-audit-index.ps1
# Пишет tests/tmp/fixture-index.txt и docs/TEST-GROUP-MAP.md.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
  $tester = Get-Content 'tests\tester.nim' -Raw -Encoding UTF8
  $fixtures = Get-ChildItem 'tests\fixtures' -Filter *.conv | Sort-Object Name
  $fxContent = @{}
  foreach ($f in $fixtures) { $fxContent[$f.Name] = Get-Content $f.FullName -Raw -Encoding UTF8 }
  $importedBy = @{}
  foreach ($f in $fixtures) {
    foreach ($m in [regex]::Matches($fxContent[$f.Name], '(?m)^\s*from\s+([A-Za-z0-9_./]+)\s+import\b')) {
      $name = $m.Groups[1].Value.Trim()
      if (-not $importedBy.ContainsKey($name)) { $importedBy[$name] = @() }
      $importedBy[$name] += $f.Name
    }
  }
  foreach ($f in $fixtures) {
    foreach ($m in [regex]::Matches($fxContent[$f.Name], '(?m)^\s*import\s+([^\n#]+)')) {
      foreach ($part in ($m.Groups[1].Value -split ',')) {
        $name = ($part.Trim() -split '\s+')[0]
        if (-not $name) { continue }
        if (-not $importedBy.ContainsKey($name)) { $importedBy[$name] = @() }
        $importedBy[$name] += $f.Name
      }
    }
  }
  $other = @()
  $other += Get-ChildItem 'docs' -Filter *.md -File -ErrorAction SilentlyContinue
  $other += Get-ChildItem 'tools' -File -Include *.ps1,*.sh,*.py -ErrorAction SilentlyContinue
  $other += Get-ChildItem '.github\workflows' -Filter *.yml -File -ErrorAction SilentlyContinue
  $otherText = @{}
  foreach ($o in $other) { $otherText[$o.Name] = Get-Content $o.FullName -Raw -Encoding UTF8 }
  $lines = New-Object System.Collections.Generic.List[string]
  $orphans = @()
  foreach ($f in $fixtures) {
    $refs = @()
    if ($tester.Contains($f.Name)) { $refs += 'tester.nim' }
    $base = $f.BaseName
    if ($importedBy.ContainsKey($base)) { $refs += ('import:' + (($importedBy[$base] | Sort-Object -Unique) -join ',')) }
    foreach ($k in $otherText.Keys) {
      if ($otherText[$k] -and $otherText[$k].Contains($f.Name)) { $refs += ('file:' + $k) }
    }
    if ($refs.Count -eq 0) { $orphans += $f.Name }
    $lines.Add(('{0} | {1} | {2}' -f $f.Name, $refs.Count, ($refs -join '; ')))
  }
  New-Item -ItemType Directory -Force 'tests\tmp' | Out-Null
  Set-Content 'tests\tmp\fixture-index.txt' -Value $lines -Encoding UTF8

  $rows = @()
  $i = 0
  foreach ($ln in (Get-Content 'tests\tester.nim' -Encoding UTF8)) {
    $i++
    if ($ln -match '^\s*#\s*-{3,}\s*(.+?)\s*-*\s*$') {
      $title = $Matches[1].Trim()
      $g = ''
      if ($title -match 'опциональные тайминги|числовые коды|^mbedtls|объектный кэш|^dedent') { $g = 'служебное' }
      elseif ($title -match 'C-юнит') { $g = 'c-units' }
      elseif ($title -match '^unit:') { $g = 'unit' }
      elseif ($title -match 'негатив|отрицательн|expectCvnError|линт') { $g = 'negatives' }
      elseif ($title -match 'POSIX|posix') { $g = 'posix-rt' }
      elseif ($title -match 'кэш|--emit-c|кэширован') { $g = 'cache' }
      elseif ($title -match 'version|ANSIC|стиль ANSI|CLI|аргументы командной строки|документац') { $g = 'cli-docs' }
      elseif ($title -match 'TLS|HTTPS|mbedtls|socket|TCP|HTTP|WebSocket|роутер|router|mime') { $g = 'e2e-net' }
      elseif ($title -match 'fiber|thread|поток|домен|пул|аллокатор|файл|ФС|время|лог|regex|регуляр|случайн|random|crypto|base64|SQLite|shutdown|сигнал|JSON|HTML|static|авар|промышлен|производител|serial|pure|lockfree|атомик|channel|канал') { $g = 'e2e-runtime' }
      elseif ($title -match 'e2e|язык|тип|массив|seq|Table|generic|объект|const|enum|case|when|UTF|строк|cast|region|регион|autodestroy|ошибк|block|control|import|export|библиотек|--lib|print|fmt|концепц|for|компилятор|кодоген|codegen|spawn|pragma|модель|модул') { $g = 'e2e-lang' }
      else { $g = '— разобрать вручную' }
      $rows += [pscustomobject]@{ Line = $i; Title = $title; Group = $g }
    }
  }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('# Карта секций tests/tester.nim по группам (этап 1)')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('Сгенерировано `tools/test-audit-index.ps1`, проверено 17.12.2026. Группы предварительные:')
  [void]$sb.AppendLine('при разметке (этап 2) каждая секция получает имя группы в `group("…")`.')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('Всего заголовков `# --- …`: ' + $rows.Count + '.')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| Строка | Секция | Группа |')
  [void]$sb.AppendLine('|---:|---|---|')
  foreach ($r in $rows) { [void]$sb.AppendLine(('| {0} | {1} | {2} |' -f $r.Line, $r.Title.Replace('|', '/'), $r.Group)) }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## Индекс ссылок на фикстуры (referenced-by)')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('Полный индекс: `tests/tmp/fixture-index.txt`. Фикстур: ' + $fixtures.Count + '; без единой ссылки: ' + $orphans.Count + '.')
  [void]$sb.AppendLine('')
  if ($orphans.Count -eq 0) { [void]$sb.AppendLine('Сирот нет.') }
  else { foreach ($o in $orphans) { [void]$sb.AppendLine('- ' + $o) } }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## Поля лога (зафиксировано этапом 1)')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('`ts, os, group, seconds, checks, failures, xfails, xpasses, mode (full/part), buildcache_hits, buildcache_misses, rtobj_built, rtobj_reused`; путь `tests/tmp/timings.jsonl`.')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## Зависимости групп')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('- `e2e-net`: нужны gcc и mbedtls; без них — SKIP в лог, не зелёный.')
  [void]$sb.AppendLine('- `c-units`: gcc + прогретый `tests/tmp/rtobj`.')
  [void]$sb.AppendLine('- `cache`: не зависит от gcc, но намеренно холодная — локально редко, в CI всегда.')
  [void]$sb.AppendLine('- `posix-rt`: WSL/Linux или CI job `posix`.')
  [void]$sb.AppendLine('- `gates`: только CI job `windows`.')
  [void]$sb.AppendLine('- `unit`, `negatives`, `e2e-lang`, `e2e-runtime`, `cli-docs`: gcc нужен для e2e-компиляции; unit — без gcc.')
  Set-Content 'docs\TEST-GROUP-MAP.md' -Value $sb.ToString() -Encoding UTF8
  "fixtures=$($fixtures.Count) orphans=$($orphans.Count) headers=$($rows.Count)"
  "orphans: $($orphans -join ', ')"
  $rows | Group-Object Group | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }
} finally { Pop-Location }


