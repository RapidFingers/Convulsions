## Семантический анализ: имена, типы, импорты, профиль, builtin destroy/free.

import std/[tables, strutils, algorithm, sets, os]
import std/concurrency/cpuinfo
import diag, ast, types, symbols, options, numlit, threads, fmtparse

proc literalText(n: AstNode): string
proc intTarget(t: Type; bits: var int; signed: var bool): bool
proc literalFitsInt(t: Type; text: string): bool
proc literalToFloat(text: string; v: var float64): bool
proc conversionAllowed(src, target: Type): bool

type
  ErrDiag* = object
    ## Запись таблицы происхождения: сайт fail (`file:line`) и его сообщение.
    origin*: string
    message*: string

  CollectKind* = enum
    ## Виды автономных проверок коллектора мультиошибок фазы 2 (только
    ## автономная проверка cvn check): переключаются по видам (CVN_MULTI_ERROR).
    ckArgType   ## типы аргументов вызова (E-TYPE, E-NOT-ADDRESSABLE, E-IMMUTABLE)
    ckCatch     ## ветки и покрытие catch (E-CATCH-*, E-DUP-CATCH, E-TYPE в ветках)
    ckErrCode   ## коды error.X и fail(...) (E-ERROR-CODE, E-FAIL-CODE, E-FAIL-MESSAGE)

  PropKind* = enum
    pkAutoTry      ## неявное разворачивание !T в {.propagate.}-функции
    pkCatchNoElse  ## catch без else: непокрытые коды уходят вызывающему
    pkTryRedundant ## лишний try в {.propagate.}-функции (линт --lint)
    pkTryNested    ## лишний try внутри try:-региона (линт --lint)
    pkTrySequence  ## последовательные try вне региона (линт --lint)
    pkTryPropagate ## прозрачная процедура: try → {.propagate.} (линт --lint)

  PropSite* = object
    ## Неявная точка выхода ошибки (Н8): auto-try или catch без else.
    file*: string
    line*, col*: int
    ## Конец фрагмента, если он известен по виду узла (ключевое слово try/catch);
    ## 0 — неизвестен, диагностика заполнит endLine=line, endCol=col.
    endLine*, endCol*: int
    procName*: string
    procFile*: string
    procLine*: int
    procSymId*: int
    kind*: PropKind
    callee*: string        ## имя вызова; "" — не вызов (`await`/выражение)
    isCall*: bool
    resultType*: string    ## "!int", "!void" — для отчёта

  DomainDecl* = object
    name*: string
    count*: int
    size*: int
    dynamic*: bool
    file*: string
    line*: int
    symId*: int

  Program* = ref object
    modules*: seq[ModuleInfo]
    entry*: ModuleInfo
    syms*: seq[Symbol]
    procs*: seq[Symbol]
    objectTypes*: seq[Type]
    procTypes*: seq[Type]
    arrayTypes*: seq[Type]
    jsonTypes*: seq[Type]
    enumTypes*: seq[Type]
    entryMain*: Symbol
    strings*: seq[string]
    ## UTF-16 литералы wstring: code units без завершающего нуля.
    wstrings*: seq[seq[uint16]]
    ## Таблица происхождения ошибок: индекс 0 — «нет происхождения»
    ## (sentinel), индексы 1..N — сайты fail.
    errDiags*: seq[ErrDiag]
    ## Неявные точки выхода ошибки (Н8); отчёт/строгий режим и предупреждение.
    propSites*: seq[PropSite]
    opts*: BuildOptions
    lockfree*: HashSet[int]
    pureProcs*: HashSet[int]
    effectReason*: Table[int, string]
    ## Спавн-сайты, доказанно безопасные для параллельной линии:
    ## пары (символ процедуры-владельца, id сайта).
    parallelSites*: HashSet[(int, int)]
    ## Домены-пулы (этап 7): имена и размеры объявленных пулов (индексы — id
    ## пула, 0 = main всегда первый) и карта «калибр → пул» для маршрутизации
    ## spawn. -1 в карте означает «наследовать пул порождающей задачи».
    poolNames*: seq[string]
    poolSizes*: seq[int]
    procPool*: Table[int, int]
    ## Множества доменов, в которых процедура достижима (fixpoint по вызовам и spawn).
    procReach*: Table[int, HashSet[int]]
    domainPools*: seq[DomainDecl]

  Sema = ref object
    prog: Program
    curMod: ModuleInfo
    procSym: Symbol
    scopes: seq[Scope]
    inDefer: int
    builtins: Table[string, Type]
    builtinDestroy: Symbol
    builtinAssert: Symbol
    builtinPanic: Symbol
    builtinPrint: Symbol
    builtinStrData: Symbol
    builtinHash: Symbol
    builtinPtrOffset: Symbol
    builtinPtrAt: Symbol
    builtinPtrSet: Symbol
    builtinPtrCast: Symbol
    builtinJsonEncode: Symbol
    builtinJsonDecode: Symbol
    builtinJsonFree: Symbol
    builtinIsNull: Symbol
    builtinFail: Symbol
    builtinErrDetail: Symbol
    builtinErrMessage: Symbol
    builtinErrOrigin: Symbol
    builtinSizes: Table[string, Symbol]
    builtinCreate: Symbol
    builtinFree: Symbol
    typeCache: Table[string, Type]
    procCache: Table[string, Symbol]
    pending: seq[Symbol]
    typeEnv: Table[string, Type]
    monoDepth: int
    loopDepth: int
    controlDepth: int
    autoTryDepth: int
    preserveResult: int
    ## Линт --lint: в текущей процедуре был явный try/try: и была ли
    ## реальная обработка ошибок (ветка catch, не сводящаяся к propagate).
    procHasTry: bool
    procHasRealCatch: bool
    ## Глубина ветвей catch: errorDetail()/errorMessage()/errorOrigin()
    ## доступны только внутри обработчика.
    catchDepth: int
    ## Глубина явных `try:`-регионов/блоков: их шаги не считаются неявными
    ## точками выхода ошибки (Н8).
    tryRegionDepth: int
    ## Мультиошибки фазы 2 (только автономная проверка cvn check): коллектор
    ## копит ошибки автономных проверок (типы аргументов, catch, error.X) и
    ## продолжает разбор; прочие ошибки по-прежнему останавливают sema.
    collectErrors: bool
    collectKinds: set[CollectKind]
    collected: seq[ref CvnError]
    # Линейность Task: сколько раз ожидали каждый хендл и какие хендлы
    # объявлены в текущей процедуре (сбрасывается на входе в процедуру).
    taskAwait: Table[int, int]
    taskLets: seq[int]

  ConstValue = object
    kind: ConstKind
    intVal: int64
    uintVal: uint64
    floatVal: float64
    strVal: string
    boolVal: bool
    typ: Type

proc coerceLiteralTo(s: Sema; node: AstNode; target: Type): bool
proc analExprExpected(s: Sema; node: AstNode; expected: Type): Type
proc analExpr(s: Sema; n: AstNode): Type
proc isConstPattern(s: Sema; n: AstNode): bool
proc evalConstExpr(s: Sema; n: AstNode; cv: var ConstValue)
proc moduleTarget(s: Sema; n: AstNode): ModuleInfo
proc requireMember(s: Sema; m: ModuleInfo; name: string;
                   where: AstNode): Symbol

proc addSym(s: Sema; sym: Symbol): int =
  sym.id = s.prog.syms.len
  s.prog.syms.add sym
  sym.id

proc registerProcType(s: Sema; t: Type): Type =
  if t.cname.len == 0:
    t.cname = "cvn_fn_" & cSanitize(typeKey(t))
  for p in s.prog.procTypes:
    if p.cname == t.cname:
      return p
  s.prog.procTypes.add t
  t

proc makeArrayType(s: Sema; elem: Type; len: int; index: Type;
                   where: AstNode): Type =
  ## Создаёт (и регистрирует для кодогенерации) тип `array[len, elem]`.
  if len <= 0:
    fail("E-ARRAY-LEN", s.curMod.file, where.line, where.col,
         "длина массива должна быть положительной, получено " & $len,
         "длина — compile-time int-константа: array[4, T]")
  if elem == nil or elem.kind in {tyVoid, tyResult, tyTask}:
    fail("E-ARRAY-ELEM", s.curMod.file, where.line, where.col,
         "элементом массива не может быть " &
         (if elem == nil: "<nil>" else: typeName(elem)),
         "элемент массива — value-тип: скаляр, enum, object, ptr, другой массив")
  let key = arrayKey(elem, index, len)
  for x in s.prog.arrayTypes:
    if x.cname == "cvn_arr_" & cSanitize(key):
      return x
  let t = arrayType(elem, len, index)
  s.prog.arrayTypes.add t
  t

proc addJsonType(s: Sema; t: Type) =
  for x in s.prog.jsonTypes:
    if x.cname == t.cname:
      return
  s.prog.jsonTypes.add t

proc validateJsonType(s: Sema; t: Type; where: AstNode): bool =
  if t == nil:
    return false
  case t.kind
  of tyInt, tyBool, tyString:
    return true
  of tyIntN, tyFloat, tyDistinct:
    return false
  of tyObject:
    if t.name.startsWith("Option[") and
       t.ownerModule.endsWith("core/option"):
      if t.typeArgs.len != 1:
        return false
      addJsonType(s, t)
      return s.validateJsonType(t.typeArgs[0], where)
    if t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"):
      if t.typeArgs.len != 1:
        return false
      addJsonType(s, t)
      return s.validateJsonType(t.typeArgs[0], where)
    if not t.deriveJson:
      fail("E-JSON-DERIVE-REQUIRED", s.curMod.file, where.line, where.col,
           "тип '" & typeName(t) & "' не имеет {.derive: json.}")
    addJsonType(s, t)
    for f in t.fields:
      if not s.validateJsonType(f.typ, where):
        fail("E-JSON-TYPE", s.curMod.file, where.line, where.col,
             "поле '" & f.name & "' типа " & typeName(f.typ) &
             " не поддерживается в JSON")
    return true
  else:
    return false

proc makeBuiltins(): Table[string, Type] =
  result = initTable[string, Type]()
  result["void"] = newType(tyVoid, "void")
  result["int"] = newType(tyInt, "int")
  result["int64"] = newType(tyInt, "int64")
  result["bool"] = newType(tyBool, "bool")
  result["char"] = newType(tyChar, "char")
  result["byte"] = newType(tyChar, "byte")
  result["uint8"] = newType(tyChar, "uint8")
  result["int8"] = intNType(8, true)
  result["int16"] = intNType(16, true)
  result["int32"] = intNType(32, true)
  result["uint16"] = intNType(16, false)
  result["uint32"] = intNType(32, false)
  result["uint64"] = intNType(64, false)
  result["int128"] = intNType(128, true)
  result["uint128"] = intNType(128, false)
  result["float64"] = floatType(64)
  result["float32"] = floatType(32)
  result["string"] = newType(tyString, "string")
  result["wstring"] = newType(tyWString, "wstring")
  result["Rune"] = newType(tyRune, "Rune")
  result["ErrorCode"] = newType(tyErrorCode, "ErrorCode")
  result["pointer"] = newType(tyPointer, "pointer")

const ErrorCodeNames = ["OutOfMemory", "NoAllocator", "Invalid", "BadAlignment",
                        "Bounds", "Io", "Eof", "Cancelled", "Task", "Closed",
                        "WouldBlock", "Timeout", "Panic"]

proc errorCodeFor(name: string): int32 =
  ## Каноническое имя → код. Алиасы (регистр, `invalidArgument`) удалены:
  ## одно написание на код.
  for i, n in ErrorCodeNames:
    if n == name:
      return int32(i + 1)
  -1'i32

proc errorNameFor(code: int64): string =
  ## Обратное отображение для подсказок; "" — вне диапазона 1..13.
  if code >= 1 and code <= int64(ErrorCodeNames.len):
    return ErrorCodeNames[int(code) - 1]
  ""

proc canonicalErrorNames(): string =
  ## Список имён для подсказки к E-ERROR-CODE.
  ErrorCodeNames.join(", ")

proc closestErrorName(name: string): string =
  ## Кандидат правки для неизвестного имени кода: совпадение без учёта
  ## регистра (частый случай — error.invalid вместо error.Invalid).
  for n in ErrorCodeNames:
    if n.toLowerAscii == name.toLowerAscii:
      return n
  ""

proc registerErrDiag(s: Sema; where: AstNode; message: string): int =
  ## Сайт `fail` → индекс в таблице происхождения.
  ## Дедупликация по (origin, message): повторный анализ generic-тела и
  ## одинаковые сайты не плодят записи.
  let origin = s.curMod.file & ":" & $where.line
  for i in 1 ..< s.prog.errDiags.len:
    if s.prog.errDiags[i].origin == origin and
       s.prog.errDiags[i].message == message:
      return i
  if s.prog.errDiags.len >= 65535:
    fail("E-ORIGIN-OVERFLOW", s.curMod.file, where.line, where.col,
         "таблица происхождения переполнена: больше 65535 сайтов fail")
  s.prog.errDiags.add ErrDiag(origin: origin, message: message)
  s.prog.errDiags.len - 1

proc nodeSpanEnd(n: AstNode): tuple[el, ec: int] =
  ## Конец спана узла, известный по его виду: ключевое слово try/catch,
  ## имя идентификатора, литерал. (0, 0) — конец неизвестен (диагностика
  ## заполнит endLine=line, endCol=col). Агент видит границы фрагмента.
  if n == nil:
    return
  case n.kind
  of nkTry, nkTryBlock: (n.line, n.col + 3)
  of nkCatch: (n.line, n.col + 5)
  of nkIdent: (n.line, n.col + (if n.name.len > 0: n.name.len else: 1))
  of nkIntLit: (n.line, n.col + ($n.intVal).len)
  of nkStrLit: (n.line, n.col + n.strVal.len + 2)
  of nkCharLit: (n.line, n.col + 3)
  else: (0, 0)

proc recordPropSite(s: Sema; n: AstNode; kind: PropKind; callee: string;
                    isCall: bool; resultType: string) =
  ## Неявная точка выхода ошибки (Н8). Дедупликация по позиции и виду:
  ## повторный анализ generic-тела и одинаковые сайты не дублируются.
  if s.procSym.isNil or s.curMod.isNil:
    return
  for st in s.prog.propSites:
    if st.file == s.curMod.file and st.line == n.line and st.col == n.col and
       st.kind == kind:
      return
  let sp = nodeSpanEnd(n)
  s.prog.propSites.add PropSite(
    file: s.curMod.file, line: n.line, col: n.col,
    endLine: sp.el, endCol: sp.ec,
    procName: s.procSym.name, procFile: s.curMod.file,
    procLine: (if s.procSym.node != nil: s.procSym.node.line else: 0),
    procSymId: s.procSym.id, kind: kind, callee: callee, isCall: isCall,
    resultType: resultType)

proc collectDiag(s: Sema; k: CollectKind; e: ref CvnError): bool =
  ## Коллектор мультиошибок фазы 2 (только cvn check): если включён для вида k,
  ## запоминает ошибку (дедупликация по коду и позиции) и возвращает true —
  ## вызывающий продолжает разбор; false — обычный raise/fail.
  if s.collectErrors and k in s.collectKinds:
    for c in s.collected:
      if c.code == e.code and c.file == e.file and c.line == e.line and
         c.col == e.col and c.msg == e.msg:
        return true
    s.collected.add e
    return true
  false

proc push(s: Sema) =
  s.scopes.add newScope(s.scopes[^1])

proc pop(s: Sema) =
  s.scopes.setLen(s.scopes.len - 1)

proc define(s: Sema; sym: Symbol) =
  s.scopes[^1].define(sym)

proc lookup(s: Sema; name: string): Symbol =
  if '.' in name:
    # Квалифицированное имя: первый сегмент подчиняется обычному shadowing,
    # а не «перепрыгивает» через локальную переменную в родительскую область.
    let parts = name.split('.')
    return resolveChain(s.lookup(parts[0]), parts, 1)
  for i in countdown(s.scopes.len - 1, 0):
    let sym = s.scopes[i].lookup(name)
    if sym != nil:
      return sym
  # На этапе объявлений модуля (const/enum) стек scope ещё не заведён;
  # символы модуля живут в curMod.scope.
  if s.curMod != nil:
    return s.curMod.scope.lookup(name)
  nil

proc qualifiedText(n: AstNode): string =
  ## Текст цепочки `a.b.c` из nkIdent/nkField; пусто для прочих выражений.
  if n == nil:
    return ""
  case n.kind
  of nkIdent:
    n.name
  of nkField:
    let base = qualifiedText(n.obj)
    if base.len > 0: base & "." & n.fieldName else: ""
  else:
    ""

proc sanitizeIdent(s: string): string =
  for c in s:
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
      result.add c
    else:
      result.add '_'

proc procCName(m: ModuleInfo; name: string): string =
  "cvn_m_" & sanitizeIdent(m.path) & "_" & sanitizeIdent(name)

proc pragmaVal(pragmas: seq[AstNode]; name: string): string =
  for p in pragmas:
    if p.pragmaName == name:
      return p.pragmaValue

proc hasPragma(pragmas: seq[AstNode]; name: string): bool =
  for p in pragmas:
    if p.pragmaName == name:
      return true

proc addHeader(m: ModuleInfo; value: string) =
  if value.len > 0 and value notin m.headers:
    m.headers.add value

proc validatePragmas(s: Sema; pragmas: seq[AstNode]; allowed: seq[string];
                     where: string) =
  for p in pragmas:
    if p.pragmaName notin allowed:
      fail("E-PRAGMA-UNSUPPORTED", s.curMod.file, p.line, p.col,
           "прагма '{" & p.pragmaName & ".}' у " & where &
           " не поддерживается в v0.1",
           "допустимы: " & allowed.join(", "))

proc typeFromNode(s: Sema; n: AstNode): Type

proc instantiateType(s: Sema; tmpl: Symbol; args: seq[Type];
                     where: AstNode): Type

proc resolveFieldsInto(s: Sema; t: Type; fieldNodes: seq[AstNode];
                       where: AstNode)

proc typeSymbolAt(s: Sema; n: AstNode): Symbol =
  ## Символ типа по nkIdent или квалифицированному nkField-пути.
  if n == nil:
    return nil
  case n.kind
  of nkIdent:
    s.lookup(n.name)
  of nkField:
    let text = qualifiedText(n)
    if text.len > 0: s.lookup(text) else: nil
  else:
    nil

proc typeFromNode(s: Sema; n: AstNode): Type =
  case n.kind
  of nkTypeName:
    if s.typeEnv.hasKey(n.typeName):
      return s.typeEnv[n.typeName]
    if s.builtins.hasKey(n.typeName):
      return s.builtins[n.typeName]
    let sym = s.curMod.scope.lookup(n.typeName)
    if sym == nil:
      fail("E-UNDEF", s.curMod.file, n.line, n.col,
           "неизвестный тип: " & n.typeName)
    if sym.kind == skConcept:
      fail("E-CONCEPT-VALUE", s.curMod.file, n.line, n.col,
           "концепт '" & n.typeName & "' нельзя использовать как тип")
    if sym.kind != skType:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "'" & n.typeName & "' не является типом")
    if sym.typ.isGeneric:
      fail("E-GENERIC-NEEDS-ARGS", s.curMod.file, n.line, n.col,
           "generic-типу '" & n.typeName & "' нужны аргументы типа",
           "например: " & n.typeName & "[int]")
    sym.typ
  of nkTypeApply:
    let sym = s.curMod.scope.lookup(n.appliedName)
    if sym == nil:
      fail("E-UNDEF", s.curMod.file, n.line, n.col,
           "неизвестный тип: " & n.appliedName)
    if sym.kind == skConcept:
      fail("E-CONCEPT-VALUE", s.curMod.file, n.line, n.col,
           "концепт '" & n.appliedName & "' нельзя использовать как тип")
    if sym.kind != skType:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "'" & n.appliedName & "' не является типом")
    if not sym.typ.isGeneric:
      fail("E-GENERIC-NOT-GENERIC", s.curMod.file, n.line, n.col,
           "'" & n.appliedName & "' не является generic-типом")
    if n.appliedArgs.len != sym.typ.genericParams.len:
      fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
           "тип '" & n.appliedName & "' ожидает " &
           $sym.typ.genericParams.len & " аргумент(ов), получено " &
           $n.appliedArgs.len)
    var args: seq[Type]
    for a in n.appliedArgs:
      args.add s.typeFromNode(a)
    s.instantiateType(sym, args, n)
  of nkArrayType:
    var indexType: Type = nil
    var length = 0
    let lenNode = n.arrayLenNode
    if lenNode != nil and lenNode.kind in {nkIdent, nkField}:
      let tsym = s.typeSymbolAt(lenNode)
      if tsym != nil and tsym.kind == skType:
        if tsym.typ.kind != tyEnum:
          fail("E-ARRAY-INDEX", s.curMod.file, lenNode.line, lenNode.col,
               "индексом массива может быть enum или int-выражение, получен " &
               "тип " & typeName(tsym.typ),
               "например: array[4, int] или array[Color, int]")
        let et = tsym.typ
        if et.enumItems.len == 0:
          fail("E-ARRAY-ENUM", s.curMod.file, lenNode.line, lenNode.col,
               "enum " & typeName(et) & " не имеет членов")
        for it in et.enumItems:
          if it.value < 0 or it.value >= int64(et.enumItems.len):
            fail("E-ARRAY-ENUM", s.curMod.file, lenNode.line, lenNode.col,
                 "array[" & typeName(et) &
                 ", T] требует ординалов 0..N-1, а член '" & it.name &
                 "' имеет ординал " & $it.value,
                 "сделайте ординалы непрерывными от нуля или используйте " &
                 "array[N, T] с int-индексом")
        indexType = et
        length = et.enumItems.len
    if indexType == nil:
      if lenNode == nil:
        fail("E-ARRAY-LEN", s.curMod.file, n.line, n.col,
             "у array нет длины", "например: array[4, int]")
      if lenNode.kind == nkIdent and s.builtins.hasKey(lenNode.name):
        fail("E-ARRAY-INDEX", s.curMod.file, lenNode.line, lenNode.col,
             "первый аргумент array — длина или enum-тип, а не " &
             lenNode.typeName,
             "например: array[4, int]")
      var cv = ConstValue()
      s.evalConstExpr(lenNode, cv)
      if cv.kind != ckInt:
        fail("E-ARRAY-LEN", s.curMod.file, lenNode.line, lenNode.col,
             "длина массива должна быть целым compile-time значением")
      if cv.intVal <= 0 or cv.intVal > int64(high(int32)):
        fail("E-ARRAY-LEN", s.curMod.file, lenNode.line, lenNode.col,
             "длина массива должна быть положительной и разумной, получено " &
             $cv.intVal)
      length = int(cv.intVal)
    let elem = s.typeFromNode(n.elemType)
    s.makeArrayType(elem, length, indexType, n)
  of nkPtrType:
    let inner = s.typeFromNode(n.elemType)
    let t = newType(tyPtr)
    t.elem = inner
    t
  of nkResultType:
    let inner = s.typeFromNode(n.elemType)
    let t = newType(tyResult)
    t.elem = inner
    t
  of nkProcType:
    var params: seq[Type]
    var pvars: seq[bool]
    for p in n.procTypeParams:
      let pt = s.typeFromNode(p.paramTypeNode)
      if pt.kind in {tyVoid, tyResult}:
        fail("E-TYPE", s.curMod.file, p.line, p.col,
             "параметр proc-типа не может быть " & typeName(pt),
             "значение и ошибку передавайте через отдельные параметры")
      params.add pt
      pvars.add p.paramVar
    let ret = s.typeFromNode(n.procTypeRet)
    if ret.kind in {tyTask, tyError, tyErrorCode, tyConcept, tyUnknown}:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "proc-тип не может возвращать " & typeName(ret))
    let t = newType(tyProc)
    t.params = params
    t.paramVars = pvars
    t.ret = ret
    s.registerProcType(t)
  else:
    fail("E-PARSE", s.curMod.file, n.line, n.col, "ожидался тип")

proc findModule(s: Sema; path: string): ModuleInfo =
  for m in s.prog.modules:
    if m.path == path:
      return m
  nil

