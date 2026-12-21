## Тестовый раннер MVP: unit-проверки + e2e (сборка/запуск hello + негативы).

import std/[os, osproc, streams, strutils, sequtils, algorithm, json, times,
            tables]
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import cvnc/[diag, token, lexer, parser, ast, options, modules, sema, lower,
             cgen, hir, types, usage, threads]

var failures = 0
var checksRun = 0        ## сколько проверок выполнено (нужно для лога «до»)
var xfails = 0           ## красные тесты, провалившиеся как ожидалось
var xpasses = 0          ## маркер устарел: тест прошёл, этап реализован
var quietChecks = false  ## внутри xfail: не печатать FAIL построчно
var failNotes: seq[string]

# --- машинный отчёт о проверках (tests/tmp/test-report.json, cvn-test-report-1)
type
  CheckRec = object
    groupName: string
    name: string
    ok: bool
    xfailed: bool
    ms: int
    hasCode: bool   ## expected/actual — E-код или W-код диагностики
    expected: string
    actual: string

var checkRecords: seq[CheckRec]
var currentGroup = ""
var inXfail = false

proc isDiagCode(s: string): bool =
  s.len >= 3 and (s[0] == 'E' or s[0] == 'W') and s[1] == '-'

proc recordCheck(name: string; ok: bool; ms: int; hasCode = false;
                 expected = ""; actual = "") =
  checkRecords.add CheckRec(groupName: currentGroup, name: name, ok: ok,
                            xfailed: (not ok) and inXfail, ms: ms,
                            hasCode: hasCode, expected: expected,
                            actual: actual)

# --- опциональные тайминги: CVN_TEST_TIMINGS=1 -----------------------------
let timingsEnabled = getEnv("CVN_TEST_TIMINGS") == "1"
let testStartedAt = epochTime()
var timingTotals = initTable[string, tuple[count: int, seconds: float]]()
var slowCommands: seq[tuple[seconds: float, label: string]]
var rtObjBuilt = 0
var rtObjReused = 0
var buildCacheHits = 0
var buildCacheMisses = 0

const ExeSuffix = when defined(windows): ".exe" else: ""

template check(cond: bool; msg: string) =
  let chkT0 = epochTime()
  inc checksRun
  let chkOk = cond
  if not chkOk:
    inc failures
    if quietChecks:
      failNotes.add msg
    else:
      echo "FAIL: ", msg
  recordCheck(msg, chkOk, int((epochTime() - chkT0) * 1000.0))

template checkEq(a, b: untyped; msg: string) =
  let chkT0 = epochTime()
  inc checksRun
  when typeof(a) is string and typeof(b) is string:
    let chkGot = a
    let chkWant = b
    let chkOk = chkGot == chkWant
    if not chkOk:
      inc failures
      if quietChecks:
        failNotes.add msg
      else:
        echo "FAIL: ", msg, " (got ", chkGot, ", want ", chkWant, ")"
    let chkCode = isDiagCode(chkWant)
    recordCheck(msg, chkOk, int((epochTime() - chkT0) * 1000.0), chkCode,
                (if chkCode: chkWant else: ""), (if chkCode: chkGot else: ""))
  else:
    if a != b:
      inc failures
      if quietChecks:
        failNotes.add msg
      else:
        echo "FAIL: ", msg, " (got ", a, ", want ", b, ")"
      recordCheck(msg, false, int((epochTime() - chkT0) * 1000.0))
    else:
      recordCheck(msg, true, int((epochTime() - chkT0) * 1000.0))

proc ellipse(s: string; n = 160): string =
  ## Обрезка длинного вывода компилятора в сводке xfail.
  if s.len <= n: return s
  s[0 ..< n] & "…"

proc checkInOrder(output, msg: string; parts: openArray[string]) =
  ## Маркеры должны встретиться в заданном порядке: stdout и stderr слиты
  ## (runRaw), поэтому точное сравнение вывода непригодно, когда ожидается
  ## диагностика рантайма.
  var pos = 0
  for p in parts:
    let i = output.find(p, pos)
    check i >= 0, msg & ": нет «" & p & "» в нужном порядке"
    if i < 0:
      return
    pos = i + p.len

proc xfail(id, name: string; body: proc () {.closure.}) =
  ## Ожидаемое падение: тест описывает целевое поведение этапа, но до его
  ## реализации обязан падать. Маркер снимается тем этапом, который закрывает
  ## замечание (тест переезжает в negatives / C-юниты). Прошедший xfail —
  ## устаревший маркер, поэтому XPASS валит прогон.
  let failBefore = failures
  let noteBefore = failNotes.len
  let quietBefore = quietChecks
  let xfailBefore = inXfail
  quietChecks = true
  inXfail = true
  try:
    body()
  finally:
    quietChecks = quietBefore
    inXfail = xfailBefore
  let delta = failures - failBefore
  if delta > 0:
    failures = failBefore  # ожидаемое падение не валит прогон
    inc xfails
    echo "xfail[", id, "] ", name, " — провален, как ожидалось (",
         delta, " проверок)"
    for i in noteBefore ..< failNotes.len:
      echo "      причина: ", ellipse(failNotes[i])
  else:
    inc xpasses
    echo "XPASS[", id, "] ", name,
         " — тест прошёл: этап реализован, снимите маркер"

proc commandKind(cmd: string; args: seq[string]): string =
  let base = extractFilename(cmd).toLowerAscii()
  if base.startsWith("cvn"):
    if args.len == 0:
      return "cvn"
    case args[0]
    of "build":
      let mode = if "--debug" in args: "debug"
                 elif "--release" in args: "release"
                 else: "default"
      return "cvn build (" & mode & ")"
    of "run": return "cvn run"
    of "clean": return "cvn clean"
    of "version": return "cvn version"
    else: return "cvn " & args[0]
  if base.startsWith("gcc") or base.startsWith("clang") or base == "cc" or
     base.startsWith("cc."):
    return "gcc"
  "program"

proc commandLabel(cmd: string; args: seq[string]): string =
  result = extractFilename(cmd)
  if args.len > 0:
    result.add " " & args[0]
  if result.contains(" build") or result.contains(" run"):
    for a in args:
      if a.endsWith(".conv"):
        result.add " " & extractFilename(a)
        break
  elif result.startsWith("gcc"):
    for a in args:
      if a.endsWith(".c"):
        result.add " " & extractFilename(a)
        break

proc runRaw(cmd: string; args: seq[string]): tuple[code: int, output: string] =
  let t0 = if timingsEnabled: epochTime() else: 0.0
  var p: Process
  var lastErr: ref OSError
  for attempt in 0 ..< 20:
    try:
      p = startProcess(cmd, args = args,
                       options = {poUsePath, poStdErrToStdOut})
      lastErr = nil
      break
    except OSError as e:
      lastErr = e
      sleep(250)
  if lastErr != nil:
    raise lastErr
  var s = ""
  var buf = newString(4096)
  while true:
    let n = p.outputStream.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    s.add buf[0 ..< n]
  result.output = s
  result.code = p.waitForExit()
  p.close()
  if timingsEnabled:
    let dt = epochTime() - t0
    let kind = commandKind(cmd, args)
    let cur = timingTotals.getOrDefault(kind, (count: 0, seconds: 0.0))
    timingTotals[kind] = (cur.count + 1, cur.seconds + dt)
    slowCommands.add (dt, commandLabel(cmd, args))

proc printTimings() =
  let total = epochTime() - testStartedAt
  echo "\ntimings: total ", formatFloat(total, ffDecimal, 1), " s"
  var rows = toSeq(timingTotals.pairs)
  rows.sort(proc(a, b: (string, tuple[count: int, seconds: float])): int =
    cmp(b[1].seconds, a[1].seconds))
  for row in rows:
    echo "  ", alignLeft(row[0], 24), " ", align($row[1].count, 5), " x ",
         align(formatFloat(row[1].seconds, ffDecimal, 1), 8), " s"
  echo "  runtime objects: built ", rtObjBuilt, ", reused ", rtObjReused,
       "; build cache: ", buildCacheHits, " hit / ", buildCacheMisses, " miss"
  slowCommands.sort(proc(a, b: tuple[seconds: float, label: string]): int =
    cmp(b.seconds, a.seconds))
  echo "  slowest commands:"
  for i in 0 ..< min(10, slowCommands.len):
    echo "    ", align(formatFloat(slowCommands[i].seconds, ffDecimal, 2), 8),
         " s  ", slowCommands[i].label

var gccVersionCache = ""

proc gccVersion(): string =
  if gccVersionCache.len == 0:
    let r = runRaw("gcc", @["--version"])
    gccVersionCache = if r.code == 0: r.output else: "unknown"
  gccVersionCache

proc hostTag(): string =
  $hostOS & "-" & $hostCPU

proc findStatsLine(output: string): string =
  ## Строка сводки `cvn-stats ...`; "" если её нет.
  for ln in output.splitLines():
    if ln.startsWith("cvn-stats "):
      return ln
  return ""

proc statsCount(output: string): int =
  for ln in output.splitLines():
    if ln.startsWith("cvn-stats "):
      inc result

proc statsInt(line, key: string): int64 =
  ## Числовое поле `key=...` строки сводки; -1 если поля нет.
  let pat = key & "="
  let i = line.find(pat)
  if i < 0:
    return -1
  var j = i + pat.len
  var s = ""
  while j < line.len and line[j].isDigit:
    s.add line[j]
    inc j
  if s.len == 0:
    return -1
  return int64(parseInt(s))

var autoRelease = false

## Режим прогона: CVN_TEST_BACKEND=native собирает тесты нативным бэкендом
## и своим линкером. Флаги подмешиваются в каждый build/run, поэтому ключ
## build-кэша обязан их учитывать (см. buildCachePath).
let testBackend = getEnv("CVN_TEST_BACKEND", "c")
let testLinker = getEnv("CVN_TEST_LINKER", "builtin")

proc testBackendArgs(): seq[string] =
  if testBackend == "native":
    @["--backend=native", "--linker=" & testLinker]
  else:
    @[]

proc run(cmd: string; args: seq[string]): tuple[code: int, output: string] =
  var a = args
  if autoRelease and a.len > 0 and a[0] in ["build", "run"] and
     "--release" notin a and "--debug" notin a:
    a.insert("--release", 1)
  if a.len > 0 and a[0] in ["build", "run"] and "--backend" notin a and
     testBackend == "native" and cmd.extractFilename.startsWith("cvn"):
    for f in testBackendArgs():
      a.insert(f, 1)
  runRaw(cmd, a)

proc expectCvnError(code: string; body: proc () {.closure.}) =
  try:
    body()
    inc checksRun
    inc failures
    echo "FAIL: ожидалась ошибка ", code, ", но её нет"
  except CvnError as e:
    checkEq e.code, code, "код ошибки"

template withEnv(name, value: string; body: untyped) =
  block:
    let oldEnv = getEnv(name)
    putEnv(name, value)
    try:
      body
    finally:
      try:
        if oldEnv.len == 0:
          delEnv(name)
        else:
          putEnv(name, oldEnv)
      except OSError:
        discard

let root = parentDir(parentDir(currentSourcePath()))
let stdlib = root / "stdlib"
let runtime = root / "runtime"
let fixtures = root / "tests" / "fixtures"
let tmp = root / "tests" / "tmp"
let cvn = root / "bin" / ("cvn" & ExeSuffix)
autoRelease = true

if not fileExists(cvn):
  echo "FAIL: нет ", cvn, "; сначала соберите компилятор (nimble build)"
  quit 1
createDir(tmp)
putEnv("CVN_CACHE_DIR", tmp / "cache")
var runtimeCs = toSeq(walkFiles(runtime / "*.c"))
runtimeCs.sort()
# TLS-единица требует mbedtls: в общий список C-юнитов не входит, её
# подключает отдельный TLS-тест (через runtimeCsAll). Динамический загрузчик
# линкуется отдельным C-тестом: на Linux ему нужен -ldl.
var runtimeCsAll = runtimeCs.filterIt(not it.endsWith("cvnrt_dynlib.c"))
runtimeCs = runtimeCsAll.filterIt(not it.endsWith("cvnrt_tls.c") and
                                  not it.endsWith("cvnrt_sqlite.c"))

# ------------------------------------ числовые коды fail запрещены (Н1/Н2)
# fail принимает только ErrorCode, поэтому литеральный числовой код — регресс.
# Единственное исключение — негативная фикстура, проверяющая сам E-FAIL-CODE.

proc stripCodeCommentsAndStrings(text: string): string =
  ## `#`-комментарии и содержимое строк/символов заменяются пробелами:
  ## позиции и переводы строк сохраняются, поиск идёт по «голому» коду.
  result = newString(text.len)
  var inStr = false
  var inChar = false
  var inComment = false
  var i = 0
  while i < text.len:
    let c = text[i]
    if c == '\n':
      inComment = false
      result[i] = c
      inc i
      continue
    if inComment:
      result[i] = ' '
      inc i
      continue
    if inStr or inChar:
      result[i] = ' '
      if c == '\\' and i + 1 < text.len:
        result[i + 1] = ' '
        i += 2
        continue
      if inStr and c == '"':
        inStr = false
      elif inChar and c == '\'':
        inChar = false
      inc i
      continue
    if c == '#':
      inComment = true
      result[i] = ' '
    elif c == '"':
      inStr = true
      result[i] = ' '
    elif c == '\'':
      inChar = true
      result[i] = ' '
    else:
      result[i] = c
    inc i

proc numericFailLines(text: string): seq[int] =
  ## Номера строк с `fail[<тип>](<число>)`: код обязан быть `error.X`.
  ## Скобки типа разбираются с учётом вложенности (fail[Seq[byte]](3)).
  let clean = stripCodeCommentsAndStrings(text)
  var i = 0
  while i < clean.len:
    let identBefore = i > 0 and
                      (clean[i - 1].isAlphaNumeric or clean[i - 1] == '_')
    let identAfter = i + 4 < clean.len and
                     (clean[i + 4].isAlphaNumeric or clean[i + 4] == '_')
    if clean[i] == 'f' and clean.continuesWith("fail", i) and
       not identBefore and not identAfter:
      var j = i + 4
      while j < clean.len and clean[j] in {' ', '\t'}:
        inc j
      if j < clean.len and clean[j] == '[':
        var depth = 0
        while j < clean.len:
          if clean[j] == '[':
            inc depth
          elif clean[j] == ']':
            dec depth
            if depth == 0:
              inc j
              break
          inc j
        while j < clean.len and clean[j] in {' ', '\t'}:
          inc j
        if j < clean.len and clean[j] == '(':
          inc j
          while j < clean.len and clean[j] in {' ', '\t', '\r', '\n'}:
            inc j
          if j < clean.len and clean[j].isDigit:
            var line = 1
            for k in 0 ..< i:
              if clean[k] == '\n':
                inc line
            result.add line
      i = max(i + 1, j)
    else:
      inc i

const
  numericFailRoots = ["stdlib", "examples", "projects", "bench",
                      "tests/fixtures"]
  # Осознанный негатив: проверяет сам диагностический код E-FAIL-CODE.
  numericFailAllowed = ["tests/fixtures/err_fail_numeric.conv"]

# ---------------------------------------------------------------- группы тестов
const KnownTestGroups = ["unit", "negatives", "e2e-lang", "e2e-runtime",
                         "e2e-net", "cache", "c-units", "cli-docs",
                         "posix-rt", "gates"]
var selectedTestGroups: seq[string] = @[]
for arg in commandLineParams():
  if arg == "--list":
    echo "Группы тестов:"
    for g in KnownTestGroups:
      echo "  ", g
    quit(0)
  if arg.startsWith("--") or arg notin KnownTestGroups:
    stderr.writeLine("неизвестная группа или флаг: " & arg & " (см. --list)")
    quit(1)
  selectedTestGroups.add arg
let fullRun = selectedTestGroups.len == 0
proc groupSelected(name: string): bool = fullRun or name in selectedTestGroups
var groupsExecuted = 0
var groupStats = initTable[string, tuple[checks, failures, xfails, xpasses: int, seconds: float]]()
let timingsLogPath = tmp / "timings.jsonl"
let testCommit = getEnv("GITHUB_SHA", "")
template group(name: string; body: untyped) =
  if groupSelected(name):
    let gStart = epochTime()
    let gChecks = checksRun
    let gFails = failures
    let gXfails = xfails
    let gXpasses = xpasses
    let gSavedGroup = currentGroup
    currentGroup = name
    body
    currentGroup = gSavedGroup
    let gDt = epochTime() - gStart
    inc groupsExecuted
    let gCur = groupStats.getOrDefault(name, (0, 0, 0, 0, 0.0))
    groupStats[name] = (checks: gCur.checks + checksRun - gChecks,
                        failures: gCur.failures + failures - gFails,
                        xfails: gCur.xfails + xfails - gXfails,
                        xpasses: gCur.xpasses + xpasses - gXpasses,
                        seconds: gCur.seconds + gDt)

group("unit"):
  block:
    # Самопроверка сканера: иначе он может «молча» ничего не находить.
    checkEq numericFailLines("try fail[void](3)").len, 1,
            "сканер fail: числовой код найден"
    checkEq numericFailLines("# fail[void](3)").len, 0,
            "сканер fail: комментарий не считается"
    checkEq numericFailLines("return fail[Seq[byte]](error.Invalid)").len, 0,
            "сканер fail: вложенные скобки и имя вместо числа"
    var found: seq[string]
    for relRoot in numericFailRoots:
      for path in walkDirRec(root / relRoot):
        if not path.endsWith(".conv"):
          continue
        let rel = relativePath(path, root).replace('\\', '/')
        if rel in numericFailAllowed:
          continue
        for line in numericFailLines(readFile(path)):
          found.add rel & ":" & $line
    check found.len == 0,
          "числовые fail (fail[T](N), нужен error.X): " & found.join(", ")

# --------------------------------------- e2e: --profile=user/kernel/system
group("e2e-lang"):
  block:
    let r = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", tmp / "u",
                       "--profile=user",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq r.code, 1, "profile: user запрещён"
    check "E-PROFILE-CONFLICT" in r.output, "profile: код ошибки"

    # Профиль kernel переименован в system: старое имя отклоняется с подсказкой.
    let k = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", tmp / ("profile_kernel" & ExeSuffix),
                       "--profile=kernel",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq k.code, 1, "profile: kernel отклонён"
    check "E-PROFILE-CONFLICT" in k.output, "profile: kernel код ошибки"
    check "переименован в system" in k.output,
          "profile: kernel подсказка о переименовании"

    let systemExe = tmp / ("profile_system" & ExeSuffix)
    let s = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", systemExe,
                       "--profile=system",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq s.code, 0, "profile: system собирается (" & s.output & ")"
    if s.code == 0:
      let rr = run(systemExe, @[])
      checkEq rr.code, 0, "profile: system exit code (" & rr.output & ")"
      checkEq rr.output, "hello, convulsions\n", "profile: system stdout"

var buildFingerprintCache = ""

proc hashTree(dir: string; acc: var string) =
  for path in walkDirRec(dir):
    acc.add path
    acc.add "\0"
    acc.add readFile(path)
    acc.add "\0"

proc buildFingerprint(): string =
  ## Отпечаток всего, что влияет на собранный бинарь фикстуры. Кэш сбрасывается
  ## при изменении компилятора, stdlib, runtime, фикстур или gcc.
  if buildFingerprintCache.len > 0:
    return buildFingerprintCache
  var h = "cvn-test-buildcache-v1\0" & hostTag() & "\0" & gccVersion() & "\0"
  for dir in [root / "src", stdlib, runtime, fixtures]:
    hashTree(dir, h)
  h.add(readFile(cvn))
  buildFingerprintCache = $secureHash(h)
  buildFingerprintCache

proc needsFreshBuild(extra: seq[string]): bool =
  ## Сборки с побочными эффектами (emit-c, вывод, управление кэшем) не кэшируем.
  for a in extra:
    if a.startsWith("--emit-c") or a.startsWith("--cache-dir") or
       a.startsWith("--dump") or a.startsWith("--report") or
       a in ["--verbose", "--no-cache", "--keep-temp"]:
      return true
  false

proc buildCachePath(file, exeName: string; extra: seq[string]): string =
  var h = buildFingerprint() & "\0" & file & "\0" & exeName & "\0" &
          (if autoRelease: "rel" else: "dbg") & "\0"
  # Режим прогона обязан входить в ключ: иначе тёплый кэш отдаст exe,
  # собранный C-бэкендом, и native не будет проверен ни разу.
  for a in testBackendArgs():
    h.add(a)
    h.add("\0")
  for a in extra:
    h.add(a)
    h.add("\0")
    if a.startsWith("--extra-c="):
      let eq = a.find('=')
      if eq >= 0 and eq + 1 < a.len:
        let p = a[eq + 1 .. ^1]
        if fileExists(p):
          h.add(readFile(p))
      h.add("\0")
  let key = $secureHash(h)
  tmp / "buildcache" / buildFingerprint() / (key & ExeSuffix)

proc buildFixture(file, exeName: string; extra: seq[string] = @[];
                  fresh = false): tuple[code: int, output: string,
                                        exe: string] =
  let exe = tmp / exeName
  let cacheable = not fresh and not needsFreshBuild(extra) and
                  getEnv("CVN_TEST_NO_BUILD_CACHE") != "1"
  var cachePath = ""
  if cacheable:
    cachePath = buildCachePath(file, exeName, extra)
    if fileExists(cachePath):
      var target = exe
      if ExeSuffix.len > 0 and not target.toLowerAscii.endsWith(ExeSuffix):
        target.add ExeSuffix
      if fileExists(target):
        removeFile(target)
      copyFile(cachePath, target)
      when not defined(windows):
        setFilePermissions(target, {fpUserRead, fpUserWrite, fpUserExec,
                                    fpGroupRead, fpGroupExec,
                                    fpOthersRead, fpOthersExec})
      inc buildCacheHits
      result.code = 0
      result.output = ""
      result.exe = target
      return
  let b = run(cvn, @["build", fixtures / file, "-o", exe,
                     "--path=" & fixtures, "--path=" & stdlib,
                     "--runtime-path=" & runtime, "--quiet"] & extra)
  result.code = b.code
  result.output = b.output
  result.exe = exe
  if b.code == 0 and not fileExists(result.exe) and
     fileExists(result.exe & ExeSuffix):
    result.exe.add ExeSuffix
  if cacheable and b.code == 0 and fileExists(result.exe):
    inc buildCacheMisses
    let cacheDir = parentDir(cachePath)
    createDir(cacheDir)
    let tmpCache = cachePath & ".tmp" & $getCurrentProcessId()
    if fileExists(tmpCache):
      removeFile(tmpCache)
    copyFile(result.exe, tmpCache)
    if fileExists(cachePath):
      removeFile(cachePath)
    moveFile(tmpCache, cachePath)

proc libraryFlags(): seq[string] =
  ## Корни тестовых библиотек для e2e/unit-проверок.
  @["--library=liba=" & (fixtures / "liba"),
    "--library=libb=" & (fixtures / "libb"),
    "--library=libc=" & (fixtures / "libc"),
    "--library=libd=" & (fixtures / "libd"),
    "--library=libenum=" & (fixtures / "libenum")]

proc buildLibraryFixture(file, exeName: string; extra: seq[string] = @[]):
    tuple[code: int, output: string, exe: string] =
  let exe = tmp / exeName
  let b = run(cvn, @["build", fixtures / file, "-o", exe,
                     "--path=" & stdlib, "--runtime-path=" & runtime,
                     "--quiet"] & libraryFlags() & extra)
  result.code = b.code
  result.output = b.output
  result.exe = exe
  if b.code == 0 and not fileExists(result.exe) and
     fileExists(result.exe & ExeSuffix):
    result.exe.add ExeSuffix

# Имя тестовой динамической библиотеки под платформенные правила загрузчика.
const dynlibProbeName =
  when defined(windows): "cvn_test_dynlib.dll"
  elif defined(macosx): "libcvn_test_dynlib.dylib"
  else: "libcvn_test_dynlib.so"

proc runWithDynlib(exe: string): tuple[code: int, output: string] =
  ## Запуск с тестовой библиотекой. На Windows DLL кладётся рядом с exe и
  ## находится штатным поиском LoadLibrary; на POSIX задаём путь загрузчика.
  when defined(windows):
    result = run(exe, @[])
  else:
    const libVar = when defined(macosx): "DYLD_LIBRARY_PATH"
                   else: "LD_LIBRARY_PATH"
    let old = getEnv(libVar)
    putEnv(libVar, if old.len == 0: tmp else: tmp & ":" & old)
    try:
      result = run(exe, @[])
    finally:
      try:
        if old.len == 0:
          delEnv(libVar)
        else:
          putEnv(libVar, old)
      except OSError:
        discard

# --- mbedtls (для core/fiber/tls) --------------------------------------------------

proc findMbedtlsDir(): string =
  ## Зеркалит авто-обнаружение драйвера: env, затем известные каталоги.
  proc ok(dir: string): bool =
    fileExists(dir / "include" / "mbedtls" / "ssl.h") and
      (fileExists(dir / "lib" / "libmbedtls.a") or
       fileExists(dir / "lib" / "libmbedtls.dll.a"))
  let fromEnv = getEnv("CVN_MBEDTLS_DIR")
  if fromEnv.len > 0 and ok(fromEnv):
    return fromEnv
  for c in ["C:/msys64/mingw64", "C:/msys64/ucrt64", "C:/msys64/clang64",
            "/usr/local", "/usr", "/opt/homebrew"]:
    if ok(c):
      return c
  ""

proc mbedtlsIncludeFlags(dir: string): seq[string] =
  @["-I" & (dir / "include")]

proc mbedtlsLinkFlags(dir: string): seq[string] =
  when defined(windows):
    @["-L" & (dir / "lib"), "-Wl,-Bstatic", "-lmbedtls", "-lmbedx509",
      "-lmbedcrypto", "-lssp", "-lwinpthread", "-Wl,-Bdynamic", "-lbcrypt"]
  else:
    @["-L" & (dir / "lib"), "-lmbedtls", "-lmbedx509", "-lmbedcrypto"]

proc mbedtlsFlags(dir: string): seq[string] =
  mbedtlsIncludeFlags(dir) & mbedtlsLinkFlags(dir)

let mbedtlsDir = findMbedtlsDir()
let mbedtlsAvailable = mbedtlsDir.len > 0

# --- объектный кэш C-рантайма для C-юнитов ----------------------------------
# Раньше каждый C-юнит заново компилировал ~35 runtime-исходников (≈12 с × 33).
# Теперь исходники собираются один раз в tests/tmp/rtobj/<set>-<hash>/, а
# тесты линкуются с готовыми объектами.

proc runtimeObjectKey(sources: seq[string]; cflags: seq[string]): string =
  var h = hostTag() & "\0" & gccVersion() & "\0" & cflags.join("\0") & "\0"
  var paths = sources
  for f in toSeq(walkFiles(runtime / "*.h")):
    paths.add f
  paths.sort()
  for p in paths:
    h.add(p)
    h.add("\0")
    if fileExists(p):
      h.add(readFile(p))
    h.add("\0")
  $secureHash(h)

proc compileObjectsParallel(srcs: seq[string]; cflags: seq[string];
                            buildDir: string): bool =
  ## Компилирует объекты батчами по 4 gcc-процесса. Вывод gcc наследуется
  ## (poParentStreams): при ошибке он попадёт в лог теста, а не в пайп,
  ## который может переполниться.
  const Jobs = 4
  var running: seq[Process]
  var i = 0
  var failed = false
  while i < srcs.len or running.len > 0:
    while running.len < Jobs and i < srcs.len:
      let src = srcs[i]
      let obj = buildDir / extractFilename(src).changeFileExt("o")
      inc i
      try:
        running.add startProcess("gcc",
                                 args = cflags & @["-c", src, "-o", obj],
                                 options = {poUsePath, poParentStreams})
      except OSError:
        echo "FAIL: не удалось запустить gcc для ", src
        failed = true
    if running.len > 0:
      let p = running[0]
      running.delete(0)
      if p.waitForExit() != 0:
        failed = true
      p.close()
  not failed

proc prepareRuntimeObjects(name: string; sources: seq[string];
                           cflags: seq[string]): seq[string] =
  let srcs = sources.sorted()
  let key = runtimeObjectKey(srcs, cflags)[0 ..< 16]
  let dir = tmp / "rtobj" / (name & "-" & key)
  let stamp = dir / ".ok"
  if getEnv("CVN_TEST_RTOBJ_REBUILD") != "1" and fileExists(stamp):
    var objs: seq[string]
    for src in srcs:
      let o = dir / extractFilename(src).changeFileExt("o")
      if not fileExists(o):
        objs.setLen(0)
        break
      objs.add o
    if objs.len == srcs.len:
      inc rtObjReused
      return objs

  let buildDir = dir & ".tmp" & $getCurrentProcessId()
  if dirExists(buildDir):
    removeDir(buildDir)
  createDir(buildDir)
  let t0 = if timingsEnabled: epochTime() else: 0.0
  let ok = compileObjectsParallel(srcs, cflags, buildDir)
  if timingsEnabled:
    let cur = timingTotals.getOrDefault("gcc", (count: 0, seconds: 0.0))
    timingTotals["gcc"] = (cur.count + srcs.len,
                           cur.seconds + (epochTime() - t0))
  if not ok:
    echo "FAIL: сборка runtime-объектов ", name
    removeDir(buildDir)
    quit 1
  writeFile(buildDir / ".ok", "")
  if dirExists(dir):
    removeDir(dir)
  moveDir(buildDir, dir)
  inc rtObjBuilt
  # Пути возвращаем уже относительно финального каталога: временный удаляется
  # moveDir-ом и в командах линковки фигурировать не должен.
  for src in srcs:
    result.add dir / extractFilename(src).changeFileExt("o")

# Предсборка один раз: --emit-c-single, C-юниты и test_error_abi используют
# runtimeCs, TLS-блок — runtimeCsAll.
var baseCflags = @["-std=c11", "-Wall", "-Wextra", "-Werror", "-I", runtime]
when not defined(windows):
  baseCflags.add "-pthread"
let runtimeBaseSrcs = runtimeCs
let runtimeTlsSrcs = runtimeCsAll
let dynlibSrc = runtime / "cvnrt_dynlib.c"
var runtimeTlsObjs: seq[string] = @[]
if mbedtlsAvailable:
  runtimeTlsObjs = prepareRuntimeObjects("tls", runtimeTlsSrcs,
                                         baseCflags & mbedtlsIncludeFlags(mbedtlsDir))
let runtimeBaseObjs = prepareRuntimeObjects("base", runtimeBaseSrcs, baseCflags)
let dynlibObj = prepareRuntimeObjects("dynlib", @[dynlibSrc], baseCflags)
runtimeCs = runtimeBaseObjs
if runtimeTlsObjs.len > 0:
  runtimeCsAll = runtimeTlsObjs

# ---------------------------------------------------------------- unit: lexer
group("unit"):
  block:
    let toks = lex("a\nb\n", "t.conv")
    var kinds: seq[TokenKind]
    for t in toks:
      kinds.add t.kind
    check tkIdent in kinds, "lexer: идентификаторы"
    check tkNewline in kinds, "lexer: перевод строки"
    check kinds[^1] == tkEof, "lexer: eof"

group("unit"):
  block:
    let toks = lex("proc f(): void =\n  discard 1\n", "t.conv")
    var kinds: seq[TokenKind]
    for t in toks:
      kinds.add t.kind
    check tkIndent in kinds, "lexer: INDENT"
    check tkDedent in kinds, "lexer: DEDENT"

group("unit"):
  block:
    let toks = lex("x = \"a\\n\\x41\"\n", "t.conv")
    var found = ""
    for t in toks:
      if t.kind == tkStringLit:
        found = t.text
    checkEq found, "a\nA", "lexer: escape-последовательности"

group("unit"):
  block:
    expectCvnError("E-TAB", proc () =
      discard lex("proc f(): void =\n\tx\n", "t.conv"))

group("unit"):
  block:
    expectCvnError("E-LEX-STRING", proc () =
      discard lex("let s = \"abc\n", "t.conv"))

group("unit"):
  block:
    let toks = lex("x = 'a'\n", "t.conv")
    var ch = ""
    for t in toks:
      if t.kind == tkCharLit:
        ch = t.text
    checkEq ch, "97", "lexer: char-литерал"

group("unit"):
  block:
    let toks = lex("x = '\\xFF'\n", "t.conv")
    var ch = ""
    for t in toks:
      if t.kind == tkCharLit:
        ch = t.text
    checkEq ch, "255", "lexer: char-escape \\xNN"

group("unit"):
  block:
    let toks = lex("x = b\"\\xFF\"\n", "t.conv")
    var found = ""
    for t in toks:
      if t.kind == tkStringLit:
        found = t.text
    checkEq found, "\xFF", "lexer: b-строка"

group("unit"):
  block:
    expectCvnError("E-LEX-ESCAPE", proc () =
      discard lex("let c = '\\u{41}'\n", "t.conv"))

group("unit"):
  block:
    expectCvnError("E-LEX-CHAR", proc () =
      discard lex("let c = 'ä'\n", "t.conv"))

group("unit"):
  block:
    expectCvnError("E-LEX-UTF8", proc () =
      discard lex("\xFF\n", "t.conv"))

# --------------------------------------------------------------- unit: parser
group("unit"):
  block:
    let src = "{.profile: system.}\nfrom core/mem import cAllocator\n\n" &
              "proc main(): !void =\n  let a = cAllocator()\n  defer: a.destroy()\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    check m.kind == nkModule, "parser: модуль"
    var procs = 0
    for s in m.stmts:
      if s.kind == nkProcDecl:
        inc procs
    checkEq procs, 1, "parser: одна процедура"
    check m.stmts.len == 3, "parser: pragma + import + proc"

group("unit"):
  block:
    let src = "{.profile: system.}\n" &
              "import liba/api as a\n" &
              "from libb/api import Client as C, connect\n" &
              "export from liba/api\n" &
              "export C\n" &
              "proc main(): !void =\n" &
              "  let x: a.Client = a.Client(id: 1)\n" &
              "  discard x\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var aliasImport: AstNode = nil
    var fromImport: AstNode = nil
    var exports: seq[AstNode]
    for s in m.stmts:
      if s.kind == nkFromImport:
        if s.moduleAlias.len > 0: aliasImport = s
        else: fromImport = s
      elif s.kind == nkExport:
        exports.add s
    check aliasImport != nil, "parser: import as"
    if aliasImport != nil:
      checkEq aliasImport.modulePath, "liba/api", "parser: import as путь"
      checkEq aliasImport.moduleAlias, "a", "parser: import as алиас"
    check fromImport != nil, "parser: from import"
    if fromImport != nil:
      checkEq fromImport.names, @["Client", "connect"], "parser: from имена"
      checkEq fromImport.nameAliases, @["C", ""], "parser: from алиасы"
    checkEq exports.len, 2, "parser: два export"
    if exports.len == 2:
      checkEq exports[0].exportPath, "liba/api", "parser: export from"
      checkEq exports[1].exportNames, @["C"], "parser: export names"

group("unit"):
  block:
    let src = "type Box[T] = object\n  value: T\n\n" &
              "proc id[T](x: T): T =\n  return x\n\n" &
              "proc main(): !void =\n" &
              "  let b: Box[int] = Box[int](value: 1)\n" &
              "  discard id[int](1)\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var genericTypes = 0
    var genericProcs = 0
    var mainNode: AstNode = nil
    for s in m.stmts:
      if s.kind == nkTypeDecl and s.genericParams == @["T"]:
        inc genericTypes
      if s.kind == nkProcDecl:
        if s.genericParams.len > 0:
          inc genericProcs
        elif s.procName == "main":
          mainNode = s
    checkEq genericTypes, 1, "parser: generic-тип"
    checkEq genericProcs, 1, "parser: generic-процедура"
    var hasTypeApply = false
    for st in mainNode.body.stmts:
      if st.kind == nkLet and st.varTypeNode != nil and
         st.varTypeNode.kind == nkTypeApply:
        hasTypeApply = true
    check hasTypeApply, "parser: Box[int] в позиции типа"

