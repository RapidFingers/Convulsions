## Кодогенерация HIR -> C11 (плоский набор единиц трансляции).

import std/[strutils, tables, sets, algorithm, sequtils, json]
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import types, symbols, sema, hir, threads, options

proc cType(t: Type): string

proc resultSuffix(t: Type): string =
  case t.kind
  of tyInt: "i64"
  of tyBool: "bool"
  of tyChar: "u8"
  of tyRune: "u32"
  of tyPointer: "ptr"
  of tyString: "string"
  of tyWString: "wstring"
  of tyPtr: "ptr"
  of tyObject: "obj_" & cSanitize(t.cname)
  of tyIntN: (if t.intSigned: "i" else: "u") & $t.intBits
  of tyFloat: "f" & $t.floatBits
  of tyArray: "arr_" & cSanitize(typeKey(t))
  of tyProc: "fn_" & cSanitize(typeKey(t))
  of tyDistinct: "d_" & cSanitize(t.cname)
  of tyEnum: "e_" & cSanitize(t.cname)
  else: "x"

proc resultName(t: Type): string =
  if t.elem.kind == tyVoid:
    "cvn_error"
  elif t.elem.kind == tyString:
    "cvn_result_string"
  elif t.elem.kind == tyWString:
    "cvn_result_wstring"
  else:
    "cvn_result_" & resultSuffix(t.elem)

proc cType(t: Type): string =
  case t.kind
  of tyVoid: "void"
  of tyInt: "int64_t"
  of tyBool: "bool"
  of tyChar: "uint8_t"
  of tyRune: "uint32_t"
  of tyPointer: "void *"
  of tyString: "cvn_string"
  of tyWString: "cvn_wstring"
  of tyPtr:
    if t.elem.kind == tyObject:
      "struct " & t.elem.cname & " *"
    else:
      cType(t.elem) & " *"
  of tyTask: "cvn_task *"
  of tyObject: t.cname
  of tyProc: t.cname
  of tyResult: resultName(t)
  of tyError: "cvn_error"
  of tyErrorCode: "int32_t"
  of tyIntN:
    if t.intBits == 8:
      (if t.intSigned: "int8_t" else: "uint8_t")
    elif t.intBits == 16:
      (if t.intSigned: "int16_t" else: "uint16_t")
    elif t.intBits == 32:
      (if t.intSigned: "int32_t" else: "uint32_t")
    elif t.intBits == 64:
      (if t.intSigned: "int64_t" else: "uint64_t")
    elif t.intBits == 128:
      (if t.intSigned: "__int128" else: "unsigned __int128")
    else:
      "int64_t"
  of tyFloat: (if t.floatBits == 32: "float" else: "double")
  of tyArray: t.cname
  of tyDistinct: cType(t.elem)
  of tyEnum: t.cname
  else: "void"

proc jsonDescName(t: Type): string =
  if t.kind == tyInt: "cvn_json_int"
  elif t.kind == tyBool: "cvn_json_bool"
  elif t.kind == tyString: "cvn_json_string"
  else: "cvn_json_t_" & cSanitize(t.cname)

proc isSeqType(t: Type): bool =
  t.kind == tyObject and t.name.startsWith("Seq[") and
  t.ownerModule.endsWith("core/seq")

proc isOptionType(t: Type): bool =
  t.kind == tyObject and t.name.startsWith("Option[") and
  t.ownerModule.endsWith("core/option")

proc destroyTarget(t: Type): string =
  if t.kind == tyString:
    return "cvn_str_destroy"
  if t.kind == tyWString:
    return "cvn_wstr_destroy"
  if t.kind == tyObject:
    if t.destructorCName.len > 0:
      return t.destructorCName
    if not t.opaque:
      return "cvn_destroy_" & cSanitize(t.cname)
  ""

proc cStringLit(s: string): string =
  result = "\""
  for c in s:
    result.add "\\x" & toHex(ord(c), 2)
  result.add "\""

proc cFileLit(s: string): string =
  ## Имя файла для директивы #line: препроцессор не раскрывает \x-escape в
  ## имени файла, поэтому простое экранирование; обратные слэши → прямые.
  result = "\""
  for ch in s:
    if ch == '\\':
      result.add '/'
    elif ch == '"':
      result.add "\\\""
    elif ch == '\n' or ch == '\r':
      result.add ' '
    else:
      result.add ch
  result.add "\""

proc fieldC(name: string): string =
  cSanitize(name)

proc pathText(root: string; path: seq[string]; rootPtr: bool): string =
  if path.len == 0:
    return (if rootPtr: "*" & root else: root)
  result = root
  result.add(if rootPtr: "->" else: ".")
  for i, p in path:
    if i > 0:
      result.add "."
    result.add fieldC(p)

proc localSlotName(prog: Program; hp: HirProc; slot: int): string =
  ## Имя локала в C: в debug с картой исходников — читаемое (v_<имя>_<слот>),
  ## иначе прежнее v<слот> (release и --no-line-map сохраняют байты вывода).
  if lineMapEnabled(prog.opts) and slot >= 0 and slot < hp.slotNames.len and
     hp.slotNames[slot].len > 0:
    var s = "v_"
    for ch in hp.slotNames[slot]:
      if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
        s.add ch
      else:
        s.add '_'
    return s & "_" & $slot
  "v" & $slot

template localName(slot: int): string =
  localSlotName(prog, hp, slot)

proc splitWhere(w: string): (string, int) =
  ## "файл:строка" → (файл, строка); последняя ':' — путь может быть с диском.
  let k = w.rfind(':')
  if k <= 0:
    return (w, 0)
  var n = 0
  try:
    n = parseInt(w[k + 1 .. ^1])
  except ValueError:
    return (w, 0)
  (w[0 ..< k], n)

proc paramList(prog: Program; hp: HirProc): string =
  if hp.paramCount == 0:
    return "void"
  for i in 0 ..< hp.paramCount:
    if i > 0:
      result.add ", "
    result.add cType(hp.slotTypes[i]) & " " & localSlotName(prog, hp, i)

proc externParamTypes(t: Type): string =
  ## Типы параметров C-обёртки {.dynlib.} для typedef функции.
  if t.params.len == 0:
    return "void"
  var parts: seq[string]
  for i, p in t.params:
    var ps = cType(p)
    if i < t.paramVars.len and t.paramVars[i]:
      ps = ps & " *"
    parts.add ps
  parts.join(", ")

proc externParamDecls(t: Type): string =
  ## Именованные параметры (v0..vN) прототипа и определения обёртки.
  if t.params.len == 0:
    return "void"
  var parts: seq[string]
  for i, p in t.params:
    var ps = cType(p)
    if i < t.paramVars.len and t.paramVars[i]:
      ps = ps & " *"
    parts.add ps & " v" & $i
  parts.join(", ")

proc callConv(sym: Symbol): string =
  ## Префикс соглашения вызова в C-объявлении процедуры.
  ## Пусто для обычного C ABI; CVN_STDCALL — только по прагме {.stdcall.}.
  result = if sym.stdcall: "CVN_STDCALL " else: ""

proc dynamicProcs(prog: Program): seq[Symbol] =
  for sym in prog.procs:
    if sym.kind == skProc and sym.dynamic:
      result.add sym

proc binOp(op: string): string =
  case op
  of "and": "&&"
  of "or": "||"
  else: op

proc shiftMask(t: Type): int =
  if t.kind == tyInt: 63
  elif t.kind == tyIntN: max(1, t.intBits) - 1
  elif t.kind == tyChar: 7
  else: 63

proc isUnsignedShiftType(t: Type): bool =
  if t.kind == tyIntN: not t.intSigned
  elif t.kind == tyChar: true
  else: false

proc unsignedCType(bits: int): string =
  case bits
  of 8: "uint8_t"
  of 16: "uint16_t"
  of 32: "uint32_t"
  else: "uint64_t"

proc profEnabled(prog: Program): bool =
  ## Процедурные таймеры (CVN_PROF=1): обёртка достижимых процедур вызовами
  ## cvn_prof_enter(id)/cvn_prof_exit(id). Только debug со встроенной картой
  ## процедур (id — номер процедуры в cvn_map_procs); в release и в режиме
  ## ОС-потоков обёртки не генерируются.
  if prog.opts.profileFunctions:
    return true
  lineMapEnabled(prog.opts) and not prog.opts.release and
    prog.opts.threads != tmThreads

proc profExit(acc: var string; profId: int) =
  if profId >= 0:
    acc.add "  cvn_prof_exit(" & $profId & ");\n"

