## Офлайн-разбор снимков: cvn memdiff, cvn analyze, cvn snapshot, cvn run --observe.

import std/[os, osproc, streams, strutils, json, times, algorithm, tables,
            strtabs, monotimes]
import diag, options, driver, procutil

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

# --------------------------------------------------------------- profdiff ---

const ProfDiffSchema* = "cvn-prof-diff-1"

proc profKey(it: JsonNode): string =
  let name = jsonStr(it, "name")
  if name.len > 0:
    return "n:" & name
  let label = jsonStr(it, "label")
  if label.len > 0:
    return "l:" & label
  "s:" & jsonStr(it, "file") & ":" & $jsonInt(it, "line")

proc profEntries(doc: JsonNode; field: string): Table[string, JsonNode] =
  result = initTable[string, JsonNode]()
  if doc.kind == JObject and doc.hasKey(field) and doc[field].kind == JArray:
    for it in doc[field]:
      if it.kind == JObject:
        result[profKey(it)] = it

proc profPct(a, b: int64): float =
  if a > 0: float(b - a) / float(a) * 100.0
  elif b > 0: 100.0
  else: 0.0

proc profDiffRow(key: string; a, b: JsonNode; hasA, hasB: bool;
                 threshold: float): JsonNode =
  let src = if hasB: b else: a
  let ca = if hasA: jsonInt(a, "calls") else: 0
  let cb = if hasB: jsonInt(b, "calls") else: 0
  let ia = if hasA: jsonInt(a, "inclusive") else: 0
  let ib = if hasB: jsonInt(b, "inclusive") else: 0
  let ea = if hasA: jsonInt(a, "exclusive") else: 0
  let eb = if hasB: jsonInt(b, "exclusive") else: 0
  let ip = profPct(ia, ib)
  let ep = profPct(ea, eb)
  var status = "unchanged"
  if not hasA:
    status = "new"
  elif not hasB:
    status = "gone"
  elif eb > ea and ep >= threshold:
    status = "regressed"
  elif eb < ea and ep <= -threshold:
    status = "improved"
  var o = newJObject()
  let nm = if jsonStr(src, "name").len > 0: jsonStr(src, "name")
           else: jsonStr(src, "label")
  o["name"] = %nm
  if src.hasKey("file"):
    o["file"] = %jsonStr(src, "file")
    o["line"] = %jsonInt(src, "line")
  o["callsA"] = %ca
  o["callsB"] = %cb
  o["deltaCalls"] = %(cb - ca)
  o["inclusiveA"] = %ia
  o["inclusiveB"] = %ib
  o["deltaInclusive"] = %(ib - ia)
  o["inclusivePct"] = %ip
  o["exclusiveA"] = %ea
  o["exclusiveB"] = %eb
  o["deltaExclusive"] = %(eb - ea)
  o["exclusivePct"] = %ep
  o["status"] = %status
  o

proc profDiffArray(field: string; ta, tb: Table[string, JsonNode];
                   threshold: float; top: int): JsonNode =
  var rows: seq[JsonNode]
  var keys: seq[string]
  for k in tb.keys:
    if k notin keys: keys.add k
  for k in ta.keys:
    if k notin keys: keys.add k
  for k in keys:
    let hasA = ta.hasKey(k)
    let hasB = tb.hasKey(k)
    rows.add profDiffRow(k, if hasA: ta[k] else: nil,
                         if hasB: tb[k] else: nil, hasA, hasB, threshold)
  rows.sort(proc(x, y: JsonNode): int =
    let dx = abs(jsonInt(x, "deltaExclusive"))
    let dy = abs(jsonInt(y, "deltaExclusive"))
    if dx != dy: cmp(dy, dx)
    else: cmp(abs(jsonInt(y, "deltaInclusive")),
              abs(jsonInt(x, "deltaInclusive"))))
  if top > 0 and rows.len > top:
    rows.setLen(top)
  result = newJArray()
  for r in rows:
    result.add r

proc profdiffDoc(a, b: JsonNode; nameA, nameB: string; top: int;
                 threshold: float): JsonNode =
  let pa = profEntries(a, "procs")
  let pb = profEntries(b, "procs")
  let ra = profEntries(a, "regions")
  let rb = profEntries(b, "regions")
  var procs = profDiffArray("procs", pa, pb, threshold, top)
  var regions = profDiffArray("regions", ra, rb, threshold, top)
  var counts = initTable[string, int]()
  for arr in [procs, regions]:
    for r in arr:
      let s = jsonStr(r, "status")
      counts[s] = counts.getOrDefault(s) + 1
  result = newJObject()
  result["schema"] = %ProfDiffSchema
  result["a"] = %nameA
  result["b"] = %nameB
  result["thresholdPct"] = %threshold
  result["summary"] = %*{
    "regressed": counts.getOrDefault("regressed"),
    "improved": counts.getOrDefault("improved"),
    "new": counts.getOrDefault("new"),
    "gone": counts.getOrDefault("gone"),
    "unchanged": counts.getOrDefault("unchanged")
  }
  result["procs"] = procs
  result["regions"] = regions

