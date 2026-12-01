## Кодогенерация HIR -> C11 (одна единица трансляции).

import std/strutils
import types, symbols, sema, hir

proc cType(t: Type): string

proc resultSuffix(t: Type): string =
  case t.kind
  of tyInt: "i64"
  of tyBool: "bool"
  of tyChar: "u8"
  of tyRune: "u32"
  of tyPointer: "ptr"
  of tyString: "string"
  of tyPtr: "ptr"
  of tyObject: "obj_" & cSanitize(t.cname)
  else: "x"

proc resultName(t: Type): string =
  if t.elem.kind == tyVoid:
    "cvn_error"
  elif t.elem.kind == tyString:
    "cvn_result_string"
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

proc paramList(hp: HirProc): string =
  if hp.paramCount == 0:
    return "void"
  for i in 0 ..< hp.paramCount:
    if i > 0:
      result.add ", "
    result.add cType(hp.slotTypes[i]) & " v" & $i

proc binOp(op: string): string =
  case op
  of "and": "&&"
  of "or": "||"
  else: op

proc localName(slot: int): string =
  "v" & $slot

proc emitInstr(acc: var string; prog: Program; hp: HirProc; sym: Symbol;
               ins: HirInstr) =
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
    acc.add "  " & localName(ins.dst) & " = INT64_C(" & $ins.imm & ");\n"
  of hiConstStr:
    acc.add "  " & localName(ins.dst) & " = cvn_slit_" & $ins.strIdx & ";\n"
  of hiCall:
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
    acc.add "  memset(&" & localName(ins.dst) & ", 0, sizeof " &
            localName(ins.dst) & ");\n"
    if ins.typeRef.kind == tyVoid:
      acc.add "  " & localName(ins.dst) & " = cvn_error_make((int32_t)" &
              localName(ins.a) & ");\n"
    else:
      acc.add "  " & localName(ins.dst) & ".tag = 1u;\n"
      acc.add "  " & localName(ins.dst) & ".u.err = cvn_error_make((int32_t)" &
              localName(ins.a) & ");\n"
  of hiDestroy:
    acc.add "  cvn_str_destroy(&" & localName(ins.a) & ");\n"
  of hiCheckResult:
    let st = hp.slotTypes[ins.a]
    if st.elem.kind == tyVoid:
      acc.add "  if (" & localName(ins.a) & ".code != 0) goto L" &
              $ins.label & ";\n"
    else:
      acc.add "  if (" & localName(ins.a) & ".tag != 0) goto L" &
              $ins.label & ";\n"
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
    acc.add "  " & localName(ins.dst) & " = (" & localName(ins.a) & " " &
            binOp(ins.text) & " " & localName(ins.b) & ");\n"
  of hiUnary:
    case ins.imm
    of 1:
      acc.add "  " & localName(ins.dst) & " = !" & localName(ins.a) & ";\n"
    of 2:
      acc.add "  " & localName(ins.dst) & " = -" & localName(ins.a) & ";\n"
    of 3:
      acc.add "  " & localName(ins.dst) & " = " & localName(ins.a) & ";\n"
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
      if ins.path.len == 0 and ins.rootPtr:
        acc.add "  " & target & "(" & localName(ins.a) & ");\n"
      elif ins.path.len == 0:
        acc.add "  " & target & "(&" & localName(ins.a) & ");\n"
      else:
        acc.add "  " & target & "(&" &
                pathText(localName(ins.a), ins.path, ins.rootPtr) & ");\n"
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
    acc.add "  cvn_free_bytes(" & localName(ins.a) & ", " &
            localName(ins.b) & ", (int64_t)sizeof(" &
            cType(ins.typeRef) & "));\n"
  of hiSpawn:
    acc.add "  {\n"
    acc.add "    cvn_spawn_env_" & $ins.siteId & " __env;\n"
    acc.add "    memset(&__env, 0, sizeof __env);\n"
    for i, a in ins.args:
      acc.add "    __env.a" & $i & " = " & localName(a) & ";\n"
    acc.add "    " & localName(ins.dst) & " = cvn_task_spawn(" &
            "cvn_spawn_entry_" & $ins.siteId & ", &__env, " &
            "(int64_t)sizeof __env, (int64_t)sizeof(" &
            cType(ins.typeRef) & "));\n"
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
    if ret.kind == tyVoid:
      acc.add "  return;\n"
    elif ins.a >= 0:
      acc.add "  return " & localName(ins.a) & ";\n"
    else:
      acc.add "  return ret;\n"
  of hiRetVal:
    acc.add "  ret.tag = 0;\n"
    acc.add "  ret.u.ok = " & localName(ins.a) & ";\n"
    acc.add "  return ret;\n"
  of hiRetErrFrom:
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
    acc.add "  return ret;\n"
  of hiNop:
    discard

