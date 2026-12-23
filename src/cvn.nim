## cvn — компилятор Convulsions (system profile, MVP).

import std/[os, strutils]
import cvnc/[diag, options, driver, progress, cacheclean, style, explain, bench,
             observe]

const Version = CvnVersion

proc usage() =
  emit(stdout, kHeader,
       "cvn " & Version & " — Convulsions compiler (system profile, MVP)")
  stdout.writeLine paint("Usage:", bold & brightCyan, stdout)
  echo """  cvn build <entry.conv> [-o <bin>] [--emit-c=DIR] [--emit-c-single=FILE]
                         [--cc=gcc|clang|msvc|auto|PATH] [--backend=c|native]
                         [--linker=ld|builtin]
                         [--lib] [--gui] [--extra-c=FILE]
                         [--cflags=FLAGS] [--ldflags=FLAGS]
                         [--path=DIR{;DIR}] [--library=NAME=DIR|DIR]
    [--debug|--release] [--leak-check=report|fail] [--define=NAME]
    [--target-os=OS] [--cache-dir=DIR] [--no-cache]
    [--cache-max-age=DAYS] [--cache-max-size=MB]
    [--fiber-workers=N] [--fiber-loop-workers=N] [--cvn-nproc=N] [--fiber-context=asm|ucontext]
                         [--fiber-stealing-lanes] [--stack-size=KB]
                         [--runtime-path=DIR] [--profile=system]
                         [--dump-ast] [--dump-hir] [--dump-isolation] [--dump-pools]
                         [--report-propagate[=text|json]] [--strict-propagate]
                         [--no-warnings] [--diagnostics=json] [--lint]
                         [--line-map|--no-line-map] [--error-path] [--keep-temp]
                         [-q|--quiet] [--verbose]
  cvn check <entry.conv> [флаги разрешения модулей и диагностик, как у build]
  cvn run <entry.conv> [--observe [--json] [--wait] [--mem=T0,T1] [--profile]
                         [--analyze] [--report-dir=DIR] [--json-out=FILE]] [-- <args>]
  cvn clean [--cache-dir=DIR] [--all] [--older-than=DAYS]
            [--max-size=MB] [--dry-run] [--force] [-q|--verbose]
  cvn explain <E-...|W-...>
  cvn bench <каталог> [--baseline <prev results.json>] [--threshold=5]
            [--runs=7] [--warmup=2] [--workers=N] [--out=FILE] [-q|--verbose]
  cvn version

cvn bench — единый раннер бенчмарков: собирает <каталог>/<имя каталога>.conv в
release, греет warmup раз, меряет runs прогонов (мс, монотонные часы), пишет
cvn-bench.json (схема cvn-bench-1): окружение, выборка, медиана, MAD, выбросы.
С --baseline сравнивает медиану с прошлым cvn-bench.json: рост выше
--threshold процентов — регрессия, код выхода 3; diff-отчёт
cvn-bench-diff.json (схема cvn-bench-diff-1) кладётся рядом с результатом.

cvn check прогоняет модули, семантику, HIR и анализы без кодогенерации и
C-компилятора. --diagnostics=json печатает в stdout документ cvn-diag-1
(errors[], warnings[], схема cvn-diag-1); человекочитаемое — в stderr.
Коды выхода: 0 — успех; 1 — диагностика компилятора; 2 — внутренняя ошибка
компилятора; 64 — ошибка командной строки (E-CLI, неизвестная команда).

Only the system profile is implemented. Two code backends: C11 (default)
and native x64.

--cc выбирает C-компилятор: gcc, clang, msvc, auto или путь к компилятору.
auto (по умолчанию) пробует gcc, затем clang, затем cc и cl. msvc требует
окружения Developer Command Prompt (vcvarsall.bat). --backend=native собирает
x64-код напрямую (COFF + встроенный линкер или ld); float поддержан в
выражениях, но не в параметрах и возврате процедур (E-NATIVE-FLOAT).

Без -o результат собирается в build/ (build/<имя>.exe; --lib — build/<имя>.dll
или .so) рядом с текущим каталогом, а не в корне дерева исходников.

--lib собирает разделяемую библиотеку (.dll/.so) без main: точками входа
становятся экспортируемые процедуры входного модуля (`*` или `export`),
C-имена — cvn_m_<module>_<proc>. --extra-c добавляет C-файлы в ту же линковку
(мост ABI, обёртка с cvn_recover_call). Библиотеки собираются только в режиме
{.threads: threads.}.

--gui собирает Windows-приложение с GUI-подсистемой: консольное окно не
создаётся. На других ОС флаг игнорируется; с --lib несовместим.

--library=NAME=DIR подключает внешнюю библиотеку: import NAME читает
<DIR>/NAME.conv (или <DIR>/init.conv), import NAME/sub — <DIR>/sub.conv.
Без NAME имя берётся из имени каталога. --path можно повторять: первое
вхождение заменяет пути по умолчанию, последующие добавляются.
"""

