## Диспетчер бэкендов кодогенерации: C и нативный.
##
## Контракт не знает про флаги C и объектные файлы: бэкенд отдаёт Artifact,
## а линковку C по-прежнему делает driver (ей нужны cc, кэш и runCC).
## Нативная линковка — ld по зафиксированному профилю пачки рантайма.

import std/[os, osproc, streams, strutils, json, algorithm, tables, sets, sequtils]
import options, diag, sema, hir, cgen, native, threads, progress, coff

type
  Artifact* = ref object
    ## Результат эмиссии. C-бэкенд кладёт сюда исходники; нативный —
    ## объектный код (имя .obj и двоичное содержимое).
    files*: seq[GeneratedFile]

proc emitC*(prog: Program; hirs: seq[HirProc]): Artifact =
  Artifact(files: emitProgram(prog, hirs))

proc emitNative*(prog: Program; hirs: seq[HirProc]): Artifact =
  ## Нативный кодоген: HIR -> COFF-объект без внешнего компилятора.
  Artifact(files: @[GeneratedFile(name: "cvn_native.obj",
                                  content: emitNativeObject(prog, hirs))])

proc emitFor*(backend: Backend; prog: Program; hirs: seq[HirProc]): Artifact =
  case backend
  of bkC:
    emitC(prog, hirs)
  of bkNative:
    emitNative(prog, hirs)

# --- линковка ld по профилю пачки -----------------------------------------

type
  LinkProfile* = object
    ld*: string
    flags*: seq[string]
    crt*: seq[string]
    crtEnd*: seq[string]
    libDirs*: seq[string]
    libs*: seq[string]

proc batchCandidates(opts: BuildOptions; runtimeDir: string): seq[string] =
  ## Пачка ищется независимо от текущего каталога: рядом с рантаймом,
  ## в дереве репозитория (build/native-rt) и рядом с компилятором.
  let variant = threadsModeName(opts.threads)
  result = @[
    runtimeDir / "native-rt" / variant,
    runtimeDir / ".." / "build" / "native-rt" / variant,
    getAppDir() / ".." / "build" / "native-rt" / variant,
    getAppDir() / "native-rt" / variant,
    getCurrentDir() / "build" / "native-rt" / variant,
    getCurrentDir() / ".." / "build" / "native-rt" / variant
  ]

proc batchDir(opts: BuildOptions; runtimeDir: string): string =
  let fromEnv = getEnv("CVN_NATIVE_RT")
  if fromEnv.len > 0:
    if dirExists(fromEnv):
      return absolutePath(fromEnv)
    return ""
  for cand in batchCandidates(opts, runtimeDir):
    if dirExists(cand):
      return absolutePath(cand)
  ""

proc readProfile(path: string): LinkProfile =
  ## Профиль пачки: плоская схема (ld/flags/crt/libDirs/libs) или профиль
  ## tools/native/link-profile.json, снятый с gcc -###.
  let node = parseJson(readFile(path))
  result.ld = "ld"
  if node.hasKey("ld"):
    if node["ld"].kind == JString:
      if node["ld"].getStr.len > 0:
        result.ld = node["ld"].getStr
    elif node["ld"].kind == JObject and node["ld"].hasKey("path"):
      result.ld = node["ld"]["path"].getStr
  if node.hasKey("flags") and node["flags"].kind == JArray:
    for item in node["flags"]:
      let f = item.getStr
      # "-o" в шаблоне gcc-профиля: выходной файл задаёт драйвер.
      if f != "-o":
        result.flags.add f
  if node.hasKey("crt"):
    if node["crt"].kind == JArray:
      for item in node["crt"]:
        result.crt.add item.getStr
    else:
      for key in ["crt2", "crtbegin"]:
        if node["crt"].hasKey(key):
          result.crt.add node["crt"][key].getStr
      if node["crt"].hasKey("crtend"):
        result.crtEnd.add node["crt"]["crtend"].getStr
  if node.hasKey("crtEnd") and node["crtEnd"].kind == JArray:
    for item in node["crtEnd"]:
      result.crtEnd.add item.getStr
  for key in ["libDirs", "libraryDirs"]:
    if node.hasKey(key) and node[key].kind == JArray:
      for item in node[key]:
        let d = item.getStr
        if d notin result.libDirs:
          result.libDirs.add d
  for key in ["libs", "libraries"]:
    if node.hasKey(key) and node[key].kind == JArray:
      for item in node[key]:
        result.libs.add item.getStr

proc resolvePath(p, base: string): string =
  if p.len == 0: return p
  if fileExists(p) or dirExists(p): return p
  let joined = base / p
  if fileExists(joined) or dirExists(joined): return joined
  p