proc emitInstr(acc: var string; prog: Program; hp: HirProc; sym: Symbol;
               ins: HirInstr; profId: int = -1) =
  let ret = sym.typ.ret
  case ins.op
  of hiLabel:
    acc.add "L" & $ins.label & ": ;\n"
  of hiJmp:
    acc.add "  goto L" & $ins.label & ";\n"
  of hiJmpIfFalse:
    acc.add "  if (!" & localName(ins.a) & ") goto L" & $ins.label &
            ";\n"
  of hiConstInt:
    acc.add "  " & localName(ins.dst) & " = (" &
            cType(hp.slotTypes[ins.dst]) & ")INT64_C(" & $ins.imm & ");\n"
  of hiConstU64:
    acc.add "  " & localName(ins.dst) & " = (" &
            cType(hp.slotTypes[ins.dst]) & ")UINT64_C(" & $ins.uimm & ");\n"
  of hiConstWide:
    let wt = hp.slotTypes[ins.dst]
    let wct = cType(wt)
    let wcast = if ins.wideSigned: "__int128" else: "unsigned __int128"
    acc.add "  " & localName(ins.dst) & " = (" & wct &
            ")(((" & wcast & ")UINT64_C(" & $ins.wideHigh & ")) << 64 | " &
            "(" & wcast & ")UINT64_C(" & $ins.wideLow & "));\n"
  of hiConstFloat:
    acc.add "  " & localName(ins.dst) & " = (" &
            cType(hp.slotTypes[ins.dst]) & ")(" &
            formatFloat(ins.fimm, ffDecimal, 17) & ");\n"
  of hiConstStr:
    acc.add "  " & localName(ins.dst) & " = cvn_slit_" & $ins.strIdx & ";\n"
  of hiConstWStr:
    acc.add "  " & localName(ins.dst) & " = cvn_slit_w" & $ins.strIdx & ";\n"
  of hiCall:
    # Метка «точка в коде» для watchdog: дешёвый store статической строки,
    # только в debug-сборке (в release не генерируется вовсе).
    if ins.where.len > 0 and not prog.opts.release and
       prog.opts.threads != tmThreads:
      acc.add "  cvn_task_mark(" & cStringLit(ins.where) & ");\n"
    let callee = prog.syms[ins.symId]
    var call = callee.cname & "("
    for i, a in ins.args:
      if i > 0:
        call.add ", "
      call.add localName(a)
    call.add ")"
    if ins.dst >= 0:
      acc.add "  " & localName(ins.dst) & " = " & call & ";\n"
    else:
      acc.add "  " & call & ";\n"
  of hiPrint:
    var parts: seq[string]
    for i, ch in ins.chunks:
      if ch.len > 0:
        parts.add "cvn_pp_text(" & cStringLit(ch) & ", " & $ch.len & ")"
      if i < ins.args.len:
        let slot = ins.args[i]
        case hp.slotTypes[slot].kind
        of tyInt:
          parts.add "cvn_pp_int(" & localName(slot) & ")"
        of tyBool:
          parts.add "cvn_pp_bool(" & localName(slot) & ")"
        of tyString:
          parts.add "cvn_pp_str(" & localName(slot) & ")"
        else:
          parts.add "cvn_pp_int(0)"
    if parts.len == 0:
      parts.add "cvn_pp_text(\"\", 0)"
    acc.add "  {\n"
    acc.add "    cvn_print_part __pp[" & $parts.len & "] = {" &
            parts.join(", ") & "};\n"
    acc.add "    " & localName(ins.dst) & " = cvn_io_print_parts(__pp, " &
            $parts.len & ");\n"
    acc.add "  }\n"
  of hiFuncRef:
    let callee = prog.syms[ins.symId]
    acc.add "  " & localName(ins.dst) & " = " & callee.cname & ";\n"
  of hiCallPtr:
    let ft = ins.typeRef
    var parts: seq[string]
    for i, p in ft.params:
      var ps = cType(p)
      if i < ft.paramVars.len and ft.paramVars[i]:
        ps = ps & " *"
      parts.add ps
    if parts.len == 0:
      parts.add "void"
    var call = "((" & cType(ft.ret) & " (*)(" & parts.join(", ") &
               "))" & localName(ins.a) & ")("
    for i, a in ins.args:
      if i > 0:
        call.add ", "
      call.add localName(a)
    call.add ")"
    if ins.dst >= 0:
      acc.add "  " & localName(ins.dst) & " = " & call & ";\n"
    else:
      acc.add "  " & call & ";\n"
  of hiJsonEncode:
    acc.add "  " & localName(ins.dst) & " = cvn_json_encode(&" &
            jsonDescName(ins.typeRef) & ", " & localName(ins.a) & ", " &
            localName(ins.b) & ");\n"
  of hiJsonDecode:
    acc.add "  {\n"
    acc.add "    " & cType(ins.typeRef) & " __j; memset(&__j, 0, sizeof __j);\n"
    acc.add "    cvn_error __je = cvn_json_decode(&" &
            jsonDescName(ins.typeRef) & ", " & localName(ins.a) &
            ".ptr, " & localName(ins.a) & ".len, " &
            localName(ins.b) & ", &__j);\n"
    acc.add "    memset(&" & localName(ins.dst) & ", 0, sizeof " &
            localName(ins.dst) & ");\n"
    acc.add "    if (__je.code != 0) { " & localName(ins.dst) &
            ".tag = 1u; " & localName(ins.dst) & ".u.err = __je; }\n"
    acc.add "    else { " & localName(ins.dst) & ".tag = 0u; " &
            localName(ins.dst) & ".u.ok = __j; }\n"
    acc.add "  }\n"
  of hiJsonFree:
    acc.add "  cvn_json_free(&" & jsonDescName(ins.typeRef) & ", " &
            localName(ins.a) & ");\n"
  of hiIsNull:
    acc.add "  " & localName(ins.dst) & " = (" & localName(ins.a) &
            " == NULL);\n"
  of hiFail:
    if prog.opts.errorPathEnabled and ins.where.len > 0:
      acc.add "  cvn_err_path_push(" & cStringLit(ins.where) & ");\n"
    acc.add "  memset(&" & localName(ins.dst) & ", 0, sizeof " &
            localName(ins.dst) & ");\n"
    let origin = "(uint16_t)" & $ins.imm
    if ins.typeRef.kind == tyVoid:
      acc.add "  " & localName(ins.dst) &
              " = cvn_error_make_at((int32_t)" & localName(ins.a) & ", " &
              origin & ");\n"
    else:
      acc.add "  " & localName(ins.dst) & ".tag = 1u;\n"
      acc.add "  " & localName(ins.dst) &
              ".u.err = cvn_error_make_at((int32_t)" & localName(ins.a) &
              ", " & origin & ");\n"
  of hiErrDetail:
    acc.add "  " & localName(ins.dst) & " = (int64_t)cvn_error_detail(" &
            localName(ins.a) & ");\n"
  of hiErrMessage:
    acc.add "  { const char *__m = cvn_error_text(" & localName(ins.a) &
            ");\n"
    acc.add "    " & localName(ins.dst) & ".ptr = (char *)__m;\n"
    acc.add "    " & localName(ins.dst) & ".len = (int64_t)strlen(__m);\n"
    acc.add "    " & localName(ins.dst) & ".cap = " & localName(ins.dst) &
            ".len + 1;\n"
    acc.add "    " & localName(ins.dst) & ".alloc = cvn_null_allocator(); }\n"
  of hiErrOrigin:
    acc.add "  { const char *__m = cvn_error_origin_text(" &
            localName(ins.a) & ");\n"
    acc.add "    if (__m == NULL) __m = \"\";\n"
    acc.add "    " & localName(ins.dst) & ".ptr = (char *)__m;\n"
    acc.add "    " & localName(ins.dst) & ".len = (int64_t)strlen(__m);\n"
    acc.add "    " & localName(ins.dst) & ".cap = " & localName(ins.dst) &
            ".len + 1;\n"
    acc.add "    " & localName(ins.dst) & ".alloc = cvn_null_allocator(); }\n"
  of hiDestroy:
    let dt = destroyTarget(hp.slotTypes[ins.a])
    let dw = if ins.where.len > 0: cStringLit(ins.where) else: "NULL"
    let dsz = "(int64_t)sizeof(" & cType(hp.slotTypes[ins.a]) & ")"
    let dtn = cStringLit(hp.slotTypes[ins.a].name)
    acc.add "#ifdef CVN_DEBUG_ALLOC\n"
    acc.add "  cvn_dbg_check_destroy((void *)&" & localName(ins.a) &
            ", " & dtn & ", " & dw & ");\n"
    acc.add "  cvn_dbg_destroy_site(" & dw & ");\n"
    acc.add "  cvn_dbg_destroy_begin((void *)&" & localName(ins.a) & ", " &
            dsz & ", " & dtn & ");\n"
    acc.add "#endif\n"
    acc.add "  " & (if dt.len > 0: dt else: "cvn_str_destroy") & "(&" &
            localName(ins.a) & ");\n"
    acc.add "#ifdef CVN_DEBUG_ALLOC\n"
    acc.add "  cvn_dbg_destroy_end((void *)&" & localName(ins.a) & ", " &
            dsz & ", " & dtn & ");\n"
    acc.add "#endif\n"
  of hiCheckResult:
    let st = hp.slotTypes[ins.a]
    if st.elem.kind == tyVoid:
      acc.add "  if (" & localName(ins.a) & ".code != 0) goto L" &
              $ins.label & ";\n"
    else:
      acc.add "  if (" & localName(ins.a) & ".tag != 0) goto L" &
              $ins.label & ";\n"
  of hiCheckResultRegion:
    let st = hp.slotTypes[ins.a]
    if st.elem.kind == tyVoid:
      acc.add "  if (" & localName(ins.a) & ".code != 0) { " &
              localName(ins.dst) & " = " & localName(ins.a) & "; goto L" &
              $ins.label & "; }\n"
    else:
      acc.add "  if (" & localName(ins.a) & ".tag != 0) { " &
              localName(ins.dst) & " = " & localName(ins.a) &
              ".u.err; goto L" & $ins.label & "; }\n"
  of hiExtractOk:
    acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) &
            ".u.ok;\n"
  of hiResultErrCode:
    let st = hp.slotTypes[ins.a]
    if st.kind == tyResult and st.elem.kind == tyVoid:
      acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) &
              ".code;\n"
    else:
      acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) &
              ".u.err.code;\n"
  of hiMov:
    acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) & ";\n"
  of hiBinary:
    let ta = hp.slotTypes[ins.a]
    if ins.text in ["<<", ">>"] and ta != nil and
       (ta.kind == tyInt or ta.kind == tyIntN or ta.kind == tyChar):
      let bits = if ta.kind == tyInt: 64
                 elif ta.kind == tyIntN: max(1, ta.intBits)
                 else: 8
      let mask = shiftMask(ta)
      let a = localName(ins.a)
      let b = localName(ins.b)
      let dst = localName(ins.dst)
      let dct = cType(hp.slotTypes[ins.dst])
      let uct = unsignedCType(bits)
      let cnt = "(((uint64_t)(" & b & ")) & " & $mask & "u)"
      if ins.text == "<<":
        # Сдвиг влево — через uint64: без UB для отрицательных и count >= bits.
        acc.add "  " & dst & " = (" & dct & ")((" & uct &
                ")(((uint64_t)(" & a & ")) << " & cnt & "));\n"
      elif isUnsignedShiftType(ta):
        acc.add "  " & dst & " = (" & dct & ")(((uint64_t)(" & a &
                ")) >> " & cnt & ");\n"
      else:
        # Арифметический сдвиг вправо переносимо: отрицательное значение
        # сдвигается через инверсию uint64, положительное — логически.
        let x = "((int64_t)(" & a & "))"
        acc.add "  " & dst & " = (" & dct & ")((" & x & " >= 0) ? " &
                "(int64_t)(((uint64_t)" & x & ") >> " & cnt &
                ") : (int64_t)~((~(uint64_t)" & x & ") >> " & cnt & "));\n"
    else:
      acc.add "  " & localName(ins.dst) & " = (" & localName(ins.a) & " " &
              binOp(ins.text) & " " & localName(ins.b) & ");\n"
  of hiStrEqual:
    acc.add "  " & localName(ins.dst) & " = cvn_str_equal(" &
            localName(ins.a) & ", " & localName(ins.b) & ");\n"
  of hiWStrEqual:
    acc.add "  " & localName(ins.dst) & " = cvn_wstr_equal(" &
            localName(ins.a) & ", " & localName(ins.b) & ");\n"
  of hiHash:
    case ins.typeRef.kind
    of tyString:
      acc.add "  " & localName(ins.dst) & " = cvn_hash_string(" &
              localName(ins.a) & ");\n"
    of tyWString:
      acc.add "  " & localName(ins.dst) & " = cvn_wstr_hash(" &
              localName(ins.a) & ");\n"
    of tyPtr, tyPointer:
      acc.add "  " & localName(ins.dst) & " = cvn_hash_ptr((void *)" &
              localName(ins.a) & ");\n"
    else:
      acc.add "  " & localName(ins.dst) & " = cvn_hash_i64((int64_t)" &
              localName(ins.a) & ");\n"
  of hiUnary:
    case ins.imm
    of 1:
      acc.add "  " & localName(ins.dst) & " = !" & localName(ins.a) & ";\n"
    of 2:
      acc.add "  " & localName(ins.dst) & " = -" & localName(ins.a) & ";\n"
    of 3:
      acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) & ";\n"
    of 4:
      acc.add "  " & localName(ins.dst) & " = ~" & localName(ins.a) & ";\n"
    else:
      discard
  of hiConv:
    acc.add "  " & localName(ins.dst) & " = (" & cType(ins.convType) & ")" &
            localName(ins.a) & ";\n"
  of hiStrLen:
    acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) & ".len;\n"
  of hiStrPtr:
    acc.add "  " & localName(ins.dst) & " = (uint8_t *)" &
            localName(ins.a) & ".ptr;\n"
  of hiPtrOffset:
    acc.add "  " & localName(ins.dst) & " = (" & cType(ins.typeRef) &
            ")((char *)" & localName(ins.a) & " + " & localName(ins.b) &
            " * (int64_t)sizeof(*" & localName(ins.a) & "));\n"
  of hiPtrCast:
    acc.add "  " & localName(ins.dst) & " = (" & cType(ins.typeRef) &
            ")" & localName(ins.a) & ";\n"
  of hiAddrSlot:
    acc.add "  " & localName(ins.dst) & " = &" & localName(ins.a) & ";\n"
  of hiPtrLoad:
    acc.add "  " & localName(ins.dst) & " = *((" & cType(ins.typeRef) &
            " *)((char *)" & localName(ins.a) & " + " &
            localName(ins.b) & " * (int64_t)sizeof(" & cType(ins.typeRef) &
            ")));\n"
  of hiPtrStore:
    acc.add "  *((" & cType(ins.typeRef) & " *)((char *)" &
            localName(ins.a) & " + " & localName(ins.b) &
            " * (int64_t)sizeof(" & cType(ins.typeRef) & "))) = " &
            localName(ins.c) & ";\n"
  of hiArrayLit:
    acc.add "  memset(&" & localName(ins.dst) & ", 0, sizeof " &
            localName(ins.dst) & ");\n"
    for i, a in ins.args:
      acc.add "  " & localName(ins.dst) & ".data[" & $i & "] = " &
              localName(a) & ";\n"
  of hiElemAddr:
    acc.add "  " & localName(ins.dst) & " = (" & cType(ins.typeRef) &
            " *)((char *)" & localName(ins.a) & " + " & localName(ins.b) &
            " * (int64_t)sizeof(" & cType(ins.typeRef) & "));\n"
  of hiReinterpret:
    let srcT = hp.slotTypes[ins.a]
    let dstT = hp.slotTypes[ins.dst]
    acc.add "  {\n"
    acc.add "    _Static_assert(sizeof(" & cType(srcT) & ") == sizeof(" &
            cType(dstT) & "), \"cvn cast: size mismatch\");\n"
    acc.add "    memset(&" & localName(ins.dst) & ", 0, sizeof " &
            localName(ins.dst) & ");\n"
    acc.add "    memcpy(&" & localName(ins.dst) & ", &" & localName(ins.a) &
            ", sizeof " & localName(ins.dst) & ");\n"
    acc.add "  }\n"
  of hiAssert:
    acc.add "  if (!" & localName(ins.a) & ") cvn_rt_assert_fail(" &
            cStringLit(ins.where) & ", " & cStringLit(ins.text) & ");\n"
  of hiPathGet:
    acc.add "  " & localName(ins.dst) & " = " &
            pathText(localName(ins.a), ins.path, ins.rootPtr) & ";\n"
  of hiPathSet:
    acc.add "  " & pathText(localName(ins.a), ins.path, ins.rootPtr) &
            " = " & localName(ins.b) & ";\n"
  of hiPathAddr:
    if ins.path.len == 0 and not ins.rootPtr:
      acc.add "  " & localName(ins.dst) & " = &" & localName(ins.a) & ";\n"
    elif ins.path.len == 0 and ins.rootPtr:
      acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) & ";\n"
    else:
      acc.add "  " & localName(ins.dst) & " = &" &
              pathText(localName(ins.a), ins.path, ins.rootPtr) & ";\n"
  of hiPathDestroy:
    let target = destroyTarget(ins.typeRef)
    if target.len > 0:
      var targetAddr: string
      if ins.path.len == 0 and ins.rootPtr:
        targetAddr = localName(ins.a)
      elif ins.path.len == 0:
        targetAddr = "&" & localName(ins.a)
      else:
        targetAddr = "&" &
                     pathText(localName(ins.a), ins.path, ins.rootPtr)
      let dw = if ins.where.len > 0: cStringLit(ins.where) else: "NULL"
      let dsz = "(int64_t)sizeof(" & cType(ins.typeRef) & ")"
      let dtn = cStringLit(ins.typeRef.name)
      acc.add "#ifdef CVN_DEBUG_ALLOC\n"
      acc.add "  cvn_dbg_check_destroy((void *)(" & targetAddr & "), " &
              dtn & ", " & dw & ");\n"
      acc.add "  cvn_dbg_destroy_site(" & dw & ");\n"
      acc.add "  cvn_dbg_destroy_begin((void *)(" & targetAddr & "), " &
              dsz & ", " & dtn & ");\n"
      acc.add "#endif\n"
      acc.add "  " & target & "(" & targetAddr & ");\n"
      acc.add "#ifdef CVN_DEBUG_ALLOC\n"
      acc.add "  cvn_dbg_destroy_end((void *)(" & targetAddr & "), " &
              dsz & ", " & dtn & ");\n"
      acc.add "#endif\n"
  of hiLoadPtr:
    acc.add "  " & localName(ins.dst) & " = *" & localName(ins.a) & ";\n"
  of hiStorePtr:
    acc.add "  *" & localName(ins.a) & " = " & localName(ins.b) & ";\n"
  of hiObjInit:
    acc.add "  " & localName(ins.dst) & " = cvn_new_" &
            ins.typeRef.cname & "();\n"
  of hiObjCreate:
    acc.add "  " & localName(ins.dst) & " = cvn_alloc_tagged(" &
            localName(ins.a) & ", (int64_t)sizeof(" &
            cType(ins.typeRef) & "), (int64_t)_Alignof(" &
            cType(ins.typeRef) & "), " &
            cStringLit(ins.typeRef.name) & ", " &
            cStringLit(ins.where) & ");\n"
    acc.add "  if (" & localName(ins.dst) & ".tag == 0) {\n"
    acc.add "    *(" & cType(ins.typeRef) & " *)" &
            localName(ins.dst) & ".u.ok = "
    if ins.b >= 0:
      acc.add localName(ins.b) & ";\n"
    else:
      acc.add "cvn_new_" & ins.typeRef.cname & "();\n"
    acc.add "  }\n"
  of hiObjFree:
    let fw = if ins.where.len > 0: cStringLit(ins.where) else: "NULL"
    acc.add "  cvn_free_tagged(" & localName(ins.a) & ", " &
            localName(ins.b) & ", (int64_t)sizeof(" &
            cType(ins.typeRef) & "), " & fw & ");\n"
  of hiSpawn:
    # Параллельность решается на уровне сайта (см. isolation.nim): тело задачи
    # безопасно и регионы аргументов доказанно не пересекаются. Доверенная
    # {.lockfree.} отмечается там же — параллельно, без проверок.
    let noLock =
      if (hp.symId, ins.siteId) in prog.parallelSites: "1" else: "0"
    # Вид буфера результата: от него зависит, как рантайм превратит panic
    # внутри задачи в error.Panic вместо завершения процесса.
    let resKind =
      if ins.typeRef.kind == tyResult and ins.typeRef.elem.kind == tyVoid:
        "CVN_RESULT_ERROR_KIND"
      else:
        "CVN_RESULT_TAGGED_KIND"
    # Исполнение без стека: чистая процедура по определению анализа не
    # паркуется (запрещены await/sleep/каналы/IO/spawn), поэтому фибра ей не
    # нужна — задача исполняется прямым вызовом на стеке воркера.
    let stackless =
      if ins.symId >= 0 and ins.symId in prog.pureProcs: "1" else: "0"
    # Пул задачи: домен калибра (этап 7). -1 — наследовать пул порождающей
    # задачи (так программы без прагм остаются в пуле main).
    var poolArg =
      if ins.symId >= 0: $prog.procPool.getOrDefault(ins.symId, -1)
      else: "-1"
    if ins.imm == 1:
      if ins.b >= 0:
        poolArg = "cvn_pool_pick(" & $ins.a & ", " & $ins.b & ")"
      else:
        poolArg = "cvn_pool_pick(" & $ins.a & ", cvn_pool_family_count(" &
                  $ins.a & "))"
    elif ins.imm == 2:
      poolArg = "cvn_pool_at(" & $ins.a & ", " & localName(ins.c) & ")"
    # Хендл нигде не ожидается -> `discard spawn`: задача отсоединённая,
    # освободится сама по завершении (release для неё не эмитится).
    # Слот хендла проходит через hiMov (`let t = spawn ...`), поэтому
    # «ожидается» ищем с размоткой mov-цепочек от каждого await.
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
          if not movSrc.hasKey(cur):
            break
          cur = movSrc[cur]
          inc guard
    let detached = ins.dst notin awaited
    acc.add "  {\n"
    acc.add "    cvn_spawn_env_" & $ins.siteId & " __env;\n"
    acc.add "    memset(&__env, 0, sizeof __env);\n"
    for i, a in ins.args:
      acc.add "    __env.a" & $i & " = " & localName(a) & ";\n"
    acc.add "    " & localName(ins.dst) & " = cvn_task_spawn_typed(" &
            "cvn_spawn_entry_" & $ins.siteId & ", &__env, " &
            "(int64_t)sizeof __env, (int64_t)sizeof(" &
            cType(ins.typeRef) & "), " & noLock & ", " & resKind & ", " &
            stackless & ", " & (if detached: "1" else: "0") & ", " &
            poolArg & ");\n"
    acc.add "  }\n"
  of hiAwait:
    acc.add "  {\n"
    acc.add "    void *__r = cvn_task_await(" & localName(ins.a) & ");\n"
    if ins.typeRef.elem.kind == tyVoid:
      acc.add "    " & localName(ins.dst) & " = __r == NULL ? " &
              "cvn_error_make(CVN_ERR_TASK) : *(cvn_error *)__r;\n"
    else:
      acc.add "    if (__r == NULL) {\n"
      acc.add "      " & localName(ins.dst) & ".tag = 1u;\n"
      acc.add "      " & localName(ins.dst) & ".u.err = " &
              "cvn_error_make(CVN_ERR_TASK);\n"
      acc.add "    } else {\n"
      acc.add "      " & localName(ins.dst) & " = *(" &
              cType(ins.typeRef) & " *)__r;\n"
      acc.add "    }\n"
    # Результат скопирован — хендл отпускаем (задача линейна). Делаем это до
    # обработки ошибки, чтобы покрыть и путь `try`.
    acc.add "    cvn_task_release(" & localName(ins.a) & ");\n"
    acc.add "  }\n"
  of hiSizeof:
    acc.add "  " & localName(ins.dst) & " = (int64_t)sizeof(" &
            cType(ins.typeRef) & ");\n"
  of hiAlignof:
    acc.add "  " & localName(ins.dst) & " = (int64_t)_Alignof(" &
            cType(ins.typeRef) & ");\n"
  of hiOffsetof:
    acc.add "  " & localName(ins.dst) & " = (int64_t)offsetof(" &
            cType(ins.typeRef) & ", " & fieldC(ins.text) & ");\n"
  of hiRet:
    profExit(acc, profId)
    if ret.kind == tyVoid:
      acc.add "  return;\n"
    elif ins.a >= 0:
      acc.add "  return " & localName(ins.a) & ";\n"
    else:
      acc.add "  return ret;\n"
  of hiRetVal:
    acc.add "  ret.tag = 0;\n"
    acc.add "  ret.u.ok = " & localName(ins.a) & ";\n"
    profExit(acc, profId)
    acc.add "  return ret;\n"
  of hiRetErrFrom:
    if prog.opts.errorPathEnabled and ins.where.len > 0:
      acc.add "  cvn_err_path_push(" & cStringLit(ins.where) & ");\n"
    let srcT = hp.slotTypes[ins.a]
    let errExpr =
      if srcT.kind == tyResult and srcT.elem.kind == tyVoid:
        localName(ins.a)
      else:
        localName(ins.a) & ".u.err"
    if ret.kind == tyResult and ret.elem.kind == tyVoid:
      acc.add "  ret = " & errExpr & ";\n"
    else:
      acc.add "  ret.tag = 1;\n"
      acc.add "  ret.u.err = " & errExpr & ";\n"
    profExit(acc, profId)
    acc.add "  return ret;\n"
  of hiExtractErr:
    # Ошибка из результата: `!void`-слот сам является cvn_error.
    let srcT = hp.slotTypes[ins.a]
    let errExpr =
      if srcT.kind == tyResult and srcT.elem.kind == tyVoid:
        localName(ins.a)
      else:
        localName(ins.a) & ".u.err"
    acc.add "  " & localName(ins.dst) & " = " & errExpr & ";\n"
  of hiCleanupFail:
    # Первая ошибка очистки запоминается; вторая и следующие только репортятся.
    acc.add "  if (" & localName(ins.dst) & ".code == 0) " &
            localName(ins.dst) & " = " & localName(ins.a) & ";\n"
    if ins.b >= 0:
      acc.add "  cvn_cleanup_failed(" & localName(ins.b) & ", " &
              localName(ins.a) & ");\n"
    else:
      acc.add "  cvn_cleanup_failed(cvn_error_make(0), " &
              localName(ins.a) & ");\n"
    acc.add "  goto L" & $ins.label & ";\n"
  of hiPoolConfigure:
    let pname = (if ins.symId >= 0 and ins.symId < prog.syms.len:
                   prog.syms[ins.symId].name else: "domain")
    acc.add "  cvn_pool_configure(" & $ins.imm & ", " & localName(ins.a) &
            ", \"" & pname & "\");\n"
  of hiPoolCount:
    acc.add "  " & localName(ins.dst) & " = cvn_pool_family_count(" &
            $ins.imm & ");\n"
  of hiErrPathReset:
    if prog.opts.errorPathEnabled:
      acc.add "  cvn_err_path_reset();\n"
  of hiNop:
    discard

