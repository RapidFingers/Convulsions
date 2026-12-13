## COFF x64: запись объектного файла напрямую, без внешнего ассемблера.
##
## Объект — это набор секций (.text/.rdata/.data), таблица символов и
## релокации. Патчи вперёд по меткам складываются в релокации и применяются
## линкером, поэтому второй проход по коду эмиттеру не нужен.

import std/[sets, tables, strutils, algorithm]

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
  RelAddr32Nb* = 0x0003'u16
  RelRel32* = 0x0004'u16
  RelRel32_1* = 0x0005'u16
  RelRel32_2* = 0x0006'u16
  RelRel32_3* = 0x0007'u16
  RelRel32_4* = 0x0008'u16
  RelRel32_5* = 0x0009'u16
  RelSection* = 0x000A'u16
  RelSecRel* = 0x000B'u16
  RelSecRel7* = 0x000C'u16
  RelToken* = 0x000D'u16
  RelSRel32* = 0x000E'u16
  RelPair* = 0x000F'u16
  RelSSpan32* = 0x0010'u16

  ScnLnkComdat* = 0x00001000'u32
  ScnCntUninitData* = 0x00000080'u32

  SymClassExternal* = 2'u8
  SymClassStatic* = 3'u8
  SymClassWeakExternal* = 105'u8

type
  CoffRelocKind* = enum
    crkRel32  ## 4 Р±Р°Р№С‚Р°: Р°РґСЂРµСЃ СЃРёРјРІРѕР»Р° РѕС‚РЅРѕСЃРёС‚РµР»СЊРЅРѕ РєРѕРЅС†Р° РїРѕР»СЏ (call/jmp)
    crkAddr64 ## 8 Р±Р°Р№С‚: Р°Р±СЃРѕР»СЋС‚РЅС‹Р№ Р°РґСЂРµСЃ СЃРёРјРІРѕР»Р° (СѓРєР°Р·Р°С‚РµР»Рё РІ РґР°РЅРЅС‹С…)
    crkAddr32 ## 4 Р±Р°Р№С‚Р°: Р°Р±СЃРѕР»СЋС‚РЅС‹Р№ 32-Р±РёС‚РЅС‹Р№ Р°РґСЂРµСЃ
    crkAddr32Nb ## 4 Р±Р°Р№С‚Р°: 32-Р±РёС‚РЅС‹Р№ RVA Р±РµР· Р±Р°Р·С‹ РёР·РѕР±СЂР°Р¶РµРЅРёСЏ
    crkSection ## 2 Р±Р°Р№С‚Р°: РЅРѕРјРµСЂ СЃРµРєС†РёРё
    crkSecRel ## 4 Р±Р°Р№С‚Р°: СЃРјРµС‰РµРЅРёРµ РІРЅСѓС‚СЂРё СЃРµРєС†РёРё СЃРёРјРІРѕР»Р°
    crkOther ## С‚РёРї, РєРѕС‚РѕСЂС‹Р№ С‡РёС‚Р°С‚РµР»СЊ СЃРѕС…СЂР°РЅРёР» С‡РёСЃР»РѕРј, РЅРѕ РµС‰С‘ РЅРµ СѓРјРµРµС‚ РїСЂРёРјРµРЅСЏС‚СЊ

  CoffReloc* = object
    offset*: int
    target*: string
    ## Индекс символа в obj.symbols (не в исходной таблице COFF). -1, если
    ## символ не сохранился (file-записи). Нужен линкеру, чтобы отличать
    ## одноимённые статические символы разных объектов.
    targetIndex*: int
    kind*: CoffRelocKind
    rawType*: uint16
    addend*: int32

  CoffSection* = object
    name*: string
    data*: seq[byte]
    characteristics*: uint32
    alignment*: int
    rawSize*: int
    ## VirtualSize из заголовка секции: у .bss данных нет, а размер есть.
    virtualSize*: int
    relocs*: seq[CoffReloc]
    comdat*: bool
    comdatSelection*: int
    comdatKey*: string
    directives*: seq[string]

  CoffSymbol* = object
    name*: string
    section*: int ## 1-based РЅРѕРјРµСЂ СЃРµРєС†РёРё; 0 вЂ” РІРЅРµС€РЅРёР№ РЅРµРѕРїСЂРµРґРµР»С‘РЅРЅС‹Р№
    value*: int
    function*: bool
    external*: bool
    storageClass*: uint8
    auxCount*: int
    common*: bool
    weak*: bool
    weakDefault*: string

  CoffObject* = object
    machine*: uint16
    timestamp*: uint32
    sections*: seq[CoffSection]
    symbols*: seq[CoffSymbol]
    directives*: seq[string]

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
        of crkAddr32: RelAddr32
        of crkAddr32Nb: RelAddr32Nb
        of crkSection: RelSection
        of crkSecRel: RelSecRel
        of crkOther:
          raise newException(ValueError,
            "COFF: неизвестный тип релокации " & $reloc.rawType))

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

