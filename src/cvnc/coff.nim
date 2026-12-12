## COFF x64: запись объектного файла напрямую, без внешнего ассемблера.
##
## Объект — это набор секций (.text/.rdata/.data), таблица символов и
## релокации. Патчи вперёд по меткам складываются в релокации и применяются
## линкером, поэтому второй проход по коду эмиттеру не нужен.

import std/[sets, tables]

const
  ScnCntCode* = 0x00000020'u32
  ScnCntInitData* = 0x00000040'u32
  ScnMemExecute* = 0x20000000'u32
  ScnMemRead* = 0x40000000'u32
  ScnMemWrite* = 0x80000000'u32

  MachineAmd64* = 0x8664'u16

  ## IMAGE_REL_AMD64_*
  RelAddr64* = 0x0001'u16
  RelAddr32* = 0x0002'u16
  RelRel32* = 0x0004'u16
  RelSecRel* = 0x000B'u16

  SymClassExternal* = 2'u8
  SymClassStatic* = 3'u8

type
  CoffRelocKind* = enum
    crkRel32  ## 4 байта: адрес символа относительно конца поля (call/jmp)
    crkAddr64 ## 8 байт: абсолютный адрес символа (указатели в данных)
    crkSecRel ## 4 байта: смещение внутри секции символа

  CoffReloc* = object
    offset*: int
    target*: string
    kind*: CoffRelocKind
    addend*: int32

  CoffSection* = object
    name*: string
    data*: seq[byte]
    characteristics*: uint32
    alignment*: int
    relocs*: seq[CoffReloc]

  CoffSymbol* = object
    name*: string
    section*: int ## 1-based номер секции; 0 — внешний неопределённый
    value*: int
    function*: bool
    external*: bool

  CoffObject* = object
    sections*: seq[CoffSection]
    symbols*: seq[CoffSymbol]

proc put16*(s: var seq[byte]; v: uint16) =
  s.add byte(v and 0xFF)
  s.add byte((v shr 8) and 0xFF)

proc put32*(s: var seq[byte]; v: uint32) =
  s.add byte(v and 0xFF)
  s.add byte((v shr 8) and 0xFF)
  s.add byte((v shr 16) and 0xFF)
  s.add byte((v shr 24) and 0xFF)

proc put64*(s: var seq[byte]; v: uint64) =
  for i in 0 ..< 8:
    s.add byte((v shr (8 * i)) and 0xFF)

proc patch32*(s: var seq[byte]; at: int; v: uint32) =
  for i in 0 ..< 4:
    s[at + i] = byte((v shr (8 * i)) and 0xFF)

proc patch64*(s: var seq[byte]; at: int; v: uint64) =
  for i in 0 ..< 8:
    s[at + i] = byte((v shr (8 * i)) and 0xFF)

proc alignTo*(n, a: int): int =
  if a <= 1: n
  else: (n + a - 1) div a * a

proc alignBytes*(s: var seq[byte]; a: int) =
  let want = alignTo(s.len, a)
  while s.len < want:
    s.add 0'u8

proc codeSection*(name = ".text"): CoffSection =
  CoffSection(name: name, alignment: 16,
              characteristics: ScnCntCode or ScnMemExecute or ScnMemRead)

proc rdataSection*(name = ".rdata"): CoffSection =
  CoffSection(name: name, alignment: 16,
              characteristics: ScnCntInitData or ScnMemRead)

proc dataSection*(name = ".data"): CoffSection =
  CoffSection(name: name, alignment: 16,
              characteristics: ScnCntInitData or ScnMemRead or ScnMemWrite)

proc addSection*(obj: var CoffObject; sec: CoffSection): int =
  obj.sections.add sec
  obj.sections.len - 1

proc sectionIndex*(obj: CoffObject; name: string): int =
  for i, sec in obj.sections:
    if sec.name == name:
      return i
  -1

proc addSymbol*(obj: var CoffObject; sym: CoffSymbol) =
  obj.symbols.add sym

