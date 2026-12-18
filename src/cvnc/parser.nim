## Рекурсивный спуск для подмножества MVP (docs/DESIGN.md §3.2 плана).

import std/strutils
import diag, token, ast

type
  Parser = object
    toks: seq[Token]
    pos: int
    path: string
    consumedBlock: bool

proc cur(p: Parser): Token =
  p.toks[min(p.pos, p.toks.len - 1)]

proc peek(p: Parser; n = 1): Token =
  p.toks[min(p.pos + n, p.toks.len - 1)]

proc advance(p: var Parser): Token =
  result = p.cur
  if p.pos < p.toks.len - 1:
    inc p.pos

proc failTok(p: Parser; code, msg: string; hint = "") {.noreturn.} =
  ## Спан ошибки парсера: начало и конец токена (endCol — за последним
  ## символом токена).
  let tok = p.cur
  let endCol = tok.col + (if tok.text.len > 0: tok.text.len else: 1)
  failSpan(code, p.path, tok.line, tok.col, tok.line, endCol, msg, hint)

proc at*(p: Parser; kind: TokenKind): bool =
  p.cur.kind == kind

proc atKw*(p: Parser; kw: Keyword): bool =
  p.cur.kind == tkKeyword and p.cur.kw == kw

proc atOp*(p: Parser; text: string): bool =
  p.cur.kind == tkOperator and p.cur.text == text

proc accept(p: var Parser; kind: TokenKind): bool =
  if p.at(kind):
    discard p.advance()
    true
  else:
    false

proc acceptKw(p: var Parser; kw: Keyword): bool =
  if p.atKw(kw):
    discard p.advance()
    true
  else:
    false

proc expect(p: var Parser; kind: TokenKind; what: string): Token =
  if not p.at(kind):
    p.failTok("E-PARSE", "ожидался " & what & ", а получено '" & p.cur.text & "'")
  p.advance()

proc expectKw(p: var Parser; kw: Keyword; what: string): Token =
  if not p.atKw(kw):
    p.failTok("E-PARSE", "ожидался " & what)
  p.advance()

proc expectOp(p: var Parser; text: string): Token =
  if not p.atOp(text):
    p.failTok("E-PARSE", "ожидался оператор '" & text & "'")
  p.advance()

proc skipNewlines(p: var Parser) =
  while p.at(tkNewline):
    discard p.advance()

proc unsupported(p: Parser; what, version: string) {.noreturn.} =
  p.failTok("E-UNSUPPORTED",
            what & " не поддерживается в v0.31 (будет в " & version & ")",
            "см. docs/DESIGN.md и docs/MVP.md")

proc versionFor(kw: Keyword): string =
  case kw
  of kwIf, kwElif, kwElse, kwWhile, kwFor, kwBreak, kwContinue, kwBlock,
     kwCase, kwOf, kwDo, kwYield, kwCatch, kwErrdefer, kwThrow, kwFunc,
     kwIterator, kwConst, kwImport, kwInclude, kwExport, kwWhen, kwEnum,
     kwUnion, kwDistinct, kwTuple, kwObject, kwTrue, kwFalse, kwIn, kwNotin,
     kwIs, kwIsnot, kwAs, kwCast, kwAddr, kwXor:
    "v0.2"
  of kwTemplate, kwConcept:
    "v0.3"
  of kwShared:
    "v0.4"
  of kwAsm:
    "v0.5"
  of kwSpawn, kwAwait:
    "v0.6"
  of kwClass, kwInterface, kwRef, kwWeak, kwNil:
    "v0.8"
  else:
    "v0.2"

proc parsePragmaBlock(p: var Parser): seq[AstNode] =
  discard p.expect(tkPragmaOpen, "{.")
  while true:
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя прагмы")
    let nt = p.cur
    let name = nt.text
    discard p.advance()
    var value = ""
    if p.at(tkColon):
      discard p.advance()
      if p.cur.kind in {tkIdent, tkStringLit, tkIntLit, tkKeyword, tkOperator}:
        value = p.cur.text
        let wasIdent = p.cur.kind == tkIdent
        discard p.advance()
        # Дефисные значения (например, старое {.threads: fiber-sync.}):
        # ident'-'ident... — собираем целиком, чтобы диагностика увидела имя.
        if wasIdent:
          while p.atOp("-") and p.peek(1).kind == tkIdent:
            discard p.advance()
            value.add("-")
            value.add(p.cur.text)
            discard p.advance()
      else:
        p.failTok("E-PARSE", "ожидалось значение прагмы")
    var n = newNode(nkPragma, nt.line, nt.col)
    n.pragmaName = name
    n.pragmaValue = value
    result.add n
    if p.at(tkComma):
      discard p.advance()
      continue
    break
  discard p.expect(tkPragmaClose, ".}")

proc parseModulePath(p: var Parser): string =
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидался путь модуля")
  result = p.cur.text
  discard p.advance()
  while p.atOp("/"):
    discard p.advance()
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидался сегмент пути модуля")
    result.add "/" & p.cur.text
    discard p.advance()

proc parseFromImport(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance() # from
  let path = p.parseModulePath()
  discard p.expectKw(kwImport, "import")
  var names: seq[string]
  var aliases: seq[string]
  while true:
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя для импорта")
    names.add p.cur.text
    discard p.advance()
    var aliasName = ""
    if p.atKw(kwAs):
      discard p.advance()
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "ожидалось имя алиаса после 'as'")
      aliasName = p.cur.text
      discard p.advance()
    aliases.add aliasName
    if p.at(tkComma):
      discard p.advance()
      continue
    break
  result = newNode(nkFromImport, start.line, start.col)
  result.modulePath = path
  result.names = names
  result.nameAliases = aliases

