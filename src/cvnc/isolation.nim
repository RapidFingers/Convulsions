## Изоляция аргументов spawn: провенанс регионов и линейные формы.
##
## Задача модуля — ответить на один вопрос: можно ли конкретный spawn-сайт
## исполнить в параллельной линии, не создав гонку через буферные параметры.
##
## Контекст (проверено по языку): переменных уровня модуля не существует,
## `var`/`let` вне процедуры — синтаксическая ошибка. Значит окружающего
## разделяемого состояния нет, и единственный способ коснуться чужой памяти —
## получить её через параметр. Поэтому безопасность сводится к двум условиям:
##
##  1. регионам, отданным детям, нельзя пересекаться между собой;
##  2. родитель не должен трогать эти регионы, пока дети не завершились.
##
## Условие 1 доказывается по провенансу: буфер, полученный как `sub(base, off,
## len)`, описывается тройкой (корень, смещение, длина), а смещения и длины —
## линейными формами над «атомами» (слотами, значение которых линейно не
## выражается). Пересечение проверяется как `offA + lenA <= offB` и требует,
## чтобы разность свелась к константе: `mid <= mid` доказуемо, `mid <= mid-1` нет.
##
## Условие 2 доказывается линейным проходом: между первым `hiSpawn` и последним
## `hiAwait` не должно быть вызовов и разыменований.
##
## Всё, что не доказано, остаётся в serial lane — это осознанный fail-closed:
## поведение программ, которые сегодня делят буферы между задачами, не меняется.

import std/[tables, sets, strutils]
import diag, types, symbols, sema, hir

type
  ArgKind* = enum
    akScalar, ## int/bool/float/char/rune/enum — копируется, алиасов нет
    akAtomic, ## AtomicInt/AtomicBool — синхронизация внутри
    akBuffer  ## object/string/ptr: может алиасить память вызывающего

  Aff* = object
    ## Линейная форма: konst + сумма coeff*atom.
    konst*: int64
    terms*: Table[int, int64]
    unknown*: bool ## арифметика не выразима линейно (деление, произведение...)

  ProvKind* = enum
    pvUnknown, pvRoot, pvPart, pvConst

  Prov* = object
    ## Регион буфера: корень + [off, off+len).
    ## pvRoot — регион совпадает с целым значением слота (параметр, выражение).
    ## pvPart — под-регион, полученный через sub(base, off, len).
    ## pvConst — строковый литерал: неизменяемая статика, гонки не бывает.
    ## pvUnknown — проследить не удалось, значит в параллель нельзя.
    kind*: ProvKind
    root*: int
    off*: Aff
    len*: Aff

  SiteInfo* = object
    procId*: int
    siteId*: int
    callee*: int
    parallel*: bool
    reason*: string ## пусто, если parallel
    detail*: string
    ## Сколько буферных аргументов у сайта: нужно кросс-пуловым правилам
    ## (src/cvnc/pools.nim) — передача регионов между доменами.
    buffers*: int
    ## Из них с проверяемым провенансом (параметр/sub/литерал) и с
    ## непроверяемым (результат вызова): для вторых правила доменов
    ## предупреждают, а не запрещают.
    knownBufs*: int
    ## Сайт участвует в пересечении регионов (набор `overlapping`).
    overlaps*: bool
    ## Пересечение именно проверяемых регионов: это ошибка и для доменов.
    overlapsKnown*: bool
    ## Окно именно этого сайта: между его `spawn` и его `await` (для
    ## отсоединённой задачи — до конца процедуры) родитель не обращается к
    ## регионам с проверяемым провенансом. Пусто, если окно чистое.
    windowIssue*: string

  IsolationInfo* = object
    parallelSites*: HashSet[(int, int)] ## (procSymId, spawn-siteId)
    sites*: seq[SiteInfo]
    bodySafe*: HashSet[int]

  Ctx = object
    prog: Program
    hp: HirProc
    aff: seq[Aff]
    prov: seq[Prov]

# ------------------------------------------------------------------ типы ---