proc addReloc*(obj: var CoffObject; section: int; reloc: CoffReloc) =
  obj.sections[section].relocs.add reloc

proc shortName*(name: string): array[8, byte] =
  for i in 0 ..< min(8, name.len):
    result[i] = byte(name[i])

proc writeName(buf: var seq[byte]; name: string; strTab: var string) =
  if name.len <= 8:
    var raw: array[8, byte]
    for i in 0 ..< name.len:
      raw[i] = byte(name[i])
    for b in raw:
      buf.add b
  else:
    for _ in 0 ..< 4:
      buf.add 0'u8
    let at = 4 + strTab.len
    buf.put32 uint32(at)
    strTab.add name
    strTab.add '\0'

proc sectionAlignBits(a: int): uint32 =
  ## IMAGE_SCN_ALIGN_nBYTES: (log2(n) + 1) << 20.
  var n = max(1, a)
  var bits = 0'u32
  while n > 1:
    n = n shr 1
    inc bits
  (bits + 1) shl 20

proc build*(obj: CoffObject): string =
  ## �������� ������: ���������, ������, ������, ���������, �������, ������.
  ## �������, �� ������� ���� ���������, �� ������� ��� � ������� (������
  ## ��������), ����������� �������� �������������� �������������.
  var symbols = obj.symbols
  var known = initHashSet[string]()
  for sec in obj.sections:
    known.incl sec.name
  for sym in symbols:
    known.incl sym.name
  for sec in obj.sections:
    for reloc in sec.relocs:
      if reloc.target notin known:
        known.incl reloc.target
        symbols.add CoffSymbol(name: reloc.target, section: 0, external: true)

  let secCount = obj.sections.len
  var dataOffsets = newSeq[int](secCount)
  var relocOffsets = newSeq[int](secCount)
  var cursor = 20 + 40 * secCount
  for i, sec in obj.sections:
    cursor = alignTo(cursor, max(4, sec.alignment))
    dataOffsets[i] = cursor
    cursor += sec.data.len
  for i, sec in obj.sections:
    if sec.relocs.len > 0:
      cursor = alignTo(cursor, 4)
    relocOffsets[i] = cursor
    if sec.relocs.len > 0:
      cursor += 10 * sec.relocs.len
  let symTabOffset = cursor

  # Индексы символов: сначала статические символы секций, затем объявленные.
  var symIndex = initTable[string, int]()
  var symBuf: seq[byte]
  var strTab = ""
  var count = 0

  for i, sec in obj.sections:
    writeName(symBuf, sec.name, strTab)
    symBuf.put32 0
    symBuf.put16 uint16(i + 1)
    symBuf.put16 0
    symBuf.add SymClassStatic
    symBuf.add 0'u8
    symIndex[sec.name] = count
    inc count

  for sym in symbols:
    writeName(symBuf, sym.name, strTab)
    symBuf.put32 uint32(sym.value)
    symBuf.put16 uint16(sym.section)
    symBuf.put16(if sym.function: 0x20'u16 else: 0'u16)
    symBuf.add(if sym.external: SymClassExternal else: SymClassStatic)
    symBuf.add 0'u8
    if symIndex.hasKey(sym.name):
      symIndex[sym.name] = count
    else:
      symIndex[sym.name] = count
    inc count

  for sec in obj.sections:
    for reloc in sec.relocs:
      if not symIndex.hasKey(reloc.target):
        raise ValueError.newException("COFF: ��������� �� ����������� ������: " &
                                      reloc.target)

  var outBuf: seq[byte]
  outBuf.put16 MachineAmd64
  outBuf.put16 uint16(secCount)
  outBuf.put32 0
  outBuf.put32 uint32(symTabOffset)
  outBuf.put32(uint32(count))
  outBuf.put16 0
  outBuf.put16 0

  for i, sec in obj.sections:
    var raw: array[8, byte]
    for k in 0 ..< min(8, sec.name.len):
      raw[k] = byte(sec.name[k])
    for b in raw:
      outBuf.add b
    outBuf.put32 0
    outBuf.put32 0
    outBuf.put32 uint32(sec.data.len)
    outBuf.put32 uint32(dataOffsets[i])
    outBuf.put32 uint32(relocOffsets[i])
    outBuf.put32 0
    outBuf.put16 uint16(sec.relocs.len)
    outBuf.put16 0
    outBuf.put32(sec.characteristics or sectionAlignBits(sec.alignment))

  for i, sec in obj.sections:
    while outBuf.len < dataOffsets[i]:
      outBuf.add 0'u8
    for b in sec.data:
      outBuf.add b

  for i, sec in obj.sections:
    if sec.relocs.len == 0:
      continue
    while outBuf.len < relocOffsets[i]:
      outBuf.add 0'u8
    for reloc in sec.relocs:
      outBuf.put32 uint32(reloc.offset)
      outBuf.put32 uint32(symIndex[reloc.target])
      outBuf.put16(
        case reloc.kind
        of crkRel32: RelRel32
        of crkAddr64: RelAddr64
        of crkSecRel: RelSecRel)

  while outBuf.len < symTabOffset:
    outBuf.add 0'u8
  for b in symBuf:
    outBuf.add b

  outBuf.put32 uint32(4 + strTab.len)
  for c in strTab:
    outBuf.add byte(c)

  result = newString(outBuf.len)
  for i, b in outBuf:
    result[i] = char(b)

