## Свой линкер: COFF-объект программы и выбранные юниты пачки -> PE32+.
##
## Заменяет ld на шаге нативной сборки. Отвечает за раскладку секций,
## сведение символов, таблицу импортов, релокации и точку входа.
## Вне объёма: .reloc/ASLR, TLS, ресурсы, debug, DLL и импортные архивы.

import std/[algorithm, json, os, sets, strutils, tables]
import coff, linkcore, relocs, pewriter, options, diag, progress, backend

type
  LinkBuildError* = object of CatchableError
    code*: string
    hint*: string

  SectionPlace = object
    mergedIdx: int
    offset: int

  SymbolAddr = object
    mergedIdx: int
    offset: int

  ImportNeed = object
    dll: string
    fn: string
    viaImp: bool

  TargetKind = enum
    tkSection
    tkThunk
    tkSlot

  Target = object
    kind: TargetKind
    mergedIdx: int
    offset: int
    importName: string

const
  StubSize = 24

  ## Обёртки MinGW живут в libmingwex.a, а не в импорт-библиотеке, поэтому
  ## в карте импортов их нет. Разбор .a вне объёма — маршрутизируем на
  ## одноимённые функции msvcrt. Отличие только в поддержке C99-форматов.
  MingwAliases = [
    ("__mingw_vfprintf", "msvcrt.dll", "vfprintf"),
    ("__mingw_vsprintf", "msvcrt.dll", "vsprintf"),
    ("__mingw_vsnprintf", "msvcrt.dll", "_vsnprintf"),
    ("__mingw_snprintf", "msvcrt.dll", "_snprintf"),
    ("__mingw_vfscanf", "msvcrt.dll", "vfscanf"),
    ("__mingw_sscanf", "msvcrt.dll", "sscanf"),
    # C11 _Exit: libgcc ссылается на него, msvcrt экспортирует _exit.
    ("_Exit", "msvcrt.dll", "_exit")
  ]

proc aliasDll(name: string): string =
  for item in MingwAliases:
    if item[0] == name:
      return item[1]

proc aliasFn(name: string): string =
  for item in MingwAliases:
    if item[0] == name:
      return item[2]

proc linkFail(code, message: string; hint = "") {.noreturn.} =
  var e = newException(LinkBuildError, message)
  e.code = code
  e.hint = hint
  raise e

proc baseName(name: string): string =
  let at = name.find('$')
  if at > 0: name[0 ..< at] else: name

proc skipSection(name: string): bool =
  name.len == 0 or name == ".drectve" or name.startsWith(".debug") or
    name.startsWith(".llvm") or name.startsWith(".note") or name[0] == '/'

proc importMapPath(runtimeDir: string): string =
  let env = getEnv("CVN_IMPORT_MAP")
  var tried: seq[string]
  for cand in [env,
               "tools" / "native" / "import-map.json",
               runtimeDir / ".." / "tools" / "native" / "import-map.json",
               getAppDir() / ".." / "tools" / "native" / "import-map.json",
               getAppDir() / "tools" / "native" / "import-map.json"]:
    if cand.len == 0 or cand in tried:
      continue
    tried.add cand
    if fileExists(cand):
      return absolutePath(cand)
  linkFail("E-LINK-IMPORT",
           "не найдена карта импортов; искали: " & tried.join(", "),
           "перегенерируйте её: powershell -NoProfile -File tools/native/import-map.ps1")

proc loadImportMap(runtimeDir: string): JsonNode =
  let path = importMapPath(runtimeDir)
  try:
    result = parseJson(readFile(path))
  except CatchableError as e:
    linkFail("E-LINK-IMPORT", "не читается карта импортов: " & path & ": " & e.msg)

proc dllOf(map: JsonNode; name: string): string =
  if map.hasKey("symbols") and map["symbols"].kind == JObject:
    let syms = map["symbols"]
    if syms.hasKey(name):
      let info = syms[name]
      if info.kind == JObject and info.hasKey("dll"):
        return info["dll"].getStr
  ""

