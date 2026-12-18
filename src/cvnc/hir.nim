## HIR: линейные инструкции со слотами и метками (достаточно для MVP).

import types

type
  HirOp* = enum
    hiLabel, hiJmp, hiJmpIfFalse, hiConstInt, hiConstU64, hiConstWide,
    hiConstFloat, hiConstStr, hiConstWStr, hiCall, hiPrint,
    hiCallPtr, hiFuncRef, hiDestroy,
    hiCheckResult, hiCheckResultRegion,
    hiExtractOk, hiMov, hiBinary, hiStrEqual, hiWStrEqual, hiHash, hiUnary, hiRet,
    hiRetVal, hiRetErrFrom, hiExtractErr, hiCleanupFail,
    hiErrDetail, hiErrMessage, hiErrOrigin,
    hiConv, hiStrLen, hiAssert, hiPathGet, hiPathSet, hiPathAddr,
    hiPathDestroy, hiLoadPtr, hiStorePtr, hiObjInit, hiObjCreate,
    hiObjFree, hiSizeof, hiAlignof, hiOffsetof, hiSpawn, hiAwait,
    hiJsonEncode, hiJsonDecode, hiJsonFree, hiIsNull, hiFail,
    hiStrPtr, hiPtrOffset, hiPtrCast, hiPtrLoad, hiPtrStore, hiAddrSlot,
    hiResultErrCode, hiArrayLit, hiElemAddr, hiReinterpret, hiPoolConfigure, hiPoolCount,
    hiErrPathReset, hiNop

  HirInstr* = object
    op*: HirOp
    dst*: int
    a*: int
    b*: int
    c*: int
    symId*: int
    imm*: int64
    uimm*: uint64
    wideLow*: uint64
    wideHigh*: uint64
    wideSigned*: bool
    fimm*: float64
    strIdx*: int
    label*: int
    text*: string
    where*: string
    convType*: Type
    typeRef*: Type
    siteId*: int
    rootPtr*: bool
    path*: seq[string]
    args*: seq[int]
    chunks*: seq[string]

  HirProc* = object
    symId*: int
    slotTypes*: seq[Type]
    ## Исходные имена слотов (параллельно slotTypes): "", если слот
    ## временный. Нужны кодогену для читаемых имён локалов в debug-C.
    slotNames*: seq[string]
    paramCount*: int
    labelCount*: int
    instrs*: seq[HirInstr]

proc newInstr*(op: HirOp): HirInstr =
  HirInstr(op: op, dst: -1, a: -1, b: -1, symId: -1, strIdx: -1,
           label: -1, siteId: -1, args: @[])

proc dumpHir*(hp: HirProc): string =
  result = "proc #" & $hp.symId & " slots=" & $hp.slotTypes.len & "\n"
  for ins in hp.instrs:
    result.add "  " & $ins.op
    if ins.dst >= 0: result.add " dst=v" & $ins.dst
    if ins.a >= 0: result.add " a=v" & $ins.a
    if ins.b >= 0: result.add " b=v" & $ins.b
    if ins.symId >= 0: result.add " sym=#" & $ins.symId
    if ins.strIdx >= 0: result.add " str=" & $ins.strIdx
    if ins.label >= 0: result.add " L" & $ins.label
    if ins.imm != 0: result.add " imm=" & $ins.imm
    if ins.args.len > 0:
      result.add " args=["
      for i, a in ins.args:
        if i > 0: result.add ","
        result.add "v" & $a
      result.add "]"
    result.add "\n"
