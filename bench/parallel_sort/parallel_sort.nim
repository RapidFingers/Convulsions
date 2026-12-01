## Параллельная сортировка слиянием: реализация на Nim.
##
## Парная программа к parallel_sort.conv. Алгоритм, разбиение на задачи,
## генератор данных и контрольная сумма совпадают с Convulsions один в один,
## поэтому `sum` должен совпадать между языками при одинаковых N и depth.
##
## Параметры (окружение):
##   BENCH_N      — число элементов (по умолчанию 16777216)
##   BENCH_DEPTH  — глубина дерева задач (0 = последовательно, по умолчанию 4)
##
## Вывод — строки key=value: lang, n, depth, gen_us, sort_us, verify_us, sum,
## sorted=ok. Замеряется только фаза сортировки.
##
## Модель исполнения: фиксированный пул из countProcessors() потоков и барьеры
## между уровнями дерева (BSP). Работа та же, что у дерева spawn/await в
## Convulsions; отличается только планировщик — у Nim в 2.2 нет std/taskpool.
##
## Сборка:
##   nim c -d:release --checks:off --threads:on --opt:speed \
##     --passC:"-march=native" -o:build/parallel_sort_nim.exe parallel_sort.nim

import std/[monotimes, os, strutils, locks, typedthreads, cpuinfo, times]

type
  Buf = ptr UncheckedArray[int64]

  Job = object
    lo, mid, hi: int

  Barrier = object
    lock: Lock
    cond: Cond
    total: int
    waiting: int
    generation: int

  Arg = object
    dst, src: Buf
    jobs: ptr UncheckedArray[Job]
    phases: ptr UncheckedArray[int]   # phaseStart[p] .. phaseStart[p+1]
    nPhases: int
    bar: ptr Barrier
    id, nWorkers: int

const MaxWorkers = 64

# --- Барьер ----------------------------------------------------------------

proc initBarrier(bar: var Barrier, total: int) =
  initLock(bar.lock)
  initCond(bar.cond)
  bar.total = total
  bar.waiting = 0
  bar.generation = 0

proc waitBarrier(bar: var Barrier) =
  acquire(bar.lock)
  let gen = bar.generation
  inc bar.waiting
  if bar.waiting == bar.total:
    bar.waiting = 0
    inc bar.generation
    broadcast(bar.cond)
  else:
    while bar.generation == gen:
      wait(bar.cond, bar.lock)
  release(bar.lock)

# --- Данные: minstd LCG, только неотрицательные значения ---------------------

proc fillData(dst: Buf, n: int) =
  var state = 12345'i64
  for i in 0 ..< n:
    state = (state * 48271) mod 2147483647
    dst[i] = state

proc checksum(src: Buf, n: int): int64 =
  var h = 0'i64
  for i in 0 ..< n:
    h = (h * 1000003 + src[i]) mod 2147483647
  result = h

proc isSorted(src: Buf, n: int): bool =
  for i in 1 ..< n:
    if src[i - 1] > src[i]:
      return false
  result = true

# --- Сортировка слиянием ----------------------------------------------------

proc copyRange(dst, src: Buf, lo, hi: int) =
  for k in lo ..< hi:
    dst[k] = src[k]

proc mergeRuns(dst, src: Buf, lo, mid, hi: int) =
  var i = lo
  var j = mid
  var k = lo
  while i < mid and j < hi:
    if src[i] <= src[j]:
      dst[k] = src[i]
      inc i
    else:
      dst[k] = src[j]
      inc j
    inc k
  while i < mid:
    dst[k] = src[i]
    inc i
    inc k
  while j < hi:
    dst[k] = src[j]
    inc j
    inc k

## Bottom-up сортировка слиянием с ping-pong буферами в диапазоне [lo, hi).
## `scratch` — второй буфер того же размера; в конце результат лежит в `a`.
proc mergeSortInPlace(a, scratch: Buf, lo, hi: int) =
  let n = hi - lo
  var width = 1
  var srcIsA = true
  while width < n:
    var l = lo
    while l < hi:
      var mid = l + width
      if mid > hi:
        mid = hi
      var h = l + width * 2
      if h > hi:
        h = hi
      if mid < h:
        if srcIsA:
          mergeRuns(scratch, a, l, mid, h)
        else:
          mergeRuns(a, scratch, l, mid, h)
      elif l < h:
        # Непарный хвост уровня переносим как есть, иначе следующий уровень
        # прочитает устаревшие данные из второго буфера.
        if srcIsA:
          copyRange(scratch, a, l, h)
        else:
          copyRange(a, scratch, l, h)
      l = l + width * 2
    width = width * 2
    srcIsA = not srcIsA
  if not srcIsA:
    copyRange(a, scratch, lo, hi)

# --- Пул воркеров и уровни дерева -------------------------------------------

proc worker(arg: Arg) {.thread.} =
  let dst = arg.dst
  let src = arg.src
  waitBarrier(arg.bar[])
  for p in 0 ..< arg.nPhases:
    let s = arg.phases[p]
    let e = arg.phases[p + 1]
    var j = s + arg.id
    while j < e:
      let job = arg.jobs[j]
      if p == 0:
        # Лист: копируем src -> dst и сортируем dst, src служит scratch.
        copyRange(dst, src, job.lo, job.hi)
        mergeSortInPlace(dst, src, job.lo, job.hi)
      else:
        # Узел: сливаем две отсортированные половины dst через src и
        # возвращаем результат в dst (контракт как у msortNode).
        mergeRuns(src, dst, job.lo, job.mid, job.hi)
        copyRange(dst, src, job.lo, job.hi)
      j = j + arg.nWorkers
    waitBarrier(arg.bar[])

