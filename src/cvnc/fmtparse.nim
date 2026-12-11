## Разбор шаблона print: `{}`, `{N}`, `{{` и `}}`.
##
## Общий модуль для sema (проверки на компиляции) и lower (развёртка в HIR):
## обе стадии обязаны видеть шаблон одинаково.

type
  FmtPartKind* = enum
    fpText, fpArg

  FmtPart* = object
    kind*: FmtPartKind
    text*: string
    index*: int

  FmtError* = object
    code*: string
    msg*: string
    offset*: int

proc parseTemplate*(src: string; err: var FmtError): seq[FmtPart] =
  ## Разбирает шаблон. При ошибке возвращает пустой seq и заполняет `err`.
  ## `{}` берёт следующий аргумент по порядку появления, `{N}` — явный индекс.
  err.code = ""
  err.msg = ""
  err.offset = 0
  var text = ""
  var autoIdx = 0
  var i = 0

  template putText() =
    if text.len > 0:
      result.add FmtPart(kind: fpText, text: text)
      text = ""

  template bad(m: string) =
    err.code = "E-FMT-PLACEHOLDER"
    err.msg = m
    err.offset = i
    return @[]

  while i < src.len:
    let c = src[i]
    if c == '{':
      if i + 1 < src.len and src[i + 1] == '{':
        text.add '{'
        i = i + 2
        continue
      putText()
      if i + 1 < src.len and src[i + 1] == '}':
        result.add FmtPart(kind: fpArg, index: autoIdx)
        inc autoIdx
        i = i + 2
      elif i + 1 < src.len and src[i + 1] in {'0'..'9'}:
        var j = i + 1
        var n = 0
        var digits = 0
        while j < src.len and src[j] in {'0'..'9'}:
          if digits >= 4:
            bad("слишком длинный индекс плейсхолдера")
          n = n * 10 + (ord(src[j]) - ord('0'))
          inc digits
          inc j
        if j >= src.len or src[j] != '}':
          bad("ожидалась '}' после индекса плейсхолдера")
        result.add FmtPart(kind: fpArg, index: n)
        i = j + 1
      else:
        bad("ожидалось '{}' или '{N}'")
    elif c == '}':
      if i + 1 < src.len and src[i + 1] == '}':
        text.add '}'
        i = i + 2
      else:
        bad("одиночная '}': для литеральной скобки напишите '}}'")
    else:
      text.add c
      inc i

  putText()