proc isScalar(t: Type): bool =
  if t == nil:
    return false
  case t.kind
  of tyInt, tyIntN, tyFloat, tyBool, tyChar, tyRune, tyEnum:
    true
  of tyDistinct:
    isScalar(t.elem)
  else:
    false

proc isAtomicHandle(t: Type): bool =
  t != nil and t.kind == tyObject and
    (t.ownerModule.endsWith("core/atomic") or
     t.ownerModule.endsWith("core\\atomic")) and
    (t.name == "AtomicInt" or t.name == "AtomicBool")

proc argKind*(t: Type): ArgKind =
  if isScalar(t):
    akScalar
  elif isAtomicHandle(t):
    akAtomic
  else:
    akBuffer

# --------------------------------------------------------- линейные формы ---

proc atomAff*(slot: int): Aff =
  result.terms[slot] = 1

proc safeAdd(a, b: int64; ok: var bool): int64 =
  if (b > 0 and a > high(int64) - b) or (b < 0 and a < low(int64) - b):
    ok = false
    return 0
  a + b

proc atomOf(dst: int): Aff = atomAff(dst)

proc combineAff(a, b: Aff; signB: int64; dst: int): Aff =
  if a.unknown or b.unknown:
    return atomOf(dst)
  result = a
  var ok = true
  result.konst = safeAdd(a.konst, signB * b.konst, ok)
  if not ok:
    return atomOf(dst)
  for k, v in b.terms:
    var ok2 = true
    let delta = safeAdd(0, signB * v, ok2)
    if not ok2:
      return atomOf(dst)
    let old = result.terms.getOrDefault(k, 0)
    var ok3 = true
    let nv = safeAdd(old, delta, ok3)
    if not ok3:
      return atomOf(dst)
    if nv == 0:
      result.terms.del(k)
    else:
      result.terms[k] = nv

proc scaleAff(a: Aff; k: int64; dst: int): Aff =
  if a.unknown:
    return atomOf(dst)
  result.konst = a.konst * k
  for slot, v in a.terms:
    let nv = v * k
    if nv != 0:
      result.terms[slot] = nv

proc isProvable*(a: Aff): bool =
  ## Форма сведена к константе: все атомы сократились.
  not a.unknown and a.terms.len == 0

proc diffAff(a, b: Aff; dst: int): Aff = combineAff(a, b, -1, dst)

# --------------------------------------------------------------- провенанс ---

proc isSliceSub(prog: Program; symId: int): bool =
  ## `sub` из core/slice. Символ инстанцируется под каждый T, поэтому
  ## опознаём по имени и модулю, а не по id.
  if symId < 0 or symId >= prog.syms.len:
    return false
  let sym = prog.syms[symId]
  if sym == nil or sym.name != "sub":
    return false
  let mp = sym.modulePath.replace('\\', '/')
  mp.endsWith("core/slice")

proc wholeProv(slot: int): Prov = Prov(kind: pvRoot, root: slot)

# --------------------------------------------------------------------- HIR ---

proc buildAffs(prog: Program; hp: HirProc): seq[Aff] =
  let n = hp.slotTypes.len
  result = newSeq[Aff](n)
  var defCount = newSeq[int](n)
  for ins in hp.instrs:
    if ins.dst >= 0 and ins.dst < n:
      inc defCount[ins.dst]
  # Слот, у которого определение не единственное (идиома `mov dst=v5 a=...`
  # внутри цикла), линейно не прослеживается: значение loop-carried.
  for s in 0 ..< n:
    if defCount[s] != 1:
      result[s] = atomOf(s)
  for ins in hp.instrs:
    if ins.dst < 0 or ins.dst >= n or defCount[ins.dst] != 1:
      continue
    let d = ins.dst
    case ins.op
    of hiConstInt:
      result[d] = Aff(konst: ins.imm)
    of hiConstU64:
      var ok = true
      let v = safeAdd(0, cast[int64](ins.uimm), ok)
      result[d] = if ok: Aff(konst: v) else: atomOf(d)
    of hiMov, hiReinterpret:
      if ins.a >= 0 and ins.a < n:
        result[d] = result[ins.a]
      else:
        result[d] = atomOf(d)
    of hiBinary:
      let a = if ins.a >= 0 and ins.a < n: result[ins.a] else: Aff(unknown: true)
      let b = if ins.b >= 0 and ins.b < n: result[ins.b] else: Aff(unknown: true)
      if ins.text == "+":
        result[d] = combineAff(a, b, 1, d)
      elif ins.text == "-":
        result[d] = combineAff(a, b, -1, d)
      elif ins.text == "*":
        if a.isProvable and not b.unknown:
          result[d] = scaleAff(b, a.konst, d)
        elif b.isProvable and not a.unknown:
          result[d] = scaleAff(a, b.konst, d)
        else:
          result[d] = atomOf(d)
      else:
        result[d] = atomOf(d) # /, % и прочее — новый атом
    else:
      result[d] = atomOf(d)

