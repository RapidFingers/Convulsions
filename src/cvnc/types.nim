## Представление типов Convulsions (MVP).

import std/strutils

type
  TypeKind* = enum
    tyVoid, tyInt, tyBool, tyChar, tyString, tyWString, tyRune, tyPointer,
    tyPtr, tyObject, tyProc, tyResult, tyTask, tyError, tyErrorCode,
    tyConcept, tyIntN, tyFloat, tyDistinct, tyEnum, tyArray, tyUnknown

  Field* = object
    name*: string
    typ*: Type
    exported*: bool

  Type* = ref object
    kind*: TypeKind
    elem*: Type
    params*: seq[Type]
    paramVars*: seq[bool]
    ret*: Type
    name*: string
    cname*: string
    opaque*: bool
    ownerModule*: string
    fields*: seq[Field]
    isGeneric*: bool
    genericParams*: seq[string]
    templateId*: int
    typeArgs*: seq[Type]
    declLine*: int
    declCol*: int
    declFile*: string
    deriveJson*: bool
    destructorCName*: string
    intBits*: int
    intSigned*: bool
    floatBits*: int
    ## `array[N, T]`: число элементов и тип индекса (nil — индекс `int`,
    ## иначе enum; ординалы enum обязаны быть 0..N-1).
    arrayLen*: int
    arrayIndex*: Type
    enumItems*: seq[tuple[name: string, value: int64]]

proc newType*(kind: TypeKind; name = ""): Type =
  Type(kind: kind, name: name)

proc intNType*(bits: int; signed: bool): Type =
  result = newType(tyIntN, (if signed: "int" else: "uint") & $bits)
  result.intBits = bits
  result.intSigned = signed

proc floatType*(bits: int): Type =
  result = newType(tyFloat, "float" & $bits)
  result.floatBits = bits

proc distinctType*(base: Type; name, cname: string): Type =
  result = newType(tyDistinct, name)
  result.elem = base
  result.cname = cname

proc isInteger*(t: Type): bool =
  t != nil and (t.kind in {tyInt, tyChar, tyRune, tyIntN} or
                (t.kind == tyDistinct and isInteger(t.elem)))

proc isFloat*(t: Type): bool =
  t != nil and (t.kind == tyFloat or
                (t.kind == tyDistinct and isFloat(t.elem)))

proc isNumeric*(t: Type): bool =
  isInteger(t) or isFloat(t)

proc isArray*(t: Type): bool =
  t != nil and t.kind == tyArray

proc unwrapDistinct*(t: Type): Type =
  if t != nil and t.kind == tyDistinct:
    return t.elem
  t

proc isEnum*(t: Type): bool =
  t != nil and t.kind == tyEnum

proc isScalarComparable*(t: Type): bool =
  ## Типы, для которых есть `==`/`!=` и пригоден селектор `case`.
  if t == nil:
    return false
  if t.kind == tyDistinct:
    return isScalarComparable(t.elem)
  t.kind in {tyInt, tyIntN, tyChar, tyRune, tyBool, tyString, tyEnum}

proc cSanitize*(s: string): string =
  for c in s:
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
      result.add c
    else:
      result.add '_'

proc ptrTo*(elem: Type): Type =
  result = newType(tyPtr)
  result.elem = elem

proc typeKey*(t: Type): string =
  if t == nil:
    return "nil"
  case t.kind
  of tyVoid: "void"
  of tyInt: "int"
  of tyBool: "bool"
  of tyChar: "u8"
  of tyString: "string"
  of tyWString: "wstring"
  of tyRune: "r32"
  of tyPointer: "pointer"
  of tyPtr: "ptr_" & typeKey(t.elem)
  of tyResult: "res_" & typeKey(t.elem)
  of tyTask: "task_" & typeKey(t.elem)
  of tyObject: t.cname
  of tyIntN: (if t.intSigned: "i" else: "u") & $t.intBits
  of tyFloat: "f" & $t.floatBits
  of tyArray:
    "arr" & (if t.arrayIndex != nil: "e" & cSanitize(typeKey(t.arrayIndex))
             else: "i") & "_" & $t.arrayLen & "_" & typeKey(t.elem)
  of tyDistinct: "d_" & cSanitize(if t.cname.len > 0: t.cname else: t.name)
  of tyEnum:
    "e_" & cSanitize(if t.cname.len > 0: t.cname else: t.name)
  of tyProc:
    var parts: seq[string]
    for i, p in t.params:
      if i < t.paramVars.len and t.paramVars[i]:
        parts.add "var_" & typeKey(p)
      else:
        parts.add typeKey(p)
    parts.add typeKey(t.ret)
    "proc_" & parts.join("_")
  of tyError: "error"
  of tyErrorCode: "errcode"
  of tyConcept: "concept_" & t.name
  of tyUnknown: "unknown"

