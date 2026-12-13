#requires -version 5.1
<#
  linker-parity.ps1 — проверка паритета builtin-линкера с ld (Ф5).

  Пока builtin не реализован, скрипт обязан завершиться кодом 2 и сказать
  BLOCKED, а не изображать PASS. Когда builtin заработает, он соберёт тот же
  пример двумя линкерами, сравнит stdout/exit, entry/DLL и размер.

  Запуск:
    powershell -NoProfile -File tools\native\linker-parity.ps1
#>
[CmdletBinding()]
param(
  [string]$Root = '',
  [string]$Example = 'examples/hello.conv',
  [string]$Variant = 'fiber'
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8

function Fail([string]$Message, [int]$Code = 1) {
  Write-Host "FAIL: $Message" -ForegroundColor Red
  exit $Code
}

if (-not $Root) {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
  $Root = (Resolve-Path (Join-Path $here '..\..')).Path
}
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
$cvn = Join-Path $Root 'bin\cvn.exe'
if (-not (Test-Path -LiteralPath $cvn)) { Fail "нет компилятора: $cvn" 2 }

$entry = if ([IO.Path]::IsPathRooted($Example)) { $Example } else { Join-Path $Root $Example }
if (-not (Test-Path -LiteralPath $entry)) { Fail "нет примера: $entry" 2 }
$batch = Join-Path $Root "build\native-rt\$Variant"
$profile = Join-Path $Root 'tools\native\link-profile.json'
if (-not (Test-Path -LiteralPath $batch)) { Fail "нет пачки: $batch" 2 }
if (-not (Test-Path -LiteralPath $profile)) { Fail "нет профиля: $profile" 2 }
$env:CVN_NATIVE_RT = $batch
$env:CVN_LINK_PROFILE = $profile

$outDir = Join-Path $Root 'build\linker-parity'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$name = [IO.Path]::GetFileNameWithoutExtension($entry)
$builtinExe = Join-Path $outDir "$name-builtin.exe"

$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$out = & $cvn build $entry --backend=native --linker=builtin -o $builtinExe --quiet 2>&1
$code = $LASTEXITCODE
$ErrorActionPreference = $prevEap
$text = ($out -join "`n")
if ($code -ne 0) {
  if ($text -match 'E-LINK-NOT-READY') {
    Write-Host 'BLOCKED: builtin-линкер ещё не собирает hello (E-LINK-NOT-READY)'
    Write-Host 'Паритет Ф5 не проверяется, пока не закрыты Ф3–Ф4.'
    exit 2
  }
  Fail "builtin-сборка упала (exit $code):`n$text" 1
}

$ldExe = Join-Path $outDir "$name-ld.exe"
& $cvn build $entry --backend=native --linker=ld -o $ldExe --quiet
if ($LASTEXITCODE -ne 0) { Fail 'ld-сборка упала' 1 }

function Run-Exe([string]$Path) {
  $o = & $Path 2>&1
  [pscustomobject]@{ Text = (($o -join "`n").Trim()); Code = $LASTEXITCODE }
}
$b = Run-Exe $builtinExe
$l = Run-Exe $ldExe
if ($b.Code -ne $l.Code -or $b.Text -ne $l.Text) {
  Fail "поведение расходится: builtin=[$($b.Text)]/$($b.Code), ld=[$($l.Text)]/$($l.Code)" 1
}

$objdump = (& gcc -print-prog-name=objdump)
$bh = & $objdump -p $builtinExe
$lh = & $objdump -p $ldExe
$bEntry = ($bh | Select-String 'AddressOfEntryPoint').Line
$lEntry = ($lh | Select-String 'AddressOfEntryPoint').Line
function Get-DllSet($lines) {
  @($lines | Select-String 'DLL Name:' | ForEach-Object {
      ($_ -split ':\s*')[-1].Trim().ToLowerInvariant()
    } | Sort-Object -Unique)
}
$bDlls = Get-DllSet $bh
$lDlls = Get-DllSet $lh
if (($bDlls -join ',') -ne ($lDlls -join ',')) {
  Fail ("набор DLL расходится: builtin[{0}], ld[{1}]" -f ($bDlls -join ','), ($lDlls -join ',')) 1
}

$bSize = (Get-Item $builtinExe).Length
$lSize = (Get-Item $ldExe).Length
Write-Host "PASS: $name — stdout/exit совпали, DLL совпали"
Write-Host "  entry builtin=$bEntry ld=$lEntry"
Write-Host "  размер builtin=$bSize ld=$lSize"
exit 0

