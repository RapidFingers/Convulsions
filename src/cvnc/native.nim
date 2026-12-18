## Нативный кодоген: HIR -> x64 машинный код в COFF-объекте.
##
## Регистрового аллокатора нет: каждый слот HIR получает фиксированное
## смещение на стеке, поэтому эмиссия — один проход без пересканирования.
## Соглашение MS x64: rcx/rdx/r8/r9, 32 байта shadow space, агрегаты
## больше 8 байт передаются указателем на копию, возвращаются через
## скрытый указатель (rcx) и rax.

import std/[strutils, tables, sets, algorithm]
import types, symbols, sema, hir, options, diag, coff, progress, threads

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
  ## Тень под [rsp..rsp+32) на момент `call`: MS x64 требует её у каждого
  ## вызова, а отдельного резерва под неё нет — это зазор между rsp и нижним
  ## краем scratch-области кадра (buildFrame). Инвариант проверяется в
  ## ensureScratch: frameSize - scratchBase >= SHADOW_SPACE.
  SHADOW_SPACE = 32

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
    ("cvn_socket", 24, 8),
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
  of tyEnum: 8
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
  of tyEnum: 8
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

proc isUnsignedType(t: Type): bool =
  ## Беззнаковая арифметика: div/shr и seta/setb вместо idiv/sar/setg.
  if t == nil:
    return false
  case t.kind
  of tyChar, tyBool: true
  of tyIntN: not t.intSigned
  of tyPointer, tyPtr, tyTask, tyProc: true
  of tyDistinct: isUnsignedType(t.elem)
  else: false

type
  TypeClass* = enum
    tcInt, tcUint, tcFloat, tcPtr, tcBool, tcOther

proc classify(t: Type): TypeClass =
  ## Категория операнда: единственное место, где решается, какой класс
  ## инструкций эмитить. hiBinary/hiUnary/hiConv обязаны спрашивать здесь,
  ## а не выводить класс из текста операции — иначе float молча уходит
  ## в целочисленные инструкции.
  if t == nil: return tcInt
  case t.kind
  of tyFloat: tcFloat
  of tyBool: tcBool
  of tyPtr, tyPointer, tyTask, tyProc, tyString, tyWString: tcPtr
  of tyInt, tyIntN, tyChar, tyRune, tyEnum:
    if isUnsignedType(t): tcUint else: tcInt
  of tyDistinct: classify(t.elem)
  else: tcOther

proc guardFloatSignature(cname: string; params: seq[Type]; retT: Type) =
  ## float в сигнатуре требует xmm-ABI, которой у бэкенда пока нет: отвечаем
  ## громко, а не передаём биты в целочисленных регистрах (rcx/rdx) или
  ## читаем возврат из rax, где лежит не значение.
  if classify(retT) == tcFloat:
    nativeFail("E-NATIVE-FLOAT", "float-возврат " & cname & " не поддержан",
               "нативный бэкенд пока не передаёт float в xmm-регистрах")
  for i, pt in params:
    if classify(pt) == tcFloat:
      nativeFail("E-NATIVE-FLOAT",
                 "float-параметр #" & $(i + 1) & " (" & cname & ") не поддержан",
                 "нативный бэкенд пока не передаёт float в xmm-регистрах")

proc fieldOffset*(t: Type; name: string): int =
  var off = 0
  for fld in t.fields:
    off = alignTo(off, typeAlign(fld.typ))
    if fld.name == name:
      return off
    off += typeSize(fld.typ)
  -1

proc jsonDescSymbol(t: Type): string =
  if t == nil: return "cvn_json_int"
  case t.kind
  of tyInt: "cvn_json_int"
  of tyBool: "cvn_json_bool"
  of tyString: "cvn_json_string"
  else: "cvn_jd_" & cSanitize(t.cname)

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

proc callReg(e: var Emitter; r: Reg) =
  e.rex(false, 0, int(r))
  e.code.add 0xFF'u8
  e.modrm(3, 2, int(r))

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

proc popReg(e: var Emitter; r: Reg) =
  if int(r) >= 8: e.code.add 0x41'u8
  e.code.add byte(0x58 + (int(r) and 7))

proc subRSP(e: var Emitter; n: int) =
  e.rex(true, 0, int(rsp))
  e.code.add 0x81'u8
  e.code.add 0xEC'u8
  e.code.put32 uint32(n)

proc movEaxImm(e: var Emitter; v: int32) =
  e.code.add 0xB8'u8
  e.code.put32 uint32(v)

proc signedNarrow(t: Type): bool =
  ## Знаковые узкие типы при загрузке в 64-битный регистр требуют movsx/movsxd:
  ## movzx дал бы 0xFFFFFFFB вместо -5 и ломал форматирование/сравнения.
  t != nil and t.kind == tyIntN and t.intSigned

proc loadScalar(e: var Emitter; reg: Reg; disp: int32; t: Type) =
  let size = typeSize(t)
  let sg = signedNarrow(t)
  if size == 1:
    e.rex(sg, int(reg), int(rbp))
    e.code.add 0x0F'u8
    e.code.add(if sg: 0xBE'u8 else: 0xB6'u8)
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 2:
    e.rex(sg, int(reg), int(rbp))
    e.code.add 0x0F'u8
    e.code.add(if sg: 0xBF'u8 else: 0xB7'u8)
    e.modrm(2, int(reg), int(rbp))
    e.code.put32 uint32(disp)
  elif size == 4:
    e.rex(sg, int(reg), int(rbp))
    e.code.add(if sg: 0x63'u8 else: 0x8B'u8)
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

# --- SSE: скалярные float в xmm0/xmm1 --------------------------------------

proc sseLoad(e: var Emitter; xmm: int; disp: int32; size: int) =
  e.code.add(if size == 4: 0xF3'u8 else: 0xF2'u8)
  e.code.add 0x0F'u8
  e.code.add 0x10'u8
  e.modrm(2, xmm, int(rbp))
  e.code.put32 uint32(disp)

proc sseStore(e: var Emitter; disp: int32; size: int; xmm: int) =
  e.code.add(if size == 4: 0xF3'u8 else: 0xF2'u8)
  e.code.add 0x0F'u8
  e.code.add 0x11'u8
  e.modrm(2, xmm, int(rbp))
  e.code.put32 uint32(disp)

proc sseArith(e: var Emitter; opc: byte; size: int) =
  ## xmm0 = xmm0 <op> xmm1 (opc: 58 add, 5C sub, 59 mul, 5E div).
  e.code.add(if size == 4: 0xF3'u8 else: 0xF2'u8)
  e.code.add 0x0F'u8
  e.code.add opc
  e.modrm(3, 0, 1)

proc sseComis(e: var Emitter; size: int) =
  ## Флаги по xmm0 относительно xmm1; PF=1 означает «неупорядочено» (NaN).
  discard size
  e.code.add 0x66'u8
  e.code.add 0x0F'u8
  e.code.add 0x2E'u8
  e.modrm(3, 0, 1)

proc setccReg(e: var Emitter; cc, rm: int) =
  e.code.add 0x0F'u8
  e.code.add byte(0x90 + cc)
  e.modrm(3, 0, rm)

proc movzxEAXAL(e: var Emitter) =
  e.code.add 0x0F'u8
  e.code.add 0xB6'u8
  e.code.add 0xC0'u8

proc emitFloatCompare(e: var Emitter; text: string; size: int) =
  ## a в xmm0, b в xmm1; результат 0/1 в al.
  ## ucomisd выставляет CF=1 и на NaN, поэтому "<" и "<=" дополнительно
  ## требуют PF=0, "==" требует PF=0, а "!=" наоборот истинно при PF=1.
  e.sseComis(size)
  case text
  of "==":
    e.setccReg(4, 0)   # sete al
    e.setccReg(0xB, 1) # setnp cl
    e.code.add 0x20'u8; e.code.add 0xC8'u8 # and al, cl
  of "!=":
    e.setccReg(5, 0)   # setne al
    e.setccReg(0xA, 1) # setp cl
    e.code.add 0x08'u8; e.code.add 0xC8'u8 # or al, cl
  of "<":
    e.setccReg(2, 0); e.setccReg(0xB, 1)
    e.code.add 0x20'u8; e.code.add 0xC8'u8
  of "<=":
    e.setccReg(6, 0); e.setccReg(0xB, 1)
    e.code.add 0x20'u8; e.code.add 0xC8'u8
  of ">":
    e.setccReg(7, 0)   # seta: на NaN CF=1, поэтому ложно
  of ">=":
    e.setccReg(3, 0)   # setae
  else:
    nativeFail("E-NATIVE-FLOAT", "сравнение '" & text & "' не определено для float",
               "нативный бэкенд: только ==, !=, <, <=, >, >=")

proc cvtFloatToInt(e: var Emitter; size: int) =
  ## rax = (int64)xmm0 с усечением к нулю.
  e.code.add(if size == 4: 0xF3'u8 else: 0xF2'u8)
  e.rex(true, int(rax), 0)
  e.code.add 0x0F'u8
  e.code.add 0x2C'u8
  e.modrm(3, int(rax), 0)

proc cvtIntToFloat(e: var Emitter; size: int) =
  ## xmm0 = (float|double)rax, источник — знаковый int64.
  e.code.add(if size == 4: 0xF3'u8 else: 0xF2'u8)
  e.rex(true, 0, int(rax))
  e.code.add 0x0F'u8
  e.code.add 0x2A'u8
  e.modrm(3, 0, int(rax))

proc cvtFloatWidth(e: var Emitter; fromSize: int) =
  ## float32 <-> float64 по 0F 5A (cvtss2sd / cvtsd2ss).
  e.code.add(if fromSize == 4: 0xF3'u8 else: 0xF2'u8)
  e.code.add 0x0F'u8
  e.code.add 0x5A'u8
  e.code.add 0xC0'u8

proc movqXmmFromRax(e: var Emitter; xmm: int) =
  e.code.add 0x66'u8
  e.rex(true, xmm, int(rax))
  e.code.add 0x0F'u8
  e.code.add 0x6E'u8
  e.modrm(3, xmm, int(rax))

proc xorSignMask(e: var Emitter; size: int) =
  ## xmm0 ^= xmm1: смена знакового бита вместо дополнения до двух.
  if size == 4:
    e.code.add 0x0F'u8; e.code.add 0x57'u8            # xorps
  else:
    e.code.add 0x66'u8; e.code.add 0x0F'u8; e.code.add 0x57'u8 # xorpd
  e.modrm(3, 0, 1)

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

proc xorReg(e: var Emitter; r: Reg) =
  e.rex(false, int(r), int(r))
  e.code.add 0x31'u8
  e.modrm(3, int(r), int(r))

proc storeDwordAt(e: var Emitter; base: Reg; off: int32; reg: Reg) =
  e.rex(false, int(reg), int(base))
  e.code.add 0x89'u8
  e.modrm(2, int(reg), int(base))
  e.code.put32 uint32(off)

proc addRegImm(e: var Emitter; reg: Reg; imm: int) =
  if imm == 0: return
  e.rex(true, 0, int(reg))
  e.code.add 0x81'u8
  e.modrm(3, 0, int(reg))
  e.code.put32 uint32(imm)

proc movMRSP(e: var Emitter; disp: int32; reg: Reg) =
  ## [rsp+disp] = reg; SIB нужен, потому что rsp не кодируется в rm.
  e.rex(true, int(reg), 0)
  e.code.add 0x89'u8
  e.modrm(2, int(reg), 4)
  e.code.add 0x24'u8
  e.code.put32 uint32(disp)

proc addRSP(e: var Emitter; n: int) =
  e.rex(true, 0, int(rsp))
  e.code.add 0x81'u8
  e.code.add 0xC4'u8
  e.code.put32 uint32(n)

