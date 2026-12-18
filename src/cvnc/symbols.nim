## Символы, области видимости, модули.

import std/tables
import std/strutils
import ast, types, threads, diag

type
  SymKind* = enum
    skProc, skVar, skLet, skParam, skType, skModule, skBuiltin, skConcept,
    skConst

  ConstKind* = enum
    ckInt, ckFloat, ckString, ckBool, ckArray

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
    ## {.pool: "name".} на процедуре: домен, которому она принадлежит.
    ## Пусто — домен не задан явно (наследуется от порождающей задачи).
    poolName*: string
    ## Семейство доменов, объявленное через `let name = domain N`.
    isPool*: bool
    poolCount*: int
    poolBase*: int
    poolDynamic*: bool
    ## {.dynlib: "name".}: библиотека и символ разрешаются в рантайме;
    ## cname — сгенерированная C-обёртка, dynlibSymbol — имя для dlsym.
    dynamic*: bool
    dynlibName*: string
    dynlibSymbol*: string
    ## {.stdcall.}: соглашение вызова Win32 stdcall. В C попадает макросом
    ## CVN_STDCALL, который раскрывается в __stdcall только на 32-битном
    ## Windows; на x64 и POSIX соглашение одно, и макрос пуст.
    stdcall*: bool
    ## skModule: модуль, на который ссылается алиас пространства имён.
    targetModule*: ModuleInfo

  Scope* = ref object
    parent*: Scope
    syms*: Table[string, Symbol]
    ## Алиасы импорта (`from ... as`, `import ... as`): имя -> символ.
    aliases*: Table[string, Symbol]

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
    ## Прагма {.threads.} объявлена явно. Модуль без неё — общий:
    ## совместим с любым режимом программы.
    threadsExplicit*: bool
    threadsLine*: int
    ## {.pool: "name".} на модуле: объявление домена и домен по умолчанию
    ## для тел задач этого модуля (см. src/cvnc/pools.nim).
    poolName*: string
    poolSize*: int
    poolLine*: int
    ## Ошибки верхнего уровня из парсера (мультиошибки фазы 1): собираются по
    ## всем загруженным модулям и поднимаются вместе (diag.multiDiag).
    parseErrors*: seq[ref CvnError]

proc newScope*(parent: Scope = nil): Scope =
  Scope(parent: parent, syms: initTable[string, Symbol](),
        aliases: initTable[string, Symbol]())

proc define*(s: Scope; sym: Symbol) =
  s.syms[sym.name] = sym

proc defineAs*(s: Scope; name: string; sym: Symbol) =
  ## Импорт под именем name (в т.ч. алиасом), не меняя sym.name.
  if name == sym.name:
    s.syms[name] = sym
  else:
    s.aliases[name] = sym

proc lookupPlain(s: Scope; name: string): Symbol =
  var cur = s
  while cur != nil:
    if cur.syms.hasKey(name):
      return cur.syms[name]
    if cur.aliases.hasKey(name):
      return cur.aliases[name]
    cur = cur.parent
  nil

proc resolveChain*(root: Symbol; parts: seq[string]; start: int): Symbol =
  ## Проход по экспортам пространств имён начиная с parts[start].
  var sym = root
  for i in start ..< parts.len:
    if sym == nil or sym.kind != skModule or sym.targetModule == nil:
      return nil
    let ex = sym.targetModule.exports
    if not ex.hasKey(parts[i]):
      return nil
    sym = ex[parts[i]]
  sym

proc lookup*(s: Scope; name: string): Symbol =
  ## Обычное имя или цепочка пространств имён `alias.member...`.
  if '.' notin name:
    return s.lookupPlain(name)
  let parts = name.split('.')
  resolveChain(s.lookupPlain(parts[0]), parts, 1)

proc hasOwn*(s: Scope; name: string): bool =
  s.syms.hasKey(name) or s.aliases.hasKey(name)

proc addExport*(m: ModuleInfo; sym: Symbol) =
  m.exports[sym.name] = sym

proc addExportAs*(m: ModuleInfo; name: string; sym: Symbol) =
  m.exports[name] = sym

# --------------------------------------------------------------- домены ---
# Прагма {.pool: "name".} объявляет домен-пул на модуле и выбирает его на
# процедуре. Разбор значения общий для обоих мест: парсер кладёт в
# pragmaValue текст токена как есть, поэтому строковый литерал приходит с
# кавычками (как {.header: "<cvnrt.h>".}), а голый идентификатор — без них
# (как {.threads: fiber.}).

const MainPoolName* = "main"
const PoolNameMaxLen* = 31

proc poolPragmaValue*(raw: string): string =
  ## Значение прагмы домена без обрамляющих кавычек.
  result = raw.strip()
  if result.len >= 2 and result[0] == '"' and result[^1] == '"':
    result = result[1 ..< result.len - 1]

proc poolNameProblem*(name: string): string =
  ## Пусто, если имя синтаксически допустимо, иначе причина.
  ## Зарезервированное имя "main" проверяется отдельно на месте объявления:
  ## выбирать его на процедуре можно.
  if name.len == 0:
    return "пустое имя пула"
  if name.len > PoolNameMaxLen:
    return "имя пула длиннее " & $PoolNameMaxLen & " символов"
  for c in name:
    if not (c in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}):
      return "недопустимый символ '" & $c &
             "' в имени пула (разрешены латиница, цифры и '_')"
  ""
