## Опции сборки и пути по умолчанию.

import std/[os, strutils]
import threads

const CvnVersion* = "0.32.0"

type
  Verbosity* = enum
    vQuiet, vNormal, vVerbose

  LeakCheck* = enum
    lcReport, ## утечки только печатаются, код возврата не меняется
    lcFail    ## утечка -> exit 3 на atexit (debug-only)

  ReportPropagate* = enum
    rpNone, ## отчёт не запрошен
    rpText, ## --report-propagate: текст
    rpJson  ## --report-propagate=json: JSON для редактора/CI

  ## --backend: способ генерации кода.
  Backend* = enum
    bkC,     ## C11 через внешний компилятор
    bkNative ## нативный генератор

  ## --linker: кто собирает native-объекты в exe.
  LinkerKind* = enum
    lkBuiltin, ## свой линкер (по умолчанию для --backend=native)
    lkLd       ## внешний GNU ld по профилю (запасной путь)

  ## --library=NAME=DIR: именованный корень библиотеки на Convulsions.
  ## Импорт `NAME` ищет <root>/NAME.conv или <root>/init.conv,
  ## импорт `NAME/sub` — <root>/sub.conv.
  LibraryRoot* = object
    name*: string
    root*: string

  BuildOptions* = object
    entry*: string
    outFile*: string
    emitCDir*: string
    emitCSingle*: string
    ## --lib: собрать разделяемую библиотеку (.dll/.so) без main.
    ## Точки входа ABI — экспортируемые (`*`) процедуры входного модуля.
    lib*: bool
    ## --gui: Windows GUI-подсистема, без консольного окна.
    gui*: bool
    ## --extra-c: дополнительные C-файлы в линковку (мост/экспорт ABI).
    extraCs*: seq[string]
    ## --cc: gcc | clang | auto | путь к GCC-совместимому компилятору.
    cc*: string
    ## --backend: c (по умолчанию) или native.
    backend*: Backend
    ## --linker: ld (по умолчанию) или builtin.
    linker*: LinkerKind
    cflags*: string
    ldflags*: string
    release*: bool
    leakCheck*: LeakCheck
    runtimePath*: string
    profile*: string
    targetOs*: string
    defines*: seq[string]
    searchPaths*: seq[string]
    ## --library: именованные корни внешних библиотек (повторяемый флаг).
    libraries*: seq[LibraryRoot]
    dumpAst*: bool
    dumpHir*: bool
    dumpIsolation*: bool
    dumpPools*: bool
    keepTemp*: bool
    cacheDir*: string
    noCache*: bool
    cacheMaxAgeDays*: int
    cacheMaxSizeMb*: int
    fiberWorkers*: int
    ## --fiber-loop-workers=N: число потоков event loop (1..16).
    fiberLoopWorkers*: int
    ## --cvn-nproc=N: число логических ядер для процентных и cpu-спек domain.
    nproc*: int
    workersAlias*: bool
    stackKb*: int
    fiberContext*: string
    fiberStealingLanes*: bool
    threads*: ThreadsMode
    verbosity*: Verbosity
    ## Отчёт о неявных точках выхода ошибки (Н8) и строгий режим для CI.
    reportPropagate*: ReportPropagate
    strictPropagate*: bool
    noWarnings*: bool
    ## --diagnostics=json: машинный документ cvn-diag-1 в stdout.
    diagnosticsJson*: bool
    ## --lint: предупреждения о лишних try (W-TRY-REDUNDANT/W-TRY-NESTED).
    lint*: bool
    ## --line-map: #line-маркеры и читаемые имена локалов в debug-C.
    ## По умолчанию включено в debug (не --release); --no-line-map выключает.
    lineMap*: bool
    noLineMap*: bool
    ## --error-path: кольцо последних сайтов ошибки (cvn_err_path_push) в
    ## debug-C; сбрасывается при входе в catch. Только debug-сборка.
    errorPath*: bool
    ## --observe: запуск с контуром наблюдения; --analyze рядом с ним.
    observe*: bool
    analyzeObserve*: bool
    observeMem*: string
    ## cvn run --json: неблокирующий запуск, дескриптор cvn-run-1; --wait —
    ## дождаться завершения; --report-dir — каталог артефактов прогона;
    ## --json-out — файл для дескриптора (когда stdout занят логами).
    runJson*: bool
    runWait*: bool
    reportDir*: string
    jsonOut*: string
    ## --profile-functions: инструментация процедур и карта процедур даже в
    ## release и в режиме {:threads: threads:}; по умолчанию выключено.
    profileFunctions*: bool

proc defaultSearchPaths*(): seq[string] =
  let app = getAppDir()
  for cand in [app / "stdlib", app / ".." / "stdlib"]:
    if dirExists(cand):
      result.add cand
  if result.len == 0:
    result.add "stdlib"

proc defaultRuntimePath*(): string =
  let app = getAppDir()
  for cand in [app / "runtime", app / ".." / "runtime"]:
    if fileExists(cand / "cvnrt.h"):
      return cand
  "runtime"

proc defaultCacheDir*(): string =
  let envDir = getEnv("CVN_CACHE_DIR")
  if envDir.len > 0:
    return envDir
  when defined(windows):
    let local = getEnv("LOCALAPPDATA")
    if local.len > 0:
      return local / "cvn" / "cache"
    return getTempDir() / "cvn-cache"
  else:
    let xdg = getEnv("XDG_CACHE_HOME")
    if xdg.len > 0:
      return xdg / "cvn"
    return getHomeDir() / ".cache" / "cvn"

proc hostTargetOs*(): string =
  when defined(windows):
    return "windows"
  elif defined(linux):
    return "linux"
  elif defined(macosx):
    return "macosx"
  else:
    return "other"

proc effectiveTargetOs*(opts: BuildOptions): string =
  if opts.targetOs.len > 0 and opts.targetOs != "auto":
    return opts.targetOs
  return hostTargetOs()

proc targetDefines*(opts: BuildOptions): seq[string] =
  let os = effectiveTargetOs(opts)
  result.add os
  if os == "linux" or os == "macosx":
    result.add "posix"
  if opts.release:
    result.add "release"
  else:
    result.add "debug"
  result.add "system"
  for d in opts.defines:
    if d.len > 0 and d notin result:
      result.add d

proc validTargetOs*(name: string): bool =
  return name in ["auto", "windows", "linux", "macosx", "other"]

proc lineMapEnabled*(opts: BuildOptions): bool =
  ## Карта исходников в C: #line-маркеры и читаемые имена локалов.
  ## По умолчанию — в debug; --line-map включает и в release, --no-line-map
  ## выключает и в debug.
  opts.lineMap or (not opts.release and not opts.noLineMap)

proc errorPathEnabled*(opts: BuildOptions): bool =
  ## Путь ошибки в отчёте (поле errorPath): только debug и только с флагом.
  opts.errorPath and not opts.release

proc leakCheckName*(m: LeakCheck): string =
  case m
  of lcReport: "report"
  of lcFail: "fail"

proc splitPaths*(s: string): seq[string] =
  for p in s.split(PathSep):
    if p.len > 0:
      result.add p
