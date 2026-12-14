## PE32+ writer: слияние секций, выравнивание, заголовки и .idata.
##
## Фаза 3: фиксированная база 0x140000000, без .reloc и debug. Модуль не
## знает про COFF-объекты и релокации — он принимает уже подготовленные
## секции и импорты.

import std/[algorithm, sequtils, strutils, tables, math]
import coff

type
  PeSection* = object
    name*: string
    characteristics*: uint32
    alignment*: int
    data*: seq[byte]
    virtualSize*: int
    rva*: uint32
    rawOffset*: uint32
    rawSize*: uint32

  PeImport* = object
    dll*: string
    functions*: seq[string]

  PeImage* = object
    sections*: seq[PeSection]
    importsRva*: uint32
    importsSize*: uint32
    iatRva*: uint32
    iatSize*: uint32
    ## Каталог исключений (.pdata): нужен x64-разворачиванию кадров.
    exceptionRva*: uint32
    exceptionSize*: uint32
    ## Размер заголовков: DOS + PE + optional + таблица секций, выровненный
    ## по FileAlignment. Фиксированные 0x200 ломаются, когда секций больше 6.
    headersSize*: uint32
    imageBase*: uint64
    ## Подсистема PE: 3 — console, 2 — windows (--gui).
    subsystem*: int

const
  SectionAlignment* = 0x1000'u32
  FileAlignment* = 0x200'u32
  DefaultImageBase* = 0x140000000'u64
  HeaderSize* = 0x200

proc baseName(name: string): string =
  ## .text$foo, .rdata$bar и т.п. сливаются в базовую секцию.
  let at = name.find('$')
  if at > 0: name[0 ..< at] else: name

proc mergeSections*(sections: seq[PeSection]): seq[PeSection] =
  ## Сохраняет порядок первого появления; одинаковые имена складываются.
  var index = initTable[string, int]()
  for sec in sections:
    let name = baseName(sec.name)
    if index.hasKey(name):
      let i = index[name]
      result[i].data.alignBytes(max(1, sec.alignment))
      for b in sec.data: result[i].data.add b
      result[i].virtualSize += sec.virtualSize
      if (sec.characteristics and ScnCntUninitData) != 0:
        result[i].characteristics = result[i].characteristics or ScnCntUninitData
    else:
      var copy = sec
      copy.name = name
      if copy.virtualSize <= 0: copy.virtualSize = copy.data.len
      index[name] = result.len
      result.add copy

proc importDataSize(imports: seq[PeImport]): int =
  if imports.len == 0: return 0
  var slots = 0
  for imp in imports: slots += imp.functions.len + 1
  var size = (imports.len + 1) * 20
  size = alignTo(size, 8)
  size += slots * 8          # ILT
  size += slots * 8          # IAT
  size = alignTo(size, 2)
  for imp in imports:
    for fn in imp.functions:
      size += 2 + fn.len + 1
      size = alignTo(size, 2)
    size += imp.dll.len + 1
    size = alignTo(size, 2)
  size

