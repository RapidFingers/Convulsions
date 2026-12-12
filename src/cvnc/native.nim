## Нативный кодоген: HIR -> x64 машинный код в COFF-объекте.
##
## Регистрового аллокатора нет: каждый слот HIR получает фиксированное
## смещение на стеке, поэтому эмиссия — один проход без пересканирования.
## Соглашение MS x64: rcx/rdx/r8/r9, 32 байта shadow space, агрегаты
## больше 8 байт передаются указателем на копию, возвращаются через
## скрытый указатель (rcx) и rax.

import std/[strutils, tables, sets, algorithm]
import types, symbols, sema, hir, options, diag, coff, progress

type
  Reg* = enum
    rax = 0, rcx, rdx, rbx, rsp, rbp, rsi, rdi,
    r8, r9, r10, r11, r12, r13, r14, r15

  Fixup = object
    pos: int
    label: int

  Emitter = object
    code: seq[byte]
    labels: seq[int]
    fixups: seq[Fixup]

const
  argRegs = [rcx, rdx, r8, r9]

proc nativeFail(code, msg, hint: string) {.noreturn.} =
  fail(code, "", 0, 0, msg, hint)

# --- раскладка типов в терминах C ABI -------------------------------------

proc typeAlign*(t: Type): int

const
  ## Раскладка импортированных типов рантайма: sema видит только cname,
  ## полей нет. Значения — контракт ABI из runtime/cvnrt.h и канарейки
  ## tools/native/layout-canary.c. Неподдержанный тип — громкая ошибка,
  ## а не молчаливый размер 0.
  KnownObjectLayout = [
    ("cvn_allocator", 16, 8),
    ("cvn_errdiag", 16, 8),
    ("cvn_print_part", 32, 8),
    ("cvn_channel", 8, 8),
    ("cvn_task", 8, 8),
    ("cvn_allocator_vtable", 8, 8)
  ]

proc knownLayout(cname: string; size, alignment: var int): bool =
  for item in KnownObjectLayout:
    if item[0] == cname:
      size = item[1]
      alignment = item[2]
      return true
  false

proc typeSize*(t: Type): int =
  if t == nil: return 0
  case t.kind
  of tyVoid: 0
  of tyBool, tyChar: 1
  of tyRune: 4
  of tyInt: 8
  of tyString, tyWString: 40
  of tyPointer, tyPtr, tyTask, tyProc: 8
  of tyError: 8
  of tyErrorCode: 4
  of tyIntN: max(1, t.intBits div 8)
  of tyFloat: (if t.floatBits == 32: 4 else: 8)
  of tyEnum: 4
  of tyDistinct: typeSize(t.elem)
  of tyResult:
    if t.elem != nil and t.elem.kind == tyVoid: 8
    else: 8 + alignTo(max(8, typeSize(t.elem)), 8)
  of tyObject:
    if t.fields.len == 0:
      var sz = 0
      var al = 0
      if knownLayout(t.cname, sz, al):
        return sz
      nativeFail("E-NATIVE-TYPE", "неизвестна раскладка импортированного типа " &
                 t.cname, "добавьте размер и выравнивание в KnownObjectLayout " &
                 "(src/cvnc/native.nim) и в канарейку tools/native/layout-canary.c")
    var off = 0
    for fld in t.fields:
      off = alignTo(off, typeAlign(fld.typ)) + typeSize(fld.typ)
    alignTo(off, typeAlign(t))
  of tyArray:
    typeSize(t.elem) * t.arrayLen
  else:
    nativeFail("E-NATIVE-TYPE", "нативный бэкенд не знает размер типа " &
               typeName(t), "тип описан в src/cvnc/types.nim")

proc typeAlign*(t: Type): int =
  if t == nil: return 1
  case t.kind
  of tyVoid: 1
  of tyBool, tyChar: 1
  of tyRune: 4
  of tyInt: 8
  of tyString, tyWString: 8
  of tyPointer, tyPtr, tyTask, tyProc: 8
  of tyError: 4
  of tyErrorCode: 4
  of tyIntN: min(8, max(1, t.intBits div 8))
  of tyFloat: (if t.floatBits == 32: 4 else: 8)
  of tyEnum: 4
  of tyDistinct: typeAlign(t.elem)
  of tyResult:
    if t.elem != nil and t.elem.kind == tyVoid: 4 else: 8
  of tyObject:
    if t.fields.len == 0:
      var sz = 0
      var al = 0
      if knownLayout(t.cname, sz, al):
        return al
    var a = 1
    for fld in t.fields:
      a = max(a, typeAlign(fld.typ))
    a
  of tyArray: typeAlign(t.elem)
  else: 8

