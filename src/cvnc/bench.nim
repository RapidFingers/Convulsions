## Единый раннер бенчмарков: cvn bench <каталог> [--baseline <results.json>]
## [--threshold=5] [--runs=N] [--warmup=N] [--workers=N] [--out=FILE].
##
## Замер по протоколу docs/native/measurement.md: фиксация окружения (ОС, ядра,
## воркеры, версия cvn, время), прогрев (не учитывается), затем N прогонов с
## замером времени по монотонным часам; медиана и выбросы (правило MAD:
## |x - медиана| > 3 * 1.4826 * MAD, при MAD = 0 — правило IQR 1.5).
## Результат — cvn-bench.json (схема cvn-bench-1); с --baseline печатается и
## пишется diff-отчёт (cvn-bench-diff-1): регрессия выше порога — код 3.

import std/[os, osproc, streams, strutils, json, times, monotimes, math,
            algorithm]
import options, diag

type
  BenchOptions* = object
    dir*: string
    baseline*: string
    threshold*: float
    runs*: int
    warmup*: int
    workers*: int
    outPath*: string
    quiet*: bool
    verbose*: bool

const BenchSchema* = "cvn-bench-1"
const BenchDiffSchema* = "cvn-bench-diff-1"

proc benchUsage() =
  echo """  cvn bench <каталог> [--baseline <prev results.json>] [--threshold=5]
            [--runs=7] [--warmup=2] [--workers=N] [--out=FILE] [-q|--verbose]

Собирает <каталог>/<имя каталога>.conv в release, греет программу warmup раз
и меряет runs прогонов (мс, монотонные часы). Пишет cvn-bench.json (схема
cvn-bench-1) в каталог бенчмарка или --out. С --baseline сравнивает медиану с
прошлым результатом: регрессия выше --threshold процентов — код выхода 3."""

proc parseThreshold(raw: string): float =
  try:
    result = parseFloat(raw.strip())
  except ValueError:
    fail("E-CLI", "", 0, 0, "некорректный --threshold: " & raw)
  if result.isNaN or result < 0:
    fail("E-CLI", "", 0, 0, "--threshold должен быть неотрицательным числом")

proc parsePosInt(flag, raw: string): int =
  try:
    result = parseInt(raw.strip())
  except ValueError:
    fail("E-CLI", "", 0, 0, "некорректное значение " & flag & ": " & raw)
  if result < 1:
    fail("E-CLI", "", 0, 0, flag & " должен быть >= 1")

proc parseNonNegInt(flag, raw: string): int =
  try:
    result = parseInt(raw.strip())
  except ValueError:
    fail("E-CLI", "", 0, 0, "некорректное значение " & flag & ": " & raw)
  if result < 0:
    fail("E-CLI", "", 0, 0, flag & " должен быть >= 0")

proc parseBench(argv: seq[string]): BenchOptions =
  result.runs = 7
  result.warmup = 2
  result.workers = 4
  result.threshold = 5.0
  result.quiet = false
  result.verbose = false
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a == "--baseline":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --baseline требует значения")
      inc i
      result.baseline = argv[i]
    elif a.startsWith("--baseline="):
      result.baseline = a["--baseline=".len .. ^1]
    elif a == "--threshold":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --threshold требует значения")
      inc i
      result.threshold = parseThreshold(argv[i])
    elif a.startsWith("--threshold="):
      result.threshold = parseThreshold(a["--threshold=".len .. ^1])
    elif a == "--runs":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --runs требует значения")
      inc i
      result.runs = parsePosInt(a, argv[i])
    elif a.startsWith("--runs="):
      result.runs = parsePosInt(a, a["--runs=".len .. ^1])
    elif a == "--warmup":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --warmup требует значения")
      inc i
      result.warmup = parseNonNegInt(a, argv[i])
    elif a.startsWith("--warmup="):
      result.warmup = parseNonNegInt(a, a["--warmup=".len .. ^1])
    elif a == "--workers":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --workers требует значения")
      inc i
      result.workers = parsePosInt(a, argv[i])
    elif a.startsWith("--workers="):
      result.workers = parsePosInt(a, a["--workers=".len .. ^1])
    elif a == "--out":
      if i + 1 >= argv.len:
        fail("E-CLI", "", 0, 0, "флаг --out требует значения")
      inc i
      result.outPath = argv[i]
    elif a.startsWith("--out="):
      result.outPath = a["--out=".len .. ^1]
    elif a == "-q" or a == "--quiet":
      result.quiet = true
    elif a == "--verbose":
      result.verbose = true
    elif a in ["-h", "--help"]:
      benchUsage()
      quit(0)
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг bench: " & a)
    elif result.dir.len == 0:
      result.dir = a
    else:
      fail("E-CLI", "", 0, 0, "лишний аргумент bench: " & a)
    inc i
  if result.dir.len == 0:
    fail("E-CLI", "", 0, 0, "cvn bench: не указан каталог бенчмарка",
         "укажите каталог с <имя>.conv, например: cvn bench bench/fiber_spawn")
  if result.baseline.len > 0 and result.threshold < 0:
    fail("E-CLI", "", 0, 0, "--threshold не может быть отрицательным")