proc needBytes(data: string; at, count: int) =
  if at < 0 or count < 0 or at + count > data.len:
    raise newException(ValueError,
      "COFF: обрезанный файл (нужно " & $count & " байт по смещению " & $at & ")")

proc u16At(data: string; at: int): uint16 =
  needBytes(data, at, 2)
  uint16(ord(data[at])) or (uint16(ord(data[at + 1])) shl 8)

proc u32At(data: string; at: int): uint32 =
  needBytes(data, at, 4)
  uint32(ord(data[at])) or (uint32(ord(data[at + 1])) shl 8) or
    (uint32(ord(data[at + 2])) shl 16) or (uint32(ord(data[at + 3])) shl 24)

proc stringAt(data: string; at: int): string =
  if at < 0 or at >= data.len:
    return ""
  var p = at
  while p < data.len and data[p] != '\0':
    result.add data[p]
    inc p

proc nameAt(data: string; at, strTabAt: int): string =
  needBytes(data, at, 8)
  if u32At(data, at) == 0:
    let off = int(u32At(data, at + 4))
    if off > 0 and strTabAt > 0:
      return stringAt(data, strTabAt + off)
    return ""
  for k in 0 ..< 8:
    if data[at + k] == '\0':
      break
    result.add data[at + k]

proc sectionNameAt(data: string; at, strTabAt: int): string =
  result = nameAt(data, at, strTabAt)
  if result.len > 1 and result[0] == '/' and
     result[1 .. ^1].allCharsInSet({'0'..'9'}):
    let off = parseInt(result[1 .. ^1])
    if strTabAt > 0:
      result = stringAt(data, strTabAt + off)

proc alignmentFromCharacteristics(chars: uint32): int =
  let bits = int((chars shr 20) and 0xF)
  if bits == 0:
    16
  else:
    1 shl (bits - 1)

proc relocKind(raw: uint16): CoffRelocKind =
  case raw
  of RelAddr64: crkAddr64
  of RelAddr32: crkAddr32
  of RelAddr32Nb: crkAddr32Nb
  of RelRel32, RelRel32_1, RelRel32_2, RelRel32_3, RelRel32_4, RelRel32_5:
    crkRel32
  of RelSection: crkSection
  of RelSecRel, RelSecRel7: crkSecRel
  else: crkOther

proc parseDrectve(data: seq[byte]): seq[string] =
  var text = ""
  for b in data:
    text.add char(b)
  for part in text.split({'\0', '\r', '\n', ' '}):
    let item = part.strip()
    if item.len > 0 and item[0] == '/' and item notin result:
      result.add item
  result.sort()