proc emitProc(acc: var string; prog: Program; hp: HirProc; cfileName: string;
              profId: int = -1) =
  let sym = prog.syms[hp.symId]
  let ret = sym.typ.ret
  let mapsOn = lineMapEnabled(prog.opts)
  acc.add cType(ret) & " " & callConv(sym) & sym.cname & "(" &
          paramList(prog, hp) & ") {\n"
  if ret.kind != tyVoid:
    acc.add "  " & cType(ret) & " ret = {0};\n"
  for i in hp.paramCount ..< hp.slotTypes.len:
    acc.add "  " & cType(hp.slotTypes[i]) & " " &
            localSlotName(prog, hp, i) & " = {0};\n"
  for i in 0 ..< hp.slotTypes.len:
    acc.add "  (void)" & localSlotName(prog, hp, i) & ";\n"
  if profId >= 0:
    acc.add "  cvn_prof_enter(" & $profId & ");\n"
  # Обратные переходы (циклы) — тоже точки в коде: CPU-bound задача без
  # вызовов иначе не давала бы watchdog'у никакой позиции.
  var labelPos = initTable[int, int]()
  if not prog.opts.release:
    for i, ins in hp.instrs:
      if ins.op == hiLabel:
        labelPos[ins.label] = i
  var mapFile = ""
  var mapLine = -1
  for i, ins in hp.instrs:
    # Карта исходников (debug, --line-map): перед инструкцией с известной
    # позицией ставим #line, чтобы cc, backtrace и профайлер указывали на .conv.
    if mapsOn and ins.where.len > 0:
      let (wf, wl) = splitWhere(ins.where)
      if wl > 0 and (wf != mapFile or wl != mapLine):
        acc.add "#line " & $wl & " " & cFileLit(wf) & "\n"
        mapFile = wf
        mapLine = wl
    if not prog.opts.release and prog.opts.threads != tmThreads and
       ins.op == hiJmp and ins.where.len > 0 and
       labelPos.getOrDefault(ins.label, i) < i:
      acc.add "  cvn_task_mark(" & cStringLit(ins.where) & ");\n"
    emitInstr(acc, prog, hp, sym, ins, profId)
  profExit(acc, profId)
  if ret.kind == tyVoid:
    acc.add "  return;\n"
  else:
    acc.add "  return ret;\n"
  acc.add "}\n\n"
  if mapsOn and mapLine != -1:
    # Возвращаем нумерацию строк сгенерированного C-файла.
    acc.add "#line " & $(acc.count('\n') + 2) & " " & cFileLit(cfileName) & "\n"