proc instantiateType(s: Sema; tmpl: Symbol; args: seq[Type];
                     where: AstNode): Type =
  if not tmpl.typ.isGeneric:
    fail("E-GENERIC-NOT-GENERIC", s.curMod.file, where.line, where.col,
         "'" & tmpl.name & "' не является generic-типом")
  if args.len != tmpl.typ.genericParams.len:
    fail("E-GENERIC-ARG-COUNT", s.curMod.file, where.line, where.col,
         "тип '" & tmpl.name & "' ожидает " &
         $tmpl.typ.genericParams.len & " аргумент(ов), получено " &
         $args.len)
  let key = $tmpl.id & "|" & typeArgsKey(args)
  if s.typeCache.hasKey(key):
    return s.typeCache[key]
  var names: seq[string]
  for a in args:
    names.add typeName(a)
  let t = newType(tyObject, tmpl.name & "[" & names.join(", ") & "]")
  t.ownerModule = tmpl.modulePath
  t.templateId = tmpl.id
  t.typeArgs = args
  t.declLine = where.line
  t.declCol = where.col
  t.declFile = s.curMod.file
  t.cname = "cvn_m_" & cSanitize(tmpl.modulePath) & "_" &
            cSanitize(tmpl.name) & "_g_" & cSanitize(typeArgsKey(args))
  s.typeCache[key] = t
  let owner = s.findModule(tmpl.modulePath)
  if owner == nil:
    fail("E-INTERNAL", s.curMod.file, where.line, where.col,
         "модуль шаблона не найден: " & tmpl.modulePath)
  let oldMod = s.curMod
  let oldEnv = s.typeEnv
  s.curMod = owner
  var env = initTable[string, Type]()
  for i, p in tmpl.typ.genericParams:
    env[p] = args[i]
  s.typeEnv = env
  s.resolveFieldsInto(t, tmpl.node.typeFields, where)
  s.curMod = oldMod
  s.typeEnv = oldEnv
  s.prog.objectTypes.add t
  t

proc fieldIndex(t: Type; name: string): int =
  if t.isNil:
    return -1
  for i, f in t.fields:
    if f.name == name:
      return i
  -1

proc fieldVisible(s: Sema; t: Type; f: Field): bool =
  f.exported or t.ownerModule == s.curMod.path

proc isAllocatorType(t: Type): bool =
  t != nil and t.kind == tyObject and t.opaque and
    t.cname == "cvn_allocator"

proc ptrResultType(t: Type): Type =
  let p = newType(tyPtr)
  p.elem = t
  let r = newType(tyResult)
  r.elem = p
  r

proc taskType(t: Type): Type =
  let r = newType(tyTask)
  r.elem = t
  r

proc resultOfTask(t: Type): Type =
  let r = newType(tyResult)
  r.elem = t.elem
  r

proc typeFromName(s: Sema; n: AstNode; what: string): Type =
  if n.kind == nkTypeApply:
    return s.typeFromNode(n)
  if n.kind == nkArrayType:
    return s.typeFromNode(n)
  if n.kind == nkProcType:
    return s.typeFromNode(n)
  if n.kind == nkField:
    let text = qualifiedText(n)
    if text.len == 0:
      fail("E-TYPE", s.curMod.file, n.line, n.col, what & ": ожидалось имя типа")
    let sym = s.lookup(text)
    if sym == nil or sym.kind != skType:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           what & ": неизвестный тип " & text)
    if sym.typ.isGeneric:
      fail("E-GENERIC-NEEDS-ARGS", s.curMod.file, n.line, n.col,
           what & ": generic-типу '" & text & "' нужны аргументы",
           "например: " & text & "[int]")
    return sym.typ
  if n.kind == nkIndex:
    # `Box[int]` / `Pair[int]` в позиции типа (sizeof/alignof/offsetof):
    # парсер отдаёт индексацию с типовым аргументом, различает семантика.
    let obj = n.indexObj
    if obj != nil and obj.kind in {nkIdent, nkField}:
      let objName = if obj.kind == nkIdent: obj.name else: qualifiedText(obj)
      let sym = s.lookup(objName)
      if sym != nil and sym.kind == skType:
        if not sym.typ.isGeneric:
          fail("E-GENERIC-NOT-GENERIC", s.curMod.file, n.line, n.col,
               "'" & objName & "' не является generic-типом",
               what & " ожидает имя типа")
        if n.indexExpr == nil or n.indexExpr.kind notin
           {nkTypeName, nkTypeApply, nkPtrType, nkArrayType, nkResultType,
            nkProcType, nkIdent, nkField}:
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               what & ": ожидался тип")
        return s.instantiateType(sym, @[s.typeFromNode(n.indexExpr)], n)
    fail("E-TYPE", s.curMod.file, n.line, n.col,
         what & ": ожидалось имя типа")
  if n.kind != nkIdent:
    fail("E-TYPE", s.curMod.file, n.line, n.col,
         what & ": ожидалось имя типа")
  if s.typeEnv.hasKey(n.name):
    return s.typeEnv[n.name]
  if s.builtins.hasKey(n.name):
    return s.builtins[n.name]
  let sym = s.lookup(n.name)
  if sym != nil and sym.kind == skConcept:
    fail("E-CONCEPT-VALUE", s.curMod.file, n.line, n.col,
         what & ": концепт нельзя использовать как тип")
  if sym == nil or sym.kind != skType:
    fail("E-TYPE", s.curMod.file, n.line, n.col,
         what & ": неизвестный тип " & n.name)
  if sym.typ.isGeneric:
    fail("E-GENERIC-NEEDS-ARGS", s.curMod.file, n.line, n.col,
         what & ": generic-типу '" & n.name & "' нужны аргументы",
         "например: " & n.name & "[int]")
  sym.typ

proc declareTypeShell(s: Sema; n: AstNode) =
  if s.curMod.scope.hasOwn(n.declName):
    fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
         "повторное объявление: " & n.declName)
  s.validatePragmas(n.declPragmas, @["importc", "header", "derive"], "типа")
  let deriveVal = pragmaVal(n.declPragmas, "derive")
  if deriveVal.len > 0 and deriveVal != "json":
    fail("E-DERIVE-JSON", s.curMod.file, n.line, n.col,
         "неизвестный derive-провайдер: " & deriveVal,
         "поддерживается json")
  if n.declDistinct:
    if n.genericParams.len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-distinct не поддерживается")
    let base = s.typeFromNode(n.distinctBaseNode)
    let allowed = base.kind in {tyInt, tyIntN, tyChar, tyRune, tyBool,
                                tyFloat, tyPtr, tyPointer}
    if not allowed:
      fail("E-DISTINCT-BASE", s.curMod.file, n.line, n.col,
           "distinct поддерживает только scalar-базы, получен " &
           typeName(base))
    let t = distinctType(base, n.declName,
                         "cvn_d_" & cSanitize(s.curMod.path) & "_" &
                         cSanitize(n.declName))
    t.ownerModule = s.curMod.path
    t.declLine = n.line
    t.declCol = n.col
    t.declFile = s.curMod.file
    let sym = Symbol(kind: skType, name: n.declName, typ: t, node: n,
                     exported: n.exportedDecl, modulePath: s.curMod.path)
    discard s.addSym(sym)
    n.symId = sym.id
    s.curMod.scope.define(sym)
    if n.exportedDecl:
      s.curMod.addExport(sym)
    return
  if n.declAlias:
    if n.genericParams.len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-алиасы типов не поддерживаются")
    let at = s.typeFromNode(n.aliasTypeNode)
    let sym = Symbol(kind: skType, name: n.declName, typ: at, node: n,
                     exported: n.exportedDecl, modulePath: s.curMod.path)
    discard s.addSym(sym)
    s.curMod.scope.define(sym)
    if n.exportedDecl:
      s.curMod.addExport(sym)
    n.symId = sym.id
    return
  if n.declEnum:
    if n.genericParams.len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-enum не поддерживается в v0.31",
           "объявите конкретный enum")
    if pragmaVal(n.declPragmas, "importc").len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "importc-enum не поддерживается в v0.31",
           "объявите enum в Convulsions")
    if pragmaVal(n.declPragmas, "derive").len > 0:
      fail("E-DERIVE-JSON", s.curMod.file, n.line, n.col,
           "derive json не поддерживается для enum",
           "JSON для enum появится позже")
    let t = newType(tyEnum, n.declName)
    t.ownerModule = s.curMod.path
    t.declLine = n.line
    t.declCol = n.col
    t.declFile = s.curMod.file
    t.cname = "cvn_e_" & cSanitize(s.curMod.path) & "_" &
              cSanitize(n.declName)
    let sym = Symbol(kind: skType, name: n.declName, typ: t, node: n,
                     exported: n.exportedDecl, modulePath: s.curMod.path)
    discard s.addSym(sym)
    s.curMod.scope.define(sym)
    if n.exportedDecl:
      s.curMod.addExport(sym)
    n.symId = sym.id
    s.prog.enumTypes.add t
    return
  let importC = pragmaVal(n.declPragmas, "importc")
  let isConcept = n.declConcept
  let t = newType(if isConcept: tyConcept else: tyObject, n.declName)
  t.ownerModule = s.curMod.path
  t.declLine = n.line
  t.declCol = n.col
  t.declFile = s.curMod.file
  t.deriveJson = deriveVal == "json"
  if t.deriveJson and n.genericParams.len > 0:
    fail("E-DERIVE-JSON", s.curMod.file, n.line, n.col,
         "derive json не поддерживается для generic-объектов")
  if isConcept:
    if importC.len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "concept не может быть importc")
    if n.genericParams.len > 0:
      t.isGeneric = true
      t.genericParams = n.genericParams
    t.cname = "cvn_concept_" & cSanitize(n.declName)
    let sym = Symbol(kind: skConcept, name: n.declName, typ: t, node: n,
                     exported: n.exportedDecl, modulePath: s.curMod.path,
                     isGeneric: n.genericParams.len > 0,
                     genericParams: n.genericParams,
                     conceptSelf: n.conceptSelf,
                     conceptReqs: n.conceptReqs)
    discard s.addSym(sym)
    t.templateId = sym.id
    s.curMod.scope.define(sym)
    if n.exportedDecl:
      s.curMod.addExport(sym)
    n.symId = sym.id
    return
  if n.genericParams.len > 0:
    if importC.len > 0:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "importc-тип не может быть generic")
    t.isGeneric = true
    t.genericParams = n.genericParams
    t.cname = "cvn_m_" & cSanitize(s.curMod.path) & "_" &
              cSanitize(n.declName) & "_g_template"
  elif importC.len > 0:
    t.cname = importC
    t.opaque = true
    n.importedDecl = true
    n.cNameDecl = importC
  else:
    t.cname = "cvn_m_" & cSanitize(s.curMod.path) & "_" &
              cSanitize(n.declName)
  let sym = Symbol(kind: skType, name: n.declName, typ: t, node: n,
                   exported: n.exportedDecl, modulePath: s.curMod.path,
                   isGeneric: n.genericParams.len > 0,
                   genericParams: n.genericParams)
  discard s.addSym(sym)
  t.templateId = sym.id
  s.curMod.scope.define(sym)
  if n.exportedDecl:
    s.curMod.addExport(sym)
  n.symId = sym.id
  s.curMod.addHeader(pragmaVal(n.declPragmas, "header"))
  if not t.opaque and not t.isGeneric:
    s.prog.objectTypes.add t

proc resolveFieldsInto(s: Sema; t: Type; fieldNodes: seq[AstNode];
                       where: AstNode) =
  if fieldNodes.len == 0:
    fail("E-TYPE", s.curMod.file, where.line, where.col,
         "пустой object запрещён",
         "объект без полей не имеет C-представления; добавьте поле")
  var seen = initTable[string, bool]()
  for fn in fieldNodes:
    let key = cSanitize(fn.declFieldName)
    if seen.hasKey(key):
      fail("E-DUP-FIELD", s.curMod.file, fn.line, fn.col,
           "повторяющееся поле: " & fn.declFieldName)
    seen[key] = true
    let ft = s.typeFromNode(fn.declFieldType)
    if ft.kind in {tyVoid, tyResult}:
      fail("E-TYPE", s.curMod.file, fn.line, fn.col,
           "поле '" & fn.declFieldName & "' не может иметь тип " & typeName(ft))
    t.fields.add Field(name: fn.declFieldName, typ: ft,
                       exported: fn.declFieldExported)

proc resolveTypeFields(s: Sema; n: AstNode) =
  if n.declAlias:
    return
  if n.declDistinct:
    return
  if n.declEnum:
    return
  let sym = s.prog.syms[n.symId]
  let t = sym.typ
  if t.opaque or t.isGeneric:
    return
  s.resolveFieldsInto(t, n.typeFields, n)

# ------------------------------------------------- const и enum (compile-time) ---

proc constIntResult(cv: var ConstValue; v: int64; typ: Type) =
  cv.kind = ckInt
  cv.intVal = v
  cv.uintVal = cast[uint64](v)
  cv.typ = typ

proc constCopy(cv: var ConstValue; sym: Symbol) =
  cv.kind = sym.constKind
  cv.intVal = sym.constInt
  cv.uintVal = sym.constUInt
  cv.floatVal = sym.constFloat
  cv.strVal = sym.constStr
  cv.boolVal = sym.constBool
  cv.typ = sym.typ

proc constAdd(a, b: int64; res: var int64): bool =
  if b > 0 and a > high(int64) - b:
    return false
  if b < 0 and a < low(int64) - b:
    return false
  res = a + b
  true

proc constSub(a, b: int64; res: var int64): bool =
  if b > 0 and a < low(int64) + b:
    return false
  if b < 0 and a > high(int64) + b:
    return false
  res = a - b
  true

proc constMul(a, b: int64; res: var int64): bool =
  if a == 0 or b == 0:
    res = 0
    return true
  if a == 1:
    res = b
    return true
  if b == 1:
    res = a
    return true
  if a == -1:
    if b == low(int64):
      return false
    res = -b
    return true
  if b == -1:
    if a == low(int64):
      return false
    res = -a
    return true
  let ua = if a < 0: uint64(-(a + 1)) + 1'u64 else: uint64(a)
  let ub = if b < 0: uint64(-(b + 1)) + 1'u64 else: uint64(b)
  if ua != 0 and ub > high(uint64) div ua:
    return false
  let prod = ua * ub
  if (a < 0) xor (b < 0):
    if prod > 1'u64 shl 63:
      return false
    if prod == 1'u64 shl 63:
      res = low(int64)
    else:
      res = -int64(prod)
  else:
    if prod > uint64(high(int64)):
      return false
    res = int64(prod)
  true

proc constOverflow(s: Sema; where: AstNode) {.noreturn.} =
  fail("E-CONST-EXPR", s.curMod.file, where.line, where.col,
       "переполнение при вычислении const",
       "const-арифметика считается в int64")

proc constFitsInt(v: int64; bits: int; signed: bool): bool =
  if signed:
    if bits >= 64:
      return true
    let maxv = (1'i64 shl (bits - 1)) - 1'i64
    return v >= -maxv - 1'i64 and v <= maxv
  else:
    if v < 0:
      return false
    if bits >= 64:
      return true
    let maxv = (1'i64 shl bits) - 1'i64
    return v <= maxv

proc sameConstType(l, r: ConstValue): bool =
  if l.typ == nil or r.typ == nil:
    return true
  sameType(l.typ, r.typ)

proc commonConstType(l, r: ConstValue): Type =
  if l.typ != nil:
    return l.typ
  if r.typ != nil:
    return r.typ
  nil

proc isBitwiseInteger(t: Type): bool =
  ## Целые, допустимые для `& | ^ ~ << >>`: int, intN/uintN до 64 бит.
  ## uint8/byte в этом компиляторе представлены как tyChar; char и Rune — нет.
  if t == nil:
    return false
  if t.kind == tyInt:
    return true
  if t.kind == tyIntN:
    return t.intBits in {8, 16, 32, 64}
  if t.kind == tyChar:
    return t.name in ["uint8", "byte"]
  false

proc bitwiseBits(t: Type): int =
  if t == nil or t.kind == tyInt:
    return 64
  if t.kind == tyIntN:
    return t.intBits
  if t.kind == tyChar:
    return 8
  64

proc bitwiseSigned(t: Type): bool =
  if t == nil or t.kind == tyInt:
    return true
  if t.kind == tyIntN:
    return t.intSigned
  if t.kind == tyChar:
    return false
  true

proc constIntBitsSigned(ct: Type; bits: var int; signed: var bool) =
  ## Разрядность и знаковость целого const-типа; необработанные литералы — int64.
  if ct == nil or ct.kind == tyInt:
    bits = 64
    signed = true
  elif ct.kind == tyIntN or ct.kind == tyChar:
    bits = bitwiseBits(ct)
    signed = bitwiseSigned(ct)
  else:
    bits = 64
    signed = true

proc canonConstInt(u: uint64; bits: int; signed: bool): int64 =
  ## Привести битовый результат к значению ширины типа (усечение + знак).
  if bits >= 64:
    return cast[int64](u)
  let mask = (1'u64 shl bits) - 1'u64
  var x = u and mask
  if signed and (x and (1'u64 shl (bits - 1))) != 0:
    x = x or (not mask)
  cast[int64](x)

proc arShiftConst(value: int64; cnt: int): int64 =
  ## Арифметический сдвиг вправо (без зависимости от знаковости `shr`).
  if cnt <= 0:
    return value
  if cnt >= 63:
    return (if value < 0: -1 else: 0)
  if value >= 0:
    return int64(uint64(value) shr cnt)
  -int64((uint64(-(value + 1)) shr cnt) + 1'u64)

proc coerceConstValue(s: Sema; cv: var ConstValue; target: Type;
                      where: AstNode)

proc evalConstExpr(s: Sema; n: AstNode; cv: var ConstValue) =
  if n == nil:
    fail("E-CONST-EXPR", s.curMod.file, 0, 0, "пустое значение const")
  case n.kind
  of nkIntLit:
    var v: int64
    if not parseI64(literalText(n), v):
      fail("E-LITERAL-RANGE", s.curMod.file, n.line, n.col,
           "литерал " & literalText(n) & " не помещается в int",
           "const-арифметика считается в int64")
    constIntResult(cv, v, nil)
  of nkFloatLit:
    cv.kind = ckFloat
    cv.floatVal = n.floatVal
  of nkStrLit:
    cv.kind = ckString
    cv.strVal = n.strVal
  of nkCharLit:
    constIntResult(cv, int64(n.charVal), s.builtins["char"])
  of nkBoolLit:
    cv.kind = ckBool
    cv.boolVal = n.boolVal
    cv.typ = s.builtins["bool"]
  of nkIdent:
    let sym = s.lookup(n.name)
    if sym == nil:
      fail("E-UNDEF", s.curMod.file, n.line, n.col,
           "неизвестное имя: " & n.name)
    if sym.kind != skConst:
      fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
           "'" & n.name & "' не является compile-time константой",
           "в const допустимы литералы, арифметика, другие const и enum")
    if sym.constKind == ckArray:
      fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
           "const-массив нельзя использовать в скалярном const-выражении",
           "массив допустим только как значение целиком: for x in A / A[i]")
    n.symId = sym.id
    n.typ = sym.typ
    constCopy(cv, sym)
  of nkField:
    block qualifiedConst:
      let qm = s.moduleTarget(n.obj)
      if qm != nil:
        let sym = s.requireMember(qm, n.fieldName, n)
        if sym.kind != skConst:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "'" & qualifiedText(n) & "' не является compile-time константой")
        if sym.constKind == ckArray:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "const-массив нельзя использовать в скалярном const-выражении")
        n.symId = sym.id
        n.typ = sym.typ
        n.qualified = true
        constCopy(cv, sym)
        return
    if n.obj != nil and n.obj.kind == nkIdent:
      let tsym = s.lookup(n.obj.name)
      if tsym != nil and tsym.kind == skType and tsym.typ.kind == tyEnum:
        var found = false
        for it in tsym.typ.enumItems:
          if it.name == n.fieldName:
            found = true
        if not found:
          fail("E-FIELD", s.curMod.file, n.line, n.col,
               "у enum " & tsym.name & " нет члена " & n.fieldName)
        let msym = s.lookup(n.fieldName)
        if msym == nil or msym.kind != skConst:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "член enum " & n.obj.name & "." & n.fieldName &
               " не найден как константа")
        n.symId = msym.id
        n.typ = msym.typ
        constCopy(cv, msym)
        return
    fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
         "в const допустимы только константы и члены enum, не поля объектов")
  of nkUnary:
    s.evalConstExpr(n.a, cv)
    case n.op
    of "-":
      if cv.kind == ckInt:
        if cv.intVal == low(int64):
          s.constOverflow(n)
        constIntResult(cv, -cv.intVal, cv.typ)
      elif cv.kind == ckFloat:
        cv.floatVal = -cv.floatVal
      else:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "унарный '-' в const применим только к числам")
    of "+":
      discard
    of "not":
      if cv.kind != ckBool:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "'not' в const требует bool")
      cv.boolVal = not cv.boolVal
    of "~":
      if cv.kind != ckInt:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "'~' в const требует целое значение")
      if cv.typ != nil and cv.typ.kind == tyIntN and cv.typ.intBits > 64:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "битовые операции над " & typeName(cv.typ) & " не поддерживаются",
             "поддержаны int и intN/uintN до 64 бит")
      if cv.typ != nil and not isBitwiseInteger(cv.typ):
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "'~' в const требует int или intN/uintN, получен " & typeName(cv.typ))
      var bits: int
      var signed: bool
      constIntBitsSigned(cv.typ, bits, signed)
      let mask = if bits >= 64: high(uint64) else: (1'u64 shl bits) - 1'u64
      let u = (not cast[uint64](cv.intVal)) and mask
      constIntResult(cv, canonConstInt(u, bits, signed), cv.typ)
    else:
      fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
           "унарный оператор '" & n.op & "' в const не поддерживается")
  of nkBinary:
    var l: ConstValue
    var r: ConstValue
    s.evalConstExpr(n.a, l)
    s.evalConstExpr(n.b, r)
    if not sameConstType(l, r):
      fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
           "в const нельзя смешивать " & typeName(l.typ) & " и " &
           typeName(r.typ))
    case n.op
    of "+", "-", "*", "/", "%":
      if l.kind == ckInt and r.kind == ckInt:
        let ct = commonConstType(l, r)
        if ct != nil and (ct.kind == tyEnum or
            (ct.kind == tyDistinct and ct.elem.kind == tyEnum)):
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "арифметика над enum запрещена")
        var res: int64 = 0
        if n.op == "/" or n.op == "%":
          if r.intVal == 0:
            fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
                 "деление на ноль в const")
          if l.intVal == low(int64) and r.intVal == -1:
            s.constOverflow(n)
          if n.op == "/":
            res = l.intVal div r.intVal
          else:
            res = l.intVal mod r.intVal
        else:
          var ok = true
          if n.op == "+":
            ok = constAdd(l.intVal, r.intVal, res)
          elif n.op == "-":
            ok = constSub(l.intVal, r.intVal, res)
          else:
            ok = constMul(l.intVal, r.intVal, res)
          if not ok:
            s.constOverflow(n)
        constIntResult(cv, res, ct)
      elif l.kind == ckFloat and r.kind == ckFloat:
        var res = 0.0
        case n.op
        of "+": res = l.floatVal + r.floatVal
        of "-": res = l.floatVal - r.floatVal
        of "*": res = l.floatVal * r.floatVal
        of "/":
          if r.floatVal == 0.0:
            fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
                 "деление на ноль в const")
          res = l.floatVal / r.floatVal
        else:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "'%' не поддерживается для float64")
        cv.kind = ckFloat
        cv.floatVal = res
        cv.typ = s.builtins["float64"]
      else:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "арифметика в const требует числовые значения")
    of "==", "!=", "<", "<=", ">", ">=":
      var res = false
      if l.kind == ckInt and r.kind == ckInt:
        case n.op
        of "==": res = l.intVal == r.intVal
        of "!=": res = l.intVal != r.intVal
        of "<": res = l.intVal < r.intVal
        of "<=": res = l.intVal <= r.intVal
        of ">": res = l.intVal > r.intVal
        else: res = l.intVal >= r.intVal
      elif l.kind == ckFloat and r.kind == ckFloat:
        case n.op
        of "==": res = l.floatVal == r.floatVal
        of "!=": res = l.floatVal != r.floatVal
        of "<": res = l.floatVal < r.floatVal
        of "<=": res = l.floatVal <= r.floatVal
        of ">": res = l.floatVal > r.floatVal
        else: res = l.floatVal >= r.floatVal
      elif l.kind == ckString and r.kind == ckString and
           n.op in ["==", "!="]:
        res = l.strVal == r.strVal
        if n.op == "!=":
          res = not res
      elif l.kind == ckBool and r.kind == ckBool and n.op in ["==", "!="]:
        res = l.boolVal == r.boolVal
        if n.op == "!=":
          res = not res
      else:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "сравнение '" & n.op & "' в const не поддерживается")
      cv.kind = ckBool
      cv.boolVal = res
      cv.typ = s.builtins["bool"]
    of "&", "|", "^", "<<", ">>":
      if l.kind != ckInt or r.kind != ckInt:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "битовая операция '" & n.op & "' в const требует целые значения")
      let ct = commonConstType(l, r)
      if ct != nil and (ct.kind == tyEnum or ct.kind == tyDistinct):
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "битовая операция над " & typeName(ct) & " запрещена")
      if ct != nil and ct.kind == tyIntN and ct.intBits > 64:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "битовые операции над " & typeName(ct) & " не поддерживаются",
             "поддержаны int и intN/uintN до 64 бит")
      if ct != nil and not isBitwiseInteger(ct):
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "битовая операция в const требует int или intN/uintN, получен " &
             typeName(ct))
      var bits: int
      var signed: bool
      constIntBitsSigned(ct, bits, signed)
      var resU: uint64
      case n.op
      of "&":
        resU = cast[uint64](l.intVal) and cast[uint64](r.intVal)
      of "|":
        resU = cast[uint64](l.intVal) or cast[uint64](r.intVal)
      of "^":
        resU = cast[uint64](l.intVal) xor cast[uint64](r.intVal)
      of "<<":
        if r.intVal < 0:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "отрицательное количество сдвига в const",
               "count сдвига должен быть неотрицательным")
        let cnt = cast[uint64](r.intVal) and (if bits >= 64: 63'u64
                                        else: uint64(bits - 1))
        resU = cast[uint64](l.intVal) shl int(cnt)
      else:
        if r.intVal < 0:
          fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
               "отрицательное количество сдвига в const",
               "count сдвига должен быть неотрицательным")
        let cnt = int(cast[uint64](r.intVal) and (if bits >= 64: 63'u64
                                            else: uint64(bits - 1)))
        if signed:
          resU = cast[uint64](arShiftConst(canonConstInt(
                   cast[uint64](l.intVal), bits, true), cnt))
        else:
          resU = (cast[uint64](l.intVal) and (if bits >= 64: high(uint64)
                                        else: (1'u64 shl bits) - 1'u64)) shr cnt
      constIntResult(cv, canonConstInt(resU, bits, signed), ct)
    of "and", "or":
      if l.kind != ckBool or r.kind != ckBool:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "'" & n.op & "' в const требует bool")
      if n.op == "and":
        cv.boolVal = l.boolVal and r.boolVal
      else:
        cv.boolVal = l.boolVal or r.boolVal
      cv.kind = ckBool
      cv.typ = s.builtins["bool"]
    else:
      fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
           "оператор '" & n.op & "' в const не поддерживается")
  of nkCall:
    # Приведение типа в const: `const X: UserId = UserId(5)`.
    if n.callee != nil and n.callee.kind == nkIdent and n.args.len == 1:
      let tsym = s.lookup(n.callee.name)
      if tsym != nil and tsym.kind == skType:
        var inner = ConstValue()
        s.evalConstExpr(n.args[0], inner)
        s.coerceConstValue(inner, tsym.typ, n)
        cv = inner
        return
    fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
         "вызовы процедур в const не поддерживаются",
         "допустимо только приведение типа к скаляру/enum: T(<константа>)")
  else:
    fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
         "значение const должно быть compile-time выражением",
         "допустимы литералы, арифметика/сравнения, другие const и enum")