proc buildIdata(imports: seq[PeImport]; baseRva: uint32):
    tuple[data: seq[byte], importsSize, iatRva, iatSize: uint32] =
  var slots = 0
  for imp in imports: slots += imp.functions.len + 1
  let dirSize = (imports.len + 1) * 20
  let iltOff = alignTo(dirSize, 8)
  let iatOff = iltOff + slots * 8
  var nameOff = iatOff + slots * 8
  var hintOffsets = newSeq[seq[int]](imports.len)
  var dllOffsets = newSeq[int](imports.len)
  for i, imp in imports:
    hintOffsets[i] = newSeq[int](imp.functions.len)
    for j, fn in imp.functions:
      nameOff = alignTo(nameOff, 2)
      hintOffsets[i][j] = nameOff
      nameOff += 2 + fn.len + 1
    nameOff = alignTo(nameOff, 2)
    dllOffsets[i] = nameOff
    nameOff += imp.dll.len + 1
  var data = newSeq[byte](nameOff)

  proc putAt(at: int; v: uint16) =
    data[at] = byte(v and 0xFF)
    data[at + 1] = byte((v shr 8) and 0xFF)
  proc put32At(at: int; v: uint32) =
    for k in 0 ..< 4: data[at + k] = byte((v shr (8 * k)) and 0xFF)
  proc put64At(at: int; v: uint64) =
    for k in 0 ..< 8: data[at + k] = byte((v shr (8 * k)) and 0xFF)
  proc putStr(at: int; s: string) =
    for k, c in s: data[at + k] = byte(ord(c))
    data[at + s.len] = 0

  var slot = 0
  for i, imp in imports:
    let dirAt = i * 20
    put32At(dirAt, baseRva + uint32(iltOff + slot * 8))
    put32At(dirAt + 4, 0)
    put32At(dirAt + 8, 0)
    put32At(dirAt + 12, baseRva + uint32(dllOffsets[i]))
    put32At(dirAt + 16, baseRva + uint32(iatOff + slot * 8))
    for j, fn in imp.functions:
      let hintRva = baseRva + uint32(hintOffsets[i][j])
      put64At(iltOff + slot * 8, uint64(hintRva))
      put64At(iatOff + slot * 8, uint64(hintRva))
      putAt(hintOffsets[i][j], 0)
      putStr(hintOffsets[i][j] + 2, fn)
      inc slot
    put64At(iltOff + slot * 8, 0)
    put64At(iatOff + slot * 8, 0)
    inc slot
    putStr(dllOffsets[i], imp.dll)

  (data, uint32(dirSize), baseRva + uint32(iatOff), uint32(slots * 8))

proc layoutPe*(source: seq[PeSection]; imports: seq[PeImport];
               imageBase = DefaultImageBase; subsystem = 3): PeImage =
  result.imageBase = imageBase
  result.subsystem = subsystem
  result.sections = mergeSections(source)
  if imports.len > 0:
    var idata = PeSection(
      name: ".idata",
      characteristics: ScnCntInitData or ScnMemRead or ScnMemWrite,
      alignment: 4,
      data: newSeq[byte](importDataSize(imports))
    )
    result.sections.add idata

  # DOS(0x40) + PE-сигнатура(4) + COFF-заголовок(20) + optional(240) +
  # таблица секций(40 на секцию), выровнено по FileAlignment.
  result.headersSize = uint32(alignTo(
    0x40 + 4 + 20 + 240 + 40 * result.sections.len, int(FileAlignment)))

  var rva = SectionAlignment
  var raw = int(result.headersSize)
  for sec in result.sections.mitems:
    if sec.virtualSize <= 0: sec.virtualSize = sec.data.len
    sec.rva = alignTo(int(rva), int(SectionAlignment)).uint32
    rva = sec.rva + uint32(max(sec.virtualSize, sec.data.len))
    if sec.data.len > 0:
      sec.rawOffset = alignTo(int(raw), int(FileAlignment)).uint32
      sec.rawSize = alignTo(sec.data.len, int(FileAlignment)).uint32
      raw = int(sec.rawOffset) + int(sec.rawSize)
    else:
      sec.rawOffset = 0
      sec.rawSize = 0

  if imports.len > 0:
    let idx = result.sections.len - 1
    let built = buildIdata(imports, result.sections[idx].rva)
    result.sections[idx].data = built.data
    result.sections[idx].virtualSize = max(result.sections[idx].virtualSize,
                                           built.data.len)
    result.importsRva = result.sections[idx].rva
    result.importsSize = built.importsSize
    result.iatRva = built.iatRva
    result.iatSize = built.iatSize

  for sec in result.sections:
    if sec.name == ".pdata" and max(sec.virtualSize, sec.data.len) > 0:
      result.exceptionRva = sec.rva
      result.exceptionSize = uint32(max(sec.virtualSize, sec.data.len))