proc buildLevels(n, depth: int): seq[seq[(int, int)]] =
  ## levels[0] = корень, levels[depth] = листья; разбиение как в msortNode.
  result.add @[(0, n)]
  for _ in 0 ..< depth:
    var next: seq[(int, int)]
    for (lo, hi) in result[^1]:
      let mid = lo + (hi - lo) div 2
      next.add (lo, mid)
      next.add (mid, hi)
    result.add next

type
  Pool = object
    threads: array[MaxWorkers, Thread[Arg]]
    nWorkers: int
    nPhases: int
    bar: ptr Barrier
    jobsMem, phasesMem, barMem: pointer

## Готовит дерево задач и создаёт пул воркеров. Воркеры сразу упираются в
## стартовый барьер, поэтому создание потоков не попадает в замер сортировки.
proc poolStart(pool: var Pool, dst, src: Buf, n, depth: int) =
  let levels = buildLevels(n, depth)
  let nPhases = depth + 1

  var jobSeq: seq[Job]
  var phaseStart: seq[int]
  phaseStart.add 0
  # Фаза 0 — листья.
  for (lo, hi) in levels[^1]:
    jobSeq.add Job(lo: lo, mid: lo, hi: hi)
  phaseStart.add jobSeq.len
  # Далее — уровни от листьев к корню.
  var k = depth - 1
  while k >= 0:
    for (lo, hi) in levels[k]:
      let mid = lo + (hi - lo) div 2
      jobSeq.add Job(lo: lo, mid: mid, hi: hi)
    phaseStart.add jobSeq.len
    dec k

  pool.jobsMem = allocShared0(max(1, jobSeq.len) * sizeof(Job))
  pool.phasesMem = allocShared0((nPhases + 1) * sizeof(int))
  pool.barMem = allocShared0(sizeof(Barrier))
  let jobs = cast[ptr UncheckedArray[Job]](pool.jobsMem)
  let phases = cast[ptr UncheckedArray[int]](pool.phasesMem)
  pool.bar = cast[ptr Barrier](pool.barMem)
  pool.nPhases = nPhases

  for i in 0 ..< jobSeq.len:
    jobs[i] = jobSeq[i]
  for i in 0 ..< phaseStart.len:
    phases[i] = phaseStart[i]

  var nWorkers = countProcessors()
  if nWorkers < 1:
    nWorkers = 1
  if nWorkers > MaxWorkers:
    nWorkers = MaxWorkers
  pool.nWorkers = nWorkers
  pool.bar[].initBarrier(nWorkers + 1)

  let arg = Arg(dst: dst, src: src, jobs: jobs, phases: phases,
                nPhases: nPhases, bar: pool.bar, id: 0, nWorkers: nWorkers)
  for i in 0 ..< nWorkers:
    var a = arg
    a.id = i
    createThread(pool.threads[i], worker, a)

## Отпускает воркеров и ждёт завершения всех фаз. Вызывается внутри замера.
proc poolRun(pool: var Pool) =
  waitBarrier(pool.bar[])
  for _ in 0 ..< pool.nPhases:
    waitBarrier(pool.bar[])
  for i in 0 ..< pool.nWorkers:
    joinThread(pool.threads[i])

proc poolDestroy(pool: var Pool) =
  deallocShared(pool.jobsMem)
  deallocShared(pool.phasesMem)
  deallocShared(pool.barMem)

# --- main -------------------------------------------------------------------

proc envInt(name: string, def, minValue: int): int =
  let raw = getEnv(name)
  if raw.len == 0:
    return def
  try:
    let v = parseInt(raw)
    if v < minValue: def else: v
  except ValueError:
    def

proc emitNum(key: string, v: int64) =
  stdout.writeLine(key & $v)

proc main() =
  let n = envInt("BENCH_N", 16777216, 1)
  let depth = envInt("BENCH_DEPTH", 4, 0)

  let datBuf = cast[Buf](allocShared0(n * sizeof(int64)))
  let tmpBuf = cast[Buf](allocShared0(n * sizeof(int64)))
  defer:
    deallocShared(datBuf)
    deallocShared(tmpBuf)

  # Входные данные лежат в src (tmpBuf): контракт как у msortNode — читать src,
  # писать dst. Поэтому результат сортировки появляется в datBuf.
  var pool: Pool
  poolStart(pool, datBuf, tmpBuf, n, depth)
  defer: poolDestroy(pool)

  let g0 = getMonoTime()
  fillData(tmpBuf, n)
  let g1 = getMonoTime()

  let s0 = getMonoTime()
  poolRun(pool)
  let s1 = getMonoTime()

  let v0 = getMonoTime()
  let sum = checksum(datBuf, n)
  let ok = isSorted(datBuf, n)
  let v1 = getMonoTime()

  stdout.writeLine("lang=nim")
  emitNum("n=", int64(n))
  emitNum("depth=", int64(depth))
  emitNum("gen_us=", inMicroseconds(g1 - g0))
  emitNum("sort_us=", inMicroseconds(s1 - s0))
  emitNum("verify_us=", inMicroseconds(v1 - v0))
  emitNum("sum=", sum)
  if not ok:
    quit("sort failed: data is not sorted", 1)
  stdout.writeLine("sorted=ok")

main()
