## Анализ эффектов: какие процедуры можно исполнять параллельно (lock-free)
## и какие являются проверяемо чистыми ({.pure.}).
##
## Три независимых вердикта:
##
##  * `pure` — строгая проверяемая чистота ({.pure.}): только scalar/atomic
##    параметры и возврат, без аллокаций, указателей и spawn/await.
##  * `lockfree` — доверенная ({.lockfree.}) либо автоматически признанная
##    безопасной процедура со скалярными параметрами. Историческая метка
##    «можно в параллельную линию»; доверенная снимает все проверки.
##  * `bodySafe` — тело безопасно для параллельного исполнения. Это НЕ то же
##    самое, что «безопасно вызывать параллельно»: изоляцию аргументов
##    проверяет src/cvnc/isolation.nim на каждом spawn-сайте.
##
## Почему `bodySafe` слабее `pure`: в языке нет переменных уровня модуля
## (`var`/`let` вне процедуры — синтаксическая ошибка), поэтому окружающего
## разделяемого состояния не существует. Единственный способ коснуться чужой
## памяти — получить её через параметр. Значит доступ через указатели в
## параллельном теле разрешён: память приходит из аргументов, а пересечение
## регионов проверяется отдельно, по провенансу.
##
## Что `bodySafe` по-прежнему запрещает: аллокацию/освобождение (арены, fixed
## и stack-аллокаторы не потокобезопасны), JSON, косвенные вызовы, внешние
## вызовы кроме whitelist атомиков и вызовы impure-процедур. `spawn`/`await`
## разрешены — композиция задач, изоляция её детей проверяется отдельно.
import std/[tables, sets, strutils]
import diag, types, symbols, sema, hir

const LockfreeExternalCalls = [
  "cvn_atomic_int_load", "cvn_atomic_int_store", "cvn_atomic_int_add",
  "cvn_atomic_int_sub", "cvn_atomic_int_swap", "cvn_atomic_int_cas",
  "cvn_atomic_bool_load", "cvn_atomic_bool_store",
  "cvn_atomic_bool_swap", "cvn_atomic_bool_cas"]

const SafeOps = {hiLabel, hiJmp, hiJmpIfFalse, hiConstInt, hiConstU64,
                 hiConstWide, hiConstFloat, hiConstStr, hiMov, hiBinary,
                 hiStrEqual, hiUnary, hiRet, hiRetVal, hiRetErrFrom, hiConv,
                 hiStrLen, hiAssert, hiSizeof, hiAlignof, hiOffsetof,
                 hiIsNull, hiFail, hiResultErrCode, hiNop, hiCheckResult,
                 hiCheckResultRegion, hiExtractOk, hiReinterpret, hiExtractErr,
                 hiErrDetail, hiErrMessage, hiErrOrigin}

## Операции, допустимые в параллельном теле: доступ к памяти разрешён,
## разыменование указателя — тоже (он получен из аргумента).
# hiObjInit — инициализация ЛОКАЛЬНОГО значения (например, возвращаемый
# Slice), а не выделение из кучи: выделение — это hiObjCreate.
const BodyMemoryOps = {hiPathGet, hiPathSet, hiPathAddr, hiPathDestroy,
                       hiLoadPtr, hiStorePtr, hiPtrLoad, hiPtrStore,
                       hiPtrOffset, hiPtrCast, hiStrPtr, hiAddrSlot,
                       hiHash, hiObjInit}

type
  EffectMode* = enum
    emLockfree, ## доверенная/автоматическая метка «безопасно параллелить»
    emPure,     ## строгая проверяемая чистота
    emBody      ## тело безопасно для параллельного исполнения

  EffectInfo* = object
    lockfree*: HashSet[int]
    pure*: HashSet[int]
    bodySafe*: HashSet[int]
    reason*: Table[int, string]   # причина для чистой проверки
    bodyReason*: Table[int, string]

  EffectPass = object
    good: HashSet[int]
    reason: Table[int, string]

