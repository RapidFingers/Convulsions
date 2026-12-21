## Офлайн-разбор снимков: cvn memdiff, cvn analyze, cvn snapshot, cvn run --observe.

import std/[os, osproc, streams, strutils, json, times, algorithm, tables,
            strtabs, monotimes]
import diag, options, driver

const
  MemDiffSchema* = "cvn-mem-diff-1"
  AnalysisSchema* = "cvn-analysis-1"

proc timestampUtc*(): string =
  now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc parseTs(raw: string): float =
  try:
    return parse(raw, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc()).toTime.toUnixFloat
  except CatchableError:
    return 0.0

proc jsonInt(n: JsonNode; key: string; dflt: int64 = 0): int64 =
  if n.kind == JObject and n.hasKey(key) and n[key].kind in {JInt, JFloat}:
    return n[key].getBiggestInt
  dflt

proc jsonFloat(n: JsonNode; key: string; dflt: float = 0.0): float =
  if n.kind == JObject and n.hasKey(key) and n[key].kind in {JInt, JFloat}:
    return n[key].getFloat
  dflt

proc jsonStr(n: JsonNode; key: string; dflt: string = ""): string =
  if n.kind == JObject and n.hasKey(key) and n[key].kind == JString:
    return n[key].getStr
  dflt

proc readArtifact(path: string): JsonNode =
  if not fileExists(path):
    fail("E-CLI", path, 0, 0, "файл артефакта не найден: " & path)
  try:
    result = parseFile(path)
  except CatchableError as e:
    fail("E-CLI", path, 0, 0, "не удалось разобрать JSON " & path & ": " & e.msg)

proc h_has_alloc_hot(st: JsonNode): bool =
  st.kind == JObject and st.hasKey("hotAllocations") and
    st["hotAllocations"].kind == JArray and st["hotAllocations"].len > 0

# ---------------------------------------------------------------- memdiff ---

type
  SiteRow = object
    where: string
    tag: string
    count: int64
    bytes: int64

proc siteKey(where, tag: string): string = where & "\0" & tag

proc collectSites(doc: JsonNode): Table[string, SiteRow] =
  result = initTable[string, SiteRow]()
  if doc.kind != JObject or not doc.hasKey("bySite"):
    return
  for it in doc["bySite"]:
    if it.kind != JObject:
      continue
    let where = jsonStr(it, "where")
    let tag = jsonStr(it, "tag")
    let k = siteKey(where, tag)
    var row = SiteRow(where: where, tag: tag, count: jsonInt(it, "count"),
                      bytes: jsonInt(it, "bytes"))
    if result.hasKey(k):
      row.count += result[k].count
      row.bytes += result[k].bytes
    result[k] = row

proc memdiffDoc(a, b: JsonNode; nameA, nameB: string;
                top: int = 10): JsonNode =
  let ta = parseTs(jsonStr(a, "ts"))
  let tb = parseTs(jsonStr(b, "ts"))
  var elapsed = tb - ta
  if elapsed <= 0:
    elapsed = 0.0
  let ma = collectSites(a)
  let mb = collectSites(b)
  var rows: seq[SiteRow]
  var seen: Table[string, bool] = initTable[string, bool]()
  for k, vb in mb:
    let va = if ma.hasKey(k): ma[k] else: SiteRow(where: vb.where, tag: vb.tag)
    let dc = vb.count - va.count
    let db = vb.bytes - va.bytes
    if db > 0 or dc > 0:
      rows.add SiteRow(where: vb.where, tag: vb.tag, count: dc, bytes: db)
    seen[k] = true
  for k, va in ma:
    if not seen.hasKey(k):
      let dc = -va.count
      let db = -va.bytes
      if db > 0 or dc > 0:
        rows.add SiteRow(where: va.where, tag: va.tag, count: dc, bytes: db)
  rows.sort(proc(x, y: SiteRow): int =
    if x.bytes != y.bytes: cmp(y.bytes, x.bytes) else: cmp(x.where, y.where))
  if top > 0 and rows.len > top:
    rows.setLen(top)
  var growth = newJArray()
  for r in rows:
    var o = newJObject()
    o["where"] = %r.where
    o["tag"] = %r.tag
    o["deltaCount"] = %r.count
    o["deltaBytes"] = %r.bytes
    o["bytesPerSec"] = %(if elapsed > 0.0: float(r.bytes) / elapsed else: 0.0)
    growth.add o
  result = newJObject()
  result["schema"] = %MemDiffSchema
  result["a"] = %nameA
  result["b"] = %nameB
  result["elapsedSec"] = %elapsed
  result["rssDelta"] = %(jsonInt(b, "rssBytes") - jsonInt(a, "rssBytes"))
  result["growth"] = growth