proc parseImport(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance() # import
  let path = p.parseModulePath()
  var aliasName = ""
  if p.atKw(kwAs):
    discard p.advance()
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя алиаса после 'as'")
    aliasName = p.cur.text
    discard p.advance()
  result = newNode(nkFromImport, start.line, start.col)
  result.modulePath = path
  result.names = @[]
  result.moduleAlias = aliasName
  result.importAll = true

proc parseExport(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance() # export
  result = newNode(nkExport, start.line, start.col)
  if p.atKw(kwFrom):
    discard p.advance()
    result.exportPath = p.parseModulePath()
    return
  while true:
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя для экспорта или 'from'")
    result.exportNames.add p.cur.text
    discard p.advance()
    if p.at(tkComma):
      discard p.advance()
      continue
    break

proc parseTypeExpr(p: var Parser): AstNode
proc parseStmt(p: var Parser): AstNode
proc parseExpr(p: var Parser): AstNode
proc parseEnumBody(p: var Parser): seq[AstNode]

proc parseGenericParams(p: var Parser; what: string): seq[string] =
  if not p.at(tkLBracket):
    return
  discard p.advance()
  if p.at(tkRBracket):
    p.failTok("E-PARSE", "пустой список параметров " & what)
  while true:
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя параметра " & what)
    let nt = p.cur
    discard p.advance()
    if p.at(tkColon):
      p.unsupported("ограничение generic-параметра", "v0.9")
    if nt.text in result:
      p.failTok("E-DUP-SYMBOL", "повторяющийся параметр " & what &
                ": " & nt.text)
    result.add nt.text
    if p.at(tkComma):
      discard p.advance()
      continue
    break
  discard p.expect(tkRBracket, "]")

proc parseConceptReq(p: var Parser): AstNode =
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя self в концепте")
  let st = p.cur
  let selfName = st.text
  discard p.advance()
  discard p.expect(tkDot, ".")
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя метода в концепте")
  let mt = p.cur
  let methodName = mt.text
  discard p.advance()
  discard p.expect(tkLParen, "(")
  if not p.at(tkRParen):
    p.failTok("E-UNSUPPORTED",
              "параметры методов в концепте не поддерживаются в v0.18")
  discard p.advance()
  discard p.expect(tkColon, ":")
  let ret = p.parseTypeExpr()
  result = newNode(nkConceptReq, st.line, st.col)
  result.reqSelf = selfName
  result.reqName = methodName
  result.reqRet = ret

proc parseEnumItem(p: var Parser): AstNode =
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя члена enum")
  let nt = p.cur
  discard p.advance()
  let exported = p.accept(tkStar)
  var valueNode: AstNode = nil
  if p.atOp("="):
    discard p.advance()
    valueNode = p.parseExpr()
  result = newNode(nkEnumItem, nt.line, nt.col)
  result.enumItemName = nt.text
  result.enumItemExported = exported
  result.enumValueNode = valueNode

proc parseEnumBody(p: var Parser): seq[AstNode] =
  ## Члены enum: либо блок с отступом (по одному на строку), либо список
  ## через запятую на одной строке.
  if p.at(tkNewline):
    discard p.advance()
    discard p.expect(tkIndent, "члены enum")
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      result.add p.parseEnumItem()
      if p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "ожидался конец строки с членом enum")
      p.skipNewlines()
    discard p.expect(tkDedent, "конец enum")
  else:
    while true:
      result.add p.parseEnumItem()
      if p.at(tkComma):
        discard p.advance()
        continue
      break

proc parseTypeBody(p: var Parser): AstNode =
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя типа")
  let nt = p.cur
  let name = nt.text
  discard p.advance()
  let exported = p.accept(tkStar)
  let gparams = p.parseGenericParams("типа")
  var pragmas: seq[AstNode]
  while p.at(tkPragmaOpen):
    pragmas.add p.parsePragmaBlock()
  discard p.expectOp("=")
  if p.atKw(kwDistinct):
    discard p.advance()
    let base = p.parseTypeExpr()
    result = newNode(nkTypeDecl, nt.line, nt.col)
    result.declName = name
    result.exportedDecl = exported
    result.declPragmas = pragmas
    result.genericParams = gparams
    result.declDistinct = true
    result.distinctBaseNode = base
    return
  if p.atKw(kwProc):
    let at = p.parseTypeExpr()
    result = newNode(nkTypeDecl, nt.line, nt.col)
    result.declName = name
    result.exportedDecl = exported
    result.declPragmas = pragmas
    result.genericParams = gparams
    result.declAlias = true
    result.aliasTypeNode = at
    return
  if p.atKw(kwArray):
    let at = p.parseTypeExpr()
    result = newNode(nkTypeDecl, nt.line, nt.col)
    result.declName = name
    result.exportedDecl = exported
    result.declPragmas = pragmas
    result.genericParams = gparams
    result.declAlias = true
    result.aliasTypeNode = at
    return
  if p.atKw(kwConcept):
    discard p.advance()
    if not p.at(tkIdent):
      p.failTok("E-PARSE", "ожидалось имя self после concept")
    let selfT = p.cur
    let selfName = selfT.text
    discard p.advance()
    discard p.expect(tkNewline, "перевод строки после concept")
    discard p.expect(tkIndent, "требования концепта")
    p.skipNewlines()
    var reqs: seq[AstNode]
    while not p.at(tkDedent) and not p.at(tkEof):
      reqs.add p.parseConceptReq()
      if p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "ожидался конец требования концепта")
      p.skipNewlines()
    discard p.expect(tkDedent, "конец концепта")
    result = newNode(nkTypeDecl, nt.line, nt.col)
    result.declName = name
    result.exportedDecl = exported
    result.declPragmas = pragmas
    result.genericParams = gparams
    result.declConcept = true
    result.conceptSelf = selfName
    result.conceptReqs = reqs
    return
  if p.atKw(kwEnum):
    discard p.advance()
    let items = p.parseEnumBody()
    if items.len == 0:
      p.failTok("E-PARSE", "enum без членов")
    result = newNode(nkTypeDecl, nt.line, nt.col)
    result.declName = name
    result.exportedDecl = exported
    result.declPragmas = pragmas
    result.genericParams = gparams
    result.declEnum = true
    result.enumItems = items
    return
  discard p.expectKw(kwObject, "object")
  while p.at(tkPragmaOpen):
    pragmas.add p.parsePragmaBlock()
  var fields: seq[AstNode]
  var hasFields = false
  if p.at(tkColon):
    discard p.advance()
    hasFields = true
  elif p.at(tkNewline) and p.peek(1).kind == tkIndent and
       p.peek(2).kind == tkIdent:
    discard p.advance()
    discard p.expect(tkIndent, "поля object")
    hasFields = true
  if hasFields:
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      var names: seq[tuple[name: string, exported: bool, line, col: int]]
      while true:
        if not p.at(tkIdent):
          p.failTok("E-PARSE", "ожидалось имя поля")
        let ft = p.cur
        discard p.advance()
        let fexp = p.accept(tkStar)
        names.add (ft.text, fexp, ft.line, ft.col)
        if p.at(tkComma):
          discard p.advance()
          continue
        break
      discard p.expect(tkColon, ":")
      let ftyp = p.parseTypeExpr()
      for nm in names:
        var f = newNode(nkFieldDecl, nm.line, nm.col)
        f.declFieldName = nm.name
        f.declFieldExported = nm.exported
        f.declFieldType = ftyp
        fields.add f
      if p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "ожидался конец строки с полем")
      p.skipNewlines()
    discard p.expect(tkDedent, "конец полей object")
  result = newNode(nkTypeDecl, nt.line, nt.col)
  result.declName = name
  result.exportedDecl = exported
  result.declPragmas = pragmas
  result.typeFields = fields
  result.genericParams = gparams

