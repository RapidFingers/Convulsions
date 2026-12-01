## Стилизованный вывод cvn: ANSI SGR и режим виртуального терминала на Windows.
##
## Палитра повторяет современный терминал: зелёная стрелка-приглашение,
## циан/синий заголовки стадий, серые детали, жёлтые подсказки,
## зелёная галочка успеха и красный крест ошибки.
##
## Цвет включается только для интерактивного терминала. `NO_COLOR` выключает
## стилизацию, `CVN_COLOR=1`/`CLICOLOR_FORCE=1` — включают принудительно
## (например, для логов) и переопределяют `NO_COLOR`. В остальных случаях
## вывод остаётся чистым текстом.

import std/[os, strutils, terminal]

when defined(windows):
  import std/exitprocs
  import windows/winlean

  proc setConsoleOutputCP(cp: uint32): int32
    {.stdcall, dynlib: "kernel32", importc: "SetConsoleOutputCP", sideEffect.}

  proc getConsoleOutputCP(): uint32
    {.stdcall, dynlib: "kernel32", importc: "GetConsoleOutputCP", sideEffect.}

const
  esc* = "\x1b["

  reset* = "0m"
  bold* = "1m"
  dim* = "2m"
  red* = "31m"
  green* = "32m"
  yellow* = "33m"
  blue* = "34m"
  magenta* = "35m"
  cyan* = "36m"
  gray* = "90m"
  brightRed* = "91m"
  brightGreen* = "92m"
  brightYellow* = "93m"
  brightBlue* = "94m"
  brightCyan* = "96m"

  promptMark = "➜"
  okMark = "✓"
  failMark = "✗"
  infoMark = "ℹ"
  verboseMark = "·"

type
  Kind* = enum
    kPlain                      ## без префикса и без цвета
    kHeader                     ## заголовок сборки
    kStage                      ## стадия сборки
    kDetail                     ## результат стадии
    kVerbose                    ## подробность
    kInfo                       ## informational message
    kSuccess                    ## успешное завершение
    kFailure                    ## сообщение об ошибке этапа

var
  outColor = false
  errColor = false
  started = false

proc envFlag(name: string): bool =
  getEnv(name).toLowerAscii() in ["1", "true", "yes", "on"]

proc colorsFor(f: File): bool =
  if f == stderr: errColor else: outColor

when defined(windows):
  type VtState = tuple[isConsole, ready: bool]

  proc vtState(id: int32): VtState =
    ## Проверяет, является ли handle консолью, и включает VT.
    ## Не-консольный TTY (MSYS/pty) считается ANSI-совместимым.
    let h = getStdHandle(id)
    if h == INVALID_HANDLE_VALUE or h == 0:
      return (false, false)
    var mode: DWORD = 0
    if getConsoleMode(h, addr mode) == 0:
      return (false, false)
    if (mode and ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0:
      return (true, true)
    let wanted = mode or ENABLE_PROCESSED_OUTPUT or
                 ENABLE_VIRTUAL_TERMINAL_PROCESSING
    if setConsoleMode(h, wanted) != 0:
      return (true, true)
    (true, false)

proc init*() =
  ## Вызывается один раз в начале работы компилятора.
  if started:
    return
  started = true

  when defined(windows):
    var outVt: VtState = (false, false)
    var errVt: VtState = (false, false)
    # Кириллица и иконки в сообщениях должны отображаться корректно.
    let oldCp = getConsoleOutputCP()
    if setConsoleOutputCP(65001'u32) != 0 and oldCp != 0:
      addExitProc(proc() = discard setConsoleOutputCP(oldCp))
    outVt = vtState(STD_OUTPUT_HANDLE)
    errVt = vtState(STD_ERROR_HANDLE)

  let force = envFlag("CVN_COLOR") or envFlag("CLICOLOR_FORCE")
  if force:
    outColor = true
    errColor = true
    return
  if getEnv("NO_COLOR").len > 0 or getEnv("TERM") == "dumb":
    return

  when defined(windows):
    outColor = (if outVt.isConsole: outVt.ready else: isatty(stdout))
    errColor = (if errVt.isConsole: errVt.ready else: isatty(stderr))
  else:
    outColor = isatty(stdout)
    errColor = isatty(stderr)

proc paint*(text, codes: string; f: File = stderr): string =
  ## Оборачивает текст в ANSI SGR, если для потока включена стилизация.
  if not colorsFor(f) or codes.len == 0 or text.len == 0:
    return text
  var sgr = codes
  if not sgr.endsWith("m"):
    sgr.add 'm'
  result = esc & sgr & text & esc & reset

proc emit*(f: File; kind: Kind; text: string) =
  ## Выводит стилизованную строку. Без цвета — исходный текст без изменений,
  ## чтобы перенаправленный вывод оставался совместимым.
  if not colorsFor(f) or kind == kPlain:
    f.writeLine text
    return
  var mark, markCodes, textCodes: string
  case kind
  of kPlain:
    mark = ""
    markCodes = ""
    textCodes = ""
  of kHeader:
    mark = promptMark
    markCodes = brightGreen
    textCodes = bold & brightCyan
  of kStage:
    mark = promptMark
    markCodes = brightGreen
    textCodes = brightBlue
  of kDetail:
    mark = ""
    markCodes = ""
    textCodes = gray
  of kVerbose:
    mark = verboseMark
    markCodes = gray
    textCodes = gray
  of kInfo:
    mark = infoMark
    markCodes = blue
    textCodes = blue
  of kSuccess:
    mark = okMark
    markCodes = brightGreen
    textCodes = brightGreen
  of kFailure:
    mark = failMark
    markCodes = brightRed
    textCodes = brightRed
  if mark.len > 0:
    f.write paint(mark, markCodes, f) & " "
  f.writeLine paint(text, textCodes, f)