proc findBenchEntry(dir: string): string =
  ## Вход бенчмарка: <каталог>/<имя каталога>.conv, иначе единственный .conv.
  let clean = dir.strip(chars = {'/', '\\'})
  let base = extractFilename(clean)
  let direct = dir / (base & ".conv")
  if fileExists(direct):
    return direct
  var found: seq[string]
  for f in walkFiles(dir / "*.conv"):
    found.add f
  if found.len == 1:
    return found[0]
  if found.len == 0:
    fail("E-CLI", "", 0, 0,
         "в каталоге бенчмарка нет .conv: " & dir,
         "положите <имя каталога>.conv рядом или укажите другой каталог")
  fail("E-CLI", "", 0, 0,
       "в каталоге бенчмарка несколько .conv: " & dir,
       "раннер берёт <имя каталога>.conv; переименуйте входной файл")

proc benchMedian(xs: seq[float]): float =
  if xs.len == 0:
    return 0.0
  var s = xs
  s.sort()
  let n = s.len
  if n mod 2 == 1:
    return s[n div 2]
  return (s[n div 2 - 1] + s[n div 2]) / 2.0

proc benchMad(xs: seq[float]; med: float): float =
  ## Median absolute deviation (без масштаба 1.4826).
  var d: seq[float]
  for x in xs:
    d.add abs(x - med)
  benchMedian(d)

proc benchOutliers(xs: seq[float]; med, mad: float): tuple[vals: seq[float],
                                                           rule: string] =
  ## Выбросы: правило MAD (3 * 1.4826 * MAD); при MAD = 0 — правило Тьюки
  ## (за границами Q1 - 1.5*IQR .. Q3 + 1.5*IQR).
  if xs.len < 3:
    return
  if mad > 0.0:
    result.rule = "mad3"
    let thr = 3.0 * 1.4826 * mad
    for x in xs:
      if abs(x - med) > thr:
        result.vals.add x
    return
  result.rule = "iqr"
  var s = xs
  s.sort()
  let n = s.len
  let q1 = s[n div 4]
  let q3 = s[(3 * n) div 4]
  let iqr = q3 - q1
  if iqr <= 0.0:
    return
  let lo = q1 - 1.5 * iqr
  let hi = q3 + 1.5 * iqr
  for x in xs:
    if x < lo or x > hi:
      result.vals.add x

proc probeExe(entry: string; outDir: string): string =
  let dir = parentDir(entry)
  let base = extractFilename(entry)
  let name = if base.endsWith(".conv"): base[0 ..< base.len - 5] else: base
  let exeName = name & (when defined(windows): ".exe" else: "")
  result = dir / outDir / exeName

proc benchBuild(entry, exe: string; workers: int): bool =
  let cvnExe = getAppFilename()
  let exeDir = parentDir(exe)
  if not dirExists(exeDir):
    createDir(exeDir)
  let args = @["build", entry, "-o", exe, "--release",
               "--fiber-workers=" & $workers, "--quiet"]
  let cmd = quoteShellCommand(@[cvnExe] & args)
  let r = execCmdEx(cmd, options = {poStdErrToStdOut})
  if r.exitCode != 0:
    stderr.writeLine("cvn bench: сборка не удалась (код " & $r.exitCode & "):")
    stderr.writeLine(r.output.strip())
    return false
  if not fileExists(exe):
    stderr.writeLine("cvn bench: после сборки нет файла " & exe)
    return false
  result = true