proc parseTypeSection(p: var Parser): seq[AstNode] =
  discard p.advance() # type
  if p.at(tkNewline):
    discard p.advance()
    discard p.expect(tkIndent, "блок type")
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      result.add p.parseTypeBody()
      p.skipNewlines()
    discard p.expect(tkDedent, "конец блока type")
  else:
    result.add p.parseTypeBody()

proc parseProcType(p: var Parser): AstNode =
  let t = p.cur
  discard p.advance()
  discard p.expect(tkLParen, "(")
  var params: seq[AstNode]
  if not p.at(tkRParen):
    while true:
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "ожидалось имя параметра proc-типа")
      let pn = p.cur
      discard p.advance()
      discard p.expect(tkColon, ":")
      let isVar = p.acceptKw(kwVar)
      let pt = p.parseTypeExpr()
      var param = newNode(nkParam, pn.line, pn.col)
      param.paramName = pn.text
      param.paramVar = isVar
      param.paramTypeNode = pt
      params.add param
      if p.at(tkComma):
        discard p.advance()
        continue
      break
  discard p.expect(tkRParen, ")")
  discard p.expect(tkColon, ":")
  let ret = p.parseTypeExpr()
  result = newNode(nkProcType, t.line, t.col)
  result.procTypeParams = params
  result.procTypeRet = ret

proc parseTypeExpr(p: var Parser): AstNode =
  if p.atOp("!"):
    let t = p.cur
    discard p.advance()
    let inner = p.parseTypeExpr()
    result = newNode(nkResultType, t.line, t.col)
    result.elemType = inner
  elif p.atKw(kwProc):
    result = p.parseProcType()
  elif p.atKw(kwPtr):
    let t = p.cur
    discard p.advance()
    let inner = p.parseTypeExpr()
    result = newNode(nkPtrType, t.line, t.col)
    result.elemType = inner
  elif p.atKw(kwArray):
    let t = p.cur
    discard p.advance()
    discard p.expect(tkLBracket, "[")
    let lenNode = p.parseExpr()
    discard p.expect(tkComma, ",")
    let elem = p.parseTypeExpr()
    discard p.expect(tkRBracket, "]")
    result = newNode(nkArrayType, t.line, t.col)
    result.arrayLenNode = lenNode
    result.elemType = elem
  elif p.atKw(kwVoid):
    let t = p.cur
    discard p.advance()
    result = newNode(nkTypeName, t.line, t.col)
    result.typeName = "void"
  elif p.at(tkIdent):
    let t = p.cur
    var name = t.text
    discard p.advance()
    # Квалифицированное имя типа: `alias.Type`, `a.b.Type`.
    while p.at(tkDot):
      discard p.advance()
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "ожидалось имя типа после '.'")
      name.add "." & p.cur.text
      discard p.advance()
    var args: seq[AstNode]
    if p.at(tkLBracket):
      discard p.advance()
      if p.at(tkRBracket):
        p.failTok("E-PARSE", "пустой список аргументов типа")
      while true:
        args.add p.parseTypeExpr()
        if p.at(tkComma):
          discard p.advance()
          continue
        break
      discard p.expect(tkRBracket, "]")
    if args.len > 0:
      result = newNode(nkTypeApply, t.line, t.col)
      result.appliedName = (if name == "seq": "Seq" else: name)
      result.appliedArgs = args
    else:
      result = newNode(nkTypeName, t.line, t.col)
      result.typeName = name
  else:
    p.failTok("E-PARSE", "ожидался тип")

proc parseBlock(p: var Parser): AstNode =
  let t = p.cur
  result = newNode(nkBlock, t.line, t.col)
  if p.at(tkNewline):
    discard p.advance()
    discard p.expect(tkIndent, "блок с отступом")
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      let st = p.parseStmt()
      result.stmts.add st
      # блок `defer:`/`if:`/`try:`/`catch:` съедает свой newline и dedent,
      # поэтому следующим токеном может быть начало следующего оператора
      let consumed = p.consumedBlock
      p.consumedBlock = false
      if not consumed and
         st.kind notin {nkDefer, nkErrdefer, nkIf, nkWhile, nkFor,
                        nkTryBlock, nkCatch, nkCase, nkConst} and
         p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "ожидался конец строки")
      p.skipNewlines()
    discard p.expect(tkDedent, "конец блока")
  else:
    result.stmts.add p.parseStmt()

proc parseBodyAfterColon(p: var Parser): AstNode =
  discard p.expect(tkColon, ":")
  result = p.parseBlock()

proc parseBodyAfterEq(p: var Parser): AstNode =
  discard p.expectOp("=")
  result = p.parseBlock()

proc parseConstItem(p: var Parser): AstNode =
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя константы")
  let nt = p.cur
  discard p.advance()
  let exported = p.accept(tkStar)
  var typeNode: AstNode = nil
  if p.at(tkColon):
    discard p.advance()
    typeNode = p.parseTypeExpr()
  if not p.atOp("="):
    p.failTok("E-PARSE", "у константы " & nt.text & " нет '='")
  discard p.advance()
  let value = p.parseExpr()
  result = newNode(nkConst, nt.line, nt.col)
  result.varName = nt.text
  result.constExported = exported
  result.varTypeNode = typeNode
  result.init = value

proc parseConstSection(p: var Parser): seq[AstNode] =
  ## `const X = 1` или блок `const` с отступом.
  discard p.advance() # const
  if p.at(tkNewline):
    discard p.advance()
    discard p.expect(tkIndent, "блок const")
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      result.add p.parseConstItem()
      if p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "ожидался конец строки с константой")
      p.skipNewlines()
    discard p.expect(tkDedent, "конец блока const")
    p.consumedBlock = true
  else:
    result.add p.parseConstItem()

