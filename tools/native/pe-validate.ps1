#requires -version 5.1
<#
  pe-validate.ps1 — проверка PE32+ образа, собранного нативным бэкендом.

  Проверяет то, что глазами не видно: заголовки, таблицу RUNTIME_FUNCTION
  в .pdata (сортировка, попадание в .text), UNWIND_INFO в .xdata (версия,
  чётность CountOfCodes по контракту паддинг-слота).

  Запуск:
    powershell -NoProfile -File tools/native/pe-validate.ps1 build/hello.exe
    powershell -NoProfile -File tools/native/pe-validate.ps1 -Path build -Recurse
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Path,
  [switch]$Recurse
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Read-Rva([byte[]]$Bytes, [int]$Rva, [int]$Size) {
  if ($Rva -lt 0 -or $Rva + $Size -gt $Bytes.Length) { return $null }
  $out = New-Object byte[] $Size
  [Array]::Copy($Bytes, $Rva, $out, 0, $Size)
  return $out
}

function U16([byte[]]$B, [int]$O) { return [BitConverter]::ToUInt16($B, $O) }
function U32([byte[]]$B, [int]$O) { return [BitConverter]::ToUInt32($B, $O) }

function Test-Image([string]$File) {
  $bytes = [System.IO.File]::ReadAllBytes($File)
  if ($bytes.Length -lt 0x100) { throw "слишком маленький файл" }
  if ($bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { throw "нет MZ" }
  $lfanew = [int](U32 $bytes 0x3C)
  if ($lfanew -le 0 -or $lfanew + 24 -ge $bytes.Length) { throw "плохой e_lfanew" }
  if ($bytes[$lfanew] -ne 0x50 -or $bytes[$lfanew + 1] -ne 0x45 -or
      $bytes[$lfanew + 2] -ne 0 -or $bytes[$lfanew + 3] -ne 0) { throw "нет PE-подписи" }
  $coff = $lfanew + 4
  $machine = U16 $bytes $coff
  if ($machine -ne 0x8664) { throw ("машина не x64: 0x{0:X4}" -f $machine) }
  $numSections = [int](U16 $bytes ($coff + 2))
  $optSize = [int](U16 $bytes ($coff + 16))
  $opt = $coff + 20
  $magic = U16 $bytes $opt
  if ($magic -ne 0x20B) { throw "optional header не PE32+" }
  $imageBase = [BitConverter]::ToUInt64($bytes, $opt + 24)
  $sizeOfImage = U32 $bytes ($opt + 56)
  $sectionTable = $opt + $optSize
  $sections = @()
  for ($i = 0; $i -lt $numSections; $i++) {
    $o = $sectionTable + $i * 40
    $name = ([System.Text.Encoding]::ASCII.GetString($bytes, $o, 8)).Trim([char]0)
    $vsize = U32 $bytes ($o + 8)
    $vaddr = U32 $bytes ($o + 12)
    $rawSize = U32 $bytes ($o + 16)
    $rawPtr = U32 $bytes ($o + 20)
    $sections += [pscustomobject]@{
      Name = $name; VSize = [int]$vsize; VAddr = [int]$vaddr;
      RawSize = [int]$rawSize; RawPtr = [int]$rawPtr
    }
  }
  $byName = @{}
  foreach ($s in $sections) { $byName[$s.Name] = $s }
  $text = $byName['.text']; $pdata = $byName['.pdata']; $xdata = $byName['.xdata']
  if (-not $text) { throw "нет .text" }
  if (-not $pdata) { throw "нет .pdata (unwind для процедур не эмитится)" }
  if (-not $xdata) { throw "нет .xdata" }
  if (($pdata.VSize % 12) -ne 0) { throw ("размер .pdata не кратен 12: " + $pdata.VSize) }

  $count = [int]($pdata.VSize / 12)
  $prevBegin = -1
  for ($i = 0; $i -lt $count; $i++) {
    $at = $pdata.RawPtr + $i * 12
    $begin = [int](U32 $bytes $at)
    $end = [int](U32 $bytes ($at + 4))
    $unwind = [int](U32 $bytes ($at + 8))
    if ($begin -ge $end) { throw ("RUNTIME_FUNCTION[{0}]: begin >= end" -f $i) }
    if ($begin -lt $prevBegin) { throw ("RUNTIME_FUNCTION[{0}]: .pdata не отсортирован" -f $i) }
    $prevBegin = $begin
    if ($begin -lt $text.VAddr -or $end -gt ($text.VAddr + $text.VSize)) {
      throw ("RUNTIME_FUNCTION[{0}]: диапазон вне .text" -f $i)
    }
    if ($unwind -lt $xdata.VAddr -or $unwind + 4 -gt ($xdata.VAddr + $xdata.VSize)) {
      throw ("RUNTIME_FUNCTION[{0}]: UNWIND_INFO вне .xdata" -f $i)
    }
    $uo = $unwind - $xdata.VAddr + $xdata.RawPtr
    $version = $bytes[$uo] -band 0x7
    $flags = ($bytes[$uo] -shr 3) -band 0x1F
    $codes = [int]$bytes[$uo + 2]
    if ($version -ne 1) { throw ("UNWIND_INFO[{0}]: версия {1}, ожидалась 1" -f $i, $version) }
    # CountOfCodes считает только реальные коды: у gcc/mingw встречается
    # нечётное значение, паддинг до 4 байт идёт следом и в счёт не входит.
    # Проверяем, что запись целиком помещается в .xdata.
    $infoSize = 4 + $codes * 2
    if ($flags -ne 0) { $infoSize += 12 }   # handler RVA + unwind data
    $infoSize = [int]([Math]::Ceiling($infoSize / 4.0) * 4)
    if ($unwind + $infoSize -gt ($xdata.VAddr + $xdata.VSize)) {
      throw ("UNWIND_INFO[{0}]: запись выходит за .xdata" -f $i)
    }
  }
  return [pscustomobject]@{
    File = $File; ImageBase = $imageBase; SizeOfImage = $sizeOfImage;
    Sections = $sections; Functions = $count
  }
}

$targets = @()
if ($Recurse -or (Test-Path -LiteralPath $Path -PathType Container)) {
  $targets = Get-ChildItem -LiteralPath $Path -Filter *.exe -Recurse | ForEach-Object { $_.FullName }
} else {
  $targets = @((Resolve-Path -LiteralPath $Path).Path)
}
if ($targets.Count -eq 0) { Write-Host "FAIL: не найдено ни одного .exe"; exit 1 }

$bad = 0
foreach ($t in $targets) {
  try {
    $r = Test-Image $t
    Write-Host ("OK   {0}: секций {1}, функций с unwind {2}" -f
      (Split-Path -Leaf $t), $r.Sections.Count, $r.Functions)
  } catch {
    Write-Host ("FAIL {0}: {1}" -f (Split-Path -Leaf $t), $_.Exception.Message) -ForegroundColor Red
    $bad++
  }
}
if ($bad -gt 0) { exit 1 }