proc typeArgsKey*(args: seq[Type]): string =
  var parts: seq[string]
  for a in args:
    parts.add typeKey(a)
  parts.join("_")

proc arrayKey*(elem, index: Type; len: int): string =
  ## Ключ раскладки `array[len, elem]` с учётом enum-индекса.
  result = "a"
  if index != nil:
    result.add "x" & cSanitize(typeKey(index))
  else:
    result.add "i"
  result.add "_" & $len & "_" & typeKey(elem)

proc arrayType*(elem: Type; len: int; index: Type = nil): Type =
  ## `array[len, elem]`: значение фиксированной длины; в C — struct-обёртка
  ## с одним полем `data[len]`, поэтому раскладка совпадает с C-массивом.
  result = newType(tyArray)
  result.elem = elem
  result.arrayLen = len
  result.arrayIndex = index
  result.cname = "cvn_arr_" & cSanitize(arrayKey(elem, index, len))

proc isResult*(t: Type): bool =
  t != nil and t.kind == tyResult

proc isVoid*(t: Type): bool =
  t != nil and t.kind == tyVoid

proc sameType*(a, b: Type): bool =
  if a.isNil or b.isNil:
    return false
  if a == b:
    return true
  if a.kind != b.kind:
    return false
  case a.kind
  of tyPtr, tyResult:
    result = sameType(a.elem, b.elem)
  of tyTask:
    result = sameType(a.elem, b.elem)
  of tyIntN:
    result = a.intBits == b.intBits and a.intSigned == b.intSigned
  of tyFloat:
    result = a.floatBits == b.floatBits
  of tyArray:
    result = a.arrayLen == b.arrayLen and sameType(a.elem, b.elem)
    if result:
      if a.arrayIndex.isNil or b.arrayIndex.isNil:
        result = a.arrayIndex.isNil and b.arrayIndex.isNil
      else:
        result = sameType(a.arrayIndex, b.arrayIndex)
  of tyDistinct:
    result = a.cname == b.cname and a.cname.len > 0
  of tyEnum:
    result = a.cname == b.cname and a.cname.len > 0
  of tyProc:
    if a.params.len != b.params.len:
      return false
    for i in 0 ..< a.params.len:
      if not sameType(a.params[i], b.params[i]):
        return false
      let av = i < a.paramVars.len and a.paramVars[i]
      let bv = i < b.paramVars.len and b.paramVars[i]
      if av != bv:
        return false
    result = sameType(a.ret, b.ret)
  of tyObject:
    result = a.cname == b.cname and a.cname.len > 0
  of tyConcept:
    result = a.name == b.name
  else:
    result = true

proc typeName*(t: Type): string =
  if t.isNil:
    return "<nil>"
  case t.kind
  of tyVoid: "void"
  of tyInt: "int"
  of tyBool: "bool"
  of tyChar: (if t.name.len > 0: t.name else: "char")
  of tyString: "string"
  of tyWString: "wstring"
  of tyRune: "Rune"
  of tyPointer: "pointer"
  of tyPtr: "ptr " & typeName(t.elem)
  of tyIntN:
    if t.name.len > 0:
      t.name
    else:
      (if t.intSigned: "int" else: "uint") & $t.intBits
  of tyFloat:
    if t.name.len > 0: t.name else: "float" & $t.floatBits
  of tyArray:
    let idx = if t.arrayIndex != nil: typeName(t.arrayIndex)
              else: $t.arrayLen
    "array[" & idx & ", " & typeName(t.elem) & "]"
  of tyDistinct:
    if t.name.len > 0: t.name else: "<distinct>"
  of tyEnum:
    if t.name.len > 0: t.name else: "<enum>"
  of tyObject:
    if t.name.len > 0: t.name else: "<object>"
  of tyProc:
    var s = "proc("
    for i, p in t.params:
      if i > 0: s.add ", "
      s.add typeName(p)
    s.add "): " & typeName(t.ret)
    s
  of tyResult: "!" & typeName(t.elem)
  of tyTask: "Task[" & typeName(t.elem) & "]"
  of tyConcept:
    if t.name.len > 0: t.name else: "<concept>"
  of tyError: "error"
  of tyErrorCode: "ErrorCode"
  of tyUnknown: "<unknown>"