proc buildProvs(prog: Program; hp: HirProc; affs: seq[Aff]): seq[Prov] =
  let n = hp.slotTypes.len
  result = newSeq[Prov](n)
  var defCount = newSeq[int](n)
  for ins in hp.instrs:
    if ins.dst >= 0 and ins.dst < n:
      inc defCount[ins.dst]
  for s in 0 ..< n:
    # Нет определения (параметр) или определений несколько — либо целый
    # регион, либо непрослеживаемое; помечаем как корень и уточняем ниже.
    result[s] = wholeProv(s)
  for ins in hp.instrs:
    if ins.dst < 0 or ins.dst >= n:
      continue
    let d = ins.dst
    if defCount[d] != 1:
      result[d] = Prov(kind: pvUnknown)
      continue
    case ins.op
    of hiMov, hiReinterpret:
      if ins.a >= 0 and ins.a < n:
        result[d] = result[ins.a]
      else:
        result[d] = Prov(kind: pvUnknown)
    of hiConstStr:
      # Строковый литерал — неизменяемая статика: ни гонки, ни владения.
      result[d] = Prov(kind: pvConst)
    of hiCall:
      if isSliceSub(prog, ins.symId) and ins.args.len == 3:
        let base = if ins.args[0] >= 0 and ins.args[0] < n:
                     result[ins.args[0]]
                   else:
                     Prov(kind: pvUnknown)
        if base.kind == pvUnknown:
          result[d] = Prov(kind: pvUnknown)
        else:
          let off = if ins.args[1] >= 0 and ins.args[1] < n:
                      affs[ins.args[1]]
                    else:
                      Aff(unknown: true)
          let len = if ins.args[2] >= 0 and ins.args[2] < n:
                      affs[ins.args[2]]
                    else:
                      Aff(unknown: true)
          if base.kind == pvRoot:
            result[d] = Prov(kind: pvPart, root: base.root, off: off, len: len)
          else:
            # sub от части: смещение складывается, корень сохраняется.
            result[d] = Prov(kind: pvPart, root: base.root,
                             off: combineAff(base.off, off, 1, d), len: len)
      else:
        # Любой другой вызов, вернувший буфер, не прослеживается.
        result[d] = Prov(kind: pvUnknown)
    else:
      result[d] = Prov(kind: pvUnknown)

# ---------------------------------------------------------------- проверки ---

proc disjoint(a, b: Prov): bool =
  ## Регионы не пересекаются, если один целиком до другого.
  ## Литерал — неизменяемая статика: гонки не бывает ни с чем.
  if a.kind == pvConst or b.kind == pvConst:
    return true
  if a.kind != pvPart and b.kind != pvPart:
    # Оба целые и с разными корнями — по контракту не пересекаются.
    return a.root != b.root
  if a.root != b.root:
    return true
  if a.kind == pvRoot and b.kind == pvRoot:
    return false # один и тот же корень, переданный дважды
  # Проверяем a перед b: offA + lenA <= offB.
  let aEnd = combineAff(a.off, a.len, 1, -1)
  let right = diffAff(aEnd, b.off, -2)
  if right.isProvable and right.konst <= 0:
    return true
  let bEnd = combineAff(b.off, b.len, 1, -1)
  let left = diffAff(bEnd, a.off, -3)
  if left.isProvable and left.konst <= 0:
    return true
  false