proc profdiffMain*(argv: seq[string]): int =
  var aPath, bPath, outPath = ""
  var top = 20
  var threshold = 5.0
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn profdiff a.json b.json [--top=N] [--threshold=PCT] [--out=FILE]"
      return 0
    elif a == "--top" and i + 1 < argv.len:
      inc i; top = parseInt(argv[i])
    elif a.startsWith("--top="):
      top = parseInt(a["--top=".len .. ^1])
    elif a == "--threshold" and i + 1 < argv.len:
      inc i; threshold = parseFloat(argv[i])
    elif a.startsWith("--threshold="):
      threshold = parseFloat(a["--threshold=".len .. ^1])
    elif a == "--out" and i + 1 < argv.len:
      inc i; outPath = argv[i]
    elif a.startsWith("--out="):
      outPath = a["--out=".len .. ^1]
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг profdiff: " & a)
    elif aPath.len == 0:
      aPath = a
    elif bPath.len == 0:
      bPath = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент profdiff: " & a)
    inc i
  if aPath.len == 0 or bPath.len == 0:
    fail("E-CLI", "", 0, 0, "cvn profdiff: нужны два файла профилей",
         "пример: cvn profdiff build/cvn-prof-1.base.json build/cvn-prof-1.load.json")
  let a = readArtifact(aPath)
  let b = readArtifact(bPath)
  if jsonStr(a, "schema") != "cvn-prof-1" or jsonStr(b, "schema") != "cvn-prof-1":
    fail("E-CLI", "", 0, 0, "cvn profdiff: ожидаются профили схемы cvn-prof-1")
  let doc = profdiffDoc(a, b, aPath, bPath, top, threshold)
  if outPath.len > 0:
    let dir = parentDir(outPath)
    if dir.len > 0 and not dirExists(dir):
      createDir(dir)
    writeFile(outPath, pretty(doc) & "\n")
  stdout.writeLine($doc)
  stderr.writeLine("cvn profdiff: regressed=" &
                   $doc["summary"]["regressed"].getInt &
                   " improved=" & $doc["summary"]["improved"].getInt &
                   " new=" & $doc["summary"]["new"].getInt &
                   " gone=" & $doc["summary"]["gone"].getInt)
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
    suggestionEn: string
    action: string

proc addHyp(hs: var seq[Hyp]; id, severity, title: string;
            evidence: JsonNode; site, suggestion: string;
            action = ""; suggestionEn = "") =
  hs.add Hyp(id: id, severity: severity, title: title, evidence: evidence,
             site: site, suggestion: suggestion, action: action,
             suggestionEn: suggestionEn)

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

proc loadRules(dir: string): JsonNode =
  for p in [dir / "analyze.rules.json", "analyze.rules.json"]:
    if fileExists(p):
      try:
        return parseFile(p)
      except CatchableError:
        return nil
  nil

proc ruleObj(rules: JsonNode; id: string): JsonNode =
  if not rules.isNil and rules.kind == JObject and rules.hasKey("rules") and
     rules["rules"].kind == JObject and rules["rules"].hasKey(id):
    return rules["rules"][id]
  nil

proc ruleNum(rules: JsonNode; id, key: string; dflt: float): float =
  let r = ruleObj(rules, id)
  if not r.isNil and r.kind == JObject and r.hasKey(key) and
     r[key].kind in {JInt, JFloat}:
    return r[key].getFloat
  dflt

proc ruleEnabled(rules: JsonNode; id: string): bool =
  let r = ruleObj(rules, id)
  if not r.isNil and r.kind == JObject and r.hasKey("enabled") and
     r["enabled"].kind == JBool:
    return r["enabled"].getBool
  true

