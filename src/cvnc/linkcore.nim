## Ядро линкера: сведение символов и отбор юнитов рантайма.
##
## Фаза 2 не пишет PE и не переносит адреса. Она отвечает на два вопроса:
## какие объекты пачки нужны программе и как разрешаются их символы.
## Сильные дубли — ошибка E-LINK-DUPLICATE; COMDAT/common разрешаются по
## правилам COFF, weak external откладывается до появления дефолта.

import std/[algorithm, json, os, sets, strutils, tables]
import coff

type
  LinkDiagnostic* = object
    code*: string
    message*: string
    objectName*: string
    section*: string
    symbol*: string
    hint*: string

  SymbolBinding* = enum
    sbStrong
    sbWeak
    sbCommon
    sbComdat

  SymbolDef* = object
    name*: string
    objectName*: string
    section*: string
    value*: int
    size*: int
    binding*: SymbolBinding

  LinkUnit* = object
    name*: string
    path*: string
    obj*: CoffObject

  LinkResult* = object
    units*: seq[LinkUnit]
    selectedRuntime*: seq[string]
    definitions*: Table[string, SymbolDef]
    undefined*: seq[string]
    weakRefs*: Table[string, string]
    diagnostics*: seq[LinkDiagnostic]

proc newLinkResult*(): LinkResult =
  result.definitions = initTable[string, SymbolDef]()
  result.weakRefs = initTable[string, string]()

proc addDiag(res: var LinkResult; code, message: string;
             objectName = ""; section = ""; symbol = ""; hint = "") =
  res.diagnostics.add LinkDiagnostic(
    code: code,
    message: message,
    objectName: objectName,
    section: section,
    symbol: symbol,
    hint: hint
  )

proc sectionName(obj: CoffObject; section: int): string =
  if section > 0 and section <= obj.sections.len:
    obj.sections[section - 1].name
  else:
    ""

proc undefinedNames*(obj: CoffObject): seq[string] =
  ## Внешние имена, которые объект ожидает получить извне. Common и weak
  ## сюда не входят: первое является определением, второе — ссылкой с дефолтом.
  var seen = initHashSet[string]()
  for sym in obj.symbols:
    if sym.section == 0 and sym.external and not sym.common and not sym.weak and
       sym.name.len > 0 and sym.name notin seen:
      seen.incl sym.name
      result.add sym.name

proc addDefinition(res: var LinkResult; unitName: string; obj: CoffObject;
                   sym: CoffSymbol) =
  if sym.name.len == 0:
    return
  if sym.weak:
    if sym.weakDefault.len > 0:
      res.weakRefs[sym.name] = sym.weakDefault
    return
  if not sym.external:
    return

  var binding: SymbolBinding
  var secName = ""
  var size = 0
  if sym.common:
    binding = sbCommon
    size = sym.value
  elif sym.section > 0:
    let idx = sym.section - 1
    if idx >= obj.sections.len:
      return
    secName = obj.sections[idx].name
    binding =
      if obj.sections[idx].comdat: sbComdat
      else: sbStrong
  else:
    return

  let fresh = SymbolDef(
    name: sym.name,
    objectName: unitName,
    section: secName,
    value: sym.value,
    size: size,
    binding: binding
  )
  if not res.definitions.hasKey(sym.name):
    res.definitions[sym.name] = fresh
    return

  let old = res.definitions[sym.name]
  case old.binding
  of sbStrong:
    if binding == sbStrong:
      res.addDiag(
        "E-LINK-DUPLICATE",
        "сильное определение символа '" & sym.name & "' уже есть в " &
          old.objectName & " (" & old.section & "), новое — в " &
          unitName & " (" & secName & ")",
        objectName = unitName,
        section = secName,
        symbol = sym.name,
        hint = "уберите один из объектов или сделайте символ weak/common"
      )
    # strong побеждает comdat/common; оставляем старое
  of sbComdat:
    if binding == sbStrong:
      res.definitions[sym.name] = fresh
    # comdat + comdat: первый по порядку; common не вытесняет comdat
  of sbCommon:
    if binding == sbStrong or binding == sbComdat:
      res.definitions[sym.name] = fresh
    elif binding == sbCommon and fresh.size > old.size:
      res.definitions[sym.name] = fresh
  of sbWeak:
    res.definitions[sym.name] = fresh

