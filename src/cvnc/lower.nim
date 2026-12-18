## Понижение AST -> HIR: try, defer, builtin destroy/free, литералы.

import std/[tables, strutils]
import diag, ast, types, symbols, sema, hir, numlit, fmtparse

proc literalToFloatForLower(text: string; v: var float64): bool =
  try:
    v = parseFloat(text)
    true
  except ValueError:
    false

type
  Cleanup = object
    body: AstNode
    onError: bool

  RegionCtx = object
    ## Регион `try: ... catch:`: метка обработчика и слот с ошибкой.
    errLabel: int
    errSlot: int

  Lower = ref object
    prog: Program
    procSym: Symbol
    slots: seq[Type]
    symSlots: Table[int, int]
    instrs: seq[HirInstr]
    cleanups: seq[seq[Cleanup]]
    regions: seq[RegionCtx]
    errVoidT: Type
    labelSeq: int
    curFile: string
    spawnSeq: int
    breakLabels: seq[int]
    continueLabels: seq[int]
    # Контекст очистки (Н15): тело defer/errdefer понижается внутри цепочки,
    # и ошибочный выход из него не возвращает из функции, а завершает тело.
    inCleanup: bool
    cleanupFailLabel: int    ## метка конца текущего тела очистки
    cleanupErrSlot: int      ## слот cvn_error первой ошибки очистки
    cleanupOrigSlot: int     ## слот cvn_error исходной ошибки (-1 на успехе)
    cleanupCanFail: bool     ## были ли в цепочке ошибочные вызовы
    ## Стек ошибок текущего catch: errorDetail()/errorMessage()/errorOrigin()
    ## читают верхний слот (cvn_error).
    catchErrSlots: seq[int]

proc newErrVoidType(): Type =
  ## Тип `!void`: используется как слот ошибки региона.
  result = newType(tyResult)
  result.elem = newType(tyVoid, "void")

proc newSlot(l: Lower; t: Type): int =
  result = l.slots.len
  l.slots.add t

proc fieldTypeOf(t: Type; name: string): Type =
  if t != nil:
    for f in t.fields:
      if f.name == name:
        return f.typ
  nil

proc emit(l: Lower; ins: HirInstr) =
  l.instrs.add ins

proc newLabel(l: Lower): int =
  result = l.labelSeq
  inc l.labelSeq

proc withLabel(ins: HirInstr; label: int): HirInstr =
  result = ins
  result.label = label

proc lowerCleanupBody(l: Lower; body: AstNode)
proc emitCleanups(l: Lower; onError: bool; errSrc = -1)

proc emitCleanups(l: Lower; onError: bool; errSrc = -1) =
  ## Драйвер цепочки очисток (LIFO). Тело очистки понижается заново на
  ## каждом сайте выхода: внутри `try` заводятся метки, и вставка одних и тех
  ## же инструкций в несколько мест давала дубликаты меток в C.
  ##
  ## Ошибочный выход: исходная ошибка сохраняется до очисток и всегда
  ## побеждает; ошибка очистки репортится через cvn_cleanup_failed.
  ## Успешный выход: первая ошибка очистки становится результатом функции.
  let savedInCleanup = l.inCleanup
  let savedFailLabel = l.cleanupFailLabel
  let savedErrSlot = l.cleanupErrSlot
  let savedOrigSlot = l.cleanupOrigSlot
  let savedCanFail = l.cleanupCanFail
  l.inCleanup = false
  if onError:
    l.cleanupOrigSlot = l.newSlot(l.errVoidT)
    var ex = newInstr(hiExtractErr)
    ex.dst = l.cleanupOrigSlot
    ex.a = errSrc
    l.emit(ex)
  else:
    l.cleanupOrigSlot = -1
  l.cleanupErrSlot = l.newSlot(l.errVoidT)  # {0}: ошибки очисток ещё нет
  l.cleanupCanFail = false
  for i in countdown(l.cleanups.len - 1, 0):
    # LIFO по блокам defer, но инструкции внутри блока — в исходном порядке
    for k in countdown(l.cleanups[i].len - 1, 0):
      let c = l.cleanups[i][k]
      if c.onError and not onError:
        continue
      let endL = l.newLabel()
      let startIdx = l.instrs.len
      l.inCleanup = true
      l.cleanupFailLabel = endL
      l.lowerCleanupBody(c.body)
      l.inCleanup = false
      # Метка нужна, только если на неё прыгают: иначе -Wall -Wunused-label
      # (а драйвер собирает C с -Werror) ломает сборку.
      var used = false
      for k2 in startIdx ..< l.instrs.len:
        if l.instrs[k2].label == endL:
          used = true
      if used:
        l.emit(newInstr(hiLabel).withLabel(endL))
  if onError:
    var re = newInstr(hiRetErrFrom)
    re.a = l.cleanupOrigSlot
    l.emit(re)
  elif l.cleanupCanFail:
    # `hiCheckResult` прыгает на метку при ошибке (code != 0).
    let errL = l.newLabel()
    let afterL = l.newLabel()
    var chk = newInstr(hiCheckResult)
    chk.a = l.cleanupErrSlot
    chk.label = errL
    l.emit(chk)
    var j = newInstr(hiJmp)
    j.label = afterL
    l.emit(j)
    l.emit(newInstr(hiLabel).withLabel(errL))
    var re = newInstr(hiRetErrFrom)
    re.a = l.cleanupErrSlot
    l.emit(re)
    l.emit(newInstr(hiLabel).withLabel(afterL))
  l.inCleanup = savedInCleanup
  l.cleanupFailLabel = savedFailLabel
  l.cleanupErrSlot = savedErrSlot
  l.cleanupOrigSlot = savedOrigSlot
  l.cleanupCanFail = savedCanFail

proc emitPropagateError(l: Lower; src: int; where: string = "") =
  ## Единая точка «ошибка уходит из функции». Внутри тела очистки она не
  ## прерывает цепочку: ошибка запоминается, репортится и завершает только
  ## текущее тело; остальные очистки выполняет драйвер. where — сайт
  ## неявного propagate для кольца пути ошибки (--error-path).
  if l.inCleanup:
    let err = l.newSlot(l.errVoidT)
    var ex = newInstr(hiExtractErr)
    ex.dst = err
    ex.a = src
    l.emit(ex)
    var cf = newInstr(hiCleanupFail)
    cf.a = err
    cf.dst = l.cleanupErrSlot
    cf.b = l.cleanupOrigSlot
    cf.label = l.cleanupFailLabel
    cf.where = where
    l.emit(cf)
    l.cleanupCanFail = true
    return
  l.emitCleanups(true, src)
  var re = newInstr(hiRetErrFrom)
  re.a = src
  re.where = where
  l.emit(re)

proc internString(l: Lower; s: string): int =
  for i, x in l.prog.strings:
    if x == s:
      return i
  l.prog.strings.add s
  l.prog.strings.len - 1

proc internWString(l: Lower; units: seq[uint16]): int =
  for i, x in l.prog.wstrings:
    if x == units:
      return i
  l.prog.wstrings.add units
  l.prog.wstrings.len - 1