proc memdiffMain*(argv: seq[string]): int =
  var aPath, bPath: string
  var top = 10
  var outPath = ""
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn memdiff a.json b.json [--top=N] [--out=FILE]"
      return 0
    elif a == "--top" and i + 1 < argv.len:
      inc i
      top = parseInt(argv[i])
    elif a.startsWith("--top="):
      top = parseInt(a["--top=".len .. ^1])
    elif a == "--out" and i + 1 < argv.len:
      inc i
      outPath = argv[i]
    elif a.startsWith("--out="):
      outPath = a["--out=".len .. ^1]
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг memdiff: " & a)
    elif aPath.len == 0:
      aPath = a
    elif bPath.len == 0:
      bPath = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент memdiff: " & a)
    inc i
  if aPath.len == 0 or bPath.len == 0:
    fail("E-CLI", "", 0, 0, "cvn memdiff: нужны два файла снимков памяти",
         "пример: cvn memdiff build/cvn-mem-1.T0.json build/cvn-mem-1.T1.json")
  let a = readArtifact(aPath)
  let b = readArtifact(bPath)
  if jsonStr(a, "schema") != "cvn-mem-1" or jsonStr(b, "schema") != "cvn-mem-1":
    fail("E-CLI", "", 0, 0, "cvn memdiff: ожидаются снимки схемы cvn-mem-1")
  let doc = memdiffDoc(a, b, aPath, bPath, top)
  if outPath.len > 0:
    let dir = parentDir(outPath)
    if dir.len > 0 and not dirExists(dir):
      createDir(dir)
    writeFile(outPath, pretty(doc) & "\n")
  stdout.writeLine($doc)
  stderr.writeLine("cvn memdiff: growth=" & $doc["growth"].len &
                   " elapsedSec=" & $doc["elapsedSec"].getFloat)
  return 0

# --------------------------------------------------------------- analyze ---

type
  Hyp = object
    id: string
    severity: string
    title: string
    evidence: JsonNode
    site: string
    suggestion: string

proc addHyp(hs: var seq[Hyp]; id, severity, title: string;
            evidence: JsonNode; site, suggestion: string) =
  hs.add Hyp(id: id, severity: severity, title: title, evidence: evidence,
             site: site, suggestion: suggestion)

proc sortedFiles(dir: string; pattern: string): seq[string] =
  if not dirExists(dir):
    return @[]
  for p in walkFiles(dir / pattern):
    result.add p
  result.sort()

proc journalSummary(dir: string): JsonNode =
  ## Сводка последней сборки из cvn-journal.jsonl для evidence bench-regression.
  ## Журнал ищем в каталоге анализа, затем в CVN_REPORT_DIR и в build/.
  ## Возвращает JNull, если журнала нет или в нём нет событий сборки.
  var jp = ""
  var candidates = @[dir / "cvn-journal.jsonl"]
  let envDir = getEnv("CVN_REPORT_DIR")
  if envDir.len > 0:
    candidates.add(envDir / "cvn-journal.jsonl")
  candidates.add("build" / "cvn-journal.jsonl")
  for c in candidates:
    if fileExists(c):
      jp = c
      break
  if jp.len == 0:
    return newJNull()
  var lines: seq[string]
  try:
    lines = readFile(jp).splitLines()
  except CatchableError:
    return newJNull()
  var total = 0
  for ln in lines:
    if ln.strip().len > 0:
      inc total
  var stages: seq[JsonNode]
  var doneEv: JsonNode = nil
  var buildEv: JsonNode = nil
  var i = lines.len - 1
  while i >= 0:
    let ln = lines[i].strip()
    dec i
    if ln.len == 0:
      continue
    var ev: JsonNode
    try:
      ev = parseJson(ln)
    except CatchableError:
      continue
    if ev.kind != JObject:
      continue
    let kind = jsonStr(ev, "event")
    if kind == "build":
      buildEv = ev
      break
    if kind == "done":
      if doneEv == nil:
        doneEv = ev
      continue
    if kind == "stage":
      stages.add ev
  if doneEv == nil and buildEv == nil and stages.len == 0:
    return newJNull()
  var stArr = newJArray()
  var k = stages.len - 1
  while k >= 0:
    stArr.add(%*{"name": jsonStr(stages[k], "name"),
                 "ms": jsonInt(stages[k], "ms")})
    dec k
  result = %*{"file": extractFilename(jp), "path": jp, "entries": total,
               "stages": stArr}
  if doneEv != nil:
    result["status"] = %jsonStr(doneEv, "status")
    result["ts"] = %jsonStr(doneEv, "ts")
  if buildEv != nil:
    result["entry"] = %jsonStr(buildEv, "entry")
    result["release"] = %(buildEv.hasKey("release") and
                          buildEv["release"].kind == JBool and
                          buildEv["release"].getBool)