type
  SpawnSite = object
    id: int
    symId: int
    where: string
    argTypes: seq[Type]
    retType: Type

  GeneratedFile* = object
    name*: string
    content*: string

proc collectIncludes(prog: Program): seq[string] =
  result = @["<stdint.h>", "<stddef.h>", "<stdbool.h>", "<string.h>"]
  for m in prog.modules:
    for h in m.headers:
      if h notin result:
        result.add h
  if "<cvnrt.h>" notin result:
    result.add "<cvnrt.h>"
  if prog.jsonTypes.len > 0 and "<cvnrt_json.h>" notin result:
    result.add "<cvnrt_json.h>"

proc needsResultTypedef(t: Type): bool =
  ## Нужен ли отдельный C-typedef для `!T`: канонические `cvn_result_*`
  ## (void/string/Rune/int/ptr/pointer/uint32) и opaque-объекты уже есть в
  ## cvnrt.h/заголовках.
  if t == nil or t.kind != tyResult or t.elem == nil:
    return false
  let e = t.elem
  e.kind notin {tyVoid, tyString, tyWString, tyRune, tyInt, tyPtr,
                tyPointer} and
    not (e.kind == tyIntN and e.intBits == 32 and not e.intSigned) and
    not (e.kind == tyObject and e.opaque)