proc enumOrdinalOf(s: Sema; n: AstNode): int64 =
  var cv = ConstValue()
  s.evalConstExpr(n, cv)
  if cv.kind != ckInt:
    fail("E-ENUM-VALUE", s.curMod.file, n.line, n.col,
         "значение члена enum должно быть целым",
         "например: failed = 5")
  if cv.typ != nil and cv.typ.kind notin {tyInt, tyIntN}:
    fail("E-ENUM-VALUE", s.curMod.file, n.line, n.col,
         "значение члена enum должно быть целым, получен " &
         typeName(cv.typ))
  cv.intVal

proc resolveEnumMembers(s: Sema; n: AstNode) =
  let tsym = s.prog.syms[n.symId]
  let t = tsym.typ
  var seen = initTable[string, bool]()
  var used = initTable[int64, bool]()
  var next: int64 = 0
  for item in n.enumItems:
    if seen.hasKey(item.enumItemName):
      fail("E-DUP-SYMBOL", s.curMod.file, item.line, item.col,
           "повторный член enum: " & item.enumItemName)
    if s.builtins.hasKey(item.enumItemName):
      fail("E-ENUM-NAME", s.curMod.file, item.line, item.col,
           "имя члена enum совпадает со встроенным типом: " &
           item.enumItemName,
           "выберите другое имя")
    if s.curMod.scope.hasOwn(item.enumItemName):
      fail("E-DUP-SYMBOL", s.curMod.file, item.line, item.col,
           "имя уже объявлено в модуле: " & item.enumItemName)
    var v = next
    if item.enumValueNode != nil:
      v = s.enumOrdinalOf(item.enumValueNode)
    if used.hasKey(v):
      fail("E-ENUM-VALUE", s.curMod.file, item.line, item.col,
           "значение " & $v & " уже занято в enum " & n.declName,
           "задайте разные ординалы")
    t.enumItems.add((name: item.enumItemName, value: v))
    let csym = Symbol(kind: skConst, name: item.enumItemName, typ: t,
                      node: item, constKind: ckInt, constInt: v,
                      constUInt: uint64(v),
                      exported: n.exportedDecl or item.enumItemExported,
                      modulePath: s.curMod.path)
    discard s.addSym(csym)
    s.curMod.scope.define(csym)
    if csym.exported:
      s.curMod.addExport(csym)
    item.symId = csym.id
    seen[item.enumItemName] = true
    used[v] = true
    if v == high(int64):
      fail("E-ENUM-VALUE", s.curMod.file, item.line, item.col,
           "ординал enum переполнен")
    next = v + 1

proc coerceConstValue(s: Sema; cv: var ConstValue; target: Type;
                      where: AstNode) =
  if target.kind == tyDistinct:
    s.coerceConstValue(cv, target.elem, where)
    cv.typ = target
    return
  case target.kind
  of tyEnum:
    if cv.kind != ckInt:
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "для enum " & typeName(target) & " нужно целое значение")
    var found = false
    for it in target.enumItems:
      if it.value == cv.intVal:
        found = true
    if not found:
      fail("E-ENUM-VALUE", s.curMod.file, where.line, where.col,
           "значение " & $cv.intVal & " не объявлено в enum " &
           typeName(target),
           "используйте имя члена enum")
    cv.typ = target
  of tyInt, tyIntN, tyChar, tyRune:
    if cv.kind != ckInt:
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "тип " & typeName(target) & " требует целого значения")
    var bits: int
    var signed: bool
    if not intTarget(target, bits, signed):
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "тип " & typeName(target) & " не поддерживается для const")
    if not constFitsInt(cv.intVal, bits, signed):
      fail("E-LITERAL-RANGE", s.curMod.file, where.line, where.col,
           "значение " & $cv.intVal & " не помещается в " & typeName(target))
    cv.typ = target
  of tyBool:
    if cv.kind != ckBool:
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "тип const должен быть bool")
    cv.typ = target
  of tyFloat:
    if cv.kind != ckFloat:
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "тип const должен быть " & typeName(target))
    cv.typ = target
  of tyString:
    if cv.kind != ckString:
      fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
           "тип const должен быть string")
    cv.typ = target
  of tyArray:
    fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
         "const-массив объявляется литералом: const A: array[N, T] = [..]",
         "скалярное const-выражение не присваивается массиву")
  else:
    fail("E-CONST-TYPE", s.curMod.file, where.line, where.col,
         "тип const должен быть скаляром или enum, получен " &
         typeName(target),
         "поддержаны int/intN/char/Rune/bool/float/string/enum/distinct")

proc inferConstType(s: Sema; cv: ConstValue): Type =
  if cv.typ != nil:
    return cv.typ
  case cv.kind
  of ckInt: s.builtins["int"]
  of ckFloat: s.builtins["float64"]
  of ckString: s.builtins["string"]
  of ckBool: s.builtins["bool"]
  of ckArray:
    fail("E-CONST-EXPR", s.curMod.file, 0, 0,
         "const-массив не имеет скалярного типа",
         "объявите его как const A: array[N, T] = [..] или const A = [..]")

proc declareConstDecl(s: Sema; n: AstNode; moduleLevel: bool) =
  if not moduleLevel and n.constExported:
    fail("E-PARSE", s.curMod.file, n.line, n.col,
         "локальную константу нельзя экспортировать")
  let scope = if moduleLevel: s.curMod.scope else: s.scopes[^1]
  if scope.hasOwn(n.varName):
    fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
         "повторное объявление: " & n.varName)
  var expected: Type = nil
  if n.varTypeNode != nil:
    expected = s.typeFromNode(n.varTypeNode)
  if n.init.kind == nkArrayLit:
    # const-массив: элементный анализ литерала; lowering соберёт hiArrayLit
    # из sym.node.init, поэтому ConstValue-значения не нужны.
    var arrType: Type
    if expected != nil:
      if expected.kind != tyArray:
        fail("E-CONST-TYPE", s.curMod.file, n.line, n.col,
             "тип const-массива должен быть array[N, T], получен " &
             typeName(expected))
      if n.init.elems.len != expected.arrayLen:
        fail("E-ARRAY-LEN", s.curMod.file, n.init.line, n.init.col,
             "литерал из " & $n.init.elems.len & " элемент(ов) не совпадает " &
             "с " & typeName(expected))
      for el in n.init.elems:
        let et = s.analExprExpected(el, expected.elem)
        if not sameType(et, expected.elem):
          fail("E-ARRAY-LIT", s.curMod.file, el.line, el.col,
               "элемент типа " & typeName(et) & " не совпадает с " &
               typeName(expected.elem))
      arrType = expected
    else:
      if n.init.elems.len == 0:
        fail("E-ARRAY-LIT", s.curMod.file, n.init.line, n.init.col,
             "пустой литерал массива не поддерживается")
      let elemType = s.analExpr(n.init.elems[0])
      for i in 1 ..< n.init.elems.len:
        let et = s.analExprExpected(n.init.elems[i], elemType)
        if not sameType(et, elemType):
          fail("E-ARRAY-LIT", s.curMod.file, n.init.elems[i].line,
               n.init.elems[i].col,
               "элементы литерала должны быть одного типа: " &
               typeName(elemType) & " и " & typeName(et))
      arrType = s.makeArrayType(elemType, n.init.elems.len, nil, n.init)
    if not s.isConstPattern(n.init):
      fail("E-CONST-EXPR", s.curMod.file, n.init.line, n.init.col,
           "элементы const-массива должны быть compile-time константами",
           "допустимы литералы, другие const и члены enum")
    let asym = Symbol(kind: skConst, name: n.varName, typ: arrType, node: n,
                      constKind: ckArray,
                      exported: moduleLevel and n.constExported,
                      modulePath: s.curMod.path)
    discard s.addSym(asym)
    scope.define(asym)
    if moduleLevel and n.constExported:
      s.curMod.addExport(asym)
    n.symId = asym.id
    n.typ = s.builtins["void"]
    return
  var cv = ConstValue()
  s.evalConstExpr(n.init, cv)
  if expected != nil:
    s.coerceConstValue(cv, expected, n.init)
  cv.typ = s.inferConstType(cv)
  let sym = Symbol(kind: skConst, name: n.varName, typ: cv.typ, node: n,
                   constKind: cv.kind, constInt: cv.intVal,
                   constUInt: cv.uintVal, constFloat: cv.floatVal,
                   constStr: cv.strVal, constBool: cv.boolVal,
                   exported: moduleLevel and n.constExported,
                   modulePath: s.curMod.path)
  discard s.addSym(sym)
  scope.define(sym)
  if moduleLevel and n.constExported:
    s.curMod.addExport(sym)
  n.symId = sym.id
  n.typ = s.builtins["void"]

proc isConstPattern(s: Sema; n: AstNode): bool =
  if n == nil:
    return false
  case n.kind
  of nkIntLit, nkFloatLit, nkStrLit, nkCharLit, nkBoolLit:
    true
  of nkUnary:
    n.op in ["-", "+"] and n.a != nil and
      n.a.kind in {nkIntLit, nkFloatLit}
  of nkIdent:
    n.symId >= 0 and n.symId < s.prog.syms.len and
      s.prog.syms[n.symId].kind == skConst
  of nkField:
    n.symId >= 0 and n.symId < s.prog.syms.len and
      s.prog.syms[n.symId].kind == skConst
  of nkCall:
    n.convTo != nil and n.args.len == 1 and s.isConstPattern(n.args[0])
  of nkArrayLit:
    if n.elems.len == 0:
      return false
    for e in n.elems:
      if not s.isConstPattern(e):
        return false
    true
  else:
    false

proc declareProc(s: Sema; n: AstNode) =
  if s.curMod.scope.hasOwn(n.procName):
    fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
         "повторное объявление: " & n.procName)
  s.validatePragmas(n.procPragmas,
                    @["importc", "dynlib", "cdecl", "stdcall", "header",
                      "propagate", "destructor", "autodestroy",
                      "noautodestroy", "pure", "lockfree", "parallel", "pool",
                      "poolsize"],
                    "процедуры")
  let wantDestructor = hasPragma(n.procPragmas, "destructor")
  let wantPropagate = hasPragma(n.procPragmas, "propagate")
  let wantAuto = hasPragma(n.procPragmas, "autodestroy")
  let noAuto = hasPragma(n.procPragmas, "noautodestroy")
  let wantPure = hasPragma(n.procPragmas, "pure")
  let wantLockfree = hasPragma(n.procPragmas, "lockfree")
  let wantParallel = hasPragma(n.procPragmas, "parallel")
  let wantPool = hasPragma(n.procPragmas, "pool")
  let wantStdcall = hasPragma(n.procPragmas, "stdcall")
  if wantStdcall and hasPragma(n.procPragmas, "cdecl"):
    fail("E-CALLCONV", s.curMod.file, n.line, n.col,
         "{.cdecl.} и {.stdcall.} задают разные соглашения вызова",
         "оставьте одно: {.stdcall.} нужен только для 32-битного Win32 API")
  # {.dynlib: "name".}: значение приходит из лексера уже без кавычек.
  let wantDynlib = hasPragma(n.procPragmas, "dynlib")
  var dynlibName = ""
  if wantDynlib:
    dynlibName = pragmaVal(n.procPragmas, "dynlib")
    if dynlibName.len == 0:
      fail("E-DYNLIB", s.curMod.file, n.line, n.col,
           "прагма {.dynlib.} требует имя библиотеки",
           "укажите имя: {.dynlib: \"mylib\".}")
    if '\0' in dynlibName:
      fail("E-DYNLIB", s.curMod.file, n.line, n.col,
           "имя динамической библиотеки не может содержать NUL",
           "используйте обычное имя файла или путь")
  if s.prog.opts.threads == tmThreads and
     (wantPool or hasPragma(n.procPragmas, "poolsize")):
    fail("E-POOL-THREADS", s.curMod.file, n.line, n.col,
         "{.pool.}/{.poolsize.} — механизм fiber-исполнителя и несовместимы " &
           "с {.threads: threads.}",
         "домены в threads недоступны; синхронизация — core/threads/sync")
  var poolName = ""
  if wantPool:
    poolName = poolPragmaValue(pragmaVal(n.procPragmas, "pool"))
    let problem = poolNameProblem(poolName)
    if problem.len > 0:
      fail("E-POOL", s.curMod.file, n.line, n.col,
           "некорректное имя пула: " & problem,
           "имя задаётся строкой: {.pool: \"db\".}")
  if hasPragma(n.procPragmas, "poolsize"):
    fail("E-POOL", s.curMod.file, n.line, n.col,
         "{.poolsize.} задаётся у объявления модуля, а не у процедуры",
         "объявите размер рядом с прагмой модуля: {.pool: \"db\", poolsize: 2.}")
  if wantPool and wantDestructor:
    fail("E-POOL", s.curMod.file, n.line, n.col,
         "деструктор не может принадлежать пулу",
         "деструктор исполняется там, где умирает значение, а не в домене")
  if wantPure and wantLockfree:
    fail("E-PURE", s.curMod.file, n.line, n.col,
         "{.pure.} и {.lockfree.} несовместимы на одной процедуре",
         "выберите одно: проверяемую чистоту или доверенный lockfree")
  if wantPure and wantParallel:
    fail("E-PARALLEL", s.curMod.file, n.line, n.col,
         "{.pure.} и {.parallel.} несовместимы на одной процедуре",
         "{.pure.} уже означает параллельность; уберите {.parallel.}")
  if wantAuto and noAuto:
    fail("E-AUTODESTROY", s.curMod.file, n.line, n.col,
         "{.autodestroy.} и {.noautodestroy.} несовместимы",
         "оставьте одну из прагм")
  # {.autodestroy.} на процедуре сильнее политики модуля;
  # {.noautodestroy.} снимает политику модуля для этой процедуры.
  let autoDestroy = if wantAuto: true
                    elif noAuto: false
                    else: s.curMod.autodestroy
  if n.genericParams.len > 0:
    if pragmaVal(n.procPragmas, "importc").len > 0 or wantDynlib:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-процедура не может быть внешней ({.importc.}/{.dynlib.})")
    if wantStdcall:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-процедура не может быть {.stdcall.}",
           "у generic нет стабильного C-символа: соглашение задаётся у " &
             "нешаблонной процедуры-обёртки")
    if n.body == nil:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "generic-процедура должна иметь тело")
    let ptype = newType(tyProc)
    let sym = Symbol(kind: skProc, name: n.procName, typ: ptype, node: n,
                     exported: n.exportedProc, modulePath: s.curMod.path,
                     isGeneric: true, genericParams: n.genericParams,
                     propagate: wantPropagate, autoDestroy: autoDestroy,
                     isPure: wantPure, isLockfreeTrusted: wantLockfree,
                     wantsParallel: wantParallel, poolName: poolName)
    for p in n.params:
      sym.paramNames.add p.paramName
      sym.paramVars.add p.paramVar
    discard s.addSym(sym)
    n.symId = sym.id
    s.curMod.scope.define(sym)
    if n.exportedProc:
      s.curMod.addExport(sym)
    return
  var params: seq[Type]
  var pnames: seq[string]
  var pvars: seq[bool]
  for p in n.params:
    let pt = s.typeFromNode(p.paramTypeNode)
    params.add pt
    pnames.add p.paramName
    pvars.add p.paramVar
  let ret = s.typeFromNode(n.retTypeNode)
  let ptype = newType(tyProc)
  ptype.params = params
  ptype.paramVars = pvars
  ptype.ret = ret
  discard s.registerProcType(ptype)

  let importName = pragmaVal(n.procPragmas, "importc")
  let isExternal = importName.len > 0 or wantDynlib
  # Для {.dynlib.} importc задаёт имя символа, а C-имя обёртки всегда
  # генерируется: так поддерживаются символы, недопустимые как C-идентификатор.
  var dynlibSymbol = ""
  if wantDynlib:
    dynlibSymbol = if importName.len > 0: importName else: n.procName
    if '\0' in dynlibSymbol:
      fail("E-DYNLIB", s.curMod.file, n.line, n.col,
           "имя символа динамической библиотеки не может содержать NUL",
           "используйте обычное имя символа")
  if isExternal and wantPropagate:
    fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
         "{.propagate.} несовместима с внешней процедурой " &
           "({.importc.}/{.dynlib.})")
  if isExternal and n.body != nil:
    fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
         "внешняя процедура ({.importc.}/{.dynlib.}) не может иметь тело")
  if isExternal and wantAuto:
    fail("E-AUTODESTROY", s.curMod.file, n.line, n.col,
         "{.autodestroy.} несовместима с внешней процедурой",
         "у внешней процедуры нет тела и нет локальных значений")
  if isExternal and wantPure:
    fail("E-PURE", s.curMod.file, n.line, n.col,
         "{.pure.} несовместима с внешней процедурой",
         "чистоту внешней функции компилятор проверить не может")
  if isExternal and wantPool:
    fail("E-POOL", s.curMod.file, n.line, n.col,
         "{.pool.} несовместима с внешней процедурой",
         "домен определяет маршрут задачи, а у внешней функции нет тела-задачи")
  if isExternal and wantLockfree:
    # Доверенный FFI допустим: автор обещает, что функция потокобезопасна.
    discard
  if not isExternal and n.body == nil:
    fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
         "процедура без тела требует {.importc.} или {.dynlib.}",
         "импорт C-функции: {.importc: \"name\", cdecl.}; " &
           "динамическая библиотека: {.dynlib: \"name\".}")

  let sym = Symbol(kind: skProc, name: n.procName, typ: ptype, node: n,
                   exported: n.exportedProc, external: isExternal,
                   modulePath: s.curMod.path,
                   cname: (if wantDynlib: procCName(s.curMod, n.procName)
                           elif isExternal: importName
                           else: procCName(s.curMod, n.procName)),
                   dynamic: wantDynlib,
                   dynlibName: dynlibName,
                   dynlibSymbol: dynlibSymbol,
                   stdcall: wantStdcall,
                   propagate: wantPropagate,
                   destructor: wantDestructor,
                   autoDestroy: autoDestroy,
                   isPure: wantPure,
                   isLockfreeTrusted: wantLockfree,
                     wantsParallel: wantParallel,
                     poolName: poolName)
  sym.paramNames = pnames
  sym.paramVars = pvars
  sym.typeEnv = initTable[string, Type]()
  discard s.addSym(sym)
  n.symId = sym.id
  s.curMod.scope.define(sym)
  if n.exportedProc:
    s.curMod.addExport(sym)
  s.prog.procs.add sym
  s.curMod.addHeader(pragmaVal(n.procPragmas, "header"))

  var seen = initTable[string, bool]()
  for p in n.params:
    if seen.hasKey(p.paramName):
      fail("E-DUP-SYMBOL", s.curMod.file, p.line, p.col,
           "повторяющийся параметр: " & p.paramName)
    seen[p.paramName] = true
    let psym = Symbol(kind: skParam, name: p.paramName,
                      typ: s.typeFromNode(p.paramTypeNode), node: p,
                      byRef: p.paramVar)
    discard s.addSym(psym)
    p.symId = psym.id
    sym.paramSyms.add psym

  if wantDestructor:
    if n.genericParams.len > 0:
      fail("E-DESTRUCTOR", s.curMod.file, n.line, n.col,
           "destructor не может быть generic")
    if ptype.params.len == 0 or not pvars[0]:
      fail("E-DESTRUCTOR", s.curMod.file, n.line, n.col,
           "destructor требует var-параметр типа object")
    let dt = ptype.params[0]
    if dt.kind != tyObject:
      fail("E-DESTRUCTOR", s.curMod.file, n.line, n.col,
           "destructor требует var-параметр типа object")
    if dt.destructorCName.len > 0:
      fail("E-DESTRUCTOR", s.curMod.file, n.line, n.col,
           "у типа " & typeName(dt) & " уже есть destructor")
    dt.destructorCName = sym.cname

proc instantiateProc(s: Sema; tmpl: Symbol; args: seq[Type];
                     bindings: Table[string, Type];
                     callNode: AstNode): Symbol =
  if not tmpl.isGeneric:
    fail("E-GENERIC-NOT-GENERIC", s.curMod.file, callNode.line,
         callNode.col, "'" & tmpl.name & "' не является generic-процедурой")
  if args.len != tmpl.genericParams.len:
    fail("E-GENERIC-ARG-COUNT", s.curMod.file, callNode.line,
         callNode.col, "generic-процедура '" & tmpl.name & "' ожидает " &
         $tmpl.genericParams.len & " аргумент(ов) типа")
  if s.monoDepth + 1 > 64:
    fail("E-MONO-DEPTH", s.curMod.file, callNode.line, callNode.col,
         "превышена глубина мономорфизации (64) для '" & tmpl.name & "'")
  let key = $tmpl.id & "|" & typeArgsKey(args)
  if s.procCache.hasKey(key):
    return s.procCache[key]
  let owner = s.findModule(tmpl.modulePath)
  if owner == nil:
    fail("E-INTERNAL", s.curMod.file, callNode.line, callNode.col,
         "модуль шаблона не найден: " & tmpl.modulePath)
  let clone = cloneAst(tmpl.node)
  let oldMod = s.curMod
  let oldEnv = s.typeEnv
  s.curMod = owner
  s.typeEnv = bindings
  let ptype = newType(tyProc)
  for p in clone.params:
    ptype.params.add s.typeFromNode(p.paramTypeNode)
  ptype.ret = s.typeFromNode(clone.retTypeNode)
  let inst = Symbol(kind: skProc, name: tmpl.name,
                    cname: procCName(owner, tmpl.name) & "_g_" &
                           cSanitize(typeArgsKey(args)),
                    typ: ptype, node: clone, exported: false,
                    modulePath: tmpl.modulePath,
                    paramNames: tmpl.paramNames, paramVars: tmpl.paramVars,
                    templateId: tmpl.id, typeArgs: args,
                    monoDepth: s.monoDepth + 1, typeEnv: bindings,
                    propagate: tmpl.propagate,
                    autoDestroy: tmpl.autoDestroy,
                    isPure: tmpl.isPure,
                    isLockfreeTrusted: tmpl.isLockfreeTrusted,
                     wantsParallel: tmpl.wantsParallel,
                     poolName: tmpl.poolName)
  discard s.addSym(inst)
  for i, p in clone.params:
    let psym = Symbol(kind: skParam, name: p.paramName,
                      typ: ptype.params[i], node: p,
                      byRef: p.paramVar)
    discard s.addSym(psym)
    p.symId = psym.id
    inst.paramSyms.add psym
  s.curMod = oldMod
  s.typeEnv = oldEnv
  s.procCache[key] = inst
  s.prog.procs.add inst
  s.pending.add inst
  inst