proc analyzeDir(dir: string): JsonNode =
  var hyps: seq[Hyp]
  var artifacts: seq[string]
  let memFiles = sortedFiles(dir, "cvn-mem-1*.json")
  let sampleFiles = sortedFiles(dir, "cvn-sample-1*.json")
  let profFiles = sortedFiles(dir, "cvn-prof-1*.json")
  let statsFiles = sortedFiles(dir, "cvn-stats*.json")
  let diffFiles = sortedFiles(dir, "cvn-mem-diff-1*.json")
  # cvn bench --baseline пишет cvn-bench-diff.json (схема cvn-bench-diff-1),
  # статические фикстуры — cvn-bench-diff-1*.json; берём оба имени.
  let benchFiles = sortedFiles(dir, "cvn-bench-diff*.json")

  # 1) Дифы памяти, затем свежайшая пара снимков, если дифа ещё нет.
  var diffs: seq[JsonNode]
  for p in diffFiles:
    artifacts.add extractFilename(p)
    diffs.add readArtifact(p)
  var memSnaps: seq[JsonNode]
  for p in memFiles:
    artifacts.add extractFilename(p)
    memSnaps.add readArtifact(p)
  if diffs.len == 0 and memSnaps.len >= 2:
    var sorted = memSnaps
    sorted.sort(proc(x, y: JsonNode): int = cmp(parseTs(jsonStr(x, "ts")),
                                                parseTs(jsonStr(y, "ts"))))
    let a = sorted[0]
    let b = sorted[^1]
    diffs.add memdiffDoc(a, b, jsonStr(a, "label"), jsonStr(b, "label"), 20)
  for d in diffs:
    if d.kind == JObject and d.hasKey("growth"):
      for g in d["growth"]:
        let db = jsonInt(g, "deltaBytes")
        if db > 0:
          addHyp(hyps, "mem-growth", "high",
                 "Живая память растёт на сайте " & jsonStr(g, "where"),
                 %*{"deltaBytes": db, "deltaCount": jsonInt(g, "deltaCount"),
                    "bytesPerSec": g["bytesPerSec"], "tag": jsonStr(g, "tag")},
                 jsonStr(g, "where"),
                 "Блоки типа " & jsonStr(g, "tag") &
                 " не освобождаются: проверить defer/errdefer или передать арена-аллокатор запроса")

  # 2) memory: small allocations по последнему снимку.
  var latestMem: JsonNode = nil
  for m in memSnaps:
    if jsonStr(m, "schema") != "cvn-mem-1":
      continue
    if latestMem.isNil or parseTs(jsonStr(m, "ts")) >= parseTs(jsonStr(latestMem, "ts")):
      latestMem = m
  if not latestMem.isNil:
    var smallCount = 0
    var smallBytes = 0.0
    if latestMem.hasKey("bySite"):
      for s in latestMem["bySite"]:
        let cnt = jsonInt(s, "count")
        let by = jsonInt(s, "bytes")
        if cnt > 0 and by >= 0 and float(by) / float(cnt) < 64.0:
          smallCount += int(cnt)
          smallBytes += float(by)
    if smallCount >= 64:
      addHyp(hyps, "small-allocs", "low",
             "Много живых блоков менее 64 байт: " & $smallCount,
             %*{"smallBlocks": smallCount, "smallBytes": smallBytes},
             "", "Заменить мелкие аллокации на арену или пул объектов")

  # 3) sample: hot procedures.
  var sample: JsonNode = nil
  for p in sampleFiles:
    artifacts.add extractFilename(p)
  var latestSample: JsonNode = nil
  for p in sampleFiles:
    let s = readArtifact(p)
    if latestSample.isNil or parseTs(jsonStr(s, "ts")) >= parseTs(jsonStr(latestSample, "ts")):
      latestSample = s
  sample = latestSample
  if not sample.isNil and sample.hasKey("hotProcs"):
    for h in sample["hotProcs"]:
      let selfPct = jsonFloat(h, "selfPct")
      if selfPct >= 10.0:
        let site = jsonStr(h, "file") & ":" & $jsonInt(h, "line")
        addHyp(hyps, "hot-proc-self", if selfPct >= 25.0: "high" else: "medium",
               "Горячая процедура " & jsonStr(h, "name") & ": " & $selfPct & "% self",
               %*{"selfPct": selfPct, "totalPct": jsonFloat(h, "totalPct"),
                  "samples": jsonInt(sample, "samples")},
               site,
               "Начать оптимизацию с процедуры " & jsonStr(h, "name") &
               " (переиспользование буфера или алгоритм)")

  # 4) prof: container procedure (inclusive >> exclusive).
  for p in profFiles:
    artifacts.add extractFilename(p)
    let pr = readArtifact(p)
    if pr.kind == JObject and pr.hasKey("top"):
      for t in pr["top"]:
        let incl = jsonInt(t, "inclusive")
        let excl = jsonInt(t, "exclusive")
        if incl > 0 and excl * 3 < incl and incl > excl:
          addHyp(hyps, "hot-proc-container", "medium",
                 "Время уплывает в вызываемые: " & jsonStr(t, "name"),
                 %*{"inclusive": incl, "exclusive": excl},
                 jsonStr(t, "file") & ":" & $jsonInt(t, "line"),
                 "Смотреть дерево вызовов процедуры " & jsonStr(t, "name"))
          break

  # 5) stats: исполнитель и аллокации.
  var stats: JsonNode = nil
  for p in statsFiles:
    artifacts.add extractFilename(p)
    let st = readArtifact(p)
    if st.kind != JObject or not st.hasKey("counters"):
      continue
    if stats.isNil:
      stats = st
    if st.hasKey("hypotheses"):
      for h in st["hypotheses"]:
        let id = jsonStr(h, "id")
        if id in ["fd-conflicts", "steals-zero", "watchdog-hits"]:
          if id == "steals-zero":
            addHyp(hyps, "exec-imbalance", "medium", jsonStr(h, "text"),
                   %*{"hypotheses": id}, "", "Проверить размер пула и миграцию задач")
          else:
            addHyp(hyps, id, "medium", jsonStr(h, "text"),
                   %*{"hypotheses": id}, "",
                   if id == "fd-conflicts":
                     "Свести ожидания одного дескриптора в один event loop"
                   else: "Смотреть cvn-report.json (reason watchdog) и поле fibers")
    if h_has_alloc_hot(st):
      for site in st["hotAllocations"]:
        let cnt = jsonInt(site, "count")
        if cnt >= 100:
          addHyp(hyps, "alloc-in-loop", "medium",
                 "Аллокация в цикле: " & jsonStr(site, "site"),
                 %*{"count": cnt, "bytes": jsonInt(site, "bytes"),
                    "tag": jsonStr(site, "tag")},
                 jsonStr(site, "site"),
                 "Вынести аллокацию из цикла, переиспользовать буфер или арену")
  if not stats.isNil and stats.hasKey("counters"):
    let c = stats["counters"]
    let sw = jsonInt(c, "contextSwitches")
    let done = jsonInt(c, "tasksDone")
    let ioPolls = jsonInt(c, "ioPolls")
    let fdWaits = jsonInt(c, "fdWaits")
    let loopRounds = jsonInt(c, "loopRounds")
    if done > 0 and sw > done * 10:
      addHyp(hyps, "fine-grain-tasks", "medium",
             "Переключений много выше выполненных задач",
             %*{"contextSwitches": sw, "tasksDone": done}, "",
             "Слишком мелкое зерно spawn: укрупнить задачи")
    if fdWaits > 0 and ioPolls > fdWaits * 10 and loopRounds > done:
      addHyp(hyps, "busy-loop", "medium", "Активное ожидание вместо await/fd",
             %*{"ioPolls": ioPolls, "fdWaits": fdWaits, "loopRounds": loopRounds,
                "tasksDone": done}, "", "Перевести ожидание на await/fd")

  # 6) bench regression.
  for p in benchFiles:
    artifacts.add extractFilename(p)
    let bd = readArtifact(p)
    if bd.kind == JObject:
      let delta = jsonFloat(bd, "deltaPct")
      # cvn bench --baseline пишет порог как thresholdPct; старые фикстуры —
      # threshold. Без порога в документе действует значение по умолчанию 5%.
      let thr =
        if bd.hasKey("thresholdPct"): jsonFloat(bd, "thresholdPct", 5.0)
        else: jsonFloat(bd, "threshold", 5.0)
      if delta > thr:
        var ev = %*{"deltaPct": delta, "threshold": thr}
        let js = journalSummary(dir)
        if js.kind == JObject:
          ev["journal"] = js
        addHyp(hyps, "bench-regression", "high",
               "Регрессия производительности: " & $delta & "% выше порога " & $thr & "%",
               ev, "",
               "Связать с журналом сборки cvn-journal.jsonl")

  var harr = newJArray()
  for h in hyps:
    var o = newJObject()
    o["id"] = %h.id
    o["severity"] = %h.severity
    o["title"] = %h.title
    o["evidence"] = h.evidence
    o["site"] = %h.site
    o["suggestion"] = %h.suggestion
    harr.add o
  result = newJObject()
  result["schema"] = %AnalysisSchema
  result["artifacts"] = %artifacts
  result["hypotheses"] = harr