proc isAggregate*(t: Type): bool =
  ## Агрегат по MS x64: больше 8 байт — передаётся указателем на копию.
  t != nil and typeSize(t) > 8

proc fieldOffset*(t: Type; name: string): int =
  var off = 0
  for fld in t.fields:
    off = alignTo(off, typeAlign(fld.typ))
    if fld.name == name:
      return off
    off += typeSize(fld.typ)
  -1

proc destroyTargetName(t: Type): string =
  if t == nil: return ""
  case t.kind
  of tyString: "cvn_str_destroy"
  of tyWString: "cvn_wstr_destroy"
  of tyObject:
    if t.destructorCName.len > 0: t.destructorCName
    elif not t.opaque: "cvn_destroy_" & cSanitize(t.cname)
    else: ""
  else: ""

# --- кодирование инструкций ------------------------------------------------

proc modrm(e: var Emitter; md, reg, rm: int) =
  e.code.add byte((md shl 6) or ((reg and 7) shl 3) or (rm and 7))

proc rex(e: var Emitter; w: bool; reg, rm: int) =
  let r = (reg shr 3) and 1
  let b = (rm shr 3) and 1
  e.code.add byte(0x40 or (if w: 8 else: 0) or (r shl 2) or b)

proc movRR(e: var Emitter; dst, src: Reg) =
  e.rex(true, int(src), int(dst))
  e.code.add 0x89'u8
  e.modrm(3, int(src), int(dst))

proc movRI(e: var Emitter; reg: Reg; imm: int64) =
  e.rex(true, 0, int(reg))
  e.code.add byte(0xB8 + (int(reg) and 7))
  e.code.put64 cast[uint64](imm)

proc movRM(e: var Emitter; reg: Reg; base: Reg; disp: int32) =
  e.rex(true, int(reg), int(base))
  e.code.add 0x8B'u8
  e.modrm(2, int(reg), int(base))
  e.code.put32 uint32(disp)

proc movMR(e: var Emitter; base: Reg; disp: int32; reg: Reg) =
  e.rex(true, int(reg), int(base))
  e.code.add 0x89'u8
  e.modrm(2, int(reg), int(base))
  e.code.put32 uint32(disp)

proc leaRM(e: var Emitter; reg: Reg; base: Reg; disp: int32) =
  e.rex(true, int(reg), int(base))
  e.code.add 0x8D'u8
  e.modrm(2, int(reg), int(base))
  e.code.put32 uint32(disp)

proc leaRip(e: var Emitter; reg: Reg; sym: string;
            relocs: var seq[tuple[off: int, sym: string]]) =
  e.rex(true, int(reg), 0)
  e.code.add 0x8D'u8
  e.modrm(0, int(reg), 5)
  relocs.add (e.code.len, sym)
  e.code.put32 0

proc callSym(e: var Emitter; sym: string;
             relocs: var seq[tuple[off: int, sym: string]]) =
  e.code.add 0xE8'u8
  relocs.add (e.code.len, sym)
  e.code.put32 0

proc jmpLabel(e: var Emitter; label: int) =
  e.code.add 0xE9'u8
  e.fixups.add Fixup(pos: e.code.len, label: label)
  e.code.put32 0

proc jccLabel(e: var Emitter; cc: int; label: int) =
  e.code.add 0x0F'u8
  e.code.add byte(0x80 + cc)
  e.fixups.add Fixup(pos: e.code.len, label: label)
  e.code.put32 0

proc xorEAX(e: var Emitter) =
  e.code.add 0x31'u8
  e.code.add 0xC0'u8

proc testEAX(e: var Emitter) =
  e.code.add 0x85'u8
  e.code.add 0xC0'u8

proc testAX(e: var Emitter) =
  e.code.add 0x66'u8
  e.code.add 0x85'u8
  e.code.add 0xC0'u8