proc moduleTarget(s: Sema; n: AstNode): ModuleInfo =
  ## Модуль, если n — цепочка пространств имён. nil, если первый сегмент —
  ## обычное значение (тогда это поле объекта/UFCS).
  let text = qualifiedText(n)
  if text.len == 0:
    return nil
  let parts = text.split('.')
  var sym = s.lookup(parts[0])
  if sym == nil or sym.kind != skModule or sym.targetModule == nil:
    return nil
  var m = sym.targetModule
  for i in 1 ..< parts.len:
    if m == nil:
      return nil
    if m.exports.hasKey(parts[i]):
      sym = m.exports[parts[i]]
    elif m.scope != nil and m.scope.hasOwn(parts[i]):
      fail("E-PRIVATE", s.curMod.file, n.line, n.col,
           "модуль '" & m.path & "' не экспортирует '" & parts[i] & "'",
           "экспорт помечается '*' или export в модуле библиотеки")
    else:
      fail("E-UNDEF", s.curMod.file, n.line, n.col,
           "модуль '" & m.path & "' не содержит '" & parts[i] & "'")
    if sym.kind != skModule or sym.targetModule == nil:
      # Это значение/тип из пространства имён (`a.CONST.field`): пусть
      # обычная ветка поля сама разберёт объект.
      return nil
    m = sym.targetModule
  m

proc requireMember(s: Sema; m: ModuleInfo; name: string; where: AstNode): Symbol =
  if m.exports.hasKey(name):
    return m.exports[name]
  if m.scope != nil and m.scope.hasOwn(name):
    fail("E-PRIVATE", s.curMod.file, where.line, where.col,
         "модуль '" & m.path & "' не экспортирует '" & name & "'",
         "экспорт помечается '*' или export в модуле библиотеки")
  fail("E-UNDEF", s.curMod.file, where.line, where.col,
       "модуль '" & m.path & "' не экспортирует '" & name & "'")

proc exportConflict(m: ModuleInfo; name: string; sym: Symbol; where: AstNode) =
  if m.exports.hasKey(name) and m.exports[name].id != sym.id:
    fail("E-DUP-SYMBOL", m.file, where.line, where.col,
         "имя '" & name & "' уже экспортируется другим символом",
         "переименуйте при импорте (from ... import X as Y) или уберите export")

proc applyExport(s: Sema; m: ModuleInfo; n: AstNode) =
  if n.exportPath.len > 0:
    let child = m.imported.getOrDefault(n.exportPath)
    if child == nil:
      fail("E-EXPORT-NOT-IMPORTED", m.file, n.line, n.col,
           "export from " & n.exportPath & ": модуль не импортирован",
           "сначала добавьте import " & n.exportPath)
    var names: seq[string]
    for name in child.exports.keys:
      names.add name
    names.sort()
    for name in names:
      let sym = child.exports[name]
      exportConflict(m, name, sym, n)
      if m.scope.hasOwn(name):
        let local = m.scope.lookup(name)
        if local != nil and local.id != sym.id:
          fail("E-DUP-SYMBOL", m.file, n.line, n.col,
               "export from " & n.exportPath & " конфликтует с локальным именем '" &
                 name & "'",
               "переименуйте локальный символ или импортируйте с alias")
      m.addExportAs(name, sym)
      if sym.kind != skModule:
        sym.exported = true
    return
  for name in n.exportNames:
    let sym = m.scope.lookup(name)
    if sym == nil:
      fail("E-EXPORT-UNDEF", m.file, n.line, n.col,
           "export " & name & ": имя не найдено в модуле",
           "экспортировать можно локальное имя или импортированный символ")
    exportConflict(m, name, sym, n)
    m.addExportAs(name, sym)
    if sym.kind != skModule:
      sym.exported = true
    # Публикация enum-типа без его членов делает тип бесполезным.
    if sym.kind == skType and sym.typ != nil and sym.typ.kind == tyEnum:
      for item in sym.typ.enumItems:
        let isym = m.scope.lookup(item.name)
        if isym == nil:
          continue
        exportConflict(m, item.name, isym, n)
        m.addExportAs(item.name, isym)
        isym.exported = true

proc setupModule(s: Sema; m: ModuleInfo) =
  s.curMod = m
  m.scope = newScope(nil)
  for imp in m.importNodes:
    let child = m.imported[imp.modulePath]
    if imp.moduleAlias.len > 0:
      if m.scope.hasOwn(imp.moduleAlias):
        let prev = m.scope.lookup(imp.moduleAlias)
        if prev != nil and prev.kind == skModule and prev.targetModule == child:
          continue
        fail("E-DUP-SYMBOL", m.file, imp.line, imp.col,
             "алиас модуля '" & imp.moduleAlias & "' уже занят",
             "выберите другое имя после as")
      let msym = Symbol(kind: skModule, name: imp.moduleAlias,
                        modulePath: child.path, targetModule: child)
      discard s.addSym(msym)
      m.scope.defineAs(imp.moduleAlias, msym)
    elif imp.importAll:
      var names: seq[string]
      for name in child.exports.keys:
        names.add name
      names.sort()
      for name in names:
        let sym = child.exports[name]
        if m.scope.hasOwn(name):
          let prev = m.scope.lookup(name)
          if prev != nil and prev.id == sym.id:
            continue
          fail("E-DUP-SYMBOL", m.file, imp.line, imp.col,
               "имя '" & name & "' уже импортировано или объявлено",
               "import " & imp.modulePath & " вносит все экспорты; " &
               "для двух библиотек используйте import ... as alias и alias." &
               name)
        m.scope.defineAs(name, sym)
    else:
      for i, name in imp.names:
        let localName =
          if i < imp.nameAliases.len and imp.nameAliases[i].len > 0:
            imp.nameAliases[i]
          else:
            name
        if child.exports.hasKey(name):
          let sym = child.exports[name]
          if m.scope.hasOwn(localName):
            let prev = m.scope.lookup(localName)
            if prev != nil and prev.id == sym.id:
              continue
            fail("E-DUP-SYMBOL", m.file, imp.line, imp.col,
                 "имя '" & localName & "' уже импортировано или объявлено",
                 "выберите другой алиас: from ... import " & name & " as ...")
          m.scope.defineAs(localName, sym)
        elif child.scope != nil and child.scope.hasOwn(name):
          fail("E-PRIVATE", m.file, imp.line, imp.col,
               "имя '" & name & "' не экспортируется модулем " & imp.modulePath,
               "экспорт помечается '*' в объявлении")
        else:
          fail("E-UNDEF", m.file, imp.line, imp.col,
               "модуль '" & imp.modulePath & "' не экспортирует '" & name & "'")
  for stmt in m.ast.stmts:
    if stmt.kind == nkTypeDecl:
      s.declareTypeShell(stmt)
  # enum-члены и const — в порядке исходника: const может ссылаться на ранее
  # объявленный enum, а явное значение члена — на ранее объявленный const.
  for stmt in m.ast.stmts:
    if stmt.kind == nkTypeDecl and stmt.declEnum:
      s.resolveEnumMembers(stmt)
    elif stmt.kind == nkConst:
      s.declareConstDecl(stmt, true)
  for stmt in m.ast.stmts:
    if stmt.kind == nkTypeDecl:
      s.resolveTypeFields(stmt)
  for stmt in m.ast.stmts:
    if stmt.kind == nkProcDecl:
      s.declareProc(stmt)
  # Экспорты обрабатываются после объявлений: export может ссылаться на
  # процедуру/тип/константу, объявленную ниже по файлу.
  for stmt in m.ast.stmts:
    if stmt.kind == nkExport:
      s.applyExport(m, stmt)

proc addressable(n: AstNode): bool =
  if n.isNil:
    return false
  case n.kind
  of nkIdent: true
  of nkField: not n.qualified and addressable(n.obj)
  of nkIndex: addressable(n.indexObj)
  of nkDeref: true
  else: false

proc lvalueRoot(n: AstNode): AstNode =
  var cur = n
  while cur != nil and
        (cur.kind == nkField or cur.kind == nkDeref or cur.kind == nkIndex):
    if cur.kind == nkField:
      if cur.qualified:
        return nil
      cur = cur.obj
    elif cur.kind == nkIndex:
      cur = cur.indexObj
    else:
      cur = cur.derefObj
  if cur != nil and cur.kind == nkIdent:
    return cur
  nil

proc isMutableLvalue(s: Sema; n: AstNode): bool =
  if n.isNil:
    return false
  case n.kind
  of nkIdent:
    if n.symId < 0 or n.symId >= s.prog.syms.len:
      return false
    let sym = s.prog.syms[n.symId]
    sym.kind == skVar or (sym.kind == skParam and sym.byRef)
  of nkField:
    if n.obj.typ != nil and n.obj.typ.kind == tyPtr:
      true
    else:
      s.isMutableLvalue(n.obj)
  of nkIndex:
    s.isMutableLvalue(n.indexObj)
  of nkDeref:
    true
  else:
    false

proc sameOrCoerce(a, b: Type): bool =
  if sameType(a, b):
    return true
  if b.kind == tyString and a.kind == tyString:
    return true
  # Безопасный upcast T* -> void* в аргументах вызова (FFI/router context).
  # Обратное преобразование остаётся явным ptrCast[T](pointer).
  if b.kind == tyPointer and a.kind == tyPtr:
    return true
  false

proc optionElemOf(t: Type): Type =
  if t != nil and t.kind == tyObject and t.name.startsWith("Option["):
    let hi = fieldIndex(t, "has")
    let vi = fieldIndex(t, "value")
    if hi >= 0 and vi >= 0 and t.fields[hi].typ.kind == tyBool:
      return t.fields[vi].typ
  nil

proc collectionInfo(s: Sema; t: Type):
    tuple[kind: ForKind, elem: Type] =
  result = (fkIterator, nil)
  if t == nil:
    return
  if t.kind == tyString:
    return (fkString, s.builtins["char"])
  if t.kind == tyArray:
    return (fkArray, t.elem)
  if t.kind != tyObject:
    return
  let own = t.ownerModule
  if t.name.startsWith("Seq[") and own.endsWith("core/seq"):
    if t.typeArgs.len != 1:
      fail("E-FOR-COLLECTION", s.curMod.file, 0, 0,
           "seq без аргумента типа")
    return (fkSeq, t.typeArgs[0])
  if t.name.startsWith("Slice[") and own.endsWith("core/slice"):
    if t.typeArgs.len != 1:
      fail("E-FOR-COLLECTION", s.curMod.file, 0, 0,
           "Slice без аргумента типа")
    return (fkSlice, t.typeArgs[0])
  if t.name == "Buffer" and own.endsWith("core/slice"):
    return (fkBuffer, s.builtins["char"])
  result = (fkIterator, nil)

proc iteratorNext(s: Sema; itType: Type; n: AstNode):
    tuple[nextSym: Symbol, elem: Type] =
  let cs = s.lookup("Iterator")
  if cs == nil or cs.kind != skConcept:
    fail("E-CONCEPT-MISSING", s.curMod.file, n.line, n.col,
         "для for нужен концепт Iterator",
         "import core/iter")
  if cs.genericParams.len != 1:
    fail("E-CONCEPT-ARGS", s.curMod.file, n.line, n.col,
         "Iterator должен иметь один generic-параметр")
  if cs.conceptReqs.len == 0:
    fail("E-CONCEPT-REQ", s.curMod.file, n.line, n.col,
         "Iterator не содержит требований")
  var req: AstNode = nil
  for r in cs.conceptReqs:
    if r.kind == nkConceptReq and r.reqName == "next":
      req = r
      break
  if req == nil:
    fail("E-CONCEPT-REQ", s.curMod.file, n.line, n.col,
         "Iterator не требует next")
  if req.reqRet.kind != nkTypeApply or req.reqRet.appliedName != "Option":
    fail("E-CONCEPT-REQ", s.curMod.file, req.line, req.col,
         "next в Iterator должен возвращать Option[T]")
  let sym = s.lookup("next")
  if sym == nil or sym.kind != skProc:
    fail("E-CONCEPT-METHOD", s.curMod.file, n.line, n.col,
         "у типа " & typeName(itType) & " нет метода next")
  if sym.isGeneric:
    fail("E-CONCEPT-METHOD", s.curMod.file, n.line, n.col,
         "generic next в концепте не поддерживается")
  if sym.typ.params.len != 1 or
     not sameType(sym.typ.params[0], itType):
    fail("E-CONCEPT-METHOD", s.curMod.file, n.line, n.col,
         "next не принимает " & typeName(itType))
  let elem = optionElemOf(sym.typ.ret)
  if elem == nil:
    fail("E-CONCEPT-RET", s.curMod.file, n.line, n.col,
         "next должен возвращать Option[T], получен " &
         typeName(sym.typ.ret))
  (sym, elem)

proc analExprRaw(s: Sema; n: AstNode): Type
proc analStmt(s: Sema; n: AstNode)
proc analTryBlock(s: Sema; n: AstNode): Type
proc analCatch(s: Sema; n: AstNode): Type

proc astHasParam(n: AstNode; params: seq[string]): bool =
  if n.isNil:
    return false
  case n.kind
  of nkTypeName:
    n.typeName in params
  of nkTypeApply:
    if n.appliedName in params:
      true
    else:
      for a in n.appliedArgs:
        if astHasParam(a, params):
          return true
      false
  of nkPtrType, nkResultType:
    astHasParam(n.elemType, params)
  of nkArrayType:
    astHasParam(n.elemType, params)
  else:
    false

proc matchTypeNode(s: Sema; ast: AstNode; arg: Type; params: seq[string];
                   bindings: var Table[string, Type]): bool =
  if ast.isNil or arg.isNil:
    return false
  case ast.kind
  of nkTypeName:
    if ast.typeName in params:
      if bindings.hasKey(ast.typeName):
        return sameType(bindings[ast.typeName], arg)
      bindings[ast.typeName] = arg
      true
    else:
      sameType(s.typeFromNode(ast), arg)
  of nkPtrType:
    arg.kind == tyPtr and
      s.matchTypeNode(ast.elemType, arg.elem, params, bindings)
  of nkResultType:
    arg.kind == tyResult and
      s.matchTypeNode(ast.elemType, arg.elem, params, bindings)
  of nkArrayType:
    arg.kind == tyArray and
      s.matchTypeNode(ast.elemType, arg.elem, params, bindings)
  of nkTypeApply:
    if astHasParam(ast, params):
      let sym = s.curMod.scope.lookup(ast.appliedName)
      if sym == nil or sym.kind != skType or not sym.typ.isGeneric:
        return false
      if arg.kind != tyObject or arg.templateId != sym.id or
         arg.typeArgs.len != ast.appliedArgs.len:
        return false
      for i in 0 ..< ast.appliedArgs.len:
        if not s.matchTypeNode(ast.appliedArgs[i], arg.typeArgs[i],
                               params, bindings):
          return false
      true
    else:
      sameType(s.typeFromNode(ast), arg)
  else:
    false

proc typeNodeWithBindings(s: Sema; n: AstNode;
                          bindings: Table[string, Type]): Type =
  ## Ожидаемый тип аргумента по AST-типу параметра, если он уже выводим:
  ## `T` после привязки, `ptr T`; generic-применения — nil (вывод продолжится
  ## по фактическому типу аргумента).
  if n == nil:
    return nil
  case n.kind
  of nkTypeName:
    if bindings.hasKey(n.typeName):
      return bindings[n.typeName]
    if s.typeEnv.hasKey(n.typeName):
      return s.typeEnv[n.typeName]
    if s.builtins.hasKey(n.typeName):
      return s.builtins[n.typeName]
    let sym = s.lookup(n.typeName)
    if sym != nil and sym.kind == skType and not sym.typ.isGeneric:
      return sym.typ
    nil
  of nkPtrType:
    let inner = s.typeNodeWithBindings(n.elemType, bindings)
    if inner == nil:
      return nil
    let p = newType(tyPtr)
    p.elem = inner
    p
  else:
    nil

proc inferBindings(s: Sema; tmpl: Symbol; args: seq[AstNode];
                   explicit: seq[AstNode];
                   callNode: AstNode): Table[string, Type] =
  result = initTable[string, Type]()
  if explicit.len > 0:
    if explicit.len != tmpl.genericParams.len:
      fail("E-GENERIC-ARG-COUNT", s.curMod.file, callNode.line,
           callNode.col, "generic-процедура '" & tmpl.name & "' ожидает " &
           $tmpl.genericParams.len & " аргумент(ов) типа, получено " &
           $explicit.len)
    for i, p in tmpl.genericParams:
      result[p] = s.typeFromNode(explicit[i])
    return
  if args.len != tmpl.node.params.len:
    fail("E-ARG-COUNT", s.curMod.file, callNode.line, callNode.col,
         "процедура '" & tmpl.name & "' ожидает " &
         $tmpl.node.params.len & " аргументов, а получила " & $args.len)
  for i, a in args:
    let pNode = tmpl.node.params[i].paramTypeNode
    let expected = s.typeNodeWithBindings(pNode, result)
    let at =
      if expected != nil: s.analExprExpected(a, expected)
      else: s.analExpr(a)
    if not s.matchTypeNode(pNode, at, tmpl.genericParams, result):
      let e = newDiag("E-TYPE", s.curMod.file, a.line, a.col,
           "аргумент " & $(i + 1) & " для '" & tmpl.name &
           "': не удалось сопоставить " & typeName(at) & " с параметром")
      if not s.collectDiag(ckArgType, e):
        raiseDiag(e)
  var missing: seq[string]
  for p in tmpl.genericParams:
    if not result.hasKey(p):
      missing.add p
  if missing.len > 0:
    fail("E-GENERIC-CANNOT-INFER", s.curMod.file, callNode.line,
         callNode.col, "не удалось вывести параметры типа: " &
         missing.join(", "),
         "укажите их явно: " & tmpl.name & "[" & missing.join(", ") & "]")

proc inferCtorBindings(s: Sema; tmpl: Symbol; args: seq[AstNode];
                       callNode: AstNode): Table[string, Type] =
  result = initTable[string, Type]()
  var seen = initTable[string, bool]()
  for a in args:
    if a.kind != nkNamedField:
      fail("E-UNSUPPORTED", s.curMod.file, a.line, a.col,
           "generic-конструктор принимает только поля 'field: value'")
    if seen.hasKey(a.namedName):
      fail("E-DUP-FIELD", s.curMod.file, a.line, a.col,
           "поле " & a.namedName & " задано дважды")
    seen[a.namedName] = true
    var fieldNode: AstNode = nil
    for fn in tmpl.node.typeFields:
      if fn.declFieldName == a.namedName:
        fieldNode = fn
        break
    if fieldNode == nil:
      fail("E-FIELD", s.curMod.file, a.line, a.col,
           "у типа " & tmpl.name & " нет поля " & a.namedName)
    let vt = s.analExpr(a.namedValue)
    if not s.matchTypeNode(fieldNode.declFieldType, vt, tmpl.genericParams,
                           result):
      fail("E-TYPE", s.curMod.file, a.namedValue.line,
           a.namedValue.col, "поле " & a.namedName &
           ": не удалось сопоставить " & typeName(vt) & " с параметром")
  var missing: seq[string]
  for p in tmpl.genericParams:
    if not result.hasKey(p):
      missing.add p
  if missing.len > 0:
    fail("E-GENERIC-CANNOT-INFER", s.curMod.file, callNode.line,
         callNode.col, "не удалось вывести параметры типа: " &
         missing.join(", "),
         "укажите их явно: " & tmpl.name & "[...]")

proc checkCall(s: Sema; sym: Symbol; args: seq[AstNode]; n: AstNode) =
  let ptype = sym.typ
  if args.len != ptype.params.len:
    fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
         "процедура '" & sym.name & "' ожидает " & $ptype.params.len &
         " аргументов, а получила " & $args.len)
  for i in 0 ..< args.len:
    let at = s.analExprExpected(args[i], ptype.params[i])
    var ok = sameOrCoerce(at, ptype.params[i])
    if sym.paramVars.len > i and sym.paramVars[i]:
      # var-параметр требует точный тип: ptr T -> pointer upcast здесь
      # сломал бы C-тип T**/void**.
      ok = sameType(at, ptype.params[i])
    if not ok:
      let e = newDiag("E-TYPE", s.curMod.file, args[i].line, args[i].col,
           "аргумент " & $(i + 1) & " для '" & sym.name & "': ожидался " &
           typeName(ptype.params[i]) & ", получен " & typeName(at))
      if not s.collectDiag(ckArgType, e):
        raiseDiag(e)
    if sym.paramVars.len > i and sym.paramVars[i] and
       not s.isMutableLvalue(args[i]):
      let r = lvalueRoot(args[i])
      var code = "E-NOT-ADDRESSABLE"
      var msg = "var-параметр требует изменяемое адресуемое выражение"
      if r != nil and r.symId >= 0 and r.symId < s.prog.syms.len:
        let rs = s.prog.syms[r.symId]
        if rs.kind == skLet or (rs.kind == skParam and not rs.byRef):
          code = "E-IMMUTABLE"
          msg = "нельзя передать неизменяемое значение в var-параметр"
      let e = newDiag(code, s.curMod.file, args[i].line, args[i].col, msg)
      if not s.collectDiag(ckArgType, e):
        raiseDiag(e)

proc checkIndirectCall(s: Sema; ft: Type; args: seq[AstNode];
                       n: AstNode) =
  if args.len != ft.params.len:
    fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
         "indirect call ожидает " & $ft.params.len &
         " аргумент(ов), получено " & $args.len)
  for i, a in args:
    let at = s.analExprExpected(a, ft.params[i])
    if not sameType(at, ft.params[i]):
      let e = newDiag("E-TYPE", s.curMod.file, a.line, a.col,
           "indirect call: ожидался " & typeName(ft.params[i]) &
           ", получен " & typeName(at))
      if not s.collectDiag(ckArgType, e):
        raiseDiag(e)
    if i < ft.paramVars.len and ft.paramVars[i] and
       not s.isMutableLvalue(a):
      let e = newDiag("E-NOT-ADDRESSABLE", s.curMod.file, a.line, a.col,
           "нельзя передать неизменяемое значение в var-параметр")
      if not s.collectDiag(ckArgType, e):
        raiseDiag(e)
  n.symId = -1
  n.typ = ft.ret

proc typeNodeAsExpr(s: Sema; n: AstNode): AstNode =
  ## Типовой узел в позиции выражения: `f[i](...)` парсер принял за
  ## generic-вызов, но `f` — значение, значит `[i]` это индекс.
  case n.kind
  of nkTypeName:
    result = newNode(nkIdent, n.line, n.col)
    result.name = n.typeName
  else:
    fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
         "сложное выражение в индексе не поддерживается",
         "сохраните индекс в переменной: f[idx](...)")

