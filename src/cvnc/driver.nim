## Драйвер: пайплайн, вызов cc, кэш объектов, временный каталог.

import std/[os, osproc, streams, strutils, tempfiles, sets, tables, algorithm,
            sequtils, times, monotimes, json]
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import diag, options, toolchain, backend, builtinlinker, modules, symbols, sema,
       lower, cgen, hir, ast, progress, usage, cacheclean, threads, effects,
       isolation, pools, propreport, journal

const exeSuffix = when defined(windows): ".exe" else: ""
const libSuffix = when defined(windows): ".dll"
                  elif defined(macosx): ".dylib"
                  else: ".so"

type
  BuildCache = object
    enabled: bool
    root: string
    namespaceHash: string
    activePath: string
    hits: int
    misses: int

proc runCC(cc: string; args: seq[string]): tuple[code: int, output: string] =
  try:
    let p = startProcess(cc, args = args,
                         options = {poUsePath, poStdErrToStdOut})
    result.output = p.outputStream.readAll()
    result.code = p.waitForExit()
    p.close()
  except IOError, OSError:
    fail("E-CC-NOT-FOUND", "", 0, 0, "не удалось запустить C-компилятор: " & cc)

proc hashText(s: string): string =
  $secureHash(s)

# --- mbedtls: поиск библиотеки для core/fiber/tls ---------------------------------

proc mbedtlsDirOk(dir: string): bool =
  if not fileExists(dir / "include" / "mbedtls" / "ssl.h"):
    return false
  when defined(windows):
    fileExists(dir / "lib" / "libmbedtls.a") or
      fileExists(dir / "lib" / "libmbedtls.dll.a") or
      fileExists(dir / "lib" / "mbedtls.lib")
  else:
    fileExists(dir / "lib" / "libmbedtls.a") or
      fileExists(dir / "lib" / "libmbedtls.so")

proc resolveMbedtlsDir(): string =
  ## Каталог mbedtls: env CVN_MBEDTLS_DIR, затем стандартные места.
  let fromEnv = getEnv("CVN_MBEDTLS_DIR")
  if fromEnv.len > 0 and mbedtlsDirOk(fromEnv):
    return fromEnv
  var candidates: seq[string]
  when defined(windows):
    candidates = @["C:/msys64/mingw64", "C:/msys64/ucrt64", "C:/msys64/clang64",
                   "C:/msys64/mingw32"]
    let vcpkg = getEnv("VCPKG_ROOT")
    if vcpkg.len > 0:
      candidates.add(vcpkg / "installed" / "x64-windows")
  else:
    candidates = @["/usr/local", "/usr", "/opt/homebrew", "/opt/local"]
  for c in candidates:
    if mbedtlsDirOk(c):
      return c
  ""

proc mbedtlsFlags(dir: string): tuple[cflags: string, ldflags: string] =
  ## Флаги компиляции/линковки mbedtls. На Windows линкуем статически, чтобы
  ## не зависеть от DLL в PATH (mbedtls собирается с -fstack-protector,
  ## поэтому нужен libssp; -lwinpthread — для статической сборки).
  result.cflags = "-I" & (dir / "include")
  when defined(windows):
    result.ldflags = "-L" & (dir / "lib") &
      " -Wl,-Bstatic -lmbedtls -lmbedx509 -lmbedcrypto -lssp -lwinpthread" &
      " -Wl,-Bdynamic -lbcrypt"
  else:
    result.ldflags = "-L" & (dir / "lib") &
      " -lmbedtls -lmbedx509 -lmbedcrypto"

proc runtimeHeadersHash(runtimeDir: string): string =
  var names: seq[string]
  for f in walkFiles(runtimeDir / "*.h"):
    names.add extractFilename(f)
  names.sort()
  var acc: string
  for n in names:
    acc.add n
    acc.add "\0"
    acc.add readFile(runtimeDir / n)
    acc.add "\0"
  result = hashText(acc)

proc createBuildTempDir(prefix: string): string =
  ## Временный каталог сборки: системный TEMP, а если запись туда запрещена
  ## (ограниченный токен, песочница) — каталог в текущей папке. Найденный
  ## каталог отдаётся дочернему cc через TEMP/TMP, иначе компилятор C упрётся
  ## в ту же недоступную папку.
  try:
    return createTempDir(prefix, "")
  except CatchableError:
    discard
  let base = getCurrentDir()
  try:
    let d = createTempDir(prefix, "", base)
    putEnv("TMP", d)
    putEnv("TEMP", d)
    return d
  except CatchableError:
    raise newException(IOError,
      "не удалось создать временный каталог: недоступны TEMP и " & base)

proc openCache(opts: BuildOptions; cc, ccVersion, runtimeDir: string): BuildCache =
  if opts.noCache:
    return
  let root = absolutePath(if opts.cacheDir.len > 0: opts.cacheDir
                          else: defaultCacheDir())
  let lock = root / ".clean.lock"
  if fileExists(lock):
    try:
      if getLastModificationTime(lock) >=
         getTime() - initDuration(hours = 2):
        fail("E-CACHE-BUSY", root, 0, 0,
             "кэш сейчас очищается", "повторите позже")
      else:
        removeFile(lock)
    except IOError, OSError:
      discard
  let ns = CvnVersion & "\0" & hostOS & "\0" & hostCPU & "\0" &
           absolutePath(runtimeDir) & "\0" & cc & "\0" & ccVersion & "\0" &
           (if opts.release: "release" else: "debug") & "\0" &
           "threads=" & threadsModeName(opts.threads) & "\0" &
           "lib=" & $(opts.lib) & "\0" &
           "gui=" & $(opts.gui) & "\0" &
           "leak=" & $opts.leakCheck & "\0" &
           "lineMap=" & $lineMapEnabled(opts) & "\0" &
           opts.cflags & "\0" & runtimeHeadersHash(runtimeDir) &
           "\0sections-gc-v1"
  result.namespaceHash = hashText(ns)
  try:
    createDir(root)
    result.root = root
    result.enabled = true
    createDir(root / result.namespaceHash)
    touchPath(root / result.namespaceHash / ".last-used")
    result.activePath = root / (".active." & $getCurrentProcessId())
    writeFile(result.activePath, $getCurrentProcessId())
    progress.verbose("cache: " & root)
  except CatchableError:
    progress.info("cache недоступен: " & root & "; сборка без кэша")
    result.enabled = false

