## Анализ эффектов: какие процедуры можно исполнять параллельно (lock-free)
## и какие являются проверяемо чистыми ({.pure.}).
##
## Правила намеренно консервативные (default-deny):
##  * параметры — scalar/enum или AtomicInt/AtomicBool, без var/ptr/string/
##    Slice/Seq/объектов; возврат — !scalar/void;
##  * запрещены аллокации, доступ через указатели, I/O, spawn/await,
##    косвенные вызовы, JSON, hash, panic;
##  * вызовы — только к безопасным процедурам (fixpoint) или в whitelist
##    атомарных C-функций; {.lockfree.} — доверенная метка, {.pure.} — strict.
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
                 hiCheckResultRegion, hiExtractOk}

type
  EffectInfo* = object
    lockfree*: HashSet[int]
    pure*: HashSet[int]
    reason*: Table[int, string]   # причина для чистой проверки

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

proc instrReason(ins: HirInstr; syms: seq[Symbol]; lockfreeMode: bool;
                 bad: Table[int, string]): string =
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
      if lockfreeMode and c.cname in LockfreeExternalCalls:
        return ""
      return "вызов внешней функции '" & c.cname & "'"
    if c.isLockfreeTrusted:
      if lockfreeMode:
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
             lockfreeMode: bool): EffectPass =
  var bad = initTable[int, string]()
  var changed = true
  while changed:
    changed = false
    for hp in hirs:
      let sid = hp.symId
      if bad.hasKey(sid):
        continue
      let sym = prog.syms[sid]
      if sym.isLockfreeTrusted:
        if lockfreeMode:
          continue
        bad[sid] = "помечена {.lockfree.}, а не проверяемо чистая"
        changed = true
        continue
      var why = signatureReason(sym)
      if why.len == 0:
        for ins in hp.instrs:
          why = instrReason(ins, prog.syms, lockfreeMode, bad)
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
  let lf = runPass(prog, hirs, true)
  let pu = runPass(prog, hirs, false)
  EffectInfo(lockfree: lf.good, pure: pu.good, reason: pu.reason)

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
