## Машинный журнал сборки cvn-journal.jsonl (JSON Lines): одна строка — одно
## событие. Драйвер дописывает события build (старт), stage (стадия с
## таймингом), unit (единица компиляции и hit/miss кэша), done (итог).
## Каталог: CVN_REPORT_DIR, иначе build/.
import std/[os, json, times]

var gPath = ""
var gOpen = false

proc journalActive*(): bool {.inline.} = gOpen

proc journalOpen*(dir: string) =
  ## Открыть журнал в каталоге dir (создаёт каталог при необходимости).
  gPath = dir / "cvn-journal.jsonl"
  try:
    if dir.len > 0 and not dirExists(dir):
      createDir(dir)
    gOpen = true
  except CatchableError:
    gOpen = false

proc journalClose*() =
  gOpen = false

proc journalEvent*(fields: JsonNode) =
  ## Дописать событие одной строкой JSON. Ошибки записи не валят сборку.
  if not gOpen or fields.kind != JObject:
    return
  var obj = fields
  obj["ts"] = %now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  try:
    var f = open(gPath, fmAppend)
    f.writeLine($obj)
    f.close()
  except CatchableError:
    discard
