# Native backend regression: build an example natively and with C, compare
# stdout and exit code. Requires the prebuilt runtime batch
# (tools/native/runtime-batch.ps1) and the link profile
# (tools/native/link-profile.json).
#
#   pwsh tools/native/native-smoke.ps1
#   pwsh tools/native/native-smoke.ps1 -Example examples/objects.conv

param(
  [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path,
  [string]$Example = "examples/hello.conv",
  [string]$Variant = "fiber",
  [string]$Linker = "ld"
)

$ErrorActionPreference = "Stop"
$cvn = Join-Path $Root "bin\cvn.exe"
if (-not (Test-Path $cvn)) {
  Write-Error "no compiler: $cvn (build: nim c -d:release --path:src -o:bin/cvn.exe src/cvn.nim)"
}
$batch = Join-Path $Root "build\native-rt\$Variant"
if (-not (Test-Path $batch)) {
  Write-Error "no runtime batch: $batch (build: pwsh tools/native/runtime-batch.ps1)"
}
$profilePath = Join-Path $Root "tools\native\link-profile.json"
if (-not (Test-Path $profilePath)) {
  Write-Error "no link profile: $profilePath"
}

$env:CVN_NATIVE_RT = $batch
$env:CVN_LINK_PROFILE = $profilePath
$entry = if ([IO.Path]::IsPathRooted($Example)) { $Example } else { Join-Path $Root $Example }
if (-not (Test-Path $entry)) { Write-Error "no example: $entry" }
$name = [IO.Path]::GetFileNameWithoutExtension($entry)
$outDir = Join-Path $Root "build\native-smoke"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$nativeExe = Join-Path $outDir "$name-native.exe"
$cExe = Join-Path $outDir "$name-c.exe"

function Invoke-Build([string]$backend, [string]$out) {
  if ($backend -eq "native") {
    & $cvn build $entry -o $out --backend=$backend --linker=$Linker --quiet
  } else {
    & $cvn build $entry -o $out --backend=$backend --quiet
  }
  if ($LASTEXITCODE -ne 0) {
    Write-Error "build --backend=$backend failed ($LASTEXITCODE)"
  }
}

function Invoke-Program([string]$exe) {
  $out = & $exe 2>&1
  $code = $LASTEXITCODE
  [pscustomobject]@{ Text = ($out -join "`n").Trim(); Code = $code }
}

Invoke-Build "c" $cExe
Invoke-Build "native" $nativeExe

$c = Invoke-Program $cExe
$n = Invoke-Program $nativeExe

Write-Host "C:      exit=$($c.Code) stdout=[$($c.Text)]"
Write-Host "native: exit=$($n.Code) stdout=[$($n.Text)]"

if ($c.Code -ne $n.Code) {
  Write-Host "FAIL: exit code mismatch"
  exit 1
}
if ($c.Text -ne $n.Text) {
  Write-Host "FAIL: stdout mismatch"
  exit 1
}
Write-Host "PASS: $name - stdout and exit code match"
exit 0