proc closeCache(cache: var BuildCache) =
  if cache.enabled and cache.activePath.len > 0:
    try:
      if fileExists(cache.activePath):
        removeFile(cache.activePath)
    except IOError, OSError:
      discard

proc cacheObjectPath(cache: BuildCache; objSuffix, unitName, content,
                     depsHash: string): string =
  let key = hashText(cache.namespaceHash & "\0" & unitName & "\0" &
                     depsHash & "\0" & content)
  cache.root / cache.namespaceHash / (key & objSuffix)

proc normPath(p: string): string =
  when defined(windows):
    return p.replace('\\', '/').toLowerAscii()
  else:
    return p.replace('\\', '/')

proc extractSourceBody(preprocessed, sourcePath: string): string =
  ## Берём из `cc -E` только строки исходного .c, без содержимого заголовков.
  let want = normPath(sourcePath)
  var current = ""
  var sawMarker = false
  for line in preprocessed.splitLines():
    let trimmed = line.strip()
    if trimmed.startsWith("#") and
       (trimmed.startsWith("# ") or trimmed.startsWith("#line ")):
      sawMarker = true
      let firstQuote = trimmed.find('"')
      let secondQuote = if firstQuote >= 0: trimmed.find('"', firstQuote + 1) else: -1
      if firstQuote >= 0 and secondQuote > firstQuote:
        var path = trimmed[firstQuote + 1 ..< secondQuote]
        path = path.replace("\\\\", "\\").replace("\\\"", "\"")
        current = normPath(path)
      continue
    if sawMarker:
      if current == want:
        result.add line
        result.add "\n"
    else:
      # Без line-markers (нестандартный cc) — безопасный fallback.
      result.add line
      result.add "\n"

proc preprocessRuntime(cache: var BuildCache; cc: CcDriver;
                       compileArgs: seq[string]; sourcePath, content,
                       tempDir: string): string =
  let key = hashText(cache.namespaceHash & "\0" & sourcePath & "\0" & content)
  let path =
    if cache.enabled: cache.root / "pre" / (key & ".i")
    else: tempDir / (key & ".i")
  if cache.enabled and fileExists(path):
    try:
      touchPath(path)
      return readFile(path)
    except IOError, OSError:
      discard
  let tmp = tempDir / (key & ".raw.i")
  let r = runCC(cc.exe, cc.preprocessArgs(compileArgs, tmp, sourcePath))
  if r.code != 0:
    progress.verbose("preprocess failed: " & extractFilename(sourcePath))
    return content
  var body = ""
  try:
    body = extractSourceBody(readFile(tmp), sourcePath)
  except IOError, OSError:
    body = content
  try:
    removeFile(tmp)
  except IOError, OSError:
    discard
  if body.len == 0:
    body = content
  try:
    if cache.enabled:
      createDir(parentDir(path))
      let outTmp = path & ".tmp"
      writeFile(outTmp, body)
      if fileExists(path):
        removeFile(outTmp)
      else:
        moveFile(outTmp, path)
  except IOError, OSError:
    discard
  result = body

proc unitDepsHash(content: string; headers: Table[string, string]): string =
  var deps: seq[string]
  for line in content.splitLines():
    let t = line.strip()
    if t.startsWith("#include \""):
      let a = t.find('"')
      let b = t.find('"', a + 1)
      if a >= 0 and b > a:
        let name = t[a + 1 ..< b]
        if headers.hasKey(name) and name notin deps:
          deps.add name
  deps.sort()
  var acc: string
  for name in deps:
    acc.add name
    acc.add "\0"
    acc.add headers[name]
    acc.add "\0"
  result = hashText(acc)

proc compileUnit(cache: var BuildCache; cc: CcDriver; compileArgs: seq[string];
                 sourcePath, unitName, content, depsHash,
                 tempDir: string): string =
  let tag = hashText(unitName)[0 ..< 12]
  let t0 = getMonoTime()
  if cache.enabled:
    let obj = cacheObjectPath(cache, cc.objSuffix, unitName, content, depsHash)
    var hit = false
    if fileExists(obj):
      try:
        hit = getFileSize(obj) > 0
      except IOError, OSError:
        hit = false
    if hit:
      inc cache.hits
      journalEvent(%*{"event": "unit", "name": unitName, "cache": "hit",
                      "ms": int((getMonoTime() - t0).inMilliseconds)})
      progress.verbose("cache hit: " & extractFilename(sourcePath))
      return obj
    createDir(parentDir(obj))
    let tmpObj = tempDir / (tag & ".tmp" & cc.objSuffix)
    let cargs = cc.objectArgs(compileArgs, sourcePath, tmpObj)
    progress.verbose("команда cc: " & cc.exe & " " & cargs.join(" "))
    let r = runCC(cc.exe, cargs)
    if r.code != 0:
      let shown = if r.output.len > 4000: r.output[0 ..< 4000] else: r.output
      fail("E-CC-FAILED", sourcePath, 0, 0,
           "cc завершился с кодом " & $r.code & " при компиляции " &
           extractFilename(sourcePath), shown)
    if fileExists(obj):
      removeFile(tmpObj)
    else:
      try:
        moveFile(tmpObj, obj)
      except IOError, OSError:
        if fileExists(tmpObj):
          removeFile(tmpObj)
        if not fileExists(obj):
          fail("E-CC-FAILED", sourcePath, 0, 0,
               "не удалось записать объект в кэш: " & obj)
    inc cache.misses
    journalEvent(%*{"event": "unit", "name": unitName, "cache": "miss",
                    "ms": int((getMonoTime() - t0).inMilliseconds)})
    progress.verbose("compile: " & extractFilename(sourcePath))
    result = obj
  else:
    let obj = tempDir / (tag & cc.objSuffix)
    let r = runCC(cc.exe, cc.objectArgs(compileArgs, sourcePath, obj))
    if r.code != 0:
      let shown = if r.output.len > 4000: r.output[0 ..< 4000] else: r.output
      fail("E-CC-FAILED", sourcePath, 0, 0,
           "cc завершился с кодом " & $r.code & " при компиляции " &
           extractFilename(sourcePath), shown)
    inc cache.misses
    journalEvent(%*{"event": "unit", "name": unitName, "cache": "miss",
                    "ms": int((getMonoTime() - t0).inMilliseconds)})
    progress.verbose("compile: " & extractFilename(sourcePath))
    result = obj