proc parseCaseArmBody(p: var Parser): AstNode =
  result = p.parseBodyAfterColon()

proc parseCase(p: var Parser): AstNode =
  ## `case expr:` + ветки `of v1, v2:` / `else:` в Nim-стиле (на одном уровне
  ## с case) или полностью отступным блоком.
  let start = p.cur
  discard p.advance() # case
  let selector = p.parseExpr()
  discard p.expect(tkColon, ":")
  discard p.expect(tkNewline, "перевод строки после case")
  var arms: seq[AstNode]
  var hasElse = false
  var indented = false
  if p.at(tkIndent):
    indented = true
    discard p.advance()
  p.skipNewlines()
  while not p.at(tkDedent) and not p.at(tkEof):
    let at = p.cur
    if p.atKw(kwOf):
      if hasElse:
        p.failTok("E-PARSE", "ветка 'of' после 'else' в case")
      discard p.advance()
      var patterns: seq[AstNode]
      while true:
        patterns.add p.parseExpr()
        if p.at(tkComma):
          discard p.advance()
          continue
        break
      let body = p.parseCaseArmBody()
      var arm = newNode(nkCaseArm, at.line, at.col)
      arm.armPatterns = patterns
      arm.armBody = body
      arms.add arm
    elif p.atKw(kwElse):
      if hasElse:
        p.failTok("E-PARSE", "повторный 'else' в case")
      discard p.advance()
      let body = p.parseCaseArmBody()
      var arm = newNode(nkCaseArm, at.line, at.col)
      arm.armIsElse = true
      arm.armBody = body
      arms.add arm
      hasElse = true
    else:
      # Nim-стиль: следующая строка на том же отступе — уже вне case.
      break
    p.skipNewlines()
  if indented:
    discard p.expect(tkDedent, "конец case")
    p.consumedBlock = true
  if arms.len == 0:
    p.failTok("E-PARSE", "case без ветвей")
  result = newNode(nkCase, start.line, start.col)
  result.caseSelector = selector
  result.caseArms = arms
  result.caseHasElse = hasElse

proc parseTypeContinuation(p: var Parser; pragmas: var seq[AstNode]) =
  ## Продолжение заголовка процедуры прагмами на следующей строке с отступом.
  if p.at(tkNewline) and p.peek(1).kind == tkIndent and
     p.peek(2).kind == tkPragmaOpen:
    discard p.advance() # newline
    discard p.expect(tkIndent, "отступ прагм")
    while p.at(tkPragmaOpen):
      pragmas.add p.parsePragmaBlock()
    discard p.expect(tkNewline, "конец строки с прагмами")
    discard p.expect(tkDedent, "конец прагм")

proc parseProc(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance() # proc
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя процедуры")
  let nameTok = p.cur
  let name = nameTok.text
  discard p.advance()
  let exported = p.accept(tkStar)
  let gparams = p.parseGenericParams("процедуры")
  discard p.expect(tkLParen, "(")
  var params: seq[AstNode]
  if not p.at(tkRParen):
    while true:
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "ожидалось имя параметра")
      let pn = p.cur
      discard p.advance()
      discard p.expect(tkColon, ":")
      let isVar = p.acceptKw(kwVar)
      let pt = p.parseTypeExpr()
      var param = newNode(nkParam, pn.line, pn.col)
      param.paramName = pn.text
      param.paramVar = isVar
      param.paramTypeNode = pt
      params.add param
      if p.at(tkComma):
        discard p.advance()
        continue
      break
  discard p.expect(tkRParen, ")")
  if not p.at(tkColon):
    fail("E-NO-RETTYPE", p.path, nameTok.line, nameTok.col,
         "у процедуры '" & name & "' нет типа результата",
         "укажите ': !void', ': int' и т.п.")
  discard p.advance()
  let retType = p.parseTypeExpr()
  var pragmas: seq[AstNode]
  while p.at(tkPragmaOpen):
    pragmas.add p.parsePragmaBlock()
  p.parseTypeContinuation(pragmas)
  var body: AstNode = nil
  if p.atOp("="):
    body = p.parseBodyAfterEq()
  result = newNode(nkProcDecl, start.line, start.col)
  result.procName = name
  result.exportedProc = exported
  result.params = params
  result.retTypeNode = retType
  result.body = body
  result.procPragmas = pragmas
  result.genericParams = gparams

proc parseUnary(p: var Parser): AstNode
proc parsePostfix(p: var Parser): AstNode