proc encodeUtf16Lit(l: Lower; s: string; n: AstNode): seq[uint16] =
  ## Строгий UTF-8 -> UTF-16BE-независимое представление code units.
  ## Невалидный вход — ошибка компиляции: литерал не должен молча
  ## превращаться в U+FFFD.
  var i = 0
  while i < s.len:
    let b0 = uint8(s[i])
    var cp: uint32
    var width: int
    if b0 < 0x80'u8:
      cp = uint32(b0)
      width = 1
    elif b0 >= 0xC2'u8 and b0 <= 0xDF'u8:
      if i + 1 >= s.len:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "незавершённая UTF-8 последовательность в литерале")
      let b1 = uint8(s[i + 1])
      if (b1 and 0xC0'u8) != 0x80'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "некорректная UTF-8 последовательность в литерале")
      cp = (uint32(b0 and 0x1F'u8) shl 6) or uint32(b1 and 0x3F'u8)
      width = 2
    elif b0 >= 0xE0'u8 and b0 <= 0xEF'u8:
      if i + 2 >= s.len:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "незавершённая UTF-8 последовательность в литерале")
      let b1 = uint8(s[i + 1])
      let b2 = uint8(s[i + 2])
      if (b1 and 0xC0'u8) != 0x80'u8 or (b2 and 0xC0'u8) != 0x80'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "некорректная UTF-8 последовательность в литерале")
      if b0 == 0xE0'u8 and b1 < 0xA0'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "overlong UTF-8 последовательность в литерале")
      if b0 == 0xED'u8 and b1 >= 0xA0'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "суррогат закодирован в UTF-8: недопустимый литерал")
      cp = (uint32(b0 and 0x0F'u8) shl 12) or
           (uint32(b1 and 0x3F'u8) shl 6) or uint32(b2 and 0x3F'u8)
      width = 3
    elif b0 >= 0xF0'u8 and b0 <= 0xF4'u8:
      if i + 3 >= s.len:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "незавершённая UTF-8 последовательность в литерале")
      let b1 = uint8(s[i + 1])
      let b2 = uint8(s[i + 2])
      let b3 = uint8(s[i + 3])
      if (b1 and 0xC0'u8) != 0x80'u8 or (b2 and 0xC0'u8) != 0x80'u8 or
         (b3 and 0xC0'u8) != 0x80'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "некорректная UTF-8 последовательность в литерале")
      if b0 == 0xF0'u8 and b1 < 0x90'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "overlong UTF-8 последовательность в литерале")
      if b0 == 0xF4'u8 and b1 > 0x8F'u8:
        fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
             "кодпоинт больше U+10FFFF в литерале")
      cp = (uint32(b0 and 0x07'u8) shl 18) or
           (uint32(b1 and 0x3F'u8) shl 12) or
           (uint32(b2 and 0x3F'u8) shl 6) or uint32(b3 and 0x3F'u8)
      width = 4
    else:
      fail("E-UTF16-LITERAL", l.curFile, n.line, n.col,
           "некорректный первый байт UTF-8 в литерале")
    if cp > 0xFFFF'u32:
      let v = cp - 0x10000'u32
      result.add uint16(0xD800'u32 or (v shr 10))
      result.add uint16(0xDC00'u32 or (v and 0x3FF'u32))
    else:
      result.add uint16(cp)
    i += width

proc isUnsignedConstType(t: Type): bool =
  let b = unwrapDistinct(t)
  if b == nil:
    return false
  case b.kind
  of tyChar, tyRune: true
  of tyIntN: not b.intSigned
  else: false

proc lowerExpr(l: Lower; n: AstNode): int

proc lowerConstValue(l: Lower; n: AstNode; t: Type): int =
  ## Compile-time константа инлайнится литералом в слоте типа использования.
  let sym = l.prog.syms[n.symId]
  result = l.newSlot(t)
  if sym.constKind == ckArray:
    # const-массив: элементы проанализированы в sema; собираем литерал массивом
    # (значения — те же выражения, что в объявлении).
    var argSlots: seq[int]
    let initNode = sym.node.init
    if initNode != nil and initNode.kind == nkArrayLit:
      for e in initNode.elems:
        argSlots.add l.lowerExpr(e)
    var ins = newInstr(hiArrayLit)
    ins.dst = result
    ins.typeRef = sym.typ
    ins.args = argSlots
    l.emit(ins)
    return
  var ins = newInstr(hiConstInt)
  case sym.constKind
  of ckInt:
    if isUnsignedConstType(t):
      ins = newInstr(hiConstU64)
      ins.uimm = sym.constUInt
    else:
      ins = newInstr(hiConstInt)
      ins.imm = sym.constInt
  of ckFloat:
    ins = newInstr(hiConstFloat)
    ins.fimm = sym.constFloat
  of ckString:
    ins = newInstr(hiConstStr)
    ins.strIdx = l.internString(sym.constStr)
  of ckBool:
    ins = newInstr(hiConstInt)
    ins.imm = (if sym.constBool: 1 else: 0)
  of ckArray:
    discard # обработано выше; ветка нужна для полноты case
  ins.dst = result
  l.emit(ins)

proc lowerStmt(l: Lower; n: AstNode)
proc lowerCatchAction(l: Lower; action: AstNode; src: int; dst: int;
                      endL: int)
proc lowerRegion(l: Lower; n: AstNode): int
proc lowerPath(l: Lower; n: AstNode): tuple[slot: int, rootPtr: bool,
                                            path: seq[string]]
proc lowerAddr(l: Lower; n: AstNode): int
proc lowerElemAddr(l: Lower; n: AstNode): int

proc lowerPath(l: Lower; n: AstNode): tuple[slot: int, rootPtr: bool,
                                            path: seq[string]] =
  case n.kind
  of nkIdent:
    let sym = l.prog.syms[n.symId]
    let slot = l.symSlots[n.symId]
    var rootPtr = sym.byRef
    if l.slots[slot].kind == tyPtr:
      rootPtr = true
    (slot, rootPtr, newSeq[string]())
  of nkDeref:
    (l.lowerExpr(n.derefObj), true, newSeq[string]())
  of nkField:
    if n.obj.typ != nil and n.obj.typ.kind == tyPtr:
      (l.lowerExpr(n.obj), true, @[n.fieldName])
    elif n.obj.kind == nkIndex:
      # Поле элемента массива: указатель на элемент + путь по полю.
      (l.lowerElemAddr(n.obj), true, @[n.fieldName])
    else:
      var r = l.lowerPath(n.obj)
      r.path.add n.fieldName
      r
  else:
    fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
         "выражение не является lvalue: " & $n.kind)

proc lowerAddr(l: Lower; n: AstNode): int =
  ## Типизированный указатель на lvalue (база индексации массива).
  case n.kind
  of nkIdent:
    let sym = l.prog.syms[n.symId]
    if sym.kind == skConst:
      let v = l.lowerExpr(n)
      result = l.newSlot(ptrTo(n.typ))
      var ad = newInstr(hiAddrSlot)
      ad.dst = result
      ad.a = v
      ad.typeRef = ptrTo(n.typ)
      l.emit(ad)
      return
    if sym.byRef:
      return l.symSlots[n.symId]
    if not l.symSlots.hasKey(n.symId):
      fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
           "нет слота для символа")
    result = l.newSlot(ptrTo(n.typ))
    var ad = newInstr(hiAddrSlot)
    ad.dst = result
    ad.a = l.symSlots[n.symId]
    ad.typeRef = ptrTo(n.typ)
    l.emit(ad)
  of nkField:
    let r = l.lowerPath(n)
    result = l.newSlot(ptrTo(n.typ))
    var ad = newInstr(hiPathAddr)
    ad.dst = result
    ad.a = r.slot
    ad.rootPtr = r.rootPtr
    ad.path = r.path
    l.emit(ad)
  of nkDeref:
    result = l.lowerExpr(n.derefObj)
  of nkIndex:
    result = l.lowerElemAddr(n)
  else:
    let v = l.lowerExpr(n)
    result = l.newSlot(ptrTo(n.typ))
    var ad = newInstr(hiAddrSlot)
    ad.dst = result
    ad.a = v
    ad.typeRef = ptrTo(n.typ)
    l.emit(ad)

proc lowerElemAddr(l: Lower; n: AstNode): int =
  ## Указатель на `n.indexObj[n.indexExpr]` (элемент массива).
  let arrType = n.indexObj.typ
  let elemType =
    if arrType != nil and arrType.kind == tyArray: arrType.elem
    else: n.typ
  let base = l.lowerAddr(n.indexObj)
  let idx = l.lowerExpr(n.indexExpr)
  result = l.newSlot(ptrTo(elemType))
  var ins = newInstr(hiElemAddr)
  ins.dst = result
  ins.a = base
  ins.b = idx
  ins.typeRef = elemType
  l.emit(ins)

proc isValueExprKind(k: NodeKind): bool =
  k in {nkIdent, nkIntLit, nkFloatLit, nkStrLit, nkCharLit, nkBoolLit, nkCall, nkField,
        nkUnary, nkBinary, nkTry, nkTryBlock, nkCatch, nkAwait, nkSpawn,
        nkDeref, nkArrayLit, nkIndex, nkCast, nkAddr}

proc lowerTrySlot(l: Lower; src: int; okType: Type; where: string = ""): int =
  if l.regions.len > 0:
    # Внутри региона `try: ... catch:` ошибка уходит не из процедуры,
    # а на метку обработчика.
    let ctx = l.regions[^1]
    var chk = newInstr(hiCheckResultRegion)
    chk.a = src
    chk.dst = ctx.errSlot
    chk.label = ctx.errLabel
    l.emit(chk)
    var dst = -1
    if okType.kind != tyVoid:
      dst = l.newSlot(okType)
      var ext = newInstr(hiExtractOk)
      ext.dst = dst
      ext.a = src
      l.emit(ext)
    return dst
  let errL = l.newLabel()
  let contL = l.newLabel()
  var chk = newInstr(hiCheckResult)
  chk.a = src
  chk.label = errL
  l.emit(chk)
  var dst = -1
  if okType.kind != tyVoid:
    dst = l.newSlot(okType)
    var ext = newInstr(hiExtractOk)
    ext.dst = dst
    ext.a = src
    l.emit(ext)
  var j = newInstr(hiJmp)
  j.label = contL
  l.emit(j)
  l.emit(newInstr(hiLabel).withLabel(errL))
  l.emitPropagateError(src, where)
  l.emit(newInstr(hiLabel).withLabel(contL))
  result = dst

proc lowerReinterpretTo(l: Lower; src: int; target: Type): int =
  ## Побитовая реинтерпретация значения в слот целевого типа (cast и
  ## сравнение proc-значения с указателем).
  result = l.newSlot(target)
  var ins = newInstr(hiReinterpret)
  ins.dst = result
  ins.a = src
  l.emit(ins)

proc lowerExprRaw(l: Lower; n: AstNode): int =
  case n.kind
  of nkIntLit:
    result = l.newSlot(n.typ)
    let base = unwrapDistinct(n.typ)
    let text = if n.intText.len > 0: n.intText else: $n.intVal
    if base.kind == tyFloat:
      var ins = newInstr(hiConstFloat)
      ins.dst = result
      var fv: float64
      discard literalToFloatForLower(text, fv)
      ins.fimm = fv
      l.emit(ins)
    else:
      var bits = 64
      var signed = true
      case base.kind
      of tyInt: bits = 64; signed = true
      of tyChar: bits = 8; signed = false
      of tyRune: bits = 32; signed = false
      of tyIntN: bits = base.intBits; signed = base.intSigned
      else: bits = 64; signed = true
      var hi, lo: uint64
      discard parseU128(text, hi, lo)
      if bits == 128:
        var ins = newInstr(hiConstWide)
        ins.dst = result
        ins.wideLow = lo
        ins.wideHigh = hi
        ins.wideSigned = signed
        l.emit(ins)
      elif hi == 0 and lo <= uint64(high(int64)):
        var ins = newInstr(hiConstInt)
        ins.dst = result
        ins.imm = int64(lo)
        l.emit(ins)
      else:
        var ins = newInstr(hiConstU64)
        ins.dst = result
        ins.uimm = lo
        l.emit(ins)
  of nkFloatLit:
    result = l.newSlot(n.typ)
    var ins = newInstr(hiConstFloat)
    ins.dst = result
    ins.fimm = n.floatVal
    l.emit(ins)
  of nkCharLit:
    result = l.newSlot(n.typ)
    var ins = newInstr(hiConstInt)
    ins.dst = result
    ins.imm = int64(n.charVal)
    l.emit(ins)
  of nkBoolLit:
    result = l.newSlot(n.typ)
    var ins = newInstr(hiConstInt)
    ins.dst = result
    ins.imm = (if n.boolVal: 1 else: 0)
    l.emit(ins)
  of nkStrLit:
    result = l.newSlot(n.typ)
    if n.typ != nil and n.typ.kind == tyWString:
      var ins = newInstr(hiConstWStr)
      ins.dst = result
      ins.strIdx = l.internWString(l.encodeUtf16Lit(n.strVal, n))
      l.emit(ins)
    else:
      var ins = newInstr(hiConstStr)
      ins.dst = result
      ins.strIdx = l.internString(n.strVal)
      l.emit(ins)
  of nkIdent:
    let sym0 = l.prog.syms[n.symId]
    if sym0.kind == skConst:
      return l.lowerConstValue(n, n.typ)
    if sym0.kind == skProc:
      result = l.newSlot(n.typ)
      var ins = newInstr(hiFuncRef)
      ins.dst = result
      ins.symId = n.symId
      l.emit(ins)
      return
    if not l.symSlots.hasKey(n.symId):
      fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
           "нет слота для символа")
    let sym = l.prog.syms[n.symId]
    if sym.byRef:
      result = l.newSlot(sym.typ)
      var ins = newInstr(hiLoadPtr)
      ins.dst = result
      ins.a = l.symSlots[n.symId]
      l.emit(ins)
    else:
      result = l.symSlots[n.symId]
  of nkField:
    if n.fieldName == "len" and n.obj != nil and n.obj.kind == nkIdent and
       n.obj.symId >= 0 and n.obj.symId < l.prog.syms.len and
       l.prog.syms[n.obj.symId].isPool:
      let ps = l.prog.syms[n.obj.symId]
      result = l.newSlot(n.typ)
      if ps.poolDynamic:
        var ins = newInstr(hiPoolCount)
        ins.dst = result
        ins.symId = ps.id
        ins.imm = int64(ps.poolBase)
        l.emit(ins)
      else:
        var ins = newInstr(hiConstInt)
        ins.dst = result
        ins.imm = int64(ps.poolCount)
        l.emit(ins)
      return
    if n.typ != nil and n.typ.kind == tyErrorCode:
      # `error.X` — константа ErrorCode: код уже вычислен sema.
      result = l.newSlot(n.typ)
      var ins = newInstr(hiConstInt)
      ins.dst = result
      ins.imm = int64(n.errorCode)
      l.emit(ins)
      return
    if n.symId >= 0 and n.symId < l.prog.syms.len and
       l.prog.syms[n.symId].kind == skConst:
      return l.lowerConstValue(n, n.typ)
    if n.qualified and n.symId >= 0 and n.symId < l.prog.syms.len and
       l.prog.syms[n.symId].kind == skProc:
      result = l.newSlot(n.typ)
      var fr = newInstr(hiFuncRef)
      fr.dst = result
      fr.symId = n.symId
      l.emit(fr)
      return
    if n.obj.typ != nil and n.obj.typ.kind == tyArray and
       n.fieldName == "len":
      result = l.newSlot(n.typ)
      var ins = newInstr(hiConstInt)
      ins.dst = result
      ins.imm = int64(n.obj.typ.arrayLen)
      l.emit(ins)
      return
    if n.typ != nil and n.typ.kind == tyArray:
      # Значение массива-поля: присваивать массивы в C нельзя, поэтому копия
      # делается по адресу (struct-обёртка копируется целиком).
      let r = l.lowerPath(n)
      let p = l.newSlot(ptrTo(n.typ))
      var ad = newInstr(hiPathAddr)
      ad.dst = p
      ad.a = r.slot
      ad.rootPtr = r.rootPtr
      ad.path = r.path
      l.emit(ad)
      result = l.newSlot(n.typ)
      var ld = newInstr(hiLoadPtr)
      ld.dst = result
      ld.a = p
      l.emit(ld)
      return
    if n.obj.typ != nil and n.obj.typ.kind in {tyString, tyWString} and
       n.fieldName == "len":
      let a = l.lowerExpr(n.obj)
      result = l.newSlot(n.typ)
      var ins = newInstr(hiStrLen)
      ins.dst = result
      ins.a = a
      l.emit(ins)
    else:
      let r = l.lowerPath(n)
      result = l.newSlot(n.typ)
      var ins = newInstr(hiPathGet)
      ins.dst = result
      ins.a = r.slot
      ins.rootPtr = r.rootPtr
      ins.path = r.path
      l.emit(ins)
  of nkDeref:
    let p = l.lowerExpr(n.derefObj)
    result = l.newSlot(n.typ)
    var ins = newInstr(hiLoadPtr)
    ins.dst = result
    ins.a = p
    l.emit(ins)
  of nkIndex:
    let p = l.lowerElemAddr(n)
    result = l.newSlot(n.typ)
    var ins = newInstr(hiLoadPtr)
    ins.dst = result
    ins.a = p
    l.emit(ins)
  of nkArrayLit:
    result = l.newSlot(n.typ)
    var argSlots: seq[int]
    for e in n.elems:
      argSlots.add l.lowerExpr(e)
    var ins = newInstr(hiArrayLit)
    ins.dst = result
    ins.typeRef = n.typ
    ins.args = argSlots
    l.emit(ins)
  of nkArrayType:
    fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
         "тип массива в позиции значения")
  of nkCast:
    let a = l.lowerExpr(n.castOperand)
    result = l.lowerReinterpretTo(a, n.typ)
  of nkAddr:
    # sema пропускает только lvalue: lowerAddr выдаёт типизированный ptr T
    # (hiAddrSlot / hiPathAddr / hiElemAddr уже поддержаны в cgen).
    result = l.lowerAddr(n.addrOperand)
  of nkSpawn:
    let call = n.spawnCall
    var argSlots: seq[int]
    for a in call.args:
      argSlots.add l.lowerExpr(a)
    result = l.newSlot(n.typ)
    var ins = newInstr(hiSpawn)
    ins.dst = result
    ins.symId = call.symId
    ins.args = argSlots
    ins.typeRef = n.typeRef
    ins.siteId = l.spawnSeq
    # Позиция сайта: нужна кросс-пуловым правилам (E-POOL-XFER) и метке spawn
    # в теле задачи для watchdog.
    ins.where = l.curFile & ":" & $n.line
    if n.domainExpr != nil and n.poolSym >= 0 and n.poolSym < l.prog.syms.len:
      let ps = l.prog.syms[n.poolSym]
      ins.a = ps.poolBase
      ins.b = (if ps.poolDynamic: -1 else: ps.poolCount)
      if n.poolMode == "index":
        var idxNode = n.domainExpr
        if idxNode.kind == nkIndex:
          idxNode = idxNode.indexExpr
        let idxSlot = l.lowerExpr(idxNode)
        ins.c = idxSlot
        ins.imm = 2
        if idxNode.kind == nkIntLit and idxNode.intVal >= 0:
          ins.uimm = uint64(idxNode.intVal) + 1'u64
      else:
        ins.imm = 1
    inc l.spawnSeq
    l.emit(ins)
  of nkAwait:
    let a = l.lowerExpr(n.awaitTask)
    result = l.newSlot(n.typ)
    var ins = newInstr(hiAwait)
    ins.dst = result
    ins.a = a
    ins.typeRef = n.typeRef
    l.emit(ins)
  of nkUnary:
    let a = l.lowerExpr(n.a)
    result = l.newSlot(n.typ)
    var ins = newInstr(hiUnary)
    ins.dst = result
    ins.a = a
    ins.symId = -1
    ins.args = @[]
    ins.imm = 0
    case n.op
    of "not": ins.imm = 1
    of "-": ins.imm = 2
    of "+": ins.imm = 3
    of "~": ins.imm = 4
    else: ins.imm = 0
    l.emit(ins)
  of nkBinary:
    var a = l.lowerExpr(n.a)
    var b = l.lowerExpr(n.b)
    result = l.newSlot(n.typ)
    if n.a.typ.kind in {tyString, tyWString} and n.op in ["==", "!="]:
      var eq = newInstr(if n.a.typ.kind == tyWString: hiWStrEqual
                        else: hiStrEqual)
      eq.dst = result
      eq.a = a
      eq.b = b
      l.emit(eq)
      if n.op == "!=":
        var neg = newInstr(hiUnary)
        neg.dst = result
        neg.a = result
        neg.imm = 1
        l.emit(neg)
      return
    let ta = l.slots[a]
    let tb = l.slots[b]
    if ta.kind == tyProc and tb.kind in {tyPtr, tyPointer}:
      # Сравнение proc-значения с указателем: биты указателя → proc-слот.
      b = l.lowerReinterpretTo(b, ta)
    elif tb.kind == tyProc and ta.kind in {tyPtr, tyPointer}:
      a = l.lowerReinterpretTo(a, tb)
    var ins = newInstr(hiBinary)
    ins.dst = result
    ins.a = a
    ins.b = b
    ins.text = n.op
    ins.imm = 0
    l.emit(ins)
  of nkCall:
    if n.convTo != nil:
      let a = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiConv)
      ins.dst = result
      ins.a = a
      ins.convType = n.convTo
      l.emit(ins)
      return
    if n.symId < 0:
      let fslot = l.lowerExpr(n.callee)
      let ft = n.callee.typ
      var argSlots: seq[int]
      for i, a in n.args:
        let isVar = i < ft.paramVars.len and ft.paramVars[i]
        if isVar:
          if a.kind == nkIdent:
            let sym = l.prog.syms[a.symId]
            if sym.byRef:
              argSlots.add l.symSlots[a.symId]
            else:
              let ps = l.newSlot(ptrTo(a.typ))
              var ad = newInstr(hiAddrSlot)
              ad.dst = ps
              ad.a = l.symSlots[a.symId]
              ad.typeRef = ptrTo(a.typ)
              l.emit(ad)
              argSlots.add ps
          elif a.kind == nkDeref:
            argSlots.add l.lowerExpr(a.derefObj)
          elif a.kind == nkIndex:
            argSlots.add l.lowerElemAddr(a)
          else:
            let r = l.lowerPath(a)
            let ps = l.newSlot(ptrTo(a.typ))
            var ad = newInstr(hiPathAddr)
            ad.dst = ps
            ad.a = r.slot
            ad.rootPtr = r.rootPtr
            ad.path = r.path
            l.emit(ad)
            argSlots.add ps
        else:
          if a.kind == nkIdent and l.prog.syms[a.symId].byRef:
            let sym = l.prog.syms[a.symId]
            let s = l.newSlot(sym.typ)
            var ld = newInstr(hiLoadPtr)
            ld.dst = s
            ld.a = l.symSlots[a.symId]
            l.emit(ld)
            argSlots.add s
          else:
            argSlots.add l.lowerExpr(a)
      var dst = -1
      if n.typ.kind != tyVoid:
        dst = l.newSlot(n.typ)
      var ins = newInstr(hiCallPtr)
      ins.dst = dst
      ins.a = fslot
      ins.typeRef = ft
      ins.args = argSlots
      l.emit(ins)
      return dst
    let callee = l.prog.syms[n.symId]
    if callee.kind == skType:
      let t = n.typeRef
      result = l.newSlot(t)
      var init = newInstr(hiObjInit)
      init.dst = result
      init.typeRef = t
      l.emit(init)
      for a in n.args:
        let v = l.lowerExpr(a.namedValue)
        var st = newInstr(hiPathSet)
        st.a = result
        st.b = v
        st.path = @[a.namedName]
        st.rootPtr = false
        l.emit(st)
      return
    if callee.builtin == "print":
      # Sema уже проверил шаблон и типы; здесь только раскладка по слотам.
      var ferr: FmtError
      let parts = parseTemplate(n.args[0].strVal, ferr)
      if ferr.code.len > 0:
        fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
             "print: шаблон разошёлся между sema и lower")
      var argSlots: seq[int]
      for i in 1 ..< n.args.len:
        argSlots.add l.lowerExpr(n.args[i])
      var chunks: seq[string]
      var occ: seq[int]
      var text = ""
      for p in parts:
        if p.kind == fpText:
          text.add p.text
        else:
          chunks.add text
          text = ""
          occ.add argSlots[p.index]
      chunks.add text
      let dst = l.newSlot(n.typ)
      var ins = newInstr(hiPrint)
      ins.dst = dst
      ins.args = occ
      ins.chunks = chunks
      l.emit(ins)
      return dst
    if callee.builtin in ["sizeof", "alignof", "offsetof"]:
      result = l.newSlot(n.typ)
      var ins = newInstr(
        case callee.builtin
        of "sizeof": hiSizeof
        of "alignof": hiAlignof
        else: hiOffsetof)
      ins.dst = result
      ins.typeRef = n.typeRef
      if callee.builtin == "offsetof":
        ins.text = n.args[1].name
      l.emit(ins)
      return
    if callee.builtin == "stringData":
      let a = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiStrPtr)
      ins.dst = result
      ins.a = a
      l.emit(ins)
      return
    if callee.builtin == "hash":
      let a = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiHash)
      ins.dst = result
      ins.a = a
      ins.typeRef = n.typeRef
      l.emit(ins)
      return
    if callee.builtin == "ptrOffset":
      let a = l.lowerExpr(n.args[0])
      let b = l.lowerExpr(n.args[1])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiPtrOffset)
      ins.dst = result
      ins.a = a
      ins.b = b
      ins.typeRef = n.typ
      l.emit(ins)
      return
    if callee.builtin == "ptrAt":
      let a = l.lowerExpr(n.args[0])
      let b = l.lowerExpr(n.args[1])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiPtrLoad)
      ins.dst = result
      ins.a = a
      ins.b = b
      ins.typeRef = n.typ
      l.emit(ins)
      return
    if callee.builtin == "ptrSet":
      let a = l.lowerExpr(n.args[0])
      let b = l.lowerExpr(n.args[1])
      let c = l.lowerExpr(n.args[2])
      var ins = newInstr(hiPtrStore)
      ins.a = a
      ins.b = b
      ins.c = c
      ins.typeRef = n.args[2].typ
      l.emit(ins)
      return -1
    if callee.builtin == "jsonEncode":
      let v = l.lowerExpr(n.args[0])
      let a = l.lowerExpr(n.args[1])
      let p = l.newSlot(ptrTo(n.typeRef))
      var ad = newInstr(hiAddrSlot)
      ad.dst = p
      ad.a = v
      ad.typeRef = ptrTo(n.typeRef)
      l.emit(ad)
      result = l.newSlot(n.typ)
      var ins = newInstr(hiJsonEncode)
      ins.dst = result
      ins.a = p
      ins.b = a
      ins.typeRef = n.typeRef
      l.emit(ins)
      return
    if callee.builtin == "jsonDecode":
      let s = l.lowerExpr(n.args[0])
      let a = l.lowerExpr(n.args[1])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiJsonDecode)
      ins.dst = result
      ins.a = s
      ins.b = a
      ins.typeRef = n.typeRef
      l.emit(ins)
      return
    if callee.builtin == "jsonFree":
      let r = l.lowerPath(n.args[0])
      let p = l.newSlot(ptrTo(n.typeRef))
      var ad = newInstr(hiPathAddr)
      ad.dst = p
      ad.a = r.slot
      ad.rootPtr = r.rootPtr
      ad.path = r.path
      l.emit(ad)
      var ins = newInstr(hiJsonFree)
      ins.a = p
      ins.typeRef = n.typeRef
      l.emit(ins)
      return -1
    if callee.builtin == "isNull":
      let v = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiIsNull)
      ins.dst = result
      ins.a = v
      l.emit(ins)
      return
    if callee.builtin == "fail":
      let c = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiFail)
      ins.dst = result
      ins.a = c
      ins.imm = int64(n.originId)
      ins.typeRef = n.typeRef
      ins.where = l.curFile & ":" & $n.line
      l.emit(ins)
      return
    if callee.builtin in ["errorDetail", "errorMessage", "errorOrigin"]:
      if l.catchErrSlots.len == 0:
        fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
             "builtin " & callee.builtin & "() вне catch")
      result = l.newSlot(n.typ)
      var ins = newInstr(
        case callee.builtin
        of "errorDetail": hiErrDetail
        of "errorMessage": hiErrMessage
        else: hiErrOrigin)
      ins.dst = result
      ins.a = l.catchErrSlots[^1]
      l.emit(ins)
      return
    if callee.builtin == "ptrCast":
      let a = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiPtrCast)
      ins.dst = result
      ins.a = a
      ins.typeRef = n.typ
      l.emit(ins)
      return
    if callee.builtin == "create":
      let a = l.lowerExpr(n.args[0])
      result = l.newSlot(n.typ)
      var ins = newInstr(hiObjCreate)
      ins.dst = result
      ins.a = a
      ins.typeRef = n.typeRef
      ins.where = l.curFile & ":" & $n.line
      if n.args.len > 1:
        ins.b = l.lowerExpr(n.args[1])
      l.emit(ins)
      return
    if callee.builtin == "free":
      let a = l.lowerExpr(n.args[0])
      let p = l.lowerExpr(n.args[1])
      var ins = newInstr(hiObjFree)
      ins.a = a
      ins.b = p
      ins.typeRef = n.typeRef
      ins.where = l.curFile & ":" & $n.line
      l.emit(ins)
      return -1
    if callee.builtin == "destroy":
      if n.args[0].kind == nkIndex:
        # `a[i].destroy()`: адрес элемента уже типизированный указатель.
        let p = l.lowerElemAddr(n.args[0])
        var ins = newInstr(hiPathDestroy)
        ins.a = p
        ins.rootPtr = true
        ins.path = @[]
        ins.typeRef = n.typeRef
        ins.where = l.curFile & ":" & $n.line
        l.emit(ins)
        return -1
      let r = l.lowerPath(n.args[0])
      var ins = newInstr(hiPathDestroy)
      ins.a = r.slot
      ins.rootPtr = r.rootPtr
      ins.path = r.path
      ins.typeRef = n.typeRef
      ins.where = l.curFile & ":" & $n.line
      l.emit(ins)
      return -1
    if callee.builtin == "assert":
      let cond = l.lowerExpr(n.args[0])
      var ins = newInstr(hiAssert)
      ins.a = cond
      ins.where = l.curFile & ":" & $n.line
      if n.args.len == 2:
        ins.text = n.args[1].strVal
      l.emit(ins)
      return -1
    var argSlots: seq[int]
    for i, a in n.args:
      let isVar = i < callee.paramVars.len and callee.paramVars[i]
      if isVar:
        if a.kind == nkIdent:
          let sym = l.prog.syms[a.symId]
          if sym.byRef:
            argSlots.add l.symSlots[a.symId]
          else:
            let ps = l.newSlot(ptrTo(a.typ))
            var ad = newInstr(hiAddrSlot)
            ad.dst = ps
            ad.a = l.symSlots[a.symId]
            ad.typeRef = ptrTo(a.typ)
            l.emit(ad)
            argSlots.add ps
        elif a.kind == nkDeref:
          argSlots.add l.lowerExpr(a.derefObj)
        elif a.kind == nkIndex:
          argSlots.add l.lowerElemAddr(a)
        else:
          let r = l.lowerPath(a)
          let ps = l.newSlot(ptrTo(a.typ))
          var ad = newInstr(hiPathAddr)
          ad.dst = ps
          ad.a = r.slot
          ad.rootPtr = r.rootPtr
          ad.path = r.path
          l.emit(ad)
          argSlots.add ps
      else:
        if a.kind == nkIdent and l.prog.syms[a.symId].byRef:
          let sym = l.prog.syms[a.symId]
          let s = l.newSlot(sym.typ)
          var ld = newInstr(hiLoadPtr)
          ld.dst = s
          ld.a = l.symSlots[a.symId]
          l.emit(ld)
          argSlots.add s
        else:
          argSlots.add l.lowerExpr(a)
    var dst = -1
    if n.typ.kind != tyVoid:
      dst = l.newSlot(n.typ)
    var ins = newInstr(hiCall)
    ins.dst = dst
    ins.symId = callee.id
    ins.args = argSlots
    # Позиция вызова: метка для watchdog (фибра, застрявшая в вызове) и адрес
    # ошибки E-POOL-CALL.
    ins.where = l.curFile & ":" & $n.line
    l.emit(ins)
    result = dst
  of nkTryBlock:
    let body = n.tryBody
    if n.typ.kind == tyVoid:
      for st in body.stmts:
        l.lowerStmt(st)
      result = -1
    else:
      var last = -1
      for i, st in body.stmts:
        if i == body.stmts.len - 1 and isValueExprKind(st.kind):
          last = l.lowerExpr(st)
        else:
          l.lowerStmt(st)
      result = last
  of nkCatch:
    if n.catchOperand.kind == nkTryBlock:
      result = l.lowerRegion(n)
      return
    let src = l.lowerExpr(n.catchOperand)
    let errL = l.newLabel()
    let endL = l.newLabel()
    var chk = newInstr(hiCheckResult)
    chk.a = src
    chk.label = errL
    l.emit(chk)
    var dst = -1
    if n.typ.kind != tyVoid:
      dst = l.newSlot(n.typ)
      var ext = newInstr(hiExtractOk)
      ext.dst = dst
      ext.a = src
      l.emit(ext)
    var j = newInstr(hiJmp)
    j.label = endL
    l.emit(j)
    l.emit(newInstr(hiLabel).withLabel(errL))
    # catch разобрал ошибку своего сегмента: путь ошибки сбрасывается, чтобы
    # следующая ошибка начиналась с чистого кольца.
    l.emit(newInstr(hiErrPathReset))
    let intTy = newType(tyInt, "int")
    let cs = l.newSlot(intTy)
    var ge = newInstr(hiResultErrCode)
    ge.dst = cs
    ge.a = src
    ge.typeRef = n.catchOperand.typ
    l.emit(ge)
    # Ошибка текущего catch — для errorDetail()/errorMessage()/errorOrigin().
    let catchErr = l.newSlot(l.errVoidT)
    var ex = newInstr(hiExtractErr)
    ex.dst = catchErr
    ex.a = src
    l.emit(ex)
    l.catchErrSlots.add catchErr
    var hasElse = false
    for arm in n.catchArms:
      if arm.isElse:
        hasElse = true
        l.lowerCatchAction(arm.action, src, dst, endL)
      else:
        let nextL = l.newLabel()
        let code = l.newSlot(intTy)
        var ci = newInstr(hiConstInt)
        ci.dst = code
        ci.imm = int64(arm.errorCode)
        l.emit(ci)
        let cmp = l.newSlot(newType(tyBool, "bool"))
        var be = newInstr(hiBinary)
        be.dst = cmp
        be.text = "=="
        be.a = cs
        be.b = code
        l.emit(be)
        var jf = newInstr(hiJmpIfFalse)
        jf.a = cmp
        jf.label = nextL
        l.emit(jf)
        l.lowerCatchAction(arm.action, src, dst, endL)
        l.emit(newInstr(hiLabel).withLabel(nextL))
    discard l.catchErrSlots.pop()
    if not hasElse:
      l.emitPropagateError(src, l.curFile & ":" & $n.line)
    l.emit(newInstr(hiLabel).withLabel(endL))
    result = dst
  of nkTry:
    let src = l.lowerExpr(n.operand)
    result = l.lowerTrySlot(src, n.typ, l.curFile & ":" & $n.line)
  else:
    fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
         "выражение не понижено: " & $n.kind)

