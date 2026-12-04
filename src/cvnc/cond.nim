## Раскрытие `when defined(...)` до загрузки импортов и sema.

import ast, diag

proc failCond(n: AstNode; file, msg: string) {.noreturn.} =
  fail("E-WHEN-COND", file, n.line, n.col, msg,
       "допустимо: defined(NAME), not, and, or, true/false")

proc evalWhen(n: AstNode; defines: seq[string]; file: string): bool =
  if n == nil:
    fail("E-WHEN-COND", file, 0, 0, "пустое условие when",
         "допустимо: defined(NAME), not, and, or, true/false")
  case n.kind
  of nkCall:
    if n.callee != nil and n.callee.kind == nkIdent and
       n.callee.name == "defined":
      if n.args.len == 1 and n.args[0].kind == nkIdent:
        return n.args[0].name in defines
    failCond(n, file, "ожидалось defined(NAME)")
  of nkUnary:
    if n.op == "not":
      return not evalWhen(n.a, defines, file)
    failCond(n, file, "неизвестная унарная операция в when: " & n.op)
  of nkBinary:
    if n.op == "and":
      let left = evalWhen(n.a, defines, file)
      if not left:
        return false
      return evalWhen(n.b, defines, file)
    if n.op == "or":
      let left = evalWhen(n.a, defines, file)
      if left:
        return true
      return evalWhen(n.b, defines, file)
    failCond(n, file, "неизвестная бинарная операция в when: " & n.op)
  of nkBoolLit:
    return n.boolVal
  else:
    failCond(n, file, "неподдерживаемое выражение в when")

proc selectBranch(n: AstNode; defines: seq[string]; file: string): AstNode =
  var cur = n
  while cur != nil:
    if cur.kind != nkIf or not cur.isWhen:
      return nil
    if evalWhen(cur.cond, defines, file):
      return cur.thenBody
    let e = cur.elseBody
    if e == nil:
      return nil
    if e.kind == nkIf and e.isWhen:
      cur = e
    else:
      return e
  return nil

proc resolveNode(n: AstNode; defines: seq[string]; file: string)

proc resolveStmts(stmts: var seq[AstNode]; defines: seq[string]; file: string) =
  var filtered: seq[AstNode]
  for s in stmts:
    if s.kind == nkIf and s.isWhen:
      let chosen = selectBranch(s, defines, file)
      if chosen != nil:
        resolveNode(chosen, defines, file)
        for x in chosen.stmts:
          filtered.add x
    else:
      resolveNode(s, defines, file)
      filtered.add s
  stmts = filtered

proc resolveAction(n: AstNode; defines: seq[string]; file: string): AstNode =
  if n != nil and n.kind == nkIf and n.isWhen:
    let chosen = selectBranch(n, defines, file)
    if chosen == nil:
      return newNode(nkBlock, n.line, n.col)
    resolveNode(chosen, defines, file)
    return chosen
  resolveNode(n, defines, file)
  return n

proc resolveNode(n: AstNode; defines: seq[string]; file: string) =
  if n == nil:
    return
  case n.kind
  of nkModule, nkBlock:
    resolveStmts(n.stmts, defines, file)
  of nkProcDecl:
    resolveNode(n.body, defines, file)
  of nkIf:
    resolveNode(n.thenBody, defines, file)
    resolveNode(n.elseBody, defines, file)
  of nkWhile:
    resolveNode(n.whileBody, defines, file)
  of nkFor:
    resolveNode(n.forBody, defines, file)
  of nkCase:
    for arm in n.caseArms:
      resolveNode(arm.armBody, defines, file)
  of nkConst:
    discard
  of nkDefer:
    resolveNode(n.deferBody, defines, file)
  of nkErrdefer:
    resolveNode(n.edBody, defines, file)
  of nkTryBlock:
    resolveNode(n.tryBody, defines, file)
  of nkCatch:
    for arm in n.catchArms:
      resolveNode(arm, defines, file)
  of nkCatchArm:
    n.action = resolveAction(n.action, defines, file)
  else:
    discard

proc resolveWhens*(root: AstNode; defines: seq[string]; file: string) =
  resolveNode(root, defines, file)