proc analCall(s: Sema; n: AstNode): Type =
  if n.callee.kind == nkField:
    let qm = s.moduleTarget(n.callee.obj)
    if qm != nil:
      let sym = s.requireMember(qm, n.callee.fieldName, n.callee)
      if sym.kind notin {skProc, skType}:
        fail("E-TYPE", s.curMod.file, n.callee.line, n.callee.col,
             "'" & qualifiedText(n.callee) & "' не является процедурой или типом")
      # Дальше работает обычная ветка прямого вызова: она уже умеет
      # generic-процедуры, конструкторы и приведения типов. Достаточно
      # заменить callee на nkIdent с квалифицированным именем.
      var ident = newNode(nkIdent, n.callee.line, n.callee.col)
      ident.name = qualifiedText(n.callee)
      ident.symId = sym.id
      ident.typ = sym.typ
      ident.qualified = true
      n.callee = ident
  if n.callee.kind == nkIdent:
    let maybe = s.lookup(n.callee.name)
    if maybe != nil and maybe.kind in {skVar, skLet, skParam, skConst} and
       n.genericArgs.len == 1:
      # `f[i](...)`: callee — значение, а не generic-процедура.
      let ix = newNode(nkIndex, n.callee.line, n.callee.col)
      ix.indexObj = n.callee
      ix.indexExpr = s.typeNodeAsExpr(n.genericArgs[0])
      n.callee = ix
      n.genericArgs = @[]
      let ft = s.analExpr(n.callee)
      if ft.kind != tyProc:
        fail("E-TYPE", s.curMod.file, n.callee.line, n.callee.col,
             "вызов f[i](...) требует proc-значение, получен " & typeName(ft))
      s.checkIndirectCall(ft, n.args, n)
      return n.typ
    if maybe != nil and maybe.kind in {skVar, skLet, skParam} and
       maybe.typ.kind == tyProc:
      n.callee.symId = maybe.id
      n.callee.typ = maybe.typ
      s.checkIndirectCall(maybe.typ, n.args, n)
      return n.typ
  elif n.callee.kind == nkField:
    let ot = s.analExpr(n.callee.obj)
    if ot.kind == tyObject:
      let fi = fieldIndex(ot, n.callee.fieldName)
      if fi >= 0 and ot.fields[fi].typ.kind == tyProc:
        n.callee.typ = ot.fields[fi].typ
        s.checkIndirectCall(ot.fields[fi].typ, n.args, n)
        return n.typ
    elif ot.kind == tyPtr and ot.elem != nil and ot.elem.kind == tyObject and
         not ot.elem.opaque:
      # Поле-proc у ptr-объекта: vt.op(args) — косвенный вызов (vtable).
      let fi = fieldIndex(ot.elem, n.callee.fieldName)
      if fi >= 0 and ot.elem.fields[fi].typ.kind == tyProc:
        let fld = ot.elem.fields[fi]
        if not s.fieldVisible(ot.elem, fld):
          fail("E-PRIVATE", s.curMod.file, n.callee.line, n.callee.col,
               "поле " & n.callee.fieldName & " не экспортируется")
        n.callee.typ = fld.typ
        s.checkIndirectCall(fld.typ, n.args, n)
        return n.typ
  elif n.callee.kind != nkIdent:
    let ft = s.analExpr(n.callee)
    if ft.kind == tyProc:
      s.checkIndirectCall(ft, n.args, n)
      return n.typ
  if n.callee.kind == nkField:
    let fld = n.callee
    let objType = s.analExpr(fld.obj)
    if isAllocatorType(objType) and fld.fieldName in ["create", "free"]:
      if fld.fieldName == "create":
        if n.args.len notin {1, 2}:
          fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
               "create ожидает 'create(T)' или 'create(T, value)'")
        if n.args[0].kind notin
           {nkIdent, nkTypeApply, nkIndex, nkArrayType}:
          fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
               "create: первым аргументом должно быть имя типа")
        let t = s.typeFromName(n.args[0], "create")
        if t.kind != tyObject or t.opaque:
          fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
               "create поддерживает только object с полями",
               "примитивы и импортированные opaque-типы — позже")
        var valueNode: AstNode = nil
        if n.args.len == 2:
          valueNode = n.args[1]
          let vt = s.analExpr(valueNode)
          if not sameType(vt, t):
            fail("E-TYPE", s.curMod.file, valueNode.line, valueNode.col,
                 "create(" & t.name & ", value): ожидался " & typeName(t) &
                 ", получен " & typeName(vt))
        n.typeRef = t
        n.symId = s.builtinCreate.id
        n.typ = ptrResultType(t)
        n.args = @[fld.obj]
        if valueNode != nil:
          n.args.add valueNode
        return n.typ
      else:
        if n.args.len != 1:
          fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
               "free ожидает ровно один аргумент")
        let argNode = n.args[0]
        let at = s.analExpr(argNode)
        if at.kind != tyPtr or at.elem.kind != tyObject or at.elem.opaque:
          fail("E-TYPE", s.curMod.file, argNode.line, argNode.col,
               "free принимает ptr T, где T — object с полями")
        n.typeRef = at.elem
        n.symId = s.builtinFree.id
        n.typ = s.builtins["void"]
        n.args = @[fld.obj, argNode]
        return n.typ
    if fld.fieldName == "destroy":
      if n.args.len != 0:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "destroy не принимает аргументы",
             "для освобождения выделения используйте a.free(p)")
      let isOwnedObject = objType.kind == tyObject and
                          (not objType.opaque or
                           objType.destructorCName.len > 0) and
                          not (objType.name.startsWith("Slice[") and
                               objType.ownerModule.endsWith("core/slice"))
      if objType.kind notin {tyString, tyWString} and not isOwnedObject:
        fail("E-UNSUPPORTED", s.curMod.file, fld.line, fld.col,
             "destroy требует владеющий тип")
      if not addressable(fld.obj):
        fail("E-NOT-ADDRESSABLE", s.curMod.file, fld.line, fld.col,
             "destroy требует адресуемое значение")
      n.args = @[fld.obj]
      n.typeRef = objType
      n.symId = s.builtinDestroy.id
      n.typ = s.builtins["void"]
      return n.typ
    if objType.kind == tyObject and fieldIndex(objType, fld.fieldName) >= 0:
      fail("E-TYPE", s.curMod.file, fld.line, fld.col,
           "поле '" & fld.fieldName & "' не является процедурой")
    let sym = s.lookup(fld.fieldName)
    if sym == nil or sym.kind != skProc:
      fail("E-UNDEF", s.curMod.file, fld.line, fld.col,
           "нет процедуры '" & fld.fieldName & "' для UFCS-вызова")
    var args = @[fld.obj]
    for a in n.args:
      args.add a
    n.args = args
    var target = sym
    if sym.isGeneric:
      let bindings = s.inferBindings(sym, args, n.genericArgs, n)
      var targs: seq[Type]
      for p in sym.genericParams:
        targs.add bindings[p]
      target = s.instantiateProc(sym, targs, bindings, n)
    elif n.genericArgs.len > 0:
      fail("E-GENERIC-NOT-GENERIC", s.curMod.file, n.line, n.col,
           "'" & sym.name & "' не является generic-процедурой")
    n.symId = target.id
    s.checkCall(target, args, n)
    n.typ = target.typ.ret
    return n.typ
  elif n.callee.kind == nkIdent:
    let cname = n.callee.name
    if cname in ["sizeof", "alignof", "offsetof"] and s.lookup(cname).isNil:
      let want = if cname == "offsetof": 2 else: 1
      if n.args.len != want:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             cname & " ожидает " & $want & " аргумент(а)")
      let t = s.typeFromName(n.args[0], cname)
      n.typeRef = t
      if cname == "offsetof":
        if n.args[1].kind != nkIdent:
          fail("E-TYPE", s.curMod.file, n.args[1].line, n.args[1].col,
               "offsetof: вторым аргументом должно быть имя поля")
        if t.kind != tyObject or t.opaque:
          fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
               "offsetof применим только к object с полями")
        if fieldIndex(t, n.args[1].name) < 0:
          fail("E-FIELD", s.curMod.file, n.args[1].line, n.args[1].col,
               "offsetof: нет поля " & n.args[1].name)
      n.symId = s.builtinSizes[cname].id
      n.typ = s.builtins["int"]
      return n.typ
    let ctorSym = s.lookup(cname)
    if ctorSym != nil and ctorSym.kind == skType and
       ctorSym.typ.kind == tyObject:
      var t = ctorSym.typ
      if t.isGeneric:
        var targs: seq[Type]
        if n.genericArgs.len > 0:
          if n.genericArgs.len != t.genericParams.len:
            fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
                 "тип '" & t.name & "' ожидает " &
                 $t.genericParams.len & " аргумент(ов) типа, получено " &
                 $n.genericArgs.len)
          for a in n.genericArgs:
            targs.add s.typeFromNode(a)
        else:
          let bindings = s.inferCtorBindings(ctorSym, n.args, n)
          for p in t.genericParams:
            targs.add bindings[p]
        t = s.instantiateType(ctorSym, targs, n)
      elif n.genericArgs.len > 0:
        fail("E-GENERIC-NOT-GENERIC", s.curMod.file, n.line, n.col,
             "'" & t.name & "' не является generic-типом")
      if t.opaque:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "непрозрачный {.importc.}-тип нельзя конструировать",
             "создавайте его C-функцией")
      n.typeRef = t
      n.symId = ctorSym.id
      n.typ = t
      var seen = initTable[string, bool]()
      for a in n.args:
        if a.kind != nkNamedField:
          fail("E-UNSUPPORTED", s.curMod.file, a.line, a.col,
               "конструктор объекта принимает только поля 'field: value'",
               "позиционные аргументы в v0.3 не поддерживаются")
        let idx = fieldIndex(t, a.namedName)
        if idx < 0:
          fail("E-FIELD", s.curMod.file, a.line, a.col,
               "у типа " & t.name & " нет поля " & a.namedName)
        let fld = t.fields[idx]
        if not s.fieldVisible(t, fld):
          fail("E-PRIVATE", s.curMod.file, a.line, a.col,
               "поле " & a.namedName & " не экспортируется")
        if seen.hasKey(a.namedName):
          fail("E-DUP-FIELD", s.curMod.file, a.line, a.col,
               "поле " & a.namedName & " задано дважды")
        seen[a.namedName] = true
        let at = s.analExprExpected(a.namedValue, fld.typ)
        if not sameOrCoerce(at, fld.typ):
          fail("E-TYPE", s.curMod.file, a.namedValue.line,
               a.namedValue.col,
               "поле " & a.namedName & ": ожидался " & typeName(fld.typ) &
               ", получен " & typeName(at))
      return t
    block conversion:
      var target: Type = nil
      let tsym = s.lookup(cname)
      if tsym.isNil and s.builtins.hasKey(cname):
        target = s.builtins[cname]
      elif not tsym.isNil and tsym.kind == skType and
           tsym.typ.kind in {tyDistinct, tyEnum}:
        target = tsym.typ
      if target.isNil:
        break conversion
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "преобразование " & cname & " ожидает ровно 1 аргумент")
      let arg = n.args[0]
      var st: Type
      if arg.kind == nkIntLit and target.kind == tyEnum:
        if s.coerceLiteralTo(arg, target):
          st = target
        else:
          st = s.analExpr(arg)
      elif arg.kind == nkIntLit and target.kind != tyRune:
        let base = unwrapDistinct(target)
        var bits: int
        var signed: bool
        if base.kind == tyFloat:
          var fv: float64
          if not literalToFloat(literalText(arg), fv):
            fail("E-LITERAL-RANGE", s.curMod.file, arg.line, arg.col,
                 "некорректный литерал: " & literalText(arg))
          arg.typ = base
          st = target
        elif intTarget(base, bits, signed):
          if not literalFitsInt(base, literalText(arg)):
            fail("E-LITERAL-RANGE", s.curMod.file, arg.line, arg.col,
                 "литерал " & literalText(arg) & " не помещается в " & cname)
          arg.typ = target
          st = target
        else:
          st = s.analExpr(arg)
      else:
        st = s.analExpr(arg)
      if target.kind == tyRune and st.kind != tyRune:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "Rune(int) запрещён: нужен проверяемый rune(x)",
             "используйте try rune(0x...): !Rune")
      if not conversionAllowed(st, target):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "нельзя преобразовать " & typeName(st) & " в " & cname)
      n.convTo = target
      n.typ = target
      n.symId = -1
      return n.typ
    if cname == "assert" and s.lookup(cname).isNil:
      if n.args.len notin {1, 2}:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "assert ожидает 1 или 2 аргумента")
      let ct = s.analExpr(n.args[0])
      if ct.kind != tyBool:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "assert требует bool, получен " & typeName(ct))
      if n.args.len == 2 and n.args[1].kind != nkStrLit:
        fail("E-UNSUPPORTED", s.curMod.file, n.args[1].line, n.args[1].col,
             "assert: сообщение обязано быть строковым литералом",
             "вычисляемые сообщения — в v0.2")
      n.symId = s.builtinAssert.id
      n.typ = s.builtins["void"]
      return n.typ
    if cname == "panic" and s.lookup(cname).isNil:
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "panic ожидает одно сообщение")
      let ct = s.analExpr(n.args[0])
      if ct.kind != tyString:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "panic требует string, получен " & typeName(ct))
      n.symId = s.builtinPanic.id
      n.typ = s.builtins["void"]
      return n.typ
    if cname == "print" and s.lookup(cname).isNil:
      if n.args.len < 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "print ожидает шаблон и аргументы")
      let tmpl = n.args[0]
      if tmpl.kind != nkStrLit:
        fail("E-UNSUPPORTED", s.curMod.file, tmpl.line, tmpl.col,
             "print: шаблон обязан быть строковым литералом",
             "вычисляемый шаблон не поддерживается")
      var ferr: FmtError
      let parts = parseTemplate(tmpl.strVal, ferr)
      if ferr.code.len > 0:
        fail(ferr.code, s.curMod.file, tmpl.line, tmpl.col + ferr.offset,
             "print: " & ferr.msg, "формат: {}, {0}, {{, }}")
      let argc = n.args.len - 1
      var used = newSeq[bool](argc)
      for p in parts:
        if p.kind == fpArg:
          if p.index >= argc:
            fail("E-ARG-COUNT", s.curMod.file, tmpl.line, tmpl.col,
                 "print: плейсхолдер {" & $p.index & "} без аргумента " &
                 "(передано аргументов: " & $argc & ")")
          used[p.index] = true
      for i in 0 ..< argc:
        if not used[i]:
          fail("E-ARG-COUNT", s.curMod.file, n.args[i + 1].line,
               n.args[i + 1].col,
               "print: аргумент " & $(i + 1) & " не используется в шаблоне")
      for i in 1 ..< n.args.len:
        let at = s.analExpr(n.args[i])
        if at.kind notin {tyInt, tyString, tyBool}:
          fail("E-TYPE", s.curMod.file, n.args[i].line, n.args[i].col,
               "print: тип " & typeName(at) & " не поддерживается",
               "в v1 поддерживаются int, string, bool")
      n.symId = s.builtinPrint.id
      let rt = newType(tyResult)
      rt.elem = s.builtins["void"]
      n.typ = rt
      return n.typ
    if cname == "stringData" and s.lookup(cname).isNil:
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "stringData ожидает один string")
      let at = s.analExpr(n.args[0])
      if at.kind != tyString:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "stringData требует string")
      n.symId = s.builtinStrData.id
      n.typ = ptrTo(s.builtins["byte"])
      return n.typ
    if cname == "hash" and s.lookup(cname).isNil:
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "hash ожидает один аргумент")
      let at = s.analExpr(n.args[0])
      var hashable = at.kind in {tyInt, tyBool, tyChar, tyRune, tyString,
                                 tyWString, tyPtr, tyPointer}
      if at.kind == tyIntN:
        hashable = at.intBits <= 64
      elif at.kind == tyDistinct:
        hashable = at.elem.kind in {tyInt, tyIntN, tyBool, tyChar, tyRune,
                                    tyPtr, tyPointer} and
                   (at.elem.kind != tyIntN or at.elem.intBits <= 64)
      if not hashable:
        fail("E-UNSUPPORTED", s.curMod.file, n.args[0].line,
             n.args[0].col,
             "hash не поддерживает тип " & typeName(at),
             "ключи Table: целые ≤64 бит, bool, char, Rune, string, ptr")
      n.typeRef = at
      n.symId = s.builtinHash.id
      n.typ = s.builtins["int"]
      return n.typ
    if cname == "ptrOffset" and s.lookup(cname).isNil:
      if n.args.len != 2:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "ptrOffset ожидает (ptr T, int)")
      let pt = s.analExpr(n.args[0])
      if pt.kind != tyPtr:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "ptrOffset требует ptr T")
      let it = s.analExpr(n.args[1])
      if it.kind != tyInt:
        fail("E-TYPE", s.curMod.file, n.args[1].line, n.args[1].col,
             "ptrOffset: смещение должно быть int")
      n.symId = s.builtinPtrOffset.id
      n.typ = pt
      return n.typ
    if cname in ["ptrAt", "ptrSet"] and s.lookup(cname).isNil:
      if n.genericArgs.len != 1:
        fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
             cname & " требует один аргумент типа: " & cname & "[T](...)")
      let elem = s.typeFromNode(n.genericArgs[0])
      let want = if cname == "ptrAt": 2 else: 3
      if n.args.len != want:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             cname & " ожидает " & $want & " аргумент(ов)")
      let pt = s.analExpr(n.args[0])
      if pt.kind != tyPointer:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             cname & " требует pointer")
      let it = s.analExpr(n.args[1])
      if it.kind != tyInt:
        fail("E-TYPE", s.curMod.file, n.args[1].line, n.args[1].col,
             cname & ": индекс должен быть int")
      if cname == "ptrAt":
        n.symId = s.builtinPtrAt.id
        n.typ = elem
      else:
        let vt = s.analExpr(n.args[2])
        if not sameType(vt, elem):
          fail("E-TYPE", s.curMod.file, n.args[2].line, n.args[2].col,
               "ptrSet[" & typeName(elem) & "] получил " & typeName(vt))
        n.symId = s.builtinPtrSet.id
        n.typ = s.builtins["void"]
      return n.typ
    if cname == "ptrCast" and s.lookup(cname).isNil:
      if n.genericArgs.len != 1:
        fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
             "ptrCast требует один аргумент типа: ptrCast[T](...)")
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "ptrCast ожидает один pointer")
      let elem = s.typeFromNode(n.genericArgs[0])
      let pt = s.analExpr(n.args[0])
      if pt.kind != tyPointer:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "ptrCast требует pointer")
      n.symId = s.builtinPtrCast.id
      n.typ = ptrTo(elem)
      return n.typ
    if cname == "jsonEncode" and s.lookup(cname).isNil:
      if n.args.len != 2:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "jsonEncode ожидает (value, allocator)")
      let vt = s.analExpr(n.args[0])
      let at = s.analExpr(n.args[1])
      if not isAllocatorType(at):
        fail("E-TYPE", s.curMod.file, n.args[1].line, n.args[1].col,
             "jsonEncode: вторым аргументом должен быть Allocator")
      if not s.validateJsonType(vt, n):
        fail("E-JSON-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "тип " & typeName(vt) & " не поддерживается в JSON")
      n.typeRef = vt
      n.typ = newType(tyResult)
      n.typ.elem = s.builtins["string"]
      n.symId = s.builtinJsonEncode.id
      return n.typ
    if cname == "jsonDecode" and s.lookup(cname).isNil:
      if n.genericArgs.len != 1:
        fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
             "jsonDecode требует тип: jsonDecode[T](s, a)")
      if n.args.len != 2:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "jsonDecode ожидает (string, allocator)")
      let st = s.analExpr(n.args[0])
      if st.kind != tyString:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "jsonDecode ожидает string")
      let at = s.analExpr(n.args[1])
      if not isAllocatorType(at):
        fail("E-TYPE", s.curMod.file, n.args[1].line, n.args[1].col,
             "jsonDecode: вторым аргументом должен быть Allocator")
      let dt = s.typeFromNode(n.genericArgs[0])
      if not s.validateJsonType(dt, n):
        fail("E-JSON-TYPE", s.curMod.file, n.line, n.col,
             "тип " & typeName(dt) & " не поддерживается в JSON")
      n.typeRef = dt
      n.typ = newType(tyResult)
      n.typ.elem = dt
      n.symId = s.builtinJsonDecode.id
      return n.typ
    if cname == "jsonFree" and s.lookup(cname).isNil:
      if n.genericArgs.len != 1:
        fail("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
             "jsonFree требует тип: jsonFree[T](value)")
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "jsonFree ожидает одно значение")
      let dt = s.typeFromNode(n.genericArgs[0])
      if not s.validateJsonType(dt, n):
        fail("E-JSON-TYPE", s.curMod.file, n.line, n.col,
             "тип " & typeName(dt) & " не поддерживается в JSON")
      let vt = s.analExpr(n.args[0])
      if not sameType(vt, dt):
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "jsonFree: ожидался " & typeName(dt))
      if not s.isMutableLvalue(n.args[0]):
        fail("E-NOT-ADDRESSABLE", s.curMod.file, n.args[0].line,
             n.args[0].col, "jsonFree требует изменяемое значение")
      n.typeRef = dt
      n.typ = s.builtins["void"]
      n.symId = s.builtinJsonFree.id
      return n.typ
    if cname == "isNull" and s.lookup(cname).isNil:
      if n.args.len != 1:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "isNull ожидает один указатель")
      let pt = s.analExpr(n.args[0])
      if pt.kind notin {tyPtr, tyPointer, tyProc}:
        fail("E-TYPE", s.curMod.file, n.args[0].line, n.args[0].col,
             "isNull требует указатель или proc-значение")
      n.typ = s.builtins["bool"]
      n.symId = s.builtinIsNull.id
      return n.typ
    if cname in ["errorDetail", "errorMessage", "errorOrigin"] and
       s.lookup(cname).isNil:
      if s.catchDepth == 0:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             cname & "() доступна только внутри catch:",
             "обработайте ошибку: expr catch: error.X => " & cname & "()")
      if n.args.len != 0:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             cname & "() не принимает аргументов")
      n.typ = s.builtins[if cname == "errorDetail": "int" else: "string"]
      n.symId = (case cname
                 of "errorDetail": s.builtinErrDetail.id
                 of "errorMessage": s.builtinErrMessage.id
                 else: s.builtinErrOrigin.id)
      return n.typ
    if cname == "fail" and s.lookup(cname).isNil:
      if n.genericArgs.len != 1:
        let e = newDiag("E-GENERIC-ARG-COUNT", s.curMod.file, n.line, n.col,
                        "fail требует тип: fail[T](code)")
        if n.callee != nil and n.callee.kind == nkIdent:
          e.fixits.add newFixit(s.curMod.file, n.callee.line,
                                n.callee.col + n.callee.name.len,
                                n.callee.line,
                                n.callee.col + n.callee.name.len, "[void]")
        raiseDiag(e)
      if n.args.len < 1 or n.args.len > 2:
        fail("E-ARG-COUNT", s.curMod.file, n.line, n.col,
             "fail ожидает код ошибки и необязательное сообщение-литерал")
      let ct = s.analExpr(n.args[0])
      if ct.kind != tyErrorCode:
        let arg = n.args[0]
        let hint = "допустимо: " & canonicalErrorNames()
        let asp = nodeSpanEnd(arg)
        let e = newDiagSpan("E-FAIL-CODE", s.curMod.file, arg.line, arg.col,
                            (if asp.el > 0: asp.el else: arg.line),
                            (if asp.ec > 0: asp.ec else: arg.col),
                            "fail ожидает ErrorCode (error.X), получен " &
                              typeName(ct), hint)
        if arg.kind == nkIntLit and arg.intVal in 1 .. 13:
          e.hint = "например: fail[void](error." &
                   errorNameFor(arg.intVal) & ")"
          e.fixits.add newFixit(s.curMod.file, arg.line, arg.col, arg.line,
                                arg.col + ($arg.intVal).len,
                                "error." & errorNameFor(arg.intVal))
        if not s.collectDiag(ckErrCode, e):
          raiseDiag(e)
      var message = ""
      if n.args.len == 2:
        if n.args[1].kind != nkStrLit:
          let marg = n.args[1]
          let msp = nodeSpanEnd(marg)
          let e = newDiagSpan("E-FAIL-MESSAGE", s.curMod.file, marg.line,
                              marg.col,
                              (if msp.el > 0: msp.el else: marg.line),
                              (if msp.ec > 0: msp.ec else: marg.col),
                              "сообщение ошибки должно быть строковым литералом",
                              "для динамического текста логируйте до fail, не через ошибку")
          if not s.collectDiag(ckErrCode, e):
            raiseDiag(e)
        else:
          message = n.args[1].strVal
      n.originId = s.registerErrDiag(n, message)
      let dt = s.typeFromNode(n.genericArgs[0])
      n.typeRef = dt
      n.typ = newType(tyResult)
      n.typ.elem = dt
      n.symId = s.builtinFail.id
      return n.typ
    let sym = s.lookup(cname)
    if sym == nil:
      fail("E-UNDEF", s.curMod.file, n.callee.line, n.callee.col,
           "неизвестная процедура: " & cname)
    if sym.kind == skBuiltin:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "builtin можно вызывать только методом (x.destroy(), a.free(p))")
    if sym.kind != skProc:
      fail("E-TYPE", s.curMod.file, n.callee.line, n.callee.col,
           "'" & n.callee.name & "' не является процедурой")
    var target = sym
    if sym.isGeneric:
      let bindings = s.inferBindings(sym, n.args, n.genericArgs, n)
      var targs: seq[Type]
      for p in sym.genericParams:
        targs.add bindings[p]
      target = s.instantiateProc(sym, targs, bindings, n)
    elif n.genericArgs.len > 0:
      fail("E-GENERIC-NOT-GENERIC", s.curMod.file, n.line, n.col,
           "'" & sym.name & "' не является generic-процедурой")
    n.symId = target.id
    s.checkCall(target, n.args, n)
    n.typ = target.typ.ret
    return n.typ
  else:
    fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
         "вызов произвольного выражения не поддерживается в v0.1 (v0.2)")

proc literalText(n: AstNode): string =
  if n.intText.len > 0:
    return n.intText
  return $n.intVal

proc intTarget(t: Type; bits: var int; signed: var bool): bool =
  let b = unwrapDistinct(t)
  if b == nil:
    return false
  case b.kind
  of tyInt:
    bits = 64; signed = true; true
  of tyChar:
    bits = 8; signed = false; true
  of tyRune:
    bits = 32; signed = false; true
  of tyIntN:
    bits = b.intBits; signed = b.intSigned; true
  else:
    false