group("unit"):
  block:
    let src = "type M = object\n  m: array[4, array[4, uint8]]\n\n" &
              "proc main(): !void =\n" &
              "  let a: array[4, int] = [1, 2, 3, 4]\n" &
              "  let b = a[2]\n" &
              "  let c = [a[0], 1]\n" &
              "  let d: array[2, uint8] = [1, 2]\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var hasArrayType = false
    var hasArrayLit = false
    var hasIndex = false
    for s in m.stmts:
      if s.kind == nkTypeDecl:
        for f in s.typeFields:
          if f.declFieldType.kind == nkArrayType and
             f.declFieldType.elemType.kind == nkArrayType:
            hasArrayType = true
      if s.kind == nkProcDecl and s.procName == "main":
        for st in s.body.stmts:
          if st.kind == nkLet and st.init != nil:
            if st.init.kind == nkArrayLit:
              hasArrayLit = true
            if st.init.kind == nkIndex:
              hasIndex = true
    check hasArrayType, "parser: array[N, array[...]]"
    check hasArrayLit, "parser: литерал массива"
    check hasIndex, "parser: индексация a[i]"

group("unit"):
  block:
    let src = "type Fn = proc(x: int32): int32\n\n" &
              "proc main(): !void =\n" &
              "  let f: Fn = cast[Fn](nullPointer())\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var hasProcAlias = false
    var castNode: AstNode = nil
    for s in m.stmts:
      if s.kind == nkTypeDecl and s.declAlias and
         s.aliasTypeNode != nil and s.aliasTypeNode.kind == nkProcType:
        hasProcAlias = true
      if s.kind == nkProcDecl and s.procName == "main":
        for st in s.body.stmts:
          if st.kind == nkLet and st.init != nil and st.init.kind == nkCast:
            castNode = st.init
    check hasProcAlias, "parser: type Fn = proc(...)"
    check castNode != nil, "parser: cast[T](x) — nkCast"
    if castNode != nil:
      check castNode.castTypeNode != nil and
            castNode.castTypeNode.kind == nkTypeName, "parser: cast type node"
      check castNode.castOperand != nil, "parser: cast operand"

group("unit"):
  block:
    # addr/unsafeAddr: адрес lvalue — nkAddr; cast[ptr T](addr x) — вложенность.
    let src = "type Msg = object\n  code: int32\n\n" &
              "proc main(): !void =\n" &
              "  var buf: array[4, uint8] = [0, 0, 0, 0]\n" &
              "  let p = cast[ptr Msg](addr buf[0])\n" &
              "  discard p\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var addrNode: AstNode = nil
    var castAddrNode: AstNode = nil
    for s in m.stmts:
      if s.kind == nkProcDecl and s.procName == "main":
        for st in s.body.stmts:
          if st.kind == nkLet and st.init != nil and st.init.kind == nkCast and
             st.init.castOperand != nil and st.init.castOperand.kind == nkAddr:
            castAddrNode = st.init
            addrNode = st.init.castOperand
    check addrNode != nil, "parser: addr x — nkAddr"
    check castAddrNode != nil, "parser: cast[ptr T](addr x)"
    if addrNode != nil:
      check addrNode.addrOperand != nil and
            addrNode.addrOperand.kind == nkIndex,
            "parser: addr operand — buf[0]"
      check not addrNode.addrUnsafe, "parser: addr — не unsafeAddr"

    let src2 = "proc main(): !void =\n" &
               "  let x = 1\n" &
               "  let p = unsafeAddr x\n" &
               "  discard p\n"
    let m2 = parseModule(lex(src2, "t.conv"), "t.conv")
    var unsafeNode: AstNode = nil
    for s in m2.stmts:
      if s.kind == nkProcDecl and s.procName == "main":
        for st in s.body.stmts:
          if st.kind == nkLet and st.init != nil and st.init.kind == nkAddr:
            unsafeNode = st.init
    check unsafeNode != nil, "parser: unsafeAddr x — nkAddr"
    if unsafeNode != nil:
      check unsafeNode.addrUnsafe, "parser: unsafeAddr — флаг addrUnsafe"
      check unsafeNode.addrOperand != nil and
            unsafeNode.addrOperand.kind == nkIdent,
            "parser: unsafeAddr operand — x"

group("unit"):
  block:
    let entry = fixtures / "proc_values.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    var hasPlainRet = false
    var hasResultRet = false
    for t in prog.procTypes:
      if t.ret != nil and t.ret.kind == tyResult:
        hasResultRet = true
      elif t.ret != nil and t.ret.kind == tyIntN:
        hasPlainRet = true
    check hasPlainRet, "sema: proc-тип с plain-возвратом"
    check hasResultRet, "sema: proc-тип с !T-возвратом"
    let hirs = lowerProgram(prog)
    let c = emitC(prog, hirs)
    check "typedef int32_t (*" in c, "cgen: proc-typedef с реальным ret"
    let ri = c.find("u; } cvn_result_i32;")
    let pi = c.find("typedef cvn_result_i32 (*")
    check ri >= 0 and pi >= 0 and ri < pi,
          "cgen: result-typedef объявлен до proc-typedef"

group("unit"):
  block:
    let entry = fixtures / "cast_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    let c = emitC(prog, hirs)
    check "_Static_assert(sizeof(" in c, "cgen: cast — static_assert"
    check "memcpy(&" in c, "cgen: cast — побитовая реинтерпретация (memcpy)"

group("unit"):
  block:
    let entry = fixtures / "addr_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    var hasSlotAddr = false
    var hasPathAddr = false
    var hasElemAddr = false
    for hp in hirs:
      for ins in hp.instrs:
        case ins.op
        of hiAddrSlot: hasSlotAddr = true
        of hiPathAddr: hasPathAddr = true
        of hiElemAddr: hasElemAddr = true
        else: discard
    check hasSlotAddr, "lower: addr локальной — hiAddrSlot"
    check hasPathAddr, "lower: addr поля — hiPathAddr"
    check hasElemAddr, "lower: addr элемента — hiElemAddr"
    let c = emitC(prog, hirs)
    check "= &v" in c, "cgen: addr — &lvalue"

group("unit"):
  block:
    let entry = fixtures / "array_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    check prog.arrayTypes.len >= 3, "sema: array-типы зарегистрированы"
    var hasNested = false
    for t in prog.arrayTypes:
      if t.elem != nil and t.elem.kind == tyArray:
        hasNested = true
    check hasNested, "sema: вложенный array-тип зарегистрирован"
    let hirs = lowerProgram(prog)
    let c = emitC(prog, hirs)
    check "data[" in c, "cgen: array — struct-обёртка с data[N]"

group("unit"):
  block:
    let entry = fixtures / "types_float32.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    let c = emitC(prog, hirs)
    check "float " in c or "float;" in c, "cgen: float32 -> C float"

group("unit"):
  block:
    let entry = fixtures / "generics_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    var hasBox = false
    var hasPair = false
    for t in prog.objectTypes:
      if t.name == "Box[int]": hasBox = true
      if t.name == "Pair[int]": hasPair = true
    check hasBox, "sema: инстанцирован Box[int]"
    check hasPair, "sema: инстанцирован Pair[int]"
    var mono = 0
    for p in prog.procs:
      if "_g_" in p.cname: inc mono
    check mono >= 2, "sema: generic-процедуры мономорфизированы"

group("unit"):
  block:
    let src = "const A = 1\nconst\n  B: uint16 = 2\n\n" &
              "type\n  Color* = enum\n    red\n    green = 5\n" &
              "  Mode = enum fast, slow\n\n" &
              "proc main(): !void =\n  case A:\n  of 1, 2:\n    discard A\n" &
              "  else:\n    discard B\n"
    let m = parseModule(lex(src, "t.conv"), "t.conv")
    var consts = 0
    var enums = 0
    var enumItems = 0
    var caseNode: AstNode = nil
    for s in m.stmts:
      if s.kind == nkConst:
        inc consts
      if s.kind == nkTypeDecl and s.declEnum:
        inc enums
        enumItems += s.enumItems.len
      if s.kind == nkProcDecl and s.procName == "main":
        for st in s.body.stmts:
          if st.kind == nkCase:
            caseNode = st
    checkEq consts, 2, "parser: const"
    checkEq enums, 2, "parser: enum"
    checkEq enumItems, 4, "parser: члены enum"
    check caseNode != nil, "parser: case"
    if caseNode != nil:
      checkEq caseNode.caseArms.len, 2, "parser: ветви case"
      check caseNode.caseHasElse, "parser: else в case"
      checkEq caseNode.caseArms[0].armPatterns.len, 2, "parser: список of"

group("unit"):
  block:
    let entry = fixtures / "enum_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    var hasEnum = false
    for t in prog.enumTypes:
      if t.name == "Color":
        hasEnum = true
        checkEq t.enumItems.len, 3, "sema: члены enum в типе"
        checkEq t.enumItems[1].value, 5, "sema: явный ординал enum"
    check hasEnum, "sema: enum-тип зарегистрирован"

group("unit"):
  block:
    let entry = fixtures / "case_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    var hasJump = false
    var hasConst = false
    for hp in hirs:
      for ins in hp.instrs:
        if ins.op == hiJmpIfFalse:
          hasJump = true
        if ins.op in {hiConstInt, hiConstStr}:
          hasConst = true
    check hasJump, "lower: case понижен в ветвления"
    check hasConst, "lower: литералы case в HIR"

group("unit"):
  block:
    expectCvnError("E-NO-RETTYPE", proc () =
      discard parseModule(lex("proc f()\n  discard 1\n", "t.conv"), "t.conv"))

# ------------------------------------------------------ integration: sema/lower
proc helloOpts(): BuildOptions =
  BuildOptions(entry: root / "examples" / "hello.conv", profile: "system",
               searchPaths: @[stdlib], runtimePath: runtime)

group("unit"):
  block:
    let mods = loadProgram((root / "examples" / "hello.conv"), helloOpts())
    let prog = analyze(mods, helloOpts())
    checkEq prog.entryMain.name, "main", "sema: точка входа"
    checkEq prog.entryMain.typ.ret.kind, tyResult, "sema: main возвращает !T"
    checkEq prog.entryMain.typ.ret.elem.kind, tyVoid, "sema: main это !void"
    check prog.procs.len >= 4, "sema: stdlib-процедуры собраны"
    let hirs = lowerProgram(prog)
    check hirs.len >= 1, "lower: есть не-external процедуры"
    var mainHir: HirProc
    var hasMain = false
    for hp in hirs:
      if hp.symId == prog.entryMain.id:
        mainHir = hp
        hasMain = true
    check hasMain, "lower: main понижен"
    var hasDestroy = false
    if hasMain:
      for ins in mainHir.instrs:
        if ins.op in {hiDestroy, hiPathDestroy}:
          hasDestroy = true
    check hasDestroy, "lower: destroy понижен"
    checkEq prog.strings.len, 2, "lower: два строковых литерала"
    let csrc = emitC(prog, hirs)
    check "cvn_str_concat" in csrc, "cgen: вызов concat"
    check "cvn_io_println" in csrc, "cgen: вызов println"
    check "cvn_str_destroy" in csrc, "cgen: destroy"
    check "int main(void)" in csrc, "cgen: wrapper main"
    check "cvn_exec_run" notin csrc, "cgen: hello без executor"

group("unit"):
  block:
    let opts = helloOpts()
    let mods = loadProgram(opts.entry, opts)
    let prog = analyze(mods, opts)
    let allHirs = lowerProgram(prog)
    let hirs = pruneProgram(prog, allHirs)
    checkEq hirs.len, 1, "usage: hello — только main"
    let files = emitProgram(prog, hirs)
    var names: seq[string]
    for f in files:
      names.add f.name
    check "cvn_program.h" in names, "emitProgram: заголовок"
    check "cvn_types.h" in names, "emitProgram: types-заголовок"
    check "main.c" in names, "emitProgram: main.c"
    check "cvn_program.c" in names, "emitProgram: литералы"
    check "cvn_types.c" notin names, "emitProgram: нет пустых типов"
    var hasModule = false
    var hasModuleHeader = false
    for f in files:
      if f.name.startsWith("cvn_mod_") and f.name.endsWith(".c"):
        hasModule = true
      if f.name.startsWith("cvn_mod_") and f.name.endsWith(".h"):
        hasModuleHeader = true
      if f.name == "cvn_types.h":
        check "cvn_m_examples_hello_main" notin f.content,
              "emitProgram: types без прототипов"
    check hasModule, "emitProgram: модульная единица"
    check hasModuleHeader, "emitProgram: модульный заголовок"

# ------------------------------------------- unit: --lib (библиотека без main)
group("unit"):
  block:
    let entry = fixtures / "lib_export.conv"
    var opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    opts.lib = true
    let mods = loadProgram(entry, opts)
    let prog = analyze(mods, opts)
    check prog.entryMain.isNil, "lib: main не требуется"
    let allHirs = lowerProgram(prog)
    let hirs = pruneProgram(prog, allHirs)
    checkEq hirs.len, 1, "lib: ровно один корень (экспорт)"
    checkEq prog.syms[hirs[0].symId].name, "libValue", "lib: корень — экспорт"
    let files = emitProgram(prog, hirs)
    var libNames: seq[string]
    for f in files:
      libNames.add f.name
    check "main.c" notin libNames, "lib: main.c не генерируется"
    check "cvn_program.h" in libNames, "lib: агрегатор заголовков"
    var libHeader = ""
    for f in files:
      if f.name.startsWith("cvn_mod_") and f.name.endsWith(".h"):
        libHeader.add f.content
    check "libValue(void)" in libHeader, "lib: прототип экспорта"

group("unit"):
  block:
    # Реэкспорт: ABI-корнем становится процедура из другого модуля.
    let entry = fixtures / "lib_abi_facade.conv"
    var opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    opts.lib = true
    let mods = loadProgram(entry, opts)
    let prog = analyze(mods, opts)
    let roots = libRootIds(prog)
    checkEq roots.len, 1, "lib export from: один корень"
    if roots.len == 1:
      checkEq prog.syms[roots[0]].name, "implValue",
              "lib export from: корень — реэкспорт"

group("unit"):
  block:
    # Канонические имена модулей библиотек не смешиваются.
    let entry = fixtures / "lib_two_same.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[stdlib], runtimePath: runtime,
                            libraries: @[
                              LibraryRoot(name: "liba",
                                          root: absolutePath(fixtures / "liba")),
                              LibraryRoot(name: "libb",
                                          root: absolutePath(fixtures / "libb"))])
    let mods = loadProgram(entry, opts)
    var paths: seq[string]
    for m in mods: paths.add m.path
    check "liba/api" in paths, "library loader: канонический путь liba/api"
    check "libb/api" in paths, "library loader: канонический путь libb/api"

group("unit"):
  block:
    let entry = root / "examples" / "fibers.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[stdlib], runtimePath: runtime)
    let mods = loadProgram(entry, opts)
    let prog = analyze(mods, opts)
    let hirs = lowerProgram(prog)
    var hasSpawn = false
    for hp in hirs:
      for ins in hp.instrs:
        if ins.op == hiSpawn:
          hasSpawn = true
    check hasSpawn, "lower: spawn понижен"
    let csrc = emitC(prog, hirs)
    check "cvn_exec_run" in csrc, "cgen: исполнитель в main"
    check "cvn_spawn_entry_" in csrc, "cgen: spawn-thunk"
    check "cvn_task_await" in csrc, "cgen: await"

# ------------------------------------------------------------------- e2e: hello
let helloExe = tmp / "hello"
group("e2e-lang"):
  block:
    let b = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", helloExe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "e2e: hello собирается (" & b.output & ")"
    var exe = helloExe
    if not fileExists(exe) and fileExists(helloExe & ExeSuffix):
      exe = helloExe & ExeSuffix
    check fileExists(exe), "e2e: бинарник создан"
    if fileExists(exe):
      let r = run(exe, @[])
      checkEq r.code, 0, "e2e: hello exit code"
      checkEq r.output, "hello, convulsions\n", "e2e: hello stdout"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "hello.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "e2e: cvn run exit code"
    checkEq r.output, "hello, convulsions\n", "e2e: cvn run stdout"

group("e2e-lang"):
  block:
    # Без -o результат собирается в build/ рабочего каталога, а не в корень.
    let outDir = getCurrentDir() / "build"
    let outExe = outDir / ("hello" & ExeSuffix)
    let stray = getCurrentDir() / ("hello" & ExeSuffix)
    if fileExists(outExe):
      removeFile(outExe)
    if fileExists(stray):
      removeFile(stray)
    let r = run(cvn, @["build", root / "examples" / "hello.conv", "--quiet"])
    checkEq r.code, 0, "default out: сборка (" & r.output & ")"
    check fileExists(outExe), "default out: бинарник в build/"
    check not fileExists(stray), "default out: корень проекта чист"
    if fileExists(outExe):
      let rr = run(outExe, @[])
      checkEq rr.code, 0, "default out: запуск"
      checkEq rr.output, "hello, convulsions\n", "default out: stdout"
    # cvn run тоже не оставляет бинарник в корне.
    let runr = run(cvn, @["run", root / "examples" / "hello.conv", "--quiet"])
    checkEq runr.code, 0, "default run: запуск (" & runr.output & ")"
    checkEq runr.output, "hello, convulsions\n", "default run: stdout"
    check not fileExists(stray), "default run: корень проекта чист"