proc analyzeDir(dir: string): JsonNode =
  var hyps: seq[Hyp]
  var artifacts: seq[string]
  let rules = loadRules(dir)
  let memFiles = sortedFiles(dir, "cvn-mem-1*.json")
  let sampleFiles = sortedFiles(dir, "cvn-sample-1*.json")
  let profFiles = sortedFiles(dir, "cvn-prof-1*.json")
  let statsFiles = sortedFiles(dir, "cvn-stats*.json")
  let diffFiles = sortedFiles(dir, "cvn-mem-diff-1*.json")
  let profDiffFiles = sortedFiles(dir, "cvn-prof-diff-1*.json")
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
  # Снимок exit — финальная точка для ручного memdiff, но не фаза нагрузки:
  # автодиф строим по снимкам фаз (T0/T1/...), иначе финальный ноль после
  # destroy аллокатора маскирует рост.
  var phaseSnaps: seq[JsonNode]
  for m in memSnaps:
    if jsonStr(m, "label") != "exit":
      phaseSnaps.add m
  if phaseSnaps.len < 2:
    phaseSnaps = memSnaps
  if diffs.len == 0 and phaseSnaps.len >= 2:
    var sorted = phaseSnaps
    sorted.sort(proc(x, y: JsonNode): int = cmp(parseTs(jsonStr(x, "ts")),
                                                parseTs(jsonStr(y, "ts"))))
    let a = sorted[0]
    let b = sorted[^1]
    diffs.add memdiffDoc(a, b, jsonStr(a, "label"), jsonStr(b, "label"), 20)
  for d in diffs:
    if d.kind == JObject and d.hasKey("growth"):
      for g in d["growth"]:
        let db = jsonInt(g, "deltaBytes")
        if db >= int64(ruleNum(rules, "mem-growth", "minDeltaBytes", 1.0)):
          addHyp(hyps, "mem-growth", "high",
                 "Живая память растёт на сайте " & jsonStr(g, "where"),
                 %*{"deltaBytes": db, "deltaCount": jsonInt(g, "deltaCount"),
                    "bytesPerSec": g["bytesPerSec"], "tag": jsonStr(g, "tag")},
                 jsonStr(g, "where"),
                 "Блоки типа " & jsonStr(g, "tag") &
                 " не освобождаются: проверить defer/errdefer или передать арена-аллокатор запроса",
                 "use-arena-or-defer",
                 "Blocks of type " & jsonStr(g, "tag") &
                 " are never freed: check defer/errdefer or route the request through an arena allocator")

  # 2) memory: small allocations по последнему снимку фазы.
  var latestMem: JsonNode = nil
  var latestCandidates = phaseSnaps
  if latestCandidates.len == 0:
    latestCandidates = memSnaps
  for m in latestCandidates:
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
        if cnt > 0 and by >= 0 and
           float(by) / float(cnt) < ruleNum(rules, "small-allocs", "maxAvgBytes", 64.0):
          smallCount += int(cnt)
          smallBytes += float(by)
    if smallCount >= int(ruleNum(rules, "small-allocs", "minBlocks", 64.0)):
      addHyp(hyps, "small-allocs", "low",
             "Много живых блоков менее 64 байт: " & $smallCount,
             %*{"smallBlocks": smallCount, "smallBytes": smallBytes},
             "", "Заменить мелкие аллокации на арену или пул объектов",
             "use-arena-or-pool",
             "Replace many small allocations with an arena or an object pool")
    if latestMem.hasKey("bySizeClass") and latestMem["bySizeClass"].kind == JArray:
      for sc in latestMem["bySizeClass"]:
        let cls = jsonStr(sc, "class")
        let cnt = jsonInt(sc, "count")
        if cls in ["16", "32", "64"] and cnt >= 64:
          addHyp(hyps, "size-class-waste", "low",
                 "Класс " & cls & " байт: " & $cnt & " блоков тега " &
                   jsonStr(sc, "tag"),
                 %*{"class": cls, "count": cnt, "bytes": jsonInt(sc, "bytes"),
                    "tag": jsonStr(sc, "tag")},
                 "",
                 "Много мелких блоков одного класса: заменить аллокации ареной или пулом",
                 "use-arena-or-pool",
                 "Many small blocks of one class: replace allocations with an arena or a pool")
          break
    if latestMem.hasKey("series") and latestMem["series"].kind == JArray and
       latestMem["series"].len >= 2:
      let s0 = latestMem["series"][0]
      let s1 = latestMem["series"][^1]
      let b0 = jsonInt(s0, "liveBytes")
      let b1 = jsonInt(s1, "liveBytes")
      if b1 > b0:
        let spanMs = jsonInt(s1, "tMs") - jsonInt(s0, "tMs")
        let rate = if spanMs > 0: float(b1 - b0) * 1000.0 / float(spanMs)
                   else: 0.0
        addHyp(hyps, "mem-growth-rate", "medium",
               "Устойчивый рост памяти по временному ряду",
               %*{"startLiveBytes": b0, "endLiveBytes": b1,
                  "growthBytes": b1 - b0, "spanMs": spanMs,
                  "bytesPerSec": rate},
               "",
               "Проверить фазы с устойчивым ростом: defer/errdefer или арена на запрос",
               "use-arena-or-defer",
               "Check phases with steady growth: defer/errdefer or a per-request arena")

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
      if selfPct >= ruleNum(rules, "hot-proc-self", "minSelfPct", 10.0):
        let site = jsonStr(h, "file") & ":" & $jsonInt(h, "line")
        addHyp(hyps, "hot-proc-self",
               if selfPct >= ruleNum(rules, "hot-proc-self", "highSelfPct", 25.0):
                 "high" else: "medium",
               "Горячая процедура " & jsonStr(h, "name") & ": " & $selfPct & "% self",
               %*{"selfPct": selfPct, "totalPct": jsonFloat(h, "totalPct"),
                  "samples": jsonInt(sample, "samples")},
               site,
               "Начать оптимизацию с процедуры " & jsonStr(h, "name") &
               " (переиспользование буфера или алгоритм)",
               "optimize-hot-proc",
               "Start with procedure " & jsonStr(h, "name") &
               " (buffer reuse or algorithm)")

  # 4) prof: container procedure (inclusive >> exclusive).
  for p in profFiles:
    artifacts.add extractFilename(p)
    let pr = readArtifact(p)
    if pr.kind == JObject and pr.hasKey("top"):
      for t in pr["top"]:
        let incl = jsonInt(t, "inclusive")
        let excl = jsonInt(t, "exclusive")
        if incl > 0 and
           float(excl) * ruleNum(rules, "hot-proc-container", "ratio", 3.0) <
             float(incl) and incl > excl:
          addHyp(hyps, "hot-proc-container", "medium",
                 "Время уплывает в вызываемые: " & jsonStr(t, "name"),
                 %*{"inclusive": incl, "exclusive": excl},
                 jsonStr(t, "file") & ":" & $jsonInt(t, "line"),
                 "Смотреть дерево вызовов процедуры " & jsonStr(t, "name"),
                 "inspect-calltree",
                 "Inspect the call tree of procedure " & jsonStr(t, "name"))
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
                   %*{"hypotheses": id}, "", "Проверить размер пула и миграцию задач",
                   "tune-pool", "Check pool size and work migration")
          else:
            let act = if id == "fd-conflicts": "coalesce-fd-wait"
                      else: "inspect-watchdog"
            let actEn = if id == "fd-conflicts":
                          "Coalesce waits on the same descriptor into one event loop"
                        else: "Inspect cvn-report.json (reason watchdog) and the fibers field"
            addHyp(hyps, id, "medium", jsonStr(h, "text"),
                   %*{"hypotheses": id}, "",
                   if id == "fd-conflicts":
                     "Свести ожидания одного дескриптора в один event loop"
                   else: "Смотреть cvn-report.json (reason watchdog) и поле fibers",
                   act, actEn)
    if h_has_alloc_hot(st):
      for site in st["hotAllocations"]:
        let cnt = jsonInt(site, "count")
        if cnt >= jsonInt(%*{"v": ruleNum(rules, "alloc-in-loop", "minCount", 100.0)}, "v"):
          addHyp(hyps, "alloc-in-loop", "medium",
                 "Аллокация в цикле: " & jsonStr(site, "site"),
                 %*{"count": cnt, "bytes": jsonInt(site, "bytes"),
                    "tag": jsonStr(site, "tag")},
                  jsonStr(site, "site"),
                  "Вынести аллокацию из цикла, переиспользовать буфер или арену",
                  "hoist-allocation",
                  "Hoist the allocation out of the loop, reuse a buffer or use an arena")
  if not stats.isNil and stats.hasKey("counters"):
    let c = stats["counters"]
    let sw = jsonInt(c, "contextSwitches")
    let done = jsonInt(c, "tasksDone")
    let ioPolls = jsonInt(c, "ioPolls")
    let fdWaits = jsonInt(c, "fdWaits")
    let loopRounds = jsonInt(c, "loopRounds")
    if done > 0 and
       float(sw) > float(done) *
         ruleNum(rules, "fine-grain-tasks", "switchRatio", 10.0):
      addHyp(hyps, "fine-grain-tasks", "medium",
             "Переключений много выше выполненных задач",
             %*{"contextSwitches": sw, "tasksDone": done}, "",
             "Слишком мелкое зерно spawn: укрупнить задачи",
             "coarsen-tasks",
             "spawn granularity is too fine: coarsen tasks")
    if fdWaits > 0 and
       float(ioPolls) > float(fdWaits) *
         ruleNum(rules, "busy-loop", "pollRatio", 10.0) and loopRounds > done:
      addHyp(hyps, "busy-loop", "medium", "Активное ожидание вместо await/fd",
             %*{"ioPolls": ioPolls, "fdWaits": fdWaits, "loopRounds": loopRounds,
                "tasksDone": done}, "", "Перевести ожидание на await/fd",
             "replace-polling-with-await",
             "Replace busy polling with await/fd")

  # 5b) perf-regression по profdiff (время процедур/регионов).
  for p in profDiffFiles:
    artifacts.add extractFilename(p)
    let pd = readArtifact(p)
    if pd.kind == JObject:
      for arrField in ["procs", "regions"]:
        if not pd.hasKey(arrField) or pd[arrField].kind != JArray:
          continue
        for it in pd[arrField]:
          if jsonStr(it, "status") != "regressed":
            continue
          let de = jsonInt(it, "deltaExclusive")
          let pct = jsonFloat(it, "exclusivePct")
          if pct < ruleNum(rules, "perf-regression", "minDeltaPct", 5.0):
            continue
          let nm = jsonStr(it, "name")
          let site = if jsonStr(it, "file").len > 0:
                       jsonStr(it, "file") & ":" & $jsonInt(it, "line")
                     else: ""
          addHyp(hyps, "perf-regression", if pct >= 20.0: "high" else: "medium",
                 "Регрессия времени: " & nm & " +" & $pct & "%",
                 %*{"deltaExclusive": de, "deltaPct": pct,
                    "exclusiveB": jsonInt(it, "exclusiveB"),
                    "callsB": jsonInt(it, "callsB"), "kind": arrField},
                 site,
                 "Сравнить профили profdiff и локализовать изменение в " & nm,
                 "bisect-regression",
                 "Compare profdiff profiles and localize the change in " & nm)

  # 5c) history: тенденция памяти между прогонами.
  for hp in [dir / "cvn-history.jsonl", "cvn-history.jsonl"]:
    if not fileExists(hp):
      continue
    try:
      var objs: seq[int64]
      for ln in readFile(hp).splitLines():
        let s = ln.strip()
        if s.len == 0:
          continue
        let o = parseJson(s)
        if o.kind == JObject and o.hasKey("memory") and
           o["memory"].kind == JObject and o["memory"].hasKey("liveBytes"):
          objs.add jsonInt(o["memory"], "liveBytes")
      if objs.len >= 2 and objs[^1] > objs[^2]:
        addHyp(hyps, "history-trend", "low",
               "Память растёт от прогона к прогону: " & $objs[^2] & " -> " &
                 $objs[^1],
               %*{"previous": objs[^2], "last": objs[^1],
                  "entries": objs.len},
               "",
               "Сравнить прогоны в cvn-history.jsonl и проверить defer/арену",
               "use-arena-or-defer",
               "Compare runs in cvn-history.jsonl and check defer/arena")
    except CatchableError:
      discard
    break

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
        elif bd.hasKey("threshold"): jsonFloat(bd, "threshold", 5.0)
        else: ruleNum(rules, "bench-regression", "thresholdPct", 5.0)
      if delta > thr:
        var ev = %*{"deltaPct": delta, "threshold": thr}
        let js = journalSummary(dir)
        if js.kind == JObject:
          ev["journal"] = js
        addHyp(hyps, "bench-regression", "high",
               "Регрессия производительности: " & $delta & "% выше порога " & $thr & "%",
               ev, "",
               "Связать с журналом сборки cvn-journal.jsonl",
               "bisect-regression",
               "Correlate the regression with the build journal cvn-journal.jsonl")

  var harr = newJArray()
  for h in hyps:
    if not ruleEnabled(rules, h.id):
      continue
    var sev = h.severity
    var act = h.action
    let ro = ruleObj(rules, h.id)
    if not ro.isNil and ro.kind == JObject:
      if ro.hasKey("severity") and ro["severity"].kind == JString:
        sev = ro["severity"].getStr
      if ro.hasKey("action") and ro["action"].kind == JString:
        act = ro["action"].getStr
    var o = newJObject()
    o["id"] = %h.id
    o["severity"] = %sev
    o["title"] = %h.title
    o["evidence"] = h.evidence
    o["site"] = %h.site
    o["suggestion"] = %h.suggestion
    o["suggestionEn"] = %h.suggestionEn
    o["action"] = %act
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