proc literalFitsInt(t: Type; text: string): bool =
  var bits: int
  var signed: bool
  if not intTarget(t, bits, signed):
    return false
  var hi, lo: uint64
  if not parseU128(text, hi, lo):
    return false
  if signed:
    if bits == 128:
      return hi <= 0x7FFF_FFFF_FFFF_FFFF'u64
    if bits == 64:
      return hi == 0 and lo <= uint64(high(int64))
    let maxv = (1'u64 shl (bits - 1)) - 1'u64
    return hi == 0 and lo <= maxv
  else:
    if bits == 128:
      return true
    if bits == 64:
      return hi == 0
    let maxv = (1'u64 shl bits) - 1'u64
    return hi == 0 and lo <= maxv

proc literalToFloat(text: string; v: var float64): bool =
  try:
    v = parseFloat(text)
    true
  except ValueError:
    false

proc isScalarNumeric(t: Type): bool =
  t != nil and t.kind in {tyInt, tyIntN, tyChar, tyRune, tyFloat}

proc coerceLiteralTo(s: Sema; node: AstNode; target: Type): bool =
  if node.kind != nkIntLit:
    return false
  let base = unwrapDistinct(target)
  if base.kind == tyEnum:
    var v: int64
    if not parseI64(literalText(node), v):
      return false
    var found = false
    for it in base.enumItems:
      if it.value == v:
        found = true
    if not found:
      fail("E-ENUM-VALUE", s.curMod.file, node.line, node.col,
           "значение " & literalText(node) & " не объявлено в enum " &
           typeName(base),
           "используйте имя члена enum")
    node.typ = target
    return true
  var bits: int
  var signed: bool
  if base.kind == tyFloat:
    return false
  if not intTarget(base, bits, signed):
    return false
  if not literalFitsInt(base, literalText(node)):
    fail("E-LITERAL-RANGE", s.curMod.file, node.line, node.col,
         "литерал " & literalText(node) & " не помещается в " &
         typeName(target))
  node.typ = target
  true

proc staticSizeOf(t: Type; depth = 0): int =
  ## Размер значения в байтах, если он известен компилятору (x86_64).
  ## Для object/importc-типов — -1: равенство размеров проверит C
  ## (_Static_assert в сгенерированном коде).
  if t == nil or depth > 32:
    return -1
  case t.kind
  of tyBool, tyChar:
    1
  of tyRune:
    4
  of tyInt:
    8
  of tyIntN:
    if t.intBits in {8, 16, 32, 64, 128}: t.intBits div 8 else: -1
  of tyFloat:
    if t.floatBits in {32, 64}: t.floatBits div 8 else: -1
  of tyPointer, tyPtr, tyProc:
    8
  of tyEnum:
    8
  of tyDistinct:
    staticSizeOf(t.elem, depth + 1)
  of tyString:
    40
  of tyWString:
    40
  of tyArray:
    let es = staticSizeOf(t.elem, depth + 1)
    if es < 0: -1 else: es * t.arrayLen
  else:
    -1

proc analExprExpected(s: Sema; node: AstNode; expected: Type): Type =
  if node.kind == nkIntLit:
    if coerceLiteralTo(s, node, expected):
      return node.typ
  if node.kind == nkFloatLit and expected != nil and expected.kind == tyFloat:
    # Вещественный литерал по умолчанию float64; в ожидаемом float32 (и в
    # float64) он принимает тип контекста.
    node.typ = expected
    return expected
  if node.kind == nkStrLit and expected != nil and expected.kind == tyWString:
    # Строковый литерал в позиции wstring кодируется в UTF-16 на lowering.
    node.typ = expected
    return expected
  if node.kind == nkArrayLit and expected != nil and expected.kind == tyArray:
    if node.elems.len != expected.arrayLen:
      fail("E-ARRAY-LEN", s.curMod.file, node.line, node.col,
           "литерал из " & $node.elems.len & " элемент(ов) не совпадает с " &
           typeName(expected))
    for el in node.elems:
      let et = s.analExprExpected(el, expected.elem)
      if not sameType(et, expected.elem):
        fail("E-ARRAY-LIT", s.curMod.file, el.line, el.col,
             "элемент типа " & typeName(et) & " не совпадает с " &
             typeName(expected.elem))
    node.typ = expected
    return expected
  return s.analExpr(node)

proc conversionAllowed(src, target: Type): bool =
  if sameType(src, target):
    return true
  if src.kind == tyEnum:
    if target.kind in {tyInt, tyIntN, tyChar, tyRune}:
      return true
    if target.kind == tyEnum:
      return sameType(src, target)
  if target.kind == tyEnum and src.kind in {tyInt, tyIntN, tyChar, tyRune}:
    return true
  if src.kind == tyDistinct or target.kind == tyDistinct:
    let sb = unwrapDistinct(src)
    let tb = unwrapDistinct(target)
    if src.kind == tyDistinct and sameType(sb, target):
      return true
    if target.kind == tyDistinct and sameType(src, tb):
      return true
    if src.kind == tyDistinct and target.kind == tyDistinct:
      return sameType(src, target)
    if isScalarNumeric(sb) and isScalarNumeric(tb):
      return true
    if sb.kind in {tyPtr, tyPointer} and tb.kind in {tyPtr, tyPointer}:
      return true
    return false
  if isScalarNumeric(src) and isScalarNumeric(target):
    return true
  false

proc analExprRaw(s: Sema; n: AstNode): Type =
  case n.kind
  of nkIntLit:
    n.typ = s.builtins["int"]
    if n.intText.len > 0:
      var v: int64
      if not parseI64(n.intText, v):
        fail("E-LITERAL-RANGE", s.curMod.file, n.line, n.col,
             "литерал не помещается в int: " & n.intText,
             "используйте явное преобразование (int64/uint64/int128/...)")
      n.intVal = v
  of nkFloatLit:
    n.typ = s.builtins["float64"]
  of nkStrLit:
    n.typ = s.builtins["string"]
  of nkCharLit:
    n.typ = s.builtins["char"]
  of nkBoolLit:
    n.typ = s.builtins["bool"]
  of nkIdent:
    let sym = s.lookup(n.name)
    if sym == nil:
      fail("E-UNDEF", s.curMod.file, n.line, n.col, "неизвестное имя: " & n.name)
    if sym.isPool:
      fail("E-POOL", s.curMod.file, n.line, n.col,
           "пул '" & n.name & "' нельзя использовать как обычное значение",
           "пул указывается только в spawn in " & n.name & ":")
    if sym.kind == skConst:
      n.symId = sym.id
      n.typ = sym.typ
      return n.typ
    if sym.kind == skProc and sym.isGeneric:
      fail("E-GENERIC-VALUE", s.curMod.file, n.line, n.col,
           "generic-процедура '" & n.name & "' не существует без конкретизации",
           "вызовите её с аргументами или укажите [T]")
    if sym.kind == skProc:
      n.symId = sym.id
      n.typ = sym.typ
      return n.typ
    if sym.kind == skBuiltin:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "builtin как значение не поддерживается")
    if sym.kind == skType:
      if sym.typ.isGeneric:
        fail("E-GENERIC-NEEDS-ARGS", s.curMod.file, n.line, n.col,
             "generic-типу '" & n.name & "' нужны аргументы типа")
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "тип '" & n.name & "' использован как значение")
    n.symId = sym.id
    n.typ = sym.typ
  of nkTypeApply:
    fail("E-GENERIC-VALUE", s.curMod.file, n.line, n.col,
         "generic-тип '" & n.appliedName & "' использован как значение")
  of nkSpawn:
    if n.domainExpr != nil:
      var baseAst = n.domainExpr
      var isIndex = false
      var idxExpr: AstNode = nil
      if baseAst.kind == nkIndex:
        isIndex = true
        idxExpr = baseAst.indexExpr
        baseAst = baseAst.indexObj
      if baseAst.kind != nkIdent:
        fail("E-POOL", s.curMod.file, n.line, n.col,
             "spawn in ожидает имя пула или пул[i]")
      let poolSym = s.lookup(baseAst.name)
      if poolSym == nil or not poolSym.isPool:
        fail("E-POOL", s.curMod.file, n.line, n.col,
             "неизвестный домен: " & baseAst.name,
             "объявите его: let " & baseAst.name & " = domain N")
      if isIndex:
        if idxExpr.kind == nkTypeName:
          let idn = newNode(nkIdent, idxExpr.line, idxExpr.col)
          idn.name = idxExpr.typeName
          if baseAst.kind == nkIndex:
            baseAst.indexExpr = idn
          elif n.domainExpr != nil and n.domainExpr.kind == nkIndex:
            n.domainExpr.indexExpr = idn
          idxExpr = idn
        if (idxExpr.kind == nkIdent and idxExpr.name == "least") or
           (idxExpr.kind == nkTypeName and idxExpr.typeName == "least"):
          n.poolMode = "auto"
        else:
          let it = s.analExpr(idxExpr)
          if it.kind != tyInt:
            fail("E-TYPE", s.curMod.file, n.line, n.col,
                 "индекс домена должен быть int")
          if not poolSym.poolDynamic and idxExpr.kind == nkIntLit and
             (idxExpr.intVal < 0 or idxExpr.intVal >= poolSym.poolCount):
            fail("E-POOL-RANGE", s.curMod.file, n.line, n.col,
                 "индекс домена вне диапазона 0.." & $(poolSym.poolCount - 1))
          n.poolMode = "index"
      else:
        n.poolMode = "auto"
      n.poolSym = poolSym.id
      baseAst.symId = poolSym.id
      baseAst.typ = s.builtins["int"]
    if s.prog.opts.threads == tmThreads:
      fail("E-SPAWN-THREADS", s.curMod.file, n.line, n.col,
           "spawn недоступен в {.threads: threads.}",
           "ручные потоки: start/join из core/threads/thread")
    let call = n.spawnCall
    if call.kind != nkCall:
      fail("E-SPAWN-CALL", s.curMod.file, n.line, n.col,
           "spawn принимает только вызов процедуры",
           "например: spawn f(args)")
    inc s.preserveResult
    let rt = s.analExpr(call)
    dec s.preserveResult
    if call.symId < 0 or call.symId >= s.prog.syms.len:
      fail("E-SPAWN-CALL", s.curMod.file, n.line, n.col,
           "spawn не может вызвать это выражение")
    let callee = s.prog.syms[call.symId]
    if callee.kind != skProc:
      fail("E-SPAWN-CALL", s.curMod.file, n.line, n.col,
           "spawn принимает только процедуру, не конструктор/builtin")
    for v in callee.paramVars:
      if v:
        fail("E-SPAWN-VAR", s.curMod.file, n.line, n.col,
             "нельзя spawn-ить процедуру с var-параметром",
             "аргументы задачи копируются по значению")
    if rt.kind != tyResult:
      fail("E-SPAWN-RET", s.curMod.file, n.line, n.col,
           "spawn требует процедуру, возвращающую !T; получено " &
           typeName(rt))
    n.typeRef = rt
    n.typ = taskType(rt.elem)
  of nkAwait:
    if s.prog.opts.threads == tmThreads:
      fail("E-AWAIT-THREADS", s.curMod.file, n.line, n.col,
           "await недоступен в {.threads: threads.}",
           "дождитесь потока через join из core/threads/thread")
    let t = s.analExpr(n.awaitTask)
    if t.kind != tyTask:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "await ожидает Task[T], получен " & typeName(t))
    # Хендл линеен: одного ожидания достаточно, второе означало бы
    # обращение к уже освобождённой записи.
    if n.awaitTask.kind == nkIdent and n.awaitTask.symId >= 0:
      let hid = n.awaitTask.symId
      if s.taskAwait.getOrDefault(hid, 0) >= 1:
        fail("E-AWAIT-ONCE", s.curMod.file, n.line, n.col,
             "повторный await хендла '" & s.prog.syms[hid].name & "'",
             "задача линейна: ожидайте её ровно один раз; " &
               "для фоновой задачи используйте discard spawn")
      s.taskAwait[hid] = s.taskAwait.getOrDefault(hid, 0) + 1
    n.typ = resultOfTask(t)
    n.typeRef = n.typ
  of nkUnary:
    let t = s.analExpr(n.a)
    case n.op
    of "-", "+":
      if not isNumeric(t):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "унарный '" & n.op & "' требует числовой тип")
      if t.kind == tyDistinct:
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "арифметика над distinct запрещена; разверните значение")
      n.typ = t
    of "not":
      if t.kind != tyBool:
        fail("E-TYPE", s.curMod.file, n.line, n.col, "'not' требует bool")
      n.typ = t
    of "~":
      if t.kind == tyIntN and t.intBits > 64:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "унарный '~' над " & typeName(t) & " не поддерживается",
             "поддержаны int и intN/uintN до 64 бит")
      if t.kind == tyDistinct:
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "битовая операция над distinct запрещена; разверните значение")
      if not isBitwiseInteger(t):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "унарный '~' требует int или intN/uintN, получен " & typeName(t))
      n.typ = t
    else:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "унарный оператор '" & n.op & "' не поддерживается в v0.1")
  of nkBinary:
    var ta = s.analExpr(n.a)
    var tb = s.analExpr(n.b)
    if n.a.kind == nkIntLit and isNumeric(tb):
      if coerceLiteralTo(s, n.a, tb):
        ta = n.a.typ
    elif n.b.kind == nkIntLit and isNumeric(ta):
      if coerceLiteralTo(s, n.b, ta):
        tb = n.b.typ
    if ta.kind == tyFloat and tb.kind == tyFloat:
      # Вещественный литерал принимает тип второй стороны: a32 * 2.0 → float32.
      if n.a.kind == nkFloatLit:
        n.a.typ = tb
        ta = tb
      elif n.b.kind == nkFloatLit:
        n.b.typ = ta
        tb = ta
    case n.op
    of "+", "-", "*", "/", "%":
      if not sameType(ta, tb):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "арифметика требует одинаковый тип, получено " & typeName(ta) &
             " и " & typeName(tb))
      if ta.kind == tyDistinct:
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "арифметика над distinct запрещена; разверните значение")
      if not isNumeric(ta):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "арифметика требует числовой тип, получен " & typeName(ta))
      if ta.kind == tyFloat and n.op == "%":
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "'%' не поддерживается для float64")
      n.typ = ta
    of "&", "|", "^", "<<", ">>":
      if (ta.kind == tyIntN and ta.intBits > 64) or
         (tb.kind == tyIntN and tb.intBits > 64):
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "битовые операции над int128/uint128 не поддерживаются",
             "поддержаны int и intN/uintN до 64 бит")
      if not sameType(ta, tb):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "битовая операция требует одинаковый тип, получено " &
             typeName(ta) & " и " & typeName(tb))
      if ta.kind == tyDistinct:
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "битовая операция над distinct запрещена; разверните значение")
      if not (isBitwiseInteger(ta) and isBitwiseInteger(tb)):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "битовая операция требует int или intN/uintN, получен " &
             typeName(ta))
      if n.op in ["<<", ">>"] and n.b.kind == nkUnary and n.b.op == "-" and
         n.b.a.kind == nkIntLit:
        fail("E-CONST-EXPR", s.curMod.file, n.line, n.col,
             "отрицательное количество сдвига",
             "count сдвига должен быть неотрицательным")
      n.typ = ta
    of "==", "!=", "<", "<=", ">", ">=":
      if not sameType(ta, tb):
        if not ((ta.kind == tyProc and tb.kind in {tyPtr, tyPointer}) or
                (tb.kind == tyProc and ta.kind in {tyPtr, tyPointer})):
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               "сравнение разных типов: " & typeName(ta) & " и " & typeName(tb))
        # Сравнение proc-значения с указателем — проверка на null.
      var comparable = false
      if ta.kind == tyProc or tb.kind == tyProc:
        if n.op notin ["==", "!="]:
          fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
               "для proc-значений поддержаны только == и !=",
               "сравнивайте с nullPointer()/isNull")
        comparable = true
      elif ta.kind == tyDistinct:
        comparable = ta.elem.kind in {tyInt, tyIntN, tyChar, tyRune, tyBool,
                                      tyFloat, tyPtr, tyPointer}
      elif ta.kind in {tyInt, tyIntN, tyChar, tyRune, tyBool, tyFloat,
                       tyPtr, tyPointer}:
        comparable = true
      elif ta.kind == tyEnum:
        comparable = true
      elif ta.kind == tyErrorCode:
        # ErrorCode — значение, но не число: только равенство.
        if n.op notin ["==", "!="]:
          fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
               "для ErrorCode поддержаны только == и !=")
        comparable = true
      elif ta.kind in {tyString, tyWString} and n.op in ["==", "!="]:
        comparable = true
      if not comparable:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "сравнение типа " & typeName(ta) & " не поддерживается",
             "для string поддержаны только == и !=; объекты — позже")
      n.typ = s.builtins["bool"]
    of "and", "or":
      if ta.kind != tyBool or tb.kind != tyBool:
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "'" & n.op & "' требует bool")
      n.typ = s.builtins["bool"]
    else:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "оператор '" & n.op & "' не поддерживается в v0.1")
  of nkTryBlock:
    discard s.analTryBlock(n)
    result = n.typ
  of nkCatch:
    discard s.analCatch(n)
    result = n.typ
  of nkPropagate:
    n.typ = s.builtins["void"]
    n.diverges = true
    result = n.typ
  of nkTry:
    s.procHasTry = true
    inc s.preserveResult
    let t = s.analExpr(n.operand)
    dec s.preserveResult
    if t.kind != tyResult:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "try применяется только к !T, получен " & typeName(t))
    if s.procSym.isNil or s.procSym.typ.ret.kind != tyResult:
      fail("E-TRY-NO-RESULT", s.curMod.file, n.line, n.col,
           "try требует, чтобы процедура возвращала !T")
    n.typ = t.elem
    # Линт лишних try (--lint): auto-try развернул бы !T сам, включая await —
    # но только когда preserveResult == 0; внутри return авто-разворачивания
    # нет, и явный try там нужен.
    if s.preserveResult == 0:
      if s.tryRegionDepth > 0:
        s.recordPropSite(n, pkTryNested, "", false, typeName(t))
      elif s.procSym != nil and s.procSym.propagate:
        s.recordPropSite(n, pkTryRedundant, "", false, typeName(t))
  of nkCall:
    discard s.analCall(n)
  of nkField:
    block qualifiedMember:
      let qm = s.moduleTarget(n.obj)
      if qm != nil:
        let sym = s.requireMember(qm, n.fieldName, n)
        if sym.kind == skModule:
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               "пространство имён '" & n.fieldName & "' нельзя использовать как значение")
        if sym.kind == skType:
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               "тип '" & n.fieldName & "' нельзя использовать как значение",
               "вызовите конструктор: " & qualifiedText(n) & "(...)")
        if sym.kind == skConcept:
          fail("E-CONCEPT-VALUE", s.curMod.file, n.line, n.col,
               "концепт '" & n.fieldName & "' нельзя использовать как значение")
        if sym.kind == skProc and sym.isGeneric:
          fail("E-GENERIC-VALUE", s.curMod.file, n.line, n.col,
               "generic-процедура '" & qualifiedText(n) &
                 "' не существует без конкретизации",
               "вызовите её с аргументами или укажите [T]")
        n.symId = sym.id
        n.typ = sym.typ
        n.qualified = true
        return n.typ
    if n.obj.kind == nkIdent:
      let tsym = s.lookup(n.obj.name)
      if tsym != nil and tsym.kind == skType and tsym.typ.kind == tyEnum:
        let msym = s.lookup(n.fieldName)
        if msym != nil and msym.kind == skConst and sameType(msym.typ, tsym.typ):
          n.symId = msym.id
          n.typ = msym.typ
          return n.typ
        fail("E-FIELD", s.curMod.file, n.line, n.col,
             "у enum " & tsym.name & " нет члена " & n.fieldName)
    if n.obj.kind == nkIdent and n.obj.name == "error" and
       s.lookup("error") == nil:
      let code = errorCodeFor(n.fieldName)
      if code < 0:
        let e = newDiagSpan("E-ERROR-CODE", s.curMod.file, n.line, n.col,
                            n.line, n.col + 6 + n.fieldName.len,
                            "неизвестный код ошибки: error." & n.fieldName,
                            "допустимо: " & canonicalErrorNames())
        let cand = closestErrorName(n.fieldName)
        if cand.len > 0:
          e.fixits.add newFixit(s.curMod.file, n.line, n.col, n.line,
                                n.col + 6 + n.fieldName.len, "error." & cand)
        if not s.collectDiag(ckErrCode, e):
          raiseDiag(e)
        n.errorCode = 0
      else:
        n.errorCode = code
      n.typ = s.builtins["ErrorCode"]
      return n.typ
    if n.fieldName == "len" and n.obj.kind == nkIdent:
      let ps = s.lookup(n.obj.name)
      if ps != nil and ps.isPool:
        n.obj.symId = ps.id
        n.obj.typ = s.builtins["int"]
        n.symId = ps.id
        n.typ = s.builtins["int"]
        return n.typ
    let ot = s.analExpr(n.obj)
    if ot.kind == tyArray and n.fieldName == "len":
      n.typ = s.builtins["int"]
    elif ot.kind in {tyString, tyWString} and n.fieldName == "len":
      n.typ = s.builtins["int"]
    elif ot.kind == tyPtr and ot.elem.kind == tyObject:
      if ot.elem.opaque:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "поля непрозрачного импортированного типа недоступны")
      let idx = fieldIndex(ot.elem, n.fieldName)
      if idx < 0:
        fail("E-FIELD", s.curMod.file, n.line, n.col,
             "у типа " & ot.elem.name & " нет поля " & n.fieldName)
      let fld = ot.elem.fields[idx]
      if not s.fieldVisible(ot.elem, fld):
        fail("E-PRIVATE", s.curMod.file, n.line, n.col,
             "поле " & n.fieldName & " не экспортируется")
      n.typ = fld.typ
    elif ot.kind == tyObject:
      if ot.opaque:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "поля непрозрачного импортированного типа недоступны")
      let idx = fieldIndex(ot, n.fieldName)
      if idx < 0:
        fail("E-FIELD", s.curMod.file, n.line, n.col,
             "у типа " & ot.name & " нет поля " & n.fieldName)
      let fld = ot.fields[idx]
      if not s.fieldVisible(ot, fld):
        fail("E-PRIVATE", s.curMod.file, n.line, n.col,
             "поле " & n.fieldName & " не экспортируется")
      n.typ = fld.typ
    else:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "у типа " & typeName(ot) & " нет полей")
  of nkDeref:
    let ot = s.analExpr(n.derefObj)
    if ot.kind != tyPtr:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "p[] применимо только к ptr T, получен " & typeName(ot))
    n.typ = ot.elem
  of nkIndex:
    let objNode = n.indexObj
    if objNode != nil and objNode.kind == nkIdent:
      let vsym = s.lookup(objNode.name)
      if (vsym != nil and vsym.kind == skType) or
         (vsym != nil and vsym.kind == skConcept) or
         (vsym == nil and s.builtins.hasKey(objNode.name)):
        fail("E-GENERIC-VALUE", s.curMod.file, n.line, n.col,
             "тип '" & objNode.name & "' использован как значение",
             "typeof: для sizeof/alignof используйте имя типа")
    let ot = s.analExpr(objNode)
    if ot.kind != tyArray:
      case ot.kind
      of tyPtr:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "индексация 'ptr T' не поддерживается",
             "используйте ptrAt[T](p, i) и ptrSet[T](p, i, v)")
      of tyString:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "индексация строки не поддерживается",
             "используйте s.bytes().at(i)")
      of tyObject:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "индексация типа " & typeName(ot) & " не поддерживается",
             "Seq: get(i)/set(i, v); Slice/Buffer: at(i); массивы: array[N, T]")
      else:
        fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
             "индексация типа " & typeName(ot) & " не поддерживается",
             "индексируются только array[N, T]")
    if n.indexExpr == nil:
      fail("E-PARSE", s.curMod.file, n.line, n.col,
           "у индексации нет выражения индекса")
    var idxNode = n.indexExpr
    if idxNode.kind == nkTypeName:
      # `a[i]` с «типовидным» идентификатором: это выражение-индекс.
      let idn = newNode(nkIdent, idxNode.line, idxNode.col)
      idn.name = idxNode.typeName
      n.indexExpr = idn
      idxNode = idn
    elif idxNode.kind in {nkArrayType, nkPtrType, nkResultType, nkProcType,
                          nkTypeApply}:
      fail("E-UNSUPPORTED", s.curMod.file, idxNode.line, idxNode.col,
           "сложное выражение в индексе массива не поддерживается",
           "сохраните индекс в переменной")
    if ot.arrayIndex != nil:
      let it = s.analExprExpected(idxNode, ot.arrayIndex)
      if not sameType(it, ot.arrayIndex):
        fail("E-ARRAY-INDEX", s.curMod.file, idxNode.line, idxNode.col,
             "индекс " & typeName(ot) & " должен быть " &
             typeName(ot.arrayIndex) & ", получен " & typeName(it))
    else:
      let it = s.analExpr(idxNode)
      let ib = unwrapDistinct(it)
      if ib == nil or not isInteger(ib):
        fail("E-ARRAY-INDEX", s.curMod.file, idxNode.line, idxNode.col,
             "индекс массива должен быть целым, получен " & typeName(it))
      if idxNode.kind == nkIntLit and
         (idxNode.intVal < 0 or idxNode.intVal >= int64(ot.arrayLen)):
        fail("E-ARRAY-BOUNDS", s.curMod.file, idxNode.line, idxNode.col,
             "индекс " & $idxNode.intVal & " вне диапазона 0.." &
             $(ot.arrayLen - 1))
    n.typ = ot.elem
  of nkArrayLit:
    if n.elems.len == 0:
      fail("E-ARRAY-LIT", s.curMod.file, n.line, n.col,
           "пустой литерал массива не поддерживается",
           "объявите тип и перечислите значения: let a: array[N, T] = [..]")
    let elemType = s.analExpr(n.elems[0])
    for i in 1 ..< n.elems.len:
      let et = s.analExprExpected(n.elems[i], elemType)
      if not sameType(et, elemType):
        fail("E-ARRAY-LIT", s.curMod.file, n.elems[i].line, n.elems[i].col,
             "элементы литерала должны быть одного типа: " &
             typeName(elemType) & " и " & typeName(et),
             "укажите тип: let a: array[N, " & typeName(elemType) & "] = [..]")
    n.typ = s.makeArrayType(elemType, n.elems.len, nil, n)
  of nkArrayType:
    fail("E-TYPE", s.curMod.file, n.line, n.col,
         "тип " & typeName(s.typeFromNode(n)) & " использован как значение")
  of nkCast:
    let target = s.typeFromNode(n.castTypeNode)
    n.typeRef = target
    if target.kind in {tyVoid, tyResult, tyTask, tyError, tyErrorCode,
                       tyConcept, tyUnknown}:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "cast в " & typeName(target) & " не поддерживается",
           "cast — побитовая реинтерпретация значения известного размера")
    let src = s.analExpr(n.castOperand)
    if src.kind in {tyVoid, tyResult, tyTask, tyError, tyErrorCode,
                    tyConcept, tyUnknown}:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "cast из " & typeName(src) & " не поддерживается",
           "разверните !T через try, затем cast")
    let ss = staticSizeOf(src)
    let ts = staticSizeOf(target)
    if ss >= 0 and ts >= 0 and ss != ts:
      fail("E-CAST-SIZE", s.curMod.file, n.line, n.col,
           "cast: размеры не совпадают (" & $ss & " и " & $ts & " байт)",
           "для преобразования значения используйте " & typeName(target) &
           "(x); cast — побитовая реинтерпретация")
    n.typ = target
  of nkAddr:
    # `addr x` / `unsafeAddr x`: адрес места. Адресуемы переменная, поле,
    # элемент массива и `p[]`; адрес временного значения запрещён (висячий).
    let operand = n.addrOperand
    let t = s.analExpr(operand)
    if not addressable(operand):
      fail("E-NOT-ADDRESSABLE", s.curMod.file, n.line, n.col,
           (if n.addrUnsafe: "unsafeAddr" else: "addr") &
           " требует адресуемое выражение",
           "адрес берётся у переменной, поля, элемента массива или p[]; " &
           "временное значение сначала сохраните в переменной")
    let root = lvalueRoot(operand)
    if root != nil and root.symId >= 0 and root.symId < s.prog.syms.len:
      let rs = s.prog.syms[root.symId]
      if rs.kind == skConst:
        fail("E-NOT-ADDRESSABLE", s.curMod.file, n.line, n.col,
             "у константы нет адреса: " & rs.name,
             "адрес есть только у значений времени исполнения")
      if rs.kind == skProc:
        fail("E-NOT-ADDRESSABLE", s.curMod.file, n.line, n.col,
             "у процедуры нет адресуемого слота: " & rs.name,
             "адрес функции — cast[pointer](" & rs.name & ")")
    if not n.addrUnsafe and not s.isMutableLvalue(operand):
      fail("E-IMMUTABLE", s.curMod.file, n.line, n.col,
           "addr требует изменяемое значение",
           "для адреса неизменяемого значения используйте unsafeAddr")
    n.typ = ptrTo(t)
  else:
    fail("E-PARSE", s.curMod.file, n.line, n.col, "неожиданный узел выражения")
  n.typ