proc parseObject*(data: string): CoffObject =
  ## Читает COFF x64 целиком: секции (с длинными именами), символы с aux,
  ## релокации всех типов, COMDAT/common/weak и .drectve.
  needBytes(data, 0, 20)
  result.machine = u16At(data, 0)
  if result.machine != MachineAmd64:
    raise newException(ValueError,
      "COFF: неподдерживаемая машина 0x" & $result.machine)
  let secCount = int(u16At(data, 2))
  result.timestamp = u32At(data, 4)
  let symPtr = int(u32At(data, 8))
  let symCount = int(u32At(data, 12))
  let optSize = int(u16At(data, 16))
  let secTable = 20 + optSize
  needBytes(data, secTable, secCount * 40)
  if symPtr > 0 and symCount > 0:
    needBytes(data, symPtr, symCount * 18)

  let strTabAt =
    if symPtr > 0 and symCount > 0: symPtr + 18 * symCount
    else: 0
  var relPtrs = newSeq[int](secCount)
  var relCounts = newSeq[int](secCount)
  for i in 0 ..< secCount:
    let at = secTable + i * 40
    let name = sectionNameAt(data, at, strTabAt)
    let virtualSize = int(u32At(data, at + 8))
    let rawSize = int(u32At(data, at + 16))
    let ptrRaw = int(u32At(data, at + 20))
    let ptrRel = int(u32At(data, at + 24))
    let nRel = int(u16At(data, at + 32))
    let chars = u32At(data, at + 36)
    var sec = CoffSection(
      name: name,
      characteristics: chars,
      alignment: alignmentFromCharacteristics(chars),
      rawSize: rawSize,
      virtualSize: virtualSize
    )
    if rawSize > 0 and ptrRaw > 0:
      needBytes(data, ptrRaw, rawSize)
      sec.data = newSeq[byte](rawSize)
      for k in 0 ..< rawSize:
        sec.data[k] = byte(ord(data[ptrRaw + k]))
    relPtrs[i] = ptrRel
    relCounts[i] = nRel
    result.sections.add sec

  var names = newSeq[string](symCount)
  var weakTags = newSeq[int](symCount)
  var symOrig = newSeq[int]()
  for i in 0 ..< symCount:
    weakTags[i] = -1
  var i = 0
  while i < symCount:
    let at = symPtr + 18 * i
    needBytes(data, at, 18)
    let name = nameAt(data, at, strTabAt)
    names[i] = name
    let rawSec = u16At(data, at + 12)
    let section =
      if rawSec >= 0x8000'u16: int(rawSec) - 0x10000
      else: int(rawSec)
    let typ = u16At(data, at + 14)
    let scl = uint8(ord(data[at + 16]))
    let aux = int(ord(data[at + 17]))
    var sym = CoffSymbol(
      name: name,
      section: section,
      value: int(u32At(data, at + 8)),
      function: (typ and 0x20'u16) != 0,
      external: scl == SymClassExternal,
      storageClass: scl,
      auxCount: aux
    )
    if section == 0 and scl == SymClassExternal and sym.value > 0:
      sym.common = true
    if scl == SymClassWeakExternal:
      sym.weak = true
      if aux > 0:
        weakTags[i] = int(u32At(data, at + 18))
    if scl == SymClassStatic and section > 0 and typ == 0 and aux > 0:
      let selectionAt = at + 18 + 14
      if selectionAt < data.len:
        let secIdx = section - 1
        if secIdx >= 0 and secIdx < result.sections.len:
          let sel = int(ord(data[selectionAt]))
          if (result.sections[secIdx].characteristics and ScnLnkComdat) != 0:
            result.sections[secIdx].comdat = true
            result.sections[secIdx].comdatSelection = sel
            result.sections[secIdx].comdatKey = name
    if scl != 103:
      result.symbols.add sym
      symOrig.add i
    i += 1 + aux

  var compactOf = newSeq[int](symCount)
  for k in 0 ..< symCount:
    compactOf[k] = -1
  for j, orig in symOrig:
    compactOf[orig] = j

  for j in 0 ..< result.symbols.len:
    if result.symbols[j].weak:
      # Индекс aux относится к исходной таблице, а не к списку без file-символов.
      let orig = symOrig[j]
      if orig < weakTags.len and weakTags[orig] >= 0 and
         weakTags[orig] < names.len:
        result.symbols[j].weakDefault = names[weakTags[orig]]

  for si in 0 ..< secCount:
    let nRel = relCounts[si]
    if nRel <= 0:
      continue
    let ptrRel = relPtrs[si]
    needBytes(data, ptrRel, nRel * 10)
    for r in 0 ..< nRel:
      let at = ptrRel + r * 10
      let off = int(u32At(data, at))
      let symIdx = int(u32At(data, at + 4))
      let rawType = u16At(data, at + 8)
      let target =
        if symIdx >= 0 and symIdx < names.len and names[symIdx].len > 0:
          names[symIdx]
        else:
          "<sym#" & $symIdx & ">"
      result.sections[si].relocs.add CoffReloc(
        offset: off,
        target: target,
        targetIndex: (if symIdx >= 0 and symIdx < compactOf.len:
                        compactOf[symIdx]
                      else: -1),
        kind: relocKind(rawType),
        rawType: rawType,
        addend: 0
      )

  for sec in result.sections.mitems:
    if sec.name == ".drectve":
      sec.directives = parseDrectve(sec.data)
      result.directives = sec.directives

proc readObject*(path: string): CoffObject =
  parseObject(readFile(path))

proc readSymbols*(path: string): seq[CoffSymbolInfo] =
  ## Первичные символы COFF без aux-записей и file-символов.
  for sym in readObject(path).symbols:
    if sym.name.len > 0 and sym.storageClass != 103:
      result.add CoffSymbolInfo(name: sym.name, section: sym.section,
                                external: sym.external)

proc undefinedSymbols*(path: string): seq[string] =
  ## Неопределённые внешние символы; common и weak сюда не входят.
  var seen = initHashSet[string]()
  for sym in readObject(path).symbols:
    if sym.section == 0 and sym.external and not sym.common and not sym.weak and
       sym.name notin seen:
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