# ------------------------------------------------------- optimize-report ---

const OptSchema* = "cvn-opt-1"

proc optKind(id: string): string =
  case id
  of "mem-growth", "mem-growth-rate", "small-allocs", "size-class-waste",
     "alloc-in-loop": "alloc"
  of "hot-proc-self", "hot-proc-container", "perf-regression",
     "bench-regression": "cpu"
  of "exec-imbalance", "fd-conflicts", "fine-grain-tasks", "busy-loop",
     "watchdog-hits": "scheduler"
  else:
    if "leak" in id: "leak" else: "cpu"

proc optimizeReportDoc(dir: string): JsonNode =
  let analysis = analyzeDir(dir)
  var rows: seq[tuple[score: int; node: JsonNode]]
  for h in analysis["hypotheses"]:
    let id = jsonStr(h, "id")
    let sev = jsonStr(h, "severity")
    var score = if sev == "high": 60 elif sev == "medium": 30 else: 10
    let ev = if h.hasKey("evidence"): h["evidence"] else: newJNull()
    if ev.kind == JObject:
      if jsonInt(ev, "deltaBytes") > 0:
        score += 5
      if jsonFloat(ev, "deltaPct", 0.0) >= 20.0:
        score += 5
    let site = jsonStr(h, "site")
    let target = if site.len > 0: site else: jsonStr(h, "title")
    var actions = newJArray()
    let act = jsonStr(h, "action")
    if act.len > 0:
      actions.add %act
    var t = newJObject()
    t["target"] = %target
    t["kind"] = %optKind(id)
    t["rule"] = %id
    t["title"] = %jsonStr(h, "title")
    t["evidence"] = ev
    t["expectedGain"] = %score
    t["confidence"] = %(if sev == "high": 0.8 elif sev == "medium": 0.6 else: 0.4)
    t["actions"] = actions
    rows.add((score, t))
  rows.sort(proc(x, y: tuple[score: int; node: JsonNode]): int =
    cmp(y.score, x.score))
  var targets = newJArray()
  for r in rows:
    targets.add r.node
  result = newJObject()
  result["schema"] = %OptSchema
  result["ts"] = %timestampUtc()
  result["dir"] = %dir
  result["count"] = %targets.len
  result["targets"] = targets