proc touchesRegion(op: HirOp): bool =
  ## Операции, которые могут коснуться памяти региона.
  op in {hiCall, hiCallPtr, hiPtrLoad, hiPtrStore, hiLoadPtr, hiStorePtr,
         hiPathGet, hiPathSet, hiPathAddr, hiPathDestroy, hiDestroy,
         hiObjInit, hiObjCreate, hiObjFree, hiJsonEncode, hiJsonDecode,
         hiJsonFree}

proc windowProblem(hp: HirProc): string =
  ## Родитель не должен трогать регионы, пока дети живы: между первым
  ## `hiSpawn` и последним `hiAwait` нет вызовов и разыменований.
  ## Возвращает описание первой мешающей операции ("" если окно чистое).
  var firstSpawn = -1
  var lastAwait = -1
  for i, ins in hp.instrs:
    if ins.op == hiSpawn and firstSpawn < 0:
      firstSpawn = i
    if ins.op == hiAwait:
      lastAwait = i
  if firstSpawn < 0:
    return ""
  let last = if lastAwait > firstSpawn: lastAwait else: hp.instrs.len - 1
  for i in firstSpawn .. last:
    if touchesRegion(hp.instrs[i].op):
      return "parent-touches-window: " & $hp.instrs[i].op & "@" & $i
  ""

# ------------------------------------------------------------------ анализ ---

type
  SpawnSite = object
    index: int
    siteId: int
    callee: int
    bufs: seq[Prov]
    argPos: seq[int]
    problem: string

proc resolveHandleRoot(movSrc: Table[int, int]; slot: int): int =
  ## Спуск по цепочке `mov` до слота, который создал значение: для `await`
  ## хендла это dst соответствующего `hiSpawn`.
  var cur = slot
  var guard = 0
  while cur >= 0 and guard < 16:
    if not movSrc.hasKey(cur):
      return cur
    cur = movSrc[cur]
    inc guard
  cur

proc slotIsRoot(provs: seq[Prov]; slot, root: int): bool =
  slot >= 0 and slot < provs.len and
    provs[slot].kind in {pvRoot, pvPart} and provs[slot].root == root

proc instrRefersRoot(provs: seq[Prov]; ins: HirInstr; root: int): bool =
  ## Обращается ли инструкция к региону с данным корнем. Для вызовов смотрим
  ## аргументы (буфер передаётся ими или через hiAddrSlot/hiPathAddr, которые
  ## тоже несут базовый слот), для остальных — операнды-слоты.
  case ins.op
  of hiSpawn, hiAwait, hiLabel, hiJmp, hiJmpIfFalse, hiRet, hiNop,
     hiConstInt, hiConstU64, hiConstWide:
    false
  else:
    if slotIsRoot(provs, ins.a, root) or slotIsRoot(provs, ins.b, root):
      return true
    for a in ins.args:
      if slotIsRoot(provs, a, root):
        return true
    false