proc parseAtom(p: var Parser): AstNode =
  let t = p.cur
  case t.kind
  of tkIntLit:
    discard p.advance()
    result = newNode(nkIntLit, t.line, t.col)
    result.intText = t.text
    try:
      result.intVal = int64(parseBiggestInt(t.text))
    except ValueError:
      result.intVal = 0
  of tkFloatLit:
    discard p.advance()
    result = newNode(nkFloatLit, t.line, t.col)
    result.floatText = t.text
    try:
      result.floatVal = parseFloat(t.text)
    except ValueError:
      p.failTok("E-LEX-NUMBER", "некорректный вещественный литерал: " & t.text)
  of tkCharLit:
    discard p.advance()
    result = newNode(nkCharLit, t.line, t.col)
    result.charVal = parseInt(t.text)
  of tkStringLit:
    discard p.advance()
    result = newNode(nkStrLit, t.line, t.col)
    result.strVal = t.text
  of tkIdent:
    discard p.advance()
    result = newNode(nkIdent, t.line, t.col)
    result.name = t.text
  of tkLParen:
    discard p.advance()
    result = p.parseExpr()
    discard p.expect(tkRParen, ")")
  of tkLBracket:
    discard p.advance()
    if p.at(tkRBracket):
      p.failTok("E-PARSE", "пустой литерал массива не поддерживается",
                "объявите тип: let a: array[N, T] = [v1, v2, ...]")
    var elems: seq[AstNode]
    while true:
      elems.add p.parseExpr()
      if p.at(tkComma):
        discard p.advance()
        continue
      break
    discard p.expect(tkRBracket, "]")
    result = newNode(nkArrayLit, t.line, t.col)
    result.elems = elems
  of tkKeyword:
    case t.kw
    of kwTry:
      discard p.advance()
      if p.at(tkColon):
        discard p.advance()
        let body = p.parseBlock()
        result = newNode(nkTryBlock, t.line, t.col)
        result.tryBody = body
        p.consumedBlock = true
      else:
        let inner = p.parseUnary()
        result = newNode(nkTry, t.line, t.col)
        result.operand = inner
    of kwNot:
      discard p.advance()
      let inner = p.parseUnary()
      result = newNode(nkUnary, t.line, t.col)
      result.op = "not"
      result.a = inner
    of kwSpawn:
      discard p.advance()
      var domExpr: AstNode = nil
      if p.atKw(kwIn):
        discard p.advance()
        domExpr = p.parseExpr()
        discard p.expect(tkColon, ":")
      let call = p.parsePostfix()
      result = newNode(nkSpawn, t.line, t.col)
      result.spawnCall = call
      result.domainExpr = domExpr
    of kwAwait:
      discard p.advance()
      let inner = p.parseUnary()
      result = newNode(nkAwait, t.line, t.col)
      result.awaitTask = inner
    of kwTrue:
      discard p.advance()
      result = newNode(nkBoolLit, t.line, t.col)
      result.boolVal = true
    of kwFalse:
      discard p.advance()
      result = newNode(nkBoolLit, t.line, t.col)
      result.boolVal = false
    of kwArray:
      # `array[N, T]` в позиции выражения нужен для sizeof/alignof.
      result = p.parseTypeExpr()
    of kwAddr, kwUnsafeAddr:
      # `addr x` / `unsafeAddr x`: адрес lvalue. Операнд — postfix-выражение,
      # чтобы `addr a.b[0]` читалось как `addr (a.b[0])`.
      discard p.advance()
      result = newNode(nkAddr, t.line, t.col)
      result.addrOperand = p.parsePostfix()
      result.addrUnsafe = t.kw == kwUnsafeAddr
    of kwCast:
      discard p.advance()
      discard p.expect(tkLBracket, "[")
      let tn = p.parseTypeExpr()
      discard p.expect(tkRBracket, "]")
      discard p.expect(tkLParen, "(")
      let operand = p.parseExpr()
      discard p.expect(tkRParen, ")")
      result = newNode(nkCast, t.line, t.col)
      result.castTypeNode = tn
      result.castOperand = operand
    of kwCase:
      p.failTok("E-UNSUPPORTED",
                "case — оператор ветвления, а не выражение")
    else:
      p.unsupported("выражение с '" & t.text & "'", versionFor(t.kw))
  else:
    p.failTok("E-PARSE", "ожидалось выражение, а получено '" & t.text & "'")

proc parseUnary(p: var Parser): AstNode =
  if p.atOp("-") or p.atOp("+") or p.atOp("~"):
    let t = p.cur
    let op = t.text
    discard p.advance()
    let inner = p.parseUnary()
    result = newNode(nkUnary, t.line, t.col)
    result.op = op
    result.a = inner
  else:
    result = p.parsePostfix()

proc parseCatchArms(p: var Parser): seq[AstNode] =
  discard p.expect(tkColon, ":")
  discard p.expect(tkNewline, "перевод строки после 'catch:'")
  discard p.expect(tkIndent, "ветки catch")
  p.skipNewlines()
  while not p.at(tkDedent) and not p.at(tkEof):
    let at = p.cur
    var isElse = false
    var pname = ""
    if p.atKw(kwElse):
      discard p.advance()
      isElse = true
    elif p.at(tkIdent) and p.cur.text == "error" and
         p.peek(1).kind == tkDot and p.peek(2).kind == tkIdent:
      discard p.advance()
      discard p.advance()
      pname = p.cur.text
      discard p.advance()
    else:
      p.failTok("E-PARSE", "ожидался error.<Code> или else в catch")
    if not p.atOp("=>"):
      p.failTok("E-PARSE", "ожидался '=>' в catch")
    discard p.advance()
    var action: AstNode
    var blockAction = false
    if p.at(tkNewline):
      # Обработчик блоком: ветка занимает несколько строк.
      action = p.parseBlock()
      blockAction = true
    elif p.atKw(kwBreak) or p.atKw(kwContinue) or p.atKw(kwReturn):
      action = p.parseStmt()
    elif p.at(tkIdent) and p.cur.text == "propagate":
      let pt = p.cur
      discard p.advance()
      action = newNode(nkPropagate, pt.line, pt.col)
    else:
      action = p.parseExpr()
    var arm = newNode(nkCatchArm, at.line, at.col)
    arm.patternName = pname
    arm.isElse = isElse
    arm.action = action
    result.add arm
    if not blockAction and p.cur.kind notin {tkNewline, tkDedent, tkEof}:
      p.failTok("E-PARSE", "ожидался конец строки в catch")
    p.skipNewlines()
  discard p.expect(tkDedent, "конец catch")
  p.consumedBlock = true

proc bracketScan(p: Parser): tuple[closeIdx: int, typeShape: bool] =
  ## p.cur — '['. Ищет парную ']' и решает, похоже ли содержимое на список
  ## типов (`Box[int]`, `Table[K, V]`, `ptr T`, `array[N, T]`) или на
  ## выражение-индекс (`a[i]`, `a[i+1]`, `a[self.x]`, `a[0]`).
  var depth = 0
  var i = p.pos
  var typeShape = true
  var sawProc = false
  var sawParen = false
  while i < p.toks.len:
    let t = p.toks[i]
    case t.kind
    of tkLBracket:
      inc depth
    of tkRBracket:
      dec depth
      if depth == 0:
        if sawParen and not sawProc:
          typeShape = false
        return (i, typeShape)
    else:
      # Классифицируются только токены верхнего уровня: вложенные `[...]` —
      # часть типа (`array[2, int]`), их литералы не делают содержимое
      # выражением.
      if depth == 1:
        case t.kind
        of tkIdent, tkComma, tkColon:
          discard
        of tkLParen, tkRParen:
          sawParen = true
        of tkDot, tkIntLit, tkFloatLit, tkStringLit, tkCharLit, tkStar:
          typeShape = false
        of tkOperator:
          if t.text != "!":
            typeShape = false
        of tkKeyword:
          if t.kw in {kwPtr, kwArray, kwVoid}:
            discard
          elif t.kw == kwProc:
            sawProc = true
          else:
            typeShape = false
        else:
          discard
    inc i
  (-1, false)