proc resultTypedefText(t: Type): string =
  "typedef struct { uint32_t tag; uint32_t _pad; union { " & cType(t.elem) &
    " ok; cvn_error err; } u; } " & resultName(t) & ";\n"

proc collectResultTypes(prog: Program; hirs: seq[HirProc]): seq[Type] =
  for hp in hirs:
    for t in hp.slotTypes:
      if needsResultTypedef(t):
        let nm = resultName(t)
        var seen = false
        for x in result:
          if resultName(x) == nm:
            seen = true
        if not seen:
          result.add t
  # Прототипы процедур тоже используют result-типы, даже если в теле
  # такой слот не создавался (например, proc newChannel(): !Channel).
  for hp in hirs:
    let rt = prog.syms[hp.symId].typ.ret
    if rt.kind == tyResult and rt.elem != nil and rt.elem.kind == tyObject and
       not rt.elem.opaque:
      let nm = resultName(rt)
      var seen = false
      for x in result:
        if resultName(x) == nm:
          seen = true
      if not seen:
        result.add rt
  # {.dynlib.}-процедуры не имеют HIR: их result-типы всё равно нужны
  # прототипам и телам сгенерированных обёрток.
  for sym in dynamicProcs(prog):
    let rt = sym.typ.ret
    if needsResultTypedef(rt):
      let nm = resultName(rt)
      var seen = false
      for x in result:
        if resultName(x) == nm:
          seen = true
      if not seen:
        result.add rt

proc destroyTypesOf(prog: Program): seq[Type] =
  for t in prog.objectTypes:
    if not t.opaque and t.destructorCName.len == 0:
      result.add t

proc moduleFileBase(path: string): string =
  let p = if path.len > 0: path else: "entry"
  let h = $secureHash(p)
  "cvn_mod_" & cSanitize(p) & "_" & h[0 ..< 8]

proc emitTypesHeader(prog: Program; hirs: seq[HirProc]): string =
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#ifndef CVN_TYPES_H\n#define CVN_TYPES_H\n\n"
  for inc in collectIncludes(prog):
    acc.add "#include " & inc & "\n"
  acc.add "\n"

  # Соглашение вызова {.stdcall.}: на 32-битном Windows stdcall отличается
  # от cdecl (аргументы со стека снимает вызываемый), на x64 и POSIX
  # соглашение одно. Макрос пуст вне Win32 — иначе GCC выдаёт предупреждение
  # об игнорируемом атрибуте, а сборка идёт с -Werror.
  acc.add "#ifndef CVN_STDCALL\n"
  acc.add "#  if defined(_WIN32) && !defined(_WIN64)\n"
  acc.add "#    define CVN_STDCALL __stdcall\n"
  acc.add "#  else\n"
  acc.add "#    define CVN_STDCALL\n"
  acc.add "#  endif\n"
  acc.add "#endif\n\n"

  # Enum-типы: целочисленные typedef, нужны до структур и result-типов.
  for t in prog.enumTypes:
    acc.add "typedef int64_t " & t.cname & ";\n"
  if prog.enumTypes.len > 0:
    acc.add "\n"

  # Объекты: forward-декларации (нужны полям-указателям) + typedef struct.
  for t in prog.objectTypes:
    acc.add "struct " & t.cname & ";\n"
    acc.add "typedef struct " & t.cname & " " & t.cname & ";\n"
  if prog.objectTypes.len > 0:
    acc.add "\n"

  # Определения в порядке зависимостей по значению: поле-объект или
  # поле-массив требует полного типа, поэтому typedef'ы массивов и структур
  # эмитятся лениво, а не в порядке объявления.
  var emitted = initHashSet[string]()
  var visiting = initHashSet[string]()
  proc emitDef(t: Type) =
    if t.isNil:
      return
    case t.kind
    of tyObject:
      if t.opaque or t.isGeneric or t.cname.len == 0:
        return
      if t.cname in emitted or t.cname in visiting:
        return
      visiting.incl t.cname
      for f in t.fields:
        emitDef(f.typ)
      visiting.excl t.cname
      emitted.incl t.cname
      acc.add "struct " & t.cname & " {\n"
      for f in t.fields:
        acc.add "  " & cType(f.typ) & " " & fieldC(f.name) & ";\n"
      acc.add "};\n"
    of tyArray:
      if t.cname.len == 0 or t.cname in emitted or t.cname in visiting:
        return
      visiting.incl t.cname
      emitDef(t.elem)
      visiting.excl t.cname
      emitted.incl t.cname
      acc.add "typedef struct { " & cType(t.elem) & " data[" &
              $t.arrayLen & "]; } " & t.cname & ";\n"
    of tyProc:
      if t.cname.len == 0 or t.cname in emitted or t.cname in visiting:
        return
      visiting.incl t.cname
      for p in t.params:
        emitDef(p)
      if t.ret != nil:
        emitDef(t.ret)
      visiting.excl t.cname
      emitted.incl t.cname
      var parts: seq[string]
      for i, p in t.params:
        var ps = cType(p)
        if i < t.paramVars.len and t.paramVars[i]:
          ps = ps & " *"
        parts.add ps
      if parts.len == 0:
        parts.add "void"
      let retC = if t.ret != nil: cType(t.ret) else: "void"
      acc.add "typedef " & retC & " (*" & t.cname & ")(" &
              parts.join(", ") & ");\n"
    of tyResult:
      emitDef(t.elem)
      if needsResultTypedef(t) and resultName(t) notin emitted:
        emitted.incl resultName(t)
        acc.add resultTypedefText(t)
    of tyPtr:
      # Указатель на массив/функцию требует уже объявленного typedef
      # (вперёд такие имена в C не объявляются); на объект — хватает
      # forward-декларации.
      if t.elem != nil and t.elem.kind in {tyArray, tyProc}:
        emitDef(t.elem)
    else:
      discard

  for t in prog.objectTypes:
    emitDef(t)
  for t in prog.arrayTypes:
    emitDef(t)
  for t in prog.procTypes:
    emitDef(t)
  if prog.objectTypes.len > 0 or prog.arrayTypes.len > 0 or
     prog.procTypes.len > 0:
    acc.add "\n"

  for t in prog.jsonTypes:
    acc.add "extern const cvn_json_type " & jsonDescName(t) & ";\n"
  if prog.jsonTypes.len > 0:
    acc.add "\n"

  for t in prog.objectTypes:
    acc.add cType(t) & " cvn_new_" & t.cname & "(void);\n"
  if prog.objectTypes.len > 0:
    acc.add "\n"
  for t in destroyTypesOf(prog):
    acc.add "void cvn_destroy_" & cSanitize(t.cname) & "(" &
            cType(t) & " *p);\n"
  if destroyTypesOf(prog).len > 0:
    acc.add "\n"

  let results = collectResultTypes(prog, hirs)
  for t in results:
    let nm = resultName(t)
    if nm in emitted:
      continue
    emitted.incl nm
    acc.add resultTypedefText(t)
  if results.len > 0:
    acc.add "\n"

  # Кастомные деструкторы вызываются по cname из types.c/модульных C,
  # но не через hiCall — объявляем их в общем заголовке.
  for hp in hirs:
    let sym = prog.syms[hp.symId]
    if sym.destructor:
      acc.add cType(sym.typ.ret) & " " & callConv(sym) & sym.cname & "(" &
              paramList(prog, hp) & ");\n"
  var hasDestructors = false
  for hp in hirs:
    if prog.syms[hp.symId].destructor:
      hasDestructors = true
  if hasDestructors:
    acc.add "\n"

  # {.dynlib.}: обёртки не имеют HIR, поэтому прототипы объявляются здесь —
  # вызывающие модули видят их через cvn_types.h.
  let dynsyms = dynamicProcs(prog)
  for sym in dynsyms:
    acc.add cType(sym.typ.ret) & " " & callConv(sym) & sym.cname & "(" &
            externParamDecls(sym.typ) & ");\n"
  if dynsyms.len > 0:
    acc.add "\n"

  for i, s in prog.strings:
    discard s
    acc.add "extern cvn_string cvn_slit_" & $i & ";\n"
  for i, s in prog.wstrings:
    discard s
    acc.add "extern cvn_wstring cvn_slit_w" & $i & ";\n"
  if prog.strings.len > 0 or prog.wstrings.len > 0:
    acc.add "\n"

  acc.add "#endif\n"
  result = acc

proc emitModuleHeader(prog: Program; modulePath: string;
                      hirs: seq[HirProc]): string =
  let base = moduleFileBase(modulePath)
  let guard = "CVN_HDR_" & base.toUpperAscii() & "_H"
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#ifndef " & guard & "\n#define " & guard & "\n\n"
  acc.add "#include \"cvn_types.h\"\n\n"
  for hp in hirs:
    let sym = prog.syms[hp.symId]
    acc.add cType(sym.typ.ret) & " " & callConv(sym) & sym.cname & "(" &
            paramList(prog, hp) & ");\n"
  acc.add "\n#endif\n"
  result = acc