proc optimizeReportMain*(argv: seq[string]): int =
  var dir = ""
  var outPath = ""
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn optimize-report <каталог> [--out=FILE]"
      return 0
    elif a == "--out" and i + 1 < argv.len:
      inc i; outPath = argv[i]
    elif a.startsWith("--out="):
      outPath = a["--out=".len .. ^1]
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг optimize-report: " & a)
    elif dir.len == 0:
      dir = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент optimize-report: " & a)
    inc i
  if dir.len == 0:
    fail("E-CLI", "", 0, 0, "cvn optimize-report: не указан каталог артефактов")
  if not dirExists(dir):
    fail("E-CLI", dir, 0, 0, "каталог не найден: " & dir)
  let doc = optimizeReportDoc(dir)
  if outPath.len > 0:
    let parent = parentDir(outPath)
    if parent.len > 0 and not dirExists(parent):
      createDir(parent)
    writeFile(outPath, pretty(doc) & "\n")
  else:
    writeFile(dir / "cvn-opt-1.json", pretty(doc) & "\n")
  stdout.writeLine($doc)
  stderr.writeLine("cvn optimize-report: целей " & $doc["count"].getInt)
  return 0

# ----------------------------------------------------------------- verify ---

const VerifySchema* = "cvn-verify-1"

proc readOptionalJson(path: string): JsonNode =
  if not fileExists(path):
    return nil
  try:
    parseFile(path)
  except CatchableError:
    nil

proc latestFile(dir, pattern: string): string =
  var best = ""
  var bestTs = -1.0
  for p in walkFiles(dir / pattern):
    let t = getLastModificationTime(p).toUnixFloat
    if t > bestTs:
      bestTs = t
      best = p
  best

