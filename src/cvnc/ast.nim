## AST Convulsions (подмножество MVP).

import std/strutils
import types

type
  ForKind* = enum
    fkIterator, fkSeq, fkSlice, fkString, fkBuffer, fkArray

  NodeKind* = enum
    nkModule, nkPragma, nkFromImport, nkExport, nkTypeDecl, nkProcDecl, nkParam,
    nkBlock, nkLet, nkVar, nkDefer, nkReturn, nkDiscard, nkCall, nkField,
    nkIdent, nkIntLit, nkFloatLit, nkStrLit, nkCharLit, nkUnary, nkBinary, nkTry,
    nkTypeName, nkPtrType, nkResultType, nkFieldDecl, nkNamedField, nkAssign,
    nkDeref, nkTypeApply, nkSpawn, nkAwait, nkBoolLit, nkIf, nkWhile,
    nkBreak, nkContinue, nkTryBlock, nkCatch, nkCatchArm, nkErrdefer,
    nkPropagate, nkConceptReq, nkFor, nkProcType, nkConst, nkEnumItem,
    nkCase, nkCaseArm, nkArrayType, nkArrayLit, nkIndex, nkCast, nkAddr

  AstNode* = ref object
    line*: int
    col*: int
    typ*: Type
    symId*: int
    convTo*: Type
    typeRef*: Type
    genericParams*: seq[string]
    autoTry*: bool
    autoResultType*: Type
    ## Узел разрешён как член пространства имён `alias.member`.
    qualified*: bool
    errorCode*: int32
    ## Индекс сайта fail в таблице происхождения (0 — без происхождения).
    originId*: int
    diverges*: bool
    declConcept*: bool
    conceptSelf*: string
    conceptReqs*: seq[AstNode]
    declAlias*: bool
    aliasTypeNode*: AstNode
    declDistinct*: bool
    distinctBaseNode*: AstNode
    forVarSym*: int
    forNextSym*: int
    forElemType*: Type
    forKind*: ForKind
    isWhen*: bool
    case kind*: NodeKind
    of nkIdent:
      name*: string
    of nkTypeName:
      typeName*: string
    of nkTypeApply:
      appliedName*: string
      appliedArgs*: seq[AstNode]
    of nkIntLit:
      intVal*: int64
      intText*: string
    of nkFloatLit:
      floatVal*: float64
      floatText*: string
    of nkCharLit:
      charVal*: int
    of nkStrLit:
      strVal*: string
    of nkUnary, nkBinary:
      op*: string
      a*: AstNode
      b*: AstNode
    of nkTry:
      operand*: AstNode
    of nkField:
      obj*: AstNode
      fieldName*: string
    of nkCall:
      callee*: AstNode
      args*: seq[AstNode]
      genericArgs*: seq[AstNode]
    of nkPragma:
      pragmaName*: string
      pragmaValue*: string
    of nkFromImport:
      modulePath*: string
      names*: seq[string]
      ## Параллельно names: пустая строка — импорт под исходным именем.
      nameAliases*: seq[string]
      ## Непустой алиас: `import path as alias` (имена не вносятся).
      moduleAlias*: string
      importAll*: bool
    of nkExport:
      ## `export from <path>`: непустой exportPath.
      exportPath*: string
      ## `export a, B`: список имён (exportPath пуст).
      exportNames*: seq[string]
    of nkTypeDecl:
      declName*: string
      exportedDecl*: bool
      importedDecl*: bool
      cNameDecl*: string
      declPragmas*: seq[AstNode]
      typeFields*: seq[AstNode]
      declEnum*: bool
      enumItems*: seq[AstNode]
    of nkParam:
      paramName*: string
      paramVar*: bool
      paramTypeNode*: AstNode
    of nkProcDecl:
      procName*: string
      exportedProc*: bool
      params*: seq[AstNode]
      retTypeNode*: AstNode
      body*: AstNode
      procPragmas*: seq[AstNode]
    of nkLet, nkVar, nkConst:
      varName*: string
      varTypeNode*: AstNode
      init*: AstNode
      constExported*: bool
      isDomainDecl*: bool
      domainSpec*: AstNode
      domainSpecKind*: string
    of nkModule, nkBlock:
      stmts*: seq[AstNode]
      blockDomain*: AstNode
    of nkDefer:
      deferBody*: AstNode
    of nkReturn, nkDiscard:
      value*: AstNode
    of nkPtrType, nkResultType, nkArrayType:
      elemType*: AstNode
      ## `array[<len>, T]`: длина — константное int-выражение или enum-тип.
      arrayLenNode*: AstNode
    of nkArrayLit:
      elems*: seq[AstNode]
    of nkIndex:
      indexObj*: AstNode
      indexExpr*: AstNode
    of nkCast:
      castTypeNode*: AstNode
      castOperand*: AstNode
    of nkAddr:
      addrOperand*: AstNode
      ## `unsafeAddr` — адрес неизменяемого lvalue (проверка изменяемости снята).
      addrUnsafe*: bool
    of nkFieldDecl:
      declFieldName*: string
      declFieldExported*: bool
      declFieldType*: AstNode
    of nkEnumItem:
      enumItemName*: string
      enumItemExported*: bool
      enumValueNode*: AstNode
    of nkCase:
      caseSelector*: AstNode
      caseArms*: seq[AstNode]
      caseHasElse*: bool
    of nkCaseArm:
      armPatterns*: seq[AstNode]
      armIsElse*: bool
      armBody*: AstNode
    of nkNamedField:
      namedName*: string
      namedValue*: AstNode
    of nkAssign:
      lhs*: AstNode
      rhs*: AstNode
    of nkDeref:
      derefObj*: AstNode
    of nkSpawn:
      spawnCall*: AstNode
      domainExpr*: AstNode
      poolMode*: string
      poolSym*: int
    of nkAwait:
      awaitTask*: AstNode
    of nkBoolLit:
      boolVal*: bool
    of nkIf:
      cond*: AstNode
      thenBody*: AstNode
      elseBody*: AstNode
    of nkWhile:
      whileCond*: AstNode
      whileBody*: AstNode
    of nkBreak, nkContinue:
      discard
    of nkTryBlock:
      tryBody*: AstNode
    of nkCatch:
      catchOperand*: AstNode
      catchArms*: seq[AstNode]
    of nkCatchArm:
      patternName*: string
      isElse*: bool
      action*: AstNode
    of nkErrdefer:
      edBody*: AstNode
    of nkPropagate:
      discard
    of nkConceptReq:
      reqSelf*: string
      reqName*: string
      reqRet*: AstNode
    of nkFor:
      forName*: string
      forExpr*: AstNode
      forBody*: AstNode
    of nkProcType:
      procTypeParams*: seq[AstNode]
      procTypeRet*: AstNode