proc loadAtReg(e: var Emitter; reg, base: Reg; off: int32; t: Type) =
  let size = typeSize(t)
  let sg = signedNarrow(t)
  if size == 1:
    e.rex(sg, int(reg), int(base))
    e.code.add 0x0F'u8
    e.code.add(if sg: 0xBE'u8 else: 0xB6'u8)
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  elif size == 2:
    e.rex(sg, int(reg), int(base))
    e.code.add 0x0F'u8
    e.code.add(if sg: 0xBF'u8 else: 0xB7'u8)
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  elif size == 4:
    e.rex(sg, int(reg), int(base))
    e.code.add(if sg: 0x63'u8 else: 0x8B'u8)
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  else:
    e.movRM(reg, base, off)

proc storeAtReg(e: var Emitter; base: Reg; off: int32; t: Type; reg: Reg) =
  let size = typeSize(t)
  if size == 1:
    e.rex(false, int(reg), int(base))
    e.code.add 0x88'u8
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  elif size == 2:
    e.code.add 0x66'u8
    e.rex(false, int(reg), int(base))
    e.code.add 0x89'u8
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  elif size == 4:
    e.rex(false, int(reg), int(base))
    e.code.add 0x89'u8
    e.modrm(2, int(reg), int(base))
    e.code.put32 uint32(off)
  else:
    e.movMR(base, off, reg)

proc copyToRegPtr(e: var Emitter; dstReg: Reg; dstOff, srcDisp: int32; size: int) =
  ## [dstReg+dstOff] <- слот rbp; временный r11.
  var done = 0
  while done + 8 <= size:
    e.movRM(r11, rbp, srcDisp + int32(done))
    e.movMR(dstReg, dstOff + int32(done), r11)
    done += 8
  while done < size:
    e.rex(false, int(r11), int(rbp))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.modrm(2, int(r11), int(rbp))
    e.code.put32 uint32(srcDisp + int32(done))
    e.rex(false, int(r11), int(dstReg))
    e.code.add 0x88'u8
    e.modrm(2, int(r11), int(dstReg))
    e.code.put32 uint32(dstOff + int32(done))
    inc done

proc copyRegToRegPtr(e: var Emitter; dstReg: Reg; dstOff: int32;
                     srcReg: Reg; size: int) =
  ## [dstReg+dstOff] <- [srcReg]; временный r11.
  var done = 0
  while done + 8 <= size:
    e.movRM(r11, srcReg, int32(done))
    e.movMR(dstReg, dstOff + int32(done), r11)
    done += 8
  while done < size:
    e.rex(false, int(r11), int(srcReg))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.modrm(2, int(r11), int(srcReg))
    e.code.put32 uint32(done)
    e.rex(false, int(r11), int(dstReg))
    e.code.add 0x88'u8
    e.modrm(2, int(r11), int(dstReg))
    e.code.put32 uint32(dstOff + int32(done))
    inc done

proc zeroMemAt(e: var Emitter; base: Reg; off, size: int) =
  e.xorEAX()
  var done = 0
  while done + 8 <= size:
    e.movMR(base, int32(off + done), rax)
    done += 8
  while done < size:
    e.rex(false, int(rax), int(base))
    e.code.add 0x88'u8
    e.modrm(2, int(rax), int(base))
    e.code.put32 uint32(off + done)
    inc done

proc fieldType(t: Type; name: string): Type =
  if t == nil or t.kind != tyObject:
    return nil
  for fld in t.fields:
    if fld.name == name:
      return fld.typ
  nil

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
  result.scratchBase = alignTo(cursor, 16) + 4096
  # frameSize - scratchBase — это и есть shadow space под [rsp..rsp+32):
  # scratch-область начинается сразу за ней, поэтому вызовы кладут тень в
  # низ кадра, а стековые аргументы — в верх зазора.
  result.frameSize = alignTo(result.scratchBase + SHADOW_SPACE, 16)

proc scratchAddr(f: Frame; used: int): int32 =
  int32(-(f.scratchBase - used))

proc ensureScratch(f: var Frame; size: int): int32 =
  if f.scratchUsed + alignTo(size, 8) > 4080:
    nativeFail("E-NATIVE-FRAME", "временная область вызова переполнена",
               "уменьшите число агрегатных аргументов или расширьте scratch")
  # Контракт кадра: между rsp и нижним краем scratch обязан оставаться
  # shadow space. Если раскладка когда-нибудь съест зазор, вызовы начнут
  # портить scratch предыдущей инструкции — лучше упасть здесь.
  doAssert f.frameSize - f.scratchBase >= SHADOW_SPACE,
    "shadow space съеден раскладкой кадра"
  result = f.scratchAddr(f.scratchUsed)
  f.scratchUsed += alignTo(size, 8)

# --- трансляция инструкций -------------------------------------------------

proc paramTypeOf(callee: Symbol; i: int): Type =
  if callee != nil and callee.typ != nil and i < callee.typ.params.len:
    return callee.typ.params[i]
  nil

proc paramIsVar(callee: Symbol; i: int): bool =
  ## `var`-параметр: в сигнатуре лежит тип значения, а по факту идёт указатель
  ## на изменяемый слот (так его и сохраняет пролог кале).
  callee != nil and callee.typ != nil and i < callee.typ.paramVars.len and
    callee.typ.paramVars[i]

proc paramTypeOfCall(callee: Symbol; i: int; argSlotType: Type): Type =
  ## var-параметр или слот-указатель на агрегат: по факту передаётся адрес,
  ## поэтому копировать агрегат нельзя. Второе условие страхует инстанциации
  ## дженериков, у которых теряется paramVars.
  if paramIsVar(callee, i):
    return nil
  let pt = paramTypeOf(callee, i)
  if pt != nil and isAggregate(pt) and argSlotType != nil and
     argSlotType.kind in {tyPtr, tyPointer}:
    return nil
  pt

proc emitCallInstr(e: var Emitter; f: var Frame; hp: HirProc; ins: HirInstr;
                   prog: Program; relocs: var seq[tuple[off: int, sym: string]]) =
  let callee = prog.syms[ins.symId]
  let retT = callee.typ.ret
  guardFloatSignature(callee.cname, callee.typ.params, retT)
  let hidden = isAggregate(retT)
  var physical = 0
  var copies = newSeq[int32](ins.args.len)
  # 0. Стек-аргументы (сверх четырёх регистров) — выше shadow space, поэтому
  #    под них заранее освобождается выровненная область под rsp.
  var stackCount = 0
  let hiddenRet = isAggregate(retT)
  for i in 0 ..< ins.args.len:
    if (if hiddenRet: 1 else: 0) + i >= 4:
      inc stackCount
  var stackBytes = 0
  if stackCount > 0:
    stackBytes = alignTo(8 * stackCount, 16)
    e.subRSP(stackBytes)
  # 1. Copies of aggregate args: registers still hold no values.

  for i, a in ins.args:
    let pt = paramTypeOfCall(callee, i, hp.slotTypes[a])
    if isAggregate(pt):
      let size = typeSize(pt)
      let at = f.ensureScratch(size)
      e.copyMem(at, slotAddr(f, a), size)
      copies[i] = at
  # 2. Hidden return buffer and the arguments themselves.
  var retAt: int32 = 0
  if hidden:
    retAt = f.ensureScratch(typeSize(retT))
    e.leaRM(argRegs[0], rbp, retAt)
    physical = 1
  for i, a in ins.args:
    let pt = paramTypeOfCall(callee, i, hp.slotTypes[a])
    if physical >= 4:
      let slot = int32(32 + 8 * (physical - 4))
      if isAggregate(pt):
        e.leaRM(r10, rbp, copies[i])
        e.movMRSP(slot, r10)
      else:
        e.loadScalar(rax, slotAddr(f, a), pt)
        e.movMRSP(slot, rax)
    elif isAggregate(pt):
      e.leaRM(argRegs[physical], rbp, copies[i])
    else:
      e.loadScalar(argRegs[physical], slotAddr(f, a), pt)
    inc physical
  e.callSym(callee.cname, relocs)
  if stackBytes > 0:
    e.addRSP(stackBytes)
  if hidden:
    if ins.dst >= 0:
      e.copyMem(slotAddr(f, ins.dst), retAt, typeSize(retT))
  elif retT.kind != tyVoid and ins.dst >= 0:
    e.storeScalar(slotAddr(f, ins.dst), retT, rax)

proc emitCallPtrInstr(e: var Emitter; f: var Frame; hp: HirProc; ins: HirInstr;
                      relocs: var seq[tuple[off: int, sym: string]]) =
  ## Косвенный вызов: цель в r11 (подготовка аргументов его не трогает).
  let ft = ins.typeRef
  let retT = if ft != nil: ft.ret else: nil
  if ft != nil:
    guardFloatSignature("косвенный вызов", ft.params, retT)
  let hidden = isAggregate(retT)
  var physical = 0
  var copies = newSeq[int32](ins.args.len)
  var stackCount = 0
  for i in 0 ..< ins.args.len:
    if (if hidden: 1 else: 0) + i >= 4:
      inc stackCount
  var stackBytes = 0
  if stackCount > 0:
    stackBytes = alignTo(8 * stackCount, 16)
    e.subRSP(stackBytes)
  e.loadScalar(r11, slotAddr(f, ins.a), hp.slotTypes[ins.a])
  for i, a in ins.args:
    let pt = if (ft != nil and i < ft.paramVars.len and ft.paramVars[i]) or
                (ft != nil and i < ft.params.len and ft.params[i] != nil and
                 isAggregate(ft.params[i]) and hp.slotTypes[a] != nil and
                 hp.slotTypes[a].kind in {tyPtr, tyPointer}): nil
             elif ft != nil and i < ft.params.len: ft.params[i] else: nil
    if isAggregate(pt):
      let size = typeSize(pt)
      let at = f.ensureScratch(size)
      e.copyMem(at, slotAddr(f, a), size)
      copies[i] = at
  var retAt: int32 = 0
  if hidden:
    retAt = f.ensureScratch(typeSize(retT))
    e.leaRM(argRegs[0], rbp, retAt)
    physical = 1
  for i, a in ins.args:
    let pt = if (ft != nil and i < ft.paramVars.len and ft.paramVars[i]) or
                (ft != nil and i < ft.params.len and ft.params[i] != nil and
                 isAggregate(ft.params[i]) and hp.slotTypes[a] != nil and
                 hp.slotTypes[a].kind in {tyPtr, tyPointer}): nil
             elif ft != nil and i < ft.params.len: ft.params[i] else: nil
    if physical >= 4:
      let slot = int32(32 + 8 * (physical - 4))
      if isAggregate(pt):
        e.leaRM(r10, rbp, copies[i])
        e.movMRSP(slot, r10)
      else:
        e.loadScalar(rax, slotAddr(f, a), pt)
        e.movMRSP(slot, rax)
    elif isAggregate(pt):
      e.leaRM(argRegs[physical], rbp, copies[i])
    else:
      e.loadScalar(argRegs[physical], slotAddr(f, a), pt)
    inc physical
  e.callReg(r11)
  if stackBytes > 0:
    e.addRSP(stackBytes)
  if hidden:
    if ins.dst >= 0:
      e.copyMem(slotAddr(f, ins.dst), retAt, typeSize(retT))
  elif retT != nil and retT.kind != tyVoid and ins.dst >= 0:
    e.storeScalar(slotAddr(f, ins.dst), retT, rax)

# --- задачи: env-структура спавн-сайта, точка входа и await -------------------

proc spawnArgTypes(prog: Program; symId: int): seq[Type] =
  if symId >= 0 and symId < prog.syms.len and prog.syms[symId].typ != nil:
    return prog.syms[symId].typ.params

proc spawnEnvLayout(argTypes: seq[Type]): tuple[offs: seq[int], size: int] =
  var off = 0
  var offs = newSeq[int](argTypes.len)
  for i, t in argTypes:
    off = alignTo(off, min(8, max(1, typeAlign(t))))
    offs[i] = off
    off += max(1, typeSize(t))
  result = (offs, alignTo(off, 8))