proc generatedHash(files: seq[GeneratedFile]): string =
  var acc: string
  for f in files:
    acc.add f.name
    acc.add "\0"
    acc.add f.content
    acc.add "\0"
  result = hashText(acc)

proc writeGenerated(dir: string; files: seq[GeneratedFile]) =
  createDir(dir)
  for f in files:
    writeFile(dir / f.name, f.content)

proc cvnIdentifiers(text: string): seq[string] =
  var seen = initHashSet[string]()
  var i = 0
  while i + 3 < text.len:
    if text[i] == 'c' and text[i + 1] == 'v' and text[i + 2] == 'n' and
       text[i + 3] == '_':
      let start = i
      i += 4
      while i < text.len and (text[i].isAlphaNumeric or text[i] == '_'):
        inc i
      let ident = text[start ..< i]
      if ident notin seen:
        seen.incl ident
        result.add ident
    else:
      inc i
  result.sort()

proc providesSymbolIn(src, sym: string): bool =
  var start = 0
  while true:
    let pos = src.find(sym, start)
    if pos < 0:
      return false
    start = pos + sym.len
    let before = if pos > 0: src[pos - 1] else: '\0'
    let after = if pos + sym.len < src.len: src[pos + sym.len] else: '\0'
    if (before.isAlphaNumeric or before == '_') or
       (after.isAlphaNumeric or after == '_'):
      continue
    var i = pos + sym.len
    while i < src.len and src[i] in {' ', '\t', '\r', '\n'}:
      inc i
    if i < src.len and src[i] == '(':
      var depth = 0
      while i < src.len:
        if src[i] == '(':
          inc depth
        elif src[i] == ')':
          dec depth
          if depth == 0:
            inc i
            break
        inc i
      while i < src.len and src[i] in {' ', '\t', '\r', '\n'}:
        inc i
      if i < src.len and src[i] == '{':
        var p = pos
        while p > 0 and src[p - 1] != '\n':
          dec p
        let prefix = src[p ..< pos]
        if "static" notin prefix:
          return true
    elif i < src.len and src[i] == '=':
      var p = pos
      while p > 0 and src[p - 1] != '\n':
        dec p
      let prefix = src[p ..< pos]
      if "static" notin prefix and "extern" notin prefix:
        return true

proc undefinedSymbols(output: string): seq[string] =
  var seen = initHashSet[string]()
  for line in output.splitLines():
    for marker in ["undefined reference to ", "undefined symbol: ",
                   "unresolved external symbol "]:
      let pos = line.find(marker)
      if pos < 0:
        continue
      var s = line[pos + marker.len .. ^1].strip()
      s = s.strip(chars = {'\'', '`', '"', ' '})
      var ident = ""
      for c in s:
        if c.isAlphaNumeric or c == '_':
          ident.add c
        else:
          break
      if ident.startsWith("cvn_") and ident notin seen:
        seen.incl ident
        result.add ident
  result.sort()

type
  FrontEnd* = object
    ## Результат стадий компилятора до кодогенерации: общий для build и check.
    opts*: BuildOptions
    prog*: Program
    hirs*: seq[HirProc]
    propSites*: seq[PropSite]