proc typeLabel(t: Type): string =
  if t == nil:
    return "<nil>"
  if t.name.len > 0:
    return t.name
  case t.kind
  of tyVoid: "void"
  of tyInt: "int"
  of tyBool: "bool"
  of tyChar: "char"
  of tyRune: "rune"
  of tyString: "string"
  of tyWString: "wstring"
  of tyPointer: "pointer"
  of tyPtr: "ptr"
  of tyObject: "object"
  of tyProc: "proc"
  of tyResult: "!" & typeLabel(t.elem)
  of tyTask: "Task"
  of tyError: "error"
  of tyErrorCode: "ErrorCode"
  of tyConcept: "concept"
  of tyIntN: "intN"
  of tyFloat: "float"
  of tyArray: "array"
  of tyDistinct: "distinct"
  of tyEnum: "enum"
  of tyUnknown: "unknown"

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
    (t.ownerModule == "core/atomic" or
     t.ownerModule.endsWith("/core/atomic") or
     t.ownerModule.endsWith("\\core\\atomic")) and
    (t.name == "AtomicInt" or t.name == "AtomicBool")

proc resultOk(t: Type): bool =
  if t == nil:
    return false
  if t.kind == tyVoid:
    return true
  if t.kind == tyResult:
    return t.elem != nil and (t.elem.kind == tyVoid or isScalar(t.elem))
  # Обычный scalar-возврат (внутренние helper-процедуры без !T).
  return isScalar(t)

proc signatureReason(sym: Symbol): string =
  let t = sym.typ
  if t == nil or t.kind != tyProc:
    return "не процедура"
  for i, p in t.params:
    if i < t.paramVars.len and t.paramVars[i]:
      return "var-параметр"
    if not (isScalar(p) or isAtomicHandle(p)):
      return "параметр типа '" & typeLabel(p) & "'"
  if not resultOk(t.ret):
    return "возврат типа '" & typeLabel(t.ret) & "'"
  return ""

proc bodySignatureReason(sym: Symbol): string =
  ## Для параллельного тела тип параметра не важен: буферы разрешены, их
  ## изоляция проверяется на spawn-сайтах. Важно лишь, что аргумент не
  ## передаётся по ссылке (провенанс адреса не отслеживается).
  let t = sym.typ
  if t == nil or t.kind != tyProc:
    return "не процедура"
  for i, p in t.params:
    if i < t.paramVars.len and t.paramVars[i]:
      return "var-параметр"
  return ""

proc pointerReason(ins: HirInstr): string =
  case ins.op
  of hiPathSet, hiPathAddr, hiPathDestroy, hiStorePtr, hiLoadPtr,
     hiPtrLoad, hiPtrStore, hiPtrOffset, hiPtrCast, hiStrPtr, hiAddrSlot:
    "доступ/запись через указатель"
  of hiDestroy, hiObjInit, hiObjCreate, hiObjFree:
    "аллокация/освобождение памяти"
  of hiJsonEncode, hiJsonDecode, hiJsonFree:
    "JSON/аллокация"
  of hiHash:
    "hash (чтение разделяемой памяти)"
  of hiSpawn, hiAwait:
    "spawn/await"
  of hiCallPtr, hiFuncRef:
    "косвенный вызов"
  else:
    ""