proc newNode*(kind: NodeKind; line, col: int): AstNode =
  AstNode(kind: kind, line: line, col: col)

proc add*(n: AstNode; child: AstNode) =
  n.stmts.add child

proc dumpAst*(n: AstNode; indent = 0): string =
  if n.isNil:
    return ""
  let pad = repeat(' ', indent * 2)
  result = pad & $n.kind
  case n.kind
  of nkIdent: result.add " " & n.name
  of nkTypeName: result.add " " & n.typeName
  of nkTypeApply: result.add " " & n.appliedName & "[" & $n.appliedArgs.len & "]"
  of nkArrayLit: result.add " [" & $n.elems.len & "]"
  of nkIndex: result.add " []"
  of nkCast: result.add " cast"
  of nkAddr: result.add(if n.addrUnsafe: " unsafeAddr" else: " addr")
  of nkIntLit: result.add " " & $n.intVal
  of nkFloatLit: result.add " " & $n.floatVal
  of nkCharLit: result.add " '" & $n.charVal & "'"
  of nkStrLit: result.add " " & repr(n.strVal)
  of nkPragma: result.add " " & n.pragmaName & "=" & n.pragmaValue
  of nkFromImport:
    result.add " " & n.modulePath
    if n.moduleAlias.len > 0:
      result.add " as " & n.moduleAlias
    if n.importAll: result.add " *"
    elif n.names.len > 0:
      result.add " ["
      for i, name in n.names:
        if i > 0: result.add ", "
        result.add name
        if i < n.nameAliases.len and n.nameAliases[i].len > 0:
          result.add " as " & n.nameAliases[i]
      result.add "]"
  of nkExport:
    result.add " "
    if n.exportPath.len > 0:
      result.add "from " & n.exportPath
    else:
      result.add n.exportNames.join(", ")
  of nkTypeDecl: result.add " " & n.declName
  of nkFieldDecl: result.add " " & n.declFieldName
  of nkEnumItem: result.add " " & n.enumItemName
  of nkConst: result.add " " & n.varName
  of nkCaseArm:
    if n.armIsElse:
      result.add " else"
    else:
      result.add " of[" & $n.armPatterns.len & "]"
  of nkNamedField: result.add " " & n.namedName
  of nkAssign: result.add " ="
  of nkProcDecl: result.add " " & n.procName
  of nkField: result.add " ." & n.fieldName
  of nkBinary, nkUnary: result.add " " & n.op
  else: discard
  result.add "\n"
  case n.kind
  of nkModule, nkBlock:
    for s in n.stmts:
      result.add dumpAst(s, indent + 1)
  of nkProcDecl:
    for p in n.params:
      result.add dumpAst(p, indent + 1)
    result.add dumpAst(n.retTypeNode, indent + 1)
    result.add dumpAst(n.body, indent + 1)
  of nkDefer:
    result.add dumpAst(n.deferBody, indent + 1)
  of nkReturn, nkDiscard:
    result.add dumpAst(n.value, indent + 1)
  of nkCall:
    result.add dumpAst(n.callee, indent + 1)
    for a in n.args:
      result.add dumpAst(a, indent + 1)
  of nkField:
    result.add dumpAst(n.obj, indent + 1)
  of nkTypeDecl:
    for f in n.typeFields:
      result.add dumpAst(f, indent + 1)
    for e in n.enumItems:
      result.add dumpAst(e, indent + 1)
  of nkEnumItem:
    result.add dumpAst(n.enumValueNode, indent + 1)
  of nkConst:
    result.add dumpAst(n.varTypeNode, indent + 1)
    result.add dumpAst(n.init, indent + 1)
  of nkCase:
    result.add dumpAst(n.caseSelector, indent + 1)
    for arm in n.caseArms:
      result.add dumpAst(arm, indent + 1)
  of nkCaseArm:
    for pat in n.armPatterns:
      result.add dumpAst(pat, indent + 1)
    result.add dumpAst(n.armBody, indent + 1)
  of nkTry:
    result.add dumpAst(n.operand, indent + 1)
  of nkBinary, nkUnary:
    result.add dumpAst(n.a, indent + 1)
    result.add dumpAst(n.b, indent + 1)
  of nkLet, nkVar:
    result.add dumpAst(n.init, indent + 1)
  of nkParam:
    result.add dumpAst(n.paramTypeNode, indent + 1)
  of nkPtrType, nkResultType, nkArrayType:
    result.add dumpAst(n.elemType, indent + 1)
    result.add dumpAst(n.arrayLenNode, indent + 1)
  of nkArrayLit:
    for e in n.elems:
      result.add dumpAst(e, indent + 1)
  of nkIndex:
    result.add dumpAst(n.indexObj, indent + 1)
    result.add dumpAst(n.indexExpr, indent + 1)
  of nkCast:
    result.add dumpAst(n.castTypeNode, indent + 1)
    result.add dumpAst(n.castOperand, indent + 1)
  of nkAddr:
    result.add dumpAst(n.addrOperand, indent + 1)
  of nkFieldDecl:
    result.add dumpAst(n.declFieldType, indent + 1)
  of nkNamedField:
    result.add dumpAst(n.namedValue, indent + 1)
  of nkAssign:
    result.add dumpAst(n.lhs, indent + 1)
    result.add dumpAst(n.rhs, indent + 1)
  of nkDeref:
    result.add dumpAst(n.derefObj, indent + 1)
  of nkSpawn:
    result.add dumpAst(n.spawnCall, indent + 1)
  of nkAwait:
    result.add dumpAst(n.awaitTask, indent + 1)
  of nkBoolLit:
    result.add(if n.boolVal: " true" else: " false")
  of nkIf:
    if n.isWhen:
      result.add " when"
    else:
      result.add " if"
    result.add dumpAst(n.cond, indent + 1)
    result.add dumpAst(n.thenBody, indent + 1)
    result.add dumpAst(n.elseBody, indent + 1)
  of nkWhile:
    result.add dumpAst(n.whileCond, indent + 1)
    result.add dumpAst(n.whileBody, indent + 1)
  of nkTryBlock:
    result.add dumpAst(n.tryBody, indent + 1)
  of nkCatch:
    result.add dumpAst(n.catchOperand, indent + 1)
    for a in n.catchArms:
      result.add dumpAst(a, indent + 1)
  of nkCatchArm:
    result.add " " & (if n.isElse: "else" else: n.patternName)
    result.add dumpAst(n.action, indent + 1)
  of nkErrdefer:
    result.add dumpAst(n.edBody, indent + 1)
  of nkPropagate:
    discard
  of nkConceptReq:
    result.add " " & n.reqSelf & "." & n.reqName & "():"
    result.add dumpAst(n.reqRet, indent + 1)
  of nkFor:
    result.add " " & n.forName & " in"
    result.add dumpAst(n.forExpr, indent + 1)
    result.add dumpAst(n.forBody, indent + 1)
  of nkProcType:
    result.add " proc("
    for p in n.procTypeParams:
      result.add dumpAst(p, indent + 1)
    result.add "):"
    result.add dumpAst(n.procTypeRet, indent + 1)
  of nkTypeApply:
    for a in n.appliedArgs:
      result.add dumpAst(a, indent + 1)
  else: discard