proc emitUnwind(obj: var CoffObject; xdataSec, pdataSec, textSec: int;
                cname: string; funcEnd, cPush, cSetFp, cAlloc, frameSize: int) =
  ## UNWIND_INFO в .xdata и RUNTIME_FUNCTION в .pdata: без них x64-SEH
  ## (longjmp, исключения) не умеет разворачивать наши кадры.
  obj.sections[xdataSec].data.alignBytes(4)
  let at = obj.sections[xdataSec].data.len
  var body = newSeq[byte]()
  body.add 0x01'u8                       # Version=1, Flags=0
  body.add byte(cAlloc and 0xFF)         # SizeOfProlog
  # Слотов пять (3 ALLOC_LARGE + SET_FPREG + PUSH_NONVOL), и CountOfCodes
  # считает только реальные коды: паддинг до кратности 4 байтам идёт следом
  # и в счёт не входит — так же эмитит gcc/mingw, чьи кадры линкуются рядом.
  body.add 5'u8                          # CountOfCodes (3 кода + 2 слота размера)
  body.add 0x05'u8                       # FrameRegister=rbp, FrameOffset=0
  # UWOP_ALLOC_LARGE, OpInfo=1: размер в байтах в следующих двух слотах.
  body.add byte(cAlloc and 0xFF)
  body.add 0x11'u8
  body.put32 uint32(frameSize)
  # UWOP_SET_FPREG (rbp).
  body.add byte(cSetFp and 0xFF)
  body.add 0x03'u8
  # UWOP_PUSH_NONVOL rbp.
  body.add byte(cPush and 0xFF)
  body.add 0x50'u8
  obj.sections[xdataSec].data.add body
  obj.addSymbol CoffSymbol(name: "cvn_ux_" & cname, section: xdataSec + 1,
                           value: at, external: false)

  obj.sections[pdataSec].data.alignBytes(4)
  let pAt = obj.sections[pdataSec].data.len
  obj.sections[pdataSec].data.put32 0'u32
  obj.sections[pdataSec].data.put32 0'u32
  obj.sections[pdataSec].data.put32 0'u32
  obj.addReloc(pdataSec, CoffReloc(offset: pAt, target: cname, kind: crkAddr32Nb))
  obj.addReloc(pdataSec, CoffReloc(offset: pAt + 4, target: cname & "$end",
                                   kind: crkAddr32Nb))
  obj.addReloc(pdataSec, CoffReloc(offset: pAt + 8,
                                   target: "cvn_ux_" & cname, kind: crkAddr32Nb))

proc emitSpawnThunk(textSec, xdataSec, pdataSec: int; obj: var CoffObject; prog: Program;
                    siteId, calleeId: int) =
  ## Точка входа задачи: MS x64 void(void *env). Раскладывает аргументы из env
  ## по регистрам/стеку, вызывает тело и отдаёт результат рантайму.
  let callee = prog.syms[calleeId]
  let retT = callee.typ.ret
  let argTypes = callee.typ.params
  guardFloatSignature("спавн " & callee.cname, argTypes, retT)
  let lay = spawnEnvLayout(argTypes)
  let retSize = typeSize(retT)
  var physical = if isAggregate(retT): 1 else: 0
  var stackCount = 0
  for i in 0 ..< argTypes.len:
    if physical + i >= 4: inc stackCount
  let stackBytes = alignTo(8 * stackCount, 16)
  let localSize = alignTo(max(retSize, 8), 8)
  let frameSize = alignTo(32 + stackBytes + localSize, 16)
  let retDisp = int32(32 + stackBytes - frameSize)
  var e = Emitter()
  var relocs: seq[tuple[off: int, sym: string]]
  e.pushReg(rbp)
  let cPush = e.code.len
  e.movRR(rbp, rsp)
  let cSetFp = e.code.len
  # Кадр туннеля может перевалить страницу (env-копия + стековые аргументы +
  # локаль результата) — проба стека обязана быть до sub rsp, иначе первое
  # касание дна кадра уйдёт в guard page.
  if frameSize >= 4096:
    e.movRI(rax, int64(frameSize))
    e.callSym("___chkstk_ms", relocs)
  e.subRSP(frameSize)
  let cAlloc = e.code.len
  e.movRR(r10, rcx)
  var reg = 0
  if isAggregate(retT):
    e.leaRM(argRegs[0], rbp, retDisp)
    reg = 1
  for i, t in argTypes:
    let ao = int32(lay.offs[i])
    if reg >= 4:
      let slot = int32(32 + 8 * (reg - 4))
      if isAggregate(t):
        e.leaRM(rax, r10, ao)
      else:
        e.loadAtReg(rax, r10, ao, t)
      e.movMRSP(slot, rax)
    elif isAggregate(t):
      e.leaRM(argRegs[reg], r10, ao)
    else:
      e.loadAtReg(argRegs[reg], r10, ao, t)
    inc reg
  e.callSym(callee.cname, relocs)
  if retSize > 0:
    if isAggregate(retT):
      e.leaRM(rcx, rbp, retDisp)
    else:
      e.movMR(rbp, retDisp, rax)
      e.leaRM(rcx, rbp, retDisp)
    e.movRI(rdx, int64(retSize))
    e.callSym("cvn_task_finish_current", relocs)
  e.leaveInstr()
  e.retInstr()
  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  for r in relocs:
    obj.addReloc(textSec, CoffReloc(offset: base + r.off, target: r.sym,
                                    kind: crkRel32))
  obj.addSymbol CoffSymbol(name: "cvn_spawn_entry_" & $siteId,
                           section: textSec + 1, value: base,
                           function: true, external: true)
  let funcEnd = obj.sections[textSec].data.len
  obj.addSymbol CoffSymbol(name: "cvn_spawn_entry_" & $siteId & "$end",
                           section: textSec + 1, value: funcEnd,
                           function: true, external: false)
  obj.emitUnwind(xdataSec, pdataSec, textSec, "cvn_spawn_entry_" & $siteId,
                 funcEnd, cPush, cSetFp, cAlloc, frameSize)

proc spawnCallArgs(prog: Program; hp: HirProc; ins: HirInstr): (int, int) =
  ## (noLock, stackless) для cvn_task_spawn_typed.
  let noLock = if (hp.symId, ins.siteId) in prog.parallelSites: 1 else: 0
  let stackless = if ins.symId >= 0 and ins.symId in prog.pureProcs: 1 else: 0
  (noLock, stackless)

proc detachStatus(hp: HirProc; dst: int): bool =
  ## Хендл нигде не ожидается -> `discard spawn`: задачу отпускает рантайм.
  var movSrc = initTable[int, int]()
  for k in hp.instrs:
    if k.op == hiMov and k.dst >= 0 and k.a >= 0:
      movSrc[k.dst] = k.a
  var awaited = initHashSet[int]()
  for k in hp.instrs:
    if k.op == hiAwait and k.a >= 0:
      var cur = k.a
      var guard = 0
      while cur >= 0 and guard < 16:
        awaited.incl cur
        if not movSrc.hasKey(cur): break
        cur = movSrc[cur]
        inc guard
  result = dst notin awaited

proc newLabel(e: var Emitter): int =
  e.labels.add 0
  e.labels.len - 1

proc internString(obj: var CoffObject; rdataSec: int; s: string;
                  n: var int): string =
  ## Строка C-уровня в .rdata со статическим символом (assert, тег объекта).
  if s.len == 0:
    return ""
  let name = "cvn_nstr_" & $n
  inc n
  let at = obj.sections[rdataSec].data.len
  for c in s:
    obj.sections[rdataSec].data.add byte(c)
  obj.sections[rdataSec].data.add 0'u8
  obj.addSymbol CoffSymbol(name: name, section: rdataSec + 1, value: at,
                           external: false)
  name

proc emitAddrPath(e: var Emitter; f: Frame; hp: HirProc; ins: HirInstr;
                  reg: Reg) =
  ## Адрес значения по пути полей: слот, затем статические смещения.
  if ins.path.len == 0 and not ins.rootPtr:
    e.leaRM(reg, rbp, slotAddr(f, ins.a))
    return
  var cur = hp.slotTypes[ins.a]
  if ins.rootPtr:
    e.movRM(reg, rbp, slotAddr(f, ins.a))
    if cur != nil:
      cur = cur.elem
  else:
    e.leaRM(reg, rbp, slotAddr(f, ins.a))
  for name in ins.path:
    if cur == nil or cur.kind != tyObject:
      nativeFail("E-NATIVE-OP", "путь к полю по не-объекту",
                 "проверьте типы HIR процесса #" & $hp.symId)
    let off = fieldOffset(cur, name)
    if off < 0:
      nativeFail("E-NATIVE-OP", "поле не найдено: " & name,
                 "проверьте раскладку объекта " & cur.cname)
    e.addRegImm(reg, off)
    cur = fieldType(cur, name)

proc emitDbgDestroyBegin(e: var Emitter; f: Frame; hp: HirProc; ins: HirInstr;
                         t: Type; typeSym, whereSym: string;
                         relocs: var seq[tuple[off: int, sym: string]]) =
  ## Обвязка debug-аллокатора перед destroy — как в C-бэкенде (cgen, hiDestroy):
  ## check_destroy называет освобождённый блок, destroy_site запоминает место
  ## вызова, destroy_begin ловит повторный destroy по отравленной памяти.
  e.emitAddrPath(f, hp, ins, r10)
  e.movRR(rcx, r10)
  if typeSym.len > 0: e.leaRip(rdx, typeSym, relocs) else: e.xorReg(rdx)
  if whereSym.len > 0: e.leaRip(r8, whereSym, relocs) else: e.xorReg(r8)
  e.callSym("cvn_dbg_check_destroy", relocs)
  if whereSym.len > 0: e.leaRip(rcx, whereSym, relocs) else: e.xorReg(rcx)
  e.callSym("cvn_dbg_destroy_site", relocs)
  e.emitAddrPath(f, hp, ins, r10)
  e.movRR(rcx, r10)
  e.movRI(rdx, int64(typeSize(t)))
  if typeSym.len > 0: e.leaRip(r8, typeSym, relocs) else: e.xorReg(r8)
  e.callSym("cvn_dbg_destroy_begin", relocs)

proc emitDbgDestroyEnd(e: var Emitter; f: Frame; hp: HirProc; ins: HirInstr;
                       t: Type; typeSym: string;
                       relocs: var seq[tuple[off: int, sym: string]]) =
  ## Отравляем только первые 8 байт: destroy_begin проверяет ровно их, а полная
  ## заливка структуры ломает поля-флаги (bool из 0xDD читается как true, и
  ## table.clearAll повторно уничтожает уже удалённую запись).
  var n = typeSize(t)
  if n > 8: n = 8
  e.emitAddrPath(f, hp, ins, r10)
  e.movRR(rcx, r10)
  e.movRI(rdx, int64(n))
  if typeSym.len > 0: e.leaRip(r8, typeSym, relocs) else: e.xorReg(r8)
  e.callSym("cvn_dbg_destroy_end", relocs)

proc initAt(e: var Emitter; t: Type; base: Reg; off: int;
            relocs: var seq[tuple[off: int, sym: string]]) =
  ## Инициализация владеющих полей после обнуления: строки — cvn_str_empty.
  if t == nil:
    return
  case t.kind
  of tyString, tyWString:
    e.leaRip(rax, (if t.kind == tyString: "cvn_str_empty"
                   else: "cvn_wstr_empty"), relocs)
    e.copyRegToRegPtr(base, int32(off), rax, 40)
  of tyObject:
    for fld in t.fields:
      initAt(e, fld.typ, base, off + fieldOffset(t, fld.name), relocs)
  of tyArray:
    if t.arrayLen <= 64:
      for i in 0 ..< t.arrayLen:
        initAt(e, t.elem, base, off + i * typeSize(t.elem), relocs)
    else:
      nativeFail("E-NATIVE-OP", "массив владеющих значений больше 64 элементов",
                 "этап 5: цикл обнуления в эмиттере")
  else:
    discard

# --- деструкторы элементов Seq ---------------------------------------------
# cvn_seq_destroy_ptr принимает деструктор элемента; для object-элементов
# готового символа нет, поэтому генерируем его сами (иначе таблицы теряют
# владеемые строки: clearAll освобождает, а сгенерированный destroy — нет).