proc analExpr(s: Sema; n: AstNode): Type =
  let t = s.analExprRaw(n)
  n.typ = t
  if s.autoTryDepth > 0 and s.preserveResult == 0 and t.kind == tyResult:
    n.autoTry = true
    n.autoResultType = t
    n.typ = t.elem
    # Неявная точка выхода (Н8): только тело {.propagate.}-функции вне явных
    # `try:`-регионов. Операнды `try`/`catch` сюда не попадают (preserveResult).
    if s.procSym != nil and s.procSym.propagate and s.tryRegionDepth == 0:
      var callee = ""
      var isCall = false
      case n.kind
      of nkCall:
        isCall = true
        callee = if n.callee.kind == nkIdent: n.callee.name else: "call"
      of nkAwait:
        callee = "await"
      else:
        callee = "expression"
      s.recordPropSite(n, pkAutoTry, callee, isCall, typeName(t))
    return t.elem
  t

proc exprHasExplicitTry(n: AstNode): bool =
  ## Есть ли в выражении явный `try expr` (не `try:`-регион).
  if n == nil:
    return false
  if n.kind == nkTry:
    return true
  if n.kind in {nkTryBlock, nkBlock, nkProcDecl}:
    return false
  for c in children(n):
    if exprHasExplicitTry(c):
      return true
  false

proc stmtHasExplicitTry(n: AstNode): bool =
  ## Инструкция-член серии try: её значение содержит явный `try expr`.
  ## Управляющие конструкции, defer/errdefer и `try:`-регион серию рвут.
  if n == nil:
    return false
  case n.kind
  of nkTry:
    true
  of nkLet, nkVar:
    exprHasExplicitTry(n.init)
  of nkAssign:
    exprHasExplicitTry(n.rhs)
  of nkReturn, nkDiscard:
    exprHasExplicitTry(n.value)
  else:
    false

proc analStmt(s: Sema; n: AstNode) =
  case n.kind
  of nkBlock:
    if n.blockDomain != nil:
      fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
           "блок in ...: синтаксис доменов ещё не подключён к семантике",
           "используйте {.pool.} до завершения этапа 1")
    s.push()
    var runStart: AstNode = nil
    var runReported = false
    for st in n.stmts:
      s.analStmt(st)
      # Линт --lint: 2+ подряд инструкции с явным try в обычной !T-функции
      # (вне {.propagate.} и try:-региона) — предложить блок try:.
      let member = s.autoTryDepth == 0 and s.tryRegionDepth == 0 and
                   stmtHasExplicitTry(st)
      if member:
        if runStart == nil:
          runStart = st
          runReported = false
        elif not runReported:
          s.recordPropSite(runStart, pkTrySequence, "", false, "")
          runReported = true
      else:
        runStart = nil
        runReported = false
    s.pop()
  of nkConst:
    s.declareConstDecl(n, false)
  of nkLet, nkVar:
    if n.isDomainDecl:
      if n.kind != nkLet:
        fail("E-POOL", s.curMod.file, n.line, n.col,
             "домен объявляется через let, а не var")
      let coresRaw = if s.prog.opts.nproc > 0: s.prog.opts.nproc
                     else: countProcessors()
      let cores = if coresRaw > 0: coresRaw else: 1
      var specKind = n.domainSpecKind
      var specNode = n.domainSpec
      if specKind == "ident":
        let cs = s.lookup(specNode.name)
        if cs == nil or cs.kind != skConst:
          fail("E-POOL", s.curMod.file, n.line, n.col,
               "domain: ожидается cpu, литерал или const-спецификация",
               "объявите const со строкой cpu/N/N% или числом доменов")
        if cs.constKind == ckString:
          let sn = newNode(nkStrLit, n.line, n.col)
          sn.strVal = cs.constStr
          specNode = sn
          specKind = "string"
        elif cs.constKind == ckInt:
          let sn = newNode(nkIntLit, n.line, n.col)
          sn.intVal = cs.constInt
          specNode = sn
          specKind = "number"
        else:
          fail("E-POOL", s.curMod.file, n.line, n.col,
               "domain: const-спецификация должна быть строкой или целым")
      if specKind == "expr":
        if specNode.kind == nkIntLit:
          specKind = "number"
        elif specNode.kind == nkStrLit:
          specKind = "string"
        elif specNode.kind == nkIdent and specNode.name == "cpu":
          specKind = "cpu"
        else:
          let et = s.analExprExpected(n.init, s.builtins["int"])
          if et.kind != tyInt:
            fail("E-TYPE", s.curMod.file, n.line, n.col,
                 "domain(...) ожидает int, получено " & typeName(et))
          for d in s.prog.domainPools:
            if d.name == n.varName:
              fail("E-POOL", s.curMod.file, n.line, n.col,
                   "домен '" & n.varName & "' уже объявлен")
            if d.dynamic:
              fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
                   "поддерживается только один динамический домен")
          var existing = 0
          var seen: seq[string]
          for m in s.prog.modules:
            if m.poolName.len > 0 and m.poolName notin seen:
              seen.add m.poolName
              inc existing
          var base = 1 + existing
          for d in s.prog.domainPools:
            base += d.count
          let sym = Symbol(kind: skLet, name: n.varName, typ: s.builtins["int"],
                           node: n, modulePath: s.curMod.path,
                           isPool: true, poolDynamic: true, poolCount: 0,
                           poolBase: base)
          discard s.addSym(sym)
          if s.scopes[^1].hasOwn(n.varName):
            fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
                 "повторное объявление: " & n.varName)
          s.define(sym)
          n.symId = sym.id
          n.typ = sym.typ
          n.init.typ = sym.typ
          s.prog.domainPools.add DomainDecl(name: n.varName, count: 0, size: 1,
                                            file: s.curMod.file, line: n.line,
                                            symId: sym.id, dynamic: true)
          return
      var count = 0
      case specKind
      of "number":
        count = int(specNode.intVal)
      of "percent":
        let pct = int(specNode.intVal)
        if pct < 1:
          fail("E-POOL", s.curMod.file, n.line, n.col,
               "процент домена должен быть положительным")
        count = max(1, (cores * pct + 50) div 100)
      of "cpu":
        count = cores
      of "string":
        let txt = specNode.strVal.strip()
        if txt == "cpu":
          count = cores
        elif txt.endsWith("%"):
          var pct = 0
          try:
            pct = parseInt(txt[0 ..< txt.len - 1].strip())
          except ValueError:
            fail("E-POOL", s.curMod.file, n.line, n.col,
                 "некорректная спецификация домена: '" & txt & "'",
                 "ожидается cpu, N или N%")
          if pct < 1:
            fail("E-POOL", s.curMod.file, n.line, n.col,
                 "процент домена должен быть положительным")
          count = max(1, (cores * pct + 50) div 100)
        else:
          try:
            count = parseInt(txt)
          except ValueError:
            fail("E-POOL", s.curMod.file, n.line, n.col,
                 "некорректная спецификация домена: '" & txt & "'",
                 "ожидается cpu, N или N%")
      else:
        fail("E-POOL", s.curMod.file, n.line, n.col,
             "неизвестная спецификация домена")
      if count < 1 or count > 63:
        fail("E-POOL", s.curMod.file, n.line, n.col,
             "размер домена должен быть в диапазоне 1..63")
      for d in s.prog.domainPools:
        if d.dynamic:
          fail("E-UNSUPPORTED", s.curMod.file, n.line, n.col,
               "динамическое объявление domain должно быть последним")
      var prevDecl: DomainDecl
      var hasPrev = false
      for d in s.prog.domainPools:
        if d.name == n.varName:
          prevDecl = d
          hasPrev = true
          break
      var base = 0
      if hasPrev:
        if prevDecl.count != count:
          fail("E-POOL", s.curMod.file, n.line, n.col,
               "домен '" & n.varName & "' объявлен с разными размерами: " &
                 $prevDecl.count & " (" & prevDecl.file & ":" & $prevDecl.line &
                 ") и " & $count,
               "одноимённые домены должны иметь одинаковый размер")
        if prevDecl.symId >= 0 and prevDecl.symId < s.prog.syms.len:
          base = s.prog.syms[prevDecl.symId].poolBase
      else:
        var existing = 0
        var seen: seq[string]
        for m in s.prog.modules:
          if m.poolName.len > 0 and m.poolName notin seen:
            seen.add m.poolName
            inc existing
        base = 1 + existing
        for d in s.prog.domainPools:
          base += d.count
      let sym = Symbol(kind: skLet, name: n.varName, typ: s.builtins["int"],
                       node: n, modulePath: s.curMod.path,
                       isPool: true, poolCount: count, poolBase: base)
      discard s.addSym(sym)
      if s.scopes[^1].hasOwn(n.varName):
        fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
             "повторное объявление: " & n.varName)
      s.define(sym)
      n.symId = sym.id
      n.typ = s.builtins["int"]
      n.init.typ = s.builtins["int"]
      if not hasPrev:
        s.prog.domainPools.add DomainDecl(name: n.varName, count: count, size: 1,
                                          file: s.curMod.file, line: n.line,
                                          symId: sym.id)
      return
    var typ: Type
    var initType: Type
    if n.varTypeNode != nil:
      typ = s.typeFromNode(n.varTypeNode)
      initType = s.analExprExpected(n.init, typ)
      if not sameOrCoerce(initType, typ):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "инициализатор типа " & typeName(initType) & " не совпадает с " &
             typeName(typ))
    else:
      initType = s.analExpr(n.init)
      typ = initType
    if typ.kind == tyVoid:
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "нельзя объявить переменную типа void")
    let kind = if n.kind == nkLet: skLet else: skVar
    let sym = Symbol(kind: kind, name: n.varName, typ: typ, node: n)
    discard s.addSym(sym)
    if s.scopes[^1].hasOwn(n.varName):
      fail("E-DUP-SYMBOL", s.curMod.file, n.line, n.col,
           "повторное объявление: " & n.varName)
    s.define(sym)
    n.symId = sym.id
    n.typ = typ
    if typ.kind == tyTask:
      if n.kind == nkVar:
        fail("E-AWAIT-ONCE", s.curMod.file, n.line, n.col,
             "хендл задачи '" & n.varName & "' не может быть var",
             "задача линейна: объявляйте хендл через let и ожидайте один раз")
      s.taskLets.add sym.id
  of nkIf:
    let condType = s.analExpr(n.cond)
    if condType.kind != tyBool:
      fail("E-TYPE", s.curMod.file, n.cond.line, n.cond.col,
           "if требует bool, получен " & typeName(condType))
    inc s.controlDepth
    s.analStmt(n.thenBody)
    if n.elseBody != nil:
      s.analStmt(n.elseBody)
    dec s.controlDepth
    n.typ = s.builtins["void"]
  of nkWhile:
    let condType = s.analExpr(n.whileCond)
    if condType.kind != tyBool:
      fail("E-TYPE", s.curMod.file, n.whileCond.line, n.whileCond.col,
           "while требует bool, получен " & typeName(condType))
    inc s.loopDepth
    inc s.controlDepth
    s.analStmt(n.whileBody)
    dec s.controlDepth
    dec s.loopDepth
    n.typ = s.builtins["void"]
  of nkFor:
    let itType = s.analExpr(n.forExpr)
    let info = s.collectionInfo(itType)
    n.forKind = info.kind
    n.forElemType = info.elem
    if info.kind == fkIterator:
      let found = s.iteratorNext(itType, n)
      n.forNextSym = found.nextSym.id
      n.forElemType = found.elem
    elif n.forElemType == nil:
      fail("E-FOR-COLLECTION", s.curMod.file, n.line, n.col,
           "не удалось определить тип элемента коллекции")
    s.push()
    let vs = Symbol(kind: skLet, name: n.forName, typ: n.forElemType,
                    modulePath: s.curMod.path)
    discard s.addSym(vs)
    s.define(vs)
    n.forVarSym = vs.id
    inc s.loopDepth
    inc s.controlDepth
    s.analStmt(n.forBody)
    dec s.controlDepth
    dec s.loopDepth
    s.pop()
    n.typ = s.builtins["void"]
  of nkCase:
    let selType = s.analExpr(n.caseSelector)
    if not isScalarComparable(selType):
      fail("E-CASE-TYPE", s.curMod.file, n.caseSelector.line,
           n.caseSelector.col,
           "case не поддерживает тип " & typeName(selType),
           "допустимы int/intN/char/Rune/bool/string/enum")
    var seenElse = false
    for arm in n.caseArms:
      if arm.armIsElse:
        if seenElse:
          fail("E-PARSE", s.curMod.file, arm.line, arm.col,
               "повторный 'else' в case")
        seenElse = true
      else:
        if seenElse:
          fail("E-PARSE", s.curMod.file, arm.line, arm.col,
               "ветка 'of' после 'else' в case")
        for pat in arm.armPatterns:
          let pt = s.analExprExpected(pat, selType)
          if not sameType(pt, selType):
            fail("E-CASE-TYPE", s.curMod.file, pat.line, pat.col,
                 "значение ветки типа " & typeName(pt) &
                 " не совпадает с селектором " & typeName(selType))
          if not s.isConstPattern(pat):
            fail("E-CASE-PATTERN", s.curMod.file, pat.line, pat.col,
                 "значение ветки case должно быть константой",
                 "допустимы литералы, const и члены enum")
      inc s.controlDepth
      s.analStmt(arm.armBody)
      dec s.controlDepth
    n.typ = s.builtins["void"]
  of nkBreak, nkContinue:
    if s.loopDepth == 0:
      fail("E-LOOP-CONTROL", s.curMod.file, n.line, n.col,
           (if n.kind == nkBreak: "break" else: "continue") &
           " допустим только внутри while/for")
    n.typ = s.builtins["void"]
  of nkDefer:
    if s.controlDepth > 0:
      fail("E-DEFER-CONTROL", s.curMod.file, n.line, n.col,
           "defer внутри if/while/for не поддерживается",
           "вынесите defer на уровень процедуры")
    inc s.inDefer
    s.analStmt(n.deferBody)
    dec s.inDefer
    n.typ = s.builtins["void"]
  of nkErrdefer:
    if s.controlDepth > 0:
      fail("E-DEFER-CONTROL", s.curMod.file, n.line, n.col,
           "errdefer внутри if/while/for не поддерживается",
           "вынесите errdefer на уровень процедуры")
    inc s.inDefer
    s.analStmt(n.edBody)
    dec s.inDefer
    n.typ = s.builtins["void"]
  of nkAssign:
    let lt = s.analExpr(n.lhs)
    let rt = s.analExprExpected(n.rhs, lt)
    if not sameOrCoerce(rt, lt):
      fail("E-TYPE", s.curMod.file, n.line, n.col,
           "присваивание " & typeName(rt) & " в " & typeName(lt))
    if not s.isMutableLvalue(n.lhs):
      let r = lvalueRoot(n.lhs)
      var code = "E-NOT-ADDRESSABLE"
      var msg = "слева от '=' должно быть изменяемое место"
      if r != nil and r.symId >= 0 and r.symId < s.prog.syms.len:
        let rs = s.prog.syms[r.symId]
        if rs.kind in {skLet, skParam, skConst} and not rs.byRef:
          code = "E-IMMUTABLE"
          msg = "нельзя изменять неизменяемое значение: " & rs.name
      fail(code, s.curMod.file, n.line, n.col, msg)
    n.typ = s.builtins["void"]
  of nkReturn:
    if s.inDefer > 0:
      fail("E-DEFER-CTRL", s.curMod.file, n.line, n.col,
           "return внутри defer запрещён")
    let ret = s.procSym.typ.ret
    if ret.kind == tyResult:
      if ret.elem.kind == tyVoid:
        if n.value != nil:
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               "функция !void не возвращает значение")
      else:
        if n.value == nil:
          fail("E-MISSING-RETURN", s.curMod.file, n.line, n.col,
               "нужно вернуть значение типа " & typeName(ret.elem))
        inc s.preserveResult
        let vt = s.analExprExpected(n.value, ret.elem)
        dec s.preserveResult
        if not sameOrCoerce(vt, ret.elem) and not sameType(vt, ret):
          fail("E-TYPE", s.curMod.file, n.line, n.col,
               "возвращается " & typeName(vt) & ", ожидался " &
               typeName(ret.elem) & " или " & typeName(ret))
    else:
      if n.value == nil:
        fail("E-MISSING-RETURN", s.curMod.file, n.line, n.col,
             "нужно вернуть значение типа " & typeName(ret))
      inc s.preserveResult
      let vt = s.analExprExpected(n.value, ret)
      dec s.preserveResult
      if not sameOrCoerce(vt, ret):
        fail("E-TYPE", s.curMod.file, n.line, n.col,
             "возвращается " & typeName(vt) & ", ожидался " & typeName(ret))
    n.typ = s.builtins["void"]
  of nkDiscard:
    let t = s.analExpr(n.value)
    if t.kind == tyResult:
      fail("E-UNHANDLED-RESULT", s.curMod.file, n.line, n.col,
           "discard не обрабатывает !T; используйте try или catch:",
           "catch: будет в v0.2")
    n.typ = s.builtins["void"]
  else:
    let t = s.analExpr(n)
    if t.kind == tyResult:
      fail("E-UNHANDLED-RESULT", s.curMod.file, n.line, n.col,
           "результат !T не обработан: используйте try")
    if t.kind != tyVoid:
      fail("E-DISCARD-REQUIRED", s.curMod.file, n.line, n.col,
           "значение типа " & typeName(t) & " не использовано; нужен discard")

proc isValueExprKind(k: NodeKind): bool =
  k in {nkIdent, nkIntLit, nkFloatLit, nkStrLit, nkCharLit, nkBoolLit, nkCall,
        nkField, nkUnary, nkBinary, nkTry, nkTryBlock, nkCatch, nkAwait,
        nkSpawn, nkDeref, nkArrayLit, nkIndex, nkCast, nkAddr}

proc analTryBlock(s: Sema; n: AstNode): Type =
  s.procHasTry = true
  if s.procSym.isNil or s.procSym.typ.ret.kind != tyResult:
    fail("E-TRY-NO-RESULT", s.curMod.file, n.line, n.col,
         "try: требует, чтобы процедура возвращала !T")
  let body = n.tryBody
  s.push()
  inc s.autoTryDepth
  inc s.tryRegionDepth
  var lastType = s.builtins["void"]
  if body.kind == nkBlock:
    for i, st in body.stmts:
      let last = i == body.stmts.len - 1
      if last and isValueExprKind(st.kind):
        lastType = s.analExpr(st)
      else:
        s.analStmt(st)
        if last:
          lastType = s.builtins["void"]
  dec s.autoTryDepth
  dec s.tryRegionDepth
  s.pop()
  n.typ = lastType
  result = lastType

proc isPanicCall(s: Sema; n: AstNode): bool =
  n.kind == nkCall and n.symId >= 0 and n.symId < s.prog.syms.len and
    s.prog.syms[n.symId].builtin == "panic"