proc needValue(argv: seq[string]; i: var int; flag: string): string =
  if i + 1 >= argv.len:
    fail("E-CLI", "", 0, 0, "флаг " & flag & " требует значения")
  inc i
  argv[i]

proc identProblem(name: string): string =
  ## Пусто, если name — допустимый идентификатор.
  if name.len == 0:
    return "пустое имя"
  var first = true
  for ch in name:
    let ok = if first: ch.isAlphaAscii or ch == '_'
             else: ch.isAlphaNumeric or ch == '_'
    if not ok:
      return "недопустимый символ '" & $ch & "'"
    first = false
  ""

proc addDefine(opts: var BuildOptions; name: string) =
  let problem = identProblem(name)
  if problem.len > 0:
    fail("E-CLI", "", 0, 0,
         "некорректное имя define: '" & name & "' (" & problem & ")",
         "допустимы буквы, цифры и '_'; первый символ — буква или '_'")
  if name notin opts.defines:
    opts.defines.add name

proc addLibrary(opts: var BuildOptions; raw: string) =
  ## --library=NAME=DIR или --library=DIR (имя — из basename каталога).
  var name = ""
  var dir = raw
  let eq = raw.find('=')
  if eq >= 0:
    name = raw[0 ..< eq]
    dir = raw[eq + 1 .. ^1]
  if dir.len == 0:
    fail("E-LIBRARY", "", 0, 0, "пустой путь библиотеки: --library=" & raw)
  let abs = absolutePath(dir)
  if not dirExists(abs):
    fail("E-LIBRARY", "", 0, 0,
         "каталог библиотеки не найден: " & dir,
         "укажите --library=NAME=DIR с существующим каталогом")
  if name.len == 0:
    name = extractFilename(abs.strip(chars = {'/', '\\'}))
  let problem = identProblem(name)
  if problem.len > 0:
    fail("E-LIBRARY", "", 0, 0,
         "некорректное имя библиотеки: '" & name & "' (" & problem & ")",
         "задайте имя явно: --library=NAME=DIR")
  if name == "core":
    fail("E-LIBRARY", "", 0, 0,
         "имя библиотеки 'core' зарезервировано за стандартной библиотекой",
         "выберите другое имя: --library=mylib=DIR")
  for lib in opts.libraries:
    if lib.name == name:
      fail("E-LIBRARY", "", 0, 0,
           "библиотека '" & name & "' уже подключена: " & lib.root,
           "имена библиотек в одной сборке должны быть уникальны")
  opts.libraries.add LibraryRoot(name: name, root: abs)

proc parseIntFlag(flag, raw: string): int =
  var v = 0
  var ok = true
  try:
    v = parseInt(raw)
  except ValueError:
    ok = false
  if not ok:
    fail("E-CLI", "", 0, 0,
         "флаг " & flag & " требует целого числа: '" & raw & "'")
  if v < 0:
    fail("E-CLI", "", 0, 0,
         "флаг " & flag & " не может быть отрицательным")
  return v

proc parseLeakCheck(raw: string): LeakCheck =
  case raw
  of "report":
    lcReport
  of "fail":
    lcFail
  else:
    fail("E-CLI", "", 0, 0,
         "неизвестный режим проверки утечек: '" & raw & "'",
         "допустимы report и fail")

proc parseBackend(raw: string): Backend =
  case raw
  of "c":
    bkC
  of "native":
    bkNative
  else:
    fail("E-CLI", "", 0, 0,
         "неизвестный --backend: '" & raw & "'",
         "допустимы c и native")