proc retInstr(e: var Emitter) = e.code.add 0xC3'u8
proc leaveInstr(e: var Emitter) = e.code.add 0xC9'u8

proc pushReg(e: var Emitter; r: Reg) =
  if int(r) >= 8: e.code.add 0x41'u8
  e.code.add byte(0x50 + (int(r) and 7))

proc subRSP(e: var Emitter; n: int) =
  e.rex(true, 0, int(rsp))
  e.code.add 0x81'u8
  e.code.add 0xEC'u8
  e.code.put32 uint32(n)

proc movEaxImm(e: var Emitter; v: int32) =
  e.code.add 0xB8'u8
  e.code.put32 uint32(v)

proc loadScalar(e: var Emitter; reg: Reg; disp: int32; t: Type) =
  let size = typeSize(t)
  if size == 1:
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 2:
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x0F'u8
    e.code.add 0xB7'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 4:
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x8B'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  else:
    e.movRM(reg, rbp, disp)

proc storeScalar(e: var Emitter; disp: int32; t: Type; reg: Reg) =
  let size = typeSize(t)
  if size == 1:
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x88'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 2:
    e.code.add 0x66'u8
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x89'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 4:
    e.rex(false, int(reg), int(rbp))
    e.code.add 0x89'u8
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  else:
    e.movMR(rbp, disp, reg)

proc copyMem(e: var Emitter; dstDisp, srcDisp: int32; size: int) =
  ## Копия фиксированной длины через rax; адреса — rbp-относительные.
  var done = 0
  while done + 8 <= size:
    e.movRM(rax, rbp, srcDisp + int32(done))
    e.movMR(rbp, dstDisp + int32(done), rax)
    done += 8
  while done + 4 <= size:
    e.rex(false, int(rax), int(rbp))
    e.code.add 0x8B'u8
    e.modrm(2, int(rax), int(rbp))
    e.code.put32 uint32(srcDisp + int32(done))
    e.rex(false, int(rax), int(rbp))
    e.code.add 0x89'u8
    e.modrm(2, int(rax), int(rbp))
    e.code.put32 uint32(dstDisp + int32(done))
    done += 4
  while done < size:
    e.rex(false, int(rax), int(rbp))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.modrm(2, int(rax), int(rbp))
    e.code.put32 uint32(srcDisp + int32(done))
    e.rex(false, int(rax), int(rbp))
    e.code.add 0x88'u8
    e.modrm(2, int(rax), int(rbp))
    e.code.put32 uint32(dstDisp + int32(done))
    inc done

proc copyFromReg(e: var Emitter; dstDisp: int32; src: Reg; srcOff, size: int) =
  ## Копия из памяти по указателю src в слот. Временный регистр — r11:
  ## src может быть rax/rcx/rdx/r8/r9 (адрес литерала или параметр).
  var done = 0
  while done + 8 <= size:
    e.movRM(r11, src, int32(srcOff + done))
    e.movMR(rbp, dstDisp + int32(done), r11)
    done += 8
  while done + 4 <= size:
    e.rex(false, int(r11), int(src))
    e.code.add 0x8B'u8
    e.modrm(2, int(r11), int(src))
    e.code.put32 uint32(srcOff + done)
    e.rex(false, int(r11), int(rbp))
    e.code.add 0x89'u8
    e.modrm(2, int(r11), int(rbp))
    e.code.put32 uint32(dstDisp + int32(done))
    done += 4
  while done < size:
    e.rex(false, int(r11), int(src))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.modrm(2, int(r11), int(src))
    e.code.put32 uint32(srcOff + done)
    e.rex(false, int(r11), int(rbp))
    e.code.add 0x88'u8
    e.modrm(2, int(r11), int(rbp))
    e.code.put32 uint32(dstDisp + int32(done))
    inc done

# --- кадр процедуры --------------------------------------------------------

type
  Frame = object
    slotOff: seq[int]
    scratchBase: int
    scratchUsed: int
    frameSize: int
    slotEnd: int
    retPtrOff: int

proc slotAddr(f: Frame; slot: int): int32 =
  int32(-f.slotOff[slot])