proc emitLiterals(prog: Program): string =
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n\n"
  for i, s in prog.strings:
    acc.add "cvn_string cvn_slit_" & $i & " = {" & cStringLit(s) &
            ", " & $s.len & ", " & $(s.len + 1) & ", {NULL, NULL}};\n"
  for i, units in prog.wstrings:
    acc.add "static uint16_t cvn_slit_w" & $i & "_data[] = {"
    for k, u in units:
      if k > 0:
        acc.add ", "
      acc.add "0x" & toHex(int(u), 4) & "u"
    if units.len > 0:
      acc.add ", "
    acc.add "0u};\n"
    acc.add "cvn_wstring cvn_slit_w" & $i & " = {cvn_slit_w" & $i &
            "_data, " & $units.len & ", " & $((units.len + 1) * 2) &
            ", {NULL, NULL}};\n"
  # Таблица происхождения ошибок (этап 3): индекс 0 — «нет происхождения».
  acc.add "\nconst cvn_errdiag cvn_diag_table[] = {\n"
  for d in prog.errDiags:
    let origin = if d.origin.len > 0: cStringLit(d.origin) else: "NULL"
    let message = if d.message.len > 0: cStringLit(d.message) else: "NULL"
    acc.add "  {" & origin & ", " & message & "},\n"
  acc.add "};\n"
  acc.add "const int cvn_diag_count = " & $prog.errDiags.len & ";\n"
  if prog.opts.lib:
    # Явная инициализация библиотеки: C-хост обязан вызвать её до первого
    # обращения к экспортам (атрибуты-конструкторы намеренно не используются).
    # Встроенная карта процедур есть в образе всегда (в том числе в release),
    # чтобы backtrace и семплирующий профайлер расшифровывали кадры .conv.
    acc.add "\nextern const cvn_map_proc cvn_map_procs[];\n"
    acc.add "extern const int cvn_map_proc_count;\n"
    acc.add "\nvoid cvn_lib_init(void) {\n"
    acc.add "  cvn_rt_init();\n"
    acc.add "  cvn_rt_set_diag_table(cvn_diag_table, cvn_diag_count);\n"
    acc.add "  cvn_rt_set_map_table(cvn_map_procs, cvn_map_proc_count);\n"
    acc.add "}\n"
  result = acc

proc emitTypes(prog: Program): string =
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n\n"
  for t in prog.objectTypes:
    acc.add "static void cvn_zero_" & t.cname & "(" & t.cname & " *p)\n"
    acc.add "#if defined(__GNUC__)\n"
    acc.add "  __attribute__((unused))\n"
    acc.add "#endif\n"
    acc.add ";\n"
  acc.add "\n"
  proc needsZero(t: Type; depth = 0): bool =
    ## Есть ли внутри значения строка/объект, которым нужна инициализация
    ## кроме memset (cvn_str_empty / cvn_zero_).
    if t == nil or depth > 16:
      return false
    case t.kind
    of tyString, tyWString:
      true
    of tyObject:
      not t.opaque and not t.isGeneric
    of tyArray:
      needsZero(t.elem, depth + 1)
    else:
      false

  proc zeroField(access: string; t: Type; depth: int) =
    ## Рекурсивная инициализация значения: строка — cvn_str_empty, объект —
    ## его cvn_zero_, массив — поэлементно (поля-массивы в cvn_zero_).
    if t == nil or depth > 16:
      return
    if t.kind == tyString:
      acc.add "  " & access & " = cvn_str_empty;\n"
    elif t.kind == tyWString:
      acc.add "  " & access & " = cvn_wstr_empty;\n"
    elif t.kind == tyObject and not t.opaque and not t.isGeneric:
      acc.add "  cvn_zero_" & t.cname & "(&" & access & ");\n"
    elif t.kind == tyArray and needsZero(t.elem, depth + 1):
      let iv = "__i" & $depth
      acc.add "  for (int64_t " & iv & " = 0; " & iv & " < " &
              $t.arrayLen & "; " & iv & "++) {\n"
      zeroField(access & ".data[" & iv & "]", t.elem, depth + 1)
      acc.add "  }\n"
  for t in prog.objectTypes:
    acc.add "static void cvn_zero_" & t.cname & "(" & t.cname & " *p) {\n"
    acc.add "  memset(p, 0, sizeof *p);\n"
    for f in t.fields:
      zeroField("p->" & fieldC(f.name), f.typ, 0)
    acc.add "}\n"
    acc.add cType(t) & " cvn_new_" & t.cname & "(void) {\n"
    acc.add "  " & t.cname & " t;\n"
    acc.add "  cvn_zero_" & t.cname & "(&t);\n"
    acc.add "  return t;\n"
    acc.add "}\n\n"

  proc needsDestroy(t: Type; depth = 0): bool =
    ## Есть ли внутри значения владеющий тип (строка/объект/массив из них).
    if t == nil or depth > 16:
      return false
    if destroyTarget(t).len > 0:
      return true
    if t.kind == tyArray:
      return needsDestroy(t.elem, depth + 1)
    false

  proc destroyField(access: string; t: Type; depth: int) =
    ## Рекурсивное уничтожение поля: владеющий тип — своим деструктором,
    ## массив — поэлементно.
    if t == nil or depth > 16:
      return
    let tgt = destroyTarget(t)
    if tgt.len > 0:
      if t.destructorCName.len > 0:
        # Пользовательский деструктор не проходит через cvn_destroy_<T>,
        # поэтому проверку и отравление ставим на месте вызова.
        let gsz = "(int64_t)sizeof(" & cType(t) & ")"
        let gtn = cStringLit(t.name)
        acc.add "#ifdef CVN_DEBUG_ALLOC\n"
        acc.add "  cvn_dbg_destroy_begin((void *)&" & access & ", " & gsz &
                ", " & gtn & ");\n"
        acc.add "#endif\n"
        acc.add "  " & tgt & "(&" & access & ");\n"
        acc.add "#ifdef CVN_DEBUG_ALLOC\n"
        acc.add "  cvn_dbg_destroy_end((void *)&" & access & ", " & gsz &
                ", " & gtn & ");\n"
        acc.add "#endif\n"
      else:
        acc.add "  " & tgt & "(&" & access & ");\n"
    elif t.kind == tyArray and needsDestroy(t.elem, depth + 1):
      let iv = "__d" & $depth
      acc.add "  for (int64_t " & iv & " = 0; " & iv & " < " &
              $t.arrayLen & "; " & iv & "++) {\n"
      destroyField(access & ".data[" & iv & "]", t.elem, depth + 1)
      acc.add "  }\n"

  for t in destroyTypesOf(prog):
    let dn = "cvn_destroy_" & cSanitize(t.cname)
    acc.add "void " & dn & "(" & cType(t) & " *p) {\n"
    acc.add "  (void)p;\n"
    acc.add "#ifdef CVN_DEBUG_ALLOC\n"
    acc.add "  cvn_dbg_destroy_begin((void *)p, (int64_t)sizeof *p, " &
            cStringLit(t.name) & ");\n"
    acc.add "#endif\n"
    if isSeqType(t):
      let et = t.typeArgs[0]
      if et.kind == tyPtr and et.elem.kind == tyObject and not et.elem.opaque:
        let inner = et.elem
        let innerTarget = destroyTarget(inner)
        acc.add "  for (int64_t i = p->len - 1; i >= 0; i--) {\n"
        acc.add "    " & cType(inner) & " *e = ((" & cType(inner) &
                " **)p->data)[i];\n"
        acc.add "    if (e != NULL) {\n"
        if innerTarget.len > 0:
          acc.add "      " & innerTarget & "(e);\n"
        acc.add "      cvn_free_bytes(p->alloc, e, (int64_t)sizeof(" &
                cType(inner) & "));\n"
        acc.add "    }\n"
        acc.add "  }\n"
      else:
        let etgt = destroyTarget(et)
        if etgt.len > 0:
          acc.add "  for (int64_t i = 0; i < p->len; i++) " & etgt &
                  "(&((" & cType(et) & " *)p->data)[i]);\n"
      acc.add "  cvn_seq_free(p->alloc, p->data, " &
              "p->cap * (int64_t)sizeof(" & cType(et) & "));\n"
    elif isOptionType(t):
      let et = t.typeArgs[0]
      let etgt = destroyTarget(et)
      if etgt.len > 0:
        acc.add "  if (p->has) " & etgt & "(&p->value);\n"
    else:
      for f in t.fields:
        destroyField("p->" & fieldC(f.name), f.typ, 0)
    acc.add "#ifdef CVN_DEBUG_ALLOC\n"
    acc.add "  cvn_dbg_destroy_end((void *)p, (int64_t)sizeof *p, " &
            cStringLit(t.name) & ");\n"
    acc.add "#endif\n"
    acc.add "}\n\n"
  result = acc

proc emitJson(prog: Program): string =
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n\n"
  for t in prog.jsonTypes:
    if t.kind != tyObject:
      continue
    if t.name.startsWith("Option[") and
       t.ownerModule.endsWith("core/option"):
      acc.add "const cvn_json_type " & jsonDescName(t) &
              " = {CVN_JSON_OPTION, &" &
              jsonDescName(t.typeArgs[0]) & ", NULL, 0, sizeof(" &
              t.cname & "), _Alignof(" & t.cname & "), offsetof(" &
              t.cname & ", " & fieldC("value") & ")};\n"
    elif t.name.startsWith("Seq[") and
         t.ownerModule.endsWith("core/seq"):
      acc.add "const cvn_json_type " & jsonDescName(t) &
              " = {CVN_JSON_SEQ, &" &
              jsonDescName(t.typeArgs[0]) & ", NULL, 0, sizeof(" &
              t.cname & "), _Alignof(" & t.cname & "), 0};\n"
    else:
      acc.add "static const cvn_json_field " & cSanitize(t.cname) &
              "_fields[] = {\n"
      for f in t.fields:
        acc.add "  {" & cStringLit(f.name) & ", offsetof(" & t.cname &
                ", " & fieldC(f.name) & "), &" &
                jsonDescName(f.typ) & "},\n"
      acc.add "};\n"
      acc.add "const cvn_json_type " & jsonDescName(t) &
              " = {CVN_JSON_OBJECT, NULL, " &
              cSanitize(t.cname) & "_fields, " & $t.fields.len &
              ", sizeof(" & t.cname & "), _Alignof(" & t.cname &
              "), 0};\n"
  result = acc