proc children*(n: AstNode): seq[AstNode] =
  ## Дочерние узлы для обходов AST (без типовых узлов объявлений).
  if n.isNil:
    return
  template addIf(x: AstNode) =
    if x != nil:
      result.add x
  case n.kind
  of nkModule, nkBlock:
    for s in n.stmts:
      result.add s
  of nkDefer:
    addIf n.deferBody
  of nkReturn, nkDiscard:
    addIf n.value
  of nkCall:
    addIf n.callee
    for a in n.args:
      result.add a
    for a in n.genericArgs:
      result.add a
  of nkField:
    addIf n.obj
  of nkUnary, nkBinary:
    addIf n.a
    addIf n.b
  of nkTry:
    addIf n.operand
  of nkLet, nkVar, nkConst:
    addIf n.varTypeNode
    addIf n.init
  of nkCase:
    addIf n.caseSelector
    for arm in n.caseArms:
      result.add arm
  of nkCaseArm:
    for pat in n.armPatterns:
      result.add pat
    addIf n.armBody
  of nkEnumItem:
    addIf n.enumValueNode
  of nkAssign:
    addIf n.lhs
    addIf n.rhs
  of nkDeref:
    addIf n.derefObj
  of nkSpawn:
    addIf n.spawnCall
  of nkAwait:
    addIf n.awaitTask
  of nkIf:
    addIf n.cond
    addIf n.thenBody
    addIf n.elseBody
  of nkWhile:
    addIf n.whileCond
    addIf n.whileBody
  of nkTryBlock:
    addIf n.tryBody
  of nkCatch:
    addIf n.catchOperand
    for a in n.catchArms:
      result.add a
  of nkCatchArm:
    addIf n.action
  of nkErrdefer:
    addIf n.edBody
  of nkFor:
    addIf n.forExpr
    addIf n.forBody
  of nkNamedField:
    addIf n.namedValue
  of nkTypeApply:
    for a in n.appliedArgs:
      result.add a
  of nkPtrType, nkResultType:
    addIf n.elemType
  of nkArrayType:
    addIf n.elemType
    addIf n.arrayLenNode
  of nkArrayLit:
    for e in n.elems:
      result.add e
  of nkIndex:
    addIf n.indexObj
    addIf n.indexExpr
  of nkCast:
    addIf n.castTypeNode
    addIf n.castOperand
  of nkAddr:
    addIf n.addrOperand
  of nkProcType:
    for p in n.procTypeParams:
      result.add p
    addIf n.procTypeRet
  of nkFieldDecl:
    addIf n.declFieldType
  of nkParam:
    addIf n.paramTypeNode
  of nkConceptReq:
    addIf n.reqRet
  else:
    discard