proc parseLinker(raw: string): LinkerKind =
  case raw
  of "ld":
    lkLd
  of "builtin":
    lkBuiltin
  else:
    fail("E-CLI", "", 0, 0,
         "неизвестный --linker: '" & raw & "'",
         "допустимы ld и builtin")

proc parseFiberContext(raw: string): string =
  if raw == "asm" or raw == "ucontext":
    return raw
  fail("E-CLI", "", 0, 0,
       "неизвестный --fiber-context: '" & raw & "'",
       "допустимы asm и ucontext")

proc parseCli(argv: seq[string]): tuple[cmd: string, opts: BuildOptions,
                                        progArgs: seq[string]] =
  if argv.len == 0:
    fail("E-CLI", "", 0, 0, "не указана команда (build, run, version)")
  result.cmd = argv[0]
  result.opts.profile = "system"
  result.opts.verbosity = vNormal
  result.opts.searchPaths = defaultSearchPaths()
  result.opts.runtimePath = defaultRuntimePath()
  var sawQuiet = false
  var sawVerbose = false
  var sawPath = false
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a == "--":
      for k in i + 1 ..< argv.len:
        result.progArgs.add argv[k]
      break
    elif a == "-o" or a == "--out":
      result.opts.outFile = needValue(argv, i, a)
    elif a.startsWith("--out="):
      result.opts.outFile = a["--out=".len .. ^1]
    elif a.startsWith("--emit-c="):
      result.opts.emitCDir = a["--emit-c=".len .. ^1]
    elif a == "--emit-c":
      result.opts.emitCDir = needValue(argv, i, a)
    elif a.startsWith("--emit-c-single="):
      result.opts.emitCSingle = a["--emit-c-single=".len .. ^1]
    elif a == "--emit-c-single":
      result.opts.emitCSingle = needValue(argv, i, a)
    elif a == "--lib":
      result.opts.lib = true
    elif a == "--gui":
      result.opts.gui = true
    elif a.startsWith("--extra-c="):
      result.opts.extraCs.add a["--extra-c=".len .. ^1]
    elif a == "--extra-c":
      result.opts.extraCs.add needValue(argv, i, a)
    elif a.startsWith("--cc="):
      result.opts.cc = a["--cc=".len .. ^1]
    elif a == "--cc":
      result.opts.cc = needValue(argv, i, a)
    elif a.startsWith("--backend="):
      result.opts.backend = parseBackend(a["--backend=".len .. ^1])
    elif a == "--backend":
      result.opts.backend = parseBackend(needValue(argv, i, a))
    elif a.startsWith("--linker="):
      result.opts.linker = parseLinker(a["--linker=".len .. ^1])
    elif a == "--linker":
      result.opts.linker = parseLinker(needValue(argv, i, a))
    elif a.startsWith("--cflags="):
      result.opts.cflags = a["--cflags=".len .. ^1]
    elif a == "--cflags":
      result.opts.cflags = needValue(argv, i, a)
    elif a.startsWith("--ldflags="):
      result.opts.ldflags = a["--ldflags=".len .. ^1]
    elif a == "--ldflags":
      result.opts.ldflags = needValue(argv, i, a)
    elif a == "--release":
      result.opts.release = true
    elif a == "--debug":
      result.opts.release = false
    elif a.startsWith("--leak-check="):
      result.opts.leakCheck = parseLeakCheck(a["--leak-check=".len .. ^1])
    elif a == "--leak-check":
      result.opts.leakCheck = parseLeakCheck(needValue(argv, i, a))
    elif a.startsWith("--cache-dir="):
      result.opts.cacheDir = a["--cache-dir=".len .. ^1]
    elif a == "--cache-dir":
      result.opts.cacheDir = needValue(argv, i, a)
    elif a == "--no-cache":
      result.opts.noCache = true
    elif a.startsWith("--cache-max-age="):
      result.opts.cacheMaxAgeDays = parseInt(a["--cache-max-age=".len .. ^1])
    elif a == "--cache-max-age":
      result.opts.cacheMaxAgeDays = parseInt(needValue(argv, i, a))
    elif a.startsWith("--cache-max-size="):
      result.opts.cacheMaxSizeMb = parseInt(a["--cache-max-size=".len .. ^1])
    elif a == "--cache-max-size":
      result.opts.cacheMaxSizeMb = parseInt(needValue(argv, i, a))
    elif a.startsWith("--fiber-workers="):
      result.opts.fiberWorkers =
        parseIntFlag("--fiber-workers", a["--fiber-workers=".len .. ^1])
    elif a == "--fiber-workers":
      result.opts.fiberWorkers = parseIntFlag(a, needValue(argv, i, a))
    elif a.startsWith("--fiber-loop-workers="):
      result.opts.fiberLoopWorkers =
        parseIntFlag("--fiber-loop-workers", a["--fiber-loop-workers=".len .. ^1])
    elif a == "--fiber-loop-workers":
      result.opts.fiberLoopWorkers =
        parseIntFlag(a, needValue(argv, i, a))
    elif a.startsWith("--cvn-nproc="):
      result.opts.nproc = parseIntFlag("--cvn-nproc", a["--cvn-nproc=".len .. ^1])
    elif a == "--cvn-nproc":
      result.opts.nproc = parseIntFlag(a, needValue(argv, i, a))
    elif a.startsWith("--workers="):
      # Deprecated alias; сохраняется для старых скриптов.
      result.opts.fiberWorkers =
        parseIntFlag("--workers", a["--workers=".len .. ^1])
      result.opts.workersAlias = true
    elif a == "--workers":
      result.opts.fiberWorkers = parseIntFlag(a, needValue(argv, i, a))
      result.opts.workersAlias = true
    elif a.startsWith("--cflags="):
      result.opts.cflags = a["--cflags=".len .. ^1]
    elif a == "--cflags":
      result.opts.cflags = needValue(argv, i, a)
    elif a.startsWith("--ldflags="):
      result.opts.ldflags = a["--ldflags=".len .. ^1]
    elif a == "--ldflags":
      result.opts.ldflags = needValue(argv, i, a)
    elif a.startsWith("--stack-size="):
      result.opts.stackKb = parseInt(a["--stack-size=".len .. ^1])
    elif a.startsWith("--fiber-context="):
      result.opts.fiberContext = parseFiberContext(a["--fiber-context=".len .. ^1])
    elif a == "--fiber-context":
      result.opts.fiberContext = parseFiberContext(needValue(argv, i, a))
    elif a == "--fiber-stealing-lanes":
      result.opts.fiberStealingLanes = true
    elif a.startsWith("--path="):
      if not sawPath:
        result.opts.searchPaths = @[]
        sawPath = true
      for p in splitPaths(a["--path=".len .. ^1]):
        if p notin result.opts.searchPaths:
          result.opts.searchPaths.add p
    elif a == "--path":
      if not sawPath:
        result.opts.searchPaths = @[]
        sawPath = true
      for p in splitPaths(needValue(argv, i, a)):
        if p notin result.opts.searchPaths:
          result.opts.searchPaths.add p
    elif a.startsWith("--library="):
      addLibrary(result.opts, a["--library=".len .. ^1])
    elif a == "--library":
      addLibrary(result.opts, needValue(argv, i, a))
    elif a.startsWith("--runtime-path="):
      result.opts.runtimePath = a["--runtime-path=".len .. ^1]
    elif a == "--runtime-path":
      result.opts.runtimePath = needValue(argv, i, a)
    elif a.startsWith("--profile="):
      result.opts.profile = a["--profile=".len .. ^1]
    elif a == "--profile":
      if "--observe" in argv and
         (i + 1 >= argv.len or argv[i + 1].startsWith("-")):
        # cvn run --observe --profile: булев флаг включения CVN_PROF=1.
        discard
      else:
        result.opts.profile = needValue(argv, i, a)
    elif a.startsWith("--target-os="):
      result.opts.targetOs = a["--target-os=".len .. ^1]
    elif a == "--target-os":
      result.opts.targetOs = needValue(argv, i, a)
    elif a.startsWith("--define="):
      addDefine(result.opts, a["--define=".len .. ^1])
    elif a == "--define":
      addDefine(result.opts, needValue(argv, i, a))
    elif a.startsWith("-d:"):
      addDefine(result.opts, a["-d:".len .. ^1])
    elif a == "--dump-ast":
      result.opts.dumpAst = true
    elif a == "--dump-hir":
      result.opts.dumpHir = true
    elif a == "--dump-isolation":
      result.opts.dumpIsolation = true
    elif a == "--dump-pools":
      result.opts.dumpPools = true
    elif a == "--report-propagate":
      result.opts.reportPropagate = rpText
    elif a.startsWith("--report-propagate="):
      let mode = a["--report-propagate=".len .. ^1]
      case mode
      of "text":
        result.opts.reportPropagate = rpText
      of "json":
        result.opts.reportPropagate = rpJson
      else:
        fail("E-CLI", "", 0, 0,
             "неизвестный режим --report-propagate: '" & mode & "'",
             "допустимы text и json: --report-propagate=json")
    elif a == "--strict-propagate":
      result.opts.strictPropagate = true
    elif a == "--no-warnings":
      result.opts.noWarnings = true
    elif a.startsWith("--diagnostics="):
      let mode = a["--diagnostics=".len .. ^1]
      if mode == "json":
        result.opts.diagnosticsJson = true
      else:
        fail("E-CLI", "", 0, 0,
             "неизвестный режим --diagnostics: '" & mode & "'",
             "допустимо: json: --diagnostics=json")
    elif a == "--diagnostics":
      fail("E-CLI", "", 0, 0,
           "флаг --diagnostics требует значения",
           "допустимо: json: --diagnostics=json")
    elif a == "--lint":
      result.opts.lint = true
    elif a == "--line-map":
      result.opts.lineMap = true
    elif a == "--no-line-map":
      result.opts.noLineMap = true
    elif a == "--error-path":
      result.opts.errorPath = true
    elif a == "--observe":
      result.opts.observe = true
    elif a == "--analyze":
      result.opts.analyzeObserve = true
    elif a == "--profile-functions":
      result.opts.profileFunctions = true
    elif a == "--json":
      result.opts.runJson = true
    elif a == "--wait":
      result.opts.runWait = true
    elif a.startsWith("--report-dir="):
      result.opts.reportDir = a["--report-dir=".len .. ^1]
    elif a == "--report-dir":
      result.opts.reportDir = needValue(argv, i, a)
    elif a.startsWith("--json-out="):
      result.opts.jsonOut = a["--json-out=".len .. ^1]
    elif a == "--json-out":
      result.opts.jsonOut = needValue(argv, i, a)
    elif a.startsWith("--mem="):
      result.opts.observeMem = a["--mem=".len .. ^1]
    elif a == "--mem":
      result.opts.observeMem = needValue(argv, i, a)
    elif a == "--keep-temp":
      result.opts.keepTemp = true
    elif a == "-q" or a == "--quiet":
      sawQuiet = true
      result.opts.verbosity = vQuiet
    elif a == "--verbose":
      sawVerbose = true
      result.opts.verbosity = vVerbose
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг: " & a)
    else:
      if result.opts.entry.len == 0:
        result.opts.entry = a
      else:
        result.progArgs.add a
    inc i
  if sawQuiet and sawVerbose:
    fail("E-CLI", "", 0, 0,
         "флаги --quiet и --verbose взаимоисключающие")
  if result.opts.targetOs.len > 0 and not validTargetOs(result.opts.targetOs):
    fail("E-CLI", "", 0, 0,
         "неизвестный --target-os: " & result.opts.targetOs,
         "допустимо: auto, windows, linux, macosx, other")
  if result.opts.gui and result.opts.lib:
    fail("E-CLI", "", 0, 0,
         "--gui несовместим с --lib",
         "GUI-подсистема задаётся для исполняемого файла, а не для .dll/.so")