type
  CoffSymbolInfo* = object
    name*: string
    section*: int
    external*: bool

proc readSymbols*(path: string): seq[CoffSymbolInfo] =
  ## ������ ������� �������� COFF-������� (����� ��� ������ ������ ��������).
  let data = readFile(path)
  if data.len < 20:
    return
  proc u16(at: int): int =
    ord(data[at]) or (ord(data[at + 1]) shl 8)
  proc u32(at: int): int =
    ord(data[at]) or (ord(data[at + 1]) shl 8) or
      (ord(data[at + 2]) shl 16) or (ord(data[at + 3]) shl 24)
  let symPtr = u32(8)
  let symCount = u32(12)
  if symPtr <= 0 or symCount <= 0:
    return
  let strTab = symPtr + 18 * symCount
  var i = 0
  while i < symCount:
    let at = symPtr + 18 * i
    var name = ""
    if u32(at) == 0:
      var p = strTab + u32(at + 4)
      while p < data.len and data[p] != '\0':
        name.add data[p]
        inc p
    else:
      for k in 0 ..< 8:
        if data[at + k] == '\0':
          break
        name.add data[at + k]
    let section = u16(at + 12)
    let storage = ord(data[at + 16])
    let aux = ord(data[at + 17])
    if name.len > 0:
      result.add CoffSymbolInfo(name: name, section: section,
                                external: storage == 2)
    i += 1 + aux

proc undefinedSymbols*(path: string): seq[string] =
  ## ������� ������������� ������� �������.
  var seen = initHashSet[string]()
  for sym in readSymbols(path):
    if sym.section == 0 and sym.external and sym.name notin seen:
      seen.incl sym.name
      result.add sym.name

when isMainModule:
  ## Самотест: объект с одной функцией cvn_native_sum(int,int) -> int.
  var obj = CoffObject()
  let text = obj.addSection(codeSection())
  var code: seq[byte]
  code.add 0x48'u8 # mov rax, rcx
  code.add 0x89'u8
  code.add 0xC8'u8
  code.add 0x48'u8 # add rax, rdx
  code.add 0x01'u8
  code.add 0xD0'u8
  code.add 0xC3'u8 # ret
  obj.sections[text].data = code
  obj.addSymbol CoffSymbol(name: "cvn_native_sum", section: text + 1,
                           function: true, external: true)
  let bytes = obj.build()
  writeFile("coff-selftest.obj", bytes)
  echo "coff-selftest.obj: ", bytes.len, " байт"