proc runOnce(exe, workDir: string): tuple[code: int, output: string,
                                          ms: float] =
  let t0 = getMonoTime()
  let p = startProcess(exe, workingDir = workDir, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  let us = inMicroseconds(getMonoTime() - t0).float
  result.code = code
  result.output = output
  result.ms = us / 1000.0

proc benchMain*(argv: seq[string]): int =
  let o = parseBench(argv)
  if not dirExists(o.dir):
    fail("E-CLI", "", 0, 0, "каталог бенчмарка не найден: " & o.dir)
  let entry = findBenchEntry(o.dir)
  let name = extractFilename(entry)
  let benchName = if name.endsWith(".conv"): name[0 ..< name.len - 5] else: name
  let exe = probeExe(entry, "build")
  if o.verbose:
    echo "cvn bench: сборка ", entry, " -> ", exe
  if not benchBuild(entry, exe, o.workers):
    return 1
  # Прогрев: результат не учитывается, но ошибка прогона — ошибка бенчмарка.
  for i in 0 ..< o.warmup:
    let r = runOnce(exe, parentDir(entry))
    if r.code != 0:
      stderr.writeLine("cvn bench: прогрев завершился с кодом " & $r.code)
      return 1
  var samples: seq[float]
  for i in 0 ..< o.runs:
    let r = runOnce(exe, parentDir(entry))
    if r.code != 0:
      stderr.writeLine("cvn bench: прогон завершился с кодом " & $r.code)
      return 1
    samples.add r.ms
  let med = benchMedian(samples)
  let mad = benchMad(samples, med)
  let outs = benchOutliers(samples, med, mad)
  var sum = 0.0
  var mn = samples[0]
  var mx = samples[0]
  for x in samples:
    sum += x
    if x < mn: mn = x
    if x > mx: mx = x
  let mean = sum / float(samples.len)
  var sj = newJArray()
  for x in samples:
    sj.add %x
  var oj = newJArray()
  for x in outs.vals:
    oj.add %x
  let doc = %*{
    "schema": BenchSchema,
    "bench": benchName,
    "entry": entry,
    "environment": {
      "os": hostOS & " " & hostCPU,
      "logicalCores": countProcessors(),
      "workers": o.workers,
      "convVersion": "cvn " & CvnVersion,
      "date": now().format("yyyy-MM-dd'T'HH:mm:sszzz")
    },
    "parameters": {
      "runs": o.runs,
      "warmup": o.warmup,
      "workers": o.workers,
      "release": true
    },
    "unit": "ms",
    "samples": sj,
    "median": %med,
    "mean": %mean,
    "min": %mn,
    "max": %mx,
    "mad": %mad,
    "outliers": oj,
    "outlierRule": outs.rule
  }
  let outPath = if o.outPath.len > 0: o.outPath else: o.dir / "cvn-bench.json"
  let outDir = parentDir(outPath)
  if outDir.len > 0 and not dirExists(outDir):
    createDir(outDir)
  writeFile(outPath, pretty(doc, 2) & "\n")
  if not o.quiet:
    var msg = "cvn bench: " & benchName & " — медиана " &
              formatFloat(med, ffDecimal, 2) & " ms"
    if outs.vals.len > 0:
      msg.add " (выбросов: " & $outs.vals.len & ", правило " & outs.rule & ")"
    echo msg
    echo "результаты: ", outPath
    if o.verbose:
      echo "  прогонов: ", o.runs, ", прогрев: ", o.warmup, ", воркеров: ", o.workers,
           ", min ", formatFloat(mn, ffDecimal, 2), " / max ",
           formatFloat(mx, ffDecimal, 2), " ms, MAD ",
           formatFloat(mad, ffDecimal, 2)
  if o.baseline.len == 0:
    return 0
  # --- diff против baseline -------------------------------------------------
  if not fileExists(o.baseline):
    fail("E-CLI", "", 0, 0, "файл baseline не найден: " & o.baseline)
  var baseDoc: JsonNode
  try:
    baseDoc = parseFile(o.baseline)
  except CatchableError as e:
    fail("E-CLI", "", 0, 0,
         "не читается baseline: " & o.baseline & " (" & e.msg & ")")
  if not baseDoc.hasKey("schema") or baseDoc["schema"].getStr != BenchSchema:
    fail("E-CLI", "", 0, 0,
         "baseline не в схеме " & BenchSchema & ": " & o.baseline,
         "укажите cvn-bench.json, сохранённый предыдущим запуском cvn bench")
  if not baseDoc.hasKey("median"):
    fail("E-CLI", "", 0, 0, "в baseline нет поля median: " & o.baseline)
  let baseMed = baseDoc["median"].getFloat
  let deltaPct = if baseMed > 0.0: (med - baseMed) / baseMed * 100.0 else: 0.0
  let status =
    if deltaPct > o.threshold: "regression"
    elif deltaPct < -o.threshold: "improvement"
    else: "ok"
  var envChanged = newJArray()
  if baseDoc.hasKey("environment") and baseDoc["environment"].kind == JObject:
    for key in ["os", "logicalCores", "workers", "convVersion"]:
      if baseDoc["environment"].hasKey(key) and
         baseDoc["environment"][key] != doc["environment"][key]:
        envChanged.add %key
  let diffDoc = %*{
    "schema": BenchDiffSchema,
    "bench": benchName,
    "metric": "median",
    "unit": "ms",
    "thresholdPct": o.threshold,
    "baseline": {"file": o.baseline, "median": %baseMed},
    "current": {"file": outPath, "median": %med},
    "deltaPct": %deltaPct,
    "status": status,
    "environmentChanged": envChanged
  }
  let diffPath = parentDir(outPath) / "cvn-bench-diff.json"
  writeFile(diffPath, pretty(diffDoc, 2) & "\n")
  if not o.quiet:
    let sign = if deltaPct >= 0: "+" else: ""
    echo "сравнение с baseline: медиана " &
         formatFloat(baseMed, ffDecimal, 2) & " -> " &
         formatFloat(med, ffDecimal, 2) & " ms (" & sign &
         formatFloat(deltaPct, ffDecimal, 1) & "%, порог " &
         formatFloat(o.threshold, ffDecimal, 1) & "%): ", status
    if envChanged.len > 0:
      var names: seq[string]
      for x in envChanged:
        names.add x.getStr
      echo "  окружение отличается от baseline: ", names.join(", ")
    echo "diff-отчёт: ", diffPath
  if status == "regression":
    return 3
  return 0