proc instrReason(ins: HirInstr; syms: seq[Symbol]; mode: EffectMode;
                 bad: Table[int, string]): string =
  if mode == emBody:
    if ins.op in SafeOps or ins.op in BodyMemoryOps:
      return ""
    if ins.op in {hiSpawn, hiAwait}:
      return "" # изоляция детей проверяется в isolation.nim
    if ins.op == hiCall:
      if ins.symId < 0:
        return ""
      let c = syms[ins.symId]
      if c.external:
        if c.cname in LockfreeExternalCalls:
          return ""
        return "вызов внешней функции '" & c.cname & "'"
      if c.isLockfreeTrusted or c.isPure:
        return ""
      if bad.hasKey(c.id):
        return "вызов impure '" & c.name & "'"
      return ""
    case ins.op
    of hiCallPtr, hiFuncRef:
      return "косвенный вызов"
    of hiDestroy, hiObjCreate, hiObjFree:
      return "аллокация/освобождение памяти"
    of hiJsonEncode, hiJsonDecode, hiJsonFree:
      return "JSON/аллокация"
    else:
      return "операция " & $ins.op
  # emLockfree / emPure: прежние правила.
  if ins.op in SafeOps:
    return ""
  if ins.op == hiPathGet:
    if ins.rootPtr:
      return "чтение через указатель"
    return ""
  if ins.op == hiCall:
    if ins.symId < 0:
      return ""
    let c = syms[ins.symId]
    if c.external:
      if mode == emLockfree and c.cname in LockfreeExternalCalls:
        return ""
      return "вызов внешней функции '" & c.cname & "'"
    if c.isLockfreeTrusted:
      if mode == emLockfree:
        return ""
      return "вызов {.lockfree.} '" & c.name & "' без {.pure.}"
    if bad.hasKey(c.id):
      return "вызов impure '" & c.name & "'"
    return ""
  let r = pointerReason(ins)
  if r.len > 0:
    return r
  return "операция " & $ins.op

proc runPass(prog: Program; hirs: seq[HirProc];
             mode: EffectMode): EffectPass =
  var bad = initTable[int, string]()
  var changed = true
  while changed:
    changed = false
    for hp in hirs:
      let sid = hp.symId
      if bad.hasKey(sid):
        continue
      let sym = prog.syms[sid]
      if mode in {emLockfree, emPure} and sym.isLockfreeTrusted:
        if mode == emLockfree:
          continue
        bad[sid] = "помечена {.lockfree.}, а не проверяемо чистая"
        changed = true
        continue
      var why = if mode == emBody: bodySignatureReason(sym)
                else: signatureReason(sym)
      if why.len == 0:
        for ins in hp.instrs:
          why = instrReason(ins, prog.syms, mode, bad)
          if why.len > 0:
            break
      if why.len > 0:
        bad[sid] = why
        changed = true
  var good = initHashSet[int]()
  for hp in hirs:
    if not bad.hasKey(hp.symId):
      good.incl hp.symId
  EffectPass(good: good, reason: bad)

proc analyzeEffects*(prog: Program; hirs: seq[HirProc]): EffectInfo =
  let lf = runPass(prog, hirs, emLockfree)
  let pu = runPass(prog, hirs, emPure)
  let bs = runPass(prog, hirs, emBody)
  EffectInfo(lockfree: lf.good, pure: pu.good, bodySafe: bs.good,
             reason: pu.reason, bodyReason: bs.reason)

proc verifyPure*(prog: Program; hirs: seq[HirProc]; info: EffectInfo) =
  var hasHir = initHashSet[int]()
  for hp in hirs:
    hasHir.incl hp.symId
  for sym in prog.procs:
    if not sym.isPure or sym.external:
      continue
    if not hasHir.contains(sym.id):
      # generic-шаблон без инстанциаций: проверяем хотя бы сигнатуру.
      let why = signatureReason(sym)
      if why.len > 0:
        let n = sym.node
        fail("E-PURE", sym.modulePath, n.line, n.col,
             "{.pure.} процедура '" & sym.name & "' не может быть чистой: " &
               why,
             "чистая функция принимает только scalar/atomic-параметры и " &
               "возвращает scalar")
      continue
    if not info.pure.contains(sym.id):
      let why = info.reason.getOrDefault(sym.id, "тело содержит эффекты")
      let n = sym.node
      fail("E-PURE", sym.modulePath, n.line, n.col,
           "{.pure.} процедура '" & sym.name & "' не чистая: " & why,
           "уберите эффект или объявите {.lockfree.} с внешней синхронизацией")