var pendingElemDestroy: seq[Type]

proc needsOwnedDestroy(t: Type): bool =
  if t == nil: return false
  case t.kind
  of tyString, tyWString: true
  of tyObject:
    if t.destructorCName.len > 0: return true
    if t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"): return true
    # Opaque-типы рантайма (описатели JSON и т.п.) здесь не раскладываются:
    # C-путь для них деструктор тоже не генерирует, а обход «полей» портит
    # чужую память и даёт destroy of string twice.
    if t.opaque: return false
    for fld in t.fields:
      if needsOwnedDestroy(fld.typ): return true
    false
  of tyArray: needsOwnedDestroy(t.elem)
  else: false

proc isOptionOwned(t: Type): bool =
  ## Option[T]: значение уничтожается только при has — как в
  ## сгенерированном cvn_destroy_Option (cgen проверяет p->has).
  t != nil and t.kind == tyObject and t.name.startsWith("Option[") and
    t.ownerModule.endsWith("core/option")

proc elemDestroySym(t: Type): string = "cvn_ed_" & cSanitize(t.cname)

proc registerElemDestroy(t: Type): string =
  result = elemDestroySym(t)
  for x in pendingElemDestroy:
    if elemDestroySym(x) == result:
      return
  pendingElemDestroy.add t

proc destroyLeaf(e: var Emitter; f: Frame; hp: HirProc; ins: HirInstr;
                 extra: seq[int]; t: Type;
                 relocs: var seq[tuple[off: int, sym: string]]) =
  ## Уничтожение по адресу: адрес пересчитывается перед каждым вызовом,
  ## потому что r10 не переживает вызов рантайма.
  if t == nil:
    return
  e.emitAddrPath(f, hp, ins, r10)
  for o in extra:
    e.addRegImm(r10, o)
  case t.kind
  of tyString:
    e.leaRM(rcx, r10, 0)
    e.callSym("cvn_str_destroy", relocs)
  of tyWString:
    e.leaRM(rcx, r10, 0)
    e.callSym("cvn_wstr_destroy", relocs)
  of tyObject:
    if isOptionOwned(t):
      # Option[T]: значение уничтожается только при has — как в cvn_destroy_Option.
      e.emitAddrPath(f, hp, ins, r10)
      for o in extra:
        e.addRegImm(r10, o)
      e.rex(false, 0, int(r10))
      e.code.add 0x0F'u8
      e.code.add 0xB6'u8
      e.modrm(2, 0, int(r10))
      e.code.put32 uint32(fieldOffset(t, "has"))
      e.code.add 0x85'u8
      e.code.add 0xC0'u8
      let skipL = e.newLabel()
      e.jccLabel(4, skipL)
      destroyLeaf(e, f, hp, ins, extra & fieldOffset(t, "value"), t.typeArgs[0], relocs)
      e.labels[skipL] = e.code.len
      e.emitAddrPath(f, hp, ins, r10)
      for o in extra:
        e.addRegImm(r10, o)
      e.zeroMemAt(r10, 0, typeSize(t))
      return
    if t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"):
      let et = t.typeArgs[0]
      var es = typeSize(et)
      if es <= 0:
        es = 1
      e.leaRM(rcx, r10, 0)
      e.movRI(rdx, int64(es))
      if et.kind == tyPtr and et.elem != nil and et.elem.kind == tyObject and
          not et.elem.opaque:
        e.movRI(r8, int64(typeSize(et.elem)))
        if needsOwnedDestroy(et.elem):
          e.leaRip(r9, registerElemDestroy(et.elem), relocs)
        else:
          e.xorReg(r9)
        e.callSym("cvn_seq_destroy_ptr_objs", relocs)
      else:
        if et.kind == tyString:
          e.leaRip(r8, "cvn_str_destroy", relocs)
        elif et.kind == tyWString:
          e.leaRip(r8, "cvn_wstr_destroy", relocs)
        elif needsOwnedDestroy(et):
          e.leaRip(r8, registerElemDestroy(et), relocs)
        else:
          e.xorReg(r8)
        e.callSym("cvn_seq_destroy_ptr", relocs)
      # Заголовок Seq после уничтожения обнуляется: повторный destroy того же
      # значения должен быть no-op, иначе элементы освобождённого буфера
      # уничтожаются дважды (debug-аллокатор ловит destroy of string twice).
      e.emitAddrPath(f, hp, ins, r10)
      for o in extra:
        e.addRegImm(r10, o)
      e.zeroMemAt(r10, 0, typeSize(t))
      return
    for fld in t.fields:
      destroyLeaf(e, f, hp, ins, extra & fieldOffset(t, fld.name), fld.typ, relocs)
    e.emitAddrPath(f, hp, ins, r10)
    for o in extra:
      e.addRegImm(r10, o)
    e.zeroMemAt(r10, 0, typeSize(t))
  of tyArray:
    if t.arrayLen <= 64:
      for i in 0 ..< t.arrayLen:
        destroyLeaf(e, f, hp, ins, extra & (i * typeSize(t.elem)), t.elem, relocs)
    else:
      nativeFail("E-NATIVE-OP", "массив владеющих значений больше 64 элементов",
                 "этап 5: цикл деструкции в эмиттере")
  else:
    discard

proc emitDestroyAt(e: var Emitter; base: Reg; off: int; t: Type;
                   relocs: var seq[tuple[off: int, sym: string]]) =
  ## Тело сгенерированного деструктора элемента Seq: значение лежит по [base+off].
  if t == nil: return
  case t.kind
  of tyString:
    e.leaRM(rcx, base, int32(off))
    e.callSym("cvn_str_destroy", relocs)
  of tyWString:
    e.leaRM(rcx, base, int32(off))
    e.callSym("cvn_wstr_destroy", relocs)
  of tyObject:
    if t.destructorCName.len > 0:
      e.leaRM(rcx, base, int32(off))
      e.callSym(t.destructorCName, relocs)
    elif isOptionOwned(t):
      e.rex(false, 0, int(base))
      e.code.add 0x0F'u8
      e.code.add 0xB6'u8
      e.modrm(2, 0, int(base))
      e.code.put32 uint32(off + fieldOffset(t, "has"))
      e.code.add 0x85'u8
      e.code.add 0xC0'u8
      let skipL = e.newLabel()
      e.jccLabel(4, skipL)
      emitDestroyAt(e, base, off + fieldOffset(t, "value"), t.typeArgs[0], relocs)
      e.labels[skipL] = e.code.len
      e.zeroMemAt(base, off, typeSize(t))
    elif t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"):
      let et = t.typeArgs[0]
      var es = typeSize(et)
      if es <= 0: es = 1
      e.leaRM(rcx, base, int32(off))
      e.movRI(rdx, int64(es))
      if et.kind == tyPtr and et.elem != nil and et.elem.kind == tyObject and
          not et.elem.opaque:
        e.movRI(r8, int64(typeSize(et.elem)))
        if needsOwnedDestroy(et.elem):
          e.leaRip(r9, registerElemDestroy(et.elem), relocs)
        else:
          e.xorReg(r9)
        e.callSym("cvn_seq_destroy_ptr_objs", relocs)
      else:
        if et.kind == tyString:
          e.leaRip(r8, "cvn_str_destroy", relocs)
        elif et.kind == tyWString:
          e.leaRip(r8, "cvn_wstr_destroy", relocs)
        elif needsOwnedDestroy(et):
          e.leaRip(r8, registerElemDestroy(et), relocs)
        else:
          e.xorReg(r8)
        e.callSym("cvn_seq_destroy_ptr", relocs)
      e.zeroMemAt(base, off, typeSize(t))
    elif not t.opaque:
      for fld in t.fields:
        emitDestroyAt(e, base, off + fieldOffset(t, fld.name), fld.typ, relocs)
      # Как и destroyLeaf: после уничтожения полей объект обнуляется, иначе
      # повторный destroy того же значения в debug-режиме ловится как
      # «destroy of string twice».
      e.zeroMemAt(base, off, typeSize(t))
  of tyArray:
    if t.arrayLen <= 64:
      for i in 0 ..< t.arrayLen:
        emitDestroyAt(e, base, off + i * typeSize(t.elem), t.elem, relocs)
    else:
      nativeFail("E-NATIVE-OP", "массив владеющих значений больше 64 элементов",
                 "этап 5: цикл деструкции в эмиттере")
  else:
    discard

proc emitElemDestroyHelper(textSec: int; obj: var CoffObject; t: Type) =
  var e = Emitter()
  var relocs: seq[tuple[off: int, sym: string]]
  e.pushReg(rbp)
  e.movRR(rbp, rsp)
  e.pushReg(rbx)
  e.subRSP(40)
  e.movRR(rbx, rcx)
  e.emitDestroyAt(rbx, 0, t, relocs)
  e.addRSP(40)
  e.popReg(rbx)
  e.leaveInstr()
  e.retInstr()
  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  for r in relocs:
    obj.addReloc(textSec, CoffReloc(offset: base + r.off, target: r.sym,
                                    kind: crkRel32))
  obj.addSymbol CoffSymbol(name: elemDestroySym(t), section: textSec + 1,
                           value: base, function: true, external: true)

