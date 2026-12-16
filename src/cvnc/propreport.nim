## Отчёт о неявных точках выхода ошибки (Н8, этап 4).
##
## Сайты собираются sema (`Program.propSites`): auto-try в {.propagate.}-
## функции и `catch` без `else`. Драйвер фильтрует их по достижимым
## процедурам и печатает отчёт, если его запросили.

import std/strutils
import sema

proc kindText(site: PropSite): string =
  ## Пометка в скобках в конце строки отчёта.
  case site.kind
  of pkAutoTry: "auto-try"
  of pkCatchNoElse: "unhandled codes"
  of pkTryRedundant: "redundant try"
  of pkTryNested: "nested try"
  of pkTrySequence: "try sequence"
  of pkTryPropagate: "suggest-propagate"

proc siteDetail(site: PropSite): string =
  ## Что именно происходит в точке выхода.
  case site.kind
  of pkAutoTry:
    if site.isCall:
      "call " & site.callee & "() -> " & site.resultType
    else:
      site.callee & " -> " & site.resultType
  of pkCatchNoElse:
    "catch without else"
  of pkTryRedundant, pkTryNested, pkTrySequence:
    "explicit try"
  of pkTryPropagate:
    "no error handling"

proc plural(n: int; one, many: string): string =
  if n == 1: one else: many

proc renderPropReport*(sites: seq[PropSite]): string =
  ## Текстовый отчёт: заголовок + группировка по процедурам.
  ## Пустой набор не печатается (вызывающий проверяет len).
  var procs: seq[int]
  var byProc: seq[seq[PropSite]]
  for site in sites:
    var idx = -1
    for i, pid in procs:
      if pid == site.procSymId:
        idx = i
        break
    if idx < 0:
      procs.add site.procSymId
      byProc.add @[]
      idx = byProc.len - 1
    byProc[idx].add site
  result = "propagation report: " & $sites.len & " implicit " &
           plural(sites.len, "exit", "exits") & " in " & $procs.len & " " &
           plural(procs.len, "procedure", "procedures")
  for i, pid in procs:
    let first = byProc[i][0]
    result.add "\n  proc " & first.procName & " (" & first.procFile & ":" &
               $first.procLine & ")"
    for site in byProc[i]:
      result.add "\n    " & site.file & ":" & $site.line & ":" & $site.col &
                 "  " & siteDetail(site) & "  (" & kindText(site) & ")"

proc jsonStr(s: string): string =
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

proc renderPropReportJson*(sites: seq[PropSite]): string =
  ## JSON для редактора/CI: всегда объект `{"sites":[...]}` (в т.ч. пустой).
  result = "{\"sites\":["
  for i, site in sites:
    if i > 0:
      result.add ","
    result.add "{\"file\":\"" & jsonStr(site.file) & "\",\"line\":" &
               $site.line & ",\"col\":" & $site.col & ",\"proc\":\"" &
               jsonStr(site.procName) & "\",\"kind\":\"" &
               (if site.kind == pkAutoTry: "auto-try" else: "catch-no-else") &
               "\",\"callee\":\"" & jsonStr(site.callee) & "\",\"result\":\"" &
               jsonStr(site.resultType) & "\"}"
  result.add "]}"