proc buildFrame(hp: HirProc; retType: Type): Frame =
  var cursor = 0
  result.slotOff = newSeq[int](hp.slotTypes.len)
  for i, t in hp.slotTypes:
    let a = min(8, max(1, typeAlign(t)))
    cursor = alignTo(cursor, a)
    cursor += max(1, typeSize(t))
    result.slotOff[i] = cursor
  cursor = alignTo(cursor, 8)
  result.slotEnd = cursor
  if isAggregate(retType):
    cursor += 8
    result.retPtrOff = cursor
  result.scratchBase = alignTo(cursor, 16) + 256
  result.frameSize = alignTo(result.scratchBase + 32, 16)

proc scratchAddr(f: Frame; used: int): int32 =
  int32(-(f.scratchBase - used))

proc ensureScratch(f: var Frame; size: int): int32 =
  if f.scratchUsed + alignTo(size, 8) > 240:
    nativeFail("E-NATIVE-FRAME", "временная область вызова переполнена",
               "уменьшите число агрегатных аргументов или расширьте scratch")
  result = f.scratchAddr(f.scratchUsed)
  f.scratchUsed += alignTo(size, 8)

# --- трансляция инструкций -------------------------------------------------

proc paramTypeOf(callee: Symbol; i: int): Type =
  if callee != nil and callee.typ != nil and i < callee.typ.params.len:
    return callee.typ.params[i]
  nil

proc emitCallInstr(e: var Emitter; f: var Frame; hp: HirProc; ins: HirInstr;
                   prog: Program; relocs: var seq[tuple[off: int, sym: string]]) =
  let callee = prog.syms[ins.symId]
  let retT = callee.typ.ret
  let hidden = isAggregate(retT)
  var physical = 0
  var copies = newSeq[int32](ins.args.len)
  # 1. Копии агрегатных аргументов: регистры ещё свободны от значений.
  for i, a in ins.args:
    let pt = paramTypeOf(callee, i)
    if isAggregate(pt):
      let size = typeSize(pt)
      let at = f.ensureScratch(size)
      e.copyMem(at, slotAddr(f, a), size)
      copies[i] = at
  # 2. Буфер возврата и сами аргументы.
  var retAt: int32 = 0
  if hidden:
    retAt = f.ensureScratch(typeSize(retT))
    e.leaRM(argRegs[0], rbp, retAt)
    physical = 1
  for i, a in ins.args:
    if physical >= 4:
      nativeFail("E-NATIVE-ABI", "больше четырёх аргументов в вызове " &
                 callee.cname, "MS x64 передаёт остальные через стек — " &
                 "эта часть соглашения ещё не реализована")
    let pt = paramTypeOf(callee, i)
    if isAggregate(pt):
      e.leaRM(argRegs[physical], rbp, copies[i])
    else:
      e.loadScalar(argRegs[physical], slotAddr(f, a), pt)
    inc physical
  e.callSym(callee.cname, relocs)
  if hidden:
    if ins.dst >= 0:
      e.copyMem(slotAddr(f, ins.dst), retAt, typeSize(retT))
  elif retT.kind != tyVoid and ins.dst >= 0:
    e.storeScalar(slotAddr(f, ins.dst), retT, rax)