proc linkBuiltin*(opts: BuildOptions; objPath, outAbs, runtimeDir: string): string =
  ## Собирает PE32+ из объекта программы и выбранных юнитов пачки.
  let dir = batchDir(opts, runtimeDir)
  if dir.len == 0:
    var tried: seq[string]
    for c in batchCandidates(opts, runtimeDir):
      tried.add absolutePath(c)
    linkFail("E-NATIVE-BATCH",
             "не найдена предкомпилированная пачка рантайма; искали: " &
               tried.join(", "),
             "соберите её: pwsh tools/native/runtime-batch.ps1 " &
               "или задайте CVN_NATIVE_RT=<каталог варианта>")

  let manifestPath = dir / "manifest.json"
  if not fileExists(manifestPath):
    linkFail("E-LINK-MANIFEST", "нет манифеста пачки: " & manifestPath,
             "пересоберите пачку tools/native/runtime-batch.ps1")

  var sel = selectRuntimeUnits(objPath, dir, manifestPath)
  if sel.diagnostics.len > 0:
    let d = sel.diagnostics[0]
    linkFail(d.code, d.message, d.hint)
  if sel.units.len == 0:
    linkFail("E-LINK-OBJECT", "линкеру не передан ни один объект")

  # --- раскладка секций -----------------------------------------------------
  var merged: seq[PeSection]
  var byName = initTable[string, int]()
  var places = newSeq[seq[SectionPlace]](sel.units.len)

  proc ensureSection(name: string; sec: CoffSection): int =
    if byName.hasKey(name):
      return byName[name]
    var ps = PeSection(
      name: name,
      characteristics: sec.characteristics,
      alignment: max(1, sec.alignment)
    )
    if (sec.characteristics and ScnCntUninitData) != 0:
      ps.characteristics = ps.characteristics or ScnCntUninitData
    merged.add ps
    result = merged.len - 1
    byName[name] = result

  for ui, unit in sel.units:
    var list = newSeq[SectionPlace](unit.obj.sections.len)
    for si, sec in unit.obj.sections:
      let name = baseName(sec.name)
      if skipSection(name):
        list[si] = SectionPlace(mergedIdx: -1, offset: 0)
        continue
      let mi = ensureSection(name, sec)
      let a = max(1, sec.alignment)
      merged[mi].alignment = max(merged[mi].alignment, a)
      let uninit = (sec.characteristics and ScnCntUninitData) != 0 or
                   (sec.rawSize == 0 and sec.virtualSize > 0)
      if uninit:
        merged[mi].characteristics =
          merged[mi].characteristics or ScnCntUninitData
        let off = alignTo(merged[mi].virtualSize, a)
        merged[mi].virtualSize =
          off + max(sec.virtualSize, max(sec.rawSize, 0))
        list[si] = SectionPlace(mergedIdx: mi, offset: off)
      else:
        merged[mi].data.alignBytes(a)
        let off = merged[mi].data.len
        for b in sec.data:
          merged[mi].data.add b
        if merged[mi].virtualSize < merged[mi].data.len:
          merged[mi].virtualSize = merged[mi].data.len
        list[si] = SectionPlace(mergedIdx: mi, offset: off)
    places[ui] = list

  if not byName.hasKey(".text"):
    linkFail("E-LINK-SECTION", "в объектах нет секции .text")

  # --- общие символы (common) уходят в .bss ---------------------------------
  var commonAddr = initTable[string, int]()
  var bssIdx = -1

  proc bssSection(): int =
    if bssIdx >= 0:
      return bssIdx
    if byName.hasKey(".bss"):
      bssIdx = byName[".bss"]
    else:
      merged.add PeSection(
        name: ".bss",
        characteristics: ScnCntUninitData or ScnMemRead or ScnMemWrite,
        alignment: 16,
        virtualSize: 0
      )
      bssIdx = merged.len - 1
      byName[".bss"] = bssIdx
    bssIdx

  for name, def in sel.definitions:
    if def.binding != sbCommon:
      continue
    let bi = bssSection()
    let off = alignTo(merged[bi].virtualSize, 8)
    merged[bi].virtualSize = off + max(def.size, 1)
    commonAddr[name] = off

  # --- адреса определённых символов ----------------------------------------
  var globalAddr = initTable[string, SymbolAddr]()
  for name, def in sel.definitions:
    if def.binding == sbCommon:
      continue
    var ui = -1
    for i, unit in sel.units:
      if unit.name == def.objectName:
        ui = i
        break
    if ui < 0:
      continue
    for si, sec in sel.units[ui].obj.sections:
      if sec.name == def.section:
        let p = places[ui][si]
        if p.mergedIdx >= 0:
          globalAddr[name] = SymbolAddr(
            mergedIdx: p.mergedIdx,
            offset: p.offset + def.value
          )
        break

  # --- импорты --------------------------------------------------------------
  let map = loadImportMap(runtimeDir)
  var needed = initTable[string, ImportNeed]()
  for unit in sel.units:
    for name in undefinedNames(unit.obj):
      if globalAddr.hasKey(name) or commonAddr.hasKey(name):
        continue
      if needed.hasKey(name):
        continue
      var fn = name
      var viaImp = false
      if fn.startsWith("__imp_"):
        viaImp = true
        fn = fn[6 .. ^1]
      var dll = dllOf(map, fn)
      if dll.len == 0:
        dll = aliasDll(fn)
        if dll.len > 0:
          fn = aliasFn(fn)
      if dll.len == 0:
        linkFail("E-LINK-IMPORT",
                 "внешний символ не найден в карте импортов: " & name,
                 "перегенерируйте карту: tools/native/import-map.ps1")
      needed[name] = ImportNeed(dll: dll, fn: fn, viaImp: viaImp)

  var allDlls = initHashSet[string]()
  for need in needed.values:
    allDlls.incl need.dll
  allDlls.incl "kernel32.dll"

  var byDll = initTable[string, seq[string]]()
  for need in needed.values:
    if need.fn notin byDll.mgetOrPut(need.dll, @[]):
      byDll[need.dll].add need.fn
  if "ExitProcess" notin byDll.getOrDefault("kernel32.dll", @[]):
    byDll.mgetOrPut("kernel32.dll", @[]).add "ExitProcess"

  var dlls: seq[string]
  for d in allDlls:
    dlls.add d
  dlls.sort()

  var imports: seq[PeImport]
  var slotOf = initTable[string, int]()
  var slot = 0
  for d in dlls:
    var fns = byDll.getOrDefault(d, @[])
    fns.sort()
    imports.add PeImport(dll: d, functions: fns)
    for fn in fns:
      slotOf[d & "|" & fn] = slot
      inc slot
    inc slot # null-терминатор списка DLL

  var needNames: seq[string]
  for name in needed.keys:
    needNames.add name
  needNames.sort()

  # --- заглушки импортов и точка входа в .text -----------------------------
  let textIdx = byName[".text"]
  var thunkOff = initTable[string, int]()
  for name in needNames:
    if needed[name].viaImp:
      continue
    merged[textIdx].data.alignBytes(1)
    thunkOff[name] = merged[textIdx].data.len
    for _ in 0 ..< 6:
      merged[textIdx].data.add 0'u8

  merged[textIdx].data.alignBytes(16)
  let stubOff = merged[textIdx].data.len
  for _ in 0 ..< StubSize:
    merged[textIdx].data.add 0'u8
  if merged[textIdx].virtualSize < merged[textIdx].data.len:
    merged[textIdx].virtualSize = merged[textIdx].data.len

  # --- образ: RVA, .idata ---------------------------------------------------
  var img = layoutPe(merged, imports, subsystem = (if opts.gui: 2 else: 3))
  let textRva = int(img.sections[textIdx].rva)

  # Заглушки: jmp qword ptr [rip+disp32] на слот IAT.
  for name in needNames:
    if needed[name].viaImp:
      continue
    let off = thunkOff[name]
    let need = needed[name]
    let slotIdx = slotOf[need.dll & "|" & need.fn]
    let slotRva = int(img.iatRva) + 8 * slotIdx
    let nextIp = textRva + off + 6
    img.sections[textIdx].data[off] = 0xFF'u8
    img.sections[textIdx].data[off + 1] = 0x25'u8
    img.sections[textIdx].data.patch32(off + 2, cast[uint32](int32(slotRva - nextIp)))

  # Точка входа: вызвать main и завершить процесс его кодом возврата.
  let mainAddr = globalAddr.getOrDefault("main", SymbolAddr(mergedIdx: -1))
  if mainAddr.mergedIdx < 0:
    linkFail("E-LINK-SYMBOL", "в объекте программы нет символа main",
             "точка входа генерируется для main")
  let mainRva = int(img.sections[mainAddr.mergedIdx].rva) + mainAddr.offset
  let exitSlot = slotOf["kernel32.dll|ExitProcess"]
  let exitVa = img.imageBase + uint64(img.iatRva) + uint64(8 * exitSlot)

  var stub: seq[byte]
  stub.add [0x48'u8, 0x83, 0xEC, 0x28]       # sub rsp, 0x28
  stub.add [0xE8'u8, 0, 0, 0, 0]             # call main
  stub.add [0x89'u8, 0xC1]                   # mov ecx, eax
  # mov rax, [imm64]: читаем указатель из слота IAT, а не адрес слота.
  stub.add [0x48'u8, 0xA1]
  stub.put64 exitVa
  stub.add [0xFF'u8, 0xD0]                   # call rax
  stub.add [0xCC'u8]                         # int3 на случай возврата
  let callNext = textRva + stubOff + 9
  stub.patch32(5, cast[uint32](int32(mainRva - callNext)))
  for k, b in stub:
    img.sections[textIdx].data[stubOff + k] = b

  # --- релокации ------------------------------------------------------------
  proc symbolIndex(unit: LinkUnit; rel: CoffReloc): int =
    if rel.targetIndex >= 0 and rel.targetIndex < unit.obj.symbols.len:
      return rel.targetIndex
    for i, s in unit.obj.symbols:
      if s.name == rel.target:
        return i
    -1

  proc resolve(ui: int; rel: CoffReloc): Target =
    let unit = sel.units[ui]
    let symIdx = symbolIndex(unit, rel)
    var name = rel.target
    if symIdx >= 0:
      let sym = unit.obj.symbols[symIdx]
      name = if sym.name.len > 0: sym.name else: rel.target
      if sym.section > 0:
        if sym.section - 1 >= places[ui].len:
          linkFail("E-LINK-RELOC", "релокация ссылается на секцию вне объекта: " &
                   name)
        let p = places[ui][sym.section - 1]
        if p.mergedIdx < 0:
          linkFail("E-LINK-RELOC", "релокация ссылается на служебную секцию: " &
                   name)
        return Target(kind: tkSection, mergedIdx: p.mergedIdx,
                      offset: p.offset + sym.value)
      if sym.common:
        return Target(kind: tkSection, mergedIdx: bssIdx,
                      offset: commonAddr.getOrDefault(name, 0))
    if globalAddr.hasKey(name):
      let a = globalAddr[name]
      return Target(kind: tkSection, mergedIdx: a.mergedIdx, offset: a.offset)
    if commonAddr.hasKey(name):
      return Target(kind: tkSection, mergedIdx: bssIdx, offset: commonAddr[name])
    if needed.hasKey(name):
      if needed[name].viaImp:
        return Target(kind: tkSlot, importName: name)
      return Target(kind: tkThunk, importName: name)
    linkFail("E-LINK-SYMBOL", "неразрешённый символ: " & name,
             "проверьте манифест пачки и карту импортов")

  var relocCount = 0
  for ui, unit in sel.units:
    for si, sec in unit.obj.sections:
      let place = places[ui][si]
      if place.mergedIdx < 0 or sec.relocs.len == 0:
        continue
      let curRva = int(img.sections[place.mergedIdx].rva)
      var data = img.sections[place.mergedIdx].data
      for rel in sec.relocs:
        let t = resolve(ui, rel)
        var targetRva = 0
        var secRvaArg = uint32(curRva)
        var secIdxArg = 0'u16
        case t.kind
        of tkSection:
          targetRva = int(img.sections[t.mergedIdx].rva) + t.offset
          if rel.kind == crkSecRel:
            secRvaArg = img.sections[t.mergedIdx].rva
          if rel.kind == crkSection:
            secIdxArg = uint16(t.mergedIdx + 1)
        of tkThunk:
          targetRva = textRva + thunkOff[t.importName]
        of tkSlot:
          let need = needed[t.importName]
          targetRva = int(img.iatRva) + 8 * slotOf[need.dll & "|" & need.fn]
        # relocs.nim считает REL32 как targetVa - (sectionRva + offset + 4).
        # Смещение инвариантно переносу образа, поэтому REL32 считаем в RVA,
        # а абсолютные адреса передаём только для ADDR64/ADDR32.
        let targetVa =
          if rel.kind in {crkAddr64, crkAddr32}:
            img.imageBase + uint64(targetRva)
          else:
            uint64(targetRva)
        # offset в COFF считается от начала секции объекта, а патчим мы
        # объединённую секцию: без place.offset релокация юнита пачки
        # попадает в чужой код.
        let at = place.offset + rel.offset
        applyReloc(data, at, rel.kind, targetVa, uint32(targetRva),
                   secRvaArg, secIdxArg, rel.addend)
        inc relocCount
      img.sections[place.mergedIdx].data = data

  img.sections[textIdx].virtualSize =
    max(img.sections[textIdx].virtualSize, img.sections[textIdx].data.len)

  let entryRva = uint32(textRva + stubOff)
  block:
    var hex = ""
    for k in 0 ..< 16:
      let at = stubOff + k
      if at < img.sections[textIdx].data.len:
        hex.add toHex(img.sections[textIdx].data[at], 2) & " "
    progress.verbose("builtin: stub bytes at 0x" & toHex(stubOff) & ": " & hex &
                     " name=" & img.sections[textIdx].name)
  let bytes = writePe(img, entryRva)
  var text = newString(bytes.len)
  for i, b in bytes:
    text[i] = char(b)
  let outDir = parentDir(outAbs)
  if outDir.len > 0 and not dirExists(outDir):
    createDir(outDir)
  writeFile(outAbs, text)

  progress.verbose("builtin: объектов " & $sel.units.len &
                   ", импортов " & $slot & ", релокаций " & $relocCount &
                   ", файл " & $bytes.len & " Б")
  result = outAbs
