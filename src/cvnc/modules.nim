## Загрузка модулей: поиск, парсинг, порядок зависимостей, циклы.

import std/[os, strutils, tables]
import diag, ast, parser, lexer, symbols, options, cond, threads

type
  Loader = object
    opts: BuildOptions
    defines: seq[string]
    cache: Table[string, ModuleInfo]   # абсолютный путь -> модуль
    state: Table[string, int]          # 1 = в процессе, 2 = готов
    order: seq[ModuleInfo]

proc moduleRelPath(name: string): string =
  name.replace("/", $DirSep) & ".conv"

proc resolveModuleFile(name, fromFile: string;
                       searchPaths: seq[string]): string =
  let rel = moduleRelPath(name)
  for root in searchPaths:
    let cand = root / rel
    if fileExists(cand):
      return absolutePath(cand)
  let near = fromFile.parentDir / rel
  if fileExists(near):
    return absolutePath(near)

proc entryModuleName(entry: string): string =
  let abs = absolutePath(entry)
  let stem = abs.changeFileExt("")
  let cwd = getCurrentDir()
  if stem.startsWith(cwd):
    result = stem[cwd.len .. ^1].strip(chars = {'/', '\\'})
  else:
    result = extractFilename(stem)
  result = result.replace('\\', '/')

proc loadFile(l: var Loader; file, moduleName: string): ModuleInfo =
  if l.state.getOrDefault(file, 0) == 1:
    fail("E-IMPORT-CYCLE", file, 0, 0,
         "циклический импорт: модуль '" & moduleName & "' уже загружается",
         "разорвите цикл через таблицу колбэков или интерфейс")
  if l.state.getOrDefault(file, 0) == 2:
    return l.cache[file]

  l.state[file] = 1
  var m = ModuleInfo(path: moduleName, file: file, profile: "system",
                     headers: @[], links: @[], exports: initTable[string, Symbol](),
                     importNodes: @[], imported: initTable[string, ModuleInfo](),
                     threads: tmFiber)
  let src = readFile(file)
  let toks = lex(src, file)
  m.ast = parseModule(toks, file)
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
               "профиль user не поддерживается в v0.30 (будет в v0.8)",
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
      let childFile = resolveModuleFile(stmt.modulePath, file, l.opts.searchPaths)
      if childFile.len == 0:
        fail("E-IMPORT-NOT-FOUND", file, stmt.line, stmt.col,
             "модуль '" & stmt.modulePath & "' не найден",
             "пути поиска: " & l.opts.searchPaths.join(", "))
      let child = l.loadFile(childFile, stmt.modulePath)
      m.imported[stmt.modulePath] = child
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
  var l = Loader(opts: opts, defines: targetDefines(opts),
                 cache: initTable[string, ModuleInfo](),
                 state: initTable[string, int](), order: @[])
  let absEntry = absolutePath(entry)
  let name = entryModuleName(entry)
  let main = l.loadFile(absEntry, name)
  main.isEntry = true
  result = l.order
