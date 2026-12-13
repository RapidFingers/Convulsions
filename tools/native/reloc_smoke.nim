## reloc-smoke вЂ” РїСЂРѕРІРµСЂРєР° РїРµСЂРµРЅРѕСЃР° Р°РґСЂРµСЃРѕРІ Р±РµР· PE Рё COFF-С„Р°Р№Р»РѕРІ.

import std/os
import cvnc/[coff, relocs]

proc u32(data: seq[byte]; at: int): uint32 =
  uint32(data[at]) or (uint32(data[at+1]) shl 8) or
    (uint32(data[at+2]) shl 16) or (uint32(data[at+3]) shl 24)

proc u64(data: seq[byte]; at: int): uint64 =
  for k in 0 ..< 8: result = result or (uint64(data[at+k]) shl (8*k))

proc main() =
  var ok = true
  var d = newSeq[byte](32)

  # REL32 живёт в RVA: смещение инвариантно переносу образа, база сокращается.
  d.applyReloc(0, crkRel32, 0x2000'u64, targetRva = 0x2000'u32, sectionRva = 0x1000'u32, sectionIndex = 0)
  let rel = int64(cast[int32](u32(d, 0)))
  let expectedRel = int64(0x2000) - 0x1004
  if rel != expectedRel:
    echo "FAIL REL32: ", rel, " ожидалось ", expectedRel; ok = false
  else: echo "PASS REL32"

  # Обратный вызов: отрицательное смещение не должно давать RangeDefect.
  d = newSeq[byte](32)
  d.applyReloc(0, crkRel32, 0x1000'u64, targetRva = 0x1000'u32,
               sectionRva = 0x2000'u32, sectionIndex = 0)
  let back = int64(cast[int32](u32(d, 0)))
  if back != -0x1004:
    echo "FAIL REL32 backward: ", back, " ожидалось ", -0x1004; ok = false
  else: echo "PASS REL32 backward"

  d = newSeq[byte](32)
  d.applyReloc(8, crkAddr64, 0x140002000'u64, 0x2000'u32, 0x1000'u32, 0)
  if u64(d, 8) != 0x140002000'u64: echo "FAIL ADDR64"; ok = false
  else: echo "PASS ADDR64"

  d = newSeq[byte](32)
  d.applyReloc(4, crkAddr32, 0x20002000'u64, 0x2000'u32, 0x1000'u32, 0)
  if u32(d, 4) != 0x20002000'u32: echo "FAIL ADDR32"; ok = false
  else: echo "PASS ADDR32"

  d = newSeq[byte](32)
  d.applyReloc(4, crkAddr32Nb, 0x140002000'u64, 0x2000'u32, 0x1000'u32, 0)
  if u32(d, 4) != 0x2000'u32: echo "FAIL ADDR32NB"; ok = false
  else: echo "PASS ADDR32NB"

  d = newSeq[byte](32)
  d.applyReloc(2, crkSection, 0'u64, 0'u32, 0x1000'u32, 3)
  if d[2] != 3'u8: echo "FAIL SECTION"; ok = false
  else: echo "PASS SECTION"

  d = newSeq[byte](32)
  d.applyReloc(4, crkSecRel, 0'u64, 0x2010'u32, 0x1000'u32, 0)
  if u32(d, 4) != 0x1010'u32: echo "FAIL SECREL"; ok = false
  else: echo "PASS SECREL"

  d = newSeq[byte](32)
  var caught = false
  try:
    d.applyReloc(0, crkAddr32, 0x140000000'u64, 0'u32, 0x1000'u32, 0)
  except RelocError as e:
    caught = e.code == "E-LINK-RELOC"
  if not caught: echo "FAIL ADDR32 overflow РЅРµ РґР°Р» E-LINK-RELOC"; ok = false
  else: echo "PASS ADDR32 overflow -> E-LINK-RELOC"

  if not ok: quit(1)

when isMainModule:
  main()