proc emitInstr(e: var Emitter; f: var Frame; hp: HirProc; ins: HirInstr;
               prog: Program; relocs: var seq[tuple[off: int, sym: string]];
               obj: var CoffObject; rdataSec: int; nstr: var int) =
  let dstT = if ins.dst >= 0 and ins.dst < hp.slotTypes.len: hp.slotTypes[ins.dst] else: nil
  # Временная область вызова живёт в пределах одной инструкции: адреса в неё
  # сохраняются только на время эмиссии, поэтому переиспользуем её с начала.
  f.scratchUsed = 0
  case ins.op
  of hiNop, hiErrPathReset:
    discard
  of hiPoolConfigure, hiPoolCount:
    nativeFail("E-NATIVE-UNSUPPORTED",
               "динамический домен не поддержан нативным бэкендом",
               "используйте C-бэкенд или статический domain N")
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
    # «Точка в коде» для watchdog: дешёвая запись статической строки, только в
    # debug-сборке (в release не генерируется вовсе), как в cgen.
    if ins.where.len > 0 and not prog.opts.release and
       prog.opts.threads != tmThreads:
      let w = internString(obj, rdataSec, ins.where, nstr)
      if w.len > 0:
        e.leaRip(rcx, w, relocs)
        e.callSym("cvn_task_mark", relocs)
    e.emitCallInstr(f, hp, ins, prog, relocs)
  of hiCallPtr:
    e.emitCallPtrInstr(f, hp, ins, relocs)
  of hiSpawn:
    # env-структура кладётся в scratch, рантайм копирует её себе.
    let callee = prog.syms[ins.symId]
    let argTypes = callee.typ.params
    let lay = spawnEnvLayout(argTypes)
    let retT = ins.typeRef
    let retSize = typeSize(retT)
    let envAt = f.ensureScratch(max(8, lay.size))
    for i, a in ins.args:
      if i < argTypes.len:
        e.copyMem(envAt + int32(lay.offs[i]), slotAddr(f, a),
                  typeSize(argTypes[i]))
    let (noLock, stackless) = spawnCallArgs(prog, hp, ins)
    let resKind = if retT != nil and retT.kind == tyResult and
                     retT.elem != nil and retT.elem.kind == tyVoid: 0
                  else: 1
    let detached = if detachStatus(hp, ins.dst): 1 else: 0
    let pool = if ins.symId >= 0: prog.procPool.getOrDefault(ins.symId, -1)
               else: -1
    e.subRSP(48)
    if ins.imm == 1:
      e.movRI(rcx, int64(ins.a))
      e.movRI(rdx, int64(ins.b))
      e.callSym("cvn_pool_pick", relocs)
      e.movMRSP(64, rax)
    elif ins.imm == 2:
      e.movRI(rcx, int64(ins.a))
      e.loadScalar(rdx, slotAddr(f, ins.c), hp.slotTypes[ins.c])
      e.callSym("cvn_pool_at", relocs)
      e.movMRSP(64, rax)
    else:
      e.movRI(rax, int64(pool))
      e.movMRSP(64, rax)
    e.leaRip(rcx, "cvn_spawn_entry_" & $ins.siteId, relocs)
    e.leaRM(rdx, rbp, envAt)
    e.movRI(r8, int64(lay.size))
    e.movRI(r9, int64(retSize))
    e.movRI(rax, int64(noLock))
    e.movMRSP(32, rax)
    e.movRI(rax, int64(resKind))
    e.movMRSP(40, rax)
    e.movRI(rax, int64(stackless))
    e.movMRSP(48, rax)
    e.movRI(rax, int64(detached))
    e.movMRSP(56, rax)
    e.callSym("cvn_task_spawn_typed", relocs)
    e.addRSP(48)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiAwait:
    let h = ins.a
    let retT = ins.typeRef
    let retSize = typeSize(retT)
    let errKind = retT != nil and retT.kind == tyResult and
                  retT.elem != nil and retT.elem.kind == tyVoid
    e.loadScalar(rcx, slotAddr(f, h), hp.slotTypes[h])
    e.callSym("cvn_task_await", relocs)
    e.testEAX()
    let okL = e.newLabel()
    let endL = e.newLabel()
    e.jccLabel(5, okL)
    e.movEaxImm(9)               # CVN_ERR_TASK
    e.movRR(rcx, rax)
    e.callSym("cvn_error_make", relocs)
    if errKind:
      e.movMR(rbp, slotAddr(f, ins.dst), rax)
    else:
      e.movRI(r10, 0)
      e.movMR(rbp, slotAddr(f, ins.dst), r10)
      e.movRI(r10, 1)
      e.storeDwordAt(rbp, slotAddr(f, ins.dst), r10)
      e.movMR(rbp, slotAddr(f, ins.dst) + 8, rax)
    e.jmpLabel(endL)
    e.labels[okL] = e.code.len
    if errKind:
      e.movRM(r11, rax, 0)
      e.movMR(rbp, slotAddr(f, ins.dst), r11)
    else:
      e.copyFromReg(slotAddr(f, ins.dst), rax, 0, retSize)
    e.labels[endL] = e.code.len
    e.loadScalar(rcx, slotAddr(f, h), hp.slotTypes[h])
    e.callSym("cvn_task_release", relocs)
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
      let slot = int32(-f.retPtrOff)
      e.movRM(r9, rbp, slot)
      if ins.a >= 0:
        # `return value` для агрегата: копия в буфер вызывающего.
        e.copyToRegPtr(r9, 0, slotAddr(f, ins.a),
                       typeSize(hp.slotTypes[ins.a]))
      e.movRR(rax, r9)
    elif ins.a >= 0:
      e.loadScalar(rax, slotAddr(f, ins.a), hp.slotTypes[ins.a])
    else:
      e.xorEAX()
    e.leaveInstr()
    e.retInstr()
  of hiRetVal:
    let retT = prog.syms[hp.symId].typ.ret
    if isAggregate(retT):
      let slot = int32(-f.retPtrOff)
      # В слоте лежит указатель на буфер возврата, а не сам буфер.
      e.movRM(r9, rbp, slot)
      e.movEaxImm(0)
      # Тег — uint32; писать его размером элемента нельзя: хвост pad
      # остался бы ненулевым и тег читался бы как ошибка.
      e.storeDwordAt(r9, 0, rax)
      e.copyToRegPtr(r9, 8, slotAddr(f, ins.a), typeSize(hp.slotTypes[ins.a]))
      e.movRR(rax, r9)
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
      let slot = int32(-f.retPtrOff)
      e.movRM(r9, rbp, slot)
      e.movEaxImm(1)
      e.storeDwordAt(r9, 0, rax)
      e.copyToRegPtr(r9, 8, errAt, 8)
      e.movRR(rax, r9)
    e.leaveInstr()
    e.retInstr()
  of hiPathGet:
    let vt = dstT
    e.emitAddrPath(f, hp, ins, r10)
    if isAggregate(vt):
      e.copyFromReg(slotAddr(f, ins.dst), r10, 0, typeSize(vt))
    else:
      e.loadAtReg(rax, r10, 0, vt)
      e.storeScalar(slotAddr(f, ins.dst), vt, rax)
  of hiPathSet:
    let vt = hp.slotTypes[ins.b]
    e.emitAddrPath(f, hp, ins, r10)
    if isAggregate(vt):
      e.copyToRegPtr(r10, 0, slotAddr(f, ins.b), typeSize(vt))
    else:
      e.loadScalar(rax, slotAddr(f, ins.b), vt)
      e.storeAtReg(r10, 0, vt, rax)
  of hiPathAddr:
    if ins.path.len == 0 and not ins.rootPtr:
      e.leaRM(rax, rbp, slotAddr(f, ins.a))
    elif ins.path.len == 0 and ins.rootPtr:
      e.movRM(rax, rbp, slotAddr(f, ins.a))
    else:
      e.emitAddrPath(f, hp, ins, r10)
      e.movRR(rax, r10)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiPathDestroy, hiDestroy:
    let t = if ins.op == hiDestroy: hp.slotTypes[ins.a] else: ins.typeRef
    if t == nil:
      discard
    else:
      # Как в cgen: отладочные хуки destroy существуют только в debug-сборке
      # (в C это #ifdef CVN_DEBUG_ALLOC). В release отравление памяти после
      # destroy ломает код, который смотрит на обнулённые деструктором поля.
      let wantHooks = (not prog.opts.release) and
                      (t.kind in {tyString, tyWString} or
                       (t.kind == tyObject and
                        (t.destructorCName.len > 0 or not t.opaque)))
      var typeSym = ""
      var whereSym = ""
      if wantHooks:
        typeSym = internString(obj, rdataSec, t.name, nstr)
        whereSym = internString(obj, rdataSec, ins.where, nstr)
        emitDbgDestroyBegin(e, f, hp, ins, t, typeSym, whereSym, relocs)
      if t.kind in {tyString, tyWString}:
        if ins.path.len == 0 and ins.rootPtr:
          e.loadScalar(rcx, slotAddr(f, ins.a), t)
        else:
          e.emitAddrPath(f, hp, ins, r10)
          e.leaRM(rcx, r10, 0)
        e.callSym(if t.kind == tyString: "cvn_str_destroy"
                  else: "cvn_wstr_destroy", relocs)
      elif t.kind == tyObject:
        if t.destructorCName.len > 0:
          if ins.path.len == 0 and ins.rootPtr:
            e.loadScalar(rcx, slotAddr(f, ins.a), t)
          else:
            e.emitAddrPath(f, hp, ins, r10)
            e.leaRM(rcx, r10, 0)
          e.callSym(t.destructorCName, relocs)
        elif t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"):
          let et = t.typeArgs[0]
          var es = typeSize(et)
          if es <= 0:
            es = 1
          if ins.path.len == 0 and ins.rootPtr:
            e.loadScalar(rcx, slotAddr(f, ins.a), t)
          elif ins.path.len == 0:
            e.leaRM(rcx, rbp, slotAddr(f, ins.a))
          else:
            e.emitAddrPath(f, hp, ins, r10)
            e.leaRM(rcx, r10, 0)
          e.movRI(rdx, int64(es))
          if et.kind == tyPtr and et.elem != nil and et.elem.kind == tyObject and
              not et.elem.opaque:
            e.movRI(r8, int64(typeSize(et.elem)))
            if needsOwnedDestroy(et.elem):
              e.leaRip(r9, registerElemDestroy(et.elem), relocs)
            else:
              e.xorReg(r9)
            e.callSym("cvn_seq_destroy_ptr_objs", relocs)
          else:
            if et.kind == tyString:
              e.leaRip(r8, "cvn_str_destroy", relocs)
            elif et.kind == tyWString:
              e.leaRip(r8, "cvn_wstr_destroy", relocs)
            elif needsOwnedDestroy(et):
              e.leaRip(r8, registerElemDestroy(et), relocs)
            else:
              e.xorReg(r8)
            e.callSym("cvn_seq_destroy_ptr", relocs)
          # Заголовок Seq обнуляется: повторный destroy — no-op, а не обход
          # уже освобождённых элементов (иначе destroy of string twice).
          e.emitAddrPath(f, hp, ins, r10)
          e.zeroMemAt(r10, 0, typeSize(t))
        else:
          destroyLeaf(e, f, hp, ins, @[], t, relocs)
      else:
        discard
      if wantHooks:
        emitDbgDestroyEnd(e, f, hp, ins, t, typeSym, relocs)
  of hiObjInit:
    let t = ins.typeRef
    e.leaRM(r10, rbp, slotAddr(f, ins.dst))
    e.zeroMemAt(r10, 0, typeSize(t))
    initAt(e, t, r10, 0, relocs)
  of hiObjCreate:
    let t = ins.typeRef
    let retAt = f.ensureScratch(16)
    let copyAt = f.ensureScratch(16)
    e.copyMem(copyAt, slotAddr(f, ins.a), 16)
    e.leaRM(rdx, rbp, copyAt)
    e.movRI(r8, int64(typeSize(t)))
    e.movRI(r9, int64(typeAlign(t)))
    let tagSym = internString(obj, rdataSec, t.name, nstr)
    let whereSym = internString(obj, rdataSec, ins.where, nstr)
    if tagSym.len > 0: e.leaRip(rax, tagSym, relocs) else: e.xorEAX()
    e.movMRSP(32, rax)
    if whereSym.len > 0: e.leaRip(rax, whereSym, relocs) else: e.xorEAX()
    e.movMRSP(40, rax)
    e.leaRM(rcx, rbp, retAt)
    e.callSym("cvn_alloc_tagged", relocs)
    e.movRM(rax, rbp, retAt)
    e.testEAX()
    let skip = e.newLabel()
    e.jccLabel(5, skip)
    e.movRM(r10, rbp, retAt + 8)
    if ins.b >= 0:
      e.copyToRegPtr(r10, 0, slotAddr(f, ins.b), typeSize(t))
    else:
      e.zeroMemAt(r10, 0, typeSize(t))
      initAt(e, t, r10, 0, relocs)
    e.labels[skip] = e.code.len
    e.copyMem(slotAddr(f, ins.dst), retAt, 16)
  of hiObjFree:
    let copyAt = f.ensureScratch(16)
    e.copyMem(copyAt, slotAddr(f, ins.a), 16)
    e.leaRM(rcx, rbp, copyAt)
    e.loadScalar(rdx, slotAddr(f, ins.b), hp.slotTypes[ins.b])
    e.movRI(r8, int64(typeSize(ins.typeRef)))
    e.callSym("cvn_free_bytes", relocs)
  of hiAssert:
    e.loadScalar(rax, slotAddr(f, ins.a), hp.slotTypes[ins.a])
    e.testEAX()
    let skip = e.newLabel()
    e.jccLabel(5, skip)
    let w = internString(obj, rdataSec, ins.where, nstr)
    let m = internString(obj, rdataSec, ins.text, nstr)
    if w.len > 0: e.leaRip(rcx, w, relocs) else: e.xorReg(rcx)
    if m.len > 0: e.leaRip(rdx, m, relocs) else: e.xorReg(rdx)
    e.callSym("cvn_rt_assert_fail", relocs)
    e.labels[skip] = e.code.len
  of hiFail:
    e.zeroMemAt(rbp, int(slotAddr(f, ins.dst)), typeSize(dstT))
    e.loadScalar(rcx, slotAddr(f, ins.a), hp.slotTypes[ins.a])
    e.movRI(rdx, ins.imm)
    e.callSym("cvn_error_make_at", relocs)
    if ins.typeRef != nil and ins.typeRef.kind == tyVoid:
      e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
    else:
      e.movMR(rbp, slotAddr(f, ins.dst) + 8, rax)
      e.movEaxImm(1)
      e.storeDwordAt(rbp, slotAddr(f, ins.dst), rax)
  of hiConv:
    let srcT = hp.slotTypes[ins.a]
    let cvT = ins.convType
    let srcCls = classify(srcT)
    let dstCls = classify(cvT)
    if cvT == nil:
      discard
    elif cvT.kind == tyBool:
      if srcCls == tcFloat:
        nativeFail("E-NATIVE-FLOAT", "float → bool не поддержано",
                   "приведите float к int и сравните явно")
      e.loadScalar(rax, slotAddr(f, ins.a), srcT)
      e.testEAX()
      e.code.add 0x0F'u8
      e.code.add 0x95'u8
      e.code.add 0xC0'u8
      e.rex(false, 0, int(rax))
      e.code.add 0x0F'u8
      e.code.add 0xB6'u8
      e.code.add 0xC0'u8
      e.storeScalar(slotAddr(f, ins.dst), cvT, rax)
    elif srcCls == tcFloat and dstCls == tcFloat:
      # float32 <-> float64: значение, а не биты.
      if typeSize(srcT) == typeSize(cvT):
        e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a), typeSize(cvT))
      else:
        e.sseLoad(0, slotAddr(f, ins.a), typeSize(srcT))
        e.cvtFloatWidth(typeSize(srcT))
        e.sseStore(slotAddr(f, ins.dst), typeSize(cvT), 0)
    elif srcCls == tcFloat and dstCls in {tcInt, tcUint}:
      e.sseLoad(0, slotAddr(f, ins.a), typeSize(srcT))
      e.cvtFloatToInt(typeSize(srcT))
      e.storeScalar(slotAddr(f, ins.dst), cvT, rax)
    elif dstCls == tcFloat and srcCls in {tcInt, tcUint}:
      if srcCls == tcUint and typeSize(srcT) == 8:
        nativeFail("E-NATIVE-FLOAT", "uint64 → float не поддержано",
                   "cvtsi2sd трактует источник как знаковый int64")
      e.loadScalar(rax, slotAddr(f, ins.a), srcT)
      e.cvtIntToFloat(typeSize(cvT))
      e.sseStore(slotAddr(f, ins.dst), typeSize(cvT), 0)
    elif cvT.kind in {tyInt, tyIntN, tyChar, tyRune, tyEnum, tyErrorCode}:
      e.loadScalar(rax, slotAddr(f, ins.a), srcT)
      e.storeScalar(slotAddr(f, ins.dst), cvT, rax)
    else:
      nativeFail("E-NATIVE-OP", "преобразование в " & typeName(cvT) &
                 " не поддержано", "этап 5: hiConv")
  of hiResultErrCode:
    let st = hp.slotTypes[ins.a]
    let srcOff = if st.kind == tyResult and st.elem != nil and
                    st.elem.kind == tyVoid: slotAddr(f, ins.a)
                 else: slotAddr(f, ins.a) + 8
    e.rex(false, 0, int(rbp))
    e.code.add 0x0F'u8
    e.code.add 0xB7'u8
    e.modrm(2, 0, int(rbp))
    e.code.put32 uint32(srcOff)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiCheckResultRegion:
    let st = hp.slotTypes[ins.a]
    let isVoid = st.kind == tyResult and st.elem != nil and
                 st.elem.kind == tyVoid
    if isVoid:
      e.rex(false, 0, int(rbp))
      e.code.add 0x0F'u8
      e.code.add 0xB7'u8
      e.modrm(2, 0, int(rbp))
      e.code.put32 uint32(slotAddr(f, ins.a))
    else:
      e.rex(false, 0, int(rbp))
      e.code.add 0x8B'u8
      e.modrm(2, 0, int(rbp))
      e.code.put32 uint32(slotAddr(f, ins.a))
    e.testEAX()
    let skip = e.newLabel()
    e.jccLabel(4, skip)
    if isVoid:
      e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a), 8)
    else:
      e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a) + 8, 8)
    e.jmpLabel(ins.label)
    e.labels[skip] = e.code.len
  of hiIsNull:
    e.loadScalar(rax, slotAddr(f, ins.a), hp.slotTypes[ins.a])
    e.rex(true, 0, int(rax))
    e.code.add 0x85'u8
    e.code.add 0xC0'u8
    e.code.add 0x0F'u8
    e.code.add 0x94'u8
    e.code.add 0xC0'u8
    e.rex(false, 0, int(rax))
    e.code.add 0x0F'u8
    e.code.add 0xB6'u8
    e.code.add 0xC0'u8
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiStrPtr:
    e.movRM(rax, rbp, slotAddr(f, ins.a))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiPtrCast:
    e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a), 8)
  of hiPtrOffset:
    let pt = hp.slotTypes[ins.a]
    e.loadScalar(rax, slotAddr(f, ins.a), pt)
    e.loadScalar(rdx, slotAddr(f, ins.b), hp.slotTypes[ins.b])
    let elemSize = if pt != nil and pt.elem != nil: typeSize(pt.elem) else: 1
    e.movRI(r11, int64(elemSize))
    e.rex(true, int(rdx), int(r11))
    e.code.add 0x0F'u8
    e.code.add 0xAF'u8
    e.modrm(3, int(rdx), int(r11))
    e.rex(true, int(rdx), int(rax))
    e.code.add 0x01'u8
    e.modrm(3, int(rdx), int(rax))
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiConstWStr:
    nativeFail("E-NATIVE-OP", "hiConstWStr не поддержан нативным бэкендом",
               "этап 4: UTF-16-литералы")
  of hiUnary:
    let t = hp.slotTypes[ins.a]
    if classify(t) == tcFloat:
      let size = typeSize(t)
      if ins.imm != 2:
        nativeFail("E-NATIVE-FLOAT", "унарная операция #" & $ins.imm &
                   " не определена для float",
                   "нативный бэкенд: только смена знака")
      # Меняем знаковый бит, а не дополняем до двух: -x для IEEE-754 — это
      # xor со знаком, а neg rax даёт другое число.
      e.sseLoad(0, slotAddr(f, ins.a), size)
      e.movRI(rax, if size == 4: 0x80000000'i64 else: low(int64))
      e.movqXmmFromRax(1)
      e.xorSignMask(size)
      e.sseStore(slotAddr(f, ins.dst), size, 0)
    else:
      e.loadScalar(rax, slotAddr(f, ins.a), t)
      case ins.imm
      of 2:
        e.rex(true, 0, int(rax))
        e.code.add 0xF7'u8
        e.code.add 0xD8'u8
      of 3:
        discard
      of 1:
        e.testEAX()
        e.code.add 0x0F'u8
        e.code.add 0x94'u8
        e.code.add 0xC0'u8
        e.rex(false, 0, int(rax))
        e.code.add 0x0F'u8
        e.code.add 0xB6'u8
        e.code.add 0xC0'u8
      of 4:
        e.rex(true, 0, int(rax))
        e.code.add 0xF7'u8
        e.code.add 0xD0'u8            # not rax
      else:
        nativeFail("E-NATIVE-OP", "унарная операция #" & $ins.imm &
                   " не поддержана", "этап 5: батч hiUnary")
      e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiBinary:
    let t = hp.slotTypes[ins.a]
    if classify(t) == tcFloat:
      let size = typeSize(t)
      e.sseLoad(0, slotAddr(f, ins.a), size)
      case ins.text
      of "+", "-", "*", "/":
        e.sseLoad(1, slotAddr(f, ins.b), size)
        e.sseArith(case ins.text
                   of "+": 0x58'u8
                   of "-": 0x5C'u8
                   of "*": 0x59'u8
                   else: 0x5E'u8, size)
        e.sseStore(slotAddr(f, ins.dst), size, 0)
      of ">=", "<=", ">", "<", "==", "!=":
        e.sseLoad(1, slotAddr(f, ins.b), size)
        e.emitFloatCompare(ins.text, size)
        e.movzxEAXAL()
        e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
      else:
        nativeFail("E-NATIVE-FLOAT", "операция '" & ins.text &
                   "' не определена для " & typeName(t),
                   "нативный бэкенд: + - * / и сравнения")
    else:
      e.loadScalar(rax, slotAddr(f, ins.a), t)
      e.loadScalar(rdx, slotAddr(f, ins.b), t)
      case ins.text
      of "+":
        e.rex(true, int(rdx), int(rax)); e.code.add 0x01'u8; e.modrm(3, int(rdx), int(rax))
      of "-":
        e.rex(true, int(rdx), int(rax)); e.code.add 0x29'u8; e.modrm(3, int(rdx), int(rax))
      of "*":
        # imul r/m64: dst в reg-поле, поэтому произведение уже в rax — второй
        # mov его затирал и возвращал множитель.
        e.rex(true, int(rdx), int(rax)); e.code.add 0x0F'u8; e.code.add 0xAF'u8
        e.modrm(3, int(rax), int(rdx))
      of "&":
        e.rex(true, int(rdx), int(rax)); e.code.add 0x21'u8; e.modrm(3, int(rdx), int(rax))
      of "|":
        e.rex(true, int(rdx), int(rax)); e.code.add 0x09'u8; e.modrm(3, int(rdx), int(rax))
      of "^":
        e.rex(true, int(rdx), int(rax)); e.code.add 0x31'u8; e.modrm(3, int(rdx), int(rax))
      of ">=", "<=", ">", "<":
        e.rex(true, int(rdx), int(rax))
        e.code.add 0x39'u8
        e.modrm(3, int(rdx), int(rax))
        let setcc =
          if isUnsignedType(t):
            case ins.text
            of ">=": 0x93'u8   # setae
            of "<=": 0x96'u8   # setbe
            of ">": 0x97'u8    # seta
            else: 0x92'u8      # setb
          else:
            case ins.text
            of ">=": 0x9D'u8
            of "<=": 0x9E'u8
            of ">": 0x9F'u8
            else: 0x9C'u8
        e.code.add 0x0F'u8
        e.code.add setcc
        e.code.add 0xC0'u8
        e.rex(false, 0, int(rax))
        e.code.add 0x0F'u8
        e.code.add 0xB6'u8
        e.code.add 0xC0'u8
      of "/", "%":
        e.movRR(rcx, rdx)
        if isUnsignedType(t):
          e.xorReg(rdx)      # div: rdx:rax беззнаковое
        else:
          e.code.add 0x48'u8
          e.code.add 0x99'u8 # cqo
        e.rex(true, 0, int(rcx))
        e.code.add 0xF7'u8
        e.code.add(if isUnsignedType(t): 0xF1'u8 else: 0xF9'u8)
        if ins.text == "%":
          e.movRR(rax, rdx)
      of "<<", ">>":
        e.movRR(rcx, rdx)
        let shiftBits = if t.kind == tyInt: 64
                        elif t.kind == tyIntN: max(1, t.intBits)
                        elif t.kind == tyChar: 8
                        else: 64
        e.rex(true, 0, int(rcx))
        e.code.add 0x83'u8
        e.code.add 0xE1'u8
        e.code.add uint8(shiftBits - 1)
        e.rex(true, 0, int(rax))
        e.code.add 0xD3'u8
        if ins.text == "<<":
          e.code.add 0xE0'u8            # shl
        elif isUnsignedType(t):
          e.code.add 0xE8'u8            # shr — логический
        else:
          e.code.add 0xF8'u8            # sar
      of "and", "or":
        e.rex(true, 0, int(rax))
        e.code.add 0x85'u8
        e.code.add 0xC0'u8
        e.code.add 0x0F'u8
        e.code.add 0x95'u8
        e.code.add 0xC0'u8
        e.rex(true, 0, int(rdx))
        e.code.add 0x85'u8
        e.code.add 0xD2'u8
        e.code.add 0x0F'u8
        e.code.add 0x95'u8
        e.code.add 0xC2'u8
        e.code.add(if ins.text == "and": 0x20'u8 else: 0x08'u8)
        e.code.add 0xD0'u8
        e.rex(false, 0, int(rax))
        e.code.add 0x0F'u8
        e.code.add 0xB6'u8
        e.code.add 0xC0'u8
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
    let name = ins.text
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
    e.loadScalar(r10, slotAddr(f, ins.a), t)
    if isAggregate(dstT):
      e.copyFromReg(slotAddr(f, ins.dst), r10, 0, typeSize(dstT))
    else:
      e.loadAtReg(rax, r10, 0, dstT)
      e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiStorePtr:
    let ptrT = hp.slotTypes[ins.a]
    let valT = hp.slotTypes[ins.b]
    e.loadScalar(r10, slotAddr(f, ins.a), ptrT)
    if isAggregate(valT):
      e.copyToRegPtr(r10, 0, slotAddr(f, ins.b), typeSize(valT))
    else:
      e.loadScalar(rax, slotAddr(f, ins.b), valT)
      e.storeAtReg(r10, 0, valT, rax)
  of hiPrint:
    nativeFail("E-NATIVE-OP", "hiPrint не поддержан нативным бэкендом",
               "этап 5: печать частями")
  of hiPtrLoad, hiPtrStore, hiElemAddr:
    let et = ins.typeRef
    let elemSize = max(1, typeSize(et))
    e.loadScalar(r10, slotAddr(f, ins.a), hp.slotTypes[ins.a])
    e.loadScalar(rdx, slotAddr(f, ins.b), hp.slotTypes[ins.b])
    e.movRI(r11, int64(elemSize))
    e.rex(true, int(rdx), int(r11))
    e.code.add 0x0F'u8
    e.code.add 0xAF'u8
    e.modrm(3, int(rdx), int(r11))
    e.rex(true, int(rdx), int(r10))
    e.code.add 0x01'u8
    e.modrm(3, int(rdx), int(r10))
    if ins.op == hiElemAddr:
      e.storeScalar(slotAddr(f, ins.dst), dstT, r10)
    elif ins.op == hiPtrLoad:
      if isAggregate(et):
        e.copyFromReg(slotAddr(f, ins.dst), r10, 0, typeSize(et))
      else:
        e.loadAtReg(rax, r10, 0, et)
        e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
    else:
      let vt = hp.slotTypes[ins.c]
      if isAggregate(vt):
        e.copyToRegPtr(r10, 0, slotAddr(f, ins.c), typeSize(vt))
      else:
        e.loadScalar(rax, slotAddr(f, ins.c), vt)
        e.storeAtReg(r10, 0, vt, rax)
  of hiArrayLit:
    let at = dstT
    if at != nil and at.kind == tyArray:
      let esz = max(1, typeSize(at.elem))
      e.leaRM(r10, rbp, slotAddr(f, ins.dst))
      e.zeroMemAt(r10, 0, typeSize(at))
      for i, a in ins.args:
        e.copyMem(slotAddr(f, ins.dst) + int32(i * esz), slotAddr(f, a),
                  typeSize(hp.slotTypes[a]))
    else:
      nativeFail("E-NATIVE-OP", "hiArrayLit без типа-массива",
                 "проверьте typeRef инструкции")
  of hiReinterpret:
    e.copyMem(slotAddr(f, ins.dst), slotAddr(f, ins.a), typeSize(dstT))
  of hiConstFloat:
    let ft = hp.slotTypes[ins.dst]
    if ft != nil and ft.kind == tyFloat and ft.floatBits == 32:
      e.movRI(rax, int64(cast[uint32](float32(ins.fimm))))
    else:
      e.movRI(rax, cast[int64](ins.fimm))
    e.storeScalar(slotAddr(f, ins.dst), ft, rax)
  of hiConstWide:
    e.movRI(rax, cast[int64](ins.wideLow))
    e.movMR(rbp, slotAddr(f, ins.dst), rax)
    e.movRI(rax, cast[int64](ins.wideHigh))
    e.movMR(rbp, slotAddr(f, ins.dst) + 8, rax)
  of hiStrEqual, hiWStrEqual:
    e.leaRM(rcx, rbp, slotAddr(f, ins.a))
    e.leaRM(rdx, rbp, slotAddr(f, ins.b))
    e.callSym(if ins.op == hiStrEqual: "cvn_str_equal" else: "cvn_wstr_equal",
              relocs)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiHash:
    let t = ins.typeRef
    if t != nil and t.kind == tyString:
      e.leaRM(rcx, rbp, slotAddr(f, ins.a))
      e.callSym("cvn_hash_string", relocs)
    elif t != nil and t.kind == tyWString:
      e.leaRM(rcx, rbp, slotAddr(f, ins.a))
      e.callSym("cvn_wstr_hash", relocs)
    elif t != nil and t.kind in {tyPtr, tyPointer}:
      e.loadScalar(rcx, slotAddr(f, ins.a), t)
      e.callSym("cvn_hash_ptr", relocs)
    else:
      e.loadScalar(rcx, slotAddr(f, ins.a), hp.slotTypes[ins.a])
      e.callSym("cvn_hash_i64", relocs)
    e.storeScalar(slotAddr(f, ins.dst), dstT, rax)
  of hiJsonEncode:
    let retAt = f.ensureScratch(typeSize(dstT))
    e.leaRM(rcx, rbp, retAt)
    e.leaRip(rdx, jsonDescSymbol(ins.typeRef), relocs)
    # C-бэкенд передаёт значение: агрегат уходит адресом, указатель — как есть.
    let vtA = hp.slotTypes[ins.a]
    if vtA != nil and isAggregate(vtA):
      e.leaRM(r8, rbp, slotAddr(f, ins.a))
    else:
      e.loadScalar(r8, slotAddr(f, ins.a), vtA)
    e.leaRM(r9, rbp, slotAddr(f, ins.b))
    e.callSym("cvn_json_encode", relocs)
    e.copyMem(slotAddr(f, ins.dst), retAt, typeSize(dstT))
  of hiJsonDecode:
    let outSize = max(8, typeSize(ins.typeRef))
    e.leaRM(r10, rbp, slotAddr(f, ins.dst))
    e.zeroMemAt(r10, 0, max(8, typeSize(dstT)))
    e.leaRip(rcx, jsonDescSymbol(ins.typeRef), relocs)
    e.movRM(rdx, rbp, slotAddr(f, ins.a))
    e.movRM(r8, rbp, slotAddr(f, ins.a) + 8)
    e.leaRM(r9, rbp, slotAddr(f, ins.b))
    e.leaRM(r10, rbp, slotAddr(f, ins.dst) + 8)
    e.subRSP(16)
    e.movMRSP(32, r10)
    e.callSym("cvn_json_decode", relocs)
    e.addRSP(16)
    e.testEAX()
    let okL = e.newLabel()
    e.jccLabel(4, okL)
    e.movMR(rbp, slotAddr(f, ins.dst) + 8, rax)
    e.movRI(r10, 1)
    e.storeDwordAt(rbp, slotAddr(f, ins.dst), r10)
    e.labels[okL] = e.code.len
    discard outSize
  of hiJsonFree:
    e.leaRip(rcx, jsonDescSymbol(ins.typeRef), relocs)
    let vtF = hp.slotTypes[ins.a]
    if vtF != nil and isAggregate(vtF):
      e.leaRM(rdx, rbp, slotAddr(f, ins.a))
    else:
      e.loadScalar(rdx, slotAddr(f, ins.a), vtF)
    e.callSym("cvn_json_free", relocs)
  else:
    nativeFail("E-NATIVE-OP", "опкод " & $ins.op &
               " не поддержан нативным бэкендом (" &
               prog.syms[hp.symId].cname & ")",
               "этап 5: батчи опкодов; C-бэкенд остаётся рабочим путём")

proc emitProc(textSec, xdataSec, pdataSec: int; obj: var CoffObject; hp: HirProc; prog: Program; rdataSec: int; nstr: var int) =
  let sym = prog.syms[hp.symId]
  let retT = sym.typ.ret
  guardFloatSignature(sym.cname, hp.slotTypes[0 ..< hp.paramCount], retT)
  var e = Emitter()
  e.labels = newSeq[int](max(1, hp.labelCount))
  var f = buildFrame(hp, retT)
  var relocs: seq[tuple[off: int, sym: string]]

  e.pushReg(rbp)
  let cPush = e.code.len
  e.movRR(rbp, rsp)
  let cSetFp = e.code.len
  # Проба стека — строго до sub rsp: иначе она касается страницы за guard page.
  if f.frameSize >= 4096:
    e.movRI(rax, int64(f.frameSize))
    e.callSym("___chkstk_ms", relocs)
  e.subRSP(f.frameSize)
  let cAlloc = e.code.len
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
    let pt = hp.slotTypes[i]
    if reg >= 4:
      # Пятый и далее — в стеке вызывающего: [rbp+48] сразу за shadow space.
      let off = int32(48 + 8 * (reg - 4))
      if isAggregate(pt):
        e.movRM(r10, rbp, off)
        e.copyFromReg(slotAddr(f, i), r10, 0, typeSize(pt))
      else:
        e.loadAtReg(rax, rbp, off, pt)
        e.storeScalar(slotAddr(f, i), pt, rax)
    elif isAggregate(pt):
      e.copyFromReg(slotAddr(f, i), argRegs[reg], 0, typeSize(pt))
    else:
      e.storeScalar(slotAddr(f, i), pt, argRegs[reg])
    inc reg

  # Обратные переходы циклов — тоже точки в коде для watchdog: CPU-bound
  # задача без вызовов иначе не даёт наблюдателю позиции (как в cgen).
  var labelPos: seq[int]
  if not prog.opts.release:
    labelPos = newSeq[int](e.labels.len)
    for li in 0 ..< labelPos.len:
      labelPos[li] = -1
    for i, ins in hp.instrs:
      if ins.op == hiLabel and ins.label >= 0 and ins.label < labelPos.len:
        labelPos[ins.label] = i
  for i, ins in hp.instrs:
    if not prog.opts.release and prog.opts.threads != tmThreads and
       ins.op == hiJmp and ins.where.len > 0 and ins.label >= 0 and
       ins.label < labelPos.len and labelPos[ins.label] >= 0 and
       labelPos[ins.label] < i:
      let w = internString(obj, rdataSec, ins.where, nstr)
      if w.len > 0:
        e.leaRip(rcx, w, relocs)
        e.callSym("cvn_task_mark", relocs)
    e.emitInstr(f, hp, ins, prog, relocs, obj, rdataSec, nstr)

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
  let funcEnd = obj.sections[textSec].data.len
  obj.addSymbol CoffSymbol(name: sym.cname & "$end", section: textSec + 1,
                           value: funcEnd, function: true, external: false)
  obj.emitUnwind(xdataSec, pdataSec, textSec, sym.cname, funcEnd,
                 cPush, cSetFp, cAlloc, f.frameSize)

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

proc emitChkstk(obj: var CoffObject; textSec: int) =
  ## GCC-проба стека (cvnrt_fs.o вызывает ___chkstk_ms): касаемся страниц
  ## от rsp вызывающего (rsp+24 = возврат + два push) вниз до rsp - rax.
  ## r10/r11 не сохраняются.
  var e = Emitter()
  e.pushReg(rcx)
  e.pushReg(rax)
  e.code.add 0x4C'u8; e.code.add 0x8D'u8; e.code.add 0x5C'u8 # lea r11, [rsp+24]
  e.code.add 0x24'u8; e.code.add 0x18'u8
  e.code.add 0x4D'u8; e.code.add 0x89'u8; e.code.add 0xDA'u8 # mov r10, r11
  e.code.add 0x49'u8; e.code.add 0x29'u8; e.code.add 0xC2'u8 # sub r10, rax
  let loopPos = e.code.len
  e.code.add 0x49'u8; e.code.add 0x81'u8; e.code.add 0xEB'u8 # sub r11, 0x1000
  e.code.add 0x00'u8; e.code.add 0x10'u8; e.code.add 0x00'u8; e.code.add 0x00'u8
  e.code.add 0x41'u8; e.code.add 0xF6'u8; e.code.add 0x03'u8; e.code.add 0x00'u8
  e.code.add 0x4D'u8; e.code.add 0x39'u8; e.code.add 0xD3'u8 # cmp r11, r10
  e.code.add 0x77'u8                                         # ja loop
  let immPos = e.code.len
  e.code.add 0
  e.code[immPos] = byte(loopPos - (immPos + 1))
  e.code.add 0x58'u8  # pop rax
  e.code.add 0x59'u8  # pop rcx
  e.code.add 0xC3'u8  # ret
  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  obj.addSymbol CoffSymbol(name: "___chkstk_ms", section: textSec + 1,
                           value: base, function: true, external: true)

proc emitWmemcpy(obj: var CoffObject; textSec: int) =
  ## wmemcpy есть только объектом в libmingwex.a, до которого builtin-линкер
  ## не достаёт: wchar_t на Windows 2 байта, поэтому это memcpy(n * 2).
  var e = Emitter()
  var relocs: seq[tuple[off: int, sym: string]]
  e.subRSP(40)
  e.rex(true, 0, int(r8))
  e.code.add 0xD1'u8
  e.modrm(3, 4, int(r8))
  e.callSym("memcpy", relocs)
  e.addRSP(40)
  e.retInstr()
  let base = obj.sections[textSec].data.len
  for b in e.code:
    obj.sections[textSec].data.add b
  for r in relocs:
    obj.addReloc(textSec, CoffReloc(offset: base + r.off, target: r.sym,
                                    kind: crkRel32))
  obj.addSymbol CoffSymbol(name: "wmemcpy", section: textSec + 1,
                           value: base, function: true, external: true)

proc emitEntry(obj: var CoffObject; textSec, rdataSec: int; entrySym: string;
               prog: Program; diagCount: int; usesArgs: bool; usesFiber: bool;
               nstr: var int) =
  var e = Emitter()
  var relocs: seq[tuple[off: int, sym: string]]
  e.pushReg(rbp)
  e.movRR(rbp, rsp)
  e.subRSP(32)
  # Аргументы командной строки не приходят из регистров: на Windows их читает
  # сам рантайм (GetCommandLineW внутри cvn_rt_init_args). Нули в rcx/rdx —
  # явный контракт на случай fallback-пути: пустой список лучше мусора
  # загрузчика, который раньше попадал в argc/argv.
  if usesArgs:
    e.xorReg(rcx)
    e.xorReg(rdx)
    e.callSym("cvn_rt_init_args", relocs)
  else:
    e.callSym("cvn_rt_init", relocs)
  e.leaRip(rcx, "cvn_diag_table", relocs)
  e.movEaxImm(int32(diagCount))
  e.movRR(rdx, rax)
  e.callSym("cvn_rt_set_diag_table", relocs)
  if usesFiber:
    let fiberWorkers = if prog.opts.fiberWorkers > 0: prog.opts.fiberWorkers else: 0
    let stackKb = if prog.opts.stackKb > 0: prog.opts.stackKb else: 256
    if prog.opts.fiberLoopWorkers > 0:
      e.movEaxImm(int32(prog.opts.fiberLoopWorkers))
      e.movRR(rcx, rax)
      e.callSym("cvn_exec_set_loop_workers", relocs)
    # Домены-пулы (этап 7): таблица cvn_pool_spec {name*, int32 size} в .rdata.
    # Без неё задачи с pool id упираются в fatal("unknown pool id") — ровно то,
    # что делает C-путь через cvn_exec_run_pools.
    var poolSpecsSym = ""
    if prog.poolNames.len > 1:
      var nameSyms = newSeq[string](prog.poolNames.len)
      for i, name in prog.poolNames:
        nameSyms[i] = internString(obj, rdataSec, name, nstr)
      obj.sections[rdataSec].data.alignBytes(8)
      let at = obj.sections[rdataSec].data.len
      for i in 0 ..< prog.poolNames.len:
        let size = if i < prog.poolSizes.len: prog.poolSizes[i] else: 1
        let rowAt = at + i * 16
        obj.sections[rdataSec].data.put64 0'u64
        obj.sections[rdataSec].data.put32 uint32(size)
        obj.sections[rdataSec].data.put32 0'u32
        if nameSyms[i].len > 0:
          obj.addReloc(rdataSec, CoffReloc(offset: rowAt, target: nameSyms[i],
                                           kind: crkAddr64))
      poolSpecsSym = "cvn_pool_specs"
      obj.addSymbol CoffSymbol(name: poolSpecsSym, section: rdataSec + 1,
                               value: at, external: false)
    if poolSpecsSym.len > 0:
      e.subRSP(48)
      e.movEaxImm(0)
      e.movRR(rcx, rax)                       # CVN_THREADS_FIBER
      e.leaRip(rdx, entrySym, relocs)
      e.movEaxImm(int32(fiberWorkers))
      e.movRR(r8, rax)
      e.movEaxImm(int32(stackKb))
      e.movRR(r9, rax)
      e.leaRip(r10, poolSpecsSym, relocs)
      e.movMRSP(32, r10)
      e.movEaxImm(int32(prog.poolNames.len))
      e.movRR(r10, rax)
      e.movMRSP(40, r10)
      e.callSym("cvn_exec_run_pools", relocs)
      e.addRSP(48)
    else:
      e.leaRip(rdx, entrySym, relocs)
      e.movEaxImm(0)
      e.movRR(rcx, rax)
      e.movEaxImm(int32(fiberWorkers))
      e.movRR(r8, rax)
      e.movEaxImm(int32(stackKb))
      e.movRR(r9, rax)
      e.callSym("cvn_exec_run_mode", relocs)
  else:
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

proc isOptionJson(t: Type): bool =
  t != nil and t.kind == tyObject and t.name.startsWith("Option[") and
  t.ownerModule.endsWith("core/option")

proc isSeqJson(t: Type): bool =
  t != nil and t.kind == tyObject and t.name.startsWith("Seq[") and
  t.ownerModule.endsWith("core/seq")

proc emitJsonTables(obj: var CoffObject; prog: Program; rdataSec: int) =
  ## cvn_json_type/cvn_json_field в .rdata: тот же контракт, что у C-бэкенда.
  if prog.jsonTypes.len == 0:
    return
  template rdata: untyped = obj.sections[rdataSec]
  var cstrs = initTable[string, string]()
  var fieldSyms = initTable[string, string]()
  for t in prog.jsonTypes:
    if t.kind != tyObject or isOptionJson(t) or isSeqJson(t):
      continue
    rdata.data.alignBytes(8)
    let at = rdata.data.len
    let nm = "cvn_jdf_" & cSanitize(t.cname)
    # Массив field-элементов обязан быть непрерывным: строки имён пишем
    # только после него, иначе field[1] окажется на тексте имени field[0]
    # и рантайм прочитает "url" как указатель.
    for f in t.fields:
      rdata.data.put64 0
      rdata.data.put64 uint64(max(0, fieldOffset(t, f.name)))
      rdata.data.put64 0
    for i, f in t.fields:
      let e0 = at + i * 24
      let ns =
        if cstrs.hasKey(f.name): cstrs[f.name]
        else:
          let name = "cvn_js_" & $cstrs.len
          let sat = rdata.data.len
          for c in f.name:
            rdata.data.add byte(c)
          rdata.data.add 0'u8
          obj.addSymbol CoffSymbol(name: name, section: rdataSec + 1,
                                   value: sat, external: false)
          cstrs[f.name] = name
          name
      obj.addReloc(rdataSec, CoffReloc(offset: e0, target: ns, kind: crkAddr64))
      obj.addReloc(rdataSec, CoffReloc(offset: e0 + 16,
                                       target: jsonDescSymbol(f.typ),
                                       kind: crkAddr64))
    obj.addSymbol CoffSymbol(name: nm, section: rdataSec + 1, value: at,
                             external: true)
    fieldSyms[t.cname] = nm
  for t in prog.jsonTypes:
    if t.kind != tyObject:
      continue
    rdata.data.alignBytes(8)
    let at = rdata.data.len
    var kind = 6
    var elemSym = ""
    var fieldsSym = ""
    var count = 0
    var valueOff = 0
    if isOptionJson(t):
      kind = 4
      if t.typeArgs.len > 0:
        elemSym = jsonDescSymbol(t.typeArgs[0])
      valueOff = max(0, fieldOffset(t, "value"))
    elif isSeqJson(t):
      kind = 5
      if t.typeArgs.len > 0:
        elemSym = jsonDescSymbol(t.typeArgs[0])
    else:
      fieldsSym = fieldSyms.getOrDefault(t.cname, "")
      count = t.fields.len
    rdata.data.put32 uint32(kind)
    rdata.data.put32 0
    rdata.data.put64 0
    rdata.data.put64 0
    rdata.data.put64 uint64(count)
    rdata.data.put64 uint64(typeSize(t))
    rdata.data.put64 uint64(typeAlign(t))
    rdata.data.put64 uint64(valueOff)
    if elemSym.len > 0:
      obj.addReloc(rdataSec, CoffReloc(offset: at + 8, target: elemSym,
                                       kind: crkAddr64))
    if fieldsSym.len > 0:
      obj.addReloc(rdataSec, CoffReloc(offset: at + 16, target: fieldsSym,
                                       kind: crkAddr64))
    obj.addSymbol CoffSymbol(name: jsonDescSymbol(t), section: rdataSec + 1,
                             value: at, external: true)

proc emitNativeObject*(prog: Program; hirs: seq[HirProc]): string =
  if prog.opts.lib:
    nativeFail("E-NATIVE-UNSUPPORTED", "нативный бэкенд пока не собирает DLL",
               "режим --lib остаётся на C-бэкенде")
  var obj = CoffObject()
  pendingElemDestroy = @[]
  let textSec = obj.addSection(codeSection())
  let rdataSec = obj.addSection(rdataSection())
  let dataSec = obj.addSection(dataSection())
  let xdataSec = obj.addSection(CoffSection(name: ".xdata", alignment: 4,
      characteristics: ScnCntInitData or ScnMemRead))
  let pdataSec = obj.addSection(CoffSection(name: ".pdata", alignment: 4,
      characteristics: ScnCntInitData or ScnMemRead))
  var nstr = 0
  for hp in hirs:
    emitProc(textSec, xdataSec, pdataSec, obj, hp, prog, rdataSec, nstr)
  # Точки входа спавн-сайтов: по одной на сайт, имя совпадает с вызовом в теле.
  var sites = initHashSet[int]()
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op == hiSpawn and ins.siteId >= 0 and ins.symId >= 0 and
         ins.siteId notin sites:
        sites.incl ins.siteId
        emitSpawnThunk(textSec, xdataSec, pdataSec, obj, prog, ins.siteId, ins.symId)
  obj.emitData(prog, -1, dataSec, rdataSec)
  obj.emitJsonTables(prog, rdataSec)
  let entrySym = entryProcCName(prog)
  if entrySym.len == 0:
    nativeFail("E-NATIVE-UNSUPPORTED", "в программе нет процедуры main",
               "точка входа генерируется для main")
  obj.emitChkstk(textSec)
  obj.emitWmemcpy(textSec)
  # Деструкторы элементов Seq, которых потребовали destroy-пути: генерируются
  # после процедур, но до точки входа — ссылки уже разрешаются релокациями.
  var ei = 0
  while ei < pendingElemDestroy.len:
    emitElemDestroyHelper(textSec, obj, pendingElemDestroy[ei])
    inc ei
  var usesArgs = false
  for m in prog.modules:
    if m.path == "core/args":
      usesArgs = true
  var usesFiber = false
  for m in prog.modules:
    if m.path == "core/fiber/net":
      usesFiber = true
    if m.path == "core/fiber/signals":
      usesFiber = true
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op in {hiSpawn, hiAwait}:
        usesFiber = true
      elif ins.op in {hiCall, hiSpawn, hiFuncRef} and ins.symId >= 0 and
          ins.symId < prog.syms.len:
        if prog.syms[ins.symId].cname == "cvn_file_open_async":
          usesFiber = true
  if prog.opts.threads == tmThreads:
    usesFiber = false
  obj.emitEntry(textSec, rdataSec, entrySym, prog, prog.errDiags.len, usesArgs,
                usesFiber, nstr)
  result = obj.build()