proc emitMain(prog: Program; hirs: seq[HirProc];
              entryHeader: string): string =
  var usesFiber = false
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op in {hiSpawn, hiAwait}:
        usesFiber = true
      elif ins.op in {hiCall, hiSpawn, hiFuncRef} and ins.symId >= 0:
        # Асинхронный файл паркует фиберу: нужен executor и event loop.
        if prog.syms[ins.symId].cname == "cvn_file_open_async":
          usesFiber = true
  var usesArgs = false
  for m in prog.modules:
    if m.path == "core/fiber/net":
      usesFiber = true
    # awaitShutdown паркует фиберу — без executor'а она была бы no-op.
    if m.path == "core/fiber/signals":
      usesFiber = true
    # Аргументы передаются из main: без них argv недоступен рантайму.
    if m.path == "core/args":
      usesArgs = true

  if prog.opts.threads == tmThreads:
    # Защита: драйвер уже отклонил fiber-модули и асинхронный файл; режим threads
    # не запускает исполнитель даже если эвристика выше что-то нашла.
    usesFiber = false

  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n"
  acc.add "#include \"" & entryHeader & "\"\n\n"
  acc.add "/* Таблица происхождения ошибок (генерируется компилятором). */\n"
  acc.add "extern const cvn_errdiag cvn_diag_table[];\n"
  acc.add "extern const int cvn_diag_count;\n\n"
  acc.add "/* Встроенная карта процедур (cvn-map-1): адрес → .conv:строка. */\n"
  acc.add "extern const cvn_map_proc cvn_map_procs[];\n"
  acc.add "extern const int cvn_map_proc_count;\n\n"
  # Домены-пулы (этап 7): таблица объявленных пулов. При одном пуле main.c
  # остаётся ровно таким, как до этапа 7 (main — неявный пул 0).
  let multiPool = prog.poolNames.len > 1 and usesFiber
  if multiPool:
    acc.add "static const cvn_pool_spec cvn_pool_specs[] = {\n"
    for i, name in prog.poolNames:
      let size = if i < prog.poolSizes.len: prog.poolSizes[i] else: 1
      # Имя пула уже проверено (латиница, цифры, '_'), поэтому экранировать
      # нечего — таблица в main.c остаётся читаемой.
      acc.add "  {\"" & name & "\", " & $size & "},\n"
    acc.add "};\n\n"
  if usesArgs:
    acc.add "int main(int argc, char **argv) {\n"
    acc.add "  cvn_rt_init_args(argc, argv);\n"
  else:
    acc.add "int main(void) {\n"
    acc.add "  cvn_rt_init();\n"
  acc.add "  cvn_rt_set_diag_table(cvn_diag_table, cvn_diag_count);\n"
  acc.add "  cvn_rt_set_map_table(cvn_map_procs, cvn_map_proc_count);\n"
  if usesFiber:
    let workers =
      if prog.opts.fiberWorkers > 0: $prog.opts.fiberWorkers else: "0"
    let stack = if prog.opts.stackKb > 0: $prog.opts.stackKb else: "256"
    acc.add "  /* threads: " & threadsModeName(prog.opts.threads) &
            ", fiber workers: " & workers & ", pools: " &
            $prog.poolNames.len & " */\n"
    if prog.opts.fiberContext == "asm":
      acc.add "  cvn_exec_set_context_mode(1);\n"
    if prog.opts.fiberStealingLanes:
      acc.add "  cvn_exec_set_stealing_lanes(1);\n"
    if prog.opts.fiberLoopWorkers > 0:
      acc.add "  cvn_exec_set_loop_workers(" &
              $prog.opts.fiberLoopWorkers & ");\n"
    if multiPool:
      acc.add "  cvn_error e = cvn_exec_run_pools(" &
              threadsModeCName(prog.opts.threads) & ", " &
              prog.entryMain.cname & ", " & workers & ", " & stack &
              ", cvn_pool_specs, " & $prog.poolNames.len & ");\n"
    else:
      acc.add "  cvn_error e = cvn_exec_run_mode(" &
              threadsModeCName(prog.opts.threads) & ", " &
              prog.entryMain.cname & ", " & workers & ", " & stack & ");\n"
  else:
    acc.add "  cvn_error e = " & prog.entryMain.cname & "();\n"
  acc.add "  if (e.code != 0) { cvn_rt_report_error(e); return 1; }\n"
  acc.add "  return 0;\n"
  acc.add "}\n"
  result = acc

proc emitDynlibWrappers(prog: Program): string =
  ## Одна C-обёртка на {.dynlib.}-процедуру: ленивый резолв символа через
  ## cvn_dynlib_proc и косвенный вызов. Слот символа — статический atomic.
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n"
  acc.add "#include <cvnrt_dynlib.h>\n"
  acc.add "#include <string.h>\n\n"
  for sym in dynamicProcs(prog):
    let t = sym.typ
    let id = $sym.id
    acc.add "static _Atomic(void *) cvn_dlb_p_" & id & ";\n\n"
    acc.add cType(t.ret) & " " & callConv(sym) & sym.cname & "(" &
            externParamDecls(t) & ") {\n"
    acc.add "  typedef " & cType(t.ret) & " (" & callConv(sym) &
            "*cvn_dlb_fn_" & id & ")(" & externParamTypes(t) & ");\n"
    acc.add "  _Static_assert(sizeof(cvn_dlb_fn_" & id &
            ") == sizeof(void *), \"dynlib function pointer size\");\n"
    acc.add "  void *p = cvn_dynlib_proc(&cvn_dlb_p_" & id & ", " &
            cStringLit(sym.dynlibName) & ", " &
            cStringLit(sym.dynlibSymbol) & ");\n"
    acc.add "  if (p == NULL) cvn_dynlib_fail(" &
            cStringLit(sym.dynlibName) & ", " &
            cStringLit(sym.dynlibSymbol) & ");\n"
    acc.add "  cvn_dlb_fn_" & id & " f;\n"
    acc.add "  memcpy(&f, &p, sizeof f);\n"
    var call = "f("
    for i in 0 ..< t.params.len:
      if i > 0:
        call.add ", "
      call.add "v" & $i
    call.add ")"
    if t.ret.kind == tyVoid:
      acc.add "  " & call & ";\n"
      acc.add "  return;\n"
    else:
      acc.add "  " & cType(t.ret) & " r = " & call & ";\n"
      acc.add "  return r;\n"
    acc.add "}\n\n"
  result = acc

proc moduleDeps(prog: Program; hirs: seq[HirProc]; selfPath: string;
                known: HashSet[string]): seq[string] =
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op in {hiCall, hiSpawn, hiFuncRef} and ins.symId >= 0:
        let mp = prog.syms[ins.symId].modulePath
        if mp.len > 0 and mp != selfPath and mp in known and
           mp notin result:
          result.add mp
  result.sort()

type
  MapProc* = object
    cname*, name*, file*: string
    line*, endLine*, cLine*, cEndLine*: int

  MapModule* = object
    path*, cfile*, header*: string
    procs*: seq[MapProc]

proc renderMapJson*(modules: seq[MapModule]): string =
  ## Схема cvn-map-1: модуль → C-файл/заголовок → процедуры с C-именами и
  ## диапазонами строк в .conv и в сгенерированном C.
  var marr = newJArray()
  for m in modules:
    var parr = newJArray()
    for p in m.procs:
      parr.add(%*{"cname": p.cname, "name": p.name, "file": p.file,
                  "line": p.line, "endLine": p.endLine,
                  "cLine": p.cLine, "cEndLine": p.cEndLine})
    marr.add(%*{"path": m.path, "cfile": m.cfile, "header": m.header,
                "procs": parr})
  result = pretty(%*{"schema": "cvn-map-1", "modules": marr}) & "\n"

proc emitMapTable(modules: seq[MapModule]): string =
  ## Встроенная в образ карта процедур (cvn-map-1): адрес, C-имя, файл .conv
  ## и строка объявления. После процедур модуля — маркер конца модуля
  ## (cname == NULL), чтобы отличить кадры модуля от external. Таблица
  ## регистрируется из main/cvn_lib_init (cvn_rt_set_map_table).
  var acc = "/* generated by cvn 0.31 (system profile) */\n"
  acc.add "#include \"cvn_types.h\"\n"
  acc.add "#include \"cvn_program.h\"\n\n"
  for m in modules:
    let base = if m.cfile.endsWith(".c"): m.cfile[0 ..< m.cfile.len - 2]
               else: m.cfile
    acc.add "extern void cvn_map_end_" & base & "(void);\n"
  acc.add "\nconst cvn_map_proc cvn_map_procs[] = {\n"
  var total = 0
  for m in modules:
    let base = if m.cfile.endsWith(".c"): m.cfile[0 ..< m.cfile.len - 2]
               else: m.cfile
    for p in m.procs:
      acc.add "  { (const void *)&" & p.cname & ", " & cStringLit(p.cname) &
              ", " & cStringLit(p.file) & ", " & $p.line & " },\n"
      inc total
    acc.add "  { (const void *)&cvn_map_end_" & base &
            ", NULL, NULL, 0 },\n"
    inc total
  acc.add "};\n"
  acc.add "const int cvn_map_proc_count = " & $total & ";\n"
  result = acc

