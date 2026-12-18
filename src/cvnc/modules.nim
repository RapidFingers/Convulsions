## Загрузка модулей: поиск, парсинг, порядок зависимостей, циклы.

import std/[os, strutils, tables]
import diag, ast, parser, lexer, symbols, options, cond, threads

type
  Loader = object
    opts: BuildOptions
    defines: seq[string]
    cache: Table[string, ModuleInfo]   # абсолютный путь -> модуль
    state: Table[string, int]          # 1 = в процессе, 2 = готов
    byName: Table[string, string]      # каноническое имя -> абсолютный путь
    order: seq[ModuleInfo]

  ResolvedModule = object
    file: string
    canonical: string

proc moduleRelPath(name: string): string =
  name.replace("/", $DirSep) & ".conv"

proc slashPath(s: string): string =
  s.replace('\\', '/')

proc fileUnder(root, file: string): bool =
  ## relativePath принимает (path, base): проверяем, что file лежит под root.
  let rel = relativePath(absolutePath(file), absolutePath(root))
  rel.len > 0 and not rel.startsWith("..") and not isAbsolute(rel)

proc relStem(root, file: string): string =
  let rel = relativePath(absolutePath(file), absolutePath(root))
  slashPath(rel.changeFileExt(""))

proc owningLibrary(opts: BuildOptions; file: string): int =
  ## Индекс библиотеки, в каталоге которой лежит file (самый длинный корень).
  var best = -1
  var bestLen = -1
  for i, lib in opts.libraries:
    if fileUnder(lib.root, file) and lib.root.len > bestLen:
      best = i
      bestLen = lib.root.len
  best

proc joinCanonical(prefix, rest: string): string =
  let r = slashPath(rest).strip(chars = {'/'})
  if r.len == 0:
    prefix
  else:
    prefix & "/" & r

proc canonicalForFile(opts: BuildOptions; file, requested, fromName: string): string =
  ## Каноническое имя модуля вычисляется по физическому положению файла:
  ## это исключает «два имени одного модуля» и коллизии C-имён.
  let li = owningLibrary(opts, file)
  if li >= 0:
    let lib = opts.libraries[li]
    let stem = relStem(lib.root, file)
    if stem == lib.name or (stem == "init" and requested == lib.name):
      return lib.name
    return lib.name & "/" & stem
  for root in opts.searchPaths:
    if fileUnder(root, file):
      return relStem(root, file)
  let dir = parentDir(fromName)
  if dir.len > 0:
    return joinCanonical(slashPath(dir), requested)
  requested

proc resolveModule(opts: BuildOptions; name, fromFile, fromName: string):
    ResolvedModule =
  ## 1) именованная библиотека; 2) относительный модуль внутри библиотеки;
  ## 3) --path; 4) модуль рядом с исходником (legacy).
  let rel = moduleRelPath(name)
  let slash = name.find('/')
  let first = if slash >= 0: name[0 ..< slash] else: name
  let rest = if slash >= 0: name[slash + 1 .. ^1] else: ""

  for lib in opts.libraries:
    if lib.name != first:
      continue
    var cands: seq[string]
    if rest.len == 0:
      cands = @[lib.root / (lib.name & ".conv"), lib.root / "init.conv"]
    else:
      cands = @[lib.root / moduleRelPath(rest)]
    for cand in cands:
      if fileExists(cand):
        let abs = absolutePath(cand)
        return ResolvedModule(file: abs,
                              canonical: canonicalForFile(opts, abs, name, fromName))
    # Имя библиотеки авторитетно: не ищем этот префикс в --path.
    return ResolvedModule()

  let fromLib = if fromFile.len == 0: -1 else: owningLibrary(opts, fromFile)
  if fromLib >= 0 and first != "core":
    # Внутри библиотеки относительный импорт не должен уезжать в чужой корень.
    let near = fromFile.parentDir / rel
    if fileExists(near):
      let abs = absolutePath(near)
      return ResolvedModule(file: abs,
                            canonical: canonicalForFile(opts, abs, name, fromName))

  for root in opts.searchPaths:
    let cand = root / rel
    if fileExists(cand):
      let abs = absolutePath(cand)
      return ResolvedModule(file: abs,
                            canonical: canonicalForFile(opts, abs, name, fromName))

  if fromFile.len > 0:
    let near = fromFile.parentDir / rel
    if fileExists(near):
      let abs = absolutePath(near)
      return ResolvedModule(file: abs,
                            canonical: canonicalForFile(opts, abs, name, fromName))
  ResolvedModule()