proc emitProc(acc: var string; prog: Program; hp: HirProc) =
  let sym = prog.syms[hp.symId]
  let ret = sym.typ.ret
  acc.add cType(ret) & " " & sym.cname & "(" & paramList(hp) & ") {\n"
  if ret.kind != tyVoid:
    acc.add "  " & cType(ret) & " ret = {0};\n"
  for i in hp.paramCount ..< hp.slotTypes.len:
    acc.add "  " & cType(hp.slotTypes[i]) & " v" & $i & " = {0};\n"
  for i in 0 ..< hp.slotTypes.len:
    acc.add "  (void)v" & $i & ";\n"
  for ins in hp.instrs:
    emitInstr(acc, prog, hp, sym, ins)
  if ret.kind == tyVoid:
    acc.add "  return;\n"
  else:
    acc.add "  return ret;\n"
  acc.add "}\n\n"

type
  SpawnSite = object
    id: int
    symId: int
    argTypes: seq[Type]
    retType: Type

proc emitC*(prog: Program; hirs: seq[HirProc]): string =
  var acc = "/* generated by cvn 0.27 (kernel MVP) */\n"
  var includes = @["<stdint.h>", "<stddef.h>", "<stdbool.h>", "<string.h>"]
  for m in prog.modules:
    for h in m.headers:
      if h notin includes:
        includes.add h
  if "<cvnrt.h>" notin includes:
    includes.add "<cvnrt.h>"
  if prog.jsonTypes.len > 0 and "<cvnrt_json.h>" notin includes:
    includes.add "<cvnrt_json.h>"
  for inc in includes:
    acc.add "#include " & inc & "\n"
  acc.add "\n"

  # Объекты: forward-декларации, определения, zero/new.
  for t in prog.objectTypes:
    acc.add "struct " & t.cname & ";\n"
    acc.add "typedef struct " & t.cname & " " & t.cname & ";\n"
  if prog.objectTypes.len > 0:
    acc.add "\n"
  for t in prog.procTypes:
    var parts: seq[string]
    for i, p in t.params:
      var ps = cType(p)
      if i < t.paramVars.len and t.paramVars[i]:
        ps = ps & " *"
      parts.add ps
    if parts.len == 0:
      parts.add "void"
    acc.add "typedef cvn_error (*" & t.cname & ")(" &
            parts.join(", ") & ");\n"
  if prog.procTypes.len > 0:
    acc.add "\n"
  for t in prog.objectTypes:
    acc.add "struct " & t.cname & " {\n"
    for f in t.fields:
      acc.add "  " & cType(f.typ) & " " & fieldC(f.name) & ";\n"
    acc.add "};\n"
  if prog.objectTypes.len > 0:
    acc.add "\n"
  for t in prog.jsonTypes:
    acc.add "static const cvn_json_type " & jsonDescName(t) &
            " __attribute__((unused));\n"
  if prog.jsonTypes.len > 0:
    acc.add "\n"
  for t in prog.jsonTypes:
    if t.kind != tyObject:
      continue
    if t.name.startsWith("Option[") and
       t.ownerModule.endsWith("core/option"):
      acc.add "static const cvn_json_type " & jsonDescName(t) &
              " __attribute__((unused)) = {CVN_JSON_OPTION, &" &
              jsonDescName(t.typeArgs[0]) & ", NULL, 0, sizeof(" &
              t.cname & "), _Alignof(" & t.cname & "), offsetof(" &
              t.cname & ", " & fieldC("value") & ")};\n"
    elif t.name.startsWith("Seq[") and
         t.ownerModule.endsWith("core/seq"):
      acc.add "static const cvn_json_type " & jsonDescName(t) &
              " __attribute__((unused)) = {CVN_JSON_SEQ, &" &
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
      acc.add "static const cvn_json_type " & jsonDescName(t) &
              " __attribute__((unused)) = {CVN_JSON_OBJECT, NULL, " &
              cSanitize(t.cname) & "_fields, " & $t.fields.len &
              ", sizeof(" & t.cname & "), _Alignof(" & t.cname &
              "), 0};\n"
  if prog.jsonTypes.len > 0:
    acc.add "\n"
  for t in prog.objectTypes:
    acc.add "static void cvn_zero_" & t.cname & "(" & t.cname &
            " *p) __attribute__((unused));\n"
    acc.add "static " & t.cname & " cvn_new_" & t.cname &
            "(void) __attribute__((unused));\n"
  if prog.objectTypes.len > 0:
    acc.add "\n"
  for t in prog.objectTypes:
    acc.add "static void cvn_zero_" & t.cname & "(" & t.cname & " *p) {\n"
    acc.add "  memset(p, 0, sizeof *p);\n"
    for f in t.fields:
      if f.typ.kind == tyString:
        acc.add "  p->" & fieldC(f.name) & " = cvn_str_empty;\n"
      elif f.typ.kind == tyObject and not f.typ.opaque:
        acc.add "  cvn_zero_" & f.typ.cname & "(&p->" & fieldC(f.name) &
                ");\n"
    acc.add "}\n"
    acc.add "static " & t.cname & " cvn_new_" & t.cname & "(void) {\n"
    acc.add "  " & t.cname & " t;\n"
    acc.add "  cvn_zero_" & t.cname & "(&t);\n"
    acc.add "  return t;\n"
    acc.add "}\n\n"

  var resultNames: seq[string]
  var resultElems: seq[Type]
  for hp in hirs:
    for t in hp.slotTypes:
      if t.kind == tyResult and
         t.elem.kind notin {tyVoid, tyString, tyRune, tyInt, tyPtr,
                            tyPointer} and
         not (t.elem.kind == tyObject and t.elem.opaque):
        let nm = resultName(t)
        if nm notin resultNames:
          resultNames.add nm
          resultElems.add t.elem
  # Прототипы процедур тоже используют result-типы, даже если в теле
  # такой слот не создавался (например, proc newChannel(): !Channel).
  for sym in prog.procs:
    let rt = sym.typ.ret
    if rt.kind == tyResult and rt.elem.kind == tyObject and not rt.elem.opaque:
      let nm = resultName(rt)
      if nm notin resultNames:
        resultNames.add nm
        resultElems.add rt.elem
  for i in 0 ..< resultNames.len:
    acc.add "typedef struct { uint32_t tag; uint32_t _pad; union { " &
            cType(resultElems[i]) & " ok; cvn_error err; } u; } " &
            resultNames[i] & ";\n"
  if resultNames.len > 0:
    acc.add "\n"

  for i, s in prog.strings:
    acc.add "static cvn_string cvn_slit_" & $i & " = {" & cStringLit(s) &
            ", " & $s.len & ", " & $(s.len + 1) & ", {NULL, NULL}};\n"
  if prog.strings.len > 0:
    acc.add "\n"

  for hp in hirs:
    let sym = prog.syms[hp.symId]
    acc.add cType(sym.typ.ret) & " " & sym.cname & "(" & paramList(hp) &
            ");\n"
  acc.add "\n"

  var destroyTypes: seq[Type]
  for t in prog.objectTypes:
    if not t.opaque and t.destructorCName.len == 0:
      destroyTypes.add t
  for t in destroyTypes:
    acc.add "static void cvn_destroy_" & cSanitize(t.cname) & "(" &
            cType(t) & " *p) __attribute__((unused));\n"
  if destroyTypes.len > 0:
    acc.add "\n"
  for t in destroyTypes:
    let dn = "cvn_destroy_" & cSanitize(t.cname)
    acc.add "static void " & dn & "(" & cType(t) & " *p) {\n"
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
        let ft = destroyTarget(f.typ)
        if ft.len > 0:
          acc.add "  " & ft & "(&p->" & fieldC(f.name) & ");\n"
    acc.add "  memset(p, 0, sizeof *p);\n"
    acc.add "}\n\n"

  var spawnSites: seq[SpawnSite]
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op == hiSpawn:
        var site = SpawnSite(id: ins.siteId, symId: ins.symId,
                             retType: ins.typeRef)
        for a in ins.args:
          site.argTypes.add hp.slotTypes[a]
        spawnSites.add site

  for site in spawnSites:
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

  for hp in hirs:
    emitProc(acc, prog, hp)

  var usesFiber = false
  for hp in hirs:
    for ins in hp.instrs:
      if ins.op in {hiSpawn, hiAwait}:
        usesFiber = true
  for m in prog.modules:
    if m.path == "core/net":
      usesFiber = true

  acc.add "int main(void) {\n"
  acc.add "  cvn_rt_init();\n"
  if usesFiber:
    let workers = if prog.opts.workers > 0: $prog.opts.workers else: "0"
    let stack = if prog.opts.stackKb > 0: $prog.opts.stackKb else: "256"
    acc.add "  cvn_error e = cvn_exec_run(" & prog.entryMain.cname &
            ", " & workers & ", " & stack & ");\n"
  else:
    acc.add "  cvn_error e = " & prog.entryMain.cname & "();\n"
  acc.add "  if (e.code != 0) { cvn_rt_report_error(e); return 1; }\n"
  acc.add "  return 0;\n"
  acc.add "}\n"
  result = acc