proc parseClean(argv: seq[string]): CleanOptions =
  result.cacheDir = ""
  result.all = false
  var hasSelector = false
  var i = 1
  while i < argv.len:
    let a = argv[i]
    if a == "--cache-dir":
      result.cacheDir = needValue(argv, i, a)
    elif a.startsWith("--cache-dir="):
      result.cacheDir = a["--cache-dir=".len .. ^1]
    elif a == "--all":
      result.all = true
      hasSelector = true
    elif a == "--older-than":
      result.olderThanDays = parseInt(needValue(argv, i, a))
      hasSelector = true
    elif a.startsWith("--older-than="):
      result.olderThanDays = parseInt(a["--older-than=".len .. ^1])
      hasSelector = true
    elif a == "--max-size":
      result.maxSizeMb = parseInt(needValue(argv, i, a))
      hasSelector = true
    elif a.startsWith("--max-size="):
      result.maxSizeMb = parseInt(a["--max-size=".len .. ^1])
      hasSelector = true
    elif a == "--dry-run":
      result.dryRun = true
    elif a in ["-h", "--help"]:
      usage()
      quit(0)
    elif a == "--force":
      result.force = true
    elif a == "-q" or a == "--quiet":
      result.quiet = true
    elif a == "--verbose":
      result.verbose = true
    else:
      fail("E-CLI", "", 0, 0, "неизвестный флаг clean: " & a)
    inc i
  if not hasSelector:
    result.all = true

