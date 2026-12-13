## Р”РёР°РіРЅРѕСЃС‚РёРєР° PE-РїРёСЃР°С‚РµР»СЏ: РјРёРЅРёРјР°Р»СЊРЅС‹Р№ РѕР±СЂР°Р·, С‚РѕР»СЊРєРѕ ExitProcess.

import std/os
import cvnc/[coff, pewriter]

proc main() =
  var text = PeSection(name: ".text",
    characteristics: ScnCntCode or ScnMemExecute or ScnMemRead,
    alignment: 16, data: newSeq[byte](32), virtualSize: 32)
  let imports = @[PeImport(dll: "kernel32.dll", functions: @["ExitProcess"])]
  var img = layoutPe(@[text], imports)
  var ti = -1
  for i, sec in img.sections:
    if sec.name == ".text": ti = i
  var code: seq[byte]
  code.add 0x48'u8; code.add 0x83'u8; code.add 0xEC'u8; code.add 0x28'u8
  code.add 0x31'u8; code.add 0xC9'u8
  code.add 0xFF'u8; code.add 0x15'u8
  let nextIp = int(img.sections[ti].rva) + code.len + 4
  code.put32(uint32(int32(int(img.iatRva) - nextIp)))
  code.add 0xCC'u8
  img.sections[ti].data = code
  let bytes = writePe(img, img.sections[ti].rva)
  var s = newString(bytes.len)
  for i, b in bytes: s[i] = char(b)
  writeFile("build" / "pe-exit.exe", s)

when isMainModule:
  main()