proc siteWindows(hp: HirProc; sites: seq[SpawnSite];
                 provs: seq[Prov]): Table[int, string] =
  ## Окно каждого сайта отдельно: между его `spawn` и ожиданием его хендла
  ## (для отсоединённой задачи — до конца процедуры) родитель не обращается к
  ## регионам с проверяемым провенансом. Непроверяемые регионы (результаты
  ## вызовов) здесь не проверяются: для них правило пересечения доменов —
  ## предупреждение, а не запрет. Ключ — индекс инструкции `hiSpawn`.
  var movSrc = initTable[int, int]()
  for ins in hp.instrs:
    if ins.op == hiMov and ins.dst >= 0 and ins.a >= 0:
      movSrc[ins.dst] = ins.a
  var awaitAt = initTable[int, int]()
  for i, ins in hp.instrs:
    if ins.op == hiAwait and ins.a >= 0:
      awaitAt[resolveHandleRoot(movSrc, ins.a)] = i
  for s in sites:
    if s.index < 0 or s.index >= hp.instrs.len:
      continue
    let spawnIns = hp.instrs[s.index]
    var roots: seq[int]
    for pos in s.argPos:
      if pos < 0 or pos >= spawnIns.args.len:
        continue
      let slot = spawnIns.args[pos]
      if slot >= 0 and slot < provs.len and
         provs[slot].kind in {pvRoot, pvPart} and provs[slot].root notin roots:
        roots.add provs[slot].root
    if roots.len == 0:
      continue
    let spawnDst = spawnIns.dst
    let last = if spawnDst >= 0 and awaitAt.hasKey(spawnDst):
                 awaitAt[spawnDst] - 1
               else:
                 hp.instrs.len - 1
    var i = s.index + 1
    while i <= last and i < hp.instrs.len:
      for r in roots:
        if instrRefersRoot(provs, hp.instrs[i], r):
          result[s.index] = "parent-touches-window: " &
                            $hp.instrs[i].op & "@" & $i
          break
      if result.hasKey(s.index):
        break
      inc i

proc analyzeSpawnSites(prog: Program; hp: HirProc;
                       affs: seq[Aff]; provs: seq[Prov]): seq[SpawnSite] =
  let n = hp.slotTypes.len
  for idx, ins in hp.instrs:
    if ins.op != hiSpawn:
      continue
    var site = SpawnSite(index: idx, siteId: ins.siteId, callee: ins.symId)
    for k, a in ins.args:
      if a < 0 or a >= n:
        continue
      if argKind(hp.slotTypes[a]) == akBuffer:
        var p = provs[a]
        if p.kind == pvUnknown and site.problem.len == 0:
          site.problem = "unknown-region"
        site.bufs.add p
        site.argPos.add k
    result.add site

proc siteDetail(prog: Program; s: SpawnSite): string =
  var parts: seq[string]
  for i, p in s.bufs:
    case p.kind
    of pvRoot:
      parts.add "root#" & $p.root
    of pvPart:
      parts.add "root#" & $p.root & "[" & $p.off.konst & "+off," &
                $p.len.konst & "+len)"
    of pvUnknown:
      parts.add "unknown"
    of pvConst:
      parts.add "const"
  let name = if s.callee >= 0 and s.callee < prog.syms.len:
               prog.syms[s.callee].name
             else:
               "?"
  name & " args " & parts.join(" | ")