# ------------------------------------------------------------ e2e: print/fmt
group("e2e-lang"):
  block:
    let exe = tmp / "fmt_print"
    let b = run(cvn, @["build", root / "examples" / "fmt_print.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "print: сборка (" & b.output & ")"
    var realExe = exe
    if not fileExists(realExe) and fileExists(exe & ExeSuffix):
      realExe = exe & ExeSuffix
    if fileExists(realExe):
      let r = run(realExe, @[])
      checkEq r.code, 0, "print: exit code"
      checkEq r.output,
        "name = convulsions, port = 8080\n" &
        "8080 + 8080 = 16160\n" &
        "{debug} = true\n", "print: stdout"

group("e2e-lang"):
  block:
    let cases = [
      ("fmt_noarg", "try print(\"x = {}\")", "E-ARG-COUNT"),
      ("fmt_index", "try print(\"{2}\", 1, 2)", "E-ARG-COUNT"),
      ("fmt_type", "try print(\"{}\", 1.5)", "E-TYPE"),
      ("fmt_brace", "try print(\"{\", 1)", "E-FMT-PLACEHOLDER"),
    ]
    for item in cases:
      let (name, stmt, code) = item
      let src = tmp / (name & ".conv")
      writeFile(src, "{.profile: system.}\n\nproc main(): !void =\n  " &
                     stmt & "\n")
      let r = run(cvn, @["build", src, "--no-cache",
                         "--path=" & stdlib, "--runtime-path=" & runtime])
      check r.code != 0, "print negative: " & name & " не компилируется"
      check code in r.output, "print negative: " & name & ": код " & code

group("e2e-lang"):
  block:
    # Шаблон-переменная в v1 запрещён явно.
    let src = tmp / "fmt_dynamic.conv"
    writeFile(src, "{.profile: system.}\n\nproc main(): !void =\n" &
                   "  let t = \"x\"\n  try print(t, 1)\n")
    let r = run(cvn, @["build", src, "--no-cache",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    check r.code != 0, "print negative: динамический шаблон не компилируется"
    check "E-UNSUPPORTED" in r.output, "print negative: динамический шаблон"

# Стадии прогресса и выбор C-юнитов рантайма — поведение C-бэкенда:
# нативный путь не компилирует C, и этих строк в его выводе не бывает.
group("e2e-lang"):
  if testBackend == "c":
    # ------------------------------------------------------------ e2e: progress
    block:
      let exe = tmp / "progress_hello"
      let r = run(cvn, @["build", root / "examples" / "hello.conv",
                         "-o", exe,
                         "--path=" & stdlib, "--runtime-path=" & runtime])
      checkEq r.code, 0, "progress: сборка"
      check "cvn: [1/6] импорт модулей" in r.output, "progress: стадия 1"
      check "cvn: [6/6] компиляция C" in r.output, "progress: стадия 6"
      check "cvn: готово:" in r.output, "progress: итог"

    block:
      let exe = tmp / "progress_verbose"
      let r = run(cvn, @["build", root / "examples" / "hello.conv",
                         "-o", exe,
                         "--path=" & stdlib, "--runtime-path=" & runtime,
                         "--verbose"])
      checkEq r.code, 0, "progress verbose: сборка"
      check "модуль:" in r.output, "progress verbose: модули"
      check "команда cc:" in r.output, "progress verbose: команда cc"
      check "HIR" in r.output, "progress verbose: HIR"
      check "временный каталог:" in r.output,
            "progress verbose: temp"
      check "cvnrt_alloc_base.c" in r.output, "runtime: alloc выбран"
      check "cvnrt_fiber.c" notin r.output, "runtime: fiber не выбран"
      check "cvnrt_atomic.c" notin r.output, "runtime: atomic не выбран"
      check "cvnrt_net.c" notin r.output, "runtime: net не выбран"
      check "cvnrt_channel.c" notin r.output, "runtime: channel не выбран"
      check "cvnrt_seq.c" notin r.output, "runtime: seq не выбран"
      check "cvnrt_json.c" notin r.output, "runtime: json не выбран"
      check "cvnrt_file.c" notin r.output, "runtime: file не выбран"
      check "cvnrt_file_async.c" notin r.output,
            "runtime: file_async не выбран"
      check "cvnrt_fs.c" notin r.output, "runtime: fs не выбран"
      check "cvnrt_time.c" notin r.output, "runtime: time не выбран"
      check "cvnrt_random.c" notin r.output, "runtime: random не выбран"
      check "cvnrt_sqlite.c" notin r.output, "runtime: sqlite не выбран"
      check "cvnrt_dynlib.c" notin r.output, "runtime: dynlib не выбран"
      check "cvnrt_log.c" notin r.output, "runtime: log не выбран"
      check "cvnrt_regex.c" notin r.output, "runtime: regex не выбран"
      check "cvnrt_signal.c" notin r.output, "runtime: signal не выбран"
      check "cvnrt_args.c" notin r.output, "runtime: args не выбран"
      check "runtime: cvnrt_tls.c" notin r.output, "runtime: tls не выбран"
      check "runtime: cvnrt_crypto.c" notin r.output,
            "runtime: crypto не выбран"
      check "runtime: cvnrt_base64.c" notin r.output,
            "runtime: base64 не выбран"
      check "runtime: cvnrt_ws.c" notin r.output, "runtime: ws не выбран"

group("e2e-lang"):
  if testBackend == "c":
    # --------------------------------------------- гранулярность файлового I/O
    block:
      let exe = tmp / "file_sync_gran"
      let r = run(cvn, @["build", fixtures / "file_sync.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "file sync granularity: сборка (" & r.output & ")"
      check "cvnrt_file.c" in r.output, "runtime: file выбран для sync"
      check "cvnrt_file_async.c" notin r.output,
            "runtime: file_async не выбран без async"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: fiber не выбран для sync-файлов"

    block:
      let exe = tmp / "file_async_gran"
      let r = run(cvn, @["build", fixtures / "file_async.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "file async granularity: сборка (" & r.output & ")"
      check "cvnrt_file.c" in r.output, "runtime: file выбран для async"
      check "cvnrt_file_async.c" in r.output, "runtime: file_async выбран"
      check "cvnrt_fiber.c" in r.output, "runtime: fiber выбран для async"

    # ------------------------------------------------- гранулярность файловой системы
    block:
      let exe = tmp / "fs_gran"
      let r = run(cvn, @["build", fixtures / "fs_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "fs granularity: сборка (" & r.output & ")"
      check "cvnrt_fs.c" in r.output, "runtime: fs выбран"
      check "cvnrt_file.c" in r.output, "runtime: fs тянет file для тестового файла"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: fiber не нужен для sync-каталогов"

    # ---------------------------------------------------- гранулярность времени
    block:
      let exe = tmp / "time_gran"
      let r = run(cvn, @["build", fixtures / "time_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "time granularity: сборка (" & r.output & ")"
      check "cvnrt_time.c" in r.output, "runtime: time выбран"
      check "cvnrt_fs.c" notin r.output, "runtime: time не тянет fs"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: fiber не нужен для core/time"

    # -------------------------------------------------- гранулярность случайности
    block:
      let exe = tmp / "random_gran"
      let r = run(cvn, @["build", fixtures / "random_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "random granularity: сборка (" & r.output & ")"
      check "cvnrt_random.c" in r.output, "runtime: random выбран"
      check "cvnrt_fs.c" notin r.output, "runtime: random не тянет fs"
      check "cvnrt_time.c" notin r.output, "runtime: random не тянет time"

    # -------------------------------------------------- гранулярность crypto/base64
    block:
      let exe = tmp / "crypto_gran"
      let r = run(cvn, @["build", fixtures / "crypto_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "crypto granularity: сборка (" & r.output & ")"
      check "cvnrt_crypto.c" in r.output, "runtime: crypto выбран"
      check "cvnrt_base64.c" notin r.output, "runtime: crypto не тянет base64"
      check "cvnrt_ws.c" notin r.output, "runtime: crypto не тянет ws"

    block:
      let exe = tmp / "base64_gran"
      let r = run(cvn, @["build", fixtures / "base64_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "base64 granularity: сборка (" & r.output & ")"
      check "cvnrt_base64.c" in r.output, "runtime: base64 выбран"
      check "cvnrt_crypto.c" notin r.output, "runtime: base64 не тянет crypto"
      check "cvnrt_ws.c" notin r.output, "runtime: base64 не тянет ws"

    block:
      let exe = tmp / "ws_gran"
      let r = run(cvn, @["build", fixtures / "websocket_e2e.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "ws granularity: сборка (" & r.output & ")"
      check "cvnrt_ws.c" in r.output, "runtime: ws выбран"
      check "cvnrt_crypto.c" in r.output, "runtime: ws тянет crypto"
      check "cvnrt_base64.c" in r.output, "runtime: ws тянет base64"
      check "cvnrt_net.c" in r.output, "runtime: ws тянет net"

    # ---------------------------------------------------- гранулярность serial lane
    block:
      let exe = tmp / "lane_gran"
      let r = run(cvn, @["build", fixtures / "fiber_shared.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "lane granularity: сборка (" & r.output & ")"
      check "cvnrt_fiber.c" in r.output, "runtime: lane тянет fiber"
      check "cvnrt_atomic.c" notin r.output,
            "runtime: fiber_shared не тянет atomic"

    block:
      let exe = tmp / "atomic_gran"
      let r = run(cvn, @["build", fixtures / "atomic_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "atomic granularity: сборка (" & r.output & ")"
      check "cvnrt_atomic.c" in r.output, "runtime: atomic выбран"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: чистый atomic не тянет fiber"

    # ---------------------------------------------------- гранулярность SQLite
    block:
      let exe = tmp / "sqlite_gran"
      let r = run(cvn, @["build", fixtures / "sqlite_basic.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "sqlite granularity: сборка (" & r.output & ")"
      check "cvnrt_sqlite.c" in r.output, "runtime: sqlite выбран"
      check "cvnrt_fs.c" notin r.output, "runtime: sqlite не тянет fs"

    # ------------------------------------------------ гранулярность логирования
    block:
      let exe = tmp / "log_gran"
      let r = run(cvn, @["build", fixtures / "log_levels.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "log granularity: сборка (" & r.output & ")"
      check "cvnrt_log.c" in r.output, "runtime: log выбран"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: fiber не нужен для логов"
      check "cvnrt_file.c" notin r.output,
            "runtime: file не нужен для консольного лога"

    # ----------------------------------------------- гранулярность регулярных выражений
    block:
      let exe = tmp / "regex_gran"
      let r = run(cvn, @["build", fixtures / "regex_match.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "regex granularity: сборка (" & r.output & ")"
      check "cvnrt_regex.c" in r.output, "runtime: regex выбран"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: fiber не нужен для регулярных выражений"
      check "cvnrt_file.c" notin r.output,
            "runtime: file не нужен для регулярных выражений"

    # --------------------------------------------- гранулярность сигналов и shutdown
    block:
      let exe = tmp / "signal_gran"
      let r = run(cvn, @["build", fixtures / "shutdown_flag.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "signal granularity: сборка (" & r.output & ")"
      check "cvnrt_signal.c" in r.output, "runtime: signal выбран"
      check "cvnrt_fiber.c" in r.output,
            "runtime: сигналы требуют executor (awaitShutdown)"
      check "cvnrt_file.c" notin r.output,
            "runtime: file не нужен для сигналов"

    # ------------------------------------------------- гранулярность аргументов CLI
    block:
      let exe = tmp / "args_gran"
      let r = run(cvn, @["build", fixtures / "args_parse.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "args granularity: сборка (" & r.output & ")"
      check "cvnrt_args.c" in r.output, "runtime: args выбран"
      check "cvnrt_fiber.c" notin r.output,
            "runtime: аргументы не требуют executor"
      check "cvnrt_file.c" notin r.output,
            "runtime: file не нужен для аргументов"

# ------------------------------------------------- гранулярность TLS и mbedtls
group("e2e-net"):
  block:
    if not mbedtlsAvailable or testBackend != "c":
      echo "TLS-тесты пропущены: нет mbedtls или бэкенд не C"
    else:
      let exe = tmp / "tls_gran"
      let r = run(cvn, @["build", fixtures / "tls_echo.conv", "-o", exe,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--verbose"])
      checkEq r.code, 0, "tls granularity: сборка (" & r.output & ")"
      check "cvnrt_tls.c" in r.output, "runtime: tls выбран"
      check "cvnrt_net.c" in r.output, "runtime: tls требует net"
      check "cvnrt_file.c" notin r.output,
            "runtime: file не нужен для TLS"

group("e2e-net"):
  block:
    let exe = tmp / "progress_quiet"
    let r = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "progress quiet: сборка"
    check "cvn:" notin r.output, "progress quiet: без прогресса"

group("e2e-net"):
  block:
    let exe = tmp / "progress_conflict"
    let r = run(cvn, @["build", root / "examples" / "hello.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet", "--verbose"])
    checkEq r.code, 64, "progress conflict: exit code"
    check "E-CLI" in r.output, "progress conflict: E-CLI"

group("e2e-net"):
  block:
    let exe = tmp / "progress_error"
    let r = run(cvn, @["build", fixtures / "bad_unsupported.conv",
                       "-o", exe,
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq r.code, 1, "progress error: exit code"
    check "cvn: ошибка на этапе:" in r.output,
          "progress error: стадия ошибки"
    check "E-UNSUPPORTED" in r.output, "progress error: диагностика"

# ------------------------------------------------------------ e2e: --emit-c
group("cache"):
  block:
    let c1 = tmp / "c1"
    let c2 = tmp / "c2"
    let r1 = run(cvn, @["build", root / "examples" / "hello.conv",
                        "-o", tmp / "h1", "--emit-c=" & c1,
                        "--path=" & stdlib, "--runtime-path=" & runtime])
    let r2 = run(cvn, @["build", root / "examples" / "hello.conv",
                        "-o", tmp / "h2", "--emit-c=" & c2,
                        "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq r1.code, 0, "emit-c: первая сборка"
    checkEq r2.code, 0, "emit-c: вторая сборка"
    check fileExists(c1 / "main.c"), "emit-c: main.c создан"
    check fileExists(c1 / "cvn_program.h"), "emit-c: заголовок создан"
    var moduleFiles = 0
    for f in walkFiles(c1 / "cvn_mod_*.c"):
      inc moduleFiles
    check moduleFiles >= 1, "emit-c: модульный C создан"
    if fileExists(c1 / "main.c") and fileExists(c2 / "main.c"):
      checkEq readFile(c1 / "main.c"), readFile(c2 / "main.c"),
              "emit-c: детерминизм"

# ------------------------------------------------- e2e: кэш (одна холодная сборка)
group("cache"):
  block:
    ## Дорогая холодная сборка hello выполняется один раз; сценарии кэша
    ## работают на копиях. Проверки те же, но runtime не компилируется заново
    ## для каждого сценария.
    let base = tmp / "cache-base"
    if dirExists(base):
      removeDir(base)
    let warm = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                             "-o", tmp / "cache_base",
                             "--path=" & stdlib, "--runtime-path=" & runtime,
                             "--release", "--cache-dir=" & base, "--quiet"])
    checkEq warm.code, 0, "cache: базовая холодная сборка"

    proc copyCache(dst: string) =
      if dirExists(dst):
        removeDir(dst)
      if dirExists(base):
        copyDir(base, dst)

    let inc = tmp / "cache-incremental"
    copyCache(inc)
    let second = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                               "-o", tmp / "inc2",
                               "--path=" & stdlib, "--runtime-path=" & runtime,
                               "--release", "--cache-dir=" & inc, "--verbose"])
    checkEq second.code, 0, "cache: вторая сборка"
    check "cache hit:" in second.output, "cache: попадания"
    check "compile: cvnrt_core.c" notin second.output,
          "cache: runtime не перекомпилируется"
    check "compile: main.c" notin second.output,
          "cache: main не перекомпилируется"

    let clean = tmp / "cache-clean"
    copyCache(clean)
    let dry = runRaw(cvn, @["clean", "--cache-dir=" & clean, "--dry-run"])
    checkEq dry.code, 0, "clean: dry-run"
    check "dry-run" in dry.output, "clean: dry-run вывод"
    let r = runRaw(cvn, @["clean", "--cache-dir=" & clean,
                          "--older-than=0"])
    checkEq r.code, 0, "clean: удаление"
    var left = 0
    for f in walkFiles(clean / "src" / "*"):
      discard f
      inc left
    checkEq left, 0, "clean: src очищен"
    let b2 = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                           "-o", tmp / "cleancache2",
                           "--path=" & stdlib, "--runtime-path=" & runtime,
                           "--release", "--cache-dir=" & clean, "--quiet"])
    checkEq b2.code, 0, "clean: сборка после очистки"

    let limit = tmp / "cache-limit"
    copyCache(limit)
    let lim = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                            "-o", tmp / "cache_limit",
                            "--path=" & stdlib, "--runtime-path=" & runtime,
                            "--release", "--cache-dir=" & limit,
                            "--cache-max-size=1", "--quiet"])
    checkEq lim.code, 0, "cache max-size: сборка"

group("cache"):
  block:
    let cache = tmp / "cache-nocache"
    if dirExists(cache):
      removeDir(cache)
    let r = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                          "-o", tmp / "nocache",
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--release", "--cache-dir=" & cache, "--no-cache"])
    checkEq r.code, 0, "no-cache: сборка"
    check not dirExists(cache), "no-cache: cache-dir не создан"

group("cache"):
  block:
    let exe = tmp / "sel_fibers"
    let r = runRaw(cvn, @["build", root / "examples" / "fibers.conv",
                          "-o", exe,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--release", "--no-cache", "--verbose"])
    checkEq r.code, 0, "runtime fibers: сборка"
    check "cvnrt_fiber.c" in r.output, "runtime fibers: fiber выбран"
    check "cvnrt_channel.c" in r.output,
          "runtime fibers: channel выбран (канал в примере)"

group("cache"):
  block:
    let cache = tmp / "cache-active"
    if dirExists(cache):
      removeDir(cache)
    createDir(cache)
    writeFile(cache / ".active.999", "999")
    let r = runRaw(cvn, @["clean", "--cache-dir=" & cache,
                          "--older-than=0"])
    checkEq r.code, 1, "clean active: отказ"
    check "E-CACHE-BUSY" in r.output, "clean active: код"
    let f = runRaw(cvn, @["clean", "--cache-dir=" & cache,
                          "--older-than=0", "--force"])
    checkEq f.code, 0, "clean active: --force"

group("cache"):
  block:
    let single = tmp / "single.c"
    let r = runRaw(cvn, @["build", root / "examples" / "hello.conv",
                          "-o", tmp / "single_exe",
                          "--emit-c-single=" & single,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--release", "--quiet"])
    checkEq r.code, 0, "emit-c-single: сборка"
    check fileExists(single), "emit-c-single: файл создан"
    if fileExists(single):
      let text = readFile(single)
      check "int main(void)" in text, "emit-c-single: main"
      check "#include \"cvn_" notin text, "emit-c-single: без generated include"
      var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                   "-I", runtime, "-o", tmp / "single_manual", single] &
                 runtimeCs
      when defined(windows):
        args.add "-lws2_32"
      else:
        args.add "-pthread"
      let b = run("gcc", args)
      checkEq b.code, 0, "emit-c-single: компиляция (" & b.output & ")"
      if b.code == 0:
        let rr = run(tmp / "single_manual", @[])
        checkEq rr.code, 0, "emit-c-single: запуск"
        checkEq rr.output, "hello, convulsions\n", "emit-c-single: stdout"

# ------------------------------------------------------------- e2e: отрицательные
let negatives = [
  ("bad_tab.conv", "E-TAB"),
  ("bad_indent.conv", "E-INDENT"),
  ("bad_string.conv", "E-LEX-STRING"),
  ("bad_unsupported.conv", "E-UNSUPPORTED"),
  ("bad_import.conv", "E-IMPORT-NOT-FOUND"),
  ("bad_private.conv", "E-PRIVATE"),
  ("cycle_a.conv", "E-IMPORT-CYCLE"),
  ("bad_type.conv", "E-TYPE"),
  ("bad_arity.conv", "E-ARG-COUNT"),
  ("bad_undef.conv", "E-UNDEF"),
  ("bad_try.conv", "E-TYPE"),
  ("bad_unhandled.conv", "E-UNHANDLED-RESULT"),
  ("bad_discard.conv", "E-DISCARD-REQUIRED"),
  ("bad_user.conv", "E-PROFILE-CONFLICT"),
  ("bad_profile_kernel.conv", "E-PROFILE-CONFLICT"),
  ("bad_no_main.conv", "E-MAIN-MISSING"),
  ("bad_importc_body.conv", "E-UNSUPPORTED"),
  ("bad_dynlib_no_value.conv", "E-DYNLIB"),
  ("bad_dynlib_body.conv", "E-UNSUPPORTED"),
  ("bad_dynlib_generic.conv", "E-UNSUPPORTED"),
  ("bad_dynlib_propagate.conv", "E-UNSUPPORTED"),
  ("bad_stdcall_cdecl.conv", "E-CALLCONV"),
  ("bad_defer_return.conv", "E-DEFER-CTRL"),
  ("bad_dup.conv", "E-DUP-SYMBOL"),
  ("bad_no_rettype.conv", "E-NO-RETTYPE"),
  ("utf_char_escape_bad.conv", "E-LEX-ESCAPE"),
  ("utf_char_multibyte_bad.conv", "E-LEX-CHAR"),
  ("utf_rune_conv_bad.conv", "E-UNSUPPORTED"),
  ("utf_assert_type_bad.conv", "E-TYPE"),
  ("obj_private_read.conv", "E-PRIVATE"),
  ("obj_private_ctor.conv", "E-PRIVATE"),
  ("obj_let_mut.conv", "E-IMMUTABLE"),
  ("obj_valueparam_mut.conv", "E-IMMUTABLE"),
  ("obj_let_vararg.conv", "E-IMMUTABLE"),
  ("obj_dup_field.conv", "E-DUP-FIELD"),
  ("obj_unknown_field.conv", "E-FIELD"),
  ("obj_posargs.conv", "E-UNSUPPORTED"),
  ("obj_empty.conv", "E-TYPE"),
  ("obj_cycle.conv", "E-TYPE"),
  ("obj_objcmp.conv", "E-UNSUPPORTED"),
  ("obj_type_mismatch.conv", "E-TYPE"),
  ("obj_sizeof_bad.conv", "E-TYPE"),
  ("obj_opaque_ctor.conv", "E-UNSUPPORTED"),
  ("obj_ufcs_field_call.conv", "E-TYPE"),
  ("obj_create_int.conv", "E-UNSUPPORTED"),
  ("obj_create_value_type.conv", "E-TYPE"),
  ("obj_free_value.conv", "E-TYPE"),
  ("obj_free_nonalloc.conv", "E-UNDEF"),
  ("obj_ptr_rebind_let.conv", "E-IMMUTABLE"),
  ("obj_deref_nonptr.conv", "E-TYPE"),
  ("obj_index_unsupported.conv", "E-UNSUPPORTED"),
  ("import_all_private.conv", "E-UNDEF"),
  ("import_conflict.conv", "E-DUP-SYMBOL"),
  ("import_local_conflict.conv", "E-DUP-SYMBOL"),
  ("gen_bare_type.conv", "E-GENERIC-NEEDS-ARGS"),
  ("gen_arg_count.conv", "E-GENERIC-ARG-COUNT"),
  ("gen_partial.conv", "E-GENERIC-ARG-COUNT"),
  ("gen_cannot_infer.conv", "E-GENERIC-CANNOT-INFER"),
  ("gen_value.conv", "E-GENERIC-VALUE"),
  ("gen_type_value.conv", "E-GENERIC-VALUE"),
  ("gen_not_generic.conv", "E-GENERIC-NOT-GENERIC"),
  ("gen_constraint.conv", "E-UNSUPPORTED"),
  ("gen_static.conv", "E-UNSUPPORTED"),
  ("gen_value_cycle.conv", "E-TYPE"),
  ("gen_private_field.conv", "E-PRIVATE"),
  ("gen_index.conv", "E-UNSUPPORTED"),
  ("gen_depth.conv", "E-MONO-DEPTH"),
  ("fiber_spawn_noncall.conv", "E-SPAWN-CALL"),
  ("fiber_spawn_ctor.conv", "E-SPAWN-CALL"),
  ("fiber_spawn_builtin.conv", "E-SPAWN-CALL"),
  ("fiber_spawn_plain.conv", "E-SPAWN-RET"),
  ("fiber_spawn_var.conv", "E-SPAWN-VAR"),
  ("fiber_await_nontask.conv", "E-TYPE"),
  ("flow_bad_break.conv", "E-LOOP-CONTROL"),
  ("flow_bad_defer.conv", "E-DEFER-CONTROL"),
  ("flow_bad_cond.conv", "E-TYPE"),
  ("err_bad_coverage.conv", "E-CATCH-COVERAGE"),
  ("err_bad_try_void.conv", "E-TRY-NO-RESULT"),
  ("err_bad_propagate_void.conv", "E-PROPAGATE-RET"),
  ("err_bad_propagate_catch.conv", "E-CATCH-PROPAGATE"),
  ("err_catch_duplicate.conv", "E-DUP-CATCH"),
  ("err_catch_unknown.conv", "E-ERROR-CODE"),
  ("err_catch_else.conv", "E-CATCH-ELSE"),
  # этап 1 (Н1/Н2/Н3): fail принимает только ErrorCode; имена канонические.
  ("err_fail_numeric.conv", "E-FAIL-CODE"),
  ("err_fail_unknown.conv", "E-ERROR-CODE"),
  ("err_error_alias.conv", "E-ERROR-CODE"),
  ("err_code_arith.conv", "E-TYPE"),
  # этап 2 (Н15): очистка — последовательность вызовов, не альтернативный выход.
  ("err_defer_break.conv", "E-LOOP-CONTROL"),
  # этап 3 (Н10): builtin'ы ошибки только в catch; сообщение — литерал.
  ("err_error_builtin_outside.conv", "E-UNSUPPORTED"),
  ("err_fail_message_dynamic.conv", "E-FAIL-MESSAGE"),
  # битовые операторы: типы и 128-битные
  ("bits_bad_float.conv", "E-TYPE"),
  ("bits_bad_bool.conv", "E-TYPE"),
  ("bits_bad_mixed.conv", "E-TYPE"),
  ("bits_bad_distinct.conv", "E-TYPE"),
  ("bits_bad_string.conv", "E-TYPE"),
  ("bits_bad_not_bool.conv", "E-TYPE"),
  ("bits_bad_128.conv", "E-UNSUPPORTED"),
]

group("negatives"):
  for item in negatives:
    let file = item[0]
    let code = item[1]
    let r = run(cvn, @["build", fixtures / file, "-o", tmp / "neg",
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq r.code, 1, "neg " & file & ": exit code"
    check code in r.output, "neg " & file & ": ожидался " & code &
          ", вывод: " & r.output.strip

# ------------------------------------------------------- e2e: два defer (LIFO)
group("e2e-lang"):
  block:
    let exe = tmp / "defers"
    let b = run(cvn, @["build", fixtures / "pos_defers.conv", "-o", exe,
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 0, "defers: собирается (" & b.output & ")"
    var e = exe
    if not fileExists(e) and fileExists(exe & ExeSuffix):
      e = exe & ExeSuffix
    if fileExists(e):
      let r = run(e, @[])
      checkEq r.code, 0, "defers: exit code"
      checkEq r.output, "x\n", "defers: stdout"

# ----------------------------------------------------------- C-юниты UTF-8
group("c-units"):
  block:
    let ctest = tmp / ("test_utf" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_utf.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-unit: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-unit: запуск (" & r.output & ")"
      check "c-utf-ok" in r.output, "c-unit: маркер"

# ---------------------------------------------- C-юнит динамических библиотек
group("c-units"):
  block:
    let ctest = tmp / ("test_dynlib" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_dynlib.c",
                 dynlibObj[0]] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
      when defined(linux):
        args.add "-ldl"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-dynlib: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-dynlib: запуск (" & r.output & ")"
      check "c-dynlib-ok" in r.output, "c-dynlib: маркер"

# ------------------------------------------------------- C-юниты аллокаторов
group("c-units"):
  block:
    let ctest = tmp / ("test_alloc" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_alloc.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-alloc: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-alloc: запуск (" & r.output & ")"
      check "c-alloc-ok" in r.output, "c-alloc: маркер"

# ---------------------------------------------------------- C-юниты fiber
group("c-units"):
  block:
    let ctest = tmp / ("test_fiber" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_fiber.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-fiber: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-fiber: запуск (" & r.output & ")"
      check "c-fiber-ok" in r.output, "c-fiber: маркер"

# ------------------------------------------------------ C-юниты threads-потоков
group("c-units"):
  block:
    let ctest = tmp / ("test_thread" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_thread.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-thread: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-thread: запуск (" & r.output & ")"
      check "c-thread-ok" in r.output, "c-thread: маркер"

# ---------------------------------------------------------- C-юниты thread-sync
group("c-units"):
  block:
    let ctest = tmp / ("test_thread_sync" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_thread_sync.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-thread-sync: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-thread-sync: запуск (" & r.output & ")"
      check "c-thread-sync-ok" in r.output, "c-thread-sync: маркер"

# ---------------------------------------------------------- C-юниты sockets
group("c-units"):
  block:
    let ctest = tmp / ("test_net" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_net.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-net: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-net: запуск (" & r.output & ")"
      check "c-net-ok" in r.output, "c-net: маркер"

# ---------------------------------------------------------- C-юнит channel
group("c-units"):
  block:
    let ctest = tmp / ("test_channel" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_channel.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-channel: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-channel: запуск (" & r.output & ")"
      check "c-channel-ok" in r.output, "c-channel: маркер"

# ---------------------------------------------------------- C-юнит seq
group("c-units"):
  block:
    let ctest = tmp / ("test_seq" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_seq.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-seq: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-seq: запуск (" & r.output & ")"
      check "c-seq-ok" in r.output, "c-seq: маркер"

# ------------------------------------------------------------- C-юнит файлы
group("c-units"):
  block:
    let ctest = tmp / ("test_file" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_file.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-file: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-file: запуск (" & r.output & ")"
      check "c-file-ok" in r.output, "c-file: маркер"

# ------------------------------------------------- C-юнит файловая система
group("c-units"):
  block:
    let ctest = tmp / ("test_fs" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_fs.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-fs: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-fs: запуск (" & r.output & ")"
      check "c-fs-ok" in r.output, "c-fs: маркер"

# ------------------------------------------------------------- C-юнит часы
group("c-units"):
  block:
    let ctest = tmp / ("test_time" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_time.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-time: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-time: запуск (" & r.output & ")"
      check "c-time-ok" in r.output, "c-time: маркер"

# ------------------------------------------------------------- C-юнит sync
group("c-units"):
  block:
    let ctest = tmp / ("test_sync" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_sync.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-sync: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-sync: запуск (" & r.output & ")"
      check "c-sync-ok" in r.output, "c-sync: маркер"

# ------------------------------------------------------------ C-юнит panic
group("c-units"):
  block:
    let ctest = tmp / ("test_panic" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_panic.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-panic: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-panic: запуск (" & r.output & ")"
      check "c-panic-ok" in r.output, "c-panic: маркер"

# ---------------------------------------------------------- C-юнит случайность
group("c-units"):
  block:
    let ctest = tmp / ("test_random" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_random.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-random: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-random: запуск (" & r.output & ")"
      check "c-random-ok" in r.output, "c-random: маркер"

# ------------------------------------------------------------- C-юнит логи
group("c-units"):
  block:
    let ctest = tmp / ("test_log" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_log.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-log: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-log: запуск (" & r.output & ")"
      check "c-log-ok" in r.output, "c-log: маркер"

# ------------------------------------------------------- C-юнит регулярные выражения
group("c-units"):
  block:
    let ctest = tmp / ("test_regex" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_regex.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-regex: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-regex: запуск (" & r.output & ")"
      check "c-regex-ok" in r.output, "c-regex: маркер"

# --------------------------------------------------------- C-юнит crypto (SHA-1)
group("c-units"):
  block:
    let ctest = tmp / ("test_crypto" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_crypto.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-crypto: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-crypto: запуск (" & r.output & ")"
      check "c-crypto-ok" in r.output, "c-crypto: маркер"

# ------------------------------------------------------------- C-юнит base64
group("c-units"):
  block:
    let ctest = tmp / ("test_base64" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_base64.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-base64: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-base64: запуск (" & r.output & ")"
      check "c-base64-ok" in r.output, "c-base64: маркер"

# ----------------------------------------------------- C-юнит WebSocket-кодека
group("c-units"):
  block:
    let ctest = tmp / ("test_ws" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_ws.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-ws: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-ws: запуск (" & r.output & ")"
      check "c-ws-ok" in r.output, "c-ws: маркер"

# ----------------------------------------------- C-юнит serial-lane и задач
group("c-units"):
  block:
    let ctest = tmp / ("test_lane" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_lane.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-lane: сборка (" & b.output & ")"
    if b.code == 0:
      for workers in ["4", "1"]:
        let r = run(ctest, @[workers])
        checkEq r.code, 0, "c-lane: запуск workers=" & workers &
          " (" & r.output & ")"
        check "c-lane-ok" in r.output, "c-lane: маркер workers=" & workers

# ------------------------------------- C-юнит протокола парковки (этап 2)
# ~100 000 циклов park/wake в одном процессе: плоский spawn+await, вложенный
# await с воркера != 0, yield и таймер. Нарушение протокола рантайм убивает
# сам (инварианты), поэтому здесь достаточно проверить код возврата.
group("c-units"):
  block:
    let ctest = tmp / ("test_park" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_park.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-park: сборка (" & b.output & ")"
    if b.code == 0:
      for workers in ["8", "2"]:
        let r = run(ctest, @[workers])
        checkEq r.code, 0, "c-park: запуск workers=" & workers &
          " (" & r.output & ")"
        check "c-park-ok" in r.output, "c-park: маркер workers=" & workers

# ------------------------------- C-юнит этапа 5: простой и кража работы
# test_idle: программа спит 300 мс при 12 воркерах и должна потратить на это
# десятки мс CPU, а не сотни (до этапа 5 воркеры просыпались 100 раз в секунду).
# test_steal: пачка задач, порождённая одним воркером, обязана разойтись по
# нескольким воркерам.
group("c-units"):
  block:
    let idleExe = tmp / ("test_idle" & ExeSuffix)
    var idleArgs = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                     "-I", runtime, "-o", idleExe,
                     root / "tests" / "rt" / "test_idle.c"] & runtimeCs
    when defined(windows):
      idleArgs.add "-lws2_32"
    else:
      idleArgs.add "-pthread"
    let idleB = run("gcc", idleArgs)
    checkEq idleB.code, 0, "c-idle: сборка (" & idleB.output & ")"
    if idleB.code == 0:
      for workers in ["12", "4"]:
        let r = run(idleExe, @[workers])
        checkEq r.code, 0, "c-idle: запуск workers=" & workers &
          " (" & r.output & ")"
        check "c-idle-ok" in r.output, "c-idle: маркер workers=" & workers

group("c-units"):
  block:
    let stealExe = tmp / ("test_steal" & ExeSuffix)
    var stealArgs = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                      "-I", runtime, "-o", stealExe,
                      root / "tests" / "rt" / "test_steal.c"] & runtimeCs
    when defined(windows):
      stealArgs.add "-lws2_32"
    else:
      stealArgs.add "-pthread"
    let stealB = run("gcc", stealArgs)
    checkEq stealB.code, 0, "c-steal: сборка (" & stealB.output & ")"
    if stealB.code == 0:
      for workers in ["8", "2"]:
        # Под CVN_STATS=1 проверяется не только разлёт пачки, но и сам счётчик
        # краж: юнит заявляет `steals > 0` в шапке, поэтому это надо видеть в
        # сводке, а не принимать на веру.
        let stats = if workers == "8": "1" else: "0"
        withEnv("CVN_STATS", stats):
          let r = run(stealExe, @[workers])
          checkEq r.code, 0, "c-steal: запуск workers=" & workers &
            " (" & r.output & ")"
          check "c-steal-ok" in r.output, "c-steal: маркер workers=" & workers
          if workers == "8":
            let line = findStatsLine(r.output)
            check line.len > 0, "c-steal: строка cvn-stats"
            if line.len > 0:
              check statsInt(line, "steals") > 0,
                    "c-steal: работа снималась кражами"
              check statsInt(line, "spawned_serial") >= 1,
                    "c-steal: impure-блокиратор классифицирован как serial"
              check statsInt(line, "tasks_run_serial") >= 1,
                    "c-steal: лейн 0 действительно исполнял задачи"

# ------------------------------- C-юнит этапа 7: домены-пулы
# test_pool: таблица пулов и размеры, маршрутизация impure/lock-free задач по
# своему домену, свой serial lane у каждого домена (барьер изоляции), await и
# канал между доменами, освобождение записей. Отдельный режим arena-cross
# проверяет, что guard аллокатора отказывает в чужом домене (exit 3).
group("c-units"):
  block:
    let poolExe = tmp / ("test_pool" & ExeSuffix)
    var poolArgs = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                     "-I", runtime, "-o", poolExe,
                     root / "tests" / "rt" / "test_pool.c"] & runtimeCs
    when defined(windows):
      poolArgs.add "-lws2_32"
    else:
      poolArgs.add "-pthread"
    let poolB = run("gcc", poolArgs)
    checkEq poolB.code, 0, "c-pool: сборка (" & poolB.output & ")"
    if poolB.code == 0:
      for workers in ["6", "4"]:
        withEnv("CVN_STATS", "1"):
          let r = run(poolExe, @[workers])
          checkEq r.code, 0, "c-pool: запуск workers=" & workers &
            " (" & r.output & ")"
          check "c-pool-ok" in r.output, "c-pool: маркер workers=" & workers
          let line = findStatsLine(r.output)
          check line.len > 0, "c-pool: строка cvn-stats"
          if line.len > 0:
            checkEq statsInt(line, "pools"), 2, "c-pool: два домена в сводке"
            check statsInt(line, "pool_cross") > 0,
                  "c-pool: кросс-пуловые spawn учтены"
            checkEq statsInt(line, "pool_depth_total"), 0,
                    "c-pool: depth всех доменов вернулся к нулю"
      let guard = run(poolExe, @["arena-cross"])
      checkEq guard.code, 3, "c-pool: guard аллокатора завершает процесс"
      check "not thread-safe: created in pool 0, used in pool 1" in guard.output,
            "c-pool: guard называет домены"

# ----------------------------- C-юнит стоимости и жизненного цикла задачи
# 200 000 пар spawn+await+release, вложенные ожидания и отсоединённые задачи.
# Проверяется, что записи освобождаются (cvn_task_live_count) и что после
# shutdown не остаётся ни одной.
group("c-units"):
  block:
    let ctest = tmp / ("test_task_cost" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_task_cost.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-task-cost: сборка (" & b.output & ")"
    if b.code == 0:
      for workers in ["8", "2"]:
        let r = run(ctest, @[workers])
        checkEq r.code, 0, "c-task-cost: запуск workers=" & workers &
          " (" & r.output & ")"
        check "c-task-cost-ok" in r.output,
              "c-task-cost: маркер workers=" & workers

# ----------------------------------- C-юниты этапа 6: event loop (fd, таймеры)
# test_fdwait: 128 пар fd, готовность до и после парковки, второй ждущий на том
# же fd, закрытие из другой фибры. Под CVN_STATS=1 проверяется цена парковки
# (fd_regs + fd_conflicts == fd_waits: ровно один регистрационный syscall на
# взведение) и O(1) поиска задачи по fd (fd_probes на поиск).
group("c-units"):
  block:
    let ctest = tmp / ("test_fdwait" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_fdwait.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-fdwait: сборка (" & b.output & ")"
    if b.code == 0:
      for workers in ["4", "1"]:
        withEnv("CVN_STATS", "1"):
          let r = run(ctest, @["128", workers])
          checkEq r.code, 0, "c-fdwait: запуск workers=" & workers &
            " (" & r.output & ")"
          check "c-fdwait-ok" in r.output, "c-fdwait: маркер workers=" & workers
          let line = findStatsLine(r.output)
          check line.len > 0, "c-fdwait: строка cvn-stats"
          if line.len > 0:
            let waits = statsInt(line, "fd_waits")
            let regs = statsInt(line, "fd_regs")
            let conflicts = statsInt(line, "fd_conflicts")
            check waits > 0, "c-fdwait: парковки на fd были"
            # На Windows до этапа 6.2 живёт legacy WSAPoll-путь без
            # регистрационных syscall'ов, поэтому проверка включается только
            # когда юнит сообщил afd=1.
            when defined(windows):
              let afd = "afd=1" in r.output
            else:
              let afd = true
            if afd:
              check regs + conflicts == waits,
                    "c-fdwait: один регистрационный syscall на парковку (" &
                    $regs & " + " & $conflicts & " != " & $waits & ")"
              when defined(windows):
                checkEq statsInt(line, "io_polls"), 0,
                        "c-fdwait: AFD-путь не опрашивает WSAPoll"
            # O(1) по хешу fd — свойство POSIX-реестра; на Windows ожидания
            # хранятся списком активных AFD-опросов (их единицы).
            when not defined(windows):
              let lookups = statsInt(line, "fd_lookups")
              let probes = statsInt(line, "fd_probes")
              check lookups > 0, "c-fdwait: поиски fd были"
              check probes <= 4 * lookups,
                    "c-fdwait: поиск fd константный (" & $probes & " probes / " &
                    $lookups & " lookups)"

# test_timer_batch: 64 фибры паркуются на sleep одновременно. Loop обязан
# разобрать истёкшие таймеры пачкой и будить под одним захватом g_lock.
group("c-units"):
  block:
    let ctest = tmp / ("test_timer_batch" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_timer_batch.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-timer-batch: сборка (" & b.output & ")"
    if b.code == 0:
      withEnv("CVN_STATS", "1"):
        let r = run(ctest, @["64", "4"])
        checkEq r.code, 0, "c-timer-batch: запуск (" & r.output & ")"
        check "c-timer-batch-ok" in r.output, "c-timer-batch: маркер"
        check "timers=64" in r.output, "c-timer-batch: все таймеры заведены"
        let line = findStatsLine(r.output)
        check line.len > 0, "c-timer-batch: строка cvn-stats"
        if line.len > 0:
          let cmds = statsInt(line, "loop_cmds")
          let wakes = statsInt(line, "wake_writes")
          let rounds = statsInt(line, "loop_rounds")
          check cmds >= 64, "c-timer-batch: команды прошли через очередь (" &
                $cmds & ")"
          check wakes * 4 <= cmds * 3,
                "c-timer-batch: коалесинг пробуждений (" & $wakes & " записей / " &
                $cmds & " команд, порог 75%)"
          check wakes <= rounds + 2,
                "c-timer-batch: запись не опережает разбор (" & $wakes & " / " &
                $rounds & ")"

# ------------------------------------------------------------- C-юнит атомиков
group("c-units"):
  block:
    let ctest = tmp / ("test_atomic" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_atomic.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-atomic: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-atomic: запуск (" & r.output & ")"
      check "c-atomic-ok" in r.output, "c-atomic: маркер"

# -------------------------------------------------- C-юнит сигналов и shutdown
group("c-units"):
  block:
    let ctest = tmp / ("test_signal" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_signal.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-signal: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-signal: запуск (" & r.output & ")"
      check "c-signal-ok" in r.output, "c-signal: маркер"

# ------------------------------------------------------ C-юнит аргументов CLI
group("c-units"):
  block:
    let ctest = tmp / ("test_args" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_args.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-args: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-args: запуск (" & r.output & ")"
      check "c-args-ok" in r.output, "c-args: маркер"

# ------------------------------------------------------------- C-юнит TLS
group("c-units"):
  block:
    if not mbedtlsAvailable:
      echo "TLS-тесты пропущены: mbedtls не найден"
    else:
      let ctest = tmp / ("test_tls" & ExeSuffix)
      var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                   "-I", runtime, "-o", ctest,
                   root / "tests" / "rt" / "test_tls.c"] & runtimeCsAll &
                 mbedtlsFlags(mbedtlsDir)
      when defined(windows):
        args.add "-lws2_32"
      else:
        args.add "-pthread"
        when defined(linux):
          args.add "-ldl"
      let b = run("gcc", args)
      checkEq b.code, 0, "c-tls: сборка (" & b.output & ")"
      if b.code == 0:
        let r = run(ctest, @[])
        checkEq r.code, 0, "c-tls: запуск (" & r.output & ")"
        check "c-tls-ok" in r.output, "c-tls: маркер"

# ---------------------------------------------------------------- e2e: файлы
group("e2e-runtime"):
  block:
    let b = buildFixture("file_sync.conv", "file_sync")
    checkEq b.code, 0, "file sync: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "file sync: exit code (" & r.output & ")"
      checkEq r.output, "file-sync-ok\n", "file sync: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("file_async.conv", "file_async", @["--fiber-workers=1"])
    checkEq b.code, 0, "file async: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "file async: exit code (" & r.output & ")"
      checkEq r.output, "file-async-ok\n", "file async: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("file_async_solo.conv", "file_async_solo")
    checkEq b.code, 0, "file async solo: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "file async solo: exit code (" & r.output & ")"
      checkEq r.output, "file-async-solo-ok\n", "file async solo: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("file_errors.conv", "file_errors", @["--debug"])
    checkEq b.code, 0, "file errors: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "file errors: exit code (" & r.output & ")"
      checkEq r.output, "file-errors-ok\n", "file errors: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("file_helpers.conv", "file_helpers", @["--debug"])
    checkEq b.code, 0, "file helpers: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "file helpers: exit code (" & r.output & ")"
      checkEq r.output, "file-helpers-ok\n", "file helpers: stdout"

# ------------------------------------------------------- e2e: файловая система
group("e2e-runtime"):
  block:
    let b = buildFixture("fs_basic.conv", "fs_basic", @["--debug"])
    checkEq b.code, 0, "fs basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "fs basic: exit code (" & r.output & ")"
      checkEq r.output, "fs-basic-ok\n", "fs basic: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("fs_find.conv", "fs_find", @["--debug"])
    checkEq b.code, 0, "fs find: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "fs find: exit code (" & r.output & ")"
      checkEq r.output, "fs-find-ok\n", "fs find: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("fs_errors.conv", "fs_errors", @["--debug"])
    checkEq b.code, 0, "fs errors: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "fs errors: exit code (" & r.output & ")"
      checkEq r.output, "fs-errors-ok\n", "fs errors: stdout"

# ------------------------------------------------------------ e2e: время
group("e2e-runtime"):
  block:
    let b = buildFixture("time_basic.conv", "time_basic", @["--debug"])
    checkEq b.code, 0, "time basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "time basic: exit code (" & r.output & ")"
      checkEq r.output, "time-basic-ok\n", "time basic: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("time_format.conv", "time_format", @["--debug"])
    checkEq b.code, 0, "time format: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "time format: exit code (" & r.output & ")"
      checkEq r.output, "time-format-ok\n", "time format: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("time_span.conv", "time_span", @["--debug"])
    checkEq b.code, 0, "time span: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "time span: exit code (" & r.output & ")"
      checkEq r.output, "time-span-ok\n", "time span: stdout"

# ------------------------------------------------------- e2e: типы и distinct
group("e2e-lang"):
  for item in [("types_int.conv", "types_int", "types-int-ok\n"),
               ("types_float.conv", "types_float", "types-float-ok\n"),
               ("types_float32.conv", "types_float32", "types-float32-ok\n"),
               ("types_wide.conv", "types_wide", "types-wide-ok\n"),
               ("bits_ops.conv", "bits_ops", "bits-ops-ok\n"),
               ("core_math_scalars.conv", "core_math_scalars", "math-scalars-ok\n"),
               ("core_math_vec2.conv", "core_math_vec2", "math-vec2-ok\n"),
               ("core_math_mat.conv", "core_math_mat", "math-mat-ok\n"),
               ("core_math_quat.conv", "core_math_quat", "math-quat-ok\n"),
               ("core_xml.conv", "core_xml", "core-xml-ok\n"),
               ("core_zlib.conv", "core_zlib", "core-zlib-ok\n"),
               ("core_zip.conv", "core_zip", "core-zip-ok\n"),
               ("distinct_basic.conv", "distinct_basic", "distinct-basic-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

# ------------------------------------------------------------- e2e: массивы
group("e2e-lang"):
  for item in [("array_basic.conv", "array_basic", "array-basic-ok\n"),
               ("array_enum.conv", "array_enum", "array-enum-ok\n"),
               ("array_edge.conv", "array_edge", "array-edge-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

# ------------------------------------------------ e2e: proc-values и cast
group("e2e-lang"):
  for item in [("proc_values.conv", "proc_values", "proc-values-ok\n"),
               ("cast_basic.conv", "cast_basic", "cast-basic-ok\n"),
               ("addr_basic.conv", "addr_basic", "addr-basic-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("ffi_procptr.conv", "ffi_procptr",
                         @["--debug",
                           "--extra-c=" & (fixtures / "ffi_procptr.c"),
                           "--cflags=-I" & fixtures])
    checkEq b.code, 0, "ffi_procptr: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "ffi_procptr: exit code (" & r.output & ")"
      checkEq r.output, "ffi-procptr-ok\n", "ffi_procptr: stdout"


group("e2e-lang"):
  for item in [("types_range.conv", "E-LITERAL-RANGE"),
               ("types_wide_overflow.conv", "E-LITERAL-RANGE"),
               ("types_mixed.conv", "E-TYPE"),
               ("types_float_mod.conv", "E-TYPE"),
               ("distinct_errors.conv", "E-TYPE"),
               ("distinct_mix.conv", "E-TYPE"),
               ("distinct_base_errors.conv", "E-DISTINCT-BASE"),
               ("const_dup.conv", "E-DUP-SYMBOL"),
               ("const_assign.conv", "E-IMMUTABLE"),
               ("const_nonconst.conv", "E-CONST-EXPR"),
               ("const_object.conv", "E-CONST-TYPE"),
               ("const_range.conv", "E-LITERAL-RANGE"),
               ("const_overflow.conv", "E-CONST-EXPR"),
               ("enum_dup_name.conv", "E-DUP-SYMBOL"),
               ("enum_dup_value.conv", "E-ENUM-VALUE"),
               ("enum_json.conv", "E-JSON-TYPE"),
               ("enum_generic.conv", "E-UNSUPPORTED"),
               ("enum_builtin.conv", "E-ENUM-NAME"),
               ("case_type.conv", "E-CASE-TYPE"),
               ("case_pattern.conv", "E-CASE-PATTERN"),
               ("case_mismatch.conv", "E-CASE-TYPE"),
               ("case_syntax.conv", "E-PARSE"),
               ("array_bad_len.conv", "E-ARRAY-LEN"),
               ("array_lit_mismatch.conv", "E-ARRAY-LEN"),
               ("array_mixed.conv", "E-ARRAY-LIT"),
               ("array_enum_gap.conv", "E-ARRAY-ENUM"),
               ("array_index_type.conv", "E-ARRAY-INDEX"),
               ("array_bounds.conv", "E-ARRAY-BOUNDS"),
               ("array_elem_void.conv", "E-ARRAY-ELEM"),
               ("array_cmp.conv", "E-UNSUPPORTED"),
               ("array_ptr_index.conv", "E-UNSUPPORTED"),
               ("array_arith.conv", "E-TYPE"),
               ("cast_bad_size.conv", "E-CAST-SIZE"),
               ("cast_void.conv", "E-TYPE"),
               ("cast_result.conv", "E-TYPE"),
               ("proc_value_bad_sig.conv", "E-TYPE"),
               ("proc_value_cmp.conv", "E-UNSUPPORTED"),
               ("proc_type_bad_param.conv", "E-TYPE"),
               ("addr_temporary.conv", "E-NOT-ADDRESSABLE"),
               ("addr_const.conv", "E-NOT-ADDRESSABLE"),
               ("addr_immutable.conv", "E-IMMUTABLE"),
               ("addr_pure.conv", "E-PURE")]:
    let b = buildFixture(item[0], item[0].splitFile.name)
    checkEq b.code, 1, item[0] & ": ожидалась ошибка сборки"
    check item[1] in b.output, item[0] & ": код ошибки"

# ------------------------------------------------------------ e2e: случайность
group("e2e-runtime"):
  block:
    let b = buildFixture("random_basic.conv", "random_basic", @["--debug"])
    checkEq b.code, 0, "random basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "random basic: exit code (" & r.output & ")"
      checkEq r.output, "random-basic-ok\n", "random basic: stdout"

# ------------------------------------------------------- e2e: HTML и строки
group("e2e-runtime"):
  for item in [("html_escape.conv", "html_escape", "html-escape-ok\n"),
               ("html_template.conv", "html_template", "html-template-ok\n"),
               ("string_helpers.conv", "string_helpers", "string-helpers-ok\n"),
               ("query_basic.conv", "query_basic", "query-basic-ok\n"),
               ("mime_basic.conv", "mime_basic", "mime-basic-ok\n"),
               ("static_security.conv", "static_security",
                "static-security-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

# ------------------------------------------------------- e2e: static files
group("e2e-runtime"):
  block:
    let b = buildFixture("static_basic.conv", "static_basic", @["--debug"])
    checkEq b.code, 0, "static basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "static basic: exit code (" & r.output & ")"
      checkEq r.output, "static-basic-ok\n", "static basic: stdout"

# ------------------------------------------------------- e2e: when defined
group("e2e-lang"):
  block:
    let off = buildFixture("when_basic.conv", "when_basic_off", @["--debug"])
    checkEq off.code, 0, "when basic off: собирается (" & off.output & ")"
    if off.code == 0:
      let r = run(off.exe, @[])
      checkEq r.code, 0, "when basic off: exit code (" & r.output & ")"
      checkEq r.output, "when-default-ok\n", "when basic off: stdout"

    let on = buildFixture("when_basic.conv", "when_basic_on",
                          @["--debug", "--define=cvn_test"])
    checkEq on.code, 0, "when basic on: собирается (" & on.output & ")"
    if on.code == 0:
      let r = run(on.exe, @[])
      checkEq r.code, 0, "when basic on: exit code (" & r.output & ")"
      checkEq r.output, "when-test-ok\n", "when basic on: stdout"

    # Профиль system обязан выставлять одноимённый define.
    let prof = buildFixture("when_profile_system.conv", "when_profile_system",
                            @["--debug"])
    checkEq prof.code, 0, "when profile system: собирается (" & prof.output & ")"
    if prof.code == 0:
      let r = run(prof.exe, @[])
      checkEq r.code, 0, "when profile system: exit code (" & r.output & ")"
      checkEq r.output, "system-define-ok\n", "when profile system: stdout"

group("e2e-lang"):
  block:
    for item in [("off", "when-top-default-ok\n", @["--debug"]),
                 ("on", "when-top-test-ok\n",
                  @["--debug", "--define=cvn_test"])]:
      let b = buildFixture("when_top.conv", "when_top_" & item[0], item[2])
      checkEq b.code, 0, "when top " & item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, "when top " & item[0] & ": exit code (" & r.output & ")"
        checkEq r.output, item[1], "when top " & item[0] & ": stdout"

group("e2e-lang"):
  block:
    for item in [("off", "when-import-beta-ok\n", @["--debug"]),
                 ("on", "when-import-alpha-ok\n",
                  @["--debug", "--define=cvn_test"])]:
      let b = buildFixture("when_imports.conv", "when_imports_" & item[0], item[2])
      checkEq b.code, 0, "when imports " & item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, "when imports " & item[0] & ": exit code (" & r.output & ")"
        checkEq r.output, item[1], "when imports " & item[0] & ": stdout"

group("e2e-lang"):
  block:
    let on = buildFixture("when_import_missing.conv", "when_import_missing_on",
                          @["--debug", "--define=cvn_test"])
    checkEq on.code, 0, "when import missing on: собирается (" & on.output & ")"
    if on.code == 0:
      let r = run(on.exe, @[])
      checkEq r.code, 0, "when import missing on: exit code (" & r.output & ")"
      checkEq r.output, "alpha\n", "when import missing on: stdout"
    let off = buildFixture("when_import_missing.conv", "when_import_missing_off",
                           @["--debug"])
    checkEq off.code, 1, "when import missing off: ожидалась ошибка"
    check "E-IMPORT-NOT-FOUND" in off.output,
          "when import missing off: код ошибки"

group("e2e-lang"):
  block:
    let on = buildFixture("when_dead_code.conv", "when_dead_code_on",
                          @["--debug", "--define=cvn_test"])
    checkEq on.code, 0, "when dead code on: собирается (" & on.output & ")"
    if on.code == 0:
      let r = run(on.exe, @[])
      checkEq r.code, 0, "when dead code on: exit code (" & r.output & ")"
      checkEq r.output, "when-dead-ok\n", "when dead code on: stdout"
    let off = buildFixture("when_dead_code.conv", "when_dead_code_off",
                           @["--debug"])
    checkEq off.code, 1, "when dead code off: ожидалась ошибка"
    check "E-UNDEF" in off.output, "when dead code off: код ошибки"

group("e2e-lang"):
  block:
    for item in [("off", @["--debug"]),
                 ("on", @["--debug", "--define=cvn_test"])]:
      let b = buildFixture("when_pragma.conv", "when_pragma_" & item[0], item[1])
      checkEq b.code, 0, "when pragma " & item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, "when pragma " & item[0] & ": exit code (" & r.output & ")"
        checkEq r.output, "when-pragma-ok\n", "when pragma " & item[0] & ": stdout"

group("e2e-lang"):
  block:
    for os in ["windows", "linux", "macosx", "other"]:
      let b = buildFixture("when_os.conv", "when_os_" & os,
                           @["--debug", "--target-os=" & os])
      checkEq b.code, 0, "when os " & os & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, "when os " & os & ": exit code (" & r.output & ")"
        checkEq r.output, "when-os-" & os & "-ok\n", "when os " & os & ": stdout"

group("e2e-lang"):
  for item in [("when_bad_cond.conv", "E-WHEN-COND"),
               ("when_bad_defined.conv", "E-WHEN-COND")]:
    let b = buildFixture(item[0], item[0].splitFile.name)
    checkEq b.code, 1, item[0] & ": ожидалась ошибка сборки"
    check item[1] in b.output, item[0] & ": код ошибки"

# -------------------------------------------------------- e2e: const/enum/case
group("e2e-lang"):
  for item in [("const_basic.conv", "const_basic", "const-basic-ok\n"),
               ("const_module.conv", "const_module", "const-module-ok\n"),
               ("enum_basic.conv", "enum_basic", "enum-basic-ok\n"),
               ("enum_module.conv", "enum_module", "enum-module-ok\n"),
               ("case_basic.conv", "case_basic",
                "char-ok\nstring-ok\nbool-ok\nenum-ok\nnested-ok\n" &
                "dup-first\ncase-basic-ok\n"),
               ("case_control.conv", "case_control",
                "control-default\ncase-control-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("case_control.conv", "case_control_test",
                         @["--debug", "--define=cvn_test"])
    checkEq b.code, 0, "case control test: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "case control test: exit code (" & r.output & ")"
      checkEq r.output, "control-test\ncase-control-ok\n",
               "case control test: stdout"

# ------------------------------------------- e2e: crypto, base64 и WebSocket
group("e2e-net"):
  for item in [("crypto_basic.conv", "crypto_basic", "crypto-basic-ok\n"),
               ("base64_basic.conv", "base64_basic", "base64-basic-ok\n"),
               ("websocket_e2e.conv", "websocket_e2e", "websocket-e2e-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-net"):
  block:
    let b = run(cvn, @["build", root / "examples" / "ws_echo.conv",
                       "-o", tmp / ("ws_echo" & ExeSuffix),
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq b.code, 0, "ws echo example: собирается (" & b.output & ")"

# ------------------------------------- e2e: serial lane, pure, lockfree, atomic
group("e2e-runtime"):
  block:
    let items = [("fiber_shared.conv", "fiber_shared", "fiber-shared-ok\n",
                  @["--debug", "--fiber-workers=4"]),
                 ("fiber_parallel.conv", "fiber_parallel",
                  "fiber-parallel-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("pure_basic.conv", "pure_basic", "pure-basic-ok\n",
                  @["--debug", "--fiber-workers=4"]),
                 ("lockfree_trusted.conv", "lockfree_trusted",
                  "lockfree-trusted-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("parallel_buffer_split.conv", "parallel_buffer_split",
                  "parallel-buffer-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("parallel_overlap.conv", "parallel_overlap",
                  "overlap-serial-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("parallel_parent_touch.conv", "parallel_parent_touch",
                  "parent-touch-serial-ok\n",
                  @["--debug", "--fiber-workers=4"]),
                 ("parallel_io_task.conv", "parallel_io_task",
                  "task-left\ntask-right\nio-task-done\n",
                  @["--debug", "--fiber-workers=4"]),
                 ("parallel_alloc_task.conv", "parallel_alloc_task",
                  "alloc-task-serial-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("task_detached.conv", "task_detached",
                  "detached-ran\ndetached-ok\n",
                  @["--debug", "--fiber-workers=4"]),
                 ("channel_stress.conv", "channel_stress",
                  "channel-stress-ok\n", @["--debug", "--fiber-workers=4"]),
                 ("atomic_basic.conv", "atomic_basic", "atomic-basic-ok\n",
                  @["--debug"]),
                 ("threads_explicit.conv", "threads_explicit",
                  "threads-explicit-ok\n", @["--debug"]),
                 ("threads_when.conv", "threads_when", "threads-when-ok\n",
                  @["--debug", "--define=cvn_test"]),
                 ("threads_os.conv", "threads_os", "threads-os-ok\n",
                  @["--debug"]),
                 ("os_common.conv", "os_common", "os-common\n",
                  @["--debug"]),
                 ("os_threads.conv", "os_threads", "os-threads-ok\n",
                  @["--debug"]),
                 ("os_panic.conv", "os_panic", "os-panic-ok\n",
                  @["--debug"]),
                 ("os_detach.conv", "os_detach", "os-detach-ok\n",
                  @["--debug"]),
                 ("os_cond.conv", "os_cond", "os-cond-ok\n",
                  @["--debug"]),
                 ("os_sem.conv", "os_sem", "os-sem-ok\n",
                  @["--debug"]),
                 ("os_once.conv", "os_once", "os-once-ok\n",
                  @["--debug"]),
                 ("os_common_imports.conv", "os_common_imports",
                  "os-common-ok\n", @["--debug"])]
    for item in items:
      let b = buildFixture(item[0], item[1], item[3])
      checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
        checkEq r.output, item[2], item[0] & ": stdout"

# Этап 4: канал ёмкости 1 должен парковать стороны, а не крутить уступку через
# event loop. Признак — парковки есть, а поток loop почти не просыпался.
group("e2e-runtime"):
  block:
    let b = buildFixture("channel_stress.conv", "channel_stress_stats",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "channel_stress(stats): собирается (" & b.output & ")"
    if b.code == 0:
      withEnv("CVN_STATS", "1"):
        let r = run(b.exe, @[])
        checkEq r.code, 0, "channel_stress(stats): exit code"
        let line = findStatsLine(r.output)
        check line.len > 0, "channel_stress(stats): строка cvn-stats"
        check statsInt(line, "parks") > 1000,
              "channel_stress: стороны действительно парковались"
        check statsInt(line, "wake_writes") == 0,
              "channel_stress: event loop не участвовал в передачах"

# Изоляция аргументов: доказанная изоляция уводит в параллельную линию,
# недоказанная — оставляет в serial (fail-closed). Проверяется по счётчикам,
# а не по времени: вердикт детерминирован.
group("e2e-runtime"):
  block:
    let cases = [("parallel_buffer_split.conv", true),
                 ("parallel_overlap.conv", false),
                 ("parallel_parent_touch.conv", false),
                 ("parallel_alloc_task.conv", false)]
    for item in cases:
      let b = buildFixture(item[0], item[0].splitFile.name,
                           @["--debug", "--fiber-workers=4"])
      checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        withEnv("CVN_STATS", "1"):
          let r = run(b.exe, @[])
          checkEq r.code, 0, item[0] & ": exit code"
          let line = findStatsLine(r.output)
          check line.len > 0, item[0] & ": строка cvn-stats"
          let par = statsInt(line, "tasks_run_parallel")
          if item[1]:
            check par > 0, item[0] & ": задача должна идти параллельно"
          else:
            checkEq par, 0, item[0] & ": задача обязана остаться в serial lane"


# --------------------------------------------------- e2e: примеры threads-режима
group("e2e-runtime"):
  for item in [("threads.conv", "threads", "os-threads-ok\n"),
               ("threads_sync.conv", "threads_sync", "threads-sync-ok\n"),
               ("threads_panic.conv", "threads_panic", "threads-panic-ok\n")]:
    let exe = tmp / item[1]
    let b = run(cvn, @["build", root / "examples" / item[0],
                       "-o", exe, "--debug",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "example " & item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "example " & item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], "example " & item[0] & ": stdout"

# ------------------------------------------------ e2e: негативы прагм/чистоты
group("negatives"):
  block:
    let items = [("threads_unknown.conv", "E-THREADS-MODE"),
                 ("threads_old_name.conv", "E-THREADS-MODE"),
                 ("threads_old_raw.conv", "E-THREADS-MODE"),
                 ("threads_tasks.conv", "E-THREADS-UNSUPPORTED"),
                 ("threads_off.conv", "E-THREADS-UNSUPPORTED"),
                 ("bad_spawn_threads.conv", "E-SPAWN-THREADS"),
                 ("bad_await_threads.conv", "E-AWAIT-THREADS"),
                 ("bad_pool_threads.conv", "E-POOL-THREADS"),
                 ("bad_pool_proc_threads.conv", "E-POOL-THREADS"),
                 ("bad_threads_conflict_threads.conv", "E-THREADS-CONFLICT"),
                 ("bad_threads_conflict_common.conv", "E-THREADS-CONFLICT"),
                 ("bad_fiber_import_threads.conv", "E-THREADS-CONFLICT"),
                 ("bad_threads_import_fiber.conv", "E-THREADS-CONFLICT"),
                 ("bad_async_file_threads.conv", "E-THREADS-CONFLICT"),
                 ("threads_dup.conv", "E-DUP-PRAGMA"),
                 ("threads_after_import.conv", "E-PARSE"),
                 ("pure_ptr.conv", "E-PURE"),
                 ("pure_slice.conv", "E-PURE"),
                 ("pure_string_param.conv", "E-PURE"),
                 ("pure_var_param.conv", "E-PURE"),
                 ("pure_return_string.conv", "E-PURE"),
                 ("pure_spawn.conv", "E-PURE"),
                 ("pure_conflict.conv", "E-PURE"),
                 ("pure_io.conv", "E-PURE"),
                 ("pure_atomic.conv", "E-PURE"),
                 ("pure_alloc.conv", "E-PURE"),
                 ("parallel_pragma_alloc.conv", "E-PARALLEL"),
                 ("parallel_pragma_conflict.conv", "E-PARALLEL"),
                 ("parallel_pragma_overlap.conv", "E-PARALLEL"),
                 ("task_double_await.conv", "E-AWAIT-ONCE"),
                 ("task_leak_handle.conv", "E-AWAIT-ONCE"),
                 ("pool_unknown.conv", "E-POOL"),
                 ("pool_bad_name.conv", "E-POOL"),
                 ("pool_size_on_proc.conv", "E-POOL"),
                 ("pool_reserved_main.conv", "E-POOL"),
                 ("pool_size_sum.conv", "E-POOL"),
                 ("pool_size_conflict.conv", "E-POOL"),
                 ("pool_xfer_window.conv", "E-POOL-XFER"),
                 ("pool_xfer_overlap.conv", "E-POOL-XFER"),
                 ("pool_call_sync.conv", "E-POOL-CALL"),
                 ("domain_range.conv", "E-POOL-RANGE"),
                 ("domain_var.conv", "E-POOL"),
                 ("domain_bad_spec.conv", "E-POOL"),
                 ("domain_merge.conv", "E-POOL")]
    for item in items:
      let b = buildFixture(item[0], item[0].splitFile.name)
      checkEq b.code, 1, item[0] & ": ожидалась ошибка сборки"
      check item[1] in b.output, item[0] & ": код ошибки " & item[1]

# ---------------------------------------- codegen/CLI: модель потоков и spawn
group("cli-docs"):
  block:
    let emitDir = tmp / "emit_threads_mode"
    let b = run(cvn, @["build", root / "examples" / "fibers.conv",
                       "-o", tmp / ("threads_mode" & ExeSuffix),
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--emit-c=" & emitDir, "--fiber-workers=3", "--quiet"])
    checkEq b.code, 0, "fiber workers: сборка (" & b.output & ")"
    if b.code == 0:
      let mainC = readFile(emitDir / "main.c")
      check "cvn_exec_run_mode(CVN_THREADS_FIBER" in mainC,
            "fiber workers: exec_run_mode"
      check "fiber workers: 3" in mainC, "fiber workers: значение"

    let emitAlias = tmp / "emit_threads_alias"
    let b2 = run(cvn, @["build", root / "examples" / "fibers.conv",
                        "-o", tmp / ("threads_alias" & ExeSuffix),
                        "--path=" & stdlib, "--runtime-path=" & runtime,
                        "--emit-c=" & emitAlias, "--workers=3", "--quiet"])
    checkEq b2.code, 0, "workers alias: сборка (" & b2.output & ")"
    if b2.code == 0:
      check "fiber workers: 3" in readFile(emitAlias / "main.c"),
            "workers alias: значение"

    let emitPf = tmp / "emit_parallel_flags"
    let b3 = run(cvn, @["build", fixtures / "fiber_parallel.conv",
                        "-o", tmp / ("parallel_flags" & ExeSuffix),
                        "--path=" & fixtures, "--path=" & stdlib,
                        "--runtime-path=" & runtime, "--emit-c=" & emitPf,
                        "--fiber-workers=4", "--quiet"])
    checkEq b3.code, 0, "spawn flags: сборка (" & b3.output & ")"
    if b3.code == 0:
      var spawnText = ""
      for f in walkFiles(emitPf / "*.c"):
        let c = readFile(f)
        if "cvn_task_spawn_typed" in c:
          spawnText.add c
      # Вид аргументов: (..., no_lock, result_kind). Задачи в fiber_parallel
      # помечены lockfree, значит no_lock = 1.
      check ", 1, CVN_RESULT_" in spawnText, "spawn flags: lock-free"
      check ", 0, CVN_RESULT_" notin spawnText,
            "spawn flags: без последовательных spawn"
      # !void-задача пишет ошибку в cvn_error, задача с результатом — в
      # cvn_result_*: вид обязан проставляться кодогенератором.
      check "CVN_RESULT_TAGGED_KIND" in spawnText or
            "CVN_RESULT_ERROR_KIND" in spawnText,
            "spawn flags: вид результата проставлен"

    let bad = run(cvn, @["build", fixtures / "fiber_parallel.conv",
                         "-o", tmp / ("bad_workers" & ExeSuffix),
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--fiber-workers=abc"])
    checkEq bad.code, 64, "fiber workers: нечисловое значение"
    check "E-CLI" in bad.output, "fiber workers: код ошибки"

# ------------------------------------- codegen: threads без fiber-исполнителя
group("e2e-runtime"):
  block:
    let emitOs = tmp / "emit_os_mode"
    let b = run(cvn, @["build", fixtures / "threads_os.conv",
                       "-o", tmp / ("os_mode" & ExeSuffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime,
                       "--emit-c=" & emitOs, "--debug", "--quiet"])
    checkEq b.code, 0, "threads mode: сборка (" & b.output & ")"
    if b.code == 0:
      let mainPath = emitOs / "main.c"
      if fileExists(mainPath):
        let mainC = readFile(mainPath)
        check "cvn_exec_run_mode" notin mainC, "threads mode: без исполнителя"
        check "cvn_exec_run_pools" notin mainC, "threads mode: без пулов"
        check "cvn_rt_init()" in mainC, "threads mode: cvn_rt_init"
        check "cvn_error e = cvn_m_" in mainC, "threads mode: прямой вызов main"
        var allC = ""
        for f in walkFiles(emitOs / "*.c"):
          allC.add readFile(f)
        # В режиме threads нет watchdog/планировщика: метки — символ fiber-рантайма.
        check "cvn_task_mark" notin allC, "threads mode: без watchdog-меток"
      else:
        # Native-бэкенд не эмитит C: проверки C-кодогенерации к нему неприменимы.
        check testBackend == "native",
              "threads mode: --emit-c не создал main.c"

    # Debug-сборка threads не должна подтягивать fiber-юнит.
    let noFiber = run(cvn, @["build", fixtures / "threads_os.conv",
                             "-o", tmp / ("os_nofiber" & ExeSuffix),
                             "--path=" & fixtures, "--path=" & stdlib,
                             "--runtime-path=" & runtime, "--debug",
                             "--verbose"])
    checkEq noFiber.code, 0, "threads runtime: сборка (" & noFiber.output & ")"
    check "runtime: cvnrt_fiber.c" notin noFiber.output,
          "threads runtime: fiber-юнит не линкуется"

    # Флаги fiber-исполнителя в threads не используются: диагностика, не ошибка.
    let warn = run(cvn, @["build", fixtures / "threads_os.conv",
                          "-o", tmp / ("os_warn" & ExeSuffix),
                          "--path=" & fixtures, "--path=" & stdlib,
                          "--runtime-path=" & runtime, "--fiber-workers=2"])
    checkEq warn.code, 0, "threads workers: сборка (" & warn.output & ")"
    check "не используются" in warn.output, "threads workers: предупреждение"

    if testBackend == "c":
      # os_threads дёргает core/threads/thread и core/threads/sync: юниты рантайма
      # обязаны попасть в сборку, а fiber-исполнитель — нет.
      let thrUnits = run(cvn, @["build", fixtures / "os_threads.conv",
                                "-o", tmp / ("os_threads_units" & ExeSuffix),
                                "--path=" & fixtures, "--path=" & stdlib,
                                "--runtime-path=" & runtime, "--debug",
                                "--verbose"])
      checkEq thrUnits.code, 0, "threads units: сборка (" &
              thrUnits.output & ")"
      check "runtime: cvnrt_thread.c" in thrUnits.output,
            "threads units: cvnrt_thread.c выбран"
      check "runtime: cvnrt_thread_sync.c" in thrUnits.output,
            "threads units: cvnrt_thread_sync.c выбран"
      check "runtime: cvnrt_fiber.c" notin thrUnits.output,
            "threads units: fiber не выбран"

    # arena/fixed в debug threads: проверки домена-пула скомпилированы out
    # (CVN_THREADS_RUNTIME), иначе линковщик подтянул бы cvnrt_fiber.c.
    let arenaOs = run(cvn, @["build", fixtures / "os_arena_debug.conv",
                              "-o", tmp / ("os_arena_debug" & ExeSuffix),
                              "--path=" & fixtures, "--path=" & stdlib,
                              "--runtime-path=" & runtime, "--debug",
                              "--verbose"])
    checkEq arenaOs.code, 0, "threads arena debug: сборка (" &
            arenaOs.output & ")"
    check "runtime: cvnrt_fiber.c" notin arenaOs.output,
          "threads arena debug: fiber-юнит не линкуется"
    if arenaOs.code == 0:
      let r = run(tmp / ("os_arena_debug" & ExeSuffix), @[])
      checkEq r.code, 0, "threads arena debug: exit code (" & r.output & ")"
      checkEq r.output, "os-arena-debug-ok\n", "threads arena debug: stdout"

# ------------------------------------- e2e: --lib (разделяемая библиотека)
group("e2e-lang"):
  block:
    let emit = tmp / "lib_c"
    let suffix = when defined(windows): ".dll" else: ".so"
    let libPath = tmp / ("lib_export" & suffix)
    if dirExists(emit):
      removeDir(emit)
    let b = run(cvn, @["build", fixtures / "lib_export.conv", "--lib",
                       "--emit-c=" & emit, "-o", libPath,
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 0, "lib: сборка (" & b.output & ")"
    if b.code == 0:
      check fileExists(libPath), "lib: артефакт создан"
      check not fileExists(emit / "main.c"), "lib: main.c не генерируется"
      var header = ""
      for f in walkFiles(emit / "cvn_mod_*.h"):
        header.add readFile(f)
      check "libValue(void)" in header, "lib: прототип экспорта"
      check fileExists(emit / "cvn_program.h"), "lib: cvn_program.h создан"
      if fileExists(emit / "cvn_program.h"):
        check "cvn_lib_init(void)" in readFile(emit / "cvn_program.h"),
              "lib: cvn_lib_init объявлен"
      check fileExists(emit / "cvn_program.c"), "lib: cvn_program.c создан"
      if fileExists(emit / "cvn_program.c"):
        check "cvn_rt_set_diag_table" in readFile(emit / "cvn_program.c"),
              "lib: инициализация регистрирует таблицу происхождения"

group("e2e-lang"):
  block:
    # --lib: реэкспортированная процедура становится точкой входа ABI.
    let emit = tmp / "lib_abi_emit"
    let suffix = when defined(windows): ".dll" else: ".so"
    if dirExists(emit):
      removeDir(emit)
    let b = run(cvn, @["build", fixtures / "lib_abi_facade.conv", "--lib",
                       "--emit-c=" & emit,
                       "-o", tmp / ("lib_abi_facade" & suffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 0, "lib export from: сборка (" & b.output & ")"
    if b.code == 0:
      var header = ""
      for f in walkFiles(emit / "cvn_mod_*.h"):
        header.add readFile(f)
      check "implValue(void)" in header,
            "lib export from: реэкспорт в заголовке"

group("e2e-lang"):
  block:
    let suffix = when defined(windows): ".dll" else: ".so"
    let b = run(cvn, @["build", fixtures / "lib_fiber.conv", "--lib",
                       "-o", tmp / ("lib_fiber" & suffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 1, "lib fiber: exit code"
    check "E-LIB-THREADS" in b.output, "lib fiber: код ошибки"

group("e2e-lang"):
  block:
    let suffix = when defined(windows): ".dll" else: ".so"
    let b = run(cvn, @["build", fixtures / "lib_no_exports.conv", "--lib",
                       "-o", tmp / ("lib_noexp" & suffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 1, "lib no exports: exit code"
    check "E-LIB-NO-EXPORTS" in b.output, "lib no exports: код ошибки"

group("e2e-lang"):
  block:
    let b = run(cvn, @["run", fixtures / "lib_export.conv", "--lib",
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime])
    checkEq b.code, 64, "lib run: exit code"
    check "E-CLI" in b.output, "lib run: код ошибки"

group("e2e-lang"):
  if testBackend == "c":
    block:
      let suffix = when defined(windows): ".dll" else: ".so"
      let b = run(cvn, @["build", fixtures / "lib_export.conv", "--lib",
                         "--extra-c=" & (fixtures / "nope_missing.c"),
                         "-o", tmp / ("lib_extra" & suffix),
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime])
      checkEq b.code, 64, "lib extra-c: exit code"
      check "E-CLI" in b.output, "lib extra-c: код ошибки"
      check "extra-c" in b.output, "lib extra-c: сообщение о файле"

# ------------------------------------------------ unit: модель потоков
group("unit"):
  block:
    checkEq parseThreadsMode("fiber"), 0, "threads: parse fiber"
    checkEq parseThreadsMode("fiber-sync"), -1,
            "threads: старое имя fiber-sync отклонено"
    checkEq parseThreadsMode("tasks"), 1, "threads: parse tasks"
    checkEq parseThreadsMode("threads"), 2, "threads: parse threads"
    checkEq parseThreadsMode("raw"), -1,
            "threads: старое имя raw отклонено"
    checkEq parseThreadsMode("off"), 3, "threads: parse off"
    checkEq parseThreadsMode("other"), -1, "threads: неизвестный режим"
    checkEq threadsModeName(tmFiber), "fiber", "threads: имя"
    checkEq threadsModeCName(tmFiber), "CVN_THREADS_FIBER",
            "threads: C-имя"
    checkEq threadsModeCName(tmTasks), "CVN_THREADS_TASKS",
            "threads: C-имя tasks"
    checkEq threadsModeCName(tmThreads), "CVN_THREADS_OS",
            "threads: C-имя threads"
    checkEq threadsModeCName(tmOff), "CVN_THREADS_OFF",
            "threads: C-имя off"
    check threadsImplemented(tmFiber), "threads: fiber реализован"
    check not threadsImplemented(tmTasks), "threads: tasks не реализован"
    check threadsImplemented(tmThreads), "threads: threads реализован"
    check not threadsImplemented(tmOff), "threads: off не реализован"
    checkEq threadsConflict(@[tmFiber, tmFiber]), -1,
            "threads: равенство режимов"
    checkEq threadsConflict(@[tmFiber, tmThreads]), 1,
            "threads: конфликт режимов"
    let h = readFile(runtime / "cvnrt.h")
    check "CVN_THREADS_FIBER = 0" in h, "runtime: режим 0"
    check "CVN_THREADS_TASKS = 1" in h, "runtime: режим 1"
    check "CVN_THREADS_OS = 2" in h, "runtime: режим 2"
    check "CVN_THREADS_OFF = 3" in h, "runtime: режим 3"

# ---------------------------------------------------- e2e: owned response
group("e2e-lang"):
  block:
    let b = buildFixture("http_owned_response.conv", "http_owned_response",
                         @["--debug"])
    checkEq b.code, 0, "http owned response: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "http owned response: exit code (" & r.output & ")"
      checkEq r.output, "http-owned-response-ok\n",
               "http owned response: stdout"

# -------------------------------------------------------- e2e: recover panic
group("e2e-lang"):
  block:
    let b = buildFixture("panic_recovery.conv", "panic_recovery", @["--debug"])
    checkEq b.code, 0, "panic recovery: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "panic recovery: exit code (" & r.output & ")"
      check "caught-boom\n" in r.output, "panic recovery: panic caught"
      check r.output.endsWith("panic-recovery-ok\n"),
            "panic recovery: stdout tail"

# ----------------------------------------------------- e2e: shutdown/timeout
group("e2e-runtime"):
  for item in [("shutdown_basic.conv", "shutdown_basic", "shutdown-basic-ok\n"),
               ("http_timeout.conv", "http_timeout", "http-timeout-ok\n"),
               ("graceful_shutdown.conv", "graceful_shutdown",
                "graceful-shutdown-ok\n")]:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

# ------------------------------------------------------- e2e: router context
group("e2e-net"):
  block:
    let b = buildFixture("router_context.conv", "router_context", @["--debug"])
    checkEq b.code, 0, "router context: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "router context: exit code (" & r.output & ")"
      checkEq r.output, "router-context-ok\n", "router context: stdout"

# ----------------------------------------------------------- e2e: числа
group("e2e-lang"):
  block:
    let b = buildFixture("fmt_basic.conv", "fmt_basic", @["--debug"])
    checkEq b.code, 0, "fmt basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "fmt basic: exit code (" & r.output & ")"
      checkEq r.output, "fmt-basic-ok\n", "fmt basic: stdout"

# ---------------------------------------------------------------- e2e: SQLite
group("e2e-runtime"):
  block:
    let b = buildFixture("sqlite_basic.conv", "sqlite_basic", @["--debug"])
    checkEq b.code, 0, "sqlite basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "sqlite basic: exit code (" & r.output & ")"
      checkEq r.output, "sqlite-basic-ok\n", "sqlite basic: stdout"

group("e2e-runtime"):
  block:
    let exe = tmp / "sqlite_example"
    let b = run(cvn, @["build", root / "examples" / "sqlite.conv",
                       "-o", exe, "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--quiet"])
    checkEq b.code, 0, "sqlite example: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(exe, @[])
      checkEq r.code, 0, "sqlite example: exit code (" & r.output & ")"
      check "sqlite-ok" in r.output, "sqlite example: маркер"

# ---------------------------------------------------------------- e2e: логи
group("e2e-runtime"):
  block:
    let b = buildFixture("log_access.conv", "log_access", @["--debug"])
    checkEq b.code, 0, "log access: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "log access: exit code (" & r.output & ")"
      check " POST /api/links 201 12ms\n" in r.output,
            "log access: POST line"
      check " GET /items?x=1 404 0ms\n" in r.output,
            "log access: GET line"
      check " POST /bad path 500 1500ms\n" in r.output,
            "log access: sanitized target"
      check "log-access-ok\n" in r.output, "log access: marker"

group("e2e-runtime"):
  block:
    let b = buildFixture("log_levels.conv", "log_levels", @["--debug"])
    checkEq b.code, 0, "log levels: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "log levels: exit code (" & r.output & ")"
      checkEq r.output, "WARN  shown-warn\nERROR shown-error\n",
              "log levels: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("log_file.conv", "log_file", @["--debug"])
    checkEq b.code, 0, "log file: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "log file: exit code (" & r.output & ")"
      checkEq r.output, "log-file-ok\n", "log file: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("log_colors.conv", "log_colors")
    checkEq b.code, 0, "log colors: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "log colors: exit code (" & r.output & ")"
      check "\x1B[" in r.output, "log colors: ansi in output"
      check "colored-warn" in r.output, "log colors: message present"

# Access-log гарантия: маленькое кольцо + 2000 записей; block обязан
# доставить всё, dropped == 0.
group("e2e-runtime"):
  block:
    let b = buildFixture("log_access_guaranteed.conv", "log_access_guaranteed",
                         @["--debug"])
    checkEq b.code, 0, "log access guaranteed: собирается (" & b.output & ")"
    if b.code == 0:
      let oldQueue = getEnv("CVN_LOG_QUEUE")
      putEnv("CVN_LOG_QUEUE", "16")
      let r = run(b.exe, @[])
      if oldQueue.len > 0:
        putEnv("CVN_LOG_QUEUE", oldQueue)
      else:
        putEnv("CVN_LOG_QUEUE", "")
      checkEq r.code, 0, "log access guaranteed: exit code (" & r.output & ")"
      checkEq r.output.count(" GET /x 200 0ms"), 2000,
              "log access guaranteed: all 2000 lines"
      check "log-access-guaranteed-ok" in r.output,
            "log access guaranteed: marker"

# ------------------------------------------------------ e2e: регулярные выражения
group("e2e-runtime"):
  block:
    let b = buildFixture("regex_match.conv", "regex_match", @["--debug"])
    checkEq b.code, 0, "regex match: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "regex match: exit code (" & r.output & ")"
      checkEq r.output, "regex-match-ok\n", "regex match: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("regex_groups.conv", "regex_groups", @["--debug"])
    checkEq b.code, 0, "regex groups: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "regex groups: exit code (" & r.output & ")"
      checkEq r.output, "regex-groups-ok\n", "regex groups: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("regex_errors.conv", "regex_errors", @["--debug"])
    checkEq b.code, 0, "regex errors: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "regex errors: exit code (" & r.output & ")"
      checkEq r.output, "regex-errors-ok\n", "regex errors: stdout"

# --------------------------------------------------- e2e: сигналы и shutdown
group("e2e-runtime"):
  block:
    let b = buildFixture("shutdown_flag.conv", "shutdown_flag", @["--debug"])
    checkEq b.code, 0, "shutdown flag: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "shutdown flag: exit code (" & r.output & ")"
      checkEq r.output, "shutdown-flag-ok\n", "shutdown flag: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("shutdown_await.conv", "shutdown_await", @["--debug"])
    checkEq b.code, 0, "shutdown await: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "shutdown await: exit code (" & r.output & ")"
      checkEq r.output, "shutdown-await-ok\n", "shutdown await: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("shutdown_accept.conv", "shutdown_accept", @["--debug"])
    checkEq b.code, 0, "shutdown accept: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "shutdown accept: exit code (" & r.output & ")"
      checkEq r.output, "shutdown-accept-ok\n", "shutdown accept: stdout"

# ------------------------------------------------------ e2e: аргументы командной строки
group("cli-docs"):
  block:
    let b = buildFixture("args_parse.conv", "args_parse", @["--debug"])
    checkEq b.code, 0, "args parse: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @["-va", "--output=first.txt", "-o", "second.txt",
                           "-l3", "--name", "bob", "one", "two", "--",
                           "-not-an-option"])
      checkEq r.code, 0, "args parse: exit code (" & r.output & ")"
      checkEq r.output, "args-parse-ok\n", "args parse: stdout"

group("cli-docs"):
  block:
    let b = buildFixture("args_errors.conv", "args_errors", @["--debug"])
    checkEq b.code, 0, "args errors: собирается (" & b.output & ")"
    if b.code == 0:
      for e in @[@["--nope"], @["-o"], @["--verbose=x"]]:
        let r = run(b.exe, e)
        checkEq r.code, 0, "args errors (" & $e & "): (" & r.output & ")"
        checkEq r.output, "args-errors-ok\n", "args errors (" & $e & "): stdout"

group("cli-docs"):
  block:
    let b = buildFixture("args_help.conv", "args_help", @["--debug"])
    checkEq b.code, 0, "args help: собирается (" & b.output & ")"
    if b.code == 0:
      let h = run(b.exe, @["--help"])
      checkEq h.code, 0, "args help: exit code (" & h.output & ")"
      checkEq h.output, "args-help-ok\n", "args help: stdout"
      let none = run(b.exe, @[])
      checkEq none.code, 0, "args help (no args): exit code (" & none.output & ")"
      checkEq none.output, "args-raw-ok\n", "args help (no args): stdout"

group("cli-docs"):
  block:
    let b = buildFixture("args_utf8.conv", "args_utf8", @["--debug"])
    checkEq b.code, 0, "args utf8: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @["привет"])
      checkEq r.code, 0, "args utf8: exit code (" & r.output & ")"
      checkEq r.output, "args-utf8-ok\n", "args utf8: stdout"

# ------------------------------------------------------------- e2e: TLS/HTTPS
group("e2e-net"):
  block:
    if not mbedtlsAvailable:
      echo "TLS-фикстуры пропущены: mbedtls не найден"
    else:
      for item in [("tls_echo.conv", "tls_echo", "tls-echo-ok\n",
                    "tls echo"),
                   ("https_get.conv", "https_get", "https-get-ok\n",
                    "https get"),
                   ("tls_verify_fail.conv", "tls_verify_fail",
                    "tls-verify-ok\n", "tls verify")]:
        let b = buildFixture(item[0], item[1], fresh = true)
        checkEq b.code, 0, item[3] & ": собирается (" & b.output & ")"
        if b.code == 0:
          let r = run(b.exe, @[])
          checkEq r.code, 0, item[3] & ": exit code (" & r.output & ")"
          checkEq r.output, item[2], item[3] & ": stdout"

# ------------------------------------------------------------------ e2e: UTF-8
group("e2e-lang"):
  block:
    let b = buildFixture("utf_ok.conv", "utf_ok")
    checkEq b.code, 0, "utf: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "utf: exit code"
      checkEq r.output, "привет🙂\n😀\n", "utf: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("wstring_basic.conv", "wstring_basic")
    checkEq b.code, 0, "wstring: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "wstring: exit code"
      checkEq r.output, "привет🙂\n", "wstring: stdout"

group("e2e-lang"):
  block:
    proc peSubsystem(path: string): int =
      let data = readFile(path)
      if data.len < 0x40:
        return -1
      let pe = ord(data[0x3C]) or (ord(data[0x3D]) shl 8) or
               (ord(data[0x3E]) shl 16) or (ord(data[0x3F]) shl 24)
      let off = pe + 4 + 20 + 68
      if pe <= 0 or off + 1 >= data.len:
        return -1
      ord(data[off]) or (ord(data[off + 1]) shl 8)

    let console = buildFixture("gui_basic.conv", "gui_basic_console")
    checkEq console.code, 0, "gui: обычная сборка (" & console.output & ")"
    when defined(windows):
      if console.code == 0:
        checkEq peSubsystem(console.exe), 3,
                 "gui: без --gui — console subsystem"

    let gui = buildFixture("gui_basic.conv", "gui_basic_gui", @["--gui"])
    checkEq gui.code, 0, "gui: --gui собирается (" & gui.output & ")"
    when defined(windows):
      if gui.code == 0:
        checkEq peSubsystem(gui.exe), 2,
                 "gui: --gui — windows subsystem"

    let bad = buildFixture("gui_basic.conv", "gui_basic_lib",
                           @["--gui", "--lib"])
    checkEq bad.code, 64, "gui: --gui --lib отклоняется"
    check "E-CLI" in bad.output, "gui: --gui --lib — код ошибки"

group("e2e-lang"):
  block:
    let b = buildFixture("utf_validate_false.conv", "utf_vf")
    checkEq b.code, 0, "utf-validate: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "utf-validate: exit code"
      checkEq r.output, "ok\n", "utf-validate: stdout"

let utfNegatives = [
  ("utf_rune_bad.conv", "utf_rune_bad", "error[Invalid]"),
  ("utf_rune_bounds.conv", "utf_rune_bounds", "error[Bounds]"),
  ("utf_offset_bad.conv", "utf_offset_bad", "error[Invalid]"),
  ("utf_offset_bounds.conv", "utf_offset_bounds", "error[Bounds]"),
  ("utf_rune_ctor_bad.conv", "utf_rune_ctor_bad", "error[Invalid]"),
]

group("e2e-lang"):
  for item in utfNegatives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 1, item[0] & ": exit code"
      check item[2] in r.output, item[0] & ": ожидался " & item[2]

group("e2e-lang"):
  block:
    let b = buildFixture("utf_assert_fail.conv", "utf_assert_fail")
    checkEq b.code, 0, "assert-fail: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 2, "assert-fail: exit code"
      check "assertion failed" in r.output, "assert-fail: сообщение"

group("e2e-lang"):
  block:
    let badPath = tmp / "bad_source.conv"
    writeFile(badPath, "{.profile: system.}\n\xFF\n")
    let r = run(cvn, @["build", badPath, "-o", tmp / "bs",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq r.code, 1, "utf-source: exit code"
    check "E-LEX-UTF8" in r.output, "utf-source: код ошибки"

# ------------------------------------------------- e2e: сравнение строк и hash
group("e2e-lang"):
  block:
    let b = buildFixture("string_equal.conv", "string_equal")
    checkEq b.code, 0, "string ==: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "string ==: exit code"
      checkEq r.output, "string-equal-ok\n", "string ==: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("hash_basic.conv", "hash_basic")
    checkEq b.code, 0, "hash: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "hash: exit code"
      checkEq r.output, "hash-ok\n", "hash: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("bad_string_order.conv", "bad_string_order")
    checkEq b.code, 1, "string order: ошибка сборки"
    check "E-UNSUPPORTED" in b.output, "string order: код ошибки"

group("e2e-lang"):
  block:
    let entry = fixtures / "string_equal.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    var hasStrEq = false
    for hp in hirs:
      for ins in hp.instrs:
        if ins.op == hiStrEqual:
          hasStrEq = true
    check hasStrEq, "lower: string == понижен в hiStrEqual"
    let csrc = emitC(prog, hirs)
    check "cvn_str_equal" in csrc, "cgen: вызов cvn_str_equal"

group("e2e-lang"):
  block:
    let entry = fixtures / "hash_basic.conv"
    let opts = BuildOptions(entry: entry, profile: "system",
                            searchPaths: @[fixtures, stdlib],
                            runtimePath: runtime)
    let prog = analyze(loadProgram(entry, opts), opts)
    let hirs = lowerProgram(prog)
    var hasHash = false
    for hp in hirs:
      for ins in hp.instrs:
        if ins.op == hiHash:
          hasHash = true
    check hasHash, "lower: hash понижен в hiHash"
    let csrc = emitC(prog, hirs)
    check "cvn_hash_string" in csrc, "cgen: cvn_hash_string"
    check "cvn_hash_i64" in csrc, "cgen: cvn_hash_i64"

# ---------------------------------------------------------------- e2e: объекты
let objPositives = [
  ("obj_basic.conv", "obj_basic", "obj-ok\n"),
  ("obj_nested.conv", "obj_nested", "nested-ok\n"),
  ("obj_string.conv", "obj_string", "svc!\n"),
  ("obj_return.conv", "obj_return", "return-ok\n"),
  ("obj_ptr.conv", "obj_ptr", "ptr-ok\n"),
  ("obj_imported.conv", "obj_imported", "alloc-ok\n"),
  ("obj_module.conv", "obj_module", "module-ok\n"),
]

group("e2e-lang"):
  for item in objPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

# ------------------------------------------------------------ e2e: аллокаторы
group("e2e-runtime"):
  block:
    let exe = tmp / "allocators"
    let b = run(cvn, @["build", root / "examples" / "allocators.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "alloc: пример собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "alloc: exit code"
      check "allocators-ok" in r.output, "alloc: stdout"
      check "leaked 1 block" in r.output, "alloc: отчёт об утечке"
      check "Node" in r.output, "alloc: тип в отчёте"

# ------------------------------------------------ e2e: аварии debug-аллокатора
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_double_free.conv", "alloc_double_free",
                         @["--debug"])
    checkEq b.code, 0, "alloc-double-free: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_alloc"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 3, "alloc-double-free: код 3 (" & r.output & ")"
      check "double free of Node" in r.output, "alloc-double-free: тип"
      check "first freed at" in r.output, "alloc-double-free: первый сайт"
      check "second free at" in r.output, "alloc-double-free: второй сайт"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "alloc-double-free: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["schema"].getStr, "cvn-report-1", "report alloc: схема"
        checkEq rd["reason"].getStr, "allocator", "report alloc: reason"
        checkEq rd["exitCode"].getInt, 3, "report alloc: exitCode"

# -------------------------------------------- e2e: trackingAllocator (счётчики)
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_tracking_counts.conv", "alloc_tracking_counts")
    checkEq b.code, 0, "alloc-tracking: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "alloc-tracking: exit code (" & r.output & ")"
      check "tracking-ok" in r.output, "alloc-tracking: stdout"
      check "label=demo" in r.output, "alloc-tracking: метка"
      check "live_blocks=0" in r.output, "alloc-tracking: живые блоки"
      check "live_bytes=0" in r.output, "alloc-tracking: живые байты"
      check "total_bytes=158" in r.output, "alloc-tracking: суммарный трафик"
      check "peak_bytes=150" in r.output, "alloc-tracking: пик"
      check "site " in r.output and "(Node)" in r.output,
            "alloc-tracking: сайт аллокации с типом"

# ---------------------------------------------- e2e: трафик arenaAllocator
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_arena_traffic.conv", "alloc_arena_traffic")
    checkEq b.code, 0, "arena-traffic: собирается (" & b.output & ")"
    if b.code == 0:
      putEnv("CVN_ARENA_STATS", "1")
      let r = run(b.exe, @[])
      putEnv("CVN_ARENA_STATS", "")
      checkEq r.code, 0, "arena-traffic: exit code (" & r.output & ")"
      check "arena-traffic-ok" in r.output, "arena-traffic: stdout"
      check "[arena] reset: traffic=300 byte(s), allocs=2" in r.output,
            "arena-traffic: отчёт reset"
      check "[arena] destroy: traffic=350 byte(s), allocs=3" in r.output,
            "arena-traffic: отчёт destroy"
      check "(not reset)" in r.output, "arena-traffic: невыполненный reset"

# ------------------------------------ e2e: stats и logTail в cvn-report.json
group("e2e-runtime"):
  block:
    let b = buildFixture("report_logtail.conv", "report_logtail")
    checkEq b.code, 0, "report-logtail: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_logtail"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "report-logtail: код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-logtail: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "panic", "report-logtail: reason"
        check rd.hasKey("stats"), "report-logtail: stats присутствует"
        checkEq rd["logTail"].len, 2, "report-logtail: две строки logTail"
        check "tail-one" in rd["logTail"][0].getStr,
              "report-logtail: первая строка"
        checkEq rd["logTail"][1].getStr, "INFO  tail-two",
                "report-logtail: последняя строка"

group("e2e-runtime"):
  block:
    let b = buildFixture("report_stats.conv", "report_stats")
    checkEq b.code, 0, "report-stats: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_stats"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_STATS", "1")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_STATS", "")
      checkEq r.code, 2, "report-stats: код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-stats: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "panic", "report-stats: reason"
        let st = rd["stats"]
        checkEq st["spawns"].getInt, 1, "report-stats: spawns"
        checkEq st["tasksDone"].getInt, 1, "report-stats: tasksDone"
        checkEq st["parks"].getInt, 1, "report-stats: parks"
        checkEq st["fdWaits"].getInt, 0, "report-stats: fdWaits"

# ---------------------------------- e2e: перехват SIGSEGV/SIGABRT (signal)
group("e2e-runtime"):
  block:
    let b = buildFixture("report_sigsegv.conv", "report_sigsegv")
    checkEq b.code, 0, "report-sigsegv: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_sigsegv"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 139, "report-sigsegv: код 139 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-sigsegv: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["schema"].getStr, "cvn-report-1", "report-sigsegv: схема"
        checkEq rd["reason"].getStr, "signal", "report-sigsegv: reason"
        checkEq rd["exitCode"].getInt, 139, "report-sigsegv: exitCode"
        checkEq rd["message"].getStr, "SIGSEGV", "report-sigsegv: message"
        check fileExists(rpath), "report-sigsegv: отчёт записан"

group("e2e-runtime"):
  block:
    let b = buildFixture("report_sigsegv.conv", "report_sigsegv_dbg",
                         @["--debug"])
    checkEq b.code, 0, "report-sigsegv-dbg: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_sigsegv_dbg"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 139, "report-sigsegv-dbg: код 139 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-sigsegv-dbg: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "signal", "report-sigsegv-dbg: reason"
        checkEq rd["exitCode"].getInt, 139, "report-sigsegv-dbg: exitCode"
        check "report_sigsegv.conv" in rd["site"].getStr,
              "report-sigsegv-dbg: site с файлом"
        checkEq rd["site"].getStr, rd["fiber"]["mark"].getStr,
                "report-sigsegv-dbg: site совпадает с меткой фибры"

group("e2e-runtime"):
  block:
    let b = buildFixture("report_sigabrt.conv", "report_sigabrt")
    checkEq b.code, 0, "report-sigabrt: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_sigabrt"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 134, "report-sigabrt: код 134 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-sigabrt: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "signal", "report-sigabrt: reason"
        checkEq rd["exitCode"].getInt, 134, "report-sigabrt: exitCode"
        checkEq rd["message"].getStr, "SIGABRT", "report-sigabrt: message"

# -------------------------------------- e2e: путь ошибки (--error-path, debug)
group("e2e-runtime"):
  block:
    let b = buildFixture("report_errorpath.conv", "report_errorpath",
                         @["--debug", "--error-path"])
    checkEq b.code, 0, "report-errorpath: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_errorpath"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "report-errorpath: код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-errorpath: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "panic", "report-errorpath: reason"
        let ep = rd["errorPath"]
        checkEq ep.len, 1, "report-errorpath: сайт fail в main (catch сброшен)"
        if ep.len == 1:
          let s = ep[0].getStr
          check "report_errorpath.conv:" in s,
                "report-errorpath: сайт с файлом"
          check s.endsWith(":19"), "report-errorpath: строка fail в main (" & s & ")"

group("e2e-runtime"):
  block:
    let b = buildFixture("report_errorpath.conv", "report_errorpath_noflag",
                         @["--debug"])
    checkEq b.code, 0, "report-errorpath-noflag: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_errorpath_noflag"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "report-errorpath-noflag: код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath),
            "report-errorpath-noflag: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["errorPath"].len, 0,
                "report-errorpath-noflag: без флага errorPath пуст"

# ------------------------------- e2e: backtrace и встроенная карта процедур
group("e2e-runtime"):
  block:
    let b = buildFixture("report_backtrace.conv", "report_backtrace",
                         @["--debug"])
    checkEq b.code, 0, "report-backtrace: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_backtrace"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "report-backtrace: код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "report-backtrace: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "panic", "report-backtrace: reason"
        let bt = rd["backtrace"]
        check bt.len >= 3, "report-backtrace: кадры backtrace"
        var convProcs: seq[string]
        var convSites: seq[string]
        var extCount = 0
        for fr in bt:
          check fr.hasKey("addr"), "report-backtrace: addr у кадра"
          check fr.hasKey("kind"), "report-backtrace: kind у кадра"
          if fr["kind"].getStr == "conv":
            convProcs.add fr["proc"].getStr
            convSites.add fr["site"].getStr
          elif fr["kind"].getStr == "external":
            inc extCount
        check convProcs.len >= 3, "report-backtrace: кадры conv"
        check extCount >= 1, "report-backtrace: кадры external"
        var sawInner = false
        var sawMiddle = false
        var sawMain = false
        for i, p in convProcs:
          if p.endsWith("_inner"): sawInner = true
          if p.endsWith("_middle"): sawMiddle = true
          if p.endsWith("_main"): sawMain = true
          check "report_backtrace.conv:" in convSites[i],
                "report-backtrace: сайт .conv у кадра"
        check sawInner and sawMiddle and sawMain,
              "report-backtrace: стек inner→middle→main"

group("e2e-runtime"):
  block:
    let b = buildFixture("report_backtrace.conv", "report_backtrace_maplib",
                         @["--line-map"])
    checkEq b.code, 0, "report-backtrace(rel): собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_backtrace_maplib"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "report-backtrace(rel): код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        let bt = rd["backtrace"]
        var convCount = 0
        for fr in bt:
          if fr.hasKey("kind") and fr["kind"].getStr == "conv" and
             "site" in fr and "report_backtrace.conv:" in fr["site"].getStr:
            inc convCount
        check convCount >= 1,
              "report-backtrace(rel, --line-map): карта в образе и в release"

# ------------------------------------- e2e: журнал сборки cvn-journal.jsonl
group("e2e-runtime"):
  block:
    let jdir = tmp / "journal_probe"
    if dirExists(jdir):
      removeDir(jdir)
    putEnv("CVN_REPORT_DIR", jdir)
    let b1 = run(cvn, @["build", fixtures / "alloc_arena_traffic.conv",
                        "-o", tmp / "journal_app.exe",
                        "--path=" & fixtures, "--path=" & stdlib,
                        "--runtime-path=" & runtime, "--quiet"])
    checkEq b1.code, 0, "journal: первая сборка (" & b1.output & ")"
    let b2 = run(cvn, @["build", fixtures / "alloc_arena_traffic.conv",
                        "-o", tmp / "journal_app2.exe",
                        "--path=" & fixtures, "--path=" & stdlib,
                        "--runtime-path=" & runtime, "--quiet"])
    putEnv("CVN_REPORT_DIR", "")
    checkEq b2.code, 0, "journal: вторая сборка (" & b2.output & ")"
    let jpath = jdir / "cvn-journal.jsonl"
    check fileExists(jpath), "journal: cvn-journal.jsonl создан"
    if fileExists(jpath):
      var builds = 0
      var stages = 0
      var units = 0
      var unitCacheOk = true
      var stageMsOk = true
      var allHaveTs = true
      var lastStatus = ""
      var hitsLast = -1
      var missesLast = -1
      for ln in readFile(jpath).splitLines():
        if ln.strip.len == 0:
          continue
        let ev = parseJson(ln)
        if not ev.hasKey("ts"):
          allHaveTs = false
        if not ev.hasKey("event"):
          continue
        let k = ev["event"].getStr
        if k == "build":
          inc builds
          check ev.hasKey("entry") and ev.hasKey("backend"),
                "journal: build с entry/backend"
        elif k == "stage":
          inc stages
          if not ev.hasKey("ms") or ev["ms"].kind != JInt:
            stageMsOk = false
        elif k == "unit":
          inc units
          if not ev.hasKey("cache") or not ev.hasKey("ms") or
             ev["cache"].getStr notin ["hit", "miss"]:
            unitCacheOk = false
        elif k == "done" and ev["status"].getStr == "ok":
          lastStatus = "ok"
          if ev.hasKey("cacheHits"):
            hitsLast = ev["cacheHits"].getInt
          if ev.hasKey("cacheMisses"):
            missesLast = ev["cacheMisses"].getInt
      checkEq builds, 2, "journal: два события build"
      check stages >= 6, "journal: события stage"
      check stageMsOk, "journal: у стадий тайминг ms"
      check units >= 1, "journal: события unit"
      check unitCacheOk, "journal: у единиц cache=hit|miss и ms"
      check allHaveTs, "journal: у событий метка ts"
      checkEq lastStatus, "ok", "journal: done status=ok"
      check hitsLast > 0, "journal: вторая сборка — попадания в кэш"
      check missesLast >= 0, "journal: вторая сборка — счётчик miss"

# ---------------------------------------------- e2e: бюджет памяти allocLimit
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_limit_exceeded.conv", "alloc_limit_exceeded",
                         @["--debug"])
    checkEq b.code, 0, "alloc-limit: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 3, "alloc-limit: код 3 (" & r.output & ")"
      check "within-limit" in r.output, "alloc-limit: в бюджете работает"
      check "allocation limit exceeded" in r.output,
            "alloc-limit: превышение бюджета"
      check "limit 32 byte(s)" in r.output, "alloc-limit: размер лимита"
      check "at " in r.output, "alloc-limit: сайт аллокации"

group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_destroy_after_free.conv",
                         "alloc_destroy_after_free", @["--debug"])
    checkEq b.code, 0, "alloc-destroy-after-free: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 3, "alloc-destroy-after-free: код 3 (" & r.output & ")"
      check "destroy of Node after free" in r.output,
            "alloc-destroy-after-free: тип"
      check "freed at" in r.output, "alloc-destroy-after-free: сайт free"
      check "destroy at" in r.output, "alloc-destroy-after-free: сайт destroy"

group("e2e-runtime"):
  block:
    let b = buildFixture("destroy_twice.conv", "destroy_twice", @["--debug"])
    checkEq b.code, 0, "destroy-twice: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 3, "destroy-twice: код 3 (" & r.output & ")"
      check "destroy of Node twice" in r.output, "destroy-twice: тип"
      check "first destroy at" in r.output, "destroy-twice: место первого destroy"
      check "second destroy at" in r.output, "destroy-twice: место второго destroy"

let allocPositives = [
  ("alloc_debug_check_false.conv", "alloc_dbg_check", "debug-check-ok\n"),
  ("alloc_arena_debug.conv", "alloc_arena_dbg", "arena-debug-ok\n"),
  ("alloc_quarantine_uaf.conv", "alloc_quarantine_uaf", "quarantine-ok\n"),
]

group("e2e-runtime"):
  for item in allocPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

let allocNegatives = [
  ("alloc_fixed_oom.conv", "alloc_fixed_oom", 1, "error[OutOfMemory]"),
  ("alloc_bad_align.conv", "alloc_bad_align", 1, "error[BadAlignment]"),
  ("alloc_null.conv", "alloc_null", 1, "error[NoAllocator]"),
  ("alloc_zero_size.conv", "alloc_zero_size", 1, "error[Invalid]"),
  ("alloc_stack_lifo.conv", "alloc_stack_lifo", 3, "stack free out of order"),
  ("alloc_debug_double_free.conv", "alloc_double_free", 3, "double free"),
  ("alloc_wrong_allocator.conv", "alloc_wrong_allocator", 3,
   "free with wrong allocator"),
  ("alloc_untracked_free.conv", "alloc_untracked_free", 3,
   "free of untracked pointer"),
  ("alloc_debug_bad_size.conv", "alloc_bad_size", 3, "wrong size"),
  ("alloc_debug_redzone.conv", "alloc_redzone", 3, "redzone corrupted"),
  ("alloc_debug_leak.conv", "alloc_leak", 3, "leaked"),
]

group("e2e-runtime"):
  for item in allocNegatives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, item[2], item[0] & ": exit code"
      check item[3] in r.output, item[0] & ": ожидался " & item[3]

# Guard-страница debug-аллокатора: блок от 32 КиБ получает PROT_NONE-страницу
# сразу за данными; запись за redzone → SIGSEGV → cvn-report.json (signal).
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_guard_overflow.conv", "alloc_guard_overflow",
                         @["--debug"])
    checkEq b.code, 0, "alloc-guard: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_alloc_guard"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 139, "alloc-guard: код 139 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "alloc-guard: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "signal", "alloc-guard: reason"
        checkEq rd["message"].getStr, "SIGSEGV", "alloc-guard: message"
        checkEq rd["exitCode"].getInt, 139, "alloc-guard: exitCode"
        check "alloc_guard_overflow.conv" in rd["site"].getStr,
              "alloc-guard: site с файлом"

# ------------------------------------------------- e2e: объекты и дженерики
group("e2e-lang"):
  block:
    let exe = tmp / "objects"
    let b = run(cvn, @["build", root / "examples" / "objects.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "objects: пример собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "objects: exit code"
      checkEq r.output, "objects-ok\n", "objects: stdout"

let objAllocPositives = [
  ("obj_create_zero.conv", "obj_create_zero", "create-zero-ok\n"),
  ("obj_create_value.conv", "obj_create_value", "create-value-ok\n"),
  ("obj_ptr_mut.conv", "obj_ptr_mut", "ptr-mut-ok\n"),
  ("obj_fixed_create.conv", "obj_fixed_create", "fixed-create-ok\n"),
]

group("e2e-lang"):
  for item in objAllocPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

let objAllocNegatives = [
  ("obj_fixed_create_oom.conv", "obj_fixed_create_oom", 1, "error[OutOfMemory]"),
  ("obj_free_twice.conv", "obj_free_twice", 3, "double free"),
  ("obj_create_leak.conv", "obj_create_leak", 3, "leaked"),
]

group("e2e-lang"):
  for item in objAllocNegatives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, item[2], item[0] & ": exit code"
      check item[3] in r.output, item[0] & ": ожидался " & item[3]

group("e2e-lang"):
  block:
    let b = buildFixture("obj_leak_auto.conv", "obj_leak_auto")
    checkEq b.code, 0, "leak-auto: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "leak-auto: exit code"
      check "leaked 1 block" in r.output, "leak-auto: автоотчёт"
      check "Node" in r.output, "leak-auto: тип"
      check "obj_leak_auto.conv" in r.output, "leak-auto: место"

# ---------------------------------------------------------------- e2e: import
group("e2e-lang"):
  block:
    let b = buildFixture("import_all_ok.conv", "import_all_ok")
    checkEq b.code, 0, "import-all: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "import-all: exit code"
      checkEq r.output, "import-all-ok\n", "import-all: stdout"

# ------------------------------------------------------- e2e: библиотеки/export
let libraryPositives = [
  ("lib_two_same.conv", "lib_two_same"),
  ("lib_facade_flat.conv", "lib_facade_flat"),
  ("lib_facade_ns.conv", "lib_facade_ns"),
  ("lib_select_export.conv", "lib_select_export"),
  ("lib_export_enum.conv", "lib_export_enum"),
  ("lib_qualified_ops.conv", "lib_qualified_ops"),
  ("lib_from_alias.conv", "lib_from_alias"),
  ("lib_facades_alias.conv", "lib_facades_alias"),
  ("lib_export_private.conv", "lib_export_private"),
]

group("e2e-lang"):
  for item in libraryPositives:
    let b = buildLibraryFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"

let libraryNegatives = [
  ("lib_unqualified_conflict.conv", "E-DUP-SYMBOL"),
  ("lib_private_member.conv", "E-PRIVATE"),
  ("lib_export_hidden.conv", "E-UNDEF"),
  ("lib_export_not_imported.conv", "E-EXPORT-NOT-IMPORTED"),
  ("lib_export_undef.conv", "E-EXPORT-UNDEF"),
  ("lib_export_conflict.conv", "E-DUP-SYMBOL"),
  ("lib_alias_conflict.conv", "E-DUP-SYMBOL"),
  ("lib_type_mismatch.conv", "E-TYPE"),
]

group("e2e-lang"):
  for item in libraryNegatives:
    let b = buildLibraryFixture(item[0], "lib_neg")
    checkEq b.code, 1, item[0] & ": exit code"
    check item[1] in b.output, item[0] & ": ожидался " & item[1] &
          ", вывод: " & b.output.strip

group("e2e-lang"):
  block:
    # Повторяемый --path: модуль лежит только во втором корне.
    let b = run(cvn, @["build", fixtures / "path_two_roots.conv",
                       "-o", tmp / "path_two_roots",
                       "--path=" & fixtures,
                       "--path=" & (fixtures / "pathtwo"),
                       "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--quiet"])
    checkEq b.code, 0, "path two roots: собирается (" & b.output & ")"
    if b.code == 0:
      var e = tmp / "path_two_roots"
      if not fileExists(e) and fileExists(e & ExeSuffix):
        e.add ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "path two roots: exit code"

group("e2e-lang"):
  block:
    # Ошибки CLI --library.
    let cases = [
      (@["--library=liba=" & (fixtures / "liba"),
         "--library=liba=" & (fixtures / "libb")], "E-LIBRARY"),
      (@["--library=core=" & (fixtures / "liba")], "E-LIBRARY"),
      (@["--library=nope=" & (fixtures / "nope")], "E-LIBRARY"),
      (@["--library=bad-name=" & (fixtures / "liba")], "E-LIBRARY"),
    ]
    for item in cases:
      let b = run(cvn, @["build", fixtures / "lib_two_same.conv",
                         "-o", tmp / "lib_cli_neg",
                         "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--quiet"] & item[0])
      checkEq b.code, 1, "library CLI: exit code"
      check item[1] in b.output, "library CLI: ожидался " & item[1] &
            ", вывод: " & b.output.strip

# ---------------------------------------------------------------- e2e: generics
let genericPositives = [
  ("generics_basic.conv", "gen_basic", "gen-basic-ok\n"),
  ("generics_nested.conv", "gen_nested", "gen-nested-ok\n"),
  ("generics_return.conv", "gen_return", "gen-return-ok\n"),
  ("generics_varparam.conv", "gen_varparam", "gen-varparam-ok\n"),
  ("generics_ufcs.conv", "gen_ufcs", "gen-ufcs-ok\n"),
  ("generics_string.conv", "gen_string", "gen-string-ok\n"),
  ("generics_field.conv", "gen_field", "gen-field-ok\n"),
  ("generics_module.conv", "gen_module", "gen-module-ok\n"),
  ("generics_recursive.conv", "gen_recursive", "gen-recursive-ok\n"),
]

group("e2e-lang"):
  for item in genericPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let c1 = tmp / "genc1"
    let c2 = tmp / "genc2"
    let r1 = run(cvn, @["build", root / "examples" / "objects.conv",
                        "-o", tmp / "g1", "--emit-c=" & c1,
                        "--path=" & stdlib, "--runtime-path=" & runtime])
    let r2 = run(cvn, @["build", root / "examples" / "objects.conv",
                        "-o", tmp / "g2", "--emit-c=" & c2,
                        "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq r1.code, 0, "objects emit-c: первая сборка"
    checkEq r2.code, 0, "objects emit-c: вторая сборка"
    if fileExists(c1 / "main.c") and fileExists(c2 / "main.c"):
      checkEq readFile(c1 / "main.c"), readFile(c2 / "main.c"),
              "objects emit-c: детерминизм"

# ------------------------------------------------------------------ e2e: fiber
group("e2e-runtime"):
  block:
    let exe = tmp / "fibers"
    let b = run(cvn, @["build", root / "examples" / "fibers.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "fiber: пример собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "fiber: exit code"
      checkEq r.output, "fibers ok\n", "fiber: stdout"

group("e2e-runtime"):
  block:
    let exe = tmp / "fibers1"
    let b = run(cvn, @["build", root / "examples" / "fibers.conv",
                       "-o", exe, "--fiber-workers=1",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "fiber workers=1: собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "fiber workers=1: exit code"
      checkEq r.output, "fibers ok\n", "fiber workers=1: stdout"

let fiberPositives = [
  ("fiber_void.conv", "fiber_void", "task-note\nfiber-void-ok\n"),
  ("fiber_many.conv", "fiber_many", "fiber-many-ok\n"),
  ("fiber_generic.conv", "fiber_generic", "fiber-generic-ok\n"),
  ("fiber_external.conv", "fiber_external", "from-task\nfiber-external-ok\n"),
  ("fiber_object.conv", "fiber_object", "fiber-object-ok\n"),
]

group("e2e-runtime"):
  for item in fiberPositives:
    # release-бинарники fiber-фикстур в этом окружении блокируются AV;
    # debug проверяет ту же семантику.
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("fiber_panic.conv", "fiber_panic", @["--debug"])
    checkEq b.code, 0, "fiber_panic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "fiber_panic: exit code"
      checkEq r.output, "panic-void-ok\nfiber-panic-ok\n",
              "fiber_panic: panic задачи не убивает процесс"

# Регрессия «двойная постановка в очередь»: задача, разбуженная в окне между
# парковкой и возвратом в планировщик, могла попасть в очередь дважды, и
# ожидающая фибра возобновлялась до завершения ожидаемой задачи. Гонка
# вероятностная, поэтому несколько прогонов подряд.
group("e2e-runtime"):
  block:
    let b = buildFixture("fiber_await_order.conv", "fiber_await_order",
                         @["--debug", "--fiber-workers=12"])
    checkEq b.code, 0, "fiber_await_order: собирается (" & b.output & ")"
    if b.code == 0:
      var bad = 0
      for _ in 1 .. 20:
        let r = run(b.exe, @[])
        if r.code != 0 or not r.output.contains("await-order-ok"):
          inc bad
      checkEq bad, 0,
              "fiber_await_order: await не возвращает результат раньше времени"

# Этап 2: парковка с воркеров 1..N-1. Дерево задач, где каждый узел ждёт двух
# детей, сто раундов подряд, и всё это 20 раз. Проверяется и результат, и то,
# что линия действительно параллельная (иначе тест проверял бы serial lane).
group("e2e-runtime"):
  block:
    let b = buildFixture("fiber_await_parallel.conv", "fiber_await_parallel",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "fiber_await_parallel: собирается (" & b.output & ")"
    if b.code == 0:
      var bad = 0
      for _ in 1 .. 20:
        let r = run(b.exe, @[])
        if r.code != 0 or not r.output.contains("await-parallel-ok"):
          inc bad
      checkEq bad, 0, "fiber_await_parallel: 20 прогонов дерева с await"
      withEnv("CVN_STATS", "1"):
        let r = run(b.exe, @[])
        checkEq r.code, 0, "fiber_await_parallel(stats): exit code"
        let line = findStatsLine(r.output)
        check line.len > 0, "fiber_await_parallel(stats): строка cvn-stats"
        check statsInt(line, "tasks_run_parallel") > 0,
              "fiber_await_parallel: await с воркеров 1..N-1"
        check statsInt(line, "parks") > 0,
              "fiber_await_parallel: парковки действительно были"
        # На дереве задач часть работы снимается кражами: это проверка, что деки
        # и кража работают на реальной нагрузке, а не только в юните.
        check statsInt(line, "steals") > 0,
              "fiber_await_parallel: работа снималась кражами"

# Автопул: без --fiber-workers берётся число логических процессоров, без среза.
group("e2e-runtime"):
  block:
    let exe = tmp / ("auto_workers" & ExeSuffix)
    let b = run(cvn, @["build", fixtures / "fiber_lane.conv", "-o", exe,
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--debug", "--quiet"])
    checkEq b.code, 0, "auto workers: сборка (" & b.output & ")"
    if b.code == 0:
      withEnv("CVN_STATS", "1"):
        let r = run(exe, @[])
        checkEq r.code, 0, "auto workers: exit code"
        let line = findStatsLine(r.output)
        check line.len > 0, "auto workers: строка cvn-stats"
        checkEq statsInt(line, "workers"), int64(countProcessors()),
                "auto workers: по числу логических процессоров, без среза до 4"

# ------------------------------------------------- e2e: детектор fiber-линии
# Проверяет не наличие регрессии, а сам инструментарий: скалярные чистые задачи
# сегодня действительно уходят на воркеры 1..N-1, и счётчики это видят.
# Красный baseline «параллелизм выключен для буферных задач» фиксируется в
# bench/parallel_sort (проверка ускорения), а не здесь.

group("e2e-runtime"):
  block:
    # --fiber-workers=4 обязателен: при одном воркере воркер 0 вынужден брать
    # всё, и tasks_run_parallel останется нулём по построению.
    let b = buildFixture("fiber_lane.conv", "fiber_lane",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "fiber_lane: собирается (" & b.output & ")"
    if b.code == 0:
      let plain = run(b.exe, @[])
      checkEq plain.code, 0, "fiber_lane: exit code"
      checkEq plain.output, "fiber-lane-ok\n", "fiber_lane: stdout"
      check not plain.output.contains("cvn-stats"),
            "fiber_lane: без CVN_STATS сводки нет"

      withEnv("CVN_STATS", "1"):
        let r = run(b.exe, @[])
        checkEq r.code, 0, "fiber_lane(stats): exit code"
        check "fiber-lane-ok" in r.output, "fiber_lane(stats): stdout"
        checkEq statsCount(r.output), 1, "fiber_lane(stats): одна строка сводки"
        let line = findStatsLine(r.output)
        check line.len > 0, "fiber_lane(stats): строка cvn-stats найдена"
        checkEq statsInt(line, "workers"), 4, "fiber_lane(stats): workers"
        check statsInt(line, "spawns") >= 4, "fiber_lane(stats): spawns"
        check statsInt(line, "tasks_run_parallel") > 0,
              "fiber_lane(stats): задачи реально шли на воркерах 1..N-1"
        check statsInt(line, "tasks_run_serial") > 0,
              "fiber_lane(stats): корень шёл на воркере 0"
        check statsInt(line, "tasks_done") >= 5,
              "fiber_lane(stats): завершённые задачи учтены"
        # Про steals здесь ничего не проверяем: в этой фикстуре нет локальных
        # деков, поэтому нулевое значение ничего не доказывает, а ненулевое —
        # законный результат кражи. Кража проверяется в test_steal (счётчик и
        # разлёт пачки) и в fiber_await_parallel (дерево задач).
        # Доменов без прагм нет: программа без {.pool.} живёт в одном пуле.
        checkEq statsInt(line, "pools"), 1, "fiber_lane(stats): один домен"
        checkEq statsInt(line, "pool_cross"), 0,
                "fiber_lane(stats): кросс-пуловых spawn нет"

# ---------------------------------------------- e2e: домены-пулы (этап 7)
group("e2e-runtime"):
  block:
    let items = [("pool_basic.conv", "pool_basic", "pool-basic-ok\n"),
                 ("pool_await.conv", "pool_await", "pool-await-ok\n"),
                 ("pool_channel.conv", "pool_channel", "pool-channel-ok\n"),
                 ("pool_xfer.conv", "pool_xfer", "pool-xfer-ok\n"),
                 ("domain_pick.conv", "domain_pick", "domain-pick-ok\n"),
                 ("domain_xfer.conv", "domain_xfer", "domain-xfer-ok\n")]
    for item in items:
      let b = buildFixture(item[0], item[1],
                           @["--debug", "--fiber-workers=4"])
      checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
        checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("domain_pool.conv", "domain_pool",
                         @["--debug", "--fiber-workers=4", "--cvn-nproc=4"])
    checkEq b.code, 0, "domain_pool: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "domain_pool: exit code (" & r.output & ")"
      checkEq r.output, "domain-pool-ok\n", "domain_pool: stdout"

group("e2e-runtime"):
  block:
    let b = buildFixture("domain_config.conv", "domain_config",
                         @["--debug", "--fiber-workers=4", "--cvn-nproc=4",
                           "--cflags=-I" & fixtures])
    checkEq b.code, 0, "domain_config: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "domain_config: exit code (" & r.output & ")"
      checkEq r.output, "domains: workers=2 io=1\ndomain-config-ok\n",
              "domain_config: TOML-конфиг и лог старта"
      withEnv("CVN_DOMAIN_CONFIG", fixtures / "no_such_domain_config.toml"):
        let d = run(b.exe, @[])
        checkEq d.code, 0, "domain_config(defaults): exit code (" & d.output & ")"
        checkEq d.output, "domains: workers=1 io=1\ndomain-config-ok\n",
                "domain_config: дефолты в коде при отсутствии TOML"

# Изоляция доменов: две impure-задачи в разных пулах не блокируют друг друга.
# Порядок маркеров — гонка, поэтому проверяется наличие, а не точный stdout.
group("e2e-runtime"):
  block:
    let b = buildFixture("pool_isolation.conv", "pool_isolation",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "pool_isolation: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "pool_isolation: exit code (" & r.output & ")"
      check "pool-isolation-ok" in r.output,
            "pool_isolation: домены не блокируют друг друга"
      withEnv("CVN_STATS", "1"):
        let s = run(b.exe, @[])
        checkEq s.code, 0, "pool_isolation(stats): exit code"
        let line = findStatsLine(s.output)
        check line.len > 0, "pool_isolation(stats): строка cvn-stats"
        if line.len > 0:
          checkEq statsInt(line, "pools"), 2, "pool_isolation: два домена"
          check statsInt(line, "pool_cross") > 0,
                "pool_isolation: кросс-пуловые spawn учтены"

# Watchdog (7.1): фибра, держащая лейн дольше порога, печатает точку в коде.
# Без переменной рантайм обязан молчать, иначе любой debug-бинарник писал бы
# в stderr и ломал сравнения stdout.
group("e2e-runtime"):
  block:
    let b = buildFixture("pool_watchdog.conv", "pool_watchdog",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "pool_watchdog: собирается (" & b.output & ")"
    if b.code == 0:
      let plain = run(b.exe, @[])
      checkEq plain.code, 0, "pool_watchdog: exit code (" & plain.output & ")"
      checkEq plain.output, "pool-watchdog-ok\n",
              "pool_watchdog: без CVN_WATCHDOG_MS сводки нет"
      withEnv("CVN_WATCHDOG_MS", "20"):
        let r = run(b.exe, @[])
        checkEq r.code, 0, "pool_watchdog(env): exit code"
        var wd = ""
        for ln in r.output.splitLines():
          if ln.startsWith("cvn-watchdog: "):
            wd = ln
        check wd.len > 0, "pool_watchdog: строка cvn-watchdog"
        check "pool=db" in wd, "pool_watchdog: назван домен"
        check "mark=" in wd and "mark=-" notin wd,
              "pool_watchdog: напечатана точка в коде"

# Watchdog (дамп всех фибр): при срабатывании печатает все живые фибры (пул,
# воркер, состояние, метка, на чём припаркована) и пишет cvn-report.json с
# reason "watchdog" и полем fibers.
group("e2e-runtime"):
  block:
    let b = buildFixture("pool_watchdog.conv", "pool_watchdog_fibers",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "watchdog-fibers: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_watchdog"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_WATCHDOG_MS", "20")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_WATCHDOG_MS", "")
      checkEq r.code, 0, "watchdog-fibers: код 0 (" & r.output & ")"
      check "pool-watchdog-ok" in r.output, "watchdog-fibers: stdout"
      var live = 0
      var fiberLines = 0
      var runLine = ""
      var waitLine = ""
      for ln in r.output.splitLines():
        if ln.startsWith("cvn-fibers: live="):
          live = 1
        elif ln.startsWith("cvn-fiber: "):
          inc fiberLines
          if "state=RUNNING" in ln:
            runLine = ln
          if "state=WAITING" in ln and "wait=sleep" in ln:
            waitLine = ln
      check live == 1, "watchdog-fibers: сводка cvn-fibers"
      check fiberLines >= 2, "watchdog-fibers: строки cvn-fiber"
      check runLine.len > 0 and "pool=db" in runLine,
            "watchdog-fibers: бегущая фибра домена db"
      check waitLine.len > 0 and "pool=main" in waitLine,
            "watchdog-fibers: спящая main припаркована на sleep"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "watchdog-fibers: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["reason"].getStr, "watchdog", "watchdog-fibers: reason"
        checkEq rd["exitCode"].getInt, -1, "watchdog-fibers: exitCode"
        check "watchdog: pool=db" in rd["message"].getStr,
              "watchdog-fibers: message"
        checkEq rd["fiber"]["pool"].getStr, "db",
                "watchdog-fibers: fiber.pool — зависший домен"
        let fl = rd["fibers"]
        check fl.len >= 2, "watchdog-fibers: поле fibers непусто"
        var sawRunning = false
        var sawSleep = false
        for f in fl:
          check f.hasKey("pool"), "watchdog-fibers: pool у фибры"
          check f.hasKey("worker"), "watchdog-fibers: worker у фибры"
          check f.hasKey("state"), "watchdog-fibers: state у фибры"
          check f.hasKey("mark"), "watchdog-fibers: mark у фибры"
          check f.hasKey("wait"), "watchdog-fibers: wait у фибры"
          check f.hasKey("stackUsed"), "watchdog-fibers: stackUsed у фибры"
          if f["state"].getStr == "RUNNING":
            sawRunning = true
            check f["mark"].kind != JNull and f["mark"].getStr.len > 0,
                  "watchdog-fibers: метка бегущей фибры"
          if f["state"].getStr == "WAITING" and
             f["wait"].kind != JNull and f["wait"].getStr == "sleep":
            sawSleep = true
        check sawRunning, "watchdog-fibers: RUNNING-фибра в fibers"
        check sawSleep, "watchdog-fibers: WAITING-фибра на sleep в fibers"

# --stats=json (CVN_STATS=json): cvn-stats.json с описью счётчиков и готовыми
# гипотезами; при срабатывании watchdog появляется гипотеза watchdog-hits.
group("e2e-runtime"):
  block:
    let b = buildFixture("pool_watchdog.conv", "pool_stats_json",
                         @["--debug", "--fiber-workers=4"])
    checkEq b.code, 0, "stats-json: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_stats_json"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_STATS", "json")
      putEnv("CVN_WATCHDOG_MS", "20")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_WATCHDOG_MS", "")
      putEnv("CVN_STATS", "")
      checkEq r.code, 0, "stats-json: код 0 (" & r.output & ")"
      let spath = repDir / "cvn-stats.json"
      check fileExists(spath), "stats-json: cvn-stats.json создан"
      if fileExists(spath):
        let sd = parseJson(readFile(spath))
        checkEq sd["schema"].getStr, "cvn-stats-1", "stats-json: схема"
        checkEq sd["workers"].getInt, 4, "stats-json: число воркеров"
        check sd.hasKey("counters"), "stats-json: опись счётчиков"
        let cs = sd["counters"]
        check cs["spawns"].getInt >= 1, "stats-json: spawns > 0"
        check cs.hasKey("fdConflicts"), "stats-json: fdConflicts в описи"
        check cs.hasKey("steals"), "stats-json: steals в описи"
        check cs.hasKey("watchdogHits"), "stats-json: watchdogHits в описи"
        var hasWatchdogHyp = false
        for h in sd["hypotheses"]:
          if h["id"].getStr == "watchdog-hits":
            hasWatchdogHyp = true
        check hasWatchdogHyp, "stats-json: гипотеза watchdog-hits"
      let repDir2 = tmp / "report_stats_one"
      if dirExists(repDir2):
        removeDir(repDir2)
      putEnv("CVN_STATS", "1")
      putEnv("CVN_REPORT_DIR", repDir2)
      let r2 = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_STATS", "")
      checkEq r2.code, 0, "stats-json: CVN_STATS=1 код 0 (" & r2.output & ")"
      check not fileExists(repDir2 / "cvn-stats.json"),
            "stats-json: CVN_STATS=1 без cvn-stats.json"
      check "cvn-stats v=1" in r2.output,
            "stats-json: CVN_STATS=1 печатает строку key=value"

# Hot-allocations (CVN_STATS=json): топ сайтов аллокаций debug-аллокатора в
# cvn-stats.json — число и байты по площадкам (churn: 10×sizeof(Node), main: 2).
group("e2e-runtime"):
  block:
    let b = buildFixture("alloc_hot_sites.conv", "alloc_hot_sites",
                         @["--debug"])
    checkEq b.code, 0, "hot-alloc: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_hot_alloc"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_STATS", "json")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_STATS", "")
      checkEq r.code, 0, "hot-alloc: код 0 (" & r.output & ")"
      check "hot-alloc-ok" in r.output, "hot-alloc: stdout"
      let spath = repDir / "cvn-stats.json"
      check fileExists(spath), "hot-alloc: cvn-stats.json создан"
      if fileExists(spath):
        let sd = parseJson(readFile(spath))
        let hot = sd["hotAllocations"]
        check hot.len >= 2, "hot-alloc: hotAllocations непуст"
        if hot.len >= 2:
          checkEq hot[0]["tag"].getStr, "Node",
                  "hot-alloc: тип верхней площадки"
          checkEq hot[0]["count"].getInt, 10,
                  "hot-alloc: 10 аллокаций в цикле"
          checkEq hot[0]["bytes"].getInt, 80,
                  "hot-alloc: 80 байт в цикле"
          check "alloc_hot_sites.conv:15" in hot[0]["site"].getStr,
                "hot-alloc: сайт верхней площадки .conv:строка"
          checkEq hot[1]["count"].getInt, 2, "hot-alloc: вторая площадка"
          check hot[0]["bytes"].getInt >= hot[1]["bytes"].getInt,
                "hot-alloc: сортировка по байтам"

# Процедурные таймеры (CVN_PROF=1, debug): cgen оборачивает каждую достижимую
# процедуру cvn_prof_enter(id)/cvn_prof_exit(id), при выходе пишется
# cvn-prof.json (схема cvn-prof-1): calls/inclusive/exclusive, top, modules,
# pools. Без CVN_PROF файла нет; CVN_PROF_MAX=1 — счётный режим переполнения
# таблицы (id сверх активной части идут в overflow.calls).
group("e2e-runtime"):
  block:
    let b = buildFixture("prof_timers.conv", "prof_timers", @["--debug"])
    checkEq b.code, 0, "prof: собирается (" & b.output & ")"
    if b.code == 0:
      let repOff = tmp / "report_prof_off"
      if dirExists(repOff):
        removeDir(repOff)
      putEnv("CVN_REPORT_DIR", repOff)
      let r0 = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r0.code, 0, "prof: без CVN_PROF код 0 (" & r0.output & ")"
      check "prof-ok" in r0.output, "prof: stdout без CVN_PROF"
      check not fileExists(repOff / "cvn-prof.json"),
            "prof: без CVN_PROF файла нет"
      let repDir = tmp / "report_prof"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_PROF", "1")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_PROF", "")
      checkEq r.code, 0, "prof: код 0 (" & r.output & ")"
      check "prof-ok" in r.output, "prof: stdout под CVN_PROF"
      let ppath = repDir / "cvn-prof.json"
      check fileExists(ppath), "prof: cvn-prof.json создан"
      if fileExists(ppath):
        let pd = parseJson(readFile(ppath))
        checkEq pd["schema"].getStr, "cvn-prof-1", "prof: схема"
        checkEq pd["unit"].getStr, "us", "prof: единица времени"
        checkEq pd["tableSize"].getInt, 4096, "prof: размер таблицы"
        checkEq pd["overflow"]["calls"].getInt, 0, "prof: без переполнения"
        let procs = pd["procs"]
        checkEq procs.len, 3, "prof: три процедуры (leaf, helper, main)"
        var bySuffix = initTable[string, JsonNode]()
        for p in procs:
          let nm = p["name"].getStr
          for sfx in ["leaf", "helper", "main"]:
            if nm.endsWith("_" & sfx):
              bySuffix[sfx] = p
        check bySuffix.hasKey("leaf") and bySuffix.hasKey("helper") and
              bySuffix.hasKey("main"), "prof: имена процедур из карты"
        if bySuffix.hasKey("leaf") and bySuffix.hasKey("helper") and
           bySuffix.hasKey("main"):
          checkEq bySuffix["leaf"]["calls"].getInt, 4,
                  "prof: leaf вызван 4 раза"
          checkEq bySuffix["helper"]["calls"].getInt, 2,
                  "prof: helper вызван 2 раза"
          checkEq bySuffix["main"]["calls"].getInt, 1,
                  "prof: main вызван 1 раз"
          for sfx in ["leaf", "helper", "main"]:
            let p = bySuffix[sfx]
            check p["inclusive"].getInt >= p["exclusive"].getInt,
                  "prof: inclusive >= exclusive у " & sfx
          check bySuffix["main"]["inclusive"].getInt >=
                bySuffix["helper"]["inclusive"].getInt,
                "prof: main не меньше helper по inclusive"
          check "prof_timers" in bySuffix["main"]["file"].getStr,
                "prof: файл процедуры из карты"
          check bySuffix["main"]["line"].getInt > 0, "prof: строка объявления"
        check pd["totals"]["calls"].getInt == 7, "prof: всего 7 вызовов"
        check pd["procs"].len == pd["top"].len, "prof: top покрывает procs"
        if pd["top"].len > 0:
          check pd["top"][0]["name"].getStr.endsWith("_main"),
                "prof: top[0] — main по exclusive"
          check pd["top"][0].hasKey("exclusiveShare"),
                "prof: доля exclusive в top"
        check pd["modules"].len >= 1, "prof: агрегат по модулям"
        if pd["modules"].len >= 1:
          var modCalls = 0
          for m in pd["modules"]:
            modCalls += m["calls"].getInt
          checkEq modCalls, 7, "prof: модули суммируются в вызовы"
        check pd["pools"].len >= 1, "prof: агрегат по пулам"
        if pd["pools"].len >= 1:
          checkEq pd["pools"][0]["name"].getStr, "main", "prof: пул main"
          checkEq pd["pools"][0]["calls"].getInt, 7,
                  "prof: вызовы пула main"
      let repOv = tmp / "report_prof_overflow"
      if dirExists(repOv):
        removeDir(repOv)
      putEnv("CVN_PROF", "1")
      putEnv("CVN_PROF_MAX", "1")
      putEnv("CVN_REPORT_DIR", repOv)
      let r2 = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_PROF_MAX", "")
      putEnv("CVN_PROF", "")
      checkEq r2.code, 0, "prof: код 0 в счётном режиме (" & r2.output & ")"
      let opath = repOv / "cvn-prof.json"
      check fileExists(opath), "prof: cvn-prof.json в счётном режиме"
      if fileExists(opath):
        let od = parseJson(readFile(opath))
        checkEq od["schema"].getStr, "cvn-prof-1", "prof: схема (overflow)"
        checkEq od["tableLimit"].getInt, 1, "prof: сужена активная часть"
        checkEq od["procs"].len, 1, "prof: только id 0 в таблице"
        checkEq od["overflow"]["calls"].getInt, 3,
                "prof: счётный режим учёл 3 вызова сверх таблицы"
        check od["overflow"]["inclusive"].getInt >= 0,
              "prof: время overflow записано"

# Критерий этапа B (инкрементальный кэш): после сборки с попаданиями в кэш
# адреса отчёта и процедурных таймеров по-прежнему отображаются в .conv.
group("e2e-runtime"):
  block:
    let ccache = tmp / "cache_hits"
    if dirExists(ccache):
      removeDir(ccache)
    createDir(ccache)
    let btExe1 = tmp / "cache_bt_1.exe"
    let btExe2 = tmp / "cache_bt_2.exe"
    let br1 = run(cvn, @["build", fixtures / "report_backtrace.conv", "-o", btExe1,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--debug",
                         "--cache-dir=" & ccache, "--verbose"])
    checkEq br1.code, 0, "cache-map: первая сборка (" & br1.output & ")"
    let br2 = run(cvn, @["build", fixtures / "report_backtrace.conv", "-o", btExe2,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--debug",
                         "--cache-dir=" & ccache, "--verbose"])
    checkEq br2.code, 0, "cache-map: кэш-хит сборка (" & br2.output & ")"
    check "0 miss" in br2.output, "cache-map: вторая сборка — попадания в кэш"
    if br2.code == 0:
      let repDir = tmp / "cache_map_report"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(btExe2, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "cache-map: паника exit 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "cache-map: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        var convCount = 0
        for fr in rd["backtrace"]:
          if fr.hasKey("kind") and fr["kind"].getStr == "conv" and
             "site" in fr and "report_backtrace.conv:" in fr["site"].getStr:
            inc convCount
        check convCount >= 3, "cache-map: кадры backtrace после кэш-хита в .conv"
    let pExe1 = tmp / "cache_prof_1.exe"
    let pExe2 = tmp / "cache_prof_2.exe"
    let pr1 = run(cvn, @["build", fixtures / "prof_timers.conv", "-o", pExe1,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--debug",
                         "--cache-dir=" & ccache, "--verbose"])
    checkEq pr1.code, 0, "cache-map: prof первая сборка (" & pr1.output & ")"
    let pr2 = run(cvn, @["build", fixtures / "prof_timers.conv", "-o", pExe2,
                         "--path=" & fixtures, "--path=" & stdlib,
                         "--runtime-path=" & runtime, "--debug",
                         "--cache-dir=" & ccache, "--verbose"])
    checkEq pr2.code, 0, "cache-map: prof кэш-хит сборка (" & pr2.output & ")"
    check "0 miss" in pr2.output, "cache-map: prof вторая сборка — кэш-хиты"
    if pr2.code == 0:
      let repDir = tmp / "cache_map_prof"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_PROF", "1")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(pExe2, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_PROF", "")
      checkEq r.code, 0, "cache-map: prof exit 0 (" & r.output & ")"
      let ppath = repDir / "cvn-prof.json"
      check fileExists(ppath), "cache-map: cvn-prof.json после кэш-хита"
      if fileExists(ppath):
        let pd = parseJson(readFile(ppath))
        var named = 0
        for p in pd["procs"]:
          if "prof_timers" in p["file"].getStr and p["line"].getInt > 0 and
             p["name"].getStr.len > 0:
            inc named
        check named >= 3, "cache-map: процедуры таймеров с именем и файлом .conv"

# Трассировка событий (CVN_TRACE=1): кольцо последних событий (spawn, park/
# unpark, fd_wait, отправка/приём канала, крупные аллокации) — хвост trace[]
# в cvn-report.json. Фикстура: крупная аллокация 70000 байт, spawn, send/recv
# канала (парковка и пробуждение), затем паника — отчёт с trace.
group("e2e-runtime"):
  block:
    let b = buildFixture("trace_events.conv", "trace_events", @["--debug"])
    checkEq b.code, 0, "trace: собирается (" & b.output & ")"
    if b.code == 0:
      let repOff = tmp / "report_trace_off"
      if dirExists(repOff):
        removeDir(repOff)
      putEnv("CVN_REPORT_DIR", repOff)
      let r0 = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r0.code, 2, "trace: паника без CVN_TRACE код 2 (" & r0.output & ")"
      let offPath = repOff / "cvn-report.json"
      check fileExists(offPath), "trace: отчёт без CVN_TRACE создан"
      if fileExists(offPath):
        let od = parseJson(readFile(offPath))
        checkEq od["schema"].getStr, "cvn-report-1", "trace: схема отчёта"
        check od.hasKey("trace"), "trace: поле trace в отчёте"
        checkEq od["trace"].len, 0, "trace: без CVN_TRACE хвост пуст"
      let repDir = tmp / "report_trace"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_TRACE", "1")
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      putEnv("CVN_TRACE", "")
      checkEq r.code, 2, "trace: паника с CVN_TRACE код 2 (" & r.output & ")"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "trace: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["schema"].getStr, "cvn-report-1", "trace: схема"
        checkEq rd["reason"].getStr, "panic", "trace: причина panic"
        let tr = rd["trace"]
        check tr.len >= 4, "trace: хвост событий записан"
        check tr.len <= 100, "trace: не больше 100 событий"
        var kinds = initTable[string, JsonNode]()
        for e in tr:
          check e.hasKey("t"), "trace: время события"
          kinds[e["kind"].getStr] = e
        check kinds.hasKey("spawn"), "trace: событие spawn"
        check kinds.hasKey("chan-send"), "trace: событие chan-send"
        check kinds.hasKey("chan-recv"), "trace: событие chan-recv"
        check kinds.hasKey("park"), "trace: событие park"
        check kinds.hasKey("unpark"), "trace: событие unpark"
        check kinds.hasKey("alloc"), "trace: событие крупной аллокации"
        if kinds.hasKey("alloc"):
          check "bytes=70000" in kinds["alloc"]["detail"].getStr,
                "trace: аллокация 70000 байт"
        if kinds.hasKey("spawn"):
          check "pool=0" in kinds["spawn"]["detail"].getStr,
                "trace: spawn с пулом"
        var prev = -1
        var monotonic = true
        for e in tr:
          if e["t"].getInt < prev:
            monotonic = false
          prev = e["t"].getInt
        check monotonic, "trace: времена событий не убывают"

# cvn bench: единый раннер бенчмарков — сборка в release, прогрев, медиана,
# MAD, выбросы; cvn-bench.json (схема cvn-bench-1) и diff против baseline
# (cvn-bench-diff.json, схема cvn-bench-diff-1); регрессия выше --threshold —
# код выхода 3.
group("e2e-runtime"):
  block:
    let bdir = tmp / "bench_demo"
    if dirExists(bdir):
      removeDir(bdir)
    createDir(bdir)
    copyFile(root / "examples" / "hello.conv", bdir / "bench_demo.conv")
    let bres = tmp / "bench_demo_results.json"
    let r = run(cvn, @["bench", bdir, "--runs=3", "--warmup=1", "--workers=2",
                       "--out=" & bres])
    checkEq r.code, 0, "bench: код 0 (" & r.output & ")"
    check "медиана" in r.output, "bench: отчёт с медианой"
    check fileExists(bres), "bench: cvn-bench.json создан"
    if fileExists(bres):
      let bd = parseJson(readFile(bres))
      checkEq bd["schema"].getStr, "cvn-bench-1", "bench: схема"
      checkEq bd["bench"].getStr, "bench_demo", "bench: имя"
      checkEq bd["unit"].getStr, "ms", "bench: единица"
      checkEq bd["samples"].len, 3, "bench: 3 прогона"
      check bd["median"].getFloat > 0.0, "bench: медиана > 0"
      check bd["min"].getFloat <= bd["median"].getFloat, "bench: min <= медианы"
      check bd["median"].getFloat <= bd["max"].getFloat, "bench: медиана <= max"
      check bd.hasKey("outliers"), "bench: поле outliers"
      check bd.hasKey("outlierRule"), "bench: правило выбросов"
      check bd["environment"].hasKey("logicalCores"), "bench: окружение"
      checkEq bd["environment"]["workers"].getInt, 2, "bench: воркеры в окружении"
      checkEq bd["parameters"]["runs"].getInt, 3, "bench: параметры runs"
    let r2 = run(cvn, @["bench", bdir, "--runs=2", "--warmup=1", "--workers=2",
                        "--out=" & (tmp / "bench_demo_cur.json"),
                        "--baseline=" & bres, "--threshold=100000"])
    checkEq r2.code, 0, "bench: diff с baseline код 0 (" & r2.output & ")"
    let dpath = tmp / "cvn-bench-diff.json"
    check fileExists(dpath), "bench: cvn-bench-diff.json создан"
    if fileExists(dpath):
      let dd = parseJson(readFile(dpath))
      checkEq dd["schema"].getStr, "cvn-bench-diff-1", "bench: схема diff"
      checkEq dd["metric"].getStr, "median", "bench: метрика diff"
      checkEq dd["status"].getStr, "ok", "bench: статус ok при большом пороге"
      check dd.hasKey("environmentChanged"), "bench: окружение в diff"
    var tiny = parseJson(readFile(bres))
    tiny["median"] = %0.001
    let tinyPath = tmp / "bench_demo_tiny.json"
    writeFile(tinyPath, $tiny)
    let r3 = run(cvn, @["bench", bdir, "--runs=2", "--warmup=0", "--workers=2",
                        "--out=" & (tmp / "bench_demo_cur2.json"),
                        "--baseline=" & tinyPath, "--threshold=5"])
    checkEq r3.code, 3, "bench: регрессия выше порога — код 3 (" & r3.output & ")"
    check "regression" in r3.output, "bench: статус regression в отчёте"
    if fileExists(dpath):
      let dd2 = parseJson(readFile(dpath))
      checkEq dd2["status"].getStr, "regression", "bench: diff-отчёт фиксирует регрессию"
      check dd2["deltaPct"].getFloat > 5.0, "bench: deltaPct выше порога"
    let r4 = run(cvn, @["bench", bdir & "_nope"])
    checkEq r4.code, 64, "bench: нет каталога — код 64 (E-CLI)"

# Кодогенерация: пул уходит в аргумент spawn, таблица пулов — в main.c только
# когда домены объявлены. Программа без прагм остаётся прежней.
group("e2e-runtime"):
  block:
    let emitDir = tmp / "emit_pools"
    let b = run(cvn, @["build", fixtures / "pool_basic.conv",
                       "-o", tmp / ("pools_emit" & ExeSuffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--emit-c=" & emitDir,
                       "--fiber-workers=4", "--quiet"])
    checkEq b.code, 0, "pools emit: сборка (" & b.output & ")"
    if b.code == 0:
      let mainC = readFile(emitDir / "main.c")
      check "cvn_exec_run_pools(" in mainC, "pools emit: exec_run_pools"
      check "{\"db\", 1}" in mainC, "pools emit: таблица пулов"
      var spawnText = ""
      for f in walkFiles(emitDir / "*.c"):
        let c = readFile(f)
        if "cvn_task_spawn_typed" in c:
          spawnText.add c
      check ", 1);" in spawnText, "pools emit: spawn с id домена"
      check ", -1);" notin spawnText,
            "pools emit: в доменной программе наследования нет"

    let emitPlain = tmp / "emit_pools_plain"
    let b2 = run(cvn, @["build", fixtures / "fiber_parallel.conv",
                        "-o", tmp / ("pools_plain" & ExeSuffix),
                        "--path=" & fixtures, "--path=" & stdlib,
                        "--runtime-path=" & runtime, "--emit-c=" & emitPlain,
                        "--fiber-workers=4", "--quiet"])
    checkEq b2.code, 0, "pools plain: сборка (" & b2.output & ")"
    if b2.code == 0:
      let mainC = readFile(emitPlain / "main.c")
      check "cvn_exec_run_pools(" notin mainC,
            "pools plain: без таблицы пулов"
      check "cvn_exec_run_mode(CVN_THREADS_FIBER" in mainC,
            "pools plain: exec_run_mode"
      check "pools: 1" in mainC, "pools plain: один домен в комментарии"

# Разбор доменов: --dump-pools печатает таблицу, процедуры по доменам и
# кросс-пуловые сайты.
group("e2e-runtime"):
  block:
    let r = run(cvn, @["build", fixtures / "pool_basic.conv",
                       "-o", tmp / ("pools_dump" & ExeSuffix),
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--dump-pools", "--quiet"])
    checkEq r.code, 0, "dump-pools: сборка (" & r.output & ")"
    check "pools: count=2" in r.output, "dump-pools: число доменов"
    check "pool 1 \"db\" size=1" in r.output, "dump-pools: объявление db"
    check "domain 1 \"db\"" in r.output, "dump-pools: процедуры домена"
    check "cross" in r.output, "dump-pools: кросс-пуловой сайт"

group("e2e-runtime"):
  block:
    let b = buildFixture("fiber_error.conv", "fiber_error", @["--debug"])
    checkEq b.code, 0, "fiber_error: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 1, "fiber_error: exit code"
      check "error[Invalid]" in r.output, "fiber_error: ошибка задачи"

# ---------------------------------------------------------------- e2e: control flow
group("e2e-lang"):
  block:
    let b = buildFixture("flow_test.conv", "flow_test")
    checkEq b.code, 0, "flow: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "flow: exit code"

group("e2e-lang"):
  block:
    let b = buildFixture("flow_elif.conv", "flow_elif")
    checkEq b.code, 0, "flow elif: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "flow elif: exit code"

# ---------------------------------------------------------------- e2e: sockets
let socketPositives = [
  ("sockets_echo.conv", "sockets_echo", "sockets-echo-ok\n"),
  ("sockets_multi.conv", "sockets_multi", "sockets-multi-ok\n"),
  ("sockets_eof.conv", "sockets_eof", "sockets-eof-ok\n"),
  ("sockets_listen.conv", "sockets_listen", "sockets-listen-ok\n"),
]

group("e2e-net"):
  for item in socketPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

let socketNegatives = [
  ("sockets_bad_host.conv", "sockets_bad_host", 1, "error[Invalid]"),
  ("sockets_refused.conv", "sockets_refused", 1, "error[Io]"),
]

group("e2e-net"):
  for item in socketNegatives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, item[2], item[0] & ": exit code"
      check item[3] in r.output, item[0] & ": ожидался " & item[3]

group("e2e-net"):
  block:
    # Эхо-сервер и клиент в одном примере: сервер берёт свободный порт, клиент
    # подключается к нему же, поэтому пример запускается без внешних процессов.
    let exe = tmp / "echo"
    let b = run(cvn, @["build", root / "examples" / "echo.conv",
                       "-o", exe,
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "echo example: собирается (" & b.output & ")"
    if b.code == 0:
      var e = exe
      if not fileExists(e) and fileExists(exe & ExeSuffix):
        e = exe & ExeSuffix
      let r = run(e, @[])
      checkEq r.code, 0, "echo example: exit code (" & r.output & ")"
      checkEq r.output, "echo-ok\n", "echo example: stdout"

# ---------------------------------------------------------------- e2e: ошибки
let errorPositives = [
  ("err_try_value.conv", "err_try_value", ""),
  ("err_try_last_call.conv", "err_try_last_call", ""),
  ("err_try_arg.conv", "err_try_arg", ""),
  ("err_propagate.conv", "err_propagate", "propagate-ok\n"),
  ("err_propagate_spawn.conv", "err_propagate_spawn",
   "spawn-propagate-ok\n"),
  ("err_catch_partial.conv", "err_catch_partial", "catch-ok\n"),
  ("err_catch_continue.conv", "err_catch_continue",
   "catch-continue-ok\n"),
]

group("e2e-lang"):
  for item in errorPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      if item[2].len > 0:
        checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("err_errdefer.conv", "err_errdefer")
    checkEq b.code, 0, "errdefer: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 2, "errdefer: assert только на ошибке"
      check "bad-errdefer" in r.output, "errdefer: успешный путь не должен срабатывать"

group("e2e-lang"):
  block:
    let b = buildFixture("err_errdefer_try.conv", "err_errdefer_try")
    checkEq b.code, 0, "errdefer try: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 2, "errdefer try: exit code"
      check "try-errdefer" in r.output, "errdefer try: сообщение"

group("e2e-lang"):
  block:
    let b = buildFixture("err_errdefer_return.conv", "err_errdefer_return")
    checkEq b.code, 0, "errdefer return: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 2, "errdefer return: exit code"
      check "forward-errdefer" in r.output, "errdefer return: сообщение"

group("e2e-lang"):
  block:
    # --debug: метки cvn_task_mark эмитятся только в debug, поэтому сайт
    # паники проверяется на debug-сборке.
    let b = buildFixture("err_catch_panic.conv", "err_catch_panic",
                         extra = @["--debug"])
    checkEq b.code, 0, "catch panic: собирается (" & b.output & ")"
    if b.code == 0:
      let repDir = tmp / "report_panic"
      if dirExists(repDir):
        removeDir(repDir)
      putEnv("CVN_REPORT_DIR", repDir)
      let r = run(b.exe, @[])
      putEnv("CVN_REPORT_DIR", "")
      checkEq r.code, 2, "catch panic: exit code"
      check "panic: boom" in r.output, "catch panic: сообщение"
      check "err_catch_panic.conv:" in r.output,
            "catch panic: сайт паники в выводе"
      check "  at " in r.output, "catch panic: строка at с меткой"
      let rpath = repDir / "cvn-report.json"
      check fileExists(rpath), "catch panic: cvn-report.json создан"
      if fileExists(rpath):
        let rd = parseJson(readFile(rpath))
        checkEq rd["schema"].getStr, "cvn-report-1", "report panic: схема"
        checkEq rd["reason"].getStr, "panic", "report panic: reason"
        checkEq rd["exitCode"].getInt, 2, "report panic: exitCode"
        check "boom" in rd["message"].getStr, "report panic: message"
        check "err_catch_panic.conv:" in rd["site"].getStr,
              "report panic: site"
        check rd.hasKey("fiber"), "report panic: fiber"

let errorRuntimeNegatives = [
  ("err_try_region.conv", "err_try_region", "error[Invalid]"),
  ("err_propagate_forward.conv", "err_propagate_forward", "error[Invalid]"),
  ("err_catch_unmatched.conv", "err_catch_unmatched", "error[Invalid]"),
  ("channel_bad_capacity.conv", "channel_bad_capacity", "error[Invalid]"),
]

group("e2e-lang"):
  for item in errorRuntimeNegatives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 1, item[0] & ": exit code"
      check item[2] in r.output, item[0] & ": ожидался " & item[2]

# --- именованные коды (этап 1, Н1/Н2/Н3) ------------------------------------
# error.X — значение ErrorCode; ErrorCode передаётся, возвращается и
# сравнивается; fail принимает только его; алиасы удалены. Регресс на
# числовые fail ловится сканером выше, остальное — negatives.
let errorCodePositives = [
  ("err_named_codes.conv", "err_named_codes", "eq-ok\ninvalid\nok\n"),
  ("err_code_param.conv", "err_code_param", "code-param-ok\n"),
  ("err_code_var.conv", "err_code_var", "code-var-ok\n"),
]

group("e2e-lang"):
  for item in errorCodePositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

# --- очистки (этап 2, Н15) ---------------------------------------------------
# Ошибка очистки не подменяет исходную; тело упавшей очистки прерывается,
# остальные очистки выполняются; на успешном выходе первая ошибка очистки
# становится результатом. Диагностика — stderr `cleanup failed: ...`
# (runRaw сливает потоки, поэтому порядок маркеров проверяется checkInOrder).

group("e2e-lang"):
  block:
    let b = buildFixture("err_cleanup_overwrite.conv", "err_cleanup_overwrite")
    checkEq b.code, 0, "err_cleanup_overwrite: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "err_cleanup_overwrite: exit code"
      checkInOrder(r.output, "err_cleanup_overwrite",
                   ["cleanup-3", "cleanup-1", "orig-bounds"])
      check "wrong-cleanup-wins" notin r.output,
            "err_cleanup_overwrite: ошибка очистки не должна побеждать"
      checkEq r.output.count("cleanup failed"), 1,
              "err_cleanup_overwrite: ровно одна запись cleanup failed"
      check "error[Io]" in r.output,
            "err_cleanup_overwrite: в отчёте ошибка очистки Io"
      check "error[Bounds]" in r.output,
            "err_cleanup_overwrite: в отчёте исходная ошибка Bounds"

group("e2e-lang"):
  block:
    # Хук политики должен быть в сгенерированном C, а не только в рантайме.
    let emitDir = tmp / "cleanup_emit"
    if dirExists(emitDir):
      removeDir(emitDir)
    let b = run(cvn, @["build", fixtures / "err_cleanup_overwrite.conv",
                       "-o", tmp / "cleanup_emit_exe", "--emit-c=" & emitDir,
                       "--path=" & fixtures, "--path=" & stdlib,
                       "--runtime-path=" & runtime, "--quiet"])
    checkEq b.code, 0, "err_cleanup_overwrite emit-c: сборка (" & b.output & ")"
    if b.code == 0:
      var hook = false
      for f in walkFiles(emitDir / "*.c"):
        if "cvn_cleanup_failed(" in readFile(f):
          hook = true
      check hook, "err_cleanup_overwrite emit-c: в C есть cvn_cleanup_failed"

group("e2e-lang"):
  block:
    let b = buildFixture("err_cleanup_all_run.conv", "err_cleanup_all_run")
    checkEq b.code, 0, "err_cleanup_all_run: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "err_cleanup_all_run: exit code"
      checkInOrder(r.output, "err_cleanup_all_run",
                   ["cleanup-last", "cleanup-first", "orig-bounds"])
      checkEq r.output.count("cleanup failed"), 1,
              "err_cleanup_all_run: ровно одна запись cleanup failed"

group("e2e-lang"):
  block:
    let b = buildFixture("err_cleanup_success_path.conv",
                         "err_cleanup_success_path")
    checkEq b.code, 0, "err_cleanup_success_path: собирается (" &
              b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "err_cleanup_success_path: exit code"
      checkInOrder(r.output, "err_cleanup_success_path",
                   ["body-ok", "cleanup failed", "cleanup-error-caught"])
      checkEq r.output.count("cleanup failed"), 1,
              "err_cleanup_success_path: ровно одна запись cleanup failed"

group("e2e-lang"):
  block:
    let b = buildFixture("err_cleanup_two_failures.conv",
                         "err_cleanup_two_failures")
    checkEq b.code, 0, "err_cleanup_two_failures: собирается (" &
              b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "err_cleanup_two_failures: exit code"
      checkEq r.output.count("cleanup failed"), 2,
              "err_cleanup_two_failures: две записи cleanup failed"
      check "orig-closed" in r.output, "err_cleanup_two_failures: исходная Closed"
      check "wrong-" notin r.output,
            "err_cleanup_two_failures: ошибки очисток не подменяют результат"

group("e2e-lang"):
  block:
    let b = buildFixture("err_cleanup_local_catch.conv", "err_cleanup_local_catch")
    checkEq b.code, 0, "err_cleanup_local_catch: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "err_cleanup_local_catch: exit code"
      checkEq r.output, "body-ok\ncleanup-after\nhandled-in-defer\nsuccess\n",
              "err_cleanup_local_catch: stdout (ошибка поймана локально)"

# --- происхождение, сообщение и detail (этап 3, Н10) ------------------------
# errorDetail()/errorMessage()/errorOrigin() доступны в ветви catch. fail с
# литералом пишет сообщение в статическую таблицу, происхождение — file:line;
# у ошибки рантайма происхождения нет, а detail несёт errno/WinError.

let originPositives = [
  ("err_origin_message.conv", "err_origin_message",
   @["open failed", "err_origin_message.conv:"]),
  ("err_origin_default.conv", "err_origin_default",
   @["out of bounds", "err_origin_default.conv:"]),
  ("err_origin_runtime.conv", "err_origin_runtime",
   @["runtime-origin-ok"]),
  ("err_origin_wrapped.conv", "err_origin_wrapped",
   @["open config failed", "err_origin_wrapped.conv:"]),
  ("err_origin_task.conv", "err_origin_task",
   @["task boom", "err_origin_task.conv:"]),
]

group("e2e-lang"):
  for item in originPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      for part in item[2]:
        check part in r.output, item[0] & ": нет «" & part & "»"
      check "other" notin r.output, item[0] & ": ошибка поймана нужной ветвью"

# ------------------------------------------------------- C-юнит ABI ошибки
group("c-units"):
  block:
    let ctest = tmp / ("test_error_abi" & ExeSuffix)
    var args = @["-std=c11", "-Wall", "-Wextra", "-Werror",
                 "-I", runtime, "-o", ctest,
                 root / "tests" / "rt" / "test_error_abi.c"] & runtimeCs
    when defined(windows):
      args.add "-lws2_32"
    else:
      args.add "-pthread"
    let b = run("gcc", args)
    checkEq b.code, 0, "c-error-abi: сборка (" & b.output & ")"
    if b.code == 0:
      let r = run(ctest, @[])
      checkEq r.code, 0, "c-error-abi: запуск (" & r.output & ")"
      check "c-error-abi-ok" in r.output, "c-error-abi: маркер"

# ============================================================================
# Этап 4 (Н8): видимость неявной пропагации.
#
# auto-try в {.propagate.}-функции и `catch` без else — неявные точки выхода
# ошибки. По умолчанию о них предупреждает W-CATCH-NO-ELSE; отчёт
# (--report-propagate[=text|json]) перечисляет все сайты, --strict-propagate
# превращает их в ошибку для CI. Красных тестов этапа 0 больше не осталось.
# ============================================================================

proc propagateBuild(fixture: string; extra: seq[string]):
    tuple[code: int, output: string] =
  run(cvn, @["build", fixtures / fixture, "-o", tmp / "propagate",
             "--path=" & fixtures, "--path=" & stdlib,
             "--runtime-path=" & runtime] & extra)

group("c-units"):
  block:
    # Текстовый отчёт: 2 сайта в одной процедуре load.
    let r = propagateBuild("err_propagate_report.conv",
                           @["--report-propagate", "--quiet", "--no-warnings"])
    checkEq r.code, 0, "propagate report: сборка (" & r.output & ")"
    check "propagation report:" in r.output, "propagate report: заголовок"
    check "2 implicit exits in 1 procedure" in r.output,
          "propagate report: число сайтов и процедур"
    check "proc load" in r.output, "propagate report: имя процедуры"
    check "call f() -> !int" in r.output, "propagate report: вызов f()"
    check "auto-try" in r.output, "propagate report: вид auto-try"
    check "catch without else" in r.output,
          "propagate report: вид catch без else"
    check "unhandled codes" in r.output, "propagate report: пометка catch"
    check "err_propagate_report.conv:" in r.output,
          "propagate report: file:line сайта"

group("c-units"):
  block:
    # Предупреждение по умолчанию: catch без else в !T-функции.
    let r = propagateBuild("err_propagate_report.conv", @[])
    checkEq r.code, 0, "propagate warning: сборка (" & r.output & ")"
    check "warning[W-CATCH-NO-ELSE]" in r.output,
          "propagate warning: код предупреждения"
    check "catch без else" in r.output, "propagate warning: текст"
    check "err_propagate_report.conv:" in r.output, "propagate warning: место"

group("c-units"):
  block:
    let r = propagateBuild("err_propagate_report.conv", @["--no-warnings"])
    checkEq r.code, 0, "propagate warning off: сборка (" & r.output & ")"
    check "warning[W-CATCH-NO-ELSE]" notin r.output,
          "propagate warning off: предупреждения нет"

group("c-units"):
  block:
    # JSON для CI: ровно два сайта, оба вида, валидное экранирование путей.
    let r = propagateBuild("err_propagate_report.conv",
                           @["--report-propagate=json", "--quiet",
                             "--no-warnings"])
    checkEq r.code, 0, "propagate json: сборка (" & r.output & ")"
    let doc = parseJson(r.output.strip)
    let sites = doc["sites"]
    checkEq sites.len, 2, "propagate json: два сайта"
    var kinds: seq[string]
    var callees: seq[string]
    for s in sites:
      kinds.add s["kind"].getStr
      callees.add s["callee"].getStr
      checkEq s["proc"].getStr, "load", "propagate json: процедура load"
      check "err_propagate_report.conv" in s["file"].getStr,
            "propagate json: путь сайта экранирован"
    check "auto-try" in kinds, "propagate json: вид auto-try"
    check "catch-no-else" in kinds, "propagate json: вид catch-no-else"
    check "f" in callees, "propagate json: имя вызова"

group("c-units"):
  block:
    # Строгий режим: каждый сайт — ошибка, сборка падает.
    let r = propagateBuild("err_propagate_strict.conv",
                           @["--strict-propagate", "--quiet"])
    checkEq r.code, 1, "propagate strict: exit code"
    check "E-PROPAGATE-IMPLICIT" in r.output, "propagate strict: код ошибки"
    check "2 сайт" in r.output, "propagate strict: число сайтов"
    check "auto-try" in r.output, "propagate strict: сайт auto-try"
    check "catch without else" in r.output, "propagate strict: сайт catch"

group("c-units"):
  block:
    # Чистая фикстура: все !T-вызовы развёрнуты явно — отчёт пуст,
    # строгий режим проходит.
    let r = propagateBuild("err_propagate_clean.conv",
                           @["--report-propagate", "--quiet", "--no-warnings"])
    checkEq r.code, 0, "propagate clean: сборка (" & r.output & ")"
    checkEq r.output.strip, "", "propagate clean: отчёт пуст"
    let nw = propagateBuild("err_propagate_clean.conv", @["--quiet"])
    check "warning[W-CATCH-NO-ELSE]" notin nw.output,
          "propagate clean: предупреждения нет"
    let j = propagateBuild("err_propagate_clean.conv",
                           @["--report-propagate=json", "--quiet",
                             "--no-warnings"])
    checkEq j.output.strip, "{\"sites\":[]}",
            "propagate clean: пустой JSON"
    let s = propagateBuild("err_propagate_clean.conv",
                           @["--strict-propagate", "--quiet", "--no-warnings"])
    checkEq s.code, 0, "propagate clean strict: exit code (" & s.output & ")"
    check "E-PROPAGATE-IMPLICIT" notin s.output,
          "propagate clean strict: ошибки нет"

group("c-units"):
  block:
    let b = run(cvn, @["run", root / "examples" / "error_levels.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq b.code, 0, "error_levels: запуск (" & b.output & ")"
    checkEq b.output, "error-levels-ok\n", "error_levels: stdout"

# ============================================================================
# Режим check, машинные диагностики cvn-diag-1, реестр кодов и линт try.
# ============================================================================

proc checkRun(args: seq[string]): tuple[code: int, output: string] =
  run(cvn, @["check"] & args &
      @["--path=" & fixtures, "--path=" & stdlib, "--runtime-path=" & runtime])

group("c-units"):
  block:
    # check проходит на чистой фикстуре без кодогенерации и gcc.
    let r = checkRun(@[fixtures / "err_propagate_clean.conv", "--quiet"])
    checkEq r.code, 0, "check clean: exit code (" & r.output & ")"

group("c-units"):
  block:
    # check и build дают один и тот же E-код на негативной фикстуре.
    let r = checkRun(@[fixtures / "err_catch_duplicate.conv", "--quiet"])
    checkEq r.code, 1, "check bad: exit code"
    check "E-DUP-CATCH" in r.output, "check bad: код ошибки"

group("c-units"):
  block:
    # cvn-diag-1 на ошибке: схема, поля, exit 1, чистый stdout.
    let r = checkRun(@[fixtures / "err_catch_duplicate.conv",
                       "--diagnostics=json", "--quiet"])
    checkEq r.code, 1, "diag json error: exit code"
    let doc = parseJson(r.output.strip)
    checkEq doc["schema"].getStr, "cvn-diag-1", "diag json error: схема"
    checkEq doc["errors"].len, 1, "diag json error: одна ошибка"
    let e = doc["errors"][0]
    checkEq e["code"].getStr, "E-DUP-CATCH", "diag json error: код"
    check e["line"].getInt > 0, "diag json error: line"
    check e["col"].getInt > 0, "diag json error: col"
    check e.hasKey("endLine") and e.hasKey("endCol"), "diag json error: спан"
    checkEq e["fixits"].len, 0, "diag json error: fixits пуст"
    checkEq doc["warnings"].len, 0, "diag json error: предупреждений нет"

group("c-units"):
  block:
    # cvn-diag-1 на успехе: warnings[] с W-CATCH-NO-ELSE, exit 0.
    let r = checkRun(@[fixtures / "err_propagate_report.conv",
                       "--diagnostics=json", "--quiet"])
    checkEq r.code, 0, "diag json warn: exit code"
    let doc = parseJson(r.output.strip)
    checkEq doc["schema"].getStr, "cvn-diag-1", "diag json warn: схема"
    checkEq doc["errors"].len, 0, "diag json warn: ошибок нет"
    var codes: seq[string]
    for w in doc["warnings"]:
      codes.add w["code"].getStr
    check "W-CATCH-NO-ELSE" in codes, "diag json warn: W-CATCH-NO-ELSE"

group("c-units"):
  block:
    # fixits в cvn-diag-1: реальные замены для частых ошибок (этап A).
    let fdir = tmp / "fixits"
    if not dirExists(fdir):
      createDir(fdir)
    let f1 = fdir / "fail_code.conv"
    writeFile(f1, "{.profile: system.}\nproc main(): !void =\n  fail[void](3)\n")
    let r1 = checkRun(@[f1, "--diagnostics=json", "--quiet"])
    checkEq r1.code, 1, "fixits fail-code: exit code"
    let d1 = parseJson(r1.output.strip)
    checkEq d1["errors"][0]["code"].getStr, "E-FAIL-CODE", "fixits fail-code: код"
    let fx1 = d1["errors"][0]["fixits"]
    checkEq fx1.len, 1, "fixits fail-code: одна правка"
    if fx1.len > 0:
      checkEq fx1[0]["text"].getStr, "error.Invalid", "fixits fail-code: текст"
      check fx1[0]["endCol"].getInt > fx1[0]["col"].getInt,
            "fixits fail-code: спан правки"
      check fx1[0].hasKey("file"), "fixits fail-code: файл"

    let f2 = fdir / "err_code_case.conv"
    writeFile(f2, "{.profile: system.}\nproc main(): !void =\n  fail[void](error.invalid)\n")
    let r2 = checkRun(@[f2, "--diagnostics=json", "--quiet"])
    checkEq r2.code, 1, "fixits error-code: exit code"
    let d2 = parseJson(r2.output.strip)
    checkEq d2["errors"][0]["code"].getStr, "E-ERROR-CODE", "fixits error-code: код"
    let fx2 = d2["errors"][0]["fixits"]
    checkEq fx2.len, 1, "fixits error-code: одна правка"
    if fx2.len > 0:
      checkEq fx2[0]["text"].getStr, "error.Invalid", "fixits error-code: текст"

    let f3 = fdir / "fail_generic.conv"
    writeFile(f3, "{.profile: system.}\nproc main(): !void =\n  fail(3)\n")
    let r3 = checkRun(@[f3, "--diagnostics=json", "--quiet"])
    checkEq r3.code, 1, "fixits generic: exit code"
    let d3 = parseJson(r3.output.strip)
    checkEq d3["errors"][0]["code"].getStr, "E-GENERIC-ARG-COUNT", "fixits generic: код"
    let fx3 = d3["errors"][0]["fixits"]
    checkEq fx3.len, 1, "fixits generic: одна правка"
    if fx3.len > 0:
      checkEq fx3[0]["text"].getStr, "[void]", "fixits generic: текст"

group("c-units"):
  block:
    # Спаны диагностик (этап A): конец фрагмента вместо endLine=line/endCol=col.
    # W-TRY-* — слово try (col+3), W-CATCH-NO-ELSE — слово catch (col+5),
    # E-FAIL-CODE — конец аргумента, E-ERROR-CODE — error.<имя>, E-PARSE — токен.
    let jl = checkRun(@[fixtures / "lint_try.conv", "--lint",
                        "--diagnostics=json", "--quiet"])
    checkEq jl.code, 0, "diag span: lint exit 0"
    let jd = parseJson(jl.output.strip)
    var tryW = 0
    for w in jd["warnings"]:
      if w["code"].getStr in ["W-TRY-REDUNDANT", "W-TRY-NESTED"]:
        checkEq w["endLine"].getInt, w["line"].getInt, "diag span: try endLine"
        checkEq w["endCol"].getInt, w["col"].getInt + 3, "diag span: try = col+3"
        inc tryW
    check tryW >= 2, "diag span: два W-TRY-*"
    let wc = checkRun(@[fixtures / "err_propagate_report.conv",
                        "--diagnostics=json", "--quiet"])
    checkEq wc.code, 0, "diag span: catch exit 0"
    let wd = parseJson(wc.output.strip)
    var sawCatch = false
    for w in wd["warnings"]:
      if w["code"].getStr == "W-CATCH-NO-ELSE":
        sawCatch = true
        checkEq w["endLine"].getInt, w["line"].getInt, "diag span: catch endLine"
        checkEq w["endCol"].getInt, w["col"].getInt + 5, "diag span: catch = col+5"
    check sawCatch, "diag span: W-CATCH-NO-ELSE найден"
    let sdir = tmp / "diag_spans"
    if not dirExists(sdir):
      createDir(sdir)
    let sf1 = sdir / "fail_code.conv"
    writeFile(sf1, "{.profile: system.}\nproc main(): !void =\n  fail[void](3)\n")
    let sr1 = checkRun(@[sf1, "--diagnostics=json", "--quiet"])
    let sd1 = parseJson(sr1.output.strip)
    let se1 = sd1["errors"][0]
    checkEq se1["code"].getStr, "E-FAIL-CODE", "diag span: E-FAIL-CODE"
    checkEq se1["endLine"].getInt, se1["line"].getInt, "diag span: fail-code endLine"
    checkEq se1["endCol"].getInt, se1["col"].getInt + 1,
            "diag span: fail-code = col+1 (цифра 3)"
    let sf2 = sdir / "err_code_case.conv"
    writeFile(sf2, "{.profile: system.}\nproc main(): !void =\n  fail[void](error.invalid)\n")
    let sr2 = checkRun(@[sf2, "--diagnostics=json", "--quiet"])
    let sd2 = parseJson(sr2.output.strip)
    let se2 = sd2["errors"][0]
    checkEq se2["code"].getStr, "E-ERROR-CODE", "diag span: E-ERROR-CODE"
    checkEq se2["endCol"].getInt, se2["col"].getInt + 6 + "invalid".len,
            "diag span: E-ERROR-CODE = error.<имя>"
    let sf3 = sdir / "bad_parse.conv"
    writeFile(sf3, "{.profile: system.}\nproc main(): !void =\n  let return = 1\n")
    let sr3 = checkRun(@[sf3, "--diagnostics=json", "--quiet"])
    let sd3 = parseJson(sr3.output.strip)
    checkEq sd3["errors"][0]["code"].getStr, "E-PARSE", "diag span: E-PARSE"
    check sd3["errors"][0]["endCol"].getInt > sd3["errors"][0]["col"].getInt,
          "diag span: E-PARSE захватывает токен"

group("c-units"):
  block:
    # Мультиошибки фазы 1: парсер собирает ошибки верхнего уровня одного
    # модуля, драйвер — всех загруженных модулей, не останавливаясь на первой;
    # sema останавливается на первой ошибке, но отдаёт её с накопленными
    # warnings; текстовый вывод первой ошибки не меняется.
    let mdir = tmp / "multi_err"
    if not dirExists(mdir):
      createDir(mdir)
    let m1 = mdir / "two_err.conv"
    writeFile(m1, "{.profile: system.}\n" &
                 "proc (): !void =\n  discard 1\n\n" &
                 "proc second(): !void =\n  discard 1\n\n" &
                 "proc (): !void =\n  discard 2\n")
    let r1 = run(cvn, @["check", m1, "--diagnostics=json", "--quiet"])
    checkEq r1.code, 1, "multi-err: парсер exit 1 (" & r1.output & ")"
    let d1 = parseJson(r1.output.strip)
    checkEq d1["schema"].getStr, "cvn-diag-1", "multi-err: схема"
    checkEq d1["errors"].len, 2, "multi-err: две ошибки верхнего уровня"
    if d1["errors"].len >= 2:
      checkEq d1["errors"][0]["code"].getStr, "E-PARSE", "multi-err: первая E-PARSE"
      checkEq d1["errors"][1]["code"].getStr, "E-PARSE", "multi-err: вторая E-PARSE"
      checkEq d1["errors"][0]["line"].getInt, 2, "multi-err: строка первой"
      checkEq d1["errors"][1]["line"].getInt, 8, "multi-err: строка второй"
    let t1 = run(cvn, @["check", m1, "--quiet"])
    checkEq t1.code, 1, "multi-err: текст exit 1"
    check t1.output.count("error[E-PARSE]") == 1,
          "multi-err: текст печатает только первую ошибку"
    let mi = mdir / "imports"
    if not dirExists(mi):
      createDir(mi)
    writeFile(mi / "a.conv", "{.profile: system.}\nproc (): !void =\n  discard 1\n")
    writeFile(mi / "b.conv", "{.profile: system.}\nproc (): !void =\n  discard 2\n")
    writeFile(mi / "entry.conv", "{.profile: system.}\nimport a\nimport b\n" &
              "proc main(): !void =\n  discard 1\n")
    let r2 = run(cvn, @["check", mi / "entry.conv", "--path=" & mi,
                        "--diagnostics=json", "--quiet"])
    checkEq r2.code, 1, "multi-err: межмодульные exit 1 (" & r2.output & ")"
    let d2 = parseJson(r2.output.strip)
    checkEq d2["errors"].len, 2, "multi-err: по ошибке из двух модулей"
    var files: seq[string]
    for e in d2["errors"]:
      files.add extractFilename(e["file"].getStr)
    check "a.conv" in files, "multi-err: ошибка модуля a"
    check "b.conv" in files, "multi-err: ошибка модуля b"
    let m3 = mdir / "warn_then_err.conv"
    writeFile(m3, readFile(fixtures / "err_propagate_report.conv") &
                 "\nproc broken(): !int =\n  return \"not int\"\n")
    let r3 = run(cvn, @["check", m3, "--diagnostics=json", "--quiet"])
    checkEq r3.code, 1, "multi-err: sema exit 1 (" & r3.output & ")"
    let d3 = parseJson(r3.output.strip)
    checkEq d3["errors"].len, 1, "multi-err: sema — одна ошибка"
    checkEq d3["errors"][0]["code"].getStr, "E-TYPE", "multi-err: код ошибки sema"
    var sawW = false
    for w in d3["warnings"]:
      if w["code"].getStr == "W-CATCH-NO-ELSE":
        sawW = true
    check sawW, "multi-err: накопленный W-CATCH-NO-ELSE при ошибке sema"
    let t3 = run(cvn, @["check", m3, "--quiet"])
    checkEq t3.code, 1, "multi-err: sema текст exit 1"
    check t3.output.count("error[") == 1,
          "multi-err: sema текст печатает первую ошибку"

group("c-units"):
  block:
    # Мультиошибки фазы 2: коллектор ошибок внутри sema только для автономной
    # проверки cvn check и только для автономных проверок (типы аргументов,
    # catch, error.X); переключатели CVN_MULTI_ERROR по видам; build
    # останавливается на первой ошибке; текст печатает первую ошибку.
    let cdir = tmp / "multi_err2"
    if not dirExists(cdir):
      createDir(cdir)
    let fArgs = cdir / "args_err.conv"
    writeFile(fArgs, "{.profile: system.}\n" &
              "proc add(a: int, b: int): int =\n  return a + b\n" &
              "proc f(): int =\n  let x = add(\"a\", 2)\n  return x\n" &
              "proc g(): int =\n  let y = add(1, \"b\")\n  return y\n" &
              "proc main(): !void =\n  discard f()\n  discard g()\n")
    let ra = run(cvn, @["check", fArgs, "--diagnostics=json", "--quiet"])
    checkEq ra.code, 1, "multi2 args: exit 1 (" & ra.output & ")"
    let da = parseJson(ra.output.strip)
    checkEq da["schema"].getStr, "cvn-diag-1", "multi2 args: схема"
    checkEq da["errors"].len, 2, "multi2 args: две ошибки типов аргументов"
    if da["errors"].len >= 2:
      checkEq da["errors"][0]["code"].getStr, "E-TYPE", "multi2 args: код 0"
      checkEq da["errors"][1]["code"].getStr, "E-TYPE", "multi2 args: код 1"
      checkEq da["errors"][0]["line"].getInt, 5, "multi2 args: строка 0"
      checkEq da["errors"][1]["line"].getInt, 8, "multi2 args: строка 1"
    putEnv("CVN_MULTI_ERROR", "0")
    let ra0 = run(cvn, @["check", fArgs, "--diagnostics=json", "--quiet"])
    putEnv("CVN_MULTI_ERROR", "")
    let da0 = parseJson(ra0.output.strip)
    checkEq da0["errors"].len, 1, "multi2 args: CVN_MULTI_ERROR=0 — одна ошибка"
    putEnv("CVN_MULTI_ERROR", "catch")
    let rac = run(cvn, @["check", fArgs, "--diagnostics=json", "--quiet"])
    putEnv("CVN_MULTI_ERROR", "")
    let dac = parseJson(rac.output.strip)
    checkEq dac["errors"].len, 1, "multi2 args: CVN_MULTI_ERROR=catch — одна ошибка"
    let rb = run(cvn, @["build", fArgs, "--diagnostics=json", "--quiet",
                        "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq rb.code, 1, "multi2 args: build exit 1"
    let db = parseJson(rb.output.strip)
    checkEq db["errors"].len, 1, "multi2 args: build — одна ошибка"
    let fCatch = cdir / "catch_err.conv"
    writeFile(fCatch, "{.profile: system.}\n" &
              "proc risky(): !int =\n  return 1\n" &
              "proc f(): int =\n  let a = risky() catch:\n" &
              "    error.Invalid => 1\n    error.Invalid => 2\n  return a\n" &
              "proc g(): int =\n  let b = risky() catch:\n" &
              "    error.Invalid => 1\n  return b\n" &
              "proc main(): !void =\n  discard f()\n  discard g()\n")
    let rc = run(cvn, @["check", fCatch, "--diagnostics=json", "--quiet"])
    checkEq rc.code, 1, "multi2 catch: exit 1 (" & rc.output & ")"
    let dc = parseJson(rc.output.strip)
    checkEq dc["errors"].len, 3, "multi2 catch: три ошибки catch"
    var catchCodes: seq[string]
    for e in dc["errors"]:
      catchCodes.add e["code"].getStr
    check "E-DUP-CATCH" in catchCodes, "multi2 catch: E-DUP-CATCH"
    var cov = 0
    for code in catchCodes:
      if code == "E-CATCH-COVERAGE": inc cov
    checkEq cov, 2, "multi2 catch: две E-CATCH-COVERAGE"
    let fCode = cdir / "errcode_err.conv"
    writeFile(fCode, "{.profile: system.}\nproc main(): !void =\n" &
              "  let a = error.bad1\n  let b = error.bad2\n" &
              "  discard a\n  discard b\n")
    let rk = run(cvn, @["check", fCode, "--diagnostics=json", "--quiet"])
    checkEq rk.code, 1, "multi2 errcode: exit 1 (" & rk.output & ")"
    let dk = parseJson(rk.output.strip)
    checkEq dk["errors"].len, 2, "multi2 errcode: два неизвестных кода"
    if dk["errors"].len >= 2:
      checkEq dk["errors"][0]["code"].getStr, "E-ERROR-CODE", "multi2 errcode: код 0"
      checkEq dk["errors"][1]["line"].getInt, 4, "multi2 errcode: строка 1"
    putEnv("CVN_MULTI_ERROR", "errcode")
    let rk1 = run(cvn, @["check", fCode, "--diagnostics=json", "--quiet"])
    putEnv("CVN_MULTI_ERROR", "")
    let dk1 = parseJson(rk1.output.strip)
    checkEq dk1["errors"].len, 2, "multi2 errcode: CVN_MULTI_ERROR=errcode — оба кода"
    let tk = run(cvn, @["check", fArgs, "--quiet"])
    checkEq tk.code, 1, "multi2: текст exit 1"
    check tk.output.count("error[") == 1, "multi2: текст — только первая ошибка"

group("c-units"):
  block:
    # Линт --lint: W-TRY-REDUNDANT и W-TRY-NESTED, без --lint — тишина.
    let j = checkRun(@[fixtures / "lint_try.conv", "--lint",
                       "--diagnostics=json", "--quiet"])
    checkEq j.code, 0, "lint try: exit code (" & j.output & ")"
    let doc = parseJson(j.output.strip)
    var codes: seq[string]
    for w in doc["warnings"]:
      codes.add w["code"].getStr
    check "W-TRY-REDUNDANT" in codes, "lint try: W-TRY-REDUNDANT"
    check "W-TRY-NESTED" in codes, "lint try: W-TRY-NESTED"
    let n = checkRun(@[fixtures / "lint_try.conv", "--diagnostics=json",
                       "--quiet"])
    let ndoc = parseJson(n.output.strip)
    checkEq ndoc["warnings"].len, 0, "lint try off: предупреждений нет"
    let txt = checkRun(@[fixtures / "lint_try.conv", "--lint", "--quiet"])
    check "warning[W-TRY-REDUNDANT]" in txt.output, "lint try text: код"
    check "warning[W-TRY-NESTED]" in txt.output, "lint try text: код 2"
    let off = checkRun(@[fixtures / "lint_try.conv", "--lint",
                         "--no-warnings", "--quiet"])
    check "W-TRY-REDUNDANT" notin off.output, "lint try no-warnings: тишина"

group("c-units"):
  block:
    # try await — такой же лишний try: W-TRY-REDUNDANT в propagate и
    # W-TRY-NESTED в try:-регионе; голый await без предупреждений.
    let r = checkRun(@[fixtures / "lint_try_await.conv", "--lint",
                       "--diagnostics=json", "--quiet"])
    checkEq r.code, 0, "lint try await: exit code (" & r.output & ")"
    let doc = parseJson(r.output.strip)
    checkEq doc["warnings"].len, 2, "lint try await: два предупреждения"
    var codes: seq[string]
    for w in doc["warnings"]:
      codes.add w["code"].getStr
      check "исключение" notin w["hint"].getStr,
            "lint try await: hint без исключения"
    check "W-TRY-REDUNDANT" in codes, "lint try await: W-TRY-REDUNDANT"
    check "W-TRY-NESTED" in codes, "lint try await: W-TRY-NESTED"
    let off = checkRun(@[fixtures / "lint_try_await.conv", "--diagnostics=json",
                         "--quiet"])
    let odoc = parseJson(off.output.strip)
    checkEq odoc["warnings"].len, 0, "lint try await off: предупреждений нет"

group("c-units"):
  block:
    # Последовательные try в обычной !T-функции → W-TRY-SEQUENCE (одно на серию).
    let r = checkRun(@[fixtures / "lint_try_sequence.conv", "--lint",
                       "--diagnostics=json", "--quiet"])
    checkEq r.code, 0, "lint try sequence: exit code (" & r.output & ")"
    let doc = parseJson(r.output.strip)
    checkEq doc["warnings"].len, 1, "lint try sequence: одно предупреждение"
    let w = doc["warnings"][0]
    checkEq w["code"].getStr, "W-TRY-SEQUENCE", "lint try sequence: код"
    check "try:" in w["hint"].getStr, "lint try sequence: hint про try:"
    let off = checkRun(@[fixtures / "lint_try_sequence.conv", "--diagnostics=json",
                         "--quiet"])
    let odoc = parseJson(off.output.strip)
    checkEq odoc["warnings"].len, 0, "lint try sequence off: предупреждений нет"

group("c-units"):
  block:
    # Процедура без обработки ошибок → W-TRY-PROPAGATE вместо try.
    let r = checkRun(@[fixtures / "lint_try_propagate.conv", "--lint",
                       "--diagnostics=json", "--quiet"])
    checkEq r.code, 0, "lint try propagate: exit code (" & r.output & ")"
    let doc = parseJson(r.output.strip)
    checkEq doc["warnings"].len, 1, "lint try propagate: одно предупреждение"
    let w = doc["warnings"][0]
    checkEq w["code"].getStr, "W-TRY-PROPAGATE", "lint try propagate: код"
    check "{.propagate.}" in w["hint"].getStr,
          "lint try propagate: hint про {.propagate.}"
    let off = checkRun(@[fixtures / "lint_try_propagate.conv",
                         "--diagnostics=json", "--quiet"])
    let odoc = parseJson(off.output.strip)
    checkEq odoc["warnings"].len, 0,
            "lint try propagate off: предупреждений нет"

group("c-units"):
  block:
    # --strict-propagate не поднимает линт-сайты в ошибку.
    let r = checkRun(@[fixtures / "lint_try.conv", "--lint",
                       "--strict-propagate", "--quiet", "--no-warnings"])
    checkEq r.code, 0, "lint try strict: exit code (" & r.output & ")"

group("c-units"):
  block:
    # Коды выхода: usage (неизвестная команда, E-CLI) — 64; E-PROFILE-CONFLICT — 1.
    let q = run(cvn, @["no-such-command"])
    checkEq q.code, 64, "exit: неизвестная команда"
    let u = run(cvn, @["check", fixtures / "err_propagate_clean.conv",
                       "--no-such-flag", "--quiet"])
    checkEq u.code, 64, "exit: E-CLI — 64"
    let e = checkRun(@[fixtures / "err_catch_duplicate.conv",
                       "--profile=kernel", "--quiet"])
    checkEq e.code, 1, "exit: E-PROFILE-CONFLICT остаётся 1"

group("c-units"):
  block:
    # cvn explain: описание и сайты; неизвестный код — exit 1.
    let r = run(cvn, @["explain", "E-UNHANDLED-RESULT"])
    checkEq r.code, 0, "explain: exit code (" & r.output & ")"
    check "E-UNHANDLED-RESULT" in r.output, "explain: код"
    check "описание:" in r.output, "explain: описание"
    check "sema.nim:" in r.output, "explain: сайт"
    let bad = run(cvn, @["explain", "E-NO-SUCH-CODE"])
    checkEq bad.code, 1, "explain unknown: exit code"

group("c-units"):
  block:
    # Реестр docs/error-codes.json актуален (если есть python).
    var py = findExe("python")
    if py.len == 0:
      py = findExe("python3")
    if py.len > 0:
      let r = run(py, @[root / "tools" / "gen_error_codes.py", "--check"])
      checkEq r.code, 0, "error-codes registry: --check (" & r.output & ")"

# ---------------------------------------------------------- e2e: producer/consumer
group("e2e-lang"):
  for workers in [0, 1]:
    var args = @["build", root / "tests" / "fixtures" / "producer_consumer.conv",
                 "-o", tmp / ("producer_consumer_" & $workers),
                 "--path=" & fixtures, "--path=" & stdlib,
                 "--runtime-path=" & runtime]
    if workers > 0:
      args.add "--fiber-workers=" & $workers
    let b = run(cvn, args)
    checkEq b.code, 0, "producer-consumer: сборка workers=" & $workers &
              " (" & b.output & ")"
    if b.code == 0:
      let r = run(tmp / ("producer_consumer_" & $workers), @[])
      checkEq r.code, 0, "producer-consumer: exit workers=" & $workers
      checkEq r.output, "producer-consumer-ok\n",
              "producer-consumer: stdout workers=" & $workers

# ------------------------------------------------------------ autodestroy
group("e2e-lang"):
  block:
    let b = buildFixture("autodestroy_basic.conv", "auto_basic", @["--debug"])
    checkEq b.code, 0, "autodestroy: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "autodestroy: exit code (" & r.output & ")"
      checkEq r.output, "hello world\nautodestroy-basic-ok\n",
              "autodestroy: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("autodestroy_module.conv", "auto_module", @["--debug"])
    checkEq b.code, 0, "autodestroy module: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "autodestroy module: exit code (" & r.output & ")"
      checkEq r.output, "autodestroy-module-ok\n", "autodestroy module: stdout"

group("e2e-lang"):
  for item in [("autodestroy_escape.conv", "auto_escape",
                "E-AUTODESTROY-ESCAPE"),
               ("autodestroy_alias.conv", "auto_alias",
                "E-AUTODESTROY-ALIAS"),
               ("autodestroy_assign.conv", "auto_assign",
                "E-AUTODESTROY-ASSIGN"),
               ("autodestroy_ctor.conv", "auto_ctor",
                "E-AUTODESTROY-ASSIGN"),
               ("autodestroy_spawn.conv", "auto_spawn",
                "E-AUTODESTROY-ESCAPE")]:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 1, item[0] & ": ошибка сборки"
    check item[2] in b.output, item[0] & ": код ошибки"

# ---------------------------------------------------------------- регионы
let regionPositives = [
  ("region_basic.conv", "region_basic",
   "after-region\ninvalid\nafter-region\nbounds\nafter-region\n" &
   "region-basic-ok\n"),
  ("region_control.conv", "region_control",
   "continue-arm\nbreak-arm\nregion-control-ok\n"),
  ("region_propagate.conv", "region_propagate",
   "propagated-eof\nregion-propagate-ok\n"),
  ("region_nested.conv", "region_nested",
   "inner\nafter-inner\nafter-outer\ndefer-caught\ndefer-after\n" &
   "region-nested-ok\n"),
  # defer/errdefer с `try` внутри тела очистки: раньше давали дубликаты
  # меток в C; проверяем также LIFO и что defer в регионе работает на функцию.
  ("err_cleanup_order.conv", "err_cleanup_order",
   "body-ok\ndefer-b\ndefer-a\nerrdefer-c\ndefer-c\ncaught\n" &
   "caught-bounds\nafter-region\ndefer-region\nerr-cleanup-ok\n"),
]

group("e2e-lang"):
  for item in regionPositives:
    let b = buildFixture(item[0], item[1], @["--debug"])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  for item in [("region_coverage.conv", "region_coverage", "E-CATCH-COVERAGE"),
               ("region_value.conv", "region_value", "E-TYPE")]:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 1, item[0] & ": ошибка сборки"
    check item[2] in b.output, item[0] & ": код ошибки"

# ---------------------------------------------------------------- e2e: seq
let seqPositives = [
  ("seq_basic.conv", "seq_basic", "seq-ok\n"),
  ("seq_initial.conv", "seq_initial", "seq-initial-ok\n"),
  ("seq_grow.conv", "seq_grow", "seq-grow-ok\n"),
  ("seq_slice.conv", "seq_slice", "seq-slice-ok\n"),
  ("seq_slice_empty.conv", "seq_slice_empty", "seq-slice-empty-ok\n"),
  ("seq_ptr_destroy.conv", "seq_ptr_destroy", "seq-destroy-ok\n"),
]

group("e2e-lang"):
  for item in seqPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  for item in [("seq_bounds.conv", "seq_bounds"),
               ("seq_set_bounds.conv", "seq_set_bounds"),
               ("seq_negative.conv", "seq_negative"),
               ("seq_slice_bounds.conv", "seq_slice_bounds"),
               ("seq_slice_start_negative.conv",
                "seq_slice_start_negative")]:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 2, item[0] & ": assert"

group("e2e-lang"):
  block:
    let b = buildFixture("seq_null_alloc.conv", "seq_null_alloc")
    checkEq b.code, 0, "seq null alloc: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 1, "seq null alloc: exit code"
      check "error[NoAllocator]" in r.output, "seq null alloc: ошибка"

group("e2e-lang"):
  block:
    let b = buildFixture("bad_deinit.conv", "bad_deinit")
    checkEq b.code, 1, "bad_deinit: ошибка сборки"
    check "E-UNDEF" in b.output, "bad_deinit: код ошибки"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "collections.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "collections example: запуск (" & r.output & ")"
    checkEq r.output, "collections-ok\n", "collections example: stdout"

# ---------------------------------------------------------------- e2e: Table
let tablePositives = [
  ("table_basic.conv", "table_basic", "table-basic-ok\n"),
  ("table_string_key.conv", "table_string_key", "table-string-key-ok\n"),
]

group("e2e-lang"):
  for item in tablePositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("table_null_alloc.conv", "table_null_alloc")
    checkEq b.code, 0, "table null alloc: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 1, "table null alloc: exit code"
      check "error[NoAllocator]" in r.output, "table null alloc: ошибка"

# ---------------------------------------------------------------- concepts/for
let iterPositives = [
  ("option_basic.conv", "option_basic", "option-ok\n"),
  ("iterator_break_continue.conv", "iterator_break_continue",
   "iterator-control-ok\n"),
  ("iterator_nested.conv", "iterator_nested", "iterator-nested-ok\n"),
]

group("e2e-lang"):
  for item in iterPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  for item in [("iterator_missing_concept.conv", "E-CONCEPT-MISSING"),
               ("iterator_missing_next.conv", "E-CONCEPT-METHOD"),
               ("iterator_bad_ret.conv", "E-CONCEPT-RET"),
               ("iterator_bad_params.conv", "E-CONCEPT-METHOD"),
               ("iterator_defer.conv", "E-DEFER-CONTROL")]:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 1, item[0] & ": ошибка сборки"
    check item[1] in b.output, item[0] & ": код ошибки"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "iterators.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "iterators example: запуск (" & r.output & ")"
    checkEq r.output, "iterators-ok\n", "iterators example: stdout"

# ---------------------------------------------------- e2e: for по коллекциям
let forCollectionPositives = [
  ("for_seq.conv", "for_seq", "for-seq-ok\n"),
  ("for_slice.conv", "for_slice", "for-slice-ok\n"),
  ("for_string.conv", "for_string", "for-string-ok\n"),
  ("for_buffer.conv", "for_buffer", "for-buffer-ok\n"),
  ("for_seq_control.conv", "for_seq_control",
   "for-seq-control-ok\n"),
  ("for_empty.conv", "for_empty", "for-empty-ok\n"),
]

group("e2e-lang"):
  for item in forCollectionPositives:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("for_option.conv", "for_option")
    checkEq b.code, 1, "for option: ошибка сборки"
    check "E-CONCEPT-MISSING" in b.output, "for option: код ошибки"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "file_io.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "file_io example: запуск (" & r.output & ")"
    check "file-io-ok" in r.output, "file_io example: stdout"
    check "entries:" in r.output, "file_io example: обход каталога"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "time_demo.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "time demo example: запуск (" & r.output & ")"
    check "time-demo-ok" in r.output, "time demo example: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("slice_basic.conv", "slice_basic")
    checkEq b.code, 0, "slice: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "slice: exit code"
      checkEq r.output, "slice-ok\n", "slice: stdout"

group("e2e-lang"):
  block:
    for f in ["slice_bounds.conv", "slice_buffer_bounds.conv"]:
      let b = buildFixture(f, f.splitFile.name)
      checkEq b.code, 0, f & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 2, f & ": assert вне границ"

group("e2e-lang"):
  block:
    let b = buildFixture("router_basic.conv", "router_basic")
    checkEq b.code, 0, "router basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "router basic: exit code"
      checkEq r.output, "router-ok\n", "router basic: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("router_e2e.conv", "router_e2e")
    checkEq b.code, 0, "router e2e: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "router e2e: exit code"
      checkEq r.output, "router-e2e-ok\n", "router e2e: stdout"

# ---------------------------------------------------------- e2e: {.dynlib.}
group("e2e-lang"):
  block:
    var args: seq[string]
    when defined(macosx):
      args = @["-dynamiclib"]
    else:
      args = @["-shared"]
      when not defined(windows):
        args.add "-fPIC"
    args.add @["-o", tmp / dynlibProbeName, fixtures / "dynlib_probe.c"]
    let b = run("gcc", args)
    checkEq b.code, 0, "dynlib: сборка тестовой библиотеки (" & b.output & ")"

group("e2e-lang"):
  for item in [("dynlib_basic.conv", "dynlib-ok"),
               ("dynlib_core.conv", "dynlib-core-ok"),
               ("dynlib_lazy.conv", "dynlib-lazy-ok"),
               ("dynlib_stdcall.conv", "stdcall-ok"),
               ("dynlib_threads.conv", "dynlib-threads-ok")]:
    let b = buildFixture(item[0], item[0])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = runWithDynlib(b.exe)
      checkEq r.code, 0, item[0] & ": exit code (" & r.output & ")"
      checkEq r.output, item[1] & "\n", item[0] & ": stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("dynlib_missing.conv", "dynlib_missing")
    checkEq b.code, 0, "dynlib_missing: собирается (" & b.output & ")"
    if b.code == 0:
      let r = runWithDynlib(b.exe)
      checkEq r.code, 2, "dynlib_missing: код паники (" & r.output & ")"
      check "dynamic library" in r.output, "dynlib_missing: текст паники"
      check "cvn_no_such_library_xyz" in r.output,
            "dynlib_missing: имя библиотеки в панике"

group("e2e-lang"):
  block:
    let b = buildFixture("dynlib_missing_symbol.conv", "dynlib_missing_symbol")
    checkEq b.code, 0, "dynlib_missing_symbol: собирается (" & b.output & ")"
    if b.code == 0:
      let r = runWithDynlib(b.exe)
      checkEq r.code, 2, "dynlib_missing_symbol: код паники (" & r.output & ")"
      check "dynlib_absent" in r.output,
            "dynlib_missing_symbol: имя символа в панике"
      check "cvn_test_dynlib" in r.output,
            "dynlib_missing_symbol: имя библиотеки в панике"

group("e2e-lang"):
  for item in [("ffi_cstring.conv", "ffi-cstring-ok"),
               ("ffi_outparam.conv", "ffi-outparam-ok"),
               ("ffi_fail.conv", "ffi-fail-ok")]:
    let b = buildFixture(item[0], item[0])
    checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, item[0] & ": exit code"
      checkEq r.output, item[1] & "\n", item[0] & ": stdout"

group("e2e-lang"):
  block:
    let exe = tmp / ("destroy_unified" & ExeSuffix)
    let b = runRaw(cvn, @["build", fixtures / "destroy_unified.conv",
                          "-o", exe, "--path=" & fixtures,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--debug", "--quiet"])
    checkEq b.code, 0, "destroy unified: собирается (" & b.output & ")"
    if b.code == 0:
      let r = runRaw(exe, @[])
      checkEq r.code, 0, "destroy unified: exit code"
      checkEq r.output, "destroy-unified-ok\n", "destroy unified: stdout"

group("e2e-lang"):
  block:
    let exe = tmp / ("debug_clean" & ExeSuffix)
    let b = runRaw(cvn, @["build", fixtures / "debug_mode_clean.conv",
                          "-o", exe, "--path=" & fixtures,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--debug", "--quiet"])
    checkEq b.code, 0, "debug mode: clean собирается (" & b.output & ")"
    if b.code == 0:
      let r = runRaw(exe, @[])
      checkEq r.code, 0, "debug mode: clean exit code"
      checkEq r.output, "debug-clean-ok\n", "debug mode: clean stdout"

group("e2e-lang"):
  block:
    let exe = tmp / ("debug_nested" & ExeSuffix)
    let b = runRaw(cvn, @["build", fixtures / "debug_mode_nested.conv",
                          "-o", exe, "--path=" & fixtures,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--debug", "--quiet"])
    checkEq b.code, 0, "debug mode: nested собирается (" & b.output & ")"
    if b.code == 0:
      let r = runRaw(exe, @[])
      checkEq r.code, 0, "debug mode: nested exit code"
      checkEq r.output, "debug-nested-ok\n", "debug mode: nested stdout"

group("e2e-lang"):
  block:
    let exe = tmp / ("debug_leak" & ExeSuffix)
    let b = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                          "-o", exe, "--path=" & fixtures,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--quiet"])
    checkEq b.code, 0, "debug mode: default собирается (" & b.output & ")"
    if b.code == 0:
      let r = runRaw(exe, @[])
      checkEq r.code, 0, "debug mode: report-only exit code"
      check "leaked" in r.output, "debug mode: leak report"
      check "report-only" in r.output, "debug mode: report-only hint"
      check "xy" in r.output, "debug mode: stdout before leak"
      let oldFail = getEnv("CVN_DEBUG_FAIL_ON_LEAK")
      putEnv("CVN_DEBUG_FAIL_ON_LEAK", "1")
      let rs = runRaw(exe, @[])
      if oldFail.len > 0: putEnv("CVN_DEBUG_FAIL_ON_LEAK", oldFail)
      else: putEnv("CVN_DEBUG_FAIL_ON_LEAK", "")
      checkEq rs.code, 3, "debug mode: env strict exit code"
      check "leaked" in rs.output, "debug mode: env strict report"

      # cvn-leak.json (схема cvn-leak-1): файл в CVN_REPORT_DIR, в том числе
      # при exit 3, и пустой отчёт blocks: 0 после чистой правки.
      let leakDir = tmp / "leak_json"
      if dirExists(leakDir):
        removeDir(leakDir)
      putEnv("CVN_DEBUG_LEAK_JSON", "1")
      putEnv("CVN_REPORT_DIR", leakDir)
      let rj = runRaw(exe, @[])
      let jpath = leakDir / "cvn-leak.json"
      checkEq rj.code, 0, "leak json: report-only exit code"
      check fileExists(jpath), "leak json: файл создан"
      if fileExists(jpath):
        let js = parseJson(readFile(jpath))
        checkEq js["schema"].getStr, "cvn-leak-1", "leak json: схема"
        checkEq js["blocks"].getInt, 1, "leak json: число блоков"
        check js["bytes"].getInt > 0, "leak json: байты"
        checkEq js["sites"].len, 1, "leak json: один сайт"
        checkEq js["sites"][0]["count"].getInt, 1, "leak json: count сайта"
        check js["sites"][0].hasKey("tag"), "leak json: tag"
        check js["sites"][0].hasKey("where"), "leak json: where"
      putEnv("CVN_DEBUG_FAIL_ON_LEAK", "1")
      let rjs = runRaw(exe, @[])
      putEnv("CVN_DEBUG_FAIL_ON_LEAK", "")
      checkEq rjs.code, 3, "leak json: строгий exit 3"
      check fileExists(jpath), "leak json: файл при exit 3"
      let lrep = leakDir / "cvn-report.json"
      check fileExists(lrep), "report leak: cvn-report.json при exit 3"
      if fileExists(lrep):
        let rd = parseJson(readFile(lrep))
        checkEq rd["schema"].getStr, "cvn-report-1", "report leak: схема"
        checkEq rd["reason"].getStr, "leak", "report leak: reason"
        checkEq rd["exitCode"].getInt, 3, "report leak: exitCode"
      putEnv("CVN_DEBUG_LEAK_JSON", "")
      putEnv("CVN_REPORT_DIR", "")

group("e2e-lang"):
  block:
    # --leak-check=fail: строгий бинарник без env; report-бинарник рядом;
    # env=0 перекрывает strict (проверяет и cache namespace).
    let strictExe = tmp / ("leak_strict" & ExeSuffix)
    let bs = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                           "-o", strictExe, "--path=" & fixtures,
                           "--path=" & stdlib, "--runtime-path=" & runtime,
                           "--debug", "--leak-check=fail", "--quiet"])
    checkEq bs.code, 0, "leak-check fail: собирается (" & bs.output & ")"
    if bs.code == 0:
      let rs = runRaw(strictExe, @[])
      checkEq rs.code, 3, "leak-check fail: exit code"
      check "leaked" in rs.output, "leak-check fail: report"
      let oldFail = getEnv("CVN_DEBUG_FAIL_ON_LEAK")
      putEnv("CVN_DEBUG_FAIL_ON_LEAK", "0")
      let ro = runRaw(strictExe, @[])
      if oldFail.len > 0: putEnv("CVN_DEBUG_FAIL_ON_LEAK", oldFail)
      else: putEnv("CVN_DEBUG_FAIL_ON_LEAK", "")
      checkEq ro.code, 0, "leak-check fail: env=0 override"
      check "report-only" in ro.output, "leak-check fail: env=0 hint"

    let reportExe = tmp / ("leak_report" & ExeSuffix)
    let br = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                           "-o", reportExe, "--path=" & fixtures,
                           "--path=" & stdlib, "--runtime-path=" & runtime,
                           "--debug", "--leak-check=report", "--quiet"])
    checkEq br.code, 0, "leak-check report: собирается (" & br.output & ")"
    if br.code == 0:
      let rr = runRaw(reportExe, @[])
      checkEq rr.code, 0, "leak-check report: exit code"
      check "leaked" in rr.output, "leak-check report: отчёт"

    let cleanExe = tmp / ("leak_clean" & ExeSuffix)
    let bc = runRaw(cvn, @["build", fixtures / "debug_mode_clean.conv",
                           "-o", cleanExe, "--path=" & fixtures,
                           "--path=" & stdlib, "--runtime-path=" & runtime,
                           "--debug", "--leak-check=fail", "--quiet"])
    checkEq bc.code, 0, "leak-check clean: собирается (" & bc.output & ")"
    if bc.code == 0:
      let rc = runRaw(cleanExe, @[])
      checkEq rc.code, 0, "leak-check clean: exit code"
      check "leaked" notin rc.output, "leak-check clean: нет отчёта"

      let cleanDir = tmp / "leak_json_clean"
      if dirExists(cleanDir):
        removeDir(cleanDir)
      putEnv("CVN_DEBUG_LEAK_JSON", "1")
      putEnv("CVN_REPORT_DIR", cleanDir)
      let rcj = runRaw(cleanExe, @[])
      putEnv("CVN_DEBUG_LEAK_JSON", "")
      putEnv("CVN_REPORT_DIR", "")
      checkEq rcj.code, 0, "leak json clean: exit code"
      let cpath = cleanDir / "cvn-leak.json"
      check fileExists(cpath), "leak json clean: файл создан"
      if fileExists(cpath):
        let cj = parseJson(readFile(cpath))
        checkEq cj["schema"].getStr, "cvn-leak-1", "leak json clean: схема"
        checkEq cj["blocks"].getInt, 0, "leak json clean: blocks=0"
        checkEq cj["sites"].len, 0, "leak json clean: sites пуст"

    let badRelease = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                                   "-o", tmp / ("leak_rel" & ExeSuffix),
                                   "--path=" & fixtures,
                                   "--path=" & stdlib, "--runtime-path=" & runtime,
                                   "--release", "--leak-check=fail", "--quiet"])
    checkEq badRelease.code, 64, "leak-check fail: release запрещён"
    check "E-CLI" in badRelease.output, "leak-check fail: release код ошибки"

    let badValue = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                                 "-o", tmp / ("leak_bad" & ExeSuffix),
                                 "--path=" & fixtures,
                                 "--path=" & stdlib, "--runtime-path=" & runtime,
                                 "--leak-check=bogus", "--quiet"])
    checkEq badValue.code, 64, "leak-check bogus: ошибка"
    check "E-CLI" in badValue.output, "leak-check bogus: код ошибки"

group("e2e-lang"):
  block:
    let exe = tmp / ("release_leak" & ExeSuffix)
    let b = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                          "-o", exe, "--path=" & fixtures,
                          "--path=" & stdlib, "--runtime-path=" & runtime,
                          "--release", "--quiet"])
    checkEq b.code, 0, "release mode: собирается (" & b.output & ")"
    if b.code == 0:
      let r = runRaw(exe, @[])
      checkEq r.code, 0, "release mode: leak не проверяется"
      check "leaked" notin r.output, "release mode: нет leak report"

group("e2e-lang"):
  block:
    let b = buildFixture("json_basic.conv", "json_basic")
    checkEq b.code, 0, "json basic: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "json basic: exit code"
      checkEq r.output,
        "{\"name\":\"Ann\",\"age\":30,\"tags\":[1,2]}\njson-ok\n",
        "json basic: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("json_nested.conv", "json_nested")
    checkEq b.code, 0, "json nested: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "json nested: exit code"
      checkEq r.output,
        "{\"name\":\"Bob\",\"address\":{\"city\":\"Moscow\",\"zip\":101},\"nick\":\"bobby\",\"scores\":[10,20]}\njson-nested-ok\n",
        "json nested: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("json_option.conv", "json_option")
    checkEq b.code, 0, "json option: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "json option: exit code"
      checkEq r.output,
        "{\"value\":42,\"name\":\"x\"}\njson-option-ok\n",
        "json option: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("json_errors.conv", "json_errors")
    checkEq b.code, 0, "json errors: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "json errors: exit code"
      checkEq r.output, "json-errors-ok\n", "json errors: stdout"

group("e2e-lang"):
  for item in [("json_bad_field.conv", "E-JSON-TYPE"),
               ("json_nested_missing.conv", "E-JSON-DERIVE-REQUIRED"),
               ("json_from_undrived.conv", "E-JSON-DERIVE-REQUIRED"),
               ("json_generic_derive.conv", "E-DERIVE-JSON")]:
    let b = buildFixture(item[0], item[1])
    checkEq b.code, 1, item[0] & ": ошибка сборки"
    check item[1] in b.output, item[0] & ": код ошибки"

group("e2e-lang"):
  block:
    let r = run(cvn, @["run", root / "examples" / "json.conv",
                       "--path=" & stdlib, "--runtime-path=" & runtime,
                       "--quiet"])
    checkEq r.code, 0, "json example: запуск (" & r.output & ")"
    check "json-ok" in r.output, "json example: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("http_parser.conv", "http_parser")
    checkEq b.code, 0, "http parser: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "http parser: exit code"
      checkEq r.output, "http-parser-ok\n", "http parser: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("http_reasons.conv", "http_reasons", @["--debug"])
    checkEq b.code, 0, "http reasons: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "http reasons: exit code (" & r.output & ")"
      checkEq r.output, "http-reasons-ok\n", "http reasons: stdout"

group("e2e-lang"):
  block:
    let b = buildFixture("http_e2e.conv", "http_e2e")
    checkEq b.code, 0, "http e2e: собирается (" & b.output & ")"
    if b.code == 0:
      let r = run(b.exe, @[])
      checkEq r.code, 0, "http e2e: exit code"
      checkEq r.output, "http-e2e-ok\n", "http e2e: stdout"

group("e2e-lang"):
  block:
    let b = run(cvn, @["build", root / "examples" / "http_server.conv",
                       "-o", tmp / "http_server",
                       "--path=" & stdlib, "--runtime-path=" & runtime])
    checkEq b.code, 0, "http_server example: собирается (" & b.output & ")"

# ---------------------------------------------------------------- e2e: version
group("cli-docs"):
  block:
    let r = run(cvn, @["version"])
    checkEq r.code, 0, "version: exit code"
    check "0.32.0" in r.output, "version: номер версии"

# ------------------------------------------------------------ e2e: стиль ANSI
group("cli-docs"):
  block:
    let plain = run(cvn, @["version"])
    check "\x1b[" notin plain.output, "style: plain без ANSI"
    check "➜" notin plain.output, "style: plain без иконки"

group("cli-docs"):
  block:
    withEnv("CVN_COLOR", "1"):
      let r = run(cvn, @["version"])
      check "\x1b[1m92mcvn 0.32.0\x1b[0m" in r.output,
            "style: точная SGR-последовательность"
      check "0.32.0" in r.output, "style: версия сохранена"

group("cli-docs"):
  block:
    withEnv("CVN_COLOR", "1"):
      let cache = tmp / "style-clean-empty"
      if dirExists(cache):
        removeDir(cache)
      createDir(cache)
      let r = run(cvn, @["clean", "--cache-dir=" & cache, "--older-than=0"])
      checkEq r.code, 0, "style clean: exit code"
      check "ℹ" in r.output, "style clean: info icon"
      check "✓" in r.output, "style clean: success icon"
      check "\x1b[" in r.output, "style clean: ANSI"

group("cli-docs"):
  block:
    withEnv("NO_COLOR", "1"):
      withEnv("CVN_COLOR", ""):
        let r = run(cvn, @["version"])
        check "\x1b[" notin r.output, "style NO_COLOR: без ANSI"

group("cli-docs"):
  block:
    withEnv("TERM", "dumb"):
      withEnv("NO_COLOR", ""):
        withEnv("CVN_COLOR", ""):
          let r = run(cvn, @["version"])
          check "\x1b[" notin r.output, "style TERM=dumb: без ANSI"

# ------------------------------------- примеры из документации про ошибки
# Каждый ```conv-блок в docs/ERRORS.md должен собираться, кроме помеченных
# «Не компилируется намеренно»: такие обязаны падать на сборке.

proc dedentBlock(body: string): string =
  ## Примеры внутри markdown-списков сдвинуты отступом; компилятору нужен код
  ## с начала строки. Снимаем общий отступ блока.
  var minIndent = high(int)
  for ln in body.splitLines():
    if ln.strip().len == 0:
      continue
    var k = 0
    while k < ln.len and (ln[k] == ' ' or ln[k] == '\t'):
      inc k
    if k < minIndent:
      minIndent = k
  if minIndent == high(int) or minIndent == 0:
    return body
  var kept: seq[string]
  for ln in body.splitLines():
    if ln.len >= minIndent:
      kept.add ln[minIndent .. ^1]
    else:
      kept.add ln.strip()
  kept.join("\n")

group("cli-docs"):
  block:
    let doc = root / "docs" / "ERRORS.md"
    check fileExists(doc), "docs: ERRORS.md на месте"
    if fileExists(doc):
      var blocks: seq[string]
      var cur: seq[string]
      var inBlock = false
      for line in readFile(doc).splitLines():
        let s = line.strip()
        if not inBlock and s == "```conv":
          inBlock = true
          cur = @[]
          continue
        if inBlock and s == "```":
          inBlock = false
          blocks.add cur.join("\n")
          continue
        if inBlock:
          cur.add line
      check blocks.len >= 10, "docs: примеров найдено " & $blocks.len
      for idx, body in blocks:
        let f = tmp / ("doc_err_" & $idx & ".conv")
        let exe = tmp / ("doc_err_" & $idx)
        writeFile(f, dedentBlock(body) & "\n")
        let r = run(cvn, @["build", f, "-o", exe, "--path=" & fixtures,
                           "--path=" & stdlib, "--runtime-path=" & runtime,
                           "--quiet"])
        if "Не компилируется намеренно" in body:
          checkEq r.code, 1, "docs: пример " & $idx & " должен не собираться"
        else:
          checkEq r.code, 0,
                  "docs: пример " & $idx & " собирается (" & r.output & ")"
          if r.code == 0:
            let e = run(exe, @[])
            check e.code in [0, 2],
                  "docs: пример " & $idx & " запускается (" & e.output & ")"

# --- wire-in: core/io и фикстуры-сироты (этап 4 аудита, 17.12.2026) ---------
let ioPositives = @[
  ("alloc_reuse.conv", "alloc_reuse", "reuse-ok\n"),
  ("io_binary.conv", "io_binary", "io-binary-ok\n"),
  ("io_stream.conv", "io_stream", "io-stream-ok\n"),
]

group("e2e-runtime"):
  block:
    for item in ioPositives:
      let b = buildFixture(item[0], item[1])
      checkEq b.code, 0, item[0] & ": собирается (" & b.output & ")"
      if b.code == 0:
        let r = run(b.exe, @[])
        checkEq r.code, 0, item[0] & ": exit code"
        checkEq r.output, item[2], item[0] & ": stdout"

group("e2e-net"):
  block:
    let bIoNet = buildFixture("io_net.conv", "io_net")
    checkEq bIoNet.code, 0, "io_net.conv: собирается (" & bIoNet.output & ")"
    if bIoNet.code == 0:
      let r = run(bIoNet.exe, @[])
      checkEq r.code, 0, "io_net.conv: exit code"
      checkEq r.output, "io-net-ok\n", "io_net.conv: stdout"

# --- карта исходников: --line-map, cvn.map.json, читаемые локалы (этап C) ---
group("e2e-lang"):
  block:
    let lmDir = tmp / "linemap"
    if dirExists(lmDir):
      removeDir(lmDir)
    createDir(lmDir)
    let b = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                          "-o", lmDir / ("lm" & ExeSuffix),
                          "--path=" & fixtures, "--path=" & stdlib,
                          "--runtime-path=" & runtime,
                          "--emit-c=" & (lmDir / "c"), "--quiet"])
    checkEq b.code, 0, "line-map: debug собирается (" & b.output & ")"
    if b.code == 0:
      let mapPath = lmDir / "cvn.map.json"
      check fileExists(mapPath), "line-map: cvn.map.json рядом с бинарником"
      if fileExists(mapPath):
        let mp = parseJson(readFile(mapPath))
        checkEq mp["schema"].getStr, "cvn-map-1", "line-map: схема карты"
        check mp["modules"].len >= 1, "line-map: есть модули"
        var foundMain = false
        for m in mp["modules"]:
          check m["cfile"].getStr.endsWith(".c"), "line-map: cfile"
          check m["header"].getStr.endsWith(".h"), "line-map: header"
          for p in m["procs"]:
            check p["cname"].getStr.len > 0, "line-map: cname"
            check p["file"].getStr.endsWith(".conv"), "line-map: файл .conv"
            check p["line"].getInt > 0, "line-map: line"
            check p["endLine"].getInt >= p["line"].getInt, "line-map: endLine"
            check p["cLine"].getInt > 0, "line-map: cLine"
            check p["cEndLine"].getInt > p["cLine"].getInt, "line-map: cEndLine"
            if p["name"].getStr == "main":
              foundMain = true
        check foundMain, "line-map: процедура main в карте"
      var modC = ""
      for f in walkFiles(lmDir / "c" / "cvn_mod_*.c"):
        modC = readFile(f)
      check modC.len > 0, "line-map: модульный C сгенерирован"
      check "#line " in modC, "line-map: #line в debug-C"
      check ".conv\"" in modC, "line-map: #line указывает на .conv"
      check "v_s_" in modC, "line-map: читаемое имя локала (v_s_*)"

    # --no-line-map: прежний C без #line и с v<слот>.
    let offDir = tmp / "linemap_off"
    if dirExists(offDir):
      removeDir(offDir)
    createDir(offDir)
    let bo = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                           "-o", offDir / ("lm" & ExeSuffix),
                           "--path=" & fixtures, "--path=" & stdlib,
                           "--runtime-path=" & runtime,
                           "--emit-c=" & (offDir / "c"), "--quiet",
                           "--no-line-map"])
    checkEq bo.code, 0, "line-map off: собирается (" & bo.output & ")"
    if bo.code == 0:
      var offC = ""
      for f in walkFiles(offDir / "c" / "cvn_mod_*.c"):
        offC = readFile(f)
      check "#line " notin offC, "line-map off: нет #line"
      check "v_s_" notin offC, "line-map off: нет читаемых имён"

    # release: без #line даже по умолчанию (карта при этом пишется).
    let relDir = tmp / "linemap_rel"
    if dirExists(relDir):
      removeDir(relDir)
    createDir(relDir)
    let br = runRaw(cvn, @["build", fixtures / "debug_mode_leak.conv",
                           "-o", relDir / ("lm" & ExeSuffix),
                           "--path=" & fixtures, "--path=" & stdlib,
                           "--runtime-path=" & runtime,
                           "--emit-c=" & (relDir / "c"), "--release",
                           "--quiet"])
    checkEq br.code, 0, "line-map release: собирается (" & br.output & ")"
    if br.code == 0:
      var relC = ""
      for f in walkFiles(relDir / "c" / "cvn_mod_*.c"):
        relC = readFile(f)
      check "#line " notin relC, "line-map release: нет #line"
      check fileExists(relDir / "cvn.map.json"), "line-map release: карта есть"


# ------------------------------------------------ онлайн-наблюдение: схемы M0–M2
group("cli-docs"):
  block:
    let obsDir = tmp / "observe_schema"
    if dirExists(obsDir):
      removeDir(obsDir)
    createDir(obsDir)
    withEnv("CVN_REPORT_DIR", obsDir):
      withEnv("CVN_SNAPSHOT_FULL", "1"):
        let r = runRaw(cvn, @["run", root / "examples" / "observe_demo.conv",
                              "--debug", "--observe", "--mem=T0,T1",
                              "--profile", "--analyze", "--quiet"])
        checkEq r.code, 0, "observe: demo run (" & r.output & ")"
    let mem0Path = obsDir / "cvn-mem-1.T0.json"
    let mem1Path = obsDir / "cvn-mem-1.T1.json"
    let analysisPath = obsDir / "cvn-analysis-1.json"
    let profPath = obsDir / "cvn-prof-1.json"
    check fileExists(mem0Path), "observe: cvn-mem-1.T0.json создан"
    check fileExists(mem1Path), "observe: cvn-mem-1.T1.json создан"
    check fileExists(analysisPath), "observe: cvn-analysis-1.json создан"
    check fileExists(profPath), "observe: cvn-prof-1.json создан"
    if fileExists(mem0Path) and fileExists(mem1Path):
      let mem0 = parseJson(readFile(mem0Path))
      let mem1 = parseJson(readFile(mem1Path))
      checkEq mem0["schema"].getStr, "cvn-mem-1", "observe: схема T0"
      checkEq mem1["schema"].getStr, "cvn-mem-1", "observe: схема T1"
      checkEq mem0["phase"].getStr, "T0", "observe: phase T0"
      checkEq mem1["phase"].getStr, "T1", "observe: phase T1"
      check mem0.hasKey("consistent") and mem0["consistent"].kind == JBool,
            "observe: consistent — bool"
      check mem0["consistent"].getBool and mem1["consistent"].getBool,
            "observe: снимки консистентны (барьер stop-the-world)"
      check mem0.hasKey("barrierPauseUs") and mem0["barrierPauseUs"].kind == JInt,
            "observe: barrierPauseUs — число микросекунд паузы барьера"
      check mem0.hasKey("blocks") and mem0["blocks"].kind == JArray,
            "observe: CVN_SNAPSHOT_FULL=1 добавляет blocks[]"
      check mem1["totals"]["liveBytes"].getInt >
            mem0["totals"]["liveBytes"].getInt,
            "observe: liveBytes растёт между T0 и T1"
    if fileExists(profPath):
      let prof = parseJson(readFile(profPath))
      checkEq prof["schema"].getStr, "cvn-prof-1", "observe: схема live-дампа"
    let diffPath = obsDir / "cvn-mem-diff-1.json"
    let md = runRaw(cvn, @["memdiff", mem0Path, mem1Path,
                           "--out=" & diffPath])
    checkEq md.code, 0, "observe: cvn memdiff (" & md.output & ")"
    if fileExists(diffPath):
      let diff = parseJson(readFile(diffPath))
      checkEq diff["schema"].getStr, "cvn-mem-diff-1", "observe: схема diff"
      check diff["growth"].len > 0, "observe: diff нашёл рост"
    if fileExists(analysisPath):
      let analysis = parseJson(readFile(analysisPath))
      checkEq analysis["schema"].getStr, "cvn-analysis-1",
              "observe: схема analysis"
      var found = false
      for h in analysis["hypotheses"]:
        if h["id"].getStr == "mem-growth" and
           "observe_demo.conv" in h["site"].getStr:
          found = true
      check found, "observe: analyze нашёл mem-growth с сайтом"



group("cli-docs"):
  block:
    let obsDir = tmp / "observe_schema"
    if dirExists(obsDir):
      removeDir(obsDir)
    createDir(obsDir)
    withEnv("CVN_REPORT_DIR", obsDir):
      withEnv("CVN_SNAPSHOT_FULL", "1"):
        let r = runRaw(cvn, @["run", root / "examples" / "observe_demo.conv",
                              "--debug", "--observe", "--mem=T0,T1",
                              "--profile", "--analyze", "--quiet"])
        checkEq r.code, 0, "observe: demo run"
    let mem0Path = obsDir / "cvn-mem-1.T0.json"
    let mem1Path = obsDir / "cvn-mem-1.T1.json"
    if fileExists(mem0Path) and fileExists(mem1Path):
      let mem0 = parseJson(readFile(mem0Path))
      let mem1 = parseJson(readFile(mem1Path))
      checkEq mem0["schema"].getStr, "cvn-mem-1", "observe: схема T0"
      checkEq mem0["phase"].getStr, "T0", "observe: phase T0"
      check mem0.hasKey("blocks") and mem0["blocks"].kind == JArray,
            "observe: CVN_SNAPSHOT_FULL=1 добавляет blocks[]"
      check mem1["totals"]["liveBytes"].getInt >
            mem0["totals"]["liveBytes"].getInt,
            "observe: liveBytes растёт между T0 и T1"
    let analysisPath = obsDir / "cvn-analysis-1.json"
    if fileExists(analysisPath):
      let analysis = parseJson(readFile(analysisPath))
      var found = false
      for h in analysis["hypotheses"]:
        if h["id"].getStr == "mem-growth" and
           "observe_demo.conv" in h["site"].getStr:
          found = true
      check found, "observe: analyze нашёл mem-growth с сайтом"

group("cli-docs"):
  block:
    let fixtureDir = fixtures / "observe_artifacts"
    let outPath = tmp / "observe_artifacts_analysis.json"
    let r = runRaw(cvn, @["analyze", fixtureDir, "--out=" & outPath])
    checkEq r.code, 0, "observe: analyze фикстур"
    if fileExists(outPath):
      let doc = parseJson(readFile(outPath))
      checkEq doc["schema"].getStr, "cvn-analysis-1",
              "observe: схема analysis фикстур"
      var ids: seq[string] = @[]
      for h in doc["hypotheses"]:
        ids.add h["id"].getStr
      for expected in ["mem-growth", "small-allocs", "hot-proc-self",
                       "hot-proc-container", "fd-conflicts", "exec-imbalance",
                       "alloc-in-loop", "fine-grain-tasks", "busy-loop",
                       "bench-regression"]:
        check expected in ids, "observe: analyze правило " & expected


if groupsExecuted > 0:
  if not dirExists(tmp):
    createDir(tmp)
  var gf = open(timingsLogPath, fmAppend)
  for name, st in groupStats.pairs:
    let gObj = %*{"ts": epochTime(), "os": hostTag(), "group": name,
                  "seconds": st.seconds, "checks": st.checks,
                  "failures": st.failures, "xfails": st.xfails,
                  "xpasses": st.xpasses, "commit": testCommit,
                  "mode": (if fullRun: "full" else: "part")}
    gf.writeLine($gObj)
  gf.close()

if timingsEnabled:
  printTimings()

# Машинный отчёт о проверках: tests/tmp/test-report.json (или CVN_TEST_REPORT).
proc writeTestReport(fullRun: bool) =
  if groupsExecuted == 0 and checkRecords.len == 0:
    return
  if not dirExists(tmp):
    createDir(tmp)
  var checks = newJArray()
  for r in checkRecords:
    var o = %*{"group": r.groupName, "name": r.name, "ms": r.ms}
    if r.ok:
      o["status"] = %"pass"
    elif r.xfailed:
      o["status"] = %"xfail"
    else:
      o["status"] = %"fail"
    if r.hasCode:
      o["expected"] = %r.expected
      o["actual"] = %r.actual
    checks.add o
  var groups = newJArray()
  for name, st in groupStats.pairs:
    groups.add %*{"name": name, "checks": st.checks,
                  "failures": st.failures, "xfails": st.xfails,
                  "xpasses": st.xpasses, "seconds": st.seconds}
  let doc = %*{
    "schema": "cvn-test-report-1",
    "os": hostTag(),
    "commit": testCommit,
    "mode": (if fullRun: "full" else: "part"),
    "seconds": epochTime() - testStartedAt,
    "totals": {"checks": checksRun, "failures": failures,
               "xfails": xfails, "xpasses": xpasses},
    "groups": groups,
    "checks": checks
  }
  let envPath = getEnv("CVN_TEST_REPORT")
  let path = if envPath.len > 0: envPath else: (tmp / "test-report.json")
  writeFile(path, $doc & "\n")

writeTestReport(fullRun)

if xpasses > 0:
  echo "\nустаревших xfail-маркеров: ", xpasses,
       " (тест прошёл — этап реализован, снимите маркер)"
if failures > 0 or xpasses > 0:
  echo "\n", failures, " проверок провалено (всего ", checksRun,
       "), xfail ", xfails, ", xpass ", xpasses
  quit 1
else:
  echo "все проверки пройдены (проверок ", checksRun, ", xfail ", xfails, ")"

