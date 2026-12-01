## Диагностика компилятора: единый тип ошибки и рендер.

import style

type
  CvnError* = object of CatchableError
    code*: string
    file*: string
    line*: int
    col*: int
    hint*: string

proc newDiag*(code, file: string; line, col: int; msg: string;
              hint = ""): ref CvnError =
  new(result)
  result.code = code
  result.file = file
  result.line = line
  result.col = col
  result.msg = msg
  result.hint = hint

proc fail*(code, file: string; line, col: int; msg: string;
           hint = "") {.noreturn.} =
  raise newDiag(code, file, line, col, msg, hint)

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