proc linkNative*(opts: BuildOptions; objPath, outAbs, runtimeDir: string): string =
  ## Линкует нативный объект с предкомпилированной пачкой рантайма.
  ## C-компилятор здесь не участвует: только ld и его профиль.
  let dir = batchDir(opts, runtimeDir)
  if dir.len == 0:
    var tried: seq[string]
    for c in batchCandidates(opts, runtimeDir):
      tried.add absolutePath(c)
    fail("E-NATIVE-BATCH", opts.entry, 0, 0,
         "не найдена предкомпилированная пачка рантайма; искали: " &
           tried.join(", "),
         "соберите её: pwsh tools/native/runtime-batch.ps1 " &
           "или задайте CVN_NATIVE_RT=<каталог варианта>")
  let envProfile = getEnv("CVN_LINK_PROFILE")
  var profilePath = ""
  var tried: seq[string]
  for cand in [envProfile, dir / "link-profile.json",
               "tools" / "native" / "link-profile.json",
               runtimeDir / ".." / "tools" / "native" / "link-profile.json"]:
    if cand.len == 0 or cand in tried:
      continue
    tried.add cand
    if fileExists(cand):
      profilePath = cand
      break
  if profilePath.len == 0:
    fail("E-NATIVE-PROFILE", opts.entry, 0, 0,
         "не найден профиль линковки (искали: " & tried.join(", ") & ")",
         "профиль снимается при сборке пачки (tools/native/runtime-batch.ps1)")
  var profile = readProfile(profilePath)
  let base = parentDir(profilePath)

  var objects: seq[string]
  let manifestPath = dir / "manifest.json"
  if fileExists(manifestPath):
    # Отбор юнитов по манифесту: тянем только те объекты, чьи символы нужны
    # нашей программе и уже выбранным юнитам (транзитивное замыкание).
    let manifest = parseJson(readFile(manifestPath))
    var symMap = initTable[string, string]()
    if manifest.hasKey("symbols") and manifest["symbols"].kind == JObject:
      for name, info in manifest["symbols"]:
        if info.kind == JObject and info.hasKey("object"):
          symMap[name] = info["object"].getStr
    var selected = initHashSet[string]()
    var queue = undefinedSymbols(objPath)
    var guard = 0
    while queue.len > 0 and guard < 200000:
      inc guard
      let s = queue.pop()
      if not s.startsWith("cvn_"):
        continue
      if not symMap.hasKey(s):
        fail("E-NATIVE-SYMBOL", opts.entry, 0, 0,
             "символ рантайма не найден в манифесте пачки: " & s,
             "пересоберите пачку tools/native/runtime-batch.ps1")
      let objName = symMap[s]
      if objName in selected:
        continue
      selected.incl objName
      let p = dir / objName
      if not fileExists(p):
        fail("E-NATIVE-BATCH", opts.entry, 0, 0,
             "в манифесте есть объект, которого нет в пачке: " & p)
      for u in undefinedSymbols(p):
        queue.add u
    for objName in selected:
      objects.add dir / objName
    progress.verbose("пачка: объектов выбрано " & $objects.len & " из " &
                     $walkFiles(dir / "*.o").toSeq.len)
  else:
    for f in walkFiles(dir / "*.o"):
      objects.add f
  objects.sort()
  if objects.len == 0:
    fail("E-NATIVE-BATCH", opts.entry, 0, 0,
         "пачка рантайма пуста: " & dir,
         "пересоберите пачку tools/native/runtime-batch.ps1")

  var args: seq[string]
  for f in profile.flags:
    # В профиле gcc флаг и значение могут лежать одной строкой ("-m i386pep").
    for part in f.splitWhitespace():
      args.add part
  args.add @["-o", outAbs]
  for c in profile.crt:
    args.add resolvePath(c, base)
  for d in profile.libDirs:
    args.add "-L" & resolvePath(d, base)
  args.add objPath
  for o in objects:
    args.add o
  for lib in profile.libs:
    args.add lib
  for c in profile.crtEnd:
    args.add resolvePath(c, base)

  progress.verbose("команда ld: " & profile.ld & " " & args.join(" "))
  var p: Process
  try:
    p = startProcess(profile.ld, args = args,
                     options = {poUsePath, poStdErrToStdOut})
  except OSError:
    fail("E-NATIVE-LD", opts.entry, 0, 0,
         "не удалось запустить ld: " & profile.ld,
         "проверьте профиль линковки и PATH")
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  if code != 0:
    let shown = if output.len > 4000: output[0 ..< 4000] else: output
    fail("E-NATIVE-LD", opts.entry, 0, 0,
         "ld завершился с кодом " & $code, shown)
  progress.verbose("ld: " & output.strip)
  result = outAbs