proc emitInstr(e: var Emitter; f: var Frame; hp: HirProc; ins: HirInstr;
               prog: Program; relocs: var seq[tuple[off: int, sym: string]]) =
  let dstT = if ins.dst >= 0 and ins.dst < hp.slotTypes.len: hp.slotTypes[ins.dst] else: nil
  case ins.op
  of hiNop:
    discard
  of hiLabel:
    if ins.label >= 0 and ins.label < e.labels.len:
      e.labels[ins.label] = e.code.len
    else:
      nativeFail("E-NATIVE-OP", "метка вне диапазона процедуры",
                 "проверьте labelCount в HIR")
  of hiJmp:
    e.jmpLabel(ins.label)
  of hiJmpIfFalse:
    let t = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), t)
    e.testEAX()
    e.jccLabel(4, ins.label) # je
  of hiMov:
    let srcT = hp.slotTypes[ins.a]
    var size = typeSize(dstT)
    if dstT != nil and srcT != nil and typeSize(srcT) < size:
      size = typeSize(srcT)
    e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a), size)
  of hiConstInt:
    e.movRI(rax, ins.imm)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiConstU64:
    e.movRI(rax, int64(cast[int64](ins.uimm)))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiConstStr:
    e.leaRip(rax, "cvn_slit_" & $ins.strIdx, relocs)
    e.copyFromReg(slotAddr(f, ins.dst), rax, 0, typeSize(dstT))
  of hiCall:
    e.emitCallInstr(f, hp, ins, prog, relocs)
  of hiCallPtr:
    nativeFail("E-NATIVE-OP", "hiCallPtr не поддержан нативным бэкендом",
               "этап 5: указатель на функцию через регистр")
  of hiFuncRef:
    e.leaRip(rax, prog.syms[ins.symId].cname, relocs)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiCheckResult:
    let st = hp.slotTypes[ins.a]
    if st.kind == tyResult and st.elem != nil and st.elem.kind == tyVoid:
      e.movRM(rax, rbp, slotAddr(f, ins.a))
      e.testAX()
    else:
      e.rex(false, 0, int(rbp))
      e.code.add 0x8B'u8
      e.modrm(2, 0, int(rbp))
      e.code.put32 uint32(slotAddr(f, ins.a))
      e.testEAX()
    e.jccLabel(5, ins.label) # jne
  of hiExtractOk:
    e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a) + 8, typeSize(dstT))
  of hiExtractErr:
    let st = hp.slotTypes[ins.a]
    let src = if st.kind == tyResult and st.elem != nil and
                 st.elem.kind == tyVoid: slotAddr(f, ins.a)
              else: slotAddr(f, ins.a) + 8
    e.copyMem(slotAddr(f, ins.dst), src, typeSize(dstT))
  of hiRet:
    let retT = prog.syms[hp.symId].typ.ret
    if isAggregate(retT):
      e.movRM(rax, rbp, int32(-f.retPtrOff))
    else:
      e.xorEAX()
    e.leaveInstr()
    e.retInstr()
  of hiRetVal:
    let retT = prog.syms[hp.symId].typ.ret
    if isAggregate(retT):
      let base = int32(-f.retPtrOff)
      e.movEaxImm(0)
      e.storeScalar(base, prog.syms[hp.symId].typ.ret.elem, rax)
      e.movRM(rax, rbp, base)
      e.copyMem(base + 8, slotAddr(f, ins.a), typeSize(hp.slotTypes[ins.a]))
      e.movRM(rax, rbp, base)
    else:
      e.xorEAX()
    e.leaveInstr()
    e.retInstr()
  of hiRetErrFrom:
    let retT = prog.syms[hp.symId].typ.ret
    let srcT = hp.slotTypes[ins.a]
    let errAt = if srcT.kind == tyResult and srcT.elem != nil and
                   srcT.elem.kind == tyVoid: slotAddr(f, ins.a)
                else: slotAddr(f, ins.a) + 8
    if retT.kind == tyResult and retT.elem != nil and retT.elem.kind == tyVoid:
      e.movRM(rax, rbp, errAt)
    else:
      let base = int32(-f.retPtrOff)
      e.movEaxImm(1)
      e.rex(false, 0, int(rbp))
      e.code.add 0x89'u8
      e.modrm(2, 0, int(rbp))
      e.code.put32 uint32(base)
      e.copyMem(base + 8, errAt, 8)
      e.movRM(rax, rbp, base)
    e.leaveInstr()
    e.retInstr()
  of hiPathDestroy, hiDestroy:
    let t = if ins.op == hiDestroy: hp.slotTypes[ins.a] else: ins.typeRef
    let target = destroyTargetName(t)
    if target.len == 0:
      discard
    else:
      if ins.op == hiDestroy or (ins.path.len == 0 and not ins.rootPtr):
        e.leaRM(rcx, rbp, slotAddr(f, ins.a))
      elif ins.path.len == 0 and ins.rootPtr:
        e.loadScalar(rcx, slotAddr(f, ins.a), t)
      else:
        nativeFail("E-NATIVE-OP", "hiPathDestroy по вложенному пути не поддержан",
                   "этап 5: смещение поля в деструкторе")
      e.callSym(target, relocs)
  of hiConstWStr:
    nativeFail("E-NATIVE-OP", "hiConstWStr не поддержан нативным бэкендом",
               "этап 4: UTF-16-литералы")
  of hiUnary:
    let t = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), t)
    case ins.text
    of "-":
      e.rex(true, 0, int(rax))
      e.code.add 0xF7'u8
      e.code.add 0xD8'u8
    of "~":
      e.rex(true, 0, int(rax))
      e.code.add 0xF7'u8
      e.code.add 0xD0'u8
    of "not", "!":
      e.testEAX()
      e.code.add 0x0F'u8
      e.code.add 0x94'u8
      e.code.add 0xC0'u8
      e.rex(false, 0, int(rax))
      e.code.add 0x0F'u8
      e.code.add 0xB6'u8
      e.code.add 0xC0'u8
    else:
      nativeFail("E-NATIVE-OP", "унарная операция '" & ins.text &
                 "' не поддержана", "этап 5: батч hiUnary")
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiBinary:
    let t = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), t)
    e.loadScalar(rdx, slotAddr(f, ins.b), t)
    case ins.text
    of "+":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x01'u8; e.modrm(3, int(rdx), int(rax))
    of "-":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x29'u8; e.modrm(3, int(rdx), int(rax))
    of "*":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x0F'u8; e.code.add 0xAF'u8
      e.modrm(3, int(rax), int(rdx))
      e.movRR(rax, rdx)
    of "&":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x21'u8; e.modrm(3, int(rdx), int(rax))
    of "|":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x09'u8; e.modrm(3, int(rdx), int(rax))
    of "^":
      e.rex(true, int(rdx), int(rax)); e.code.add 0x31'u8; e.modrm(3, int(rdx), int(rax))
    of "==", "!=":
      e.rex(true, int(rdx), int(rax))
      e.code.add 0x39'u8
      e.modrm(3, int(rdx), int(rax))
      e.code.add 0x0F'u8
      e.code.add(if ins.text == "==": 0x94'u8 else: 0x95'u8)
      e.code.add 0xC0'u8
      e.rex(false, 0, int(rax))
      e.code.add 0x0F'u8
      e.code.add 0xB6'u8
      e.code.add 0xC0'u8
    else:
      nativeFail("E-NATIVE-OP", "бинарная операция '" & ins.text &
                 "' не поддержана", "этап 5: батч hiBinary")
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiStrLen:
    e.movRM(rax, rbp, slotAddr(f, ins.a) + 8)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiSizeof:
    e.movRI(rax, int64(typeSize(ins.typeRef)))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiAlignof:
    e.movRI(rax, int64(typeAlign(ins.typeRef)))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiOffsetof:
    var name = ""
    if ins.path.len > 0: name = ins.path[^1]
    let off = fieldOffset(ins.typeRef, name)
    if off < 0:
      nativeFail("E-NATIVE-OP", "offsetof: поле '" & name & "' не найдено",
                 "проверьте typeRef инструкции hiOffsetof")
    e.movRI(rax, int64(off))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiAddrSlot:
    e.leaRM(rax, rbp, slotAddr(f, ins.a))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiLoadPtr:
    let t = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), t)
    e.movRM(rax, rax, 0)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiStorePtr:
    let ptrT = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), ptrT)
    e.loadScalar(rdx, slotAddr(f, ins.c), dstT)
    e.movMR(rax, 0, rdx)
  of hiPrint:
    nativeFail("E-NATIVE-OP", "hiPrint не поддержан нативным бэкендом",
               "этап 5: печать частями")
  else:
    nativeFail("E-NATIVE-OP", "опкод " & $ins.op &
               " не поддержан нативным бэкендом (" &
               prog.syms[hp.symId].cname & ")",
               "этап 5: батчи опкодов; C-бэкенд остаётся рабочим путём")

