## Домены-пулы (этап 7): объявления `{.pool.}`/`{.poolsize.}`, маршрутизация
## `spawn` по пулам и правила пересечения доменов.
##
## Модуль отвечает на три вопроса:
##
##  1. какие пулы объявлены и какие id они получают (`main` = 0 всегда первый);
##  2. в каком пуле исполнится задача каждого `spawn`-сайта: явная прагма
##     процедуры → прагма модуля (только для тел задач этого модуля) →
##     наследование пула порождающей задачи;
##  3. какие сайты пересекают границу домена и допустимо ли это
##     (`E-POOL-XFER`), плюс запрет синхронного вызова чужого домена
##     (`E-POOL-CALL`).
##
## Домен задачи — свойство её калибра, а не места вызова: поэтому пул считается
## статически, а `-1` (наследование) разрешается рантаймом. Это делает
## «задача пула X в пуле Y» инвариантом рантайма, а не вероятностной гарантией.
##
## Правила пересечения доменов. В serial lane родитель и ребёнок одного домена
## не исполняются одновременно: ребёнок не начнётся, пока родитель не уступит
## (`await`). Между пулами это неверно — ребёнок стартует сразу в своём пуле.
## Поэтому буферные аргументы кросс-пулового `spawn` требуют чистого окна между
## `spawn` и `await` (иначе гонка, которой в serial lane не было) и
## непересекающихся регионов у сайтов, живущих одновременно. Всё, что не
## доказано, — ошибка компиляции: «остаться в serial» здесь невозможно, домен
## задан автором.
##
## Чтобы не ловить ложные срабатывания, домен вызывающего — не одно число, а
## множество достижимых доменов (`reachablePools`): процедура, вызываемая и из
## `main`, и из задачи домена `db`, потенциально живёт в обоих. Сайт считается
## кросс-пуловым, только если домен задачи не покрывает все достижимые домены
## вызывающего. Мёртвый код (недостижимый из `main`) правилами не проверяется:
## его всё равно вырежет pruneProgram.

import std/[tables, sets, strutils, algorithm]
import diag, types, symbols, sema, hir, isolation

const
  ## Пул не задан явно: задача остаётся в пуле порождающей задачи.
  PoolInherit* = -1
  ## Столько воркеров максимум можно раздать дополнительным пулам.
  ## Ограничение согласовано с CVN_MAX_WORKERS (64) в рантайме: main получает
  ## минимум одного воркера.
  MaxPoolWorkers* = 63

type
  PoolDecl* = object
    name*: string
    size*: int      ## 0 — auto (только main), у остальных 1..63
    file*: string
    line*: int

  PoolSiteInfo* = object
    procId*: int
    siteId*: int
    callee*: int
    fromPools*: seq[int] ## домены вызывающего (пусто — код недостижим)
    toPool*: int         ## домен задачи, -1 = наследуется
    buffers*: int
    cross*: bool

  PoolInfo* = object
    decls*: seq[PoolDecl]
    sites*: seq[PoolSiteInfo]
    ## Сколько проверенных сайтов пересекают границу домена (для --verbose).
    crossCount*: int
    ## Сколько кросс-пуловых сайтов передают буфер с непроверяемым
    ## провенансом: проверить владение нельзя, поэтому это предупреждение
    ## (--verbose), а не ошибка.
    warnCount*: int

proc moduleFile(prog: Program; modulePath: string): string =
  for m in prog.modules:
    if m.path == modulePath:
      return m.file
  ""

proc sitePos(prog: Program; hp: HirProc;
             ins: HirInstr): tuple[file: string, line, col: int] =
  ## `<файл>:<строка>` сайта: кодогенерация кладёт его в `ins.where` для
  ## `hiSpawn` и `hiCall`. Если позиции нет — берём объявление процедуры.
  if ins.where.len > 0:
    let i = ins.where.rfind(':')
    if i > 0:
      try:
        let line = parseInt(ins.where[i + 1 .. ^1])
        if line > 0:
          return (ins.where[0 ..< i], line, 1)
      except ValueError:
        discard
  let node = prog.syms[hp.symId].node
  let line = if node != nil: node.line else: 0
  let col = if node != nil: node.col else: 1
  (moduleFile(prog, prog.syms[hp.symId].modulePath), line, col)

proc mergeDecl(decls: var seq[PoolDecl]; name, file: string; line, size: int) =
  ## Объявление одного и того же пула в разных модулях допустимо, если
  ## размеры совпадают: иначе непонятно, какой размер исполнять.
  for d in decls:
    if d.name == name:
      if d.size != size:
        fail("E-POOL", file, line, 1,
             "пул '" & name & "' объявлен с разными размерами: " & $d.size &
               " (" & d.file & ":" & $d.line & ") и " & $size,
             "размер пула задаётся в одном месте; остальные модули " &
               "выбирают его прагмой процедуры")
      return
  decls.add PoolDecl(name: name, size: size, file: file, line: line)

