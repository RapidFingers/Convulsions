## pe-smoke — минимальный PE32+ без CRT: printf + exit через .idata.
##
## Проверяет заголовки, слияние секций, .idata и фиксированную базу.
## Это не линковка examples/hello.conv: объект-программа появится в Ф4.

import std/[os, strutils]
import cvnc/[coff, pewriter]

proc addBytes(s: var seq[byte]; values: openArray[int]) =
  for v in values: s.add byte(v)

proc main() =
  var text = PeSection(
    name: ".text",
    characteristics: ScnCntCode or ScnMemExecute or ScnMemRead,
    alignment: 16,
    data: newSeq[byte](128),
    virtualSize: 128
  )
  var fmt = "hello, convulsions\n\0"
  var rdata = PeSection(
    name: ".rdata",
    characteristics: ScnCntInitData or ScnMemRead,
    alignment: 16
  )
  for c in fmt: rdata.data.add byte(ord(c))
  rdata.virtualSize = rdata.data.len

  let imports = @[PeImport(dll: "kernel32.dll",
    functions: @["GetStdHandle", "WriteFile", "ExitProcess"])]
  var img = layoutPe(@[text, rdata], imports)

  var ti = -1
  var ri = -1
  for i, sec in img.sections:
    if sec.name == ".text": ti = i
    elif sec.name == ".rdata": ri = i
  if ti < 0 or ri < 0:
    echo "FAIL: нет .text/.rdata"
    quit(1)

  var code: seq[byte]
  let codeVa = int(img.sections[ti].rva)
  proc callIat(targetRva: uint32) =
    code.add 0xFF'u8; code.add 0x15'u8
    let nextIp = codeVa + code.len + 4
    code.put32(uint32(int32(int(targetRva) - nextIp)))
  addBytes(code, [0x48, 0x83, 0xEC, 0x48])       # sub rsp, 0x48
  addBytes(code, [0xB9])                          # mov ecx, -11
  code.put32(0xFFFFFFF5'u32)
  callIat(img.iatRva)                             # call [rip+GetStdHandle]
  addBytes(code, [0x48, 0x89, 0xC1])              # mov rcx, rax
  addBytes(code, [0x48, 0x8D, 0x15])              # lea rdx, [rip+msg]
  let msgNext = codeVa + code.len + 4
  code.put32(uint32(int32(int(img.sections[ri].rva) - msgNext)))
  addBytes(code, [0x41, 0xB8])                    # mov r8d, 19
  code.put32(19'u32)
  addBytes(code, [0x4C, 0x8D, 0x4C, 0x24, 0x28])  # lea r9, [rsp+0x28]
  addBytes(code, [0x48, 0xC7, 0x44, 0x24, 0x20, 0, 0, 0, 0])
  addBytes(code, [0x48, 0xC7, 0x44, 0x24, 0x28, 0, 0, 0, 0])
  callIat(img.iatRva + 8)                         # call [rip+WriteFile]
  addBytes(code, [0x31, 0xC9])                    # xor ecx, ecx
  callIat(img.iatRva + 16)                        # call [rip+ExitProcess]
  addBytes(code, [0xCC])
  if code.len > img.sections[ti].virtualSize:
    echo "FAIL: код не помещается в .text"
    quit(1)
  img.sections[ti].data = code

  let bytes = writePe(img, img.sections[ti].rva)
  var s = newString(bytes.len)
  for i, b in bytes: s[i] = char(b)
  let outPath = "build" / "pe-smoke-image.exe"
  writeFile(outPath, s)
  echo "PASS: ", outPath, " (", bytes.len, " байт)"

when isMainModule:
  main()
