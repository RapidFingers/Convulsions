## cvn explain <CODE>... [--json] [--all]: объяснение кодов диагностики
## из docs/error-codes.json.
##
## Реестр собирается из исходников компилятора (tools/gen_error_codes.py):
## код, число сайтов, места вызова и описание из docs/ERRORS.md §11.
## --json печатает схему cvn-explain-1 (code, kind, description, count, sites);
## --all перечисляет все коды реестра (в текстовом или JSON-виде).

import std/[os, strutils, json]
import diag

const ExplainSchema* = "cvn-explain-1"

proc findRegistry(): string =
  let app = getAppDir()
  for cand in [app / ".." / "docs" / "error-codes.json",
               app / "docs" / "error-codes.json",
               "docs" / "error-codes.json"]:
    if fileExists(cand):
      return cand
  ""

proc usage() =
  echo "Usage: cvn explain <E-...|W-...> [--json] [--all]"
  echo "Печатает описание кода диагностики, число вызовов и места в компиляторе."
  echo "  --json  документ схемы cvn-explain-1 (для одного кода — поля наверху, для нескольких и --all — codes[])"
  echo "  --all   перечислить все коды из реестра"

proc codeNode(item: JsonNode): JsonNode =
  result = newJObject()
  result["code"] = item["code"]
  result["kind"] = if item.hasKey("kind"): item["kind"] else: %"error"
  result["count"] = if item.hasKey("count"): item["count"] else: %0
  result["description"] =
    if item.hasKey("description"): item["description"] else: %""
  var sites = newJArray()
  if item.hasKey("sites") and item["sites"].kind == JArray:
    for s in item["sites"]:
      sites.add s
  result["sites"] = sites

proc explainMain*(argv: seq[string]): int =
  var codes: seq[string]
  var jsonOut = false
  var all = false
  for i in 1 ..< argv.len:
    let a = argv[i]
    if a == "-h" or a == "--help":
      usage()
      return 0
    elif a == "--json":
      jsonOut = true
    elif a == "--all":
      all = true
    elif a.startsWith("-"):
      fail("E-CLI", "", 0, 0, "неизвестный флаг explain: " & a)
    else:
      codes.add a.toUpperAscii
  if not all and codes.len == 0:
    fail("E-CLI", "", 0, 0, "не указан код диагностики",
         "пример: cvn explain E-PARSE; все коды: cvn explain --all")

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

  var items: seq[JsonNode]
  if doc.hasKey("codes") and doc["codes"].kind == JArray:
    if all:
      for item in doc["codes"]:
        if item.kind == JObject and item.hasKey("code"):
          items.add item
    else:
      for code in codes:
        var found = false
        for item in doc["codes"]:
          if item.kind != JObject or not item.hasKey("code"):
            continue
          if item["code"].getStr == code:
            items.add item
            found = true
            break
        if not found:
          fail("E-EXPLAIN", "", 0, 0,
               "код не найден в реестре: " & code,
               "реестр: docs/error-codes.json (python tools/gen_error_codes.py)")

  if jsonOut:
    var outDoc = newJObject()
    outDoc["schema"] = %ExplainSchema
    if not all and codes.len == 1:
      let n = codeNode(items[0])
      for k, v in n:
        outDoc[k] = v
    else:
      var arr = newJArray()
      for it in items:
        arr.add codeNode(it)
      outDoc["codes"] = arr
    stdout.writeLine($outDoc)
    return 0

  if not all and codes.len == 1:
    let item = items[0]
    let code = item["code"].getStr
    let kind = if item.hasKey("kind"): item["kind"].getStr else: "error"
    let count = if item.hasKey("count"): item["count"].getInt else: 0
    var buf = ""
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
    stdout.write(buf)
    return 0

  for item in items:
    let code = item["code"].getStr
    let kind = if item.hasKey("kind"): item["kind"].getStr else: "error"
    let desc = if item.hasKey("description"): item["description"].getStr
               else: ""
    stdout.writeLine(code & "\t" & kind & "\t" & desc)
  result = 0