proc emitProgramImpl(prog: Program; hirs: seq[HirProc];
                     mapOut: var seq[MapModule]): seq[GeneratedFile] =
  var byModule = initTable[string, seq[HirProc]]()
  var sitesByModule = initTable[string, seq[SpawnSite]]()
  for hp in hirs:
    let mp = prog.syms[hp.symId].modulePath
    let key = if mp.len > 0: mp else: "entry"
    byModule.mgetOrPut(key, @[]).add hp
    for ins in hp.instrs:
      if ins.op == hiSpawn:
        var site = SpawnSite(id: ins.siteId, symId: ins.symId,
                             retType: ins.typeRef, where: ins.where)
        for a in ins.args:
          site.argTypes.add hp.slotTypes[a]
        sitesByModule.mgetOrPut(key, @[]).add site

  var modules = toSeq(byModule.keys)
  modules.sort()
  let known = modules.toHashSet()

  # Процедурные таймеры (CVN_PROF=1): id процедуры — её номер во встроенной
  # карте cvn_map_procs (порядок тот же: модули по имени, процедуры модуля),
  # поэтому разбор cvn-prof.json идёт через cvn_rt_map_proc без своей таблицы.
  let profOn = profEnabled(prog)
  var profIds = initTable[int, int]()
  if profOn:
    var pid = 0
    for mp in modules:
      for hp in byModule[mp]:
        profIds[hp.symId] = pid
        inc pid

  var moduleHeaders = initTable[string, string]()
  for mp in modules:
    moduleHeaders[mp] = emitModuleHeader(prog, mp, byModule[mp])

  result.add GeneratedFile(name: "cvn_types.h",
                           content: emitTypesHeader(prog, hirs))

  var agg = "/* generated by cvn 0.31 (system profile) */\n"
  agg.add "#ifndef CVN_PROGRAM_H\n#define CVN_PROGRAM_H\n\n"
  agg.add "#include \"cvn_types.h\"\n"
  for mp in modules:
    agg.add "#include \"" & moduleFileBase(mp) & ".h\"\n"
  agg.add "\n/* Таблица происхождения ошибок: генерируется компилятором. */\n"
  agg.add "extern const cvn_errdiag cvn_diag_table[];\n"
  agg.add "extern const int cvn_diag_count;\n"
  if prog.opts.lib:
    agg.add "/* Вызывается C-хостом до первого экспорта (--lib). */\n"
    agg.add "void cvn_lib_init(void);\n"
  agg.add "\n#endif\n"
  result.add GeneratedFile(name: "cvn_program.h", content: agg)

  for mp in modules:
    result.add GeneratedFile(name: moduleFileBase(mp) & ".h",
                             content: moduleHeaders[mp])

  if prog.strings.len > 0 or prog.wstrings.len > 0 or
     prog.errDiags.len > 0 or prog.opts.lib:
    result.add GeneratedFile(name: "cvn_program.c",
                             content: emitLiterals(prog))
  if prog.objectTypes.len > 0:
    result.add GeneratedFile(name: "cvn_types.c",
                             content: emitTypes(prog))
  if prog.jsonTypes.len > 0:
    result.add GeneratedFile(name: "cvn_json.c",
                             content: emitJson(prog))
  if dynamicProcs(prog).len > 0:
    result.add GeneratedFile(name: "cvn_dynlib.c",
                             content: emitDynlibWrappers(prog))

  for mp in modules:
    let cfileName = moduleFileBase(mp) & ".c"
    var mprocs: seq[MapProc]
    var acc = "/* generated by cvn 0.31 (system profile) */\n"
    acc.add "#include \"cvn_types.h\"\n"
    acc.add "#include \"" & moduleFileBase(mp) & ".h\"\n"
    for dep in moduleDeps(prog, byModule[mp], mp, known):
      acc.add "#include \"" & moduleFileBase(dep) & ".h\"\n"
    acc.add "\n"
    if sitesByModule.hasKey(mp):
      for site in sitesByModule[mp]:
        let envName = "cvn_spawn_env_" & $site.id
        let callee = prog.syms[site.symId]
        acc.add "typedef struct " & envName & " {\n"
        if site.argTypes.len == 0:
          acc.add "  char _unused;\n"
        else:
          for i, at in site.argTypes:
            acc.add "  " & cType(at) & " a" & $i & ";\n"
        acc.add "} " & envName & ";\n"
        acc.add "static void cvn_spawn_entry_" & $site.id & "(void *p) {\n"
        if not prog.opts.release and prog.opts.threads != tmThreads:
          # Сайт spawn — стартовая «точка в коде» задачи для watchdog: если
          # фибра застряла, видно, откуда она запущена.
          acc.add "  cvn_task_mark(" &
                  cStringLit(site.where & " spawn " & callee.name) & ");\n"
        if site.argTypes.len == 0:
          acc.add "  (void)p;\n"
        else:
          acc.add "  " & envName & " *e = (" & envName & " *)p;\n"
        acc.add "  " & cType(site.retType) & " r = " & callee.cname & "("
        for i in 0 ..< site.argTypes.len:
          if i > 0:
            acc.add ", "
          acc.add "e->a" & $i
        acc.add ");\n"
        acc.add "  cvn_task_finish_current(&r, (int64_t)sizeof r);\n"
        acc.add "}\n\n"
    for hp in byModule[mp]:
      let cLine = acc.count('\n') + 1
      let profId =
        if profOn: profIds.getOrDefault(hp.symId, -1) else: -1
      emitProc(acc, prog, hp, cfileName, profId)
      let cEndLine = acc.count('\n')
      let sym = prog.syms[hp.symId]
      var file = ""
      var minLine = 0
      var maxLine = 0
      for ins in hp.instrs:
        if ins.where.len > 0:
          let (wf, wl) = splitWhere(ins.where)
          if wl > 0:
            if file.len == 0:
              file = wf
            if wf == file:
              if minLine == 0 or wl < minLine:
                minLine = wl
              if wl > maxLine:
                maxLine = wl
      if file.len == 0:
        file = sym.modulePath
      let declLine = if sym.node != nil: sym.node.line else: 0
      var startLine = minLine
      if declLine > 0 and (startLine == 0 or declLine < startLine):
        startLine = declLine
      if maxLine < startLine:
        maxLine = startLine
      mprocs.add MapProc(cname: sym.cname, name: sym.name, file: file,
                         line: startLine, endLine: maxLine,
                         cLine: cLine, cEndLine: cEndLine)
    # Маркер конца модуля для встроенной карты (cvn_map.c): адрес сразу за
    # процедурами модуля позволяет отличить его кадры от external. Встроенная
    # карта эмитится всегда (и в release): по ней расшифровывают кадры
    # backtrace отчёта и семплирующий профайлер.
    acc.add "\nvoid cvn_map_end_" & moduleFileBase(mp) & "(void) {}\n"
    mapOut.add MapModule(path: mp, cfile: cfileName,
                         header: moduleFileBase(mp) & ".h", procs: mprocs)
    result.add GeneratedFile(name: cfileName, content: acc)

  result.add GeneratedFile(name: "cvn_map.c",
                           content: emitMapTable(mapOut))

  # Библиотека (--lib): точки входа — экспортируемые процедуры входного
  # модуля, а `main` и main.c не нужны: линковку делает вызывающая сторона
  # (C-хост, другой язык).
  if prog.opts.lib or prog.entryMain.isNil:
    return

  let entryKey =
    if prog.entryMain.modulePath.len > 0: prog.entryMain.modulePath
    else: "entry"
  var entryHeader = ""
  if moduleHeaders.hasKey(entryKey):
    entryHeader = moduleFileBase(entryKey) & ".h"
  else:
    # fallback: первый модуль с определением entryMain
    for mp in modules:
      for hp in byModule[mp]:
        if hp.symId == prog.entryMain.id:
          entryHeader = moduleFileBase(mp) & ".h"
  if entryHeader.len == 0:
    entryHeader = "cvn_program.h"
  result.add GeneratedFile(name: "main.c",
                           content: emitMain(prog, hirs, entryHeader))

proc emitProgram*(prog: Program; hirs: seq[HirProc]): seq[GeneratedFile] =
  var m: seq[MapModule]
  result = emitProgramImpl(prog, hirs, m)

proc emitProgramWithMap*(prog: Program; hirs: seq[HirProc];
                         mapJson: var string): seq[GeneratedFile] =
  ## Как emitProgram, но дополнительно возвращает cvn.map.json (cvn-map-1).
  var m: seq[MapModule]
  result = emitProgramImpl(prog, hirs, m)
  mapJson = renderMapJson(m)

proc emitC*(prog: Program; hirs: seq[HirProc]): string =
  ## Совместимость для unit-тестов: склеивает все сгенерированные единицы.
  for f in emitProgram(prog, hirs):
    result.add f.content
    result.add "\n"

proc emitSingle*(files: seq[GeneratedFile]): string =
  ## Один C-файл: заголовки инлайнятся, generated #include-ы удаляются.
  var headerNames = initHashSet[string]()
  var headerContents = initTable[string, string]()
  for f in files:
    if f.name.endsWith(".h"):
      headerNames.incl f.name
      headerContents[f.name] = f.content

  proc stripIncludes(content: string): string =
    for line in content.splitLines():
      let t = line.strip()
      var skip = false
      if t.startsWith("#include \""):
        let a = t.find('"')
        let b = t.find('"', a + 1)
        if a >= 0 and b > a and t[a + 1 ..< b] in headerNames:
          skip = true
      if not skip:
        result.add line
        result.add "\n"

  result.add "/* amalgamated generated by cvn 0.31 (system profile) */\n"
  for name in ["cvn_types.h"]:
    if headerContents.hasKey(name):
      result.add stripIncludes(headerContents[name])
  for f in files:
    if f.name.startsWith("cvn_mod_") and f.name.endsWith(".h"):
      result.add stripIncludes(f.content)
  for f in files:
    if f.name.endsWith(".c"):
      result.add stripIncludes(f.content)
      result.add "\n"