proc analyzeIsolation*(prog: Program; hirs: seq[HirProc];
                       bodySafe: HashSet[int];
                       bodyReasons: Table[int, string]): IsolationInfo =
  result.bodySafe = bodySafe
  for hp in hirs:
    let affs = buildAffs(prog, hp)
    let provs = buildProvs(prog, hp, affs)
    let sites = analyzeSpawnSites(prog, hp, affs, provs)
    if sites.len == 0:
      continue
    # Окно важно только там, где детям отдаётся память. Если буферных
    # аргументов нет (скаляры копируются, атомики синхронизированы), родитель
    # может трогать что угодно и когда угодно — пересекаться нечему.
    var hasBufs = false
    for site in sites:
      if site.bufs.len > 0:
        hasBufs = true
    let windowIssue = if hasBufs: windowProblem(hp) else: ""
    let perSiteWindows = if hasBufs: siteWindows(hp, sites, provs)
                         else: initTable[int, string]()

    # 1. Пересечение регионов: все пары сайтов и пары внутри сайта.
    #    overlapsKnown — пересечение именно проверяемых регионов: оно опасно и
    #    для доменов (дети живут одновременно), тогда как «неизвестный регион»
    #    для доменов остаётся предупреждением.
    var overlapping = initHashSet[int]()
    var overlappingKnown = initHashSet[int]()
    for i in 0 ..< sites.len:
      for j in 0 ..< sites.len:
        if j < i:
          continue
        for ai in 0 ..< sites[i].bufs.len:
          for aj in 0 ..< sites[j].bufs.len:
            if i == j and ai == aj:
              continue
            if i == j and aj < ai:
              continue
            if not disjoint(sites[i].bufs[ai], sites[j].bufs[aj]):
              overlapping.incl i
              overlapping.incl j
              let ka = sites[i].bufs[ai].kind in {pvRoot, pvPart}
              let kb = sites[j].bufs[aj].kind in {pvRoot, pvPart}
              if ka and kb:
                overlappingKnown.incl i
                overlappingKnown.incl j

    # 2. Вердикт по каждому сайту.
    for i, s in sites:
      var knownBufs = 0
      for p in s.bufs:
        if p.kind in {pvRoot, pvPart, pvConst}:
          inc knownBufs
      var info = SiteInfo(procId: hp.symId, siteId: s.siteId, callee: s.callee,
                          detail: siteDetail(prog, s),
                          buffers: s.bufs.len, knownBufs: knownBufs,
                          overlaps: i in overlapping,
                          overlapsKnown: i in overlappingKnown,
                          windowIssue: perSiteWindows.getOrDefault(s.index, ""))
      let trusted = s.callee >= 0 and s.callee < prog.syms.len and
                    prog.syms[s.callee] != nil and
                    prog.syms[s.callee].isLockfreeTrusted
      if trusted:
        info.parallel = true
      elif s.callee < 0 or s.callee >= prog.syms.len:
        info.reason = "callee-not-safe"
      elif s.callee notin bodySafe:
        info.reason = "callee-not-safe"
        if s.callee >= 0 and s.callee < prog.syms.len:
          info.reason.add ": " & prog.syms[s.callee].name & " — " &
                  bodyReasons.getOrDefault(s.callee, "тело не безопасно")
      elif s.problem.len > 0:
        info.reason = s.problem
      elif windowIssue.len > 0:
        info.reason = windowIssue
      elif i in overlapping:
        info.reason = "overlapping-regions"
      else:
        info.parallel = true
      if info.parallel:
        result.parallelSites.incl (hp.symId, s.siteId)
      result.sites.add info

# -------------------------------------------------------------------- dump ---

proc dumpIsolation*(prog: Program; info: IsolationInfo): string =
  result = "isolation: sites=" & $info.sites.len & "\n"
  for s in info.sites:
    let pname = if s.procId >= 0 and s.procId < prog.syms.len:
                  prog.syms[s.procId].name
                else:
                  "?"
    result.add "  " & pname & "[" & $s.procId & "] site=" & $s.siteId & " -> "
    if s.parallel:
      result.add "parallel"
    else:
      result.add "serial (" & s.reason & ")"
    result.add "  [" & s.detail & "]\n"

proc verifyParallelIntent*(prog: Program; info: IsolationInfo;
                           bodyReasons: Table[int, string]) =
  ## {.parallel.} — утверждение автора, а не разрешение: если анализ с ним не
  ## согласен, это ошибка компиляции с причиной.
  for sym in prog.procs:
    if not sym.wantsParallel or sym.external:
      continue
    if sym.id notin info.bodySafe:
      let n = sym.node
      let why = bodyReasons.getOrDefault(sym.id,
                                         "тело не безопасно для параллельного исполнения")
      fail("E-PARALLEL", sym.modulePath, n.line, n.col,
           "{.parallel.} процедура '" & sym.name & "' не может быть " &
             "параллельной: " & why,
           "уберите аллокацию, внешние вызовы и I/O из тела задачи")
      continue
    var bad: seq[string]
    for s in info.sites:
      if s.procId == sym.id and not s.parallel:
        bad.add "сайт " & $s.siteId & ": " & s.reason
    if bad.len > 0:
      let n = sym.node
      fail("E-PARALLEL", sym.modulePath, n.line, n.col,
           "{.parallel.} процедура '" & sym.name & "' порождает " &
             "неизолированные задачи: " & bad.join("; "),
           "аргументы-регионы должны быть доказанно непересекающимися: " &
             "передавайте под-срезы через sub()")
