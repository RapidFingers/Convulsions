## Модель потоков программы: прагма модуля {.threads: ...}.
##
## Значения продублированы в runtime/cvnrt.h (cvn_threads_mode) — числа
## обязаны совпадать, это проверяется в tester.

import std/strutils

type
  ThreadsMode* = enum
    tmFiber,     ## serial lane + parallel lock-free задачи (по умолчанию)
    tmTasks,     ## параллельные Task'и с ручной синхронизацией (будущее)
    tmThreads,   ## ручные ОС-потоки без фибер-планировщика (этап 2)
    tmOff        ## без потоков, прямой вызов main (будущее)

const ThreadsModeNames* = ["fiber", "tasks", "threads", "off"]

proc parseThreadsMode*(s: string): int =
  ## Индекс режима по имени или -1.
  let v = s.strip()
  for i, name in ThreadsModeNames:
    if v == name:
      return i
  return -1

proc threadsModeFromIndex*(i: int): ThreadsMode =
  ThreadsMode(i)

proc threadsModeName*(m: ThreadsMode): string =
  ThreadsModeNames[ord(m)]

proc threadsModeCName*(m: ThreadsMode): string =
  case m
  of tmFiber: "CVN_THREADS_FIBER"
  of tmTasks: "CVN_THREADS_TASKS"
  of tmThreads: "CVN_THREADS_OS"
  of tmOff: "CVN_THREADS_OFF"

proc threadsImplemented*(m: ThreadsMode): bool =
  ## Реализованы fiber и threads; tasks/off — будущее.
  m in {tmFiber, tmThreads}

proc threadsConflict*(modes: seq[ThreadsMode]): int =
  ## Индекс первого режима, отличающегося от modes[0], или -1.
  if modes.len == 0:
    return -1
  for i in 1 ..< modes.len:
    if modes[i] != modes[0]:
      return i
  return -1