proc analyzeMain*(argv: seq[string]): int =
  var dir = ""
  var outPath = ""
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn analyze <каталог>[ --out=FILE]"
      return 0
    elif a == "--out" and i + 1 < argv.len:
      inc i
      outPath = argv[i]
    elif a.startsWith("--out="):
      outPath = a["--out=".len .. ^1]
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг analyze: " & a)
    elif dir.len == 0:
      dir = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент analyze: " & a)
    inc i
  if dir.len == 0:
    fail("E-CLI", "", 0, 0, "cvn analyze: не указан каталог артефактов")
  if not dirExists(dir):
    fail("E-CLI", dir, 0, 0, "каталог не найден: " & dir)
  let doc = analyzeDir(dir)
  if outPath.len > 0:
    writeFile(outPath, pretty(doc) & "\n")
  else:
    writeFile(dir / "cvn-analysis-1.json", pretty(doc) & "\n")
  stdout.writeLine($doc)
  stderr.writeLine("cvn analyze: артефактов " & $doc["artifacts"].len &
                   ", гипотез " & $doc["hypotheses"].len)
  return 0

# -------------------------------------------------------------- snapshot ---

proc snapshotMain*(argv: seq[string]): int =
  ## cvn snapshot <pid> mem|prof|sample|stats [--label=имя] [--report-dir=DIR]
  ## [--reset] [--timeout=MS]
  var pid = ""
  var kind = ""
  var label = ""
  var reportDir = getEnv("CVN_REPORT_DIR")
  if reportDir.len == 0: reportDir = "build"
  var reset = false
  var timeoutMs = 5000
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn snapshot <pid> mem|prof|sample|stats [--label=имя] [--report-dir=DIR] [--reset]"
      return 0
    elif a == "--label" and i + 1 < argv.len:
      inc i; label = argv[i]
    elif a.startsWith("--label="):
      label = a["--label=".len .. ^1]
    elif a == "--report-dir" and i + 1 < argv.len:
      inc i; reportDir = argv[i]
    elif a.startsWith("--report-dir="):
      reportDir = a["--report-dir=".len .. ^1]
    elif a == "--reset":
      reset = true
    elif a == "--timeout" and i + 1 < argv.len:
      inc i; timeoutMs = parseInt(argv[i])
    elif a.startsWith("--timeout="):
      timeoutMs = parseInt(a["--timeout=".len .. ^1])
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг snapshot: " & a)
    elif pid.len == 0:
      pid = a
    elif kind.len == 0:
      kind = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент snapshot: " & a)
    inc i
  if pid.len == 0 or kind.len == 0 or kind notin ["mem", "prof", "sample", "stats"]:
    fail("E-CLI", "", 0, 0, "cvn snapshot: нужны <pid> и вид mem|prof|sample|stats")
  let dir = reportDir
  if not dirExists(dir):
    createDir(dir)
  let pidPath = dir / "cvn-pid.txt"
  if not fileExists(pidPath):
    fail("E-CLI", pidPath, 0, 0, "нет PID-файла процесса: " & pidPath)
  let actualPid = readFile(pidPath).strip()
  if actualPid != pid:
    stderr.writeLine("cvn snapshot: предупреждение: PID в файле " & actualPid &
                     " не совпадает с указанным " & pid)
  let ctlPath = dir / "cvnctl.json"
  # ожидаем появления результата с меткой label
  let safeLabel = label
  var want = ""
  case kind
  of "mem": want = if safeLabel.len > 0: "cvn-mem-1." & safeLabel & ".json" else: "cvn-mem-1.json"
  of "prof": want = if safeLabel.len > 0: "cvn-prof-1." & safeLabel & ".json" else: "cvn-prof-1.json"
  of "sample": want = if safeLabel.len > 0: "cvn-sample-1." & safeLabel & ".json" else: "cvn-sample-1.json"
  of "stats": want = if safeLabel.len > 0: "cvn-stats-1." & safeLabel & ".json" else: "cvn-stats-1.json"
  else: discard
  let resultPath = dir / want
  try:
    if fileExists(resultPath):
      removeFile(resultPath)
    var obj = newJObject()
    obj["cmd"] = %kind
    obj["label"] = %safeLabel
    obj["reset"] = %reset
    let tmp = dir / "cvnctl.json.tmp"
    writeFile(tmp, $obj)
    moveFile(tmp, ctlPath)
  except CatchableError as e:
    fail("E-IO", ctlPath, 0, 0, "не удалось записать cvnctl.json: " & e.msg)
  let start = getMonoTime()
  while not fileExists(resultPath):
    sleep(50)
    if (getMonoTime() - start).inMilliseconds > timeoutMs:
      fail("E-TIMEOUT", resultPath, 0, 0,
           "снимок не появился за " & $timeoutMs & " мс: " & want,
           "проверьте, что процесс запущен с CVN_SNAPSHOT_ENABLE=1 и тот же CVN_REPORT_DIR")
  let content = readFile(resultPath)
  stdout.writeLine(content)
  return 0