proc verifyDirDoc(baseDir, curDir: string; threshold: float): JsonNode =
  var timeStatus = "neutral"
  var timeDetail = newJObject()
  let bBench = readOptionalJson(baseDir / "cvn-bench.json")
  let cBench = readOptionalJson(curDir / "cvn-bench.json")
  if not bBench.isNil and not cBench.isNil and
     bBench.hasKey("median") and cBench.hasKey("median"):
    let bm = bBench["median"].getFloat
    let cm = cBench["median"].getFloat
    let dp = if bm > 0.0: (cm - bm) / bm * 100.0 else: 0.0
    timeDetail["baselineMedian"] = %bm
    timeDetail["currentMedian"] = %cm
    timeDetail["deltaPct"] = %dp
    timeDetail["source"] = %"bench"
    if dp > threshold: timeStatus = "regressed"
    elif dp < -threshold: timeStatus = "improved"
  else:
    let bp = latestFile(baseDir, "cvn-prof-1*.json")
    let cp = latestFile(curDir, "cvn-prof-1*.json")
    let bProf = if bp.len > 0: readOptionalJson(bp) else: nil
    let cProf = if cp.len > 0: readOptionalJson(cp) else: nil
    if not bProf.isNil and not cProf.isNil:
      var be, ce = 0.0
      for p in bProf["procs"]:
        be += float(jsonInt(p, "exclusive"))
      for p in cProf["procs"]:
        ce += float(jsonInt(p, "exclusive"))
      let dp = if be > 0.0: (ce - be) / be * 100.0 else: 0.0
      timeDetail["baselineExclusive"] = %be
      timeDetail["currentExclusive"] = %ce
      timeDetail["deltaPct"] = %dp
      timeDetail["source"] = %"prof"
      if dp > threshold: timeStatus = "regressed"
      elif dp < -threshold: timeStatus = "improved"

  var memStatus = "neutral"
  var memDetail = newJObject()
  proc memTotals(dir: string): tuple[peak, last: int64, found: bool] =
    result = (0, 0, false)
    var bestTs = -1.0
    var peak = 0
    var lastB = 0
    var lastTs = -1.0
    for p in walkFiles(dir / "cvn-mem-1*.json"):
      let doc = readOptionalJson(p)
      if doc.isNil or jsonStr(doc, "schema") != "cvn-mem-1":
        continue
      let ts = if doc.hasKey("ts"): parseTs(jsonStr(doc, "ts")) else: 0.0
      let lb = jsonInt(doc["totals"], "liveBytes")
      if ts > bestTs:
        bestTs = ts
      if lb > peak: peak = lb
      result.found = true
    for p in walkFiles(dir / "cvn-mem-1*.json"):
      let doc = readOptionalJson(p)
      if doc.isNil or jsonStr(doc, "schema") != "cvn-mem-1":
        continue
      let ts = if doc.hasKey("ts"): parseTs(jsonStr(doc, "ts")) else: 0.0
      if ts >= lastTs:
        lastTs = ts
        lastB = jsonInt(doc["totals"], "liveBytes")
    result.peak = peak
    result.last = lastB
  let bMem = memTotals(baseDir)
  let cMem = memTotals(curDir)
  if bMem.found and cMem.found:
    let dp = if bMem.peak > 0: float(cMem.peak - bMem.peak) / float(bMem.peak) * 100.0 else: 0.0
    memDetail["baselinePeakBytes"] = %bMem.peak
    memDetail["currentPeakBytes"] = %cMem.peak
    memDetail["baselineLastBytes"] = %bMem.last
    memDetail["currentLastBytes"] = %cMem.last
    memDetail["deltaPct"] = %dp
    if dp > threshold: memStatus = "regressed"
    elif dp < -threshold: memStatus = "improved"

  var allocStatus = "neutral"
  var allocDetail = newJObject()
  proc allocHot(dir: string): int64 =
    result = 0
    let st = readOptionalJson(dir / "cvn-stats.json")
    if not st.isNil and st.hasKey("hotAllocations") and
       st["hotAllocations"].kind == JArray:
      for it in st["hotAllocations"]:
        result += jsonInt(it, "count")
  let ba = allocHot(baseDir)
  let ca = allocHot(curDir)
  if ba > 0 or ca > 0:
    let dp = if ba > 0: float(ca - ba) / float(ba) * 100.0 else: 0.0
    allocDetail["baselineHotAllocs"] = %ba
    allocDetail["currentHotAllocs"] = %ca
    allocDetail["deltaPct"] = %dp
    if dp > threshold: allocStatus = "regressed"
    elif dp < -threshold: allocStatus = "improved"

  var overall = "neutral"
  for s in [timeStatus, memStatus, allocStatus]:
    if s == "regressed":
      overall = "regressed"
      break
  if overall == "neutral":
    for s in [timeStatus, memStatus, allocStatus]:
      if s == "improved":
        overall = "improved"
        break
  result = %*{
    "schema": VerifySchema,
    "ts": timestampUtc(),
    "baseline": baseDir,
    "current": curDir,
    "thresholdPct": threshold,
    "status": overall,
    "measurements": {
      "time": {"status": timeStatus, "detail": timeDetail},
      "memory": {"status": memStatus, "detail": memDetail},
      "allocations": {"status": allocStatus, "detail": allocDetail}
    }
  }

proc verifyMain*(argv: seq[string]): int =
  var baseDir, curDir, outPath = ""
  var threshold = 5.0
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a in ["-h", "--help"]:
      echo "Usage: cvn verify --baseline=<dir> --current=<dir> [--threshold=PCT] [--out=FILE]"
      return 0
    elif a == "--baseline" and i + 1 < argv.len:
      inc i; baseDir = argv[i]
    elif a.startsWith("--baseline="):
      baseDir = a["--baseline=".len .. ^1]
    elif a == "--current" and i + 1 < argv.len:
      inc i; curDir = argv[i]
    elif a.startsWith("--current="):
      curDir = a["--current=".len .. ^1]
    elif a == "--threshold" and i + 1 < argv.len:
      inc i; threshold = parseFloat(argv[i])
    elif a.startsWith("--threshold="):
      threshold = parseFloat(a["--threshold=".len .. ^1])
    elif a == "--out" and i + 1 < argv.len:
      inc i; outPath = argv[i]
    elif a.startsWith("--out="):
      outPath = a["--out=".len .. ^1]
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг verify: " & a)
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент verify: " & a)
    inc i
  if baseDir.len == 0 or curDir.len == 0:
    fail("E-CLI", "", 0, 0,
         "cvn verify: нужны --baseline=<dir> и --current=<dir>")
  if not dirExists(baseDir):
    fail("E-CLI", baseDir, 0, 0, "каталог baseline не найден: " & baseDir)
  if not dirExists(curDir):
    fail("E-CLI", curDir, 0, 0, "каталог current не найден: " & curDir)
  let doc = verifyDirDoc(baseDir, curDir, threshold)
  if outPath.len > 0:
    let parent = parentDir(outPath)
    if parent.len > 0 and not dirExists(parent):
      createDir(parent)
    writeFile(outPath, pretty(doc) & "\n")
  else:
    writeFile(curDir / "cvn-verify-1.json", pretty(doc) & "\n")
  stdout.writeLine($doc)
  stderr.writeLine("cvn verify: " & doc["status"].getStr)
  if doc["status"].getStr == "regressed":
    return 3
  return 0

# -------------------------------------------------------------- snapshot ---