proc realMain(argv: seq[string]): int =
  let cmd = if argv.len > 0: argv[0] else: ""
  if cmd in ["version", "--version", "-v"]:
    stdout.writeLine paint("cvn " & Version, bold & brightGreen, stdout)
    return 0
  if cmd in ["help", "--help", "-h"] or argv.len == 0:
    usage()
    return 0
  if cmd == "clean":
    discard cleanCache(parseClean(argv))
    return 0
  if cmd == "explain":
    return explainMain(argv)
  if cmd == "bench":
    return benchMain(argv)
  if cmd == "memdiff":
    return memdiffMain(argv)
  if cmd == "profdiff":
    return profdiffMain(argv)
  if cmd == "optimize-report":
    return optimizeReportMain(argv)
  if cmd == "verify":
    return verifyMain(argv)
  if cmd == "analyze":
    return analyzeMain(argv)
  if cmd == "snapshot":
    return snapshotMain(argv)
  if cmd == "_wait-run":
    return waitRunMain(argv)
  if cmd notin ["build", "run", "check"]:
    emit(stderr, kFailure, "cvn: неизвестная команда: " & cmd)
    usage()
    return 64

  let parsed = parseCli(argv)
  var opts = parsed.opts
  if opts.entry.len == 0:
    fail("E-CLI", "", 0, 0, "не указан входной файл")
  if opts.profile != "system":
    var hint = "в v0.31 реализован только system"
    if opts.profile == "kernel":
      hint = "профиль kernel переименован в system — используйте --profile=system"
    elif opts.profile == "user":
      hint = "в v0.31 реализован только system (user — v0.8)"
    fail("E-PROFILE-CONFLICT", "", 0, 0,
         "профиль " & opts.profile & " не поддерживается", hint)

  if parsed.cmd == "check":
    initProgress(opts.verbosity, 3)
    return checkMain(opts)
  initProgress(opts.verbosity, 6)
  if parsed.cmd == "build":
    discard build(opts)
    return 0
  else:
    if opts.lib:
      fail("E-CLI", opts.entry, 0, 0,
           "--lib несовместим с run",
           "соберите библиотеку командой cvn build --lib и вызывайте её из C")
    if opts.observe:
      return runObserveMain(opts, parsed.progArgs)
    return runMain(opts, parsed.progArgs)

const ExitUsage* = 64

proc wantsJsonDiag(argv: seq[string]): bool =
  ## Диагностика могла упасть до разбора флагов (E-CLI): ищем режим по argv.
  for a in argv:
    if a == "--diagnostics=json":
      return true
  false

proc main() =
  style.init()
  let argv = commandLineParams()
  let jsonWanted = wantsJsonDiag(argv)
  try:
    quit(realMain(argv))
  except CvnError as e:
    progress.failStage()
    let exitCode = if e.code == "E-CLI": ExitUsage else: 1
    if jsonWanted:
      # Мультиошибки фазы 1: errors[] со всеми ошибками верхнего уровня и
      # накопленными warnings; текстовый вывод первой ошибки не меняется.
      stdout.writeLine diagDocJson(errorsJsonAll(e), warningsJson(e.warnings))
    else:
      stderr.writeLine render(e)
    quit(exitCode)
  except CatchableError as e:
    progress.failStage()
    if jsonWanted:
      stdout.writeLine diagDocJson(@[internalErrorJson(e.msg)], @[])
    else:
      stderr.writeLine paint("error[E-INTERNAL]", bold & red) & ": " & e.msg
    quit(2)

main()