proc emitProc(textSec: int; obj: var CoffObject; hp: HirProc; prog: Program) =
  let sym = prog.syms[hp.symId]
  let retT = sym.typ.ret
  var e = Emitter()
  e.labels = newSeq[int](max(1, hp.labelCount))
  var f = buildFrame(hp, retT)

  e.pushReg(rbp)
  e.movRR(rbp, rsp)
  e.subRSP(f.frameSize)
  # Слоты HIR в C инициализируются нулём — повторяем одной серией store.
  e.xorEAX()
  var z = 0
  while z < f.slotEnd:
    e.movMR(rbp, int32(-z - 8), rax)
    z += 8
  if f.retPtrOff > 0:
    e.movMR(rbp, int32(-f.retPtrOff), rcx)

  # Параметры: скрытый указатель возврата сдвигает регистры на один.
  var reg = if isAggregate(retT): 1 else: 0
  for i in 0 ..< hp.paramCount:
    if reg >= 4:
      nativeFail("E-NATIVE-ABI", "больше четырёх параметров в " & sym.cname,
                 "передача через стек ещё не реализована")
    let pt = hp.slotTypes[i]
    if isAggregate(pt):
      e.copyFromReg(slotAddr(f, i), argRegs[reg], 0, typeSize(pt))
    else:
      e.storeScalar(slotAddr(f, i), pt, argRegs[reg])
    inc reg

  var relocs: seq[tuple[off: int, sym: string]]
  for ins in hp.instrs:
    e.emitInstr(f, hp, ins, prog, relocs)

  # Финализация: патчи вперёд по меткам внутри процедуры.
  for fx in e.fixups:
    if fx.label < 0 or fx.label >= e.labels.len:
      nativeFail("E-NATIVE-OP", "переход на неизвестную метку",
                 "проверьте labelCount процедуры " & sym.cname)
    let target = e.labels[fx.label]
    let rel = int32(target - (fx.pos + 4))
    e.code.patch32(fx.pos, uint32(rel))

  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  for r in relocs:
    obj.addReloc(textSec, CoffReloc(offset: base + r.off, target: r.sym,
                                    kind: crkRel32))
  obj.addSymbol CoffSymbol(name: sym.cname, section: textSec + 1,
                           value: base, function: true, external: true)

