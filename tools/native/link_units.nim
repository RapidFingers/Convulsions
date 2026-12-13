## link-units — проверка ядра Ф2: отбор юнитов, сравнение с ld и дубли.
##
##   nim c -r --path:src tools/native/link_units.nim
##   nim c -r --path:src tools/native/link_units.nim --self-test

import std/[algorithm, json, os, sequtils, sets, strutils, tables]
import cvnc/[coff, linkcore]

proc mkObj(name: string; comdat = false; commonSize = 0): CoffObject =
  var obj = CoffObject()
  if commonSize > 0:
    obj.addSymbol CoffSymbol(name: name, section: 0, value: commonSize,
                             external: true, common: true)
    return obj
  let sec = obj.addSection(codeSection())
  obj.sections[sec].data = @[0x90'u8]
  if comdat:
    obj.sections[sec].comdat = true
    obj.sections[sec].characteristics = obj.sections[sec].characteristics or ScnLnkComdat
  obj.addSymbol CoffSymbol(name: name, section: sec + 1, function: true,
                           external: true)
  return obj

proc selfTest(): bool =
  var ok = true

  var dup = newLinkResult()
  dup.mergeObject("a.obj", "a.obj", mkObj("same"))
  dup.mergeObject("b.obj", "b.obj", mkObj("same"))
  let dupDiag = dup.diagnostics.filterIt(it.code == "E-LINK-DUPLICATE")
  if dupDiag.len != 1 or not dupDiag[0].message.contains("a.obj") or
     not dupDiag[0].message.contains("b.obj"):
    echo "FAIL self-test: сильный дубль не дал E-LINK-DUPLICATE с обоими объектами"
    ok = false
  else:
    echo "PASS self-test: сильный дубль -> E-LINK-DUPLICATE"

  var comdat = newLinkResult()
  comdat.mergeObject("a.obj", "a.obj", mkObj("key", comdat = true))
  comdat.mergeObject("b.obj", "b.obj", mkObj("key", comdat = true))
  if comdat.diagnostics.len != 0:
    echo "FAIL self-test: COMDAT-дубль дал диагностику"
    ok = false
  else:
    echo "PASS self-test: COMDAT-дубль разрешён"

  var common = newLinkResult()
  common.mergeObject("a.obj", "a.obj", mkObj("value", commonSize = 8))
  common.mergeObject("b.obj", "b.obj", mkObj("value"))
  if not common.definitions.hasKey("value") or
     common.definitions["value"].binding != sbStrong:
    echo "FAIL self-test: strong не вытеснил common"
    ok = false
  else:
    echo "PASS self-test: strong вытесняет common"

  return ok

proc expectedFromCanon(path: string): seq[string] =
  let node = parseJson(readFile(path))
  for item in node["selectedRuntimeObjects"]:
    result.add item.getStr()
  result.sort()

proc runCase(name, programPath, runtimeDir, manifestPath, canonPath: string): bool =
  if not fileExists(programPath):
    echo "SKIP ", name, ": нет ", programPath
    return true
  if not fileExists(canonPath):
    echo "SKIP ", name, ": нет ", canonPath
    return true
  let selection = selectRuntimeUnits(programPath, runtimeDir, manifestPath)
  if selection.diagnostics.len > 0:
    for d in selection.diagnostics:
      echo d.code, ": ", d.message
      if d.objectName.len > 0 or d.section.len > 0 or d.symbol.len > 0:
        echo "  объект=", d.objectName, " секция=", d.section, " символ=", d.symbol
    echo "FAIL ", name, ": ", selection.diagnostics.len, " диагностик(и)"
    return false
  let expected = expectedFromCanon(canonPath)
  let actual = selection.selectedRuntime
  if actual != expected:
    echo "FAIL ", name, ": набор юнитов расходится"
    echo "  ld:      ", expected.join(", ")
    echo "  linkcore:", actual.join(", ")
    return false
  echo "PASS ", name, ": юнитов ", actual.len, ", символов ", selection.definitions.len,
       ", неразрешённых внешних ", selection.undefined.len
  return true

proc main() =
  let root = getCurrentDir()
  let baseline = root / "build" / "native-linker" / "baseline"
  let runtime = root / "build" / "native-rt" / "fiber"
  let manifest = runtime / "manifest.json"

  var ok = true
  let args = commandLineParams()
  if "--self-test" in args:
    ok = selfTest() and ok
  if args.len == 0 or "--self-test" in args:
    ok = runCase("hello", baseline / "hello" / "hello.obj", runtime, manifest,
                 baseline / "hello" / "hello.canon.json") and ok
    ok = runCase("objects", baseline / "objects" / "objects.obj", runtime, manifest,
                 baseline / "objects" / "objects.canon.json") and ok
  if not ok:
    quit(1)

when isMainModule:
  main()