proc analyzeCatchArms(s: Sema; n: AstNode; elem: Type) =
  ## Ветки `catch:`: и для постфиксной формы, и для региона.
  ## При коллекторе мультиошибок фазы 2 ошибки веток/catch копятся (ckCatch,
  ## коды error.X — ckErrCode) и разбор веток продолжается.
  var seen: seq[int32]
  var hasElse = false
  inc s.catchDepth
  for i, arm in n.catchArms:
    if arm.isElse:
      if i != n.catchArms.len - 1:
        let e = newDiag("E-CATCH-ELSE", s.curMod.file, arm.line, arm.col,
             "else должен быть последней веткой catch")
        if not s.collectDiag(ckCatch, e):
          raiseDiag(e)
      hasElse = true
    else:
      let code = errorCodeFor(arm.patternName)
      if code < 0:
        let e = newDiag("E-ERROR-CODE", s.curMod.file, arm.line, arm.col,
                        "неизвестный код ошибки: error." & arm.patternName,
                        "допустимо: " & canonicalErrorNames())
        let cand = closestErrorName(arm.patternName)
        if cand.len > 0:
          e.fixits.add newFixit(s.curMod.file, arm.line, arm.col, arm.line,
                                arm.col + arm.patternName.len, cand)
        if not s.collectDiag(ckErrCode, e):
          raiseDiag(e)
        arm.errorCode = 0
      else:
        if code in seen:
          let e = newDiag("E-DUP-CATCH", s.curMod.file, arm.line, arm.col,
               "повторный паттерн error." & arm.patternName)
          if not s.collectDiag(ckCatch, e):
            raiseDiag(e)
        else:
          seen.add code
        arm.errorCode = code
    let act = arm.action
    if act.kind != nkPropagate:
      s.procHasRealCatch = true
    if act.kind == nkPropagate:
      if s.procSym.isNil or s.procSym.typ.ret.kind != tyResult:
        let e = newDiag("E-CATCH-PROPAGATE", s.curMod.file, act.line, act.col,
             "else => propagate допустим только в функции, возвращающей !T")
        if not s.collectDiag(ckCatch, e):
          raiseDiag(e)
      act.typ = s.builtins["void"]
      act.diverges = true
    elif act.kind in {nkBreak, nkContinue, nkReturn}:
      s.analStmt(act)
      act.diverges = true
    elif act.kind == nkBlock:
      if elem.kind != tyVoid:
        let e = newDiag("E-TYPE", s.curMod.file, act.line, act.col,
             "ветка catch со значением не может быть блоком",
             "используйте try: ... catch: как оператор")
        if not s.collectDiag(ckCatch, e):
          raiseDiag(e)
      s.analStmt(act)
      act.typ = s.builtins["void"]
    else:
      let at = s.analExpr(act)
      if isPanicCall(s, act):
        act.diverges = true
      elif elem.kind == tyVoid:
        if at.kind != tyVoid:
          let e = newDiag("E-TYPE", s.curMod.file, act.line, act.col,
               "ветка catch для !void должна давать void")
          if not s.collectDiag(ckCatch, e):
            raiseDiag(e)
      else:
        if not sameType(at, elem):
          let e = newDiag("E-TYPE", s.curMod.file, act.line, act.col,
               "ветка catch даёт " & typeName(at) & ", ожидался " &
               typeName(elem))
          if not s.collectDiag(ckCatch, e):
            raiseDiag(e)
  dec s.catchDepth
  if not hasElse and (s.procSym.isNil or
                      s.procSym.typ.ret.kind != tyResult):
    let e = newDiag("E-CATCH-COVERAGE", s.curMod.file, n.line, n.col,
         "catch без else в функции без !T не покрывает все ошибки",
         "добавьте else => panic(...) или верните !T")
    if not s.collectDiag(ckCatch, e):
      raiseDiag(e)
  elif not hasElse:
    # Неявный выход (Н8): непокрытые коды уходят вызывающему.
    s.recordPropSite(n, pkCatchNoElse, "", false,
                     typeName(n.catchOperand.typ))

proc analCatchRegion(s: Sema; n: AstNode): Type =
  ## `try: ... catch:` — регион: проверки внутри блока ведут в обработчик.
  let body = n.catchOperand.tryBody
  s.push()
  inc s.autoTryDepth
  inc s.tryRegionDepth
  if body != nil:
    if body.kind == nkBlock:
      for st in body.stmts:
        s.analStmt(st)
    else:
      s.analStmt(body)
  dec s.autoTryDepth
  dec s.tryRegionDepth
  s.pop()
  n.catchOperand.typ = s.builtins["void"]
  s.analyzeCatchArms(n, s.builtins["void"])
  n.typ = s.builtins["void"]
  result = n.typ

proc analCatch(s: Sema; n: AstNode): Type =
  if n.catchOperand.kind == nkTryBlock:
    return s.analCatchRegion(n)
  inc s.preserveResult
  let t = s.analExpr(n.catchOperand)
  dec s.preserveResult
  if t.kind != tyResult:
    fail("E-TYPE", s.curMod.file, n.catchOperand.line, n.catchOperand.col,
         "catch применяется только к !T, получен " & typeName(t))
  let elem = t.elem
  s.analyzeCatchArms(n, elem)
  n.typ = elem
  result = elem

proc ownsResources(t: Type; depth = 0): bool =
  ## True, если для значения типа t допустим `destroy` и тип способен
  ## чем-то владеть: string, Seq, Buffer, object с владеющими полями или
  ## пользовательский {.destructor.}. Slice/ptr/pointer и importc-типы без
  ## деструктора владения не дают.
  if t == nil or depth > 32:
    return false
  if t.kind in {tyString, tyWString}:
    return true
  if t.kind == tyArray:
    return ownsResources(t.elem, depth + 1)
  if t.kind != tyObject:
    return false
  if t.destructorCName.len > 0:
    return true
  if t.opaque:
    return false
  if t.name.startsWith("Slice[") and t.ownerModule.endsWith("core/slice"):
    return false
  if t.name.startsWith("Seq[") and t.ownerModule.endsWith("core/seq"):
    return true
  if t.name == "Buffer" and t.ownerModule.endsWith("core/slice"):
    return true
  for f in t.fields:
    if ownsResources(f.typ, depth + 1):
      return true
  false

proc isViewType(t: Type): bool =
  ## Тип-«взгляд» без владения: срез или указатель.
  if t == nil:
    return false
  if t.kind in {tyPtr, tyPointer}:
    return true
  t.kind == tyObject and t.name.startsWith("Slice[") and
    t.ownerModule.endsWith("core/slice")

proc rootIdentOf(n: AstNode): AstNode =
  ## Корневой nkIdent пути x, x.f, p[]; nil для произвольного выражения.
  var cur = n
  while cur != nil:
    case cur.kind
    of nkField:
      if cur.qualified:
        return nil
      cur = cur.obj
    of nkIndex:
      cur = cur.indexObj
    of nkDeref:
      cur = cur.derefObj
    of nkTry:
      cur = cur.operand
    of nkIdent:
      return cur
    else:
      return nil
  nil

proc mentionsSym(n: AstNode; ids: Table[int, AstNode]): bool =
  if n == nil:
    return false
  if n.kind == nkIdent and ids.hasKey(n.symId):
    return true
  for c in children(n):
    if mentionsSym(c, ids):
      return true
  false

proc autodestroyEscape(s: Sema; n, root: AstNode; ids: Table[int, AstNode];
                       place: string) =
  ## Диагностика случая, когда автоуничтожаемое значение покидает процедуру.
  let rt = n.typ
  if isViewType(rt) and mentionsSym(n, ids):
    fail("E-AUTODESTROY-ESCAPE", s.curMod.file, n.line, n.col,
         place & ": значение типа " & typeName(rt) & " смотрит в локальное " &
         "значение, которое {.autodestroy.} уничтожит при выходе",
         "уберите {.autodestroy.} из процедуры или верните копию данных")
  elif root != nil and ids.hasKey(root.symId) and ownsResources(rt):
    fail("E-AUTODESTROY-ESCAPE", s.curMod.file, n.line, n.col,
         place & ": локальное значение '" & root.name & "' помечено " &
         "{.autodestroy.}, но передаётся наружу",
         "уберите {.autodestroy.} из процедуры, иначе значение будет " &
         "уничтожено до использования вызывающим кодом")

proc checkAutodestroyEscapes(s: Sema; n: AstNode;
                             ids: Table[int, AstNode]) =
  ## Проверяет, что утверждение {.autodestroy.} выполнимо: значения не
  ## копируются, не передаются наружу и не уничтожаются дважды.
  if n == nil:
    return
  case n.kind
  of nkReturn:
    if n.value != nil:
      s.autodestroyEscape(n.value, rootIdentOf(n.value), ids,
                          "return")
  of nkSpawn:
    if n.spawnCall != nil:
      for a in n.spawnCall.args:
        s.autodestroyEscape(a, rootIdentOf(a), ids, "spawn")
  of nkLet, nkVar:
    if n.init != nil:
      let root = rootIdentOf(n.init)
      if root != nil and ids.hasKey(root.symId) and ownsResources(n.init.typ):
        fail("E-AUTODESTROY-ALIAS", s.curMod.file, n.line, n.col,
             "'" & n.varName & "' получает поверхностную копию '" & root.name &
             "', у которой уже есть владелец",
             "копия разделяет хранилище: {.autodestroy.} освободит его " &
             "дважды; уберите {.autodestroy.} из процедуры")
  of nkAssign:
    if n.rhs != nil:
      let root = rootIdentOf(n.rhs)
      if root != nil and ids.hasKey(root.symId) and ownsResources(n.rhs.typ):
        fail("E-AUTODESTROY-ASSIGN", s.curMod.file, n.line, n.col,
             "владение значением '" & root.name & "' передаётся присваиванием, " &
             "но {.autodestroy.} освободит его при выходе",
             "уберите {.autodestroy.} из процедуры: иначе поле (или " &
             "переменная) получит висячий указатель")
  of nkNamedField:
    if n.namedValue != nil:
      let root = rootIdentOf(n.namedValue)
      if root != nil and ids.hasKey(root.symId) and
         ownsResources(n.namedValue.typ):
        fail("E-AUTODESTROY-ASSIGN", s.curMod.file, n.line, n.col,
             "значение '" & root.name & "' копируется в поле конструктора, " &
             "но {.autodestroy.} освободит его при выходе",
             "уберите {.autodestroy.} из процедуры или стройте объект из " &
             "свежих данных")
  else:
    discard
  for c in children(n):
    s.checkAutodestroyEscapes(c, ids)

proc makeDestroyDefer(s: Sema; decl: AstNode): AstNode =
  ## Синтезирует `defer: <decl>.destroy()` для объявления decl.
  let recv = newNode(nkIdent, decl.line, decl.col)
  recv.name = decl.varName
  recv.symId = decl.symId
  recv.typ = decl.typ
  let recvArg = newNode(nkIdent, decl.line, decl.col)
  recvArg.name = decl.varName
  recvArg.symId = decl.symId
  recvArg.typ = decl.typ
  let callee = newNode(nkField, decl.line, decl.col)
  callee.obj = recv
  callee.fieldName = "destroy"
  let call = newNode(nkCall, decl.line, decl.col)
  call.callee = callee
  call.args = @[recvArg]
  call.symId = s.builtinDestroy.id
  call.typeRef = decl.typ
  call.typ = s.builtins["void"]
  let body = newNode(nkBlock, decl.line, decl.col)
  body.stmts = @[call]
  body.typ = s.builtins["void"]
  result = newNode(nkDefer, decl.line, decl.col)
  result.deferBody = body
  result.typ = s.builtins["void"]

proc applyAutodestroy(s: Sema; sym: Symbol) =
  ## {.autodestroy.}: вставляет `defer: <x>.destroy()` сразу после объявления
  ## каждого локального значения владеющего типа на верхнем уровне тела.
  let body = sym.node.body
  if body == nil or body.kind != nkBlock:
    return
  var ids = initTable[int, AstNode]()
  for st in body.stmts:
    if st.kind in {nkLet, nkVar} and st.symId >= 0 and ownsResources(st.typ):
      ids[st.symId] = st
  if ids.len == 0:
    return
  s.checkAutodestroyEscapes(body, ids)
  var outStmts: seq[AstNode]
  for st in body.stmts:
    outStmts.add st
    if st.kind in {nkLet, nkVar} and ids.hasKey(st.symId):
      outStmts.add s.makeDestroyDefer(st)
  body.stmts = outStmts

proc analyzeProcBody(s: Sema; sym: Symbol) =
  let m = s.findModule(sym.modulePath)
  if m == nil:
    fail("E-INTERNAL", s.prog.entry.file, sym.node.line, sym.node.col,
         "модуль процедуры не найден: " & sym.modulePath)
  s.curMod = m
  s.procSym = sym
  s.typeEnv = sym.typeEnv
  s.scopes = @[newScope(m.scope)]
  for i, p in sym.node.params:
    let ps = sym.paramSyms[i]
    if s.scopes[^1].hasOwn(ps.name):
      fail("E-DUP-SYMBOL", m.file, p.line, p.col,
           "повторяющийся параметр: " & ps.name)
    s.scopes[^1].define(ps)
  s.inDefer = 0
  s.loopDepth = 0
  s.controlDepth = 0
  s.autoTryDepth = 0
  s.preserveResult = 0
  s.tryRegionDepth = 0
  s.procHasTry = false
  s.procHasRealCatch = false
  s.taskAwait = initTable[int, int]()
  s.taskLets = @[]
  let oldDepth = s.monoDepth
  s.monoDepth = sym.monoDepth
  if sym.propagate:
    if sym.typ.ret.kind != tyResult:
      fail("E-PROPAGATE-RET", m.file, sym.node.line, sym.node.col,
           "{.propagate.} требует процедуру, возвращающую !T")
    s.autoTryDepth = 1
  s.analStmt(sym.node.body)
  # Каждый хендл задачи обязан быть ожидан ровно один раз (или отсоединён
  # через `discard spawn`, тогда хендла нет вовсе).
  for hid in s.taskLets:
    if s.taskAwait.getOrDefault(hid, 0) == 0:
      let hs = s.prog.syms[hid]
      fail("E-AWAIT-ONCE", s.curMod.file, hs.node.line, hs.node.col,
           "хендл задачи '" & hs.name & "' не ожидается",
           "используйте 'await' или 'discard spawn ...' для фоновой задачи")
  # Линт --lint: процедура без реальной обработки ошибок (только try и
  # проброс) — вместо try предлагаем {.propagate.}. main не трогаем: у него
  # нет вызывающего, а ошибки уходят рантайму.
  if sym.kind == skProc and sym.typ.ret.kind == tyResult and
     not sym.propagate and sym.name != "main" and
     s.procHasTry and not s.procHasRealCatch:
    var kept: seq[PropSite]
    for site in s.prog.propSites:
      if site.procSymId == sym.id and
         site.kind in {pkTryNested, pkTrySequence, pkTryRedundant}:
        continue
      kept.add site
    s.prog.propSites = kept
    s.recordPropSite(sym.node, pkTryPropagate, "", false, typeName(sym.typ.ret))
  if sym.autoDestroy:
    s.applyAutodestroy(sym)
  s.autoTryDepth = 0
  s.monoDepth = oldDepth

proc analyzeModuleBodies(s: Sema; m: ModuleInfo) =
  s.curMod = m
  for stmt in m.ast.stmts:
    if stmt.kind == nkProcDecl and stmt.body != nil:
      let sym = s.prog.syms[stmt.symId]
      if sym.isGeneric:
        continue
      s.analyzeProcBody(sym)

proc findMain(s: Sema) =
  # Библиотеке (--lib) точка входа не нужна: её ABI — экспортируемые
  # процедуры входного модуля, main.c не генерируется.
  if s.prog.opts.lib:
    return
  let m = s.prog.entry
  var sym: Symbol = nil
  for stmt in m.ast.stmts:
    if stmt.kind == nkProcDecl and stmt.procName == "main":
      sym = s.prog.syms[stmt.symId]
  if sym.isNil:
    fail("E-MAIN-MISSING", m.file, 1, 1,
         "во входном модуле нет 'proc main'")
  if sym.typ.params.len != 0:
    fail("E-MAIN-MISSING", m.file, sym.node.line, sym.node.col,
         "main не должен принимать параметры")
  if sym.typ.ret.kind != tyResult or sym.typ.ret.elem.kind != tyVoid:
    fail("E-MAIN-MISSING", m.file, sym.node.line, sym.node.col,
         "main должен иметь тип '!void'")
  s.prog.entryMain = sym

proc computeTypeOrder(s: Sema) =
  var state = initTable[string, int]()
  var order: seq[Type]
  let all = s.prog.objectTypes

  proc visit(t: Type) =
    if t.opaque or t.isGeneric:
      return
    let key = t.cname
    let st = state.getOrDefault(key, 0)
    if st == 1:
      fail("E-TYPE", t.declFile, t.declLine, t.declCol,
           "циклическая вложенность объектов по значению: " & t.name,
           "разорвите цикл полем ptr " & t.name)
    if st == 2:
      return
    state[key] = 1
    for fld in t.fields:
      # По значению вкладываются объекты и массивы (в т.ч. массивы объектов):
      # C требует полный тип для поля-значения, поэтому порядок определения
      # должен быть топологическим.
      var stack = @[fld.typ]
      while stack.len > 0:
        let ft = stack.pop()
        if ft == nil:
          continue
        if ft.kind == tyArray:
          stack.add ft.elem
        elif ft.kind == tyObject and not ft.opaque and not ft.isGeneric:
          visit(ft)
    state[key] = 2
    order.add t

  for t in all:
    visit(t)
  s.prog.objectTypes = order

proc analyzeInto*(modules: seq[ModuleInfo]; opts: BuildOptions;
                  outProg: var Program; collectErrors = false;
                  collectKinds: set[CollectKind] = {ckArgType, ckCatch,
                                                     ckErrCode}): Program =
  ## Как analyze, но отдаёт Program наружу сразу после создания: драйвер при
  ## ошибке sema ещё видит накопленные propSites (warnings). При collectErrors
  ## (только автономная проверка cvn check) коллектор мультиошибок фазы 2
  ## копит ошибки видов из collectKinds и продолжает разбор.
  let prog = Program(modules: modules, opts: opts, syms: @[], procs: @[],
                     objectTypes: @[], procTypes: @[], arrayTypes: @[],
                     jsonTypes: @[], strings: @[], wstrings: @[],
                     errDiags: @[ErrDiag(origin: "", message: "")])
  outProg = prog
  if opts.threads == tmThreads:
    # Домены-пулы — часть fiber-исполнителя. Проверяем до разбора тел, чтобы
    # threads-модуль с {.pool.} не дошёл до анализа пулов.
    for m in modules:
      if m.poolName.len > 0:
        fail("E-POOL-THREADS", m.file, m.poolLine, 0,
             "домен-пул '" & m.poolName & "' несовместим с {.threads: threads.}",
             "в режиме threads домены не поддерживаются; синхронизация — " &
               "core/threads/sync")
  var s = Sema(prog: prog, builtins: makeBuiltins(),
               builtinSizes: initTable[string, Symbol](),
               typeCache: initTable[string, Type](),
               procCache: initTable[string, Symbol](),
               pending: @[],
               typeEnv: initTable[string, Type](), monoDepth: 0)
  s.collectErrors = collectErrors
  s.collectKinds = collectKinds
  let destroyType = newType(tyProc)
  destroyType.params = @[s.builtins["string"]]
  destroyType.ret = s.builtins["void"]
  let destroySym = Symbol(kind: skBuiltin, name: "destroy",
                          cname: "cvn_str_destroy",
                          typ: destroyType, builtin: "destroy")
  s.builtinDestroy = destroySym
  discard s.addSym(destroySym)

  let assertType = newType(tyProc)
  assertType.params = @[s.builtins["bool"]]
  assertType.ret = s.builtins["void"]
  let assertSym = Symbol(kind: skBuiltin, name: "assert",
                         cname: "cvn_rt_assert_fail", typ: assertType,
                         builtin: "assert")
  s.builtinAssert = assertSym
  discard s.addSym(assertSym)

  let panicType = newType(tyProc)
  panicType.params = @[s.builtins["string"]]
  panicType.ret = s.builtins["void"]
  let panicSym = Symbol(kind: skBuiltin, name: "panic",
                        cname: "cvn_panic", typ: panicType,
                        builtin: "panic")
  s.builtinPanic = panicSym
  discard s.addSym(panicSym)

  let printType = newType(tyProc)
  printType.params = @[s.builtins["string"]]
  printType.ret = s.builtins["void"]
  let printSym = Symbol(kind: skBuiltin, name: "print",
                        cname: "cvn_io_print_parts", typ: printType,
                        builtin: "print")
  s.builtinPrint = printSym
  discard s.addSym(printSym)

  let strDataType = newType(tyProc)
  strDataType.params = @[s.builtins["string"]]
  strDataType.ret = ptrTo(s.builtins["byte"])
  let strDataSym = Symbol(kind: skBuiltin, name: "stringData",
                          typ: strDataType, builtin: "stringData")
  s.builtinStrData = strDataSym
  discard s.addSym(strDataSym)

  let hashType = newType(tyProc)
  hashType.params = @[s.builtins["pointer"]]
  hashType.ret = s.builtins["int"]
  let hashSym = Symbol(kind: skBuiltin, name: "hash",
                       typ: hashType, builtin: "hash")
  s.builtinHash = hashSym
  discard s.addSym(hashSym)

  let ptrOffsetType = newType(tyProc)
  ptrOffsetType.params = @[s.builtins["pointer"], s.builtins["int"]]
  ptrOffsetType.ret = s.builtins["pointer"]
  let ptrOffsetSym = Symbol(kind: skBuiltin, name: "ptrOffset",
                            typ: ptrOffsetType, builtin: "ptrOffset")
  s.builtinPtrOffset = ptrOffsetSym
  discard s.addSym(ptrOffsetSym)

  let ptrAtType = newType(tyProc)
  ptrAtType.params = @[s.builtins["pointer"], s.builtins["int"]]
  let ptrAtSym = Symbol(kind: skBuiltin, name: "ptrAt",
                        typ: ptrAtType, builtin: "ptrAt")
  s.builtinPtrAt = ptrAtSym
  discard s.addSym(ptrAtSym)

  let ptrSetType = newType(tyProc)
  ptrSetType.params = @[s.builtins["pointer"], s.builtins["int"]]
  ptrSetType.ret = s.builtins["void"]
  let ptrSetSym = Symbol(kind: skBuiltin, name: "ptrSet",
                         typ: ptrSetType, builtin: "ptrSet")
  s.builtinPtrSet = ptrSetSym
  discard s.addSym(ptrSetSym)

  let ptrCastType = newType(tyProc)
  ptrCastType.params = @[s.builtins["pointer"]]
  ptrCastType.ret = s.builtins["pointer"]
  let ptrCastSym = Symbol(kind: skBuiltin, name: "ptrCast",
                          typ: ptrCastType, builtin: "ptrCast")
  s.builtinPtrCast = ptrCastSym
  discard s.addSym(ptrCastSym)

  let jsonEncodeSym = Symbol(kind: skBuiltin, name: "jsonEncode",
                             builtin: "jsonEncode")
  s.builtinJsonEncode = jsonEncodeSym
  discard s.addSym(jsonEncodeSym)
  let jsonDecodeSym = Symbol(kind: skBuiltin, name: "jsonDecode",
                             builtin: "jsonDecode")
  s.builtinJsonDecode = jsonDecodeSym
  discard s.addSym(jsonDecodeSym)
  let jsonFreeSym = Symbol(kind: skBuiltin, name: "jsonFree",
                           builtin: "jsonFree")
  s.builtinJsonFree = jsonFreeSym
  discard s.addSym(jsonFreeSym)
  let isNullSym = Symbol(kind: skBuiltin, name: "isNull",
                         builtin: "isNull")
  s.builtinIsNull = isNullSym
  discard s.addSym(isNullSym)
  let failSym = Symbol(kind: skBuiltin, name: "fail", builtin: "fail")
  s.builtinFail = failSym
  discard s.addSym(failSym)

  let errDetailSym = Symbol(kind: skBuiltin, name: "errorDetail",
                            builtin: "errorDetail")
  s.builtinErrDetail = errDetailSym
  discard s.addSym(errDetailSym)
  let errMessageSym = Symbol(kind: skBuiltin, name: "errorMessage",
                             builtin: "errorMessage")
  s.builtinErrMessage = errMessageSym
  discard s.addSym(errMessageSym)
  let errOriginSym = Symbol(kind: skBuiltin, name: "errorOrigin",
                            builtin: "errorOrigin")
  s.builtinErrOrigin = errOriginSym
  discard s.addSym(errOriginSym)

  for nm in ["sizeof", "alignof", "offsetof"]:
    let ty = newType(tyProc)
    ty.params = @[s.builtins["int"]]
    ty.ret = s.builtins["int"]
    let sym = Symbol(kind: skBuiltin, name: nm, typ: ty, builtin: nm)
    discard s.addSym(sym)
    s.builtinSizes[nm] = sym

  for nm in ["create", "free"]:
    let ty = newType(tyProc)
    ty.ret = s.builtins["void"]
    let sym = Symbol(kind: skBuiltin, name: nm, typ: ty, builtin: nm)
    discard s.addSym(sym)
    if nm == "create":
      s.builtinCreate = sym
    else:
      s.builtinFree = sym

  try:
    for m in modules:
      if m.isEntry:
        prog.entry = m
      s.setupModule(m)
    for m in modules:
      s.analyzeModuleBodies(m)
    var pi = 0
    while pi < s.pending.len:
      let sym = s.pending[pi]
      inc pi
      s.analyzeProcBody(sym)
  except CvnError as e:
    # Мультиошибки фазы 2: накопленные коллектором ошибки не теряются, если
    # разбор прервала ошибка вне коллектора (например, E-UNDEF).
    if s.collected.len > 0:
      s.collected.add e
      raise multiDiag(s.collected)
    raise
  if s.collected.len > 0:
    raise multiDiag(s.collected)
  s.computeTypeOrder()
  s.findMain()
  prog

proc analyze*(modules: seq[ModuleInfo]; opts: BuildOptions): Program =
  var p: Program
  result = analyzeInto(modules, opts, p)