# --- данные: литералы, таблица диагов, точка входа -------------------------

proc addCString(rdata: var CoffSection; obj: var CoffObject; name, s: string) =
  var symName = name
  if symName.len == 0:
    symName = "cvn_str_" & $rdata.data.len
  rdata.alignment = 8
  let at = rdata.data.len
  for c in s:
    rdata.data.add byte(c)
  rdata.data.add 0'u8
  obj.addSymbol CoffSymbol(name: symName, section: 0, value: at,
                           external: false)

proc emitData(obj: var CoffObject; prog: Program; diagSec, dataSec, rdataSec: int) =
  # Секции только по ссылке: локальная копия при записи обратно затёрла бы
  # релокации, добавленные после копирования.
  template rdata: untyped = obj.sections[rdataSec]
  template data: untyped = obj.sections[dataSec]
  var strSyms = newSeq[string](prog.strings.len)
  for i, s in prog.strings:
    let name = "cvn_strdata_" & $i
    var at = rdata.data.len
    for c in s:
      rdata.data.add byte(c)
    rdata.data.add 0'u8
    strSyms[i] = name
    obj.addSymbol CoffSymbol(name: name, section: rdataSec + 1, value: at,
                             external: false)
  # cvn_string-литералы: {ptr, len, cap, {vtable, state}}
  for i, s in prog.strings:
    var at = data.data.len
    data.data.put64 0
    data.data.put64 uint64(s.len)
    data.data.put64 uint64(s.len + 1)
    data.data.put64 0
    data.data.put64 0
    obj.addReloc(dataSec, CoffReloc(offset: at, target: strSyms[i],
                                    kind: crkAddr64))
    obj.addSymbol CoffSymbol(name: "cvn_slit_" & $i, section: dataSec + 1,
                             value: at, external: true)

  # Таблица происхождения ошибок: {origin, message} по 16 байт.
  var originSyms = newSeq[string](prog.errDiags.len)
  var msgSyms = newSeq[string](prog.errDiags.len)
  for i, d in prog.errDiags:
    if d.origin.len > 0:
      let name = "cvn_diag_origin_" & $i
      let at = rdata.data.len
      for c in d.origin:
        rdata.data.add byte(c)
      rdata.data.add 0'u8
      originSyms[i] = name
      obj.addSymbol CoffSymbol(name: name, section: rdataSec + 1, value: at,
                               external: false)
    if d.message.len > 0:
      let name = "cvn_diag_msg_" & $i
      let at = rdata.data.len
      for c in d.message:
        rdata.data.add byte(c)
      rdata.data.add 0'u8
      msgSyms[i] = name
      obj.addSymbol CoffSymbol(name: name, section: rdataSec + 1, value: at,
                               external: false)
  rdata.data.alignBytes(8)
  let diagAt = rdata.data.len
  for i in 0 ..< prog.errDiags.len:
    let entryAt = rdata.data.len
    rdata.data.put64 0
    rdata.data.put64 0
    if originSyms[i].len > 0:
      obj.addReloc(rdataSec, CoffReloc(offset: entryAt, target: originSyms[i],
                                       kind: crkAddr64))
    if msgSyms[i].len > 0:
      obj.addReloc(rdataSec, CoffReloc(offset: entryAt + 8, target: msgSyms[i],
                                       kind: crkAddr64))
  obj.addSymbol CoffSymbol(name: "cvn_diag_table", section: rdataSec + 1,
                           value: diagAt, external: true)
  rdata.data.alignBytes(4)
  let countAt = rdata.data.len
  rdata.data.put32 uint32(prog.errDiags.len)
  obj.addSymbol CoffSymbol(name: "cvn_diag_count", section: rdataSec + 1,
                           value: countAt, external: true)

  discard diagSec

