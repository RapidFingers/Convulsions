## coff-read-all вЂ” РїСЂРѕРІРµСЂРєР° С‡РёС‚Р°С‚РµР»СЏ COFF РЅР° РІСЃРµР№ РїР°С‡РєРµ СЂР°РЅС‚Р°Р№РјР° (Р¤1).
##
## Р§РёС‚Р°РµС‚ РєР°Р¶РґС‹Р№ .o РёР· РєР°С‚Р°Р»РѕРіР°, РїРµСЂРµС‡РёСЃР»СЏРµС‚ СЃРµРєС†РёРё/СЃРёРјРІРѕР»С‹/СЂРµР»РѕРєР°С†РёРё,
## COMDAT, common, weak Рё .drectve. Р›СЋР±Р°СЏ РѕС€РёР±РєР° СЂР°Р·Р±РѕСЂР° вЂ” exit 1.
##
##   nim c -r --path:src tools/native/coff-read-all.nim build/native-rt/fiber

import std/[algorithm, os, sequtils, strutils, tables]
import cvnc/coff

proc main() =
  let dir = if paramCount() >= 1: paramStr(1) else: "build/native-rt/fiber"
  if not dirExists(dir):
    echo "FAIL: РЅРµС‚ РєР°С‚Р°Р»РѕРіР° ", dir
    quit(1)

  var files: seq[string]
  for path in walkFiles(dir / "*.o"):
    files.add path
  files.sort()

  var objects = 0
  var sections = 0
  var relocations = 0
  var symbols = 0
  var comdat = 0
  var common = 0
  var weak = 0
  var drectve = 0
  var failures = 0
  var relocTypes = initTable[string, int]()

  for path in files:
    try:
      let obj = readObject(path)
      objects.inc
      sections += obj.sections.len
      symbols += obj.symbols.len
      for sym in obj.symbols:
        if sym.common: common.inc
        if sym.weak: weak.inc
      for sec in obj.sections:
        if sec.comdat: comdat.inc
        if sec.name == ".drectve" and sec.directives.len > 0: drectve.inc
        relocations += sec.relocs.len
        for rel in sec.relocs:
          let key = $rel.kind & "/" & $rel.rawType
          relocTypes[key] = relocTypes.getOrDefault(key) + 1
      var objRelocs = 0
      for sec in obj.sections:
        objRelocs += sec.relocs.len
      echo extractFilename(path), ": sec=", obj.sections.len,
           " sym=", obj.symbols.len,
           " reloc=", objRelocs,
           " comdat=", obj.sections.countIt(it.comdat),
           " dir=", obj.directives.len
    except CatchableError as e:
      failures.inc
      echo "FAIL ", path, ": ", e.msg

  echo "---"
  echo "objects=", objects, " sections=", sections, " symbols=", symbols,
       " relocations=", relocations, " comdat=", comdat,
       " common=", common, " weak=", weak, " drectve=", drectve,
       " failures=", failures
  for key in relocTypes.keys.toSeq.sorted:
    echo "  ", key, " x", relocTypes[key]
  if failures > 0 or objects == 0:
    quit(1)

when isMainModule:
  main()

