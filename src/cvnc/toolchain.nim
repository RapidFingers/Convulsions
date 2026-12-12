## Контракт C-тулчейна: выбор компилятора, его проба и диалект флагов.
##
## Всё, что зависит от конкретного компилятора, живёт здесь: имя, проба,
## флаги компиляции и линковки, вызов препроцессора, ключ выходного файла,
## суффикс объекта. `driver.nim` о контракте знает, о диалекте — нет.

import std/[os, osproc, streams, strutils]
import options, progress, diag, threads

type
  CcDialect* = enum
    cdGcc   ## gcc, cc и совместимые: -std, -o, -Wl, -l
    cdClang ## clang: тот же CLI, но свой список подавлений

  CcDriver* = object
    name*: string
    exe*: string
    version*: string
    dialect*: CcDialect
    objSuffix*: string
    probeArgs*: seq[string]

const
  ## Имена, которые --cc понимает как профиль; всё остальное — путь.
  knownCcNames* = ["gcc", "clang"]
  msvcName* = "msvc"

proc dialectFor(name: string): CcDialect =
  if extractFilename(name).toLowerAscii.startsWith("clang"):
    cdClang
  else:
    cdGcc

proc makeDriver(name, exe: string; dialect = cdGcc): CcDriver =
  CcDriver(name: name, exe: exe, dialect: dialect, objSuffix: ".o",
           probeArgs: @["--version"])

proc probe*(d: var CcDriver): bool =
  ## Проверяет, что компилятор запускается и отвечает на свою пробу.
  progress.verbose("проверка cc: " & d.exe)
  try:
    let p = startProcess(d.exe, args = d.probeArgs,
                         options = {poUsePath, poStdErrToStdOut})
    d.version = p.outputStream.readAll()
    result = p.waitForExit() == 0
    p.close()
  except OSError:
    result = false
  progress.verbose("cc " & d.exe & ": " & (if result: "ok" else: "не найден"))

proc resolveCc*(spec: string): CcDriver =
  ## Разрешает --cc: имя профиля, auto или путь к GCC-совместимому компилятору.
  var want = spec.strip()
  if want == "auto":
    want = ""
  if want == msvcName:
    fail("E-CC-UNSUPPORTED", "", 0, 0,
         "диалект msvc ещё не реализован",
         "допустимы --cc=gcc, --cc=clang, --cc=auto или путь к компилятору")

  var cands: seq[string]
  var named = false
  if want.len == 0:
    if existsEnv("CC"):
      cands = @[getEnv("CC")]
    else:
      cands = @["gcc", "clang", "cc"]
  elif want in knownCcNames:
    named = true
    cands = @[want]
  else:
    progress.verbose("--cc: '" & want &
                     "' не имя профиля — считаю путём к компилятору")
    cands = @[want]

  for cand in cands:
    var d = makeDriver(if named: want else: extractFilename(cand), cand,
                       dialectFor(cand))
    if d.probe:
      progress.verbose("cc найден: " & cand)
      return d
  fail("E-CC-NOT-FOUND", "", 0, 0, "C-компилятор не найден",
       "укажите --cc=gcc|clang|auto|<путь> или установите компилятор в PATH")

proc addFlags(args: var seq[string]; text: string) =
  for f in text.splitWhitespace():
    if f.len > 0:
      args.add f

proc compileArgs*(d: CcDriver; opts: BuildOptions;
                  runtimeDir, genDir: string): seq[string] =
  ## Флаги одной единицы трансляции.
  case d.dialect
  of cdGcc, cdClang:
    result = @["-std=c11", "-Wall", "-Wextra", "-Werror"]
    if d.dialect == cdGcc:
      # -Wno-discarded-qualifiers — предупреждение только gcc; clang на нём
      # с -Werror падает (unknown warning option).
      result.add "-Wno-discarded-qualifiers"
    else:
      # g_loop_running в рантайме читается только в POSIX-ветке; на Windows
      # clang видит запись без чтения и валит сборку через -Werror.
      result.add "-Wno-unused-but-set-global"
    result.add @["-Wno-incompatible-pointer-types",
                 "-ffunction-sections", "-fdata-sections",
                 "-I", absolutePath(runtimeDir), "-I", absolutePath(genDir)]
    if opts.release:
      result.add @["-O2", "-DNDEBUG"]
    else:
      result.add @["-O0", "-g3", "-fno-omit-frame-pointer",
                   "-DCVN_DEBUG_ALLOC=1"]
      if opts.leakCheck == lcFail:
        result.add "-DCVN_DEBUG_LEAK_FAIL=1"
    if opts.threads == tmThreads:
      # Сборка threads не должна тянуть fiber-исполнитель даже через debug-проверки
      # аллокаторов (см. runtime/cvnrt_alloc_internal.h). Имя не CVN_THREADS_OS:
      # так называется enum-константа в cvnrt.h.
      result.add "-DCVN_THREADS_RUNTIME=1"
    if opts.lib:
      when not defined(windows):
        # Разделяемая библиотека: PIC обязателен, а наружу должны торчать только
        # экспорты моста (--extra-c) — сгенерированные cvn_m_* остаются скрытыми.
        result.add @["-fPIC", "-fvisibility=hidden"]
    result.addFlags(opts.cflags)

proc objectArgs*(d: CcDriver; base: seq[string];
                 sourcePath, objPath: string): seq[string] =
  ## Компиляция одной единицы в объект: ключ выхода у каждого свой.
  case d.dialect
  of cdGcc, cdClang:
    base & @["-c", sourcePath, "-o", objPath]

proc preprocessArgs*(d: CcDriver; base: seq[string];
                     outFile, sourcePath: string): seq[string] =
  ## Препроцессинг в файл: по нему отбираются runtime-юниты.
  case d.dialect
  of cdGcc, cdClang:
    base & @["-E", "-w", "-o", outFile, sourcePath]

proc linkArgs*(d: CcDriver; opts: BuildOptions; outAbs: string;
               objects, libs: seq[string]): seq[string] =
  ## Линковка объектов в exe/dll.
  case d.dialect
  of cdGcc, cdClang:
    result = @["-o", outAbs]
    if opts.lib:
      result.add "-shared"
    for obj in objects:
      result.add obj
    if opts.gui and effectiveTargetOs(opts) == "windows":
      # MinGW: подсистема windows, точка входа WinMainCRTStartup; CRT даёт
      # WinMain-обёртку, которая вызывает сгенерированный main.
      result.add "-mwindows"
    when defined(windows) or defined(linux):
      result.add "-Wl,--gc-sections"
    elif defined(macosx):
      result.add "-Wl,-dead_strip"
    when defined(windows):
      result.add "-lws2_32"
    else:
      result.add "-pthread"
    when defined(linux):
      result.add "-ldl"
      if opts.lib:
        # ELF по умолчанию разрешает неразрешённые символы в .so; запрещаем,
        # чтобы link-repair подтянул недостающие runtime-юниты.
        result.add "-Wl,--no-undefined"
    for lib in libs:
      result.add "-l" & lib
    result.addFlags(opts.ldflags)