proc writePe*(img: PeImage; entryRva: uint32): seq[byte] =
  ## Собирает PE32+ с фиксированной базой, без .reloc и debug.
  let count = img.sections.len
  var sizeOfCode = 0
  var sizeOfInit = 0
  var sizeOfUninit = 0
  for sec in img.sections:
    if (sec.characteristics and ScnCntCode) != 0:
      sizeOfCode += int(sec.rawSize)
    elif sec.rawSize > 0:
      sizeOfInit += int(sec.rawSize)
    elif sec.virtualSize > 0:
      sizeOfUninit += sec.virtualSize
  var lastEnd = 0'u32
  for sec in img.sections:
    lastEnd = max(lastEnd, sec.rva + uint32(max(sec.virtualSize, sec.data.len)))
  let sizeOfImage = alignTo(int(lastEnd), int(SectionAlignment))

  var outBuf: seq[byte]
  # DOS header
  outBuf.add byte('M'); outBuf.add byte('Z')
  while outBuf.len < 0x3C: outBuf.add 0'u8
  outBuf.put32 0x40'u32
  while outBuf.len < 0x40: outBuf.add 0'u8
  outBuf.add byte('P'); outBuf.add byte('E')
  outBuf.add 0'u8; outBuf.add 0'u8

  outBuf.put16 MachineAmd64
  outBuf.put16 uint16(count)
  outBuf.put32 0'u32
  outBuf.put32 0'u32
  outBuf.put32 0'u32
  outBuf.put16 240'u16
  outBuf.put16 0x0023'u16

  # PE32+ optional header
  outBuf.put16 0x20B'u16
  outBuf.add 1'u8; outBuf.add 0'u8
  outBuf.put32 uint32(sizeOfCode)
  outBuf.put32 uint32(sizeOfInit)
  outBuf.put32 uint32(sizeOfUninit)
  outBuf.put32 entryRva
  var baseOfCode = 0'u32
  for sec in img.sections:
    if (sec.characteristics and ScnCntCode) != 0 and baseOfCode == 0:
      baseOfCode = sec.rva
  outBuf.put32 baseOfCode
  outBuf.put64 img.imageBase
  outBuf.put32 SectionAlignment
  outBuf.put32 FileAlignment
  outBuf.put16 6'u16; outBuf.put16 0'u16
  outBuf.put16 0'u16; outBuf.put16 0'u16
  outBuf.put16 6'u16; outBuf.put16 0'u16
  outBuf.put32 0'u32
  outBuf.put32 uint32(sizeOfImage)
  outBuf.put32 img.headersSize
  outBuf.put32 0'u32
  outBuf.put16 uint16(if img.subsystem != 0: img.subsystem else: 3)
  outBuf.put16 0x0000'u16
  outBuf.put64 0x200000'u64
  outBuf.put64 0x1000'u64
  outBuf.put64 0x100000'u64
  outBuf.put64 0x1000'u64
  outBuf.put32 0'u32
  outBuf.put32 16'u32
  for i in 0 ..< 16:
    if i == 1 and img.importsSize > 0:
      outBuf.put32 img.importsRva
      outBuf.put32 img.importsSize
    elif i == 3 and img.exceptionSize > 0:
      outBuf.put32 img.exceptionRva
      outBuf.put32 img.exceptionSize
    elif i == 12 and img.iatSize > 0:
      outBuf.put32 img.iatRva
      outBuf.put32 img.iatSize
    else:
      outBuf.put32 0'u32
      outBuf.put32 0'u32

  for sec in img.sections:
    var name = sec.name
    if name.len > 8: name.setLen(8)
    for k in 0 ..< 8:
      outBuf.add(if k < name.len: byte(ord(name[k])) else: 0'u8)
    outBuf.put32 uint32(sec.virtualSize)
    outBuf.put32 sec.rva
    outBuf.put32 sec.rawSize
    outBuf.put32 sec.rawOffset
    outBuf.put32 0'u32
    outBuf.put32 0'u32
    outBuf.put16 0'u16
    outBuf.put16 0'u16
    outBuf.put32 sec.characteristics

  while outBuf.len < int(img.headersSize): outBuf.add 0'u8
  for sec in img.sections:
    if sec.rawSize == 0: continue
    while outBuf.len < int(sec.rawOffset): outBuf.add 0'u8
    for b in sec.data: outBuf.add b
    while outBuf.len < int(sec.rawOffset) + int(sec.rawSize): outBuf.add 0'u8

  result = outBuf