proc parsePostfix(p: var Parser): AstNode =
  result = p.parseAtom()
  var pendingTypeArgs: seq[AstNode]
  while true:
    if p.at(tkLParen):
      let t = p.cur
      discard p.advance()
      var args: seq[AstNode]
      if not p.at(tkRParen):
        while true:
          if p.at(tkIdent) and p.peek(1).kind == tkColon:
            let nt = p.cur
            discard p.advance()
            discard p.advance()
            let v = p.parseExpr()
            var nf = newNode(nkNamedField, nt.line, nt.col)
            nf.namedName = nt.text
            nf.namedValue = v
            args.add nf
          else:
            if p.at(tkIdent) and p.peek(1).kind == tkOperator and
               p.peek(1).text == "=":
              p.unsupported("именованный аргумент '='", "v0.3")
            args.add p.parseExpr()
          if p.at(tkComma):
            discard p.advance()
            continue
          break
      discard p.expect(tkRParen, ")")
      var call = newNode(nkCall, t.line, t.col)
      call.callee = result
      call.args = args
      if pendingTypeArgs.len > 0:
        call.genericArgs = pendingTypeArgs
        pendingTypeArgs = @[]
      result = call
    elif p.at(tkDot):
      let t = p.cur
      discard p.advance()
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "ожидалось имя поля после '.'")
      let ft = p.cur
      discard p.advance()
      var f = newNode(nkField, t.line, t.col)
      f.obj = result
      f.fieldName = ft.text
      result = f
    elif p.at(tkLBracket):
      let t = p.cur
      if p.peek(1).kind == tkRBracket:
        discard p.advance()
        discard p.advance()
        var d = newNode(nkDeref, t.line, t.col)
        d.derefObj = result
        result = d
      else:
        let scan = p.bracketScan()
        let afterParen = scan.closeIdx >= 0 and
                         scan.closeIdx + 1 < p.toks.len and
                         p.toks[scan.closeIdx + 1].kind == tkLParen
        if afterParen and result.kind in {nkIdent, nkField} and scan.typeShape:
          # generic-вызов: аргументы типа перед '('.
          discard p.advance()
          var args: seq[AstNode]
          while true:
            args.add p.parseTypeExpr()
            if p.at(tkComma):
              discard p.advance()
              continue
            break
          discard p.expect(tkRBracket, "]")
          pendingTypeArgs = args
        elif result.kind == nkIdent and scan.closeIdx >= 0 and scan.typeShape:
          discard p.advance()
          var args: seq[AstNode]
          while true:
            args.add p.parseTypeExpr()
            if p.at(tkComma):
              discard p.advance()
              continue
            break
          discard p.expect(tkRBracket, "]")
          if args.len == 1:
            # Может быть и индексом (`a[i]`), и типом с аргументом
            # (`Box[int]` в sizeof): решает семантика по имени основания.
            var ix = newNode(nkIndex, t.line, t.col)
            ix.indexObj = result
            ix.indexExpr = args[0]
            result = ix
          else:
            var ta = newNode(nkTypeApply, t.line, t.col)
            ta.appliedName = result.name
            ta.appliedArgs = args
            result = ta
        else:
          if result.kind != nkIdent and afterParen:
            p.unsupported("generic-выражение", "v0.9")
          discard p.advance()
          let idx = p.parseExpr()
          if p.at(tkComma):
            p.unsupported("многомерная индексация", "v0.6")
          discard p.expect(tkRBracket, "]")
          var ix = newNode(nkIndex, t.line, t.col)
          ix.indexObj = result
          ix.indexExpr = idx
          result = ix
    elif p.atKw(kwCatch):
      let t = p.cur
      discard p.advance()
      let arms = p.parseCatchArms()
      var c = newNode(nkCatch, t.line, t.col)
      c.catchOperand = result
      c.catchArms = arms
      result = c
    else:
      break

