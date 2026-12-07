## Символы, области видимости, модули.

import std/tables
import ast, types, threads

type
  SymKind* = enum
    skProc, skVar, skLet, skParam, skType, skModule, skBuiltin, skConcept,
    skConst

  ConstKind* = enum
    ckInt, ckFloat, ckString, ckBool

  Symbol* = ref object
    id*: int
    kind*: SymKind
    name*: string
    cname*: string
    typ*: Type
    node*: AstNode
    exported*: bool
    external*: bool
    byRef*: bool
    modulePath*: string
    paramNames*: seq[string]
    paramVars*: seq[bool]
    paramSyms*: seq[Symbol]
    builtin*: string
    propagate*: bool
    destructor*: bool
    autoDestroy*: bool
    isGeneric*: bool
    genericParams*: seq[string]
    typeArgs*: seq[Type]
    templateId*: int
    monoDepth*: int
    conceptSelf*: string
    conceptReqs*: seq[AstNode]
    typeEnv*: Table[string, Type]
    constKind*: ConstKind
    constInt*: int64
    constUInt*: uint64
    constFloat*: float64
    constStr*: string
    constBool*: bool
    isPure*: bool
    isLockfreeTrusted*: bool
    ## {.parallel.}: автор утверждает, что процедуру можно исполнять
    ## параллельно. Прагма ничего не разрешает — она требует, чтобы анализ
    ## с этим согласился, иначе E-PARALLEL.
    wantsParallel*: bool

  Scope* = ref object
    parent*: Scope
    syms*: Table[string, Symbol]

  ModuleInfo* = ref object
    path*: string
    file*: string
    profile*: string
    headers*: seq[string]
    links*: seq[string]
    ast*: AstNode
    scope*: Scope
    exports*: Table[string, Symbol]
    importNodes*: seq[AstNode]
    imported*: Table[string, ModuleInfo]
    isEntry*: bool
    autodestroy*: bool
    threads*: ThreadsMode

proc newScope*(parent: Scope = nil): Scope =
  Scope(parent: parent, syms: initTable[string, Symbol]())

proc define*(s: Scope; sym: Symbol) =
  s.syms[sym.name] = sym

proc lookup*(s: Scope; name: string): Symbol =
  var cur = s
  while cur != nil:
    if cur.syms.hasKey(name):
      return cur.syms[name]
    cur = cur.parent
  nil

proc hasOwn*(s: Scope; name: string): bool =
  s.syms.hasKey(name)

proc addExport*(m: ModuleInfo; sym: Symbol) =
  m.exports[sym.name] = sym