proc cloneAst*(n: AstNode): AstNode =
  if n.isNil:
    return nil
  result = newNode(n.kind, n.line, n.col)
  result.symId = -1
  result.genericParams = n.genericParams
  result.autoTry = n.autoTry
  result.autoResultType = n.autoResultType
  result.errorCode = n.errorCode
  result.originId = n.originId
  result.diverges = n.diverges
  result.declConcept = n.declConcept
  result.conceptSelf = n.conceptSelf
  result.conceptReqs = n.conceptReqs
  result.declAlias = n.declAlias
  result.aliasTypeNode = cloneAst(n.aliasTypeNode)
  result.declDistinct = n.declDistinct
  result.distinctBaseNode = cloneAst(n.distinctBaseNode)
  result.forVarSym = n.forVarSym
  result.forNextSym = n.forNextSym
  result.forElemType = n.forElemType
  result.forKind = n.forKind
  result.isWhen = n.isWhen
  case n.kind
  of nkIdent: result.name = n.name
  of nkTypeName: result.typeName = n.typeName
  of nkTypeApply:
    result.appliedName = n.appliedName
    for a in n.appliedArgs:
      result.appliedArgs.add cloneAst(a)
  of nkIntLit:
    result.intVal = n.intVal
    result.intText = n.intText
  of nkFloatLit:
    result.floatVal = n.floatVal
    result.floatText = n.floatText
  of nkCharLit: result.charVal = n.charVal
  of nkStrLit: result.strVal = n.strVal
  of nkUnary, nkBinary:
    result.op = n.op
    result.a = cloneAst(n.a)
    result.b = cloneAst(n.b)
  of nkTry:
    result.operand = cloneAst(n.operand)
  of nkField:
    result.obj = cloneAst(n.obj)
    result.fieldName = n.fieldName
  of nkCall:
    result.callee = cloneAst(n.callee)
    for a in n.args:
      result.args.add cloneAst(a)
    for a in n.genericArgs:
      result.genericArgs.add cloneAst(a)
  of nkPragma:
    result.pragmaName = n.pragmaName
    result.pragmaValue = n.pragmaValue
  of nkFromImport:
    result.modulePath = n.modulePath
    result.names = n.names
    result.nameAliases = n.nameAliases
    result.moduleAlias = n.moduleAlias
    result.importAll = n.importAll
  of nkExport:
    result.exportPath = n.exportPath
    result.exportNames = n.exportNames
  of nkTypeDecl:
    result.declName = n.declName
    result.exportedDecl = n.exportedDecl
    result.importedDecl = n.importedDecl
    result.cNameDecl = n.cNameDecl
    result.genericParams = n.genericParams
    result.declEnum = n.declEnum
    for p in n.declPragmas:
      result.declPragmas.add cloneAst(p)
    for f in n.typeFields:
      result.typeFields.add cloneAst(f)
    for e in n.enumItems:
      result.enumItems.add cloneAst(e)
  of nkEnumItem:
    result.enumItemName = n.enumItemName
    result.enumItemExported = n.enumItemExported
    result.enumValueNode = cloneAst(n.enumValueNode)
  of nkParam:
    result.paramName = n.paramName
    result.paramVar = n.paramVar
    result.paramTypeNode = cloneAst(n.paramTypeNode)
  of nkProcDecl:
    result.procName = n.procName
    result.exportedProc = n.exportedProc
    result.genericParams = n.genericParams
    for p in n.params:
      result.params.add cloneAst(p)
    result.retTypeNode = cloneAst(n.retTypeNode)
    result.body = cloneAst(n.body)
    for p in n.procPragmas:
      result.procPragmas.add cloneAst(p)
  of nkLet, nkVar, nkConst:
    result.varName = n.varName
    result.varTypeNode = cloneAst(n.varTypeNode)
    result.init = cloneAst(n.init)
    result.constExported = n.constExported
    result.isDomainDecl = n.isDomainDecl
    result.domainSpec = cloneAst(n.domainSpec)
    result.domainSpecKind = n.domainSpecKind
  of nkModule, nkBlock:
    for s in n.stmts:
      result.stmts.add cloneAst(s)
    result.blockDomain = cloneAst(n.blockDomain)
  of nkDefer:
    result.deferBody = cloneAst(n.deferBody)
  of nkReturn, nkDiscard:
    result.value = cloneAst(n.value)
  of nkPtrType, nkResultType:
    result.elemType = cloneAst(n.elemType)
  of nkArrayType:
    result.elemType = cloneAst(n.elemType)
    result.arrayLenNode = cloneAst(n.arrayLenNode)
  of nkArrayLit:
    for e in n.elems:
      result.elems.add cloneAst(e)
  of nkIndex:
    result.indexObj = cloneAst(n.indexObj)
    result.indexExpr = cloneAst(n.indexExpr)
  of nkCast:
    result.castTypeNode = cloneAst(n.castTypeNode)
    result.castOperand = cloneAst(n.castOperand)
  of nkAddr:
    result.addrOperand = cloneAst(n.addrOperand)
    result.addrUnsafe = n.addrUnsafe
  of nkFieldDecl:
    result.declFieldName = n.declFieldName
    result.declFieldExported = n.declFieldExported
    result.declFieldType = cloneAst(n.declFieldType)
  of nkNamedField:
    result.namedName = n.namedName
    result.namedValue = cloneAst(n.namedValue)
  of nkAssign:
    result.lhs = cloneAst(n.lhs)
    result.rhs = cloneAst(n.rhs)
  of nkDeref:
    result.derefObj = cloneAst(n.derefObj)
  of nkSpawn:
    result.spawnCall = cloneAst(n.spawnCall)
    result.domainExpr = cloneAst(n.domainExpr)
  of nkAwait:
    result.awaitTask = cloneAst(n.awaitTask)
  of nkBoolLit:
    result.boolVal = n.boolVal
  of nkIf:
    result.cond = cloneAst(n.cond)
    result.thenBody = cloneAst(n.thenBody)
    result.elseBody = cloneAst(n.elseBody)
  of nkWhile:
    result.whileCond = cloneAst(n.whileCond)
    result.whileBody = cloneAst(n.whileBody)
  of nkBreak, nkContinue:
    discard
  of nkCase:
    result.caseSelector = cloneAst(n.caseSelector)
    result.caseHasElse = n.caseHasElse
    for arm in n.caseArms:
      result.caseArms.add cloneAst(arm)
  of nkCaseArm:
    result.armIsElse = n.armIsElse
    result.armBody = cloneAst(n.armBody)
    for pat in n.armPatterns:
      result.armPatterns.add cloneAst(pat)
  of nkTryBlock:
    result.tryBody = cloneAst(n.tryBody)
  of nkCatch:
    result.catchOperand = cloneAst(n.catchOperand)
    for a in n.catchArms:
      result.catchArms.add cloneAst(a)
  of nkCatchArm:
    result.patternName = n.patternName
    result.isElse = n.isElse
    result.action = cloneAst(n.action)
  of nkErrdefer:
    result.edBody = cloneAst(n.edBody)
  of nkPropagate:
    discard
  of nkConceptReq:
    result.reqSelf = n.reqSelf
    result.reqName = n.reqName
    result.reqRet = cloneAst(n.reqRet)
  of nkFor:
    result.forName = n.forName
    result.forExpr = cloneAst(n.forExpr)
    result.forBody = cloneAst(n.forBody)
  of nkProcType:
    result.procTypeRet = cloneAst(n.procTypeRet)
    for p in n.procTypeParams:
      result.procTypeParams.add cloneAst(p)