proc reachablePools(prog: Program; hirs: seq[HirProc];
                    procPool: Table[int, int]): Table[int, HashSet[int]] =
  ## Домены, в которых процедура может исполняться: 0 у main, явный домен у
  ## помеченных процедур, у остальных — все домены вызывающих (для `spawn` —
  ## домен порождающей задачи). Fixpoint по графу вызовов и spawn-рёбер.
  result = initTable[int, HashSet[int]]()
  var callEdges = initTable[int, seq[int]]()
  var spawnEdges = initTable[int, seq[tuple[callee: int, base: int,
                                             count: int, imm: int64,
                                             litIdx: uint64]]]()
  for hp in hirs:
    for ins in hp.instrs:
      if ins.symId < 0:
        continue
      case ins.op
      of hiCall:
        callEdges.mgetOrPut(hp.symId, @[]).add ins.symId
      of hiSpawn:
        spawnEdges.mgetOrPut(hp.symId, @[]).add(
          (callee: ins.symId, base: ins.a, count: ins.b, imm: ins.imm,
           litIdx: ins.uimm))
      else:
        discard
  if not prog.entryMain.isNil:
    result[prog.entryMain.id] = toHashSet([0])
  var changed = true
  var rounds = 0
  while changed and rounds < 64:
    changed = false
    inc rounds
    for hp in hirs:
      if not result.hasKey(hp.symId):
        continue
      let pools = result[hp.symId]
      for callee in callEdges.getOrDefault(hp.symId, @[]):
        if not result.hasKey(callee):
          result[callee] = initHashSet[int]()
        for p in pools:
          if p notin result[callee]:
            result[callee].incl p
            changed = true
      for edge in spawnEdges.getOrDefault(hp.symId, @[]):
        let callee = edge.callee
        if not result.hasKey(callee):
          result[callee] = initHashSet[int]()
        if edge.imm != 0 and edge.count < 0:
          if edge.base notin result[callee]:
            result[callee].incl edge.base
            changed = true
        elif edge.imm != 0 and edge.count > 0:
          if edge.imm == 2 and edge.litIdx > 0'u64:
            let pid = edge.base + int(edge.litIdx - 1'u64)
            if pid notin result[callee]:
              result[callee].incl pid
              changed = true
          else:
            for k in 0 ..< edge.count:
              let pid = edge.base + k
              if pid notin result[callee]:
                result[callee].incl pid
                changed = true
        else:
          let own = procPool.getOrDefault(callee, PoolInherit)
          if own >= 0:
            if own notin result[callee]:
              result[callee].incl own
              changed = true
          else:
            for p in pools:
              if p notin result[callee]:
                result[callee].incl p
                changed = true

proc analyzePools*(prog: Program; hirs: seq[HirProc];
                   iso: IsolationInfo): PoolInfo =
  ## Заполняет prog.poolNames/poolSizes/procPool и возвращает разбор для
  ## `--dump-pools`/`--verbose`. Ошибки `E-POOL`/`E-POOL-XFER`/`E-POOL-CALL`
  ## печатаются здесь же: домен — заявление автора, и «понизить до serial»
  ## вместо ошибки нельзя.
  var modulePool = initTable[string, int]()
  # 1. Объявления: main неявный и всегда первый.
  result.decls.add PoolDecl(name: MainPoolName, size: 0,
                            file: prog.entry.file, line: 0)
  for m in prog.modules:
    if m.poolName.len == 0:
      continue
    let size = if m.poolSize > 0: m.poolSize else: 1
    mergeDecl(result.decls, m.poolName, m.file, m.poolLine, size)
  for d in prog.domainPools:
    let base = result.decls.len
    if d.symId >= 0 and d.symId < prog.syms.len:
      prog.syms[d.symId].poolBase = base
    if d.dynamic:
      continue
    for k in 0 ..< d.count:
      result.decls.add PoolDecl(name: d.name & "[" & $k & "]", size: d.size,
                                file: d.file, line: d.line)
  var idOf = initTable[string, int]()
  for i, d in result.decls:
    idOf[d.name] = i
  for m in prog.modules:
    if m.poolName.len > 0:
      modulePool[m.path] = idOf[m.poolName]
  var extraWorkers = 0
  for i, d in result.decls:
    if i > 0:
      extraWorkers += d.size
  if extraWorkers > MaxPoolWorkers:
    let d = result.decls[1]
    fail("E-POOL", d.file, d.line, 1,
         "суммарный размер дополнительных пулов " & $extraWorkers &
           " больше " & $MaxPoolWorkers,
         "каждый домен забирает своих воркеров из общего пула " &
           "(--fiber-workers)")

  # 2. Явные домены процедур: имя обязано быть объявлено, иначе опечатка
  #    молча создала бы новый домен.
  var explicitPool = initTable[int, int]()
  for sym in prog.procs:
    if sym.poolName.len == 0:
      continue
    if not idOf.hasKey(sym.poolName):
      let n = sym.node
      fail("E-POOL", moduleFile(prog, sym.modulePath), n.line, n.col,
           "неизвестный пул '" & sym.poolName & "' у процедуры '" &
             sym.name & "'",
           "пул объявляется прагмой модуля: {.pool: \"" & sym.poolName &
             "\".}")
    explicitPool[sym.id] = idOf[sym.poolName]

  # 3. Тела задач: явная прагма процедуры → домен модуля → наследование.
  var spawnTargets = initHashSet[int]()
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op == hiSpawn and ins.symId >= 0:
        spawnTargets.incl ins.symId
  prog.poolNames = @[]
  prog.poolSizes = @[]
  for d in result.decls:
    prog.poolNames.add d.name
    prog.poolSizes.add d.size
  prog.procPool = initTable[int, int]()
  for sym in prog.procs:
    if explicitPool.hasKey(sym.id):
      prog.procPool[sym.id] = explicitPool[sym.id]
    elif sym.id in spawnTargets and modulePool.hasKey(sym.modulePath):
      prog.procPool[sym.id] = modulePool[sym.modulePath]
    else:
      prog.procPool[sym.id] = PoolInherit
  let reach = reachablePools(prog, hirs, prog.procPool)
  prog.procReach = reach

  # 4. Сайты и правила пересечения доменов.
  var isoByKey = initTable[(int, int), SiteInfo]()
  for s in iso.sites:
    isoByKey[(s.procId, s.siteId)] = s
  for hp in hirs:
    let fromPools =
      if reach.hasKey(hp.symId): reach[hp.symId] else: initHashSet[int]()
    var fromList: seq[int]
    for p in fromPools:
      fromList.add p
    fromList.sort()
    for ins in hp.instrs:
      if ins.op != hiSpawn:
        continue
      var toPool = prog.procPool.getOrDefault(ins.symId, PoolInherit)
      if ins.imm != 0:
        toPool = ins.a
      var site = PoolSiteInfo(procId: hp.symId, siteId: ins.siteId,
                              callee: ins.symId, fromPools: fromList,
                              toPool: toPool)
      if isoByKey.hasKey((hp.symId, ins.siteId)):
        site.buffers = isoByKey[(hp.symId, ins.siteId)].buffers
      # Кросс-пуловой сайт: домен задачи не покрывает все домены вызывающего.
      if toPool >= 0:
        if fromList.len == 0:
          site.cross = true      # недостижимая процедура: не проверяем ниже
        else:
          for p in fromList:
            if ins.imm != 0:
              if ins.b < 0:
                if p != ins.a:
                  site.cross = true
              elif p < ins.a or p >= ins.a + ins.b:
                site.cross = true
            elif p != toPool:
              site.cross = true
      # Мёртвый код не диагностируем: его вырежет pruneProgram, а требовать
      # от него чистых окон значило бы ломать сборку из-за неиспользуемой
      # процедуры.
      if site.cross and fromList.len > 0:
        inc result.crossCount
        if site.buffers > 0:
          let isite = isoByKey.getOrDefault((hp.symId, ins.siteId))
          let pos = sitePos(prog, hp, ins)
          if isite.windowIssue.len > 0:
            fail("E-POOL-XFER", pos.file, pos.line, pos.col,
                 "задача домена '" & prog.poolNames[toPool] &
                   "' получает буфер, а родитель трогает его до await: " &
                   isite.windowIssue,
                 "домен исполняется параллельно с родителем: отдайте буфер " &
                   "(или его срез) и не трогайте до await")
          if isite.overlapsKnown:
            fail("E-POOL-XFER", pos.file, pos.line, pos.col,
                 "регионы буферных аргументов домена '" &
                   prog.poolNames[toPool] & "' пересекаются с другим сайтом",
                 "дети разных доменов живут одновременно: регионы должны " &
                   "быть дизъюнктны (делите буфер через sub())")
          if isite.knownBufs < site.buffers:
            # Результат вызова (recv/newSeq/...) проследить нельзя: владение
            # передаётся по контракту, а не по доказательству.
            inc result.warnCount
      result.sites.add site

  # 5. Синхронный вызов чужого домена — ошибка: он бы занял лейн вызывающего,
  #    то есть ровно то, что домен должен исключать. Деструкторы исключены:
  #    они исполняются там, где умирает значение. Проверяем только случаи с
  #    явно известным доменом вызывающего (явная прагма или main): домен
  #    наследуемой процедуры статически неизвестен, и запрет был бы
  #    произвольным.
  for hp in hirs:
    var callerPool = explicitPool.getOrDefault(hp.symId, PoolInherit)
    if not prog.entryMain.isNil and hp.symId == prog.entryMain.id:
      callerPool = 0
    if callerPool < 0:
      continue
    # Мёртвый код не диагностируем: его вырежет pruneProgram, и запрет в
    # неиспользуемой процедуре ломал бы сборку без причины.
    if not reach.hasKey(hp.symId):
      continue
    for ins in hp.instrs:
      if ins.op != hiCall or ins.symId < 0:
        continue
      let calleePool = explicitPool.getOrDefault(ins.symId, PoolInherit)
      if calleePool < 0 or calleePool == callerPool:
        continue
      let callee = prog.syms[ins.symId]
      if callee.destructor:
        continue
      let pos = sitePos(prog, hp, ins)
      fail("E-POOL-CALL", pos.file, pos.line, pos.col,
           "процедура '" & callee.name & "' принадлежит домену '" &
             prog.poolNames[calleePool] &
             "', а вызывается синхронно из домена '" &
             prog.poolNames[callerPool] & "'",
           "вызывайте её через spawn/await: синхронный вызов займёт лейн " &
             "вызывающего домена")

proc dumpPools*(prog: Program; info: PoolInfo): string =
  proc poolsText(info: PoolInfo; pools: seq[int]): string =
    var parts: seq[string]
    for p in pools:
      if p >= 0 and p < info.decls.len:
        parts.add("\"" & info.decls[p].name & "\"")
      else:
        parts.add("<dynamic:" & $p & ">")
    if parts.len == 0:
      return "<unreachable>"
    parts.join("|")

  result = "pools: count=" & $info.decls.len &
           ", cross-sites=" & $info.crossCount & "\n"
  for i, d in info.decls:
    result.add "  pool " & $i & " \"" & d.name & "\" size="
    if i == 0:
      result.add "auto"
    else:
      result.add $d.size
    if i > 0 and d.file.len > 0:
      result.add "  (" & d.file & ":" & $d.line & ")"
    result.add "\n"
  var procsByPool = initTable[int, seq[string]]()
  for sym in prog.procs:
    let p = prog.procPool.getOrDefault(sym.id, PoolInherit)
    if p >= 0:
      procsByPool.mgetOrPut(p, @[]).add sym.name
  for i in 0 ..< info.decls.len:
    if not procsByPool.hasKey(i):
      continue
    var names = procsByPool[i]
    names.sort()
    result.add "  domain " & $i & " \"" & info.decls[i].name & "\": " &
               names.join(", ") & "\n"
  for sym in prog.procs:
    if not prog.procReach.hasKey(sym.id):
      continue
    var ids: seq[int]
    for p in prog.procReach[sym.id]:
      ids.add p
    if ids.len == 0:
      continue
    ids.sort()
    var parts: seq[string]
    for p in ids:
      parts.add $p
    result.add "  reach " & sym.name & ": " & parts.join(",") & "\n"
  for s in info.sites:
    let pname = if s.procId >= 0 and s.procId < prog.syms.len:
                  prog.syms[s.procId].name
                else:
                  "?"
    let cname = if s.callee >= 0 and s.callee < prog.syms.len:
                  prog.syms[s.callee].name
                else:
                  "?"
    result.add "  site " & pname & "[" & $s.procId & "] #" & $s.siteId &
               " from " & poolsText(info, s.fromPools) & " -> " & cname & " pool="
    if s.toPool >= 0:
      if s.toPool < info.decls.len:
        result.add "\"" & info.decls[s.toPool].name & "\""
      else:
        var dynName = "<dynamic:" & $s.toPool & ">"
        for d in prog.domainPools:
          if d.dynamic and d.symId >= 0 and d.symId < prog.syms.len and
             prog.syms[d.symId].poolBase == s.toPool:
            dynName = d.name & "(dynamic)"
        result.add dynName
    else:
      result.add "<inherit>"
    if s.cross:
      result.add "  cross"
      if s.buffers > 0:
        result.add " buffers=" & $s.buffers
    result.add "\n"
  for d in prog.domainPools:
    if d.dynamic and d.symId >= 0 and d.symId < prog.syms.len:
      result.add "  dynamic " & d.name & ": base=" & $prog.syms[d.symId].poolBase &
                 " count=runtime (BENCH_DOMAINS/TOML/...) \n"
  result.add "  depth-counters: runtime per-domain atomic depth; " &
             "cvn_pool_depth(id), cvn_pool_depth_total(), cvn-stats pool_depth_total\n"
