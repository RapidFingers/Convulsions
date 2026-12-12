## Диспетчер бэкендов кодогенерации: C и заготовка нативного.
##
## Контракт не знает про флаги C и объектные файлы: бэкенд отдаёт Artifact,
## а линковку C по-прежнему делает driver (ей нужны cc, кэш и runCC).
## Нативный линкер появится здесь же — рядом с emitNative.

import options, diag, sema, hir, cgen

type
  Artifact* = ref object
    ## Результат эмиссии. C-бэкенд кладёт сюда исходники; нативный положит
    ## объектный код, когда он появится.
    files*: seq[GeneratedFile]

proc emitC*(prog: Program; hirs: seq[HirProc]): Artifact =
  Artifact(files: emitProgram(prog, hirs))

proc emitNative*(prog: Program; hirs: seq[HirProc]): Artifact =
  ## Заготовка: отказ до C-фазы, без молчаливого отката на gcc.
  fail("E-BACKEND-UNIMPLEMENTED", "", 0, 0,
       "нативный бэкенд не реализован",
       "точка расширения — src/cvnc/backend.nim, proc emitNative; " &
         "ближайший рабочий путь — --backend=c")

proc linkNative*(outAbs: string; objects: seq[string]): string =
  ## Заготовка нативного линкера: C-линковка живёт в driver.
  fail("E-BACKEND-UNIMPLEMENTED", "", 0, 0,
       "нативный линкер не реализован",
       "точка расширения — src/cvnc/backend.nim, proc linkNative; " &
         "ближайший рабочий путь — --backend=c")

proc emitFor*(backend: Backend; prog: Program; hirs: seq[HirProc]): Artifact =
  case backend
  of bkC:
    emitC(prog, hirs)
  of bkNative:
    emitNative(prog, hirs)