proc entryModuleName(entry: string; opts: BuildOptions): string =
  let abs = absolutePath(entry)
  let li = owningLibrary(opts, abs)
  if li >= 0:
    return canonicalForFile(opts, abs, opts.libraries[li].name, "")
  let stem = abs.changeFileExt("")
  let cwd = getCurrentDir()
  if stem.startsWith(cwd):
    result = stem[cwd.len .. ^1].strip(chars = {'/', '\\'})
  else:
    result = extractFilename(stem)
  result = slashPath(result)

proc loadFile(l: var Loader; file, moduleName: string): ModuleInfo =
  if l.state.getOrDefault(file, 0) == 1:
    fail("E-IMPORT-CYCLE", file, 0, 0,
         "циклический импорт: модуль '" & moduleName & "' уже загружается",
         "разорвите цикл через таблицу колбэков или интерфейс")
  if l.byName.hasKey(moduleName) and l.byName[moduleName] != file:
    fail("E-IMPORT-CONFLICT", file, 0, 0,
         "каноническое имя модуля '" & moduleName & "' указывает на два файла",
         "первый: " & l.byName[moduleName] & "\n  второй: " & file)
  if l.state.getOrDefault(file, 0) == 2:
    l.byName[moduleName] = file
    return l.cache[file]

  l.state[file] = 1
  l.byName[moduleName] = file
  var m = ModuleInfo(path: moduleName, file: file, profile: "system",
                     headers: @[], links: @[], exports: initTable[string, Symbol](),
                     importNodes: @[], imported: initTable[string, ModuleInfo](),
                     threads: tmFiber)
  let src = readFile(file)
  let toks = lex(src, file)
  var parseErrs: seq[ref CvnError]
  m.ast = parseModuleCollect(toks, file, parseErrs)
  m.parseErrors = parseErrs
  resolveWhens(m.ast, l.defines, file)

  var sawThreads = false
  var sawPool = false
  var sawPoolSize = false
  for stmt in m.ast.stmts:
    case stmt.kind
    of nkPragma:
      case stmt.pragmaName
      of "profile":
        if stmt.pragmaValue == "user":
          fail("E-PROFILE-CONFLICT", file, stmt.line, stmt.col,
               "профиль user не поддерживается в v0.31 (будет в v0.8)",
               "соберите модуль с {.profile: system.}")
        elif stmt.pragmaValue == "kernel":
          fail("E-PROFILE-CONFLICT", file, stmt.line, stmt.col,
               "профиль kernel переименован в system",
               "замените {.profile: kernel.} на {.profile: system.}")
        elif stmt.pragmaValue != "system":
          fail("E-PROFILE-CONFLICT", file, stmt.line, stmt.col,
               "неизвестный профиль: " & stmt.pragmaValue,
               "допустим только профиль system")
        m.profile = stmt.pragmaValue
      of "header":
        m.headers.add stmt.pragmaValue
      of "link":
        if stmt.pragmaValue notin m.links:
          m.links.add stmt.pragmaValue
      of "autodestroy":
        m.autodestroy = true
      of "threads":
        let idx = parseThreadsMode(stmt.pragmaValue)
        if idx < 0:
          if stmt.pragmaValue == "fiber-sync":
            fail("E-THREADS-MODE", file, stmt.line, stmt.col,
                 "режим fiber-sync переименован в fiber",
                 "замените {.threads: fiber-sync.} на {.threads: fiber.}")
          if stmt.pragmaValue == "raw":
            fail("E-THREADS-MODE", file, stmt.line, stmt.col,
                 "режим raw переименован в threads",
                 "замените {.threads: raw.} на {.threads: threads.}")
          fail("E-THREADS-MODE", file, stmt.line, stmt.col,
               "неизвестный режим потоков: '" & stmt.pragmaValue & "'",
               "допустимы: " & ThreadsModeNames.join(", "))
        elif sawThreads:
          fail("E-DUP-PRAGMA", file, stmt.line, stmt.col,
               "повторная прагма {.threads.} в модуле",
               "объявите режим ровно один раз")
        else:
          m.threads = threadsModeFromIndex(idx)
          m.threadsExplicit = true
          m.threadsLine = stmt.line
          sawThreads = true
      of "pool":
        # {.pool: "db".} на модуле объявляет домен и делает его доменом по
        # умолчанию для тел задач этого модуля (см. src/cvnc/pools.nim).
        if sawPool:
          fail("E-DUP-PRAGMA", file, stmt.line, stmt.col,
               "повторная прагма {.pool.} в модуле",
               "объявите домен ровно один раз")
        let name = poolPragmaValue(stmt.pragmaValue)
        let problem = poolNameProblem(name)
        if problem.len > 0:
          fail("E-POOL", file, stmt.line, stmt.col,
               "некорректное имя пула: " & problem,
               "имя задаётся строкой: {.pool: \"db\".}")
        if name == MainPoolName:
          fail("E-POOL", file, stmt.line, stmt.col,
               "имя пула 'main' зарезервировано",
               "домен main существует всегда; объявите домен с другим именем")
        m.poolName = name
        m.poolLine = stmt.line
        sawPool = true
      of "poolsize":
        if sawPoolSize:
          fail("E-DUP-PRAGMA", file, stmt.line, stmt.col,
               "повторная прагма {.poolsize.} в модуле",
               "размер пула задаётся ровно один раз")
        var n = -1
        try:
          n = parseInt(stmt.pragmaValue.strip())
        except ValueError:
          n = -1
        if n < 1 or n > 63:
          fail("E-POOL", file, stmt.line, stmt.col,
               "размер пула должен быть целым в диапазоне 1..63",
               "например: {.pool: \"db\", poolsize: 2.}")
        m.poolSize = n
        sawPoolSize = true
      else:
        fail("E-PRAGMA-UNSUPPORTED", file, stmt.line, stmt.col,
             "прагма модуля '{" & stmt.pragmaName & ".}' не поддерживается в v0.1",
             "допустимы {.profile.}, {.header.}, {.link.}, {.autodestroy.}, " &
               "{.threads.}, {.pool.}, {.poolsize.}")
    of nkFromImport:
      let resolved = resolveModule(l.opts, stmt.modulePath, file, moduleName)
      if resolved.file.len == 0:
        var where = "пути поиска: " & l.opts.searchPaths.join(", ")
        if l.opts.libraries.len > 0:
          var libs: seq[string]
          for lib in l.opts.libraries:
            libs.add lib.name & "=" & lib.root
          where.add "; библиотеки: " & libs.join(", ")
        fail("E-IMPORT-NOT-FOUND", file, stmt.line, stmt.col,
             "модуль '" & stmt.modulePath & "' не найден", where)
      let child = l.loadFile(resolved.file, resolved.canonical)
      m.imported[stmt.modulePath] = child
      m.imported[child.path] = child
      m.importNodes.add stmt
    else:
      discard

  if sawPoolSize and not sawPool:
    fail("E-POOL", file, 0, 0,
         "прагма {.poolsize.} без {.pool.}: размер пула нечему задавать",
         "объявите домен: {.pool: \"db\", poolsize: 2.}")

  l.state[file] = 2
  l.cache[file] = m
  l.order.add m
  result = m