proc mergeObject*(res: var LinkResult; name, path: string; obj: CoffObject) =
  ## Добавляет объект в таблицу символов. Повторный вызов допустим для COMDAT.
  res.units.add LinkUnit(name: name, path: path, obj: obj)
  for sym in obj.symbols:
    res.addDefinition(name, obj, sym)
  for u in undefinedNames(obj):
    res.undefined.add u

proc selectRuntimeUnits*(programPath, runtimeDir,
                         manifestPath: string): LinkResult =
  ## Замыкание по манифесту пачки: объект программы + только те юниты,
  ## чьи символы cvn_* нужны программе или уже выбранным юнитам.
  result = newLinkResult()
  var program: CoffObject
  try:
    program = readObject(programPath)
  except CatchableError as e:
    result.addDiag("E-LINK-OBJECT", "не удалось прочитать объект: " & e.msg,
                   objectName = extractFilename(programPath))
    return
  result.mergeObject(extractFilename(programPath), programPath, program)

  if not fileExists(manifestPath):
    result.addDiag("E-LINK-MANIFEST", "нет манифеста пачки: " & manifestPath,
                   hint = "пересоберите пачку tools/native/runtime-batch.ps1")
    return

  var manifest: JsonNode
  try:
    manifest = parseJson(readFile(manifestPath))
  except CatchableError as e:
    result.addDiag("E-LINK-MANIFEST", "не читается манифест: " & e.msg,
                   objectName = extractFilename(manifestPath))
    return

  var symMap = initTable[string, string]()
  if manifest.hasKey("symbols") and manifest["symbols"].kind == JObject:
    for name, info in manifest["symbols"]:
      if info.kind == JObject and info.hasKey("object"):
        symMap[name] = info["object"].getStr

  var selected = initHashSet[string]()
  var missing = initHashSet[string]()
  var queue = undefinedNames(program)
  var guard = 0
  while queue.len > 0 and guard < 200000:
    inc guard
    let s = queue.pop()
    if not symMap.hasKey(s):
      # Неизвестные cvn_* — дыра пачки; остальные имена закрывает линкер
      # импортами, поэтому молча пропускаем.
      if s.startsWith("cvn_") and s notin missing:
        missing.incl s
        result.addDiag("E-LINK-SYMBOL",
          "символ рантайма не найден в манифесте пачки: " & s,
          symbol = s,
          hint = "пересоберите пачку tools/native/runtime-batch.ps1")
      continue
    let objName = symMap[s]
    if objName in selected:
      continue
    selected.incl objName
    let path = runtimeDir / objName
    if not fileExists(path):
      result.addDiag("E-LINK-BATCH",
        "в манифесте есть объект, которого нет в пачке: " & path,
        objectName = objName,
        hint = "пересоберите пачку tools/native/runtime-batch.ps1")
      continue
    try:
      let obj = readObject(path)
      result.mergeObject(objName, path, obj)
      for u in undefinedNames(obj):
        queue.add u
    except CatchableError as e:
      result.addDiag("E-LINK-OBJECT",
        "не удалось прочитать объект пачки: " & e.msg,
        objectName = objName)

  for name in selected:
    result.selectedRuntime.add name
  result.selectedRuntime.sort()
  # undefined накапливается с повторами; оставляем уникальные в том же порядке.
  var seen = initHashSet[string]()
  var unique: seq[string]
  for u in result.undefined:
    if u notin seen:
      seen.incl u
      unique.add u
  result.undefined = unique
