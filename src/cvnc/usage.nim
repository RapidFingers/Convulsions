## Отсечение неиспользуемых процедур и типов по графу вызовов.

import std/[tables, sets, algorithm]
import types, symbols, sema, hir

proc addType(t: Type; seen: var HashSet[string]; typesOut: var seq[Type]) =
  if t.isNil:
    return
  let k = typeKey(t)
  if k in seen:
    return
  seen.incl k
  typesOut.add t
  case t.kind
  of tyPtr, tyResult, tyTask:
    addType(t.elem, seen, typesOut)
  of tyArray:
    addType(t.elem, seen, typesOut)
    if t.arrayIndex != nil:
      addType(t.arrayIndex, seen, typesOut)
  of tyObject:
    for a in t.typeArgs:
      addType(a, seen, typesOut)
    for f in t.fields:
      addType(f.typ, seen, typesOut)
  of tyProc:
    for p in t.params:
      addType(p, seen, typesOut)
    addType(t.ret, seen, typesOut)
  else:
    discard

proc libRootIds*(prog: Program): seq[int] =
  ## Точки входа библиотеки (--lib): процедуры из таблицы экспортов входного
  ## модуля, включая реэкспортированные через `export from`/`export name`.
  ## ABI видит хост, поэтому корнями становятся именно они, а не `main`.
  if prog.entry.isNil:
    return
  var seen = initHashSet[int]()
  for sym in prog.entry.exports.values:
    if sym.kind != skProc or sym.isGeneric or sym.external:
      continue
    if sym.node.isNil or sym.node.body.isNil:
      continue
    if seen.contains(sym.id):
      continue
    seen.incl sym.id
    result.add sym.id
  result.sort()

proc pruneProgram*(prog: Program; hirs: seq[HirProc]): seq[HirProc] =
  ## Оставляет только процедуры, достижимые из main по hiCall/hiSpawn/hiFuncRef.
  var byId = initTable[int, HirProc]()
  for hp in hirs:
    byId[hp.symId] = hp

  var destructorFor = initTable[string, int]()
  for sym in prog.procs:
    if sym.destructor and sym.typ.params.len > 0:
      destructorFor[typeKey(sym.typ.params[0])] = sym.id

  var reachable = initHashSet[int]()
  var queue: seq[int]
  if not prog.entryMain.isNil:
    queue.add prog.entryMain.id
  elif prog.opts.lib:
    for id in libRootIds(prog):
      queue.add id

  var seenTypes = initHashSet[string]()
  var usedTypes: seq[Type]
  var changed = true
  while changed:
    changed = false
    while queue.len > 0:
      let id = queue.pop()
      if id in reachable or id notin byId:
        continue
      reachable.incl id
      for ins in byId[id].instrs:
        case ins.op
        of hiCall, hiSpawn, hiFuncRef:
          if ins.symId >= 0 and ins.symId notin reachable:
            queue.add ins.symId
        else:
          discard

    seenTypes = initHashSet[string]()
    usedTypes.setLen(0)
    for hp in hirs:
      if hp.symId in reachable:
        for t in hp.slotTypes:
          addType(t, seenTypes, usedTypes)
        addType(prog.syms[hp.symId].typ.ret, seenTypes, usedTypes)
        for ins in hp.instrs:
          addType(ins.typeRef, seenTypes, usedTypes)
          addType(ins.convType, seenTypes, usedTypes)

    # Деструкторы вызываются не через hiCall, а через typeRef.destructorCName.
    for key, id in destructorFor:
      if key in seenTypes and id in byId and id notin reachable:
        queue.add id
        changed = true

  # {.dynlib.}-процедуры внешние и не имеют HIR, но сгенерированные обёртки
  # используют их сигнатуры: типы параметров/возврата обязаны пережить prune.
  for sym in prog.procs:
    if sym.kind == skProc and sym.dynamic:
      addType(sym.typ, seenTypes, usedTypes)

  for hp in hirs:
    if hp.symId in reachable:
      result.add hp

  var objectTypes: seq[Type]
  for t in prog.objectTypes:
    if typeKey(t) in seenTypes:
      objectTypes.add t
  prog.objectTypes = objectTypes

  var procTypes: seq[Type]
  for t in prog.procTypes:
    if typeKey(t) in seenTypes:
      procTypes.add t
  prog.procTypes = procTypes

  var arrayTypes: seq[Type]
  for t in prog.arrayTypes:
    if typeKey(t) in seenTypes:
      arrayTypes.add t
  prog.arrayTypes = arrayTypes

  var jsonTypes: seq[Type]
  for t in prog.jsonTypes:
    if typeKey(t) in seenTypes:
      jsonTypes.add t
  prog.jsonTypes = jsonTypes

  var enumTypes: seq[Type]
  for t in prog.enumTypes:
    if typeKey(t) in seenTypes:
      enumTypes.add t
  prog.enumTypes = enumTypes

  # Строковые литералы: оставить только индексы, используемые reachable HIR.
  var usedIdx = initHashSet[int]()
  for hp in result:
    for ins in hp.instrs:
      if ins.op == hiConstStr and ins.strIdx >= 0:
        usedIdx.incl ins.strIdx
  var newIdx = initTable[int, int]()
  var newStrings: seq[string]
  for i, s in prog.strings:
    if i in usedIdx:
      newIdx[i] = newStrings.len
      newStrings.add s
  for i in 0 ..< result.len:
    for j in 0 ..< result[i].instrs.len:
      let ins = result[i].instrs[j]
      if ins.op == hiConstStr and ins.strIdx >= 0:
        if newIdx.hasKey(ins.strIdx):
          result[i].instrs[j].strIdx = newIdx[ins.strIdx]
  prog.strings = newStrings