proc loadProgram*(entry: string; opts: BuildOptions): seq[ModuleInfo] =
  if not fileExists(entry):
    fail("E-IO", entry, 0, 0, "входной файл не найден: " & entry)
  var seenLib = initTable[string, string]()
  for lib in opts.libraries:
    if lib.name.len == 0 or not dirExists(lib.root):
      fail("E-LIBRARY", entry, 0, 0,
           "некорректный корень библиотеки: '" & lib.name & "'=" & lib.root,
           "укажите --library=NAME=DIR с существующим каталогом")
    if seenLib.hasKey(lib.name):
      fail("E-LIBRARY", entry, 0, 0,
           "библиотека '" & lib.name & "' подключена дважды",
           "имена библиотек в одной сборке должны быть уникальны")
    seenLib[lib.name] = lib.root
  var l = Loader(opts: opts, defines: targetDefines(opts),
                 cache: initTable[string, ModuleInfo](),
                 state: initTable[string, int](),
                 byName: initTable[string, string](), order: @[])
  let absEntry = absolutePath(entry)
  let name = entryModuleName(entry, opts)
  let main = l.loadFile(absEntry, name)
  main.isEntry = true
  result = l.order
  # Мультиошибки фазы 1: ошибки разбора верхнего уровня всех загруженных
  # модулей поднимаются одним списком (первая — как обычно).
  var parseErrs: seq[ref CvnError]
  for m in result:
    for e in m.parseErrors:
      parseErrs.add e
  if parseErrs.len > 0:
    raise multiDiag(parseErrs)
