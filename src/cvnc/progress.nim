## Прогресс компилятора: стадии, счётчики, тайминги. Весь вывод — stderr.
import std/[monotimes, strutils, times, json]
import options, style, journal

type
  Progress = object
    verbosity: Verbosity
    active: bool
    stageNo: int
    stageTotal: int
    totalStart: MonoTime
    stageStart: MonoTime
    currentTitle: string

var g: Progress

proc elapsedMs(since: MonoTime): float =
  float((getMonoTime() - since).inMilliseconds)

proc fmtTime(ms: float): string =
  formatFloat(ms / 1000.0, ffDecimal, 3) & "s"

proc enabled(): bool =
  g.active and g.verbosity != vQuiet

proc initProgress*(v: Verbosity; totalStages: int) =
  g = Progress(verbosity: v, active: true, stageNo: 0,
               stageTotal: totalStages, totalStart: getMonoTime(),
               stageStart: getMonoTime(), currentTitle: "")

proc quiet*(): bool =
  g.active and g.verbosity == vQuiet

proc header*(text: string) =
  if enabled():
    emit(stderr, kHeader, "cvn: " & text)

proc stage*(title: string) =
  g.currentTitle = title
  inc g.stageNo
  g.stageStart = getMonoTime()
  if enabled():
    emit(stderr, kStage, "cvn: [" & $g.stageNo & "/" & $g.stageTotal & "] " &
         title)

proc stageDone*(detail = ""; extra: seq[string] = @[]) =
  if g.active:
    journalEvent(%*{"event": "stage", "name": g.currentTitle,
                    "ms": int(elapsedMs(g.stageStart)), "detail": detail})
  if not enabled():
    return
  let t = fmtTime(elapsedMs(g.stageStart))
  if detail.len > 0:
    emit(stderr, kDetail, "cvn:       " & detail & " (" & t & ")")
  else:
    emit(stderr, kDetail, "cvn:       (" & t & ")")
  if g.verbosity == vVerbose:
    for e in extra:
      emit(stderr, kVerbose, "cvn:   " & e)

proc verbose*(msg: string) =
  if g.active and g.verbosity == vVerbose:
    emit(stderr, kVerbose, "cvn:   " & msg)

proc info*(msg: string) =
  if enabled():
    emit(stderr, kInfo, "cvn: " & msg)

proc success*(msg: string) =
  if enabled():
    emit(stderr, kSuccess, "cvn: " & msg & " (" &
         fmtTime(elapsedMs(g.totalStart)) & ")")

proc failStage*() =
  if g.active and g.currentTitle.len > 0:
    journalEvent(%*{"event": "stage-fail", "name": g.currentTitle,
                    "ms": int(elapsedMs(g.stageStart))})
    journalEvent(%*{"event": "done", "status": "fail"})
    journalClose()
  if enabled() and g.currentTitle.len > 0:
    emit(stderr, kFailure, "cvn: ошибка на этапе: " & g.currentTitle)
