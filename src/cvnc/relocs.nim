## Перенос адресов COFF x64: REL32, ADDR64, ADDR32, ADDR32NB, SECTION, SECREL.
##
## Ядро не знает, откуда взялись адреса: ему передают targetVa/targetRva,
## RVA секции и её номер. Ошибки диапазона и неизвестные типы — E-LINK-RELOC.

import std/strutils
import coff

type
  RelocError* = object of CatchableError
    code*: string
    hint*: string

proc relocFail(message: string; hint = "") {.noreturn.} =
  var e = newException(RelocError, message)
  e.code = "E-LINK-RELOC"
  e.hint = hint
  raise e

proc read32(data: seq[byte]; at: int): int32 =
  if at < 0 or at + 4 > data.len:
    relocFail("релокация за границей секции: offset " & $at)
  let v = uint32(data[at]) or (uint32(data[at + 1]) shl 8) or
          (uint32(data[at + 2]) shl 16) or (uint32(data[at + 3]) shl 24)
  # Поле хранит addend со знаком: 0xFFFFFFD0 — это -48, а не ошибка диапазона.
  cast[int32](v)

proc read64(data: seq[byte]; at: int): uint64 =
  if at < 0 or at + 8 > data.len:
    relocFail("релокация за границей секции: offset " & $at)
  var v = 0'u64
  for k in 0 ..< 8:
    v = v or (uint64(data[at + k]) shl (8 * k))
  v

proc patch16(data: var seq[byte]; at: int; v: uint16) =
  if at < 0 or at + 2 > data.len:
    relocFail("релокация за границей секции: offset " & $at)
  data[at] = byte(v and 0xFF)
  data[at + 1] = byte((v shr 8) and 0xFF)

proc applyReloc*(data: var seq[byte]; offset: int; kind: CoffRelocKind;
                 targetVa: uint64; targetRva, sectionRva: uint32;
                 sectionIndex: uint16; addend = 0'i64) =
  case kind
  of crkRel32:
    let at = int(sectionRva) + offset + 4
    let value = int64(targetVa) + int64(read32(data, offset)) + addend -
                int64(at)
    if value < int64(low(int32)) or value > int64(high(int32)):
      relocFail("REL32 вне диапазона: " & $value,
                "проверьте раскладку и адрес символа")
    data.patch32(offset, cast[uint32](int32(value)))
  of crkAddr64:
    let value = targetVa + read64(data, offset) + uint64(addend)
    data.patch64(offset, value)
  of crkAddr32:
    let value = int64(targetVa) + int64(read32(data, offset)) + addend
    if value < 0 or value > int64(high(uint32)):
      relocFail("ADDR32 вне диапазона: " & $value)
    data.patch32(offset, uint32(value))
  of crkAddr32Nb:
    let value = int64(targetRva) + int64(read32(data, offset)) + addend
    if value < 0 or value > int64(high(uint32)):
      relocFail("ADDR32NB вне диапазона: " & $value)
    data.patch32(offset, uint32(value))
  of crkSection:
    patch16(data, offset, sectionIndex)
  of crkSecRel:
    let value = int64(targetRva) - int64(sectionRva) +
                int64(read32(data, offset)) + addend
    if value < int64(low(int32)) or value > int64(high(int32)):
      relocFail("SECREL вне диапазона: " & $value)
    data.patch32(offset, cast[uint32](int32(value)))
  of crkOther:
    relocFail("неизвестный тип релокации: 0x" & $kind,
              "добавьте поддержку IMAGE_REL_AMD64_*")

proc applyCoffReloc*(data: var seq[byte]; offset: int; rel: CoffReloc;
                     targetVa: uint64; targetRva, sectionRva: uint32;
                     sectionIndex: uint16) =
  if rel.kind == crkOther:
    relocFail("неизвестный тип релокации: 0x" & $rel.rawType &
              " (символ " & rel.target & ")")
  applyReloc(data, offset, rel.kind, targetVa, targetRva, sectionRva,
             sectionIndex, rel.addend)