# ------------------------------------------------------------- run observe ---

proc runObserveMain*(opts: BuildOptions; progArgs: seq[string]): int =
  ## Реализация cvn run --observe: согласованный набор переменных, снимки по
  ## фазам/меткам и при --analyze вызов cvn analyze.
  var entry = opts.entry
  if entry.len == 0:
    fail("E-CLI", "", 0, 0, "не указан входной файл для run --observe")
  var base = opts
  base.outFile = if opts.outFile.len > 0: opts.outFile
                else: "build" / extractFilename(entry).changeFileExt("")
  let exe = build(base)
  let exeAbs = absolutePath(exe)
  let reportDir =
    if getEnv("CVN_REPORT_DIR").len > 0: getEnv("CVN_REPORT_DIR")
    else: "build"
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  env["CVN_SNAPSHOT_ENABLE"] = "1"
  env["CVN_PROF"] = "1"
  env["CVN_STATS"] = "json"
  env["CVN_TRACE"] = "1"
  env["CVN_REPORT_DIR"] = reportDir
  if opts.observeMem.len > 0:
    env["CVN_SNAPSHOT_PHASES"] = opts.observeMem
  let p = startProcess(exeAbs, args = progArgs,
                       options = {poParentStreams, poUsePath}, env = env)
  let code = p.waitForExit()
  p.close()
  if opts.analyzeObserve:
    try:
      let doc = analyzeDir(reportDir)
      writeFile(reportDir / "cvn-analysis-1.json", pretty(doc) & "\n")
      stdout.writeLine($doc)
      stderr.writeLine("cvn run --observe: гипотез " & $doc["hypotheses"].len)
    except CatchableError as e:
      stderr.writeLine("cvn run --observe: analyze: " & e.msg)
  return code