proc emitEntry(obj: var CoffObject; textSec: int; entrySym: string;
               diagCount: int) =
  var e = Emitter()
  var relocs: seq[tuple[off: int, sym: string]]
  e.pushReg(rbp)
  e.movRR(rbp, rsp)
  e.subRSP(32)
  e.callSym("cvn_rt_init", relocs)
  e.leaRip(rcx, "cvn_diag_table", relocs)
  e.movEaxImm(int32(diagCount))
  e.movRR(rdx, rax)
  e.callSym("cvn_rt_set_diag_table", relocs)
  e.callSym(entrySym, relocs)
  e.testAX()
  e.jccLabel(5, 0) # jne -> ошибка (метка 0)
  e.xorEAX()
  e.leaveInstr()
  e.retInstr()
  e.labels = newSeq[int](1)
  e.labels[0] = e.code.len
  e.movRR(rcx, rax)
  e.callSym("cvn_rt_report_error", relocs)
  e.movEaxImm(1)
  e.leaveInstr()
  e.retInstr()
  for fx in e.fixups:
    let rel = int32(e.labels[fx.label] - (fx.pos + 4))
    e.code.patch32(fx.pos, uint32(rel))
  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  for r in relocs:
    obj.addReloc(textSec, CoffReloc(offset: base + r.off, target: r.sym,
                                    kind: crkRel32))
  obj.addSymbol CoffSymbol(name: "main", section: textSec + 1,
                           value: base, function: true, external: true)

# --- точка входа API -------------------------------------------------------

proc entryProcCName*(prog: Program): string =
  for m in prog.modules:
    if m.isEntry:
      for sym in prog.procs:
        if sym.id >= 0 and sym.kind == skProc and sym.name == "main" and
           sym.modulePath == m.path:
          return sym.cname
  # fallback: первый proc с именем main
  for sym in prog.procs:
    if sym.name == "main" and sym.typ != nil:
      return sym.cname
  ""

proc emitNativeObject*(prog: Program; hirs: seq[HirProc]): string =
  if prog.opts.lib:
    nativeFail("E-NATIVE-UNSUPPORTED", "нативный бэкенд пока не собирает DLL",
               "режим --lib остаётся на C-бэкенде")
  var obj = CoffObject()
  let textSec = obj.addSection(codeSection())
  let rdataSec = obj.addSection(rdataSection())
  let dataSec = obj.addSection(dataSection())
  for hp in hirs:
    emitProc(textSec, obj, hp, prog)
  obj.emitData(prog, -1, dataSec, rdataSec)
  let entrySym = entryProcCName(prog)
  if entrySym.len == 0:
    nativeFail("E-NATIVE-UNSUPPORTED", "в программе нет процедуры main",
               "точка входа генерируется для main")
  obj.emitEntry(textSec, entrySym, prog.errDiags.len)
  result = obj.build()