proc parseMul(p: var Parser): AstNode =
  result = p.parseUnary()
  while p.atOp("*") or p.at(tkStar) or p.atOp("/") or p.atOp("%"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseUnary()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseAdd(p: var Parser): AstNode =
  result = p.parseMul()
  while p.atOp("+") or p.atOp("-"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseMul()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseShift(p: var Parser): AstNode =
  result = p.parseAdd()
  while p.atOp("<<") or p.atOp(">>"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseAdd()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseBitAnd(p: var Parser): AstNode =
  result = p.parseShift()
  while p.atOp("&"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseShift()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseBitXor(p: var Parser): AstNode =
  result = p.parseBitAnd()
  while p.atOp("^"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseBitAnd()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseBitOr(p: var Parser): AstNode =
  result = p.parseBitXor()
  while p.atOp("|"):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseBitXor()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = t.text
    n.a = result
    n.b = rhs
    result = n

proc parseCmp(p: var Parser): AstNode =
  result = p.parseBitOr()
  while true:
    if p.atOp("==") or p.atOp("!=") or p.atOp("<") or p.atOp("<=") or
       p.atOp(">") or p.atOp(">="):
      let t = p.cur
      discard p.advance()
      let rhs = p.parseBitOr()
      var n = newNode(nkBinary, t.line, t.col)
      n.op = t.text
      n.a = result
      n.b = rhs
      result = n
    elif p.atKw(kwIn) or p.atKw(kwNotin) or p.atKw(kwIs) or p.atKw(kwIsnot):
      p.unsupported("оператор принадлежности/типа", "v0.2")
    elif p.atOp("..") or p.atOp("..<"):
      p.unsupported("диапазон", "v0.2")
    else:
      break

proc parseAnd(p: var Parser): AstNode =
  result = p.parseCmp()
  while p.atKw(kwAnd):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseCmp()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = "and"
    n.a = result
    n.b = rhs
    result = n

proc parseOr(p: var Parser): AstNode =
  result = p.parseAnd()
  while p.atKw(kwOr):
    let t = p.cur
    discard p.advance()
    let rhs = p.parseAnd()
    var n = newNode(nkBinary, t.line, t.col)
    n.op = "or"
    n.a = result
    n.b = rhs
    result = n

proc parseExpr(p: var Parser): AstNode =
  result = p.parseOr()

proc parseExprOrAssign(p: var Parser): AstNode =
  result = p.parseExpr()
  if p.atOp("="):
    let eq = p.cur
    discard p.advance()
    let rhs = p.parseExpr()
    var n = newNode(nkAssign, eq.line, eq.col)
    n.lhs = result
    n.rhs = rhs
    result = n

proc parseIfLike(p: var Parser; isWhen: bool): AstNode =
  let start = p.cur
  discard p.advance()
  var root = newNode(nkIf, start.line, start.col)
  root.isWhen = isWhen
  root.cond = p.parseExpr()
  root.thenBody = p.parseBodyAfterColon()
  var cur = root
  while p.atKw(kwElif):
    let et = p.cur
    discard p.advance()
    var branch = newNode(nkIf, et.line, et.col)
    branch.isWhen = isWhen
    branch.cond = p.parseExpr()
    branch.thenBody = p.parseBodyAfterColon()
    cur.elseBody = branch
    cur = branch
  if p.atKw(kwElse):
    discard p.advance()
    cur.elseBody = p.parseBodyAfterColon()
  result = root

proc parseIf(p: var Parser): AstNode =
  return p.parseIfLike(false)

proc parseWhenStmt(p: var Parser): AstNode =
  return p.parseIfLike(true)

proc parseWhile(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance()
  result = newNode(nkWhile, start.line, start.col)
  result.whileCond = p.parseExpr()
  result.whileBody = p.parseBodyAfterColon()

proc parseFor(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance()
  if not p.at(tkIdent):
    p.failTok("E-PARSE", "ожидалось имя переменной for")
  let vt = p.cur
  discard p.advance()
  discard p.expectKw(kwIn, "in")
  let iterExpr = p.parseExpr()
  let body = p.parseBodyAfterColon()
  result = newNode(nkFor, start.line, start.col)
  result.forName = vt.text
  result.forExpr = iterExpr
  result.forBody = body

proc parseDomainSpec(p: var Parser): tuple[spec: AstNode, kind: string] =
  if p.at(tkLParen):
    discard p.advance()
    let e = p.parseExpr()
    discard p.expect(tkRParen, ")")
    return (e, "expr")
  let t = p.cur
  if t.kind == tkIntLit:
    discard p.advance()
    var n = newNode(nkIntLit, t.line, t.col)
    n.intText = t.text
    try:
      n.intVal = int64(parseBiggestInt(t.text))
    except ValueError:
      n.intVal = 0
    if p.cur.kind == tkOperator and p.cur.text == "%":
      discard p.advance()
      return (n, "percent")
    return (n, "number")
  if t.kind == tkStringLit:
    discard p.advance()
    var n = newNode(nkStrLit, t.line, t.col)
    n.strVal = t.text
    return (n, "string")
  if t.kind == tkIdent:
    discard p.advance()
    var n = newNode(nkIdent, t.line, t.col)
    n.name = t.text
    return (n, if t.text == "cpu": "cpu" else: "ident")
  p.failTok("E-PARSE", "РѕР¶РёРґР°Р»РѕСЃСЊ РѕРїРёСЃР°РЅРёРµ СЂР°Р·РјРµСЂР° РґРѕРјРµРЅР°: cpu, С‡РёСЃР»Рѕ, РїСЂРѕС†РµРЅС‚ РёР»Рё СЃС‚СЂРѕРєР°")
  return (nil, "")

proc parseStmt(p: var Parser): AstNode =
  let t = p.cur
  case t.kind
  of tkKeyword:
    case t.kw
    of kwLet, kwVar:
      discard p.advance()
      if not p.at(tkIdent):
        p.failTok("E-PARSE", "РѕР¶РёРґР°Р»РѕСЃСЊ РёРјСЏ РїРµСЂРµРјРµРЅРЅРѕР№")
      let nt = p.cur
      discard p.advance()
      var typeNode: AstNode = nil
      if p.at(tkColon):
        discard p.advance()
        typeNode = p.parseTypeExpr()
      if not p.atOp("="):
        p.failTok("E-UNSUPPORTED",
                  "РѕР±СЉСЏРІР»РµРЅРёРµ Р±РµР· РёРЅРёС†РёР°Р»РёР·Р°С†РёРё РЅРµ РїРѕРґРґРµСЂР¶РёРІР°РµС‚СЃСЏ РІ v0.1 (v0.2)")
      discard p.advance()
      var initExpr: AstNode = nil
      var isDomain = false
      var dspec: AstNode = nil
      var dkind = ""
      if p.atKw(kwDomain):
        discard p.advance()
        isDomain = true
        let parsed = p.parseDomainSpec()
        dspec = parsed.spec
        dkind = parsed.kind
        initExpr = dspec
      else:
        initExpr = p.parseExpr()
      let declKind = if t.kw == kwLet: nkLet else: nkVar
      result = newNode(declKind, t.line, t.col)
      result.varName = nt.text
      result.varTypeNode = typeNode
      result.init = initExpr
      result.isDomainDecl = isDomain
      result.domainSpec = dspec
      result.domainSpecKind = dkind
    of kwIn:
      discard p.advance()
      let dom = p.parseExpr()
      let body = p.parseBodyAfterColon()
      result = newNode(nkBlock, t.line, t.col)
      result.blockDomain = dom
      if body.kind == nkBlock:
        result.stmts = body.stmts
      else:
        result.stmts.add body
    of kwIf:
      result = p.parseIf()
    of kwWhen:
      result = p.parseWhenStmt()
    of kwFor:
      result = p.parseFor()
    of kwWhile:
      result = p.parseWhile()
    of kwBreak:
      discard p.advance()
      result = newNode(nkBreak, t.line, t.col)
    of kwContinue:
      discard p.advance()
      result = newNode(nkContinue, t.line, t.col)
    of kwDefer:
      discard p.advance()
      result = newNode(nkDefer, t.line, t.col)
      result.deferBody = p.parseBodyAfterColon()
    of kwErrdefer:
      discard p.advance()
      result = newNode(nkErrdefer, t.line, t.col)
      result.edBody = p.parseBodyAfterColon()
    of kwReturn:
      discard p.advance()
      result = newNode(nkReturn, t.line, t.col)
      if p.cur.kind notin {tkNewline, tkDedent, tkEof}:
        result.value = p.parseExpr()
    of kwDiscard:
      discard p.advance()
      result = newNode(nkDiscard, t.line, t.col)
      if p.cur.kind in {tkNewline, tkDedent, tkEof}:
        p.failTok("E-PARSE", "discard требует выражение")
      result.value = p.parseExpr()
    of kwTry:
      result = p.parseExpr()
    of kwConst:
      let items = p.parseConstSection()
      if items.len == 1:
        result = items[0]
      else:
        result = newNode(nkBlock, t.line, t.col)
        result.stmts = items
    of kwCase:
      result = p.parseCase()
    of kwCast:
      result = p.parseExprOrAssign()
    of kwAddr, kwUnsafeAddr:
      result = p.parseExprOrAssign()
    of kwOf:
      p.failTok("E-PARSE", "'of' допустим только внутри case")
    of kwProc, kwType, kwFrom, kwImport, kwExport:
      p.failTok("E-UNSUPPORTED",
                "объявления внутри процедуры не поддерживаются в v0.1 (v0.2)")
    else:
      p.unsupported("оператор '" & t.text & "'", versionFor(t.kw))
  of tkIdent, tkIntLit, tkStringLit, tkCharLit, tkLParen, tkLBracket:
    result = p.parseExprOrAssign()
  of tkOperator:
    if t.text == "-" or t.text == "+":
      result = p.parseExprOrAssign()
    else:
      p.failTok("E-PARSE", "неожиданный оператор '" & t.text & "'")
  else:
    p.failTok("E-PARSE", "ожидался оператор, а получено '" & t.text & "'")

proc parseModuleItems(p: var Parser; allowPragma: bool): seq[AstNode]
proc parseModuleBlock(p: var Parser): AstNode
proc parseModuleWhen(p: var Parser): AstNode

proc parseModuleBlock(p: var Parser): AstNode =
  let t = p.cur
  result = newNode(nkBlock, t.line, t.col)
  if p.at(tkNewline):
    discard p.advance()
    discard p.expect(tkIndent, "Р±Р»РѕРє СЃ РѕС‚СЃС‚СѓРїРѕРј")
    p.skipNewlines()
    while not p.at(tkDedent) and not p.at(tkEof):
      for d in p.parseModuleItems(true):
        result.stmts.add d
      p.skipNewlines()
    discard p.expect(tkDedent, "РєРѕРЅРµС† Р±Р»РѕРєР°")
  else:
    for d in p.parseModuleItems(true):
      result.stmts.add d

proc parseDomainBlock(p: var Parser): AstNode =
  let t = p.cur
  discard p.advance()
  let dom = p.parseExpr()
  discard p.expect(tkColon, ":")
  let body = p.parseModuleBlock()
  result = newNode(nkBlock, t.line, t.col)
  result.blockDomain = dom
  result.stmts = body.stmts

proc parseModuleWhen(p: var Parser): AstNode =
  let start = p.cur
  discard p.advance()
  var root = newNode(nkIf, start.line, start.col)
  root.isWhen = true
  root.cond = p.parseExpr()
  discard p.expect(tkColon, ":")
  root.thenBody = p.parseModuleBlock()
  var cur = root
  while p.atKw(kwElif):
    let et = p.cur
    discard p.advance()
    var branch = newNode(nkIf, et.line, et.col)
    branch.isWhen = true
    branch.cond = p.parseExpr()
    discard p.expect(tkColon, ":")
    branch.thenBody = p.parseModuleBlock()
    cur.elseBody = branch
    cur = branch
  if p.atKw(kwElse):
    discard p.advance()
    discard p.expect(tkColon, ":")
    cur.elseBody = p.parseModuleBlock()
  result = root

proc parseModuleItems(p: var Parser; allowPragma: bool): seq[AstNode] =
  if p.at(tkPragmaOpen):
    if not allowPragma:
      p.failTok("E-PARSE",
                "прагма модуля должна стоять до импортов (docs/DESIGN.md §2.7)")
    result = p.parsePragmaBlock()
    return
  let t = p.cur
  if t.kind != tkKeyword:
    p.failTok("E-PARSE", "ожидалось объявление, import или when")
  case t.kw
  of kwFrom:
    result.add p.parseFromImport()
  of kwImport:
    result.add p.parseImport()
  of kwExport:
    result.add p.parseExport()
  of kwWhen:
    result.add p.parseModuleWhen()
  of kwIn:
    result.add p.parseDomainBlock()
  of kwType:
    result = p.parseTypeSection()
  of kwConst:
    result = p.parseConstSection()
  of kwProc:
    result.add p.parseProc()
  else:
    p.failTok("E-PARSE", "ожидалось объявление, import или when")

proc moduleItemStart(t: Token): bool =
  ## Токен может начинать объявление верхнего уровня модуля.
  if t.col != 1:
    return false
  if t.kind == tkPragmaOpen:
    return true
  t.kind == tkKeyword and
    t.kw in {kwImport, kwFrom, kwExport, kwWhen, kwType, kwConst, kwProc, kwIn}

proc recoverTopLevel(p: var Parser) =
  ## Восстановление после ошибки верхнего уровня: сдвинуться хотя бы на один
  ## токен и пропустить всё до следующего объявления верхнего уровня (колонка
  ## 1) или конца файла. Гарантирует прогресс.
  if not p.at(tkEof):
    discard p.advance()
  while not p.at(tkEof) and not moduleItemStart(p.cur):
    discard p.advance()

proc parseModuleCollect*(toks: seq[Token]; path: string;
                         errors: var seq[ref CvnError]): AstNode =
  ## Модуль с мультиошибками фазы 1: ошибка верхнего уровня (pragma/import/
  ## type/const/proc/...) записывается в errors, парсер восстанавливается на
  ## следующем объявлении колонки 1 и продолжает разбор. Ошибки внутри
  ## выражения/блока остаются на усмотрение восстановления (до следующего
  ## объявления верхнего уровня).
  var p = Parser(toks: toks, pos: 0, path: path)
  let first = p.cur
  result = newNode(nkModule, first.line, first.col)
  p.skipNewlines()
  while p.at(tkPragmaOpen):
    try:
      for pr in p.parsePragmaBlock():
        result.stmts.add pr
    except CvnError as e:
      errors.add e
      p.recoverTopLevel()
    p.skipNewlines()
  while not p.at(tkEof):
    try:
      for d in p.parseModuleItems(false):
        result.stmts.add d
    except CvnError as e:
      errors.add e
      p.recoverTopLevel()
    p.skipNewlines()

proc parseModule*(toks: seq[Token]; path: string): AstNode =
  ## Одиночный разбор: первая ошибка верхнего уровня поднимается как раньше.
  var errs: seq[ref CvnError]
  result = parseModuleCollect(toks, path, errs)
  if errs.len > 0:
    raise errs[0]