proc collectWarnings*(propSites: seq[PropSite]; opts: BuildOptions;
                      modules: seq[ModuleInfo] = @[]):
    seq[WarningInfo] =
  ## Предупреждения компилятора: W-CATCH-NO-ELSE, W-POOL-DEPRECATED
  ## и (под --lint) W-TRY-*.
  if opts.noWarnings:
    return @[]
  for m in modules:
    if m.poolName.len > 0:
      let sz = if m.poolSize > 0: m.poolSize else: 1
      result.add WarningInfo(
        code: "W-POOL-DEPRECATED",
        file: m.file, line: m.poolLine, col: 1,
        endLine: m.poolLine, endCol: 1,
        msg: "прагма {.pool.} устарела: используйте let " & m.poolName & " = domain N",
        hint: "замена для {.pool: \"" & m.poolName & "\", poolsize: " & $sz &
              ".}: let " & m.poolName & " = domain " & $sz & "; прагмы будут удалены в мажорной версии")
  for site in propSites:
    case site.kind
    of pkCatchNoElse:
      result.add WarningInfo(
        code: "W-CATCH-NO-ELSE", file: site.file, line: site.line,
        col: site.col, endLine: (if site.endLine > 0: site.endLine else: site.line), endCol: (if site.endCol > 0: site.endCol else: site.col),
        msg: "catch без else: непокрытые коды уйдут вызывающему",
        hint: "добавьте `else => propagate` или обработайте все коды явно")
    of pkAutoTry:
      discard
    of pkTryRedundant:
      if opts.lint:
        result.add WarningInfo(
          code: "W-TRY-REDUNDANT", file: site.file, line: site.line,
          col: site.col, endLine: (if site.endLine > 0: site.endLine else: site.line), endCol: (if site.endCol > 0: site.endCol else: site.col),
          msg: "лишний try: внутри {.propagate.} ошибка разворачивается сама",
          hint: "уберите try: внутри {.propagate.} ошибка разворачивается сама, включая await")
    of pkTryNested:
      if opts.lint:
        result.add WarningInfo(
          code: "W-TRY-NESTED", file: site.file, line: site.line,
          col: site.col, endLine: (if site.endLine > 0: site.endLine else: site.line), endCol: (if site.endCol > 0: site.endCol else: site.col),
          msg: "лишний try внутри try:-региона: ошибка разворачивается сама",
          hint: "уберите try: внутри try:-региона ошибка разворачивается сама, включая await")
    of pkTrySequence:
      if opts.lint:
        result.add WarningInfo(
          code: "W-TRY-SEQUENCE", file: site.file, line: site.line,
          col: site.col, endLine: (if site.endLine > 0: site.endLine else: site.line), endCol: (if site.endCol > 0: site.endCol else: site.col),
          msg: "последовательные try: сгруппируйте в try:-регион, уберите try внутри",
          hint: "оберните последовательность в try:-регион и уберите try внутри: try:\n  <операции без try>")
    of pkTryPropagate:
      if opts.lint:
        result.add WarningInfo(
          code: "W-TRY-PROPAGATE", file: site.file, line: site.line,
          col: site.col, endLine: (if site.endLine > 0: site.endLine else: site.line), endCol: (if site.endCol > 0: site.endCol else: site.col),
          msg: "нет обработки ошибок: вместо try пометьте процедуру {.propagate.}",
          hint: "добавьте {.propagate.} к proc и уберите try/try: — ошибки идут вызывающему")

proc emitPropReport*(opts: BuildOptions; propSites: seq[PropSite]) =
  ## Отчёт --report-propagate: только неявные точки выхода ошибки.
  var implicitSites: seq[PropSite]
  for site in propSites:
    if site.kind in {pkAutoTry, pkCatchNoElse}:
      implicitSites.add site
  if opts.reportPropagate == rpJson:
    stdout.writeLine renderPropReportJson(implicitSites)
  elif opts.reportPropagate == rpText and implicitSites.len > 0:
    stdout.writeLine renderPropReport(implicitSites)

proc emitWarningsText*(warnings: seq[WarningInfo]) =
  for w in warnings:
    stderr.writeLine renderWarning(w)

proc warningsJson*(warnings: seq[WarningInfo]): seq[string] =
  for w in warnings:
    result.add warningJson(w)

proc multiErrorKinds(): set[CollectKind] =
  ## Переключатели коллектора мультиошибок фазы 2 (CVN_MULTI_ERROR): пусто или
  ## не задано — все виды (args, catch, errcode); "0"/"off"/"false" — выключить;
  ## список через запятую — только перечисленные виды.
  let v = getEnv("CVN_MULTI_ERROR").strip().toLowerAscii()
  if v.len == 0:
    return {ckArgType, ckCatch, ckErrCode}
  if v in ["0", "off", "false"]:
    return {}
  for part in v.split(','):
    case part.strip()
    of "args", "arg", "argtype", "типы": result.incl ckArgType
    of "catch", "ветки": result.incl ckCatch
    of "errcode", "err", "codes", "коды": result.incl ckErrCode
    else: discard
  if result.len == 0:
    result = {ckArgType, ckCatch, ckErrCode}