proc snapshotFileName(kind, label: string): string =
  case kind
  of "mem":
    result = if label.len > 0: "cvn-mem-1." & label & ".json" else: "cvn-mem-1.json"
  of "prof":
    result = if label.len > 0: "cvn-prof-1." & label & ".json" else: "cvn-prof-1.json"
  of "sample":
    result = if label.len > 0: "cvn-sample-1." & label & ".json" else: "cvn-sample-1.json"
  of "stats":
    result = if label.len > 0: "cvn-stats-1." & label & ".json" else: "cvn-stats-1.json"
  else:
    result = ""

proc snapshotOne(pid, kind, label, dir: string; reset: bool; timeoutMs: int): string =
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
  let want = snapshotFileName(kind, label)
  let resultPath = dir / want
  try:
    if fileExists(resultPath):
      removeFile(resultPath)
    var obj = newJObject()
    obj["cmd"] = %kind
    obj["label"] = %label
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
  result = readFile(resultPath)

proc snapshotMain*(argv: seq[string]): int =
  ## cvn snapshot <pid> mem|prof|sample|stats|all [--label=имя]
  ## [--report-dir=DIR] [--reset] [--timeout=MS]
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
      echo "Usage: cvn snapshot <pid> mem|prof|sample|stats|all [--label=имя] [--report-dir=DIR] [--reset] [--timeout=MS]"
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
  if pid.len == 0 or kind.len == 0 or
     kind notin ["mem", "prof", "sample", "stats", "all"]:
    fail("E-CLI", "", 0, 0,
         "cvn snapshot: нужны <pid> и вид mem|prof|sample|stats|all")
  let dir = reportDir
  if not dirExists(dir):
    createDir(dir)
  if kind != "all":
    stdout.writeLine(snapshotOne(pid, kind, label, dir, reset, timeoutMs))
    return 0
  # all: последовательно mem, prof, sample, stats с общей меткой и манифестом
  var files = newJObject()
  var missing = newJArray()
  var lastErr = ""
  var ok = 0
  for k in ["mem", "prof", "sample", "stats"]:
    try:
      discard snapshotOne(pid, k, label, dir, if k == "prof": reset else: false,
                          timeoutMs)
      files[k] = %snapshotFileName(k, label)
      inc ok
    except CvnError as e:
      missing.add %k
      lastErr = e.msg
  if ok == 0:
    fail("E-TIMEOUT", dir, 0, 0,
         "снимок all не получил ни одного артефакта: " & lastErr,
         "проверьте, что процесс запущен с CVN_SNAPSHOT_ENABLE=1 и тот же CVN_REPORT_DIR")
  let manifest = %*{
    "schema": "cvn-snapshot-1",
    "ts": timestampUtc(),
    "pid": pid,
    "label": label,
    "dir": dir,
    "files": files,
    "missing": missing
  }
  let mname = if label.len > 0: "cvn-snapshot-1." & label & ".json"
              else: "cvn-snapshot-1.json"
  writeFile(dir / mname, pretty(manifest) & "\n")
  stdout.writeLine($manifest)
  return 0

# ------------------------------------------------------------- run observe ---

proc appendHistory*(kind, dir: string) =
  ## Дописывает строку в cvn-history.jsonl каталога проекта (текущий каталог).
  let histPath = "cvn-history.jsonl"
  var doc = %*{"schema": "cvn-history-1", "ts": timestampUtc(), "kind": kind,
               "dir": dir}
  let benchPath = dir / "cvn-bench.json"
  if fileExists(benchPath):
    try:
      let b = parseFile(benchPath)
      if b.kind == JObject and b.hasKey("median"):
        doc["benchMedian"] = b["median"]
    except CatchableError:
      discard
  var latestMem: JsonNode = nil
  var latestMemTs = -1.0
  for p in walkFiles(dir / "cvn-mem-1*.json"):
    try:
      let m = parseFile(p)
      if jsonStr(m, "schema") == "cvn-mem-1":
        let ts = parseTs(jsonStr(m, "ts"))
        if ts >= latestMemTs:
          latestMemTs = ts
          latestMem = m
    except CatchableError:
      discard
  if not latestMem.isNil and latestMem.hasKey("totals"):
    doc["memory"] = %*{
      "liveBytes": jsonInt(latestMem["totals"], "liveBytes"),
      "peakBytes": jsonInt(latestMem["totals"], "peakBytes"),
      "rssBytes": jsonInt(latestMem, "rssBytes")
    }
  var stats: JsonNode = nil
  for p in walkFiles(dir / "cvn-stats*.json"):
    try:
      let st = parseFile(p)
      if st.kind == JObject and st.hasKey("counters"):
        stats = st
    except CatchableError:
      discard
  if not stats.isNil:
    let c = stats["counters"]
    var co = newJObject()
    for k in ["contextSwitches", "tasksDone", "fdConflicts", "steals",
              "watchdogHits"]:
      if c.hasKey(k):
        co[k] = c[k]
    doc["counters"] = co
  var profPath = ""
  var profTs = -1.0
  for p in walkFiles(dir / "cvn-prof-1*.json"):
    try:
      let pr = parseFile(p)
      let ts = parseTs(jsonStr(pr, "ts"))
      if ts >= profTs:
        profTs = ts
        profPath = p
    except CatchableError:
      discard
  if profPath.len > 0:
    try:
      let pr = parseFile(profPath)
      if pr.kind == JObject and pr.hasKey("top"):
        var tops = newJArray()
        var n = 0
        for t in pr["top"]:
          if n >= 5: break
          tops.add %*{"name": jsonStr(t, "name"),
                      "exclusive": jsonInt(t, "exclusive")}
          inc n
        doc["topProcs"] = tops
    except CatchableError:
      discard
  try:
    let exists = fileExists(histPath)
    var f = open(histPath, fmAppend)
    if not exists:
      f.writeLine("{\"schema\":\"cvn-history-1\"}")
    f.writeLine($doc)
    f.close()
  except CatchableError:
    discard