proc lowerExpr(l: Lower; n: AstNode): int =
  if n.autoTry:
    let okType = n.typ
    n.typ = n.autoResultType
    result = l.lowerExprRaw(n)
    n.typ = okType
    result = l.lowerTrySlot(result, okType, l.curFile & ":" & $n.line)
  else:
    result = l.lowerExprRaw(n)

proc lowerCleanupBody(l: Lower; body: AstNode) =
  if body == nil:
    return
  let savedRegions = l.regions
  let savedCleanups = l.cleanups
  # Тело очистки выполняется на выходе из процедуры, а не в регионе:
  # иначе `try` внутри defer прыгал бы в обработчик региона.
  l.regions = @[]
  # Список очисток изолируем: иначе выход из тела очистки снова понижал бы
  # её саму (бесконечная рекурсия) и дублировал бы остальные очистки.
  var empty: seq[Cleanup] = @[]
  l.cleanups = @[empty]
  l.lowerStmt(body)
  l.cleanups = savedCleanups
  l.regions = savedRegions

proc lowerStmt(l: Lower; n: AstNode) =
  case n.kind
  of nkBlock:
    for st in n.stmts:
      l.lowerStmt(st)
  of nkConst:
    # compile-time значение: кода не генерируется
    discard
  of nkLet, nkVar:
    if n.isDomainDecl:
      if n.symId >= 0 and n.symId < l.prog.syms.len and
         l.prog.syms[n.symId].poolDynamic:
        let src = l.lowerExpr(n.init)
        var ins = newInstr(hiPoolConfigure)
        ins.a = src
        ins.symId = n.symId
        ins.imm = int64(l.prog.syms[n.symId].poolBase)
        l.emit(ins)
    else:
      let src = l.lowerExpr(n.init)
      let dst = l.newSlot(n.typ)
      var ins = newInstr(hiMov)
      ins.dst = dst
      ins.a = src
      l.emit(ins)
      l.symSlots[n.symId] = dst
  of nkIf:
    let elseL = l.newLabel()
    let endL = l.newLabel()
    let cond = l.lowerExpr(n.cond)
    var j = newInstr(hiJmpIfFalse)
    j.a = cond
    j.label = elseL
    l.emit(j)
    l.lowerStmt(n.thenBody)
    var je = newInstr(hiJmp)
    je.label = endL
    l.emit(je)
    l.emit(newInstr(hiLabel).withLabel(elseL))
    if n.elseBody != nil:
      l.lowerStmt(n.elseBody)
    l.emit(newInstr(hiLabel).withLabel(endL))
  of nkWhile:
    let startL = l.newLabel()
    let endL = l.newLabel()
    l.emit(newInstr(hiLabel).withLabel(startL))
    let cond = l.lowerExpr(n.whileCond)
    var j = newInstr(hiJmpIfFalse)
    j.a = cond
    j.label = endL
    l.emit(j)
    l.breakLabels.add endL
    l.continueLabels.add startL
    l.lowerStmt(n.whileBody)
    discard l.breakLabels.pop()
    discard l.continueLabels.pop()
    var jb = newInstr(hiJmp)
    jb.label = startL
    jb.where = l.curFile & ":" & $n.line
    l.emit(jb)
    l.emit(newInstr(hiLabel).withLabel(endL))
  of nkFor:
    if n.forKind == fkIterator:
      let itSlot = l.lowerExpr(n.forExpr)
      let itType = n.forExpr.typ
      let nextSym = l.prog.syms[n.forNextSym]
      let elemType = n.forElemType
      let optType = nextSym.typ.ret
      let loopSlot = l.newSlot(elemType)
      l.symSlots[n.forVarSym] = loopSlot
      let startL = l.newLabel()
      let endL = l.newLabel()
      l.emit(newInstr(hiLabel).withLabel(startL))
      let optSlot = l.newSlot(optType)
      var call = newInstr(hiCall)
      call.dst = optSlot
      call.symId = nextSym.id
      if nextSym.paramVars[0]:
        let addrSlot = l.newSlot(ptrTo(itType))
        var ad = newInstr(hiAddrSlot)
        ad.dst = addrSlot
        ad.a = itSlot
        ad.typeRef = ptrTo(itType)
        l.emit(ad)
        call.args = @[addrSlot]
      else:
        call.args = @[itSlot]
      l.emit(call)
      var hasType: Type = nil
      for f in optType.fields:
        if f.name == "has":
          hasType = f.typ
      let hasSlot = l.newSlot(hasType)
      var g = newInstr(hiPathGet)
      g.dst = hasSlot
      g.a = optSlot
      g.path = @["has"]
      l.emit(g)
      var j = newInstr(hiJmpIfFalse)
      j.a = hasSlot
      j.label = endL
      l.emit(j)
      let valSlot = l.newSlot(elemType)
      var gv = newInstr(hiPathGet)
      gv.dst = valSlot
      gv.a = optSlot
      gv.path = @["value"]
      l.emit(gv)
      var mv = newInstr(hiMov)
      mv.dst = loopSlot
      mv.a = valSlot
      l.emit(mv)
      l.breakLabels.add endL
      l.continueLabels.add startL
      l.lowerStmt(n.forBody)
      discard l.breakLabels.pop()
      discard l.continueLabels.pop()
      var jb = newInstr(hiJmp)
      jb.label = startL
      jb.where = l.curFile & ":" & $n.line
      l.emit(jb)
      l.emit(newInstr(hiLabel).withLabel(endL))
    else:
      let elemType = n.forElemType
      let loopSlot = l.newSlot(elemType)
      l.symSlots[n.forVarSym] = loopSlot
      let collSlot = l.lowerExpr(n.forExpr)
      let collType = n.forExpr.typ
      let intTy = newType(tyInt, "int")
      let boolTy = newType(tyBool, "bool")
      let startL = l.newLabel()
      let checkL = l.newLabel()
      let endL = l.newLabel()
      let lenSlot = l.newSlot(intTy)
      if n.forKind == fkString:
        var sl = newInstr(hiStrLen)
        sl.dst = lenSlot
        sl.a = collSlot
        l.emit(sl)
      elif n.forKind == fkArray:
        var al = newInstr(hiConstInt)
        al.dst = lenSlot
        al.imm = int64(collType.arrayLen)
        l.emit(al)
      else:
        var gl = newInstr(hiPathGet)
        gl.dst = lenSlot
        gl.a = collSlot
        gl.path = @["len"]
        l.emit(gl)
      let idxSlot = l.newSlot(intTy)
      var z = newInstr(hiConstInt)
      z.dst = idxSlot
      z.imm = 0
      l.emit(z)
      var first = newInstr(hiJmp)
      first.label = checkL
      l.emit(first)
      l.emit(newInstr(hiLabel).withLabel(startL))
      let oneSlot = l.newSlot(intTy)
      var one = newInstr(hiConstInt)
      one.dst = oneSlot
      one.imm = 1
      l.emit(one)
      var inc = newInstr(hiBinary)
      inc.dst = idxSlot
      inc.text = "+"
      inc.a = idxSlot
      inc.b = oneSlot
      l.emit(inc)
      l.emit(newInstr(hiLabel).withLabel(checkL))
      let condSlot = l.newSlot(boolTy)
      var lt = newInstr(hiBinary)
      lt.dst = condSlot
      lt.text = "<"
      lt.a = idxSlot
      lt.b = lenSlot
      l.emit(lt)
      var j = newInstr(hiJmpIfFalse)
      j.a = condSlot
      j.label = endL
      l.emit(j)
      var ptrSlot: int
      if n.forKind == fkSeq:
        let dataTy = fieldTypeOf(collType, "data")
        let dataSlot = l.newSlot(dataTy)
        var gd = newInstr(hiPathGet)
        gd.dst = dataSlot
        gd.a = collSlot
        gd.path = @["data"]
        l.emit(gd)
        ptrSlot = l.newSlot(ptrTo(elemType))
        var pc = newInstr(hiPtrCast)
        pc.dst = ptrSlot
        pc.a = dataSlot
        pc.typeRef = ptrTo(elemType)
        l.emit(pc)
      elif n.forKind == fkSlice or n.forKind == fkBuffer:
        ptrSlot = l.newSlot(ptrTo(elemType))
        var gp = newInstr(hiPathGet)
        gp.dst = ptrSlot
        gp.a = collSlot
        gp.path = @["data"]
        l.emit(gp)
      elif n.forKind == fkArray:
        ptrSlot = l.newSlot(ptrTo(collType))
        var ap = newInstr(hiAddrSlot)
        ap.dst = ptrSlot
        ap.a = collSlot
        ap.typeRef = ptrTo(collType)
        l.emit(ap)
      else:
        ptrSlot = l.newSlot(ptrTo(elemType))
        var sp = newInstr(hiStrPtr)
        sp.dst = ptrSlot
        sp.a = collSlot
        l.emit(sp)
      let elemSlot = l.newSlot(elemType)
      var ld = newInstr(hiPtrLoad)
      ld.dst = elemSlot
      ld.a = ptrSlot
      ld.b = idxSlot
      ld.typeRef = elemType
      l.emit(ld)
      var mv = newInstr(hiMov)
      mv.dst = loopSlot
      mv.a = elemSlot
      l.emit(mv)
      l.breakLabels.add endL
      l.continueLabels.add startL
      l.lowerStmt(n.forBody)
      discard l.breakLabels.pop()
      discard l.continueLabels.pop()
      var jb = newInstr(hiJmp)
      jb.label = startL
      jb.where = l.curFile & ":" & $n.line
      l.emit(jb)
      l.emit(newInstr(hiLabel).withLabel(endL))
  of nkCase:
    let selType = n.caseSelector.typ
    let sel = l.lowerExpr(n.caseSelector)
    let endL = l.newLabel()
    for arm in n.caseArms:
      if arm.armIsElse:
        l.lowerStmt(arm.armBody)
      else:
        let bodyL = l.newLabel()
        let nextL = l.newLabel()
        for pat in arm.armPatterns:
          let pv = l.lowerExpr(pat)
          let cmpDst = l.newSlot(newType(tyBool, "bool"))
          if selType != nil and selType.kind == tyString:
            var eq = newInstr(hiStrEqual)
            eq.dst = cmpDst
            eq.a = sel
            eq.b = pv
            l.emit(eq)
          else:
            var bin = newInstr(hiBinary)
            bin.dst = cmpDst
            bin.a = sel
            bin.b = pv
            bin.text = "=="
            l.emit(bin)
          let skipL = l.newLabel()
          var jf = newInstr(hiJmpIfFalse)
          jf.a = cmpDst
          jf.label = skipL
          l.emit(jf)
          var jb = newInstr(hiJmp)
          jb.label = bodyL
          l.emit(jb)
          l.emit(newInstr(hiLabel).withLabel(skipL))
        var jn = newInstr(hiJmp)
        jn.label = nextL
        l.emit(jn)
        l.emit(newInstr(hiLabel).withLabel(bodyL))
        l.lowerStmt(arm.armBody)
        var je = newInstr(hiJmp)
        je.label = endL
        l.emit(je)
        l.emit(newInstr(hiLabel).withLabel(nextL))
    l.emit(newInstr(hiLabel).withLabel(endL))
  of nkBreak:
    if l.breakLabels.len == 0:
      fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
           "break без цикла")
    var j = newInstr(hiJmp)
    j.label = l.breakLabels[^1]
    l.emit(j)
  of nkContinue:
    if l.continueLabels.len == 0:
      fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
           "continue без цикла")
    var j = newInstr(hiJmp)
    j.label = l.continueLabels[^1]
    l.emit(j)
  of nkDefer:
    l.cleanups[^1].add Cleanup(body: n.deferBody, onError: false)
  of nkErrdefer:
    l.cleanups[^1].add Cleanup(body: n.edBody, onError: true)
  of nkReturn:
    let ret = l.procSym.typ.ret
    if n.value != nil:
      let v = l.lowerExpr(n.value)
      if ret.kind == tyResult and n.value.typ != nil and
         n.value.typ.kind == tyResult:
        let errL = l.newLabel()
        let endL = l.newLabel()
        var chk = newInstr(hiCheckResult)
        chk.a = v
        chk.label = errL
        l.emit(chk)
        l.emitCleanups(false)
        var rv = newInstr(hiRet)
        rv.a = v
        l.emit(rv)
        var j = newInstr(hiJmp)
        j.label = endL
        l.emit(j)
        l.emit(newInstr(hiLabel).withLabel(errL))
        l.emitPropagateError(v, l.curFile & ":" & $n.line)
        l.emit(newInstr(hiLabel).withLabel(endL))
      else:
        l.emitCleanups(false)
        if ret.kind == tyResult:
          var rv = newInstr(hiRetVal)
          rv.a = v
          l.emit(rv)
        else:
          var rv = newInstr(hiRet)
          rv.a = v
          l.emit(rv)
    else:
      l.emitCleanups(false)
      l.emit(newInstr(hiRet))
  of nkDiscard:
    discard l.lowerExpr(n.value)
  of nkAssign:
    if n.lhs.kind == nkIdent:
      let sym = l.prog.syms[n.lhs.symId]
      let v = l.lowerExpr(n.rhs)
      if sym.byRef:
        var ins = newInstr(hiStorePtr)
        ins.a = l.symSlots[n.lhs.symId]
        ins.b = v
        l.emit(ins)
      else:
        var ins = newInstr(hiMov)
        ins.dst = l.symSlots[n.lhs.symId]
        ins.a = v
        l.emit(ins)
    elif n.lhs.kind == nkField:
      let r = l.lowerPath(n.lhs)
      let v = l.lowerExpr(n.rhs)
      var ins = newInstr(hiPathSet)
      ins.a = r.slot
      ins.b = v
      ins.rootPtr = r.rootPtr
      ins.path = r.path
      l.emit(ins)
    elif n.lhs.kind == nkDeref:
      let p = l.lowerExpr(n.lhs.derefObj)
      let v = l.lowerExpr(n.rhs)
      var ins = newInstr(hiStorePtr)
      ins.a = p
      ins.b = v
      l.emit(ins)
    elif n.lhs.kind == nkIndex:
      let p = l.lowerElemAddr(n.lhs)
      let v = l.lowerExpr(n.rhs)
      var ins = newInstr(hiStorePtr)
      ins.a = p
      ins.b = v
      l.emit(ins)
    else:
      fail("E-INTERNAL", l.prog.entry.file, n.line, n.col,
           "некорректный lhs присваивания")
  else:
    discard l.lowerExpr(n)

