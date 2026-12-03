## Разбор целочисленных литералов произвольной ширины.
##
## Лексер хранит исходный текст (с 0x/0b/0o и без '_'); семантика/lowering
## разбирают его в целевой тип. Для 128 бит используем две 64-битные половины.

proc digitVal(c: char): int =
  if c >= '0' and c <= '9':
    return ord(c) - ord('0')
  if c >= 'a' and c <= 'f':
    return ord(c) - ord('a') + 10
  if c >= 'A' and c <= 'F':
    return ord(c) - ord('A') + 10
  -1

proc splitBase(text: string; base: var uint64; start: var int): bool =
  base = 10
  start = 0
  if text.len >= 2 and text[0] == '0':
    case text[1]
    of 'x', 'X': base = 16; start = 2
    of 'b', 'B': base = 2; start = 2
    of 'o', 'O': base = 8; start = 2
    else: discard
  start < text.len

proc parseU64*(text: string; value: var uint64): bool =
  var base: uint64
  var start: int
  value = 0
  if not splitBase(text, base, start):
    return false
  var i = start
  while i < text.len:
    let d = digitVal(text[i])
    if d < 0 or uint64(d) >= base:
      return false
    if value > (high(uint64) - uint64(d)) div base:
      return false
    value = value * base + uint64(d)
    i += 1
  true

proc parseI64*(text: string; value: var int64): bool =
  var u: uint64
  value = 0
  if not parseU64(text, u):
    return false
  if u > uint64(high(int64)):
    return false
  value = int64(u)
  true

proc addMulU128(hi, lo: var uint64; base, d: uint64): bool =
  ## (hi,lo) = (hi,lo) * base + d; false при переполнении 128 бит.
  let mask32 = 0xFFFF_FFFF'u64
  let lo0 = lo and mask32
  let lo1 = lo shr 32
  let p0 = lo0 * base
  let p1 = lo1 * base + (p0 shr 32)
  let prodLo = (p0 and mask32) or ((p1 and mask32) shl 32)
  let prodHi = p1 shr 32
  let loNew = prodLo + d
  let carry = if loNew < prodLo: 1'u64 else: 0'u64
  let addHi = prodHi + carry
  if hi > (high(uint64) - addHi) div base:
    return false
  hi = hi * base + addHi
  lo = loNew
  true

proc parseU128*(text: string; hi, lo: var uint64): bool =
  var base: uint64
  var start: int
  hi = 0
  lo = 0
  if not splitBase(text, base, start):
    return false
  var i = start
  while i < text.len:
    let d = digitVal(text[i])
    if d < 0 or uint64(d) >= base:
      return false
    if not addMulU128(hi, lo, base, uint64(d)):
      return false
    i += 1
  true

proc fitsI128*(hi: uint64): bool =
  ## Помещается ли беззнаковое 128-битное значение в int128 (положительное).
  hi <= 0x7FFF_FFFF_FFFF_FFFF'u64

proc fitsI64*(text: string; value: var int64): bool =
  parseI64(text, value)
