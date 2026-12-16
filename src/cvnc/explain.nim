## cvn explain <CODE>: объяснение кода диагностики из docs/error-codes.json.
##
## Реестр собирается из исходников компилятора (tools/gen_error_codes.py):
## код, число сайтов, места вызова и описание из docs/ERRORS.md §11.

import std/[os, strutils, json]
import diag

proc findRegistry(): string =
  let app = getAppDir()
  for cand in [app / ".." / "docs" / "error-codes.json",
               app / "docs" / "error-codes.json",
               "docs" / "error-codes.json"]:
    if fileExists(cand):
      return cand
  ""

proc explainMain*(argv: seq[string]): int =
  var code = ""
  for i in 1 ..< argv.len:
    let a = argv[i]
    if a == "-h" or a == "--help":
      echo "Usage: cvn explain <E-...|W-...>"
      echo "Печатает описание кода диагностики, число вызовов и места в компиляторе."
      return 0
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг explain: " & a)
    elif code.len == 0:
      code = a
  if code.len == 0:
    fail("E-CLI", "", 0, 0, "не указан код диагностики",
         "пример: cvn explain E-PARSE")
  code = code.toUpperAscii()

  let regPath = findRegistry()
  if regPath.len == 0:
    fail("E-EXPLAIN", "", 0, 0, "реестр docs/error-codes.json не найден",
         "соберите его: python tools/gen_error_codes.py")
  var doc: JsonNode
  try:
    doc = parseFile(regPath)
  except CatchableError as e:
    fail("E-EXPLAIN", regPath, 0, 0,
         "не удалось разобрать реестр: " & e.msg)

  var found = false
  var buf = ""
  if doc.hasKey("codes"):
    for item in doc["codes"]:
      if item.kind != JObject or not item.hasKey("code"):
        continue
      if item["code"].getStr != code:
        continue
      found = true
      let kind = if item.hasKey("kind"): item["kind"].getStr else: "error"
      let count = if item.hasKey("count"): item["count"].getInt else: 0
      buf.add code & " (" & kind & ", сайтов: " & $count & ")\n"
      let desc = if item.hasKey("description"): item["description"].getStr
                 else: ""
      if desc.len > 0:
        buf.add "  описание: " & desc & "\n"
      else:
        buf.add "  описание: описание не задано\n"
      if item.hasKey("sites"):
        buf.add "  места в компиляторе:\n"
        for s in item["sites"]:
          buf.add "    " & s.getStr & "\n"
      break
  if not found:
    fail("E-EXPLAIN", "", 0, 0,
         "код не найден в реестре: " & code,
         "реестр: docs/error-codes.json (python tools/gen_error_codes.py)")
  stdout.write(buf)
  result = 0