proc lowerCatchAction(l: Lower; action: AstNode; src: int; dst: int;
                      endL: int) =
  case action.kind
  of nkPropagate:
    l.emitPropagateError(src, l.curFile & ":" & $action.line)
  of nkBreak, nkContinue, nkReturn:
    l.lowerStmt(action)
  else:
    if action.kind == nkBlock:
      l.lowerStmt(action)
      if not action.diverges:
        var j = newInstr(hiJmp)
        j.label = endL
        l.emit(j)
      return
    let v = l.lowerExpr(action)
    if not action.diverges:
      if dst >= 0 and v >= 0:
        var mv = newInstr(hiMov)
        mv.dst = dst
        mv.a = v
        l.emit(mv)
      var j = newInstr(hiJmp)
      j.label = endL
      l.emit(j)

proc lowerRegion(l: Lower; n: AstNode): int =
  ## Регион `try: ... catch:`: проверки внутри блока прыгают на обработчик.
  let errL = l.newLabel()
  let endL = l.newLabel()
  let errSlot = l.newSlot(l.errVoidT)
  l.regions.add RegionCtx(errLabel: errL, errSlot: errSlot)
  let body = n.catchOperand.tryBody
  if body != nil:
    l.lowerStmt(body)
  discard l.regions.pop()
  var j = newInstr(hiJmp)
  j.label = endL
  l.emit(j)
  l.emit(newInstr(hiLabel).withLabel(errL))
  # catch разобрал ошибку своего сегмента: путь ошибки сбрасывается.
  l.emit(newInstr(hiErrPathReset))
  let intTy = newType(tyInt, "int")
  let cs = l.newSlot(intTy)
  var ge = newInstr(hiResultErrCode)
  ge.dst = cs
  ge.a = errSlot
  ge.typeRef = l.errVoidT
  l.emit(ge)
  # errSlot уже cvn_error — сразу доступен builtin'ам внутри ветвей.
  l.catchErrSlots.add errSlot
  var hasElse = false
  for arm in n.catchArms:
    if arm.isElse:
      hasElse = true
      l.lowerCatchAction(arm.action, errSlot, -1, endL)
    else:
      let nextL = l.newLabel()
      let code = l.newSlot(intTy)
      var ci = newInstr(hiConstInt)
      ci.dst = code
      ci.imm = int64(arm.errorCode)
      l.emit(ci)
      let cmp = l.newSlot(newType(tyBool, "bool"))
      var be = newInstr(hiBinary)
      be.dst = cmp
      be.text = "=="
      be.a = cs
      be.b = code
      l.emit(be)
      var jf = newInstr(hiJmpIfFalse)
      jf.a = cmp
      jf.label = nextL
      l.emit(jf)
      l.lowerCatchAction(arm.action, errSlot, -1, endL)
      l.emit(newInstr(hiLabel).withLabel(nextL))
  discard l.catchErrSlots.pop()
  if not hasElse:
    l.emitPropagateError(errSlot, l.curFile & ":" & $n.line)
  l.emit(newInstr(hiLabel).withLabel(endL))
  result = -1