proc runFrontEnd*(opts0: BuildOptions; collectErrors = false): FrontEnd =
  ## Стадии до кодогенерации: модули -> sema -> HIR -> эффекты -> изоляция ->
  ## пулы -> prune -> сайты пропагации. C-компилятор и кэш не трогаются.
  ## collectErrors (только автономная проверка cvn check) включает коллектор
  ## мультиошибок фазы 2 в sema (виды — см. multiErrorKinds / CVN_MULTI_ERROR).
  var opts = opts0
  progress.stage("импорт модулей")
  let mods = loadProgram(opts.entry, opts)
  progress.stageDone("модулей: " & $mods.len)
  for m in mods:
    progress.verbose("модуль: " & (if m.path.len > 0: m.path else: "<entry>") &
                     " (" & m.file & ")")

  # Модель потоков: режим программы задаёт входной модуль (его явная прагма;
  # без неё — fiber). Модуль без {.threads.} — общий и совместим с любым
  # режимом, а явно объявленный режим обязан совпадать с режимом программы.
  var programThreads = tmFiber
  if mods.len > 0:
    var entry: ModuleInfo = nil
    for m in mods:
      if m.isEntry:
        entry = m
    if entry != nil and entry.threadsExplicit:
      programThreads = entry.threads

    # Нереализованные режимы отклоняем до конфликтов: tasks/off должны давать
    # собственный код ошибки, а не «конфликт режимов».
    for m in mods:
      if m.threadsExplicit and not threadsImplemented(m.threads):
        fail("E-THREADS-UNSUPPORTED", m.file, m.threadsLine, 0,
             "режим потоков '" & threadsModeName(m.threads) &
               "' ещё не реализован",
             "сейчас поддержаны fiber и threads")

    for m in mods:
      if not m.threadsExplicit:
        continue
      if m.threads != programThreads:
        fail("E-THREADS-CONFLICT", m.file, m.threadsLine, 0,
             "модуль '" & m.path & "' объявляет режим '" &
               threadsModeName(m.threads) & "', а режим программы — '" &
               threadsModeName(programThreads) & "'",
             "режим задаёт входной модуль; модули без {.threads.} считаются " &
               "общими, а fiber-модули (core/fiber/net, core/fiber/asyncfile, " &
               "…) помечены {.threads: fiber.} явно")

    # Отдельного списка fiber-модулей нет: core/fiber/concurrency,
    # core/fiber/sync, core/fiber/net, core/fiber/http, core/fiber/router,
    # core/fiber/signals, core/fiber/tls и core/fiber/asyncfile несут
    # {.threads: fiber.} в самих модулях, поэтому их импорт из threads-программы
    # отклоняет общий цикл выше.
  opts.threads = programThreads
  if opts.gui and effectiveTargetOs(opts) != "windows":
    progress.info("--gui: GUI-подсистема поддерживается только на Windows; " &
                  "флаг игнорируется")
  if opts.lib and programThreads != tmThreads:
    # Библиотека не запускает исполнитель: cvn_exec_run вызывает только
    # сгенерированный main, которого в библиотеке нет.
    fail("E-LIB-THREADS", opts.entry, 0, 0,
         "библиотека без исполнителя собирается только в режиме threads",
         "добавьте {.threads: threads.} во входной модуль: планировщику в " &
           "библиотеке неоткуда взять cvn_exec_run")
  if programThreads == tmThreads and
      (opts.fiberWorkers > 0 or opts.fiberLoopWorkers > 0 or opts.stackKb > 0):
    progress.info("в режиме threads --fiber-workers/--fiber-loop-workers/--stack-size не используются")
  if opts.workersAlias:
    progress.verbose("флаг --workers устарел, используйте --fiber-workers")
  progress.verbose("модель потоков: " & threadsModeName(programThreads) &
                   ", fiber workers: " &
                   (if programThreads == tmThreads: "n/a"
                    elif opts.fiberWorkers > 0: $opts.fiberWorkers
                    else: "auto"))

  if opts.dumpAst:
    for m in mods:
      echo "=== ", m.path, " (", m.file, ") ==="
      echo dumpAst(m.ast)

  progress.stage("семантический анализ")
  var prog: Program
  try:
    let kinds = if collectErrors: multiErrorKinds() else: {}
    prog = analyzeInto(mods, opts, prog, collectErrors, kinds)
  except CvnError as e:
    # Мультиошибки фазы 1: sema останавливается на первой ошибке, но печатает
    # её вместе с накопленными предупреждениями (propSites уже собранных тел).
    if e.warnings.len == 0 and prog != nil:
      e.warnings = collectWarnings(prog.propSites, opts, prog.modules)
    raise
  progress.stageDone("процедур: " & $prog.procs.len & ", типов: " &
                     $prog.objectTypes.len)
  progress.verbose("символов: " & $prog.syms.len)
  if opts.lib:
    let exports = libRootIds(prog)
    if exports.len == 0:
      fail("E-LIB-NO-EXPORTS", opts.entry, 0, 0,
           "библиотеке нечего экспортировать: во входном модуле нет " &
             "экспортируемых процедур",
           "пометьте `*` процедуры или добавьте export; они станут точками " &
             "входа ABI")
    progress.verbose("экспортов библиотеки: " & $exports.len)

  progress.stage("понижение в HIR")
  let allHirs = lowerProgram(prog)
  let effects = analyzeEffects(prog, allHirs)
  prog.lockfree = effects.lockfree
  prog.pureProcs = effects.pure
  prog.effectReason = effects.reason
  verifyPure(prog, allHirs, effects)
  progress.verbose("lock-free продедур: " & $effects.lockfree.len &
                   ", проверяемо чистых: " & $effects.pure.len &
                   ", безопасных тел: " & $effects.bodySafe.len)
  # Изоляция аргументов решает, какие spawn-сайты идут в параллельную линию.
  let isolation = analyzeIsolation(prog, allHirs, effects.bodySafe, effects.bodyReason)
  prog.parallelSites = isolation.parallelSites
  verifyParallelIntent(prog, isolation, effects.bodyReason)
  progress.verbose("параллельных spawn-сайтов: " &
                   $isolation.parallelSites.len & " из " &
                   $isolation.sites.len)
  if opts.dumpIsolation:
    echo dumpIsolation(prog, isolation)
  # Домены-пулы (этап 7): маршрутизация spawn по пулам и правила пересечения.
  # Разбор идёт после изоляции: кросс-пуловые правила используют её вердикты
  # (буферные аргументы, окно сайта, пересечение регионов).
  let poolInfo = analyzePools(prog, allHirs, isolation)
  if poolInfo.decls.len > 1:
    progress.verbose("пулов: " & $poolInfo.decls.len & ", кросс-пуловых сайтов: " &
                     $poolInfo.crossCount)
    if poolInfo.warnCount > 0:
      progress.verbose("передач буферов между доменами с непроверяемым " &
                       "провенансом: " & $poolInfo.warnCount &
                       " (владение — по контракту, см. docs/LANGUAGE.md §9.1)")
  if opts.dumpPools:
    echo dumpPools(prog, poolInfo)
  let hirs = pruneProgram(prog, allHirs)
  if programThreads == tmThreads:
    # Асинхронный файл паркует фиберу: в threads он недоступен. Проверка идёт по
    # достижимым вызовам после prune, чтобы импорт core/file ради sync-I/O
    # оставался разрешён. Сам fiber-модуль core/fiber/asyncfile уже закрыт для
    # threads на уровне режимов; эта проверка — защита от прямого
    # cvn_file_open_async.
    for hp in hirs:
      for ins in hp.instrs:
        if ins.op in {hiCall, hiFuncRef} and ins.symId >= 0 and
           prog.syms[ins.symId].cname == "cvn_file_open_async":
          fail("E-THREADS-CONFLICT", opts.entry, 0, 0,
               "threads-программа использует асинхронный файл " &
                 "(openFileAsync / cvn_file_open_async)",
               "асинхронный файл паркует фиберу; в threads используйте " &
                 "синхронные openFile/readIntoFile")

  # Неявные точки выхода ошибки (Н8): отчёт/строгий режим и предупреждение.
  # Только достижимые процедуры — мёртвый код не должен шуметь.
  var propSites: seq[PropSite]
  block:
    let reachable = toHashSet(hirs.mapIt(it.symId))
    for site in prog.propSites:
      if site.procSymId in reachable:
        propSites.add site
  var implicitSites: seq[PropSite]
  for site in propSites:
    if site.kind in {pkAutoTry, pkCatchNoElse}:
      implicitSites.add site
  if opts.strictPropagate and implicitSites.len > 0:
    var hint = "сайты:"
    for i, site in implicitSites:
      if i >= 20:
        hint.add "\n  … и ещё " & $(implicitSites.len - 20)
        break
      hint.add "\n  " & site.file & ":" & $site.line & ":" & $site.col &
               " — " & (if site.kind == pkAutoTry: "auto-try"
                        else: "catch without else")
    fail("E-PROPAGATE-IMPLICIT", implicitSites[0].file, implicitSites[0].line,
         implicitSites[0].col,
         "неявный выход ошибки: " & $implicitSites.len & " сайт(ов)", hint)

  var instrCount = 0
  for hp in hirs:
    instrCount += hp.instrs.len
  progress.stageDone("процедур: " & $hirs.len & " из " & $allHirs.len &
                     ", инструкций: " & $instrCount)
  if opts.dumpHir:
    for hp in hirs:
      echo dumpHir(hp)

  result = FrontEnd(opts: opts, prog: prog, hirs: hirs, propSites: propSites)

