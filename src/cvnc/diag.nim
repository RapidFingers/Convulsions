## Диагностика компилятора: единый тип ошибки, предупреждения и JSON-рендер.

import std/strutils
import style

type
  CvnError* = object of CatchableError
    code*: string
    file*: string
    line*: int
    col*: int
    endLine*: int
    endCol*: int
    hint*: string

  WarningInfo* = object
    ## Предупреждение компилятора: один вид для текста и cvn-diag-1.
    code*: string
    file*: string
    line*, col*: int
    endLine*, endCol*: int
    msg*: string
    hint*: string

proc newDiag*(code, file: string; line, col: int; msg: string;
              hint = ""): ref CvnError =
  new(result)
  result.code = code
  result.file = file
  result.line = line
  result.col = col
  result.endLine = line
  result.endCol = col
  result.msg = msg
  result.hint = hint

proc newDiagSpan*(code, file: string; line, col, endLine, endCol: int;
                  msg: string; hint = ""): ref CvnError =
  new(result)
  result.code = code
  result.file = file
  result.line = line
  result.col = col
  result.endLine = endLine
  result.endCol = endCol
  result.msg = msg
  result.hint = hint

proc fail*(code, file: string; line, col: int; msg: string;
           hint = "") {.noreturn.} =
  raise newDiag(code, file, line, col, msg, hint)

proc failSpan*(code, file: string; line, col, endLine, endCol: int;
               msg: string; hint = "") {.noreturn.} =
  raise newDiagSpan(code, file, line, col, endLine, endCol, msg, hint)

proc render*(e: ref CvnError): string =
  result = ""
  if e.file.len > 0:
    result.add paint(e.file, bold & brightCyan)
    result.add ":"
    result.add paint($e.line & ":" & $e.col, yellow)
    result.add ": "
  result.add paint("error[" & e.code & "]", bold & red)
  result.add ": " & e.msg
  if e.hint.len > 0:
    result.add "\n"
    result.add paint("  help: ", brightYellow)
    result.add paint(e.hint, gray)

proc renderWarning*(code, file: string; line, col: int; msg: string;
                    hint = ""): string =
  ## Предупреждение компилятора (не ошибка): `warning[W-...]` + `-->` + help.
  result = paint("warning[" & code & "]", bold & yellow) & ": " & msg
  if file.len > 0:
    result.add "\n  "
    result.add paint("--> ", bold & brightCyan)
    result.add paint(file & ":" & $line & ":" & $col, brightCyan)
  if hint.len > 0:
    result.add "\n  "
    result.add paint("help: ", brightYellow)
    result.add paint(hint, gray)

proc renderWarning*(w: WarningInfo): string =
  renderWarning(w.code, w.file, w.line, w.col, w.msg, w.hint)

proc jsonStr*(s: string): string =
  ## Экранирование для JSON: кавычки, обратный слэш, control-chars.
  for ch in s:
    case ch
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\b': result.add "\\b"
    of '\f': result.add "\\f"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    else:
      if ord(ch) < 32:
        result.add "\\u" & toHex(ord(ch), 4).toLowerAscii
      else:
        result.add ch

proc spanEnd(line, col, endLine, endCol: int): tuple[el, ec: int] =
  result.el = if endLine > 0: endLine else: line
  result.ec = if endCol > 0: endCol else: col

proc errorJson*(e: ref CvnError): string =
  let (el, ec) = spanEnd(e.line, e.col, e.endLine, e.endCol)
  result = "{\"code\":\"" & jsonStr(e.code) & "\",\"file\":\"" &
           jsonStr(e.file) & "\",\"line\":" & $e.line & ",\"col\":" & $e.col &
           ",\"endLine\":" & $el & ",\"endCol\":" & $ec & ",\"msg\":\"" &
           jsonStr(e.msg) & "\",\"hint\":\"" & jsonStr(e.hint) &
           "\",\"fixits\":[]}"

proc warningJson*(w: WarningInfo): string =
  let (el, ec) = spanEnd(w.line, w.col, w.endLine, w.endCol)
  result = "{\"code\":\"" & jsonStr(w.code) & "\",\"file\":\"" &
           jsonStr(w.file) & "\",\"line\":" & $w.line & ",\"col\":" & $w.col &
           ",\"endLine\":" & $el & ",\"endCol\":" & $ec & ",\"msg\":\"" &
           jsonStr(w.msg) & "\",\"hint\":\"" & jsonStr(w.hint) & "\"}"

proc diagDocJson*(errors, warnings: seq[string]): string =
  ## Документ cvn-diag-1: ошибки и предупреждения в одном JSON.
  result = "{\"schema\":\"cvn-diag-1\",\"errors\":[" & errors.join(",") &
           "],\"warnings\":[" & warnings.join(",") & "]}"

proc internalErrorJson*(msg: string): string =
  errorJson(newDiag("E-INTERNAL", "", 0, 0, msg))