proc lowerProc(l: Lower; sym: Symbol): HirProc =
  l.procSym = sym
  l.curFile = sym.modulePath
  for m in l.prog.modules:
    if m.path == sym.modulePath:
      l.curFile = m.file
  l.slots = @[]
  l.symSlots = initTable[int, int]()
  l.instrs = @[]
  var empty: seq[Cleanup] = @[]
  l.cleanups = @[empty]
  l.regions = @[]
  l.errVoidT = newErrVoidType()
  l.labelSeq = 0
  l.breakLabels = @[]
  l.continueLabels = @[]
  l.inCleanup = false
  l.cleanupFailLabel = -1
  l.cleanupErrSlot = -1
  l.cleanupOrigSlot = -1
  l.cleanupCanFail = false
  l.catchErrSlots = @[]

  for ps in sym.paramSyms:
    let slot =
      if ps.byRef: l.newSlot(ptrTo(ps.typ))
      else: l.newSlot(ps.typ)
    l.symSlots[ps.id] = slot

  l.lowerStmt(sym.node.body)
  l.emitCleanups(false)
  l.emit(newInstr(hiRet))

  result.symId = sym.id
  result.slotTypes = l.slots
  result.slotNames = newSeq[string](l.slots.len)
  for sid, slot in l.symSlots:
    if slot >= 0 and slot < result.slotNames.len and sid >= 0 and
       sid < l.prog.syms.len:
      result.slotNames[slot] = l.prog.syms[sid].name
  result.paramCount = sym.paramSyms.len
  result.labelCount = l.labelSeq
  result.instrs = l.instrs

proc lowerProgram*(prog: Program): seq[HirProc] =
  var l = Lower(prog: prog)
  for sym in prog.procs:
    if sym.external:
      continue
    result.add l.lowerProc(sym)