proc checkMain*(opts0: BuildOptions): int =
  ## `cvn check`: стадии до кодогенерации без C-компилятора и линковки.
  progress.header("проверка " & opts0.entry)
  progress.verbose("entry: " & absolutePath(opts0.entry))
  progress.verbose("профиль: " & opts0.profile)
  progress.verbose("search paths: " & opts0.searchPaths.join(";"))
  let fe = runFrontEnd(opts0, true)
  emitPropReport(fe.opts, fe.propSites)
  let warnings = collectWarnings(fe.propSites, fe.opts, fe.prog.modules)
  if fe.opts.diagnosticsJson:
    stdout.writeLine diagDocJson(@[], warningsJson(warnings))
  else:
    emitWarningsText(warnings)
  progress.success("проверка пройдена")
  result = 0

proc build*(opts0: BuildOptions): string =
  var opts = opts0
  if opts.release and opts.leakCheck == lcFail:
    fail("E-CLI", opts.entry, 0, 0,
         "--leak-check=fail доступен только в debug-сборке",
         "уберите --release или выберите --leak-check=report")
  if opts.gui and opts.lib:
    fail("E-CLI", opts.entry, 0, 0,
         "--gui несовместим с --lib",
         "GUI-подсистема задаётся для исполняемого файла, а не для .dll/.so")
  var cc: CcDriver
  if opts.backend == bkC:
    cc = resolveCc(opts.cc)
    progress.verbose("cc: " & cc.name & " (" & cc.exe & ")")
  progress.header("сборка " & opts.entry)
  progress.verbose("entry: " & absolutePath(opts.entry))
  progress.verbose("профиль: " & opts.profile & ", бэкенд: C11")
  progress.verbose("режим: " & (if opts.release: "release" else: "debug"))
  progress.verbose("проверка утечек: " & leakCheckName(opts.leakCheck))
  progress.verbose("runtime path: " & absolutePath(opts.runtimePath))
  progress.verbose("search paths: " & opts.searchPaths.join(";"))
  block:
    let envDir = getEnv("CVN_REPORT_DIR")
    let jDir = if envDir.len > 0: envDir else: "build"
    journalOpen(jDir)
    journalEvent(%*{"event": "build", "entry": opts.entry,
                    "out": opts.outFile,
                    "backend": (if opts.backend == bkNative: "native" else: "c"),
                    "release": opts.release, "lib": opts.lib})
  if opts.libraries.len > 0:
    var libs: seq[string]
    for lib in opts.libraries:
      libs.add lib.name & "=" & lib.root
    progress.verbose("библиотеки: " & libs.join("; "))

  let fe = runFrontEnd(opts)
  opts = fe.opts
  let prog = fe.prog
  let hirs = fe.hirs
  let propSites = fe.propSites

  # core/fiber/tls требует mbedtls: находим библиотеку и подмешиваем флаги до
  # открытия кэша, чтобы ключ объектов учитывал include-путь.
  if prog.modules.anyIt(it.path == "core/fiber/tls"):
    if cc.dialect == cdMsvc:
      fail("E-CC-UNSUPPORTED", opts.entry, 0, 0,
           "TLS под MSVC не поддерживается",
           "соберите с --cc=gcc или --cc=clang")
    if "mbedtls" notin opts.cflags and "mbedtls" notin opts.ldflags:
      let dir = resolveMbedtlsDir()
      if dir.len == 0:
        fail("E-CLI", opts.entry, 0, 0,
             "для core/fiber/tls не найден mbedtls (нужен 3.x)",
             "установите mbedtls или укажите CVN_MBEDTLS_DIR / " &
               "--cflags=... --ldflags=...")
      let mf = mbedtlsFlags(dir)
      opts.cflags = (opts.cflags & " " & mf.cflags).strip()
      opts.ldflags = (opts.ldflags & " " & mf.ldflags).strip()
      progress.verbose("mbedtls: " & dir)

  emitPropReport(opts, propSites)
  let warnings = collectWarnings(propSites, opts, prog.modules)
  if not opts.diagnosticsJson:
    emitWarningsText(warnings)
  progress.stage(if opts.backend == bkNative: "генерация native" else: "генерация C")
  let artifact = emitFor(opts.backend, prog, hirs)
  let generated = artifact.files
  var csize = 0
  for f in generated:
    csize += f.content.len
  progress.stageDone("файлов: " & $generated.len & ", C: " &
                     formatFloat(float(csize) / 1024.0, ffDecimal, 1) &
                     " КиБ")

  let runtimeDir = absolutePath(opts.runtimePath)
  if not fileExists(runtimeDir / "cvnrt.h"):
    fail("E-IO", opts.entry, 0, 0,
         "рантайм не найден: " & runtimeDir,
         "укажите --runtime-path=<dir>")

  if opts.backend == bkNative:
    # Нативный путь: эмиттер уже отдал COFF-объект; C-компилятор в сборке
    # программы не участвует. Линкует свой линкер или ld по профилю пачки.
    var outPath = opts.outFile
    if outPath.len == 0:
      var stem = extractFilename(opts.entry)
      if stem.toLowerAscii.endsWith(".conv"):
        stem.setLen(stem.len - 5)
      outPath = "build" / (stem & exeSuffix)
    let outAbs = absolutePath(outPath)
    let outDir = parentDir(outAbs)
    if outDir.len > 0 and not dirExists(outDir):
      createDir(outDir)
    let tmp = createBuildTempDir("cvn-native-")
    try:
      writeGenerated(tmp, generated)
      if opts.linker == lkBuiltin:
        progress.stage("линковка builtin")
        try:
          discard linkBuiltin(opts, tmp / generated[0].name, outAbs, runtimeDir)
        except LinkBuildError as e:
          fail(e.code, opts.entry, 0, 0, e.msg, e.hint)
        progress.stageDone("builtin: " & outAbs)
      else:
        progress.stage("линковка ld")
        discard linkNative(opts, tmp / generated[0].name, outAbs, runtimeDir)
        progress.stageDone("ld: " & outAbs)
    finally:
      if opts.keepTemp:
        progress.info("временный каталог сохранён: " & tmp)
      else:
        removeDir(tmp)
    if opts.diagnosticsJson:
      stdout.writeLine diagDocJson(@[], warningsJson(warnings))
    progress.success("готово: " & outPath)
    journalEvent(%*{"event": "done", "status": "ok", "out": outPath,
                    "backend": "native"})
    journalClose()
    return outPath

  var cache = openCache(opts, cc.exe, cc.version, runtimeDir)

  progress.stage("подготовка")
  let tmp = createBuildTempDir("cvn-")
  try:
    let buildHash = generatedHash(generated)
    let genDir =
      if cache.enabled: cache.root / "src" / buildHash
      else: tmp / "generated"
    writeGenerated(genDir, generated)
    if cache.enabled:
      touchPath(genDir / ".last-used")

    if opts.emitCDir.len > 0:
      let emitDir = absolutePath(opts.emitCDir)
      writeGenerated(emitDir, generated)
      progress.verbose("emit-c: " & emitDir)
    if opts.emitCSingle.len > 0:
      let single = absolutePath(opts.emitCSingle)
      createDir(parentDir(single))
      writeFile(single, emitSingle(generated))
      progress.verbose("emit-c-single: " & single)

    var outPath = opts.outFile
    if outPath.len == 0:
      # Без -o результат уходит в build/ рядом с текущим каталогом, а не в
      # корень проекта: примеры и разовые сборки не мусорят дерево исходников.
      var stem = extractFilename(opts.entry)
      if stem.toLowerAscii.endsWith(".conv"):
        stem.setLen(stem.len - 5)
      outPath = "build" / (stem & (if opts.lib: libSuffix else: exeSuffix))
    let outAbs = absolutePath(outPath)
    let outDir = parentDir(outAbs)
    if outDir.len > 0 and not dirExists(outDir):
      createDir(outDir)

    # cvn.map.json (cvn-map-1): в CVN_REPORT_DIR, иначе рядом с результатом
    # сборки (по умолчанию build/ — туда же, куда по умолчанию идёт бинарник).
    if artifact.mapJson.len > 0:
      let envDir = getEnv("CVN_REPORT_DIR")
      var mapDir =
        if envDir.len > 0: envDir
        elif outDir.len > 0: outDir
        else: "build"
      var mapWritten = false
      try:
        if not dirExists(mapDir):
          createDir(mapDir)
        writeFile(mapDir / "cvn.map.json", artifact.mapJson)
        mapWritten = true
      except IOError, OSError:
        discard
      if not mapWritten and envDir.len > 0:
        # CVN_REPORT_DIR недоступен — карта не должна валить сборку:
        # пробуем положить её рядом с результатом.
        mapDir = if outDir.len > 0: outDir else: "build"
        try:
          if not dirExists(mapDir):
            createDir(mapDir)
          writeFile(mapDir / "cvn.map.json", artifact.mapJson)
          mapWritten = true
        except IOError, OSError:
          discard
      if mapWritten:
        progress.verbose("карта исходников: " & (mapDir / "cvn.map.json"))

    var headers = initTable[string, string]()
    for f in generated:
      if f.name.endsWith(".h"):
        headers[f.name] = f.content

    var runtimeSources = toSeq(walkFiles(runtimeDir / "*.c"))
    runtimeSources.sort()
    let runtimeHeaders = runtimeHeadersHash(runtimeDir)
    progress.stageDone("сгенерировано: " & $generated.len &
                       ", runtime-файлов: " & $runtimeSources.len,
                       @["временный каталог: " & tmp,
                         "результат: " & outAbs])

    progress.stage("компиляция C")
    let cargs = cc.compileArgs(opts, runtimeDir, genDir)
    var objects: seq[string]
    for f in generated:
      if f.name.endsWith(".c"):
        let src = genDir / f.name
        objects.add compileUnit(cache, cc, cargs, src, f.name, f.content,
                                unitDepsHash(f.content, headers), tmp)

    # --extra-c: C-файлы пользователя (мост ABI/экспорт) компилируются тем же
    # тулчейном и флагами, что и generated-единицы, и участвуют в линковке.
    var extraSources: seq[(string, string)] # (абсолютный путь, содержимое)
    for p in opts.extraCs:
      let abs = absolutePath(p)
      if not fileExists(abs):
        fail("E-CLI", opts.entry, 0, 0,
             "не найден --extra-c файл: " & p,
             "путь задаётся относительно текущего каталога")
      extraSources.add (abs, readFile(abs))
    for es in extraSources:
      let unitName = "extra_" & hashText(es[0])[0 ..< 12] & "_" &
                     extractFilename(es[0])
      objects.add compileUnit(cache, cc, cargs, es[0], unitName, es[1],
                              unitDepsHash(es[1], headers) & "\0" &
                                runtimeHeaders, tmp)

    var selected = initHashSet[string]()
    var needed = initHashSet[string]()
    var runtimeText = initTable[string, string]()
    for f in runtimeSources:
      let raw = readFile(f)
      runtimeText[f] = preprocessRuntime(cache, cc, cargs, f, raw, tmp)
    for f in generated:
      for s in cvnIdentifiers(f.content):
        needed.incl s
    for es in extraSources:
      for s in cvnIdentifiers(es[1]):
        needed.incl s
    var changed = true
    while changed:
      changed = false
      for f in runtimeSources:
        if f in selected:
          continue
        let content = runtimeText[f]
        var hit = false
        for s in needed:
          if providesSymbolIn(content, s):
            hit = true
            break
        if hit:
          selected.incl f
          changed = true
          for s in cvnIdentifiers(content):
            needed.incl s

    var runtimeObjects: seq[string]
    for f in runtimeSources:
      if f in selected:
        let src = absolutePath(f)
        let obj = compileUnit(cache, cc, cargs, src,
                              "runtime_" & extractFilename(f),
                              readFile(src), runtimeHeaders, tmp)
        runtimeObjects.add obj
        progress.verbose("runtime: " & extractFilename(f))

    var linkOutput = ""
    var linked = false
    var linkLibs: seq[string]
    for m in prog.modules:
      for lib in m.links:
        if lib.len > 0:
          linkLibs.add lib
    let maxAttempts = runtimeSources.len + 2
    for attempt in 0 ..< maxAttempts:
      let allObjects = objects & runtimeObjects
      let largs = cc.linkArgs(opts, outAbs, allObjects, linkLibs)
      progress.verbose("команда cc: " & cc.exe & " " & largs.join(" "))
      let r = runCC(cc.exe, largs)
      if r.code == 0:
        linked = true
        break
      linkOutput = r.output
      let undef = undefinedSymbols(r.output)
      var added = false
      for sym in undef:
        for f in runtimeSources:
          if f notin selected and providesSymbolIn(runtimeText[f], sym):
            selected.incl f
            let src = absolutePath(f)
            let obj = compileUnit(cache, cc, cargs, src,
                                  "runtime_" & extractFilename(f),
                                  readFile(src), runtimeHeaders, tmp)
            runtimeObjects.add obj
            progress.verbose("runtime: +" & extractFilename(f) &
                             " (для " & sym & ")")
            added = true
      if not added:
        break
    if not linked:
      let shown = if linkOutput.len > 4000: linkOutput[0 ..< 4000]
                  else: linkOutput
      fail("E-CC-FAILED", opts.entry, 0, 0,
           "cc завершился с кодом линковки", shown)

    progress.stageDone(cc.exe & ", объектов: " & $(objects.len + runtimeObjects.len) &
                       ", кэш: " & $cache.hits & " hit / " &
                       $cache.misses & " miss")
    if cache.enabled and
       (opts.cacheMaxAgeDays > 0 or opts.cacheMaxSizeMb > 0):
      try:
        discard pruneCache(cache.root, opts.cacheMaxAgeDays,
                           opts.cacheMaxSizeMb)
      except CatchableError as e:
        progress.verbose("cache prune: " & e.msg)
    if opts.diagnosticsJson:
      stdout.writeLine diagDocJson(@[], warningsJson(warnings))
    progress.success("готово: " & outPath)
    journalEvent(%*{"event": "done", "status": "ok", "out": outPath,
                    "backend": "c", "cacheHits": cache.hits,
                    "cacheMisses": cache.misses})
    journalClose()
    result = outPath
  finally:
    closeCache(cache)
    if opts.keepTemp:
      progress.info("временный каталог сохранён: " & tmp)
    else:
      removeDir(tmp)

proc runMain*(opts: BuildOptions; progArgs: seq[string]): int =
  let exe = build(opts)
  var runExe = absolutePath(exe)
  if not fileExists(runExe) and fileExists(runExe & exeSuffix):
    runExe.add exeSuffix
  progress.info("запуск: " & runExe)
  let p = startProcess(runExe, args = progArgs,
                       options = {poParentStreams, poUsePath})
  result = p.waitForExit()
  p.close()
  progress.verbose("код возврата: " & $result)