proc makeRunDir(): string =
  let stamp = now().format("yyyyMMdd-HHmmss")
  var k = 0
  while true:
    let d = "build" / ("run-" & stamp & (if k > 0: "-" & $k else: ""))
    if not dirExists(d):
      createDir(d)
      return d
    inc k

proc writeJsonFile(path: string; node: JsonNode) =
  let dir = parentDir(path)
  if dir.len > 0 and not dirExists(dir):
    createDir(dir)
  writeFile(path, $node & "\n")

proc runDescriptor(pid: int; entry, exeAbs, reportDir: string): JsonNode =
  %*{
    "schema": "cvn-run-1",
    "pid": pid,
    "artifactDir": reportDir,
    "cmdFile": reportDir / "cvnctl.json",
    "pidFile": reportDir / "cvn-pid.txt",
    "resultFile": reportDir / "cvn-run-result.json",
    "binary": exeAbs,
    "entry": entry,
    "env": {
      "CVN_REPORT_DIR": reportDir,
      "CVN_SNAPSHOT_ENABLE": "1",
      "CVN_PROF": "1",
      "CVN_STATS": "json",
      "CVN_SAMPLE": "1",
      "CVN_TRACE": "1"
    },
    "startedTs": timestampUtc()
  }

proc emitRunDescriptor(desc: JsonNode; opts: BuildOptions) =
  if opts.jsonOut.len > 0:
    writeJsonFile(opts.jsonOut, desc)
  else:
    stdout.writeLine($desc)

proc spawnRunWaiter(pid: int; resultPath: string) =
  ## Отдельный процесс cvn _wait-run; не закрываем дескриптор процесса:
  ## Nim close(p) убивает незавершённый процесс.
  try:
    discard startProcess(getAppFilename(),
                         args = @["_wait-run", $pid, resultPath],
                         options = {poParentStreams})
  except CatchableError:
    discard

proc runObserveMain*(opts: BuildOptions; progArgs: seq[string]): int =
  ## Реализация cvn run --observe: согласованный набор переменных, снимки по
  ## фазам/меткам, --json — неблокирующий запуск с дескриптором cvn-run-1,
  ## --wait — дождаться завершения, --report-dir — изолированный каталог.
  var entry = opts.entry
  if entry.len == 0:
    fail("E-CLI", "", 0, 0, "не указан входной файл для run --observe")
  var base = opts
  base.outFile = if opts.outFile.len > 0: opts.outFile
                else: "build" / extractFilename(entry).changeFileExt("")
  let exe = build(base)
  let exeAbs = absolutePath(exe)
  var reportDir: string
  if opts.reportDir.len > 0:
    reportDir = absolutePath(opts.reportDir)
    if not dirExists(reportDir):
      createDir(reportDir)
  elif opts.runJson:
    reportDir = absolutePath(makeRunDir())
  else:
    reportDir =
      if getEnv("CVN_REPORT_DIR").len > 0: getEnv("CVN_REPORT_DIR")
      else: "build"
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  env["CVN_SNAPSHOT_ENABLE"] = "1"
  env["CVN_PROF"] = "1"
  env["CVN_STATS"] = "json"
  env["CVN_SAMPLE"] = "1"
  env["CVN_TRACE"] = "1"
  env["CVN_REPORT_DIR"] = reportDir
  if opts.observeMem.len > 0:
    env["CVN_SNAPSHOT_PHASES"] = opts.observeMem
  let p = startProcess(exeAbs, args = progArgs,
                       options = {poParentStreams, poUsePath}, env = env)
  let pid = p.processID
  if opts.runJson:
    let pidPath = reportDir / "cvn-pid.txt"
    var waited = 0
    while not fileExists(pidPath) and waited < 3000:
      sleep(20)
      waited += 20
    emitRunDescriptor(runDescriptor(pid, entry, exeAbs, reportDir), opts)
    spawnRunWaiter(pid, reportDir / "cvn-run-result.json")
  if opts.runJson and not opts.runWait:
    return 0
  let code = p.waitForExit()
  p.close()
  appendHistory("observe", reportDir)
  if opts.analyzeObserve:
    try:
      let doc = analyzeDir(reportDir)
      writeFile(reportDir / "cvn-analysis-1.json", pretty(doc) & "\n")
      stdout.writeLine($doc)
      stderr.writeLine("cvn run --observe: гипотез " & $doc["hypotheses"].len)
    except CatchableError as e:
      stderr.writeLine("cvn run --observe: analyze: " & e.msg)
  return code

proc waitRunMain*(argv: seq[string]): int =
  ## Служебная команда cvn _wait-run <pid> <result.json>: ждёт завершения
  ## запущенного run --json процесса и пишет cvn-run-result-1.
  if argv.len < 3:
    stderr.writeLine("cvn _wait-run <pid> <result.json>")
    return 64
  var pid = 0
  try:
    pid = parseInt(argv[1])
  except CatchableError:
    return 64
  let outPath = argv[2]
  let code = waitPidExit(pid)
  var doc = %*{
    "schema": "cvn-run-result-1",
    "pid": pid,
    "ts": timestampUtc()
  }
  doc["exitCode"] = if code >= 0: %code else: newJNull()
  try:
    let dir = parentDir(outPath)
    if dir.len > 0 and not dirExists(dir):
      createDir(dir)
    writeFile(outPath, $doc & "\n")
    appendHistory("observe", parentDir(outPath))
  except CatchableError as e:
    stderr.writeLine("cvn _wait-run: " & e.msg)
  return 0
