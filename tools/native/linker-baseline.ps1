#requires -version 5.1
<#
  linker-baseline.ps1 — фаза 0 плана «свой линкер для --backend=native».

  Что делает:
    1. сверяет tools/native/link-profile.json с установленным gcc/ld;
    2. собирает examples/hello.conv и examples/objects.conv через
       `cvn build --backend=native --keep-temp --verbose`, сохраняет
       нативный COFF-объект, exe, карту ld, objdump и эталон запуска;
    3. инвентаризирует все .o пачки build/native-rt/<variant>: секции,
       релокации по типам, COMDAT, weak/common, .drectve, undefined;
    4. пишет канонические JSON и manifest.json с sha256;
    5. в -Verify собирает всё заново во временный каталог и сравнивает
       каноны с baseline (сырые .o/.exe недетерминированы и не сравниваются).

  Запуск:
    pwsh tools/native/linker-baseline.ps1
    pwsh tools/native/linker-baseline.ps1 -Verify

  Выход: 0 — PASS, 1 — FAIL, 2 — ошибка окружения.
#>
[CmdletBinding()]
param(
  [string]$RepoRoot = '',
  [string]$OutDir,
  [string]$Variant = 'fiber',
  [string[]]$Examples = @('hello', 'objects'),
  [switch]$Verify,
  [int]$TimeoutSec = 300
)

$ErrorActionPreference = 'Stop'
trap {
  Write-Host ("ERROR: " + $_.Exception.Message) -ForegroundColor Red
  Write-Host $_.ScriptStackTrace
  exit 1
}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Fail([string]$Message, [int]$Code = 1) {
  Write-Host "FAIL: $Message" -ForegroundColor Red
  exit $Code
}

function Write-Utf8File([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function ConvertTo-ArgString([string[]]$Arguments) {
  $parts = @()
  foreach ($a in $Arguments) {
    if ($null -eq $a) { continue }
    if ($a -match '[\s"]') {
      $parts += '"' + ($a -replace '"', '\"') + '"'
    } else {
      $parts += $a
    }
  }
  return ($parts -join ' ')
}

function Invoke-Exe {
  param(
    [string]$FilePath,
    [string[]]$Arguments = @(),
    [int]$TimeoutSec = 300
  )
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = (ConvertTo-ArgString $Arguments)
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    [void]$proc.Start()
  } catch {
    return [pscustomobject]@{
      ExitCode = -1; TimedOut = $false; Seconds = 0;
      Stdout = ''; Stderr = $_.Exception.Message; Command = $FilePath
    }
  }
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  $exited = $proc.WaitForExit($TimeoutSec * 1000)
  if (-not $exited) {
    try { $proc.Kill() } catch { }
    try { [void]$proc.WaitForExit(5000) } catch { }
  }
  $sw.Stop()
  $stdout = ''
  $stderr = ''
  try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
  try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }
  $exitCode = -1
  if ($exited) {
    try { $exitCode = $proc.ExitCode } catch { $exitCode = -1 }
  }
  $proc.Dispose()
  [pscustomobject]@{
    ExitCode = $exitCode
    TimedOut = (-not $exited)
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 3)
    Stdout = $stdout
    Stderr = $stderr
    Command = (ConvertTo-ArgString (@($FilePath) + $Arguments))
  }
}

function Get-Sha256Text([string]$Text) {
  $bytes = $script:Utf8NoBom.GetBytes($Text)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
  } finally { $sha.Dispose() }
}

function Get-Sha256File([string]$Path) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $stream = [System.IO.File]::OpenRead($Path)
    try {
      return ([System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant()
    } finally { $stream.Dispose() }
  } finally { $sha.Dispose() }
}

function Get-FirstLine([string]$Text) {
  if ($null -eq $Text) { return '' }
  $line = ($Text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1)
  if ($null -eq $line) { return '' }
  return $line.Trim()
}

function New-SortedMap([hashtable]$Map) {
  $out = [ordered]@{}
  foreach ($key in ($Map.Keys | Sort-Object)) { $out[$key] = $Map[$key] }
  return $out
}

function ConvertTo-CanonJson($Value) {
  return ($Value | ConvertTo-Json -Depth 24 -Compress)
}

function Save-Raw([string]$Path, $Result) {
  $text = "COMMAND: $($Result.Command)`r`nEXIT: $($Result.ExitCode)`r`nTIMED_OUT: $($Result.TimedOut)`r`nSECONDS: $($Result.Seconds)`r`n`r`nSTDOUT:`r`n$($Result.Stdout)`r`n`r`nSTDERR:`r`n$($Result.Stderr)"
  Write-Utf8File $Path $text
}

function ConvertFrom-ObjdumpSections {
  param([string[]]$Lines)
  $result = New-Object System.Collections.Generic.List[object]
  $cur = $null
  foreach ($line in $Lines) {
    if ($line -match '^\s*(\d+)\s+(\S+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+2\*\*(\d+)') {
      if ($null -ne $cur) { $result.Add($cur) }
      $cur = [ordered]@{
        index = [int]$Matches[1]
        name = $Matches[2]
        size = ('0x' + $Matches[3].ToLowerInvariant())
        vma = ('0x' + $Matches[4].ToLowerInvariant())
        fileOffset = ('0x' + $Matches[6].ToLowerInvariant())
        align = [int][math]::Pow(2, [int]$Matches[7])
        flagsRaw = ''
        flags = @()
        comdat = $false
        comdatKey = ''
      }
      continue
    }
    if ($null -ne $cur -and $line -match '^\s{10,}(\S.*)$') {
      $text = $Matches[1].Trim()
      if ($text -match 'CONTENTS|ALLOC|LOAD|READONLY|CODE|DATA|RELOC|COMDAT|DEBUGGING|LINK_ONCE') {
        if ($cur.flagsRaw.Length -gt 0) { $cur.flagsRaw = $cur.flagsRaw + ' ' + $text }
        else { $cur.flagsRaw = $text }
        $cur.flags = @($text -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
        if ($text -match 'COMDAT') {
          $cur.comdat = $true
          if ($text -match 'COMDAT\s+([^\s\)]+)') { $cur.comdatKey = $Matches[1] }
        }
      }
    }
  }
  if ($null -ne $cur) { $result.Add($cur) }
  return ,$result.ToArray()
}

function ConvertFrom-ObjdumpRelocs {
  param([string[]]$Lines)
  $byType = @{}
  $bySection = [ordered]@{}
  $cur = ''
  foreach ($line in $Lines) {
    if ($line -match 'RELOCATION RECORDS FOR \[(.+)\]:') {
      $cur = $Matches[1]
      if (-not $bySection.Contains($cur)) { $bySection[$cur] = @{} }
      continue
    }
    if ($line -match '^\s*([0-9a-fA-F]+)\s+(IMAGE_REL_\S+)\s*(.*)$') {
      $type = $Matches[2]
      if (-not $byType.ContainsKey($type)) { $byType[$type] = 0 }
      $byType[$type] = $byType[$type] + 1
      if ($cur.Length -gt 0) {
        if (-not $bySection[$cur].ContainsKey($type)) { $bySection[$cur][$type] = 0 }
        $bySection[$cur][$type] = $bySection[$cur][$type] + 1
      }
    }
  }
  $sections = [ordered]@{}
  foreach ($name in ($bySection.Keys | Sort-Object)) {
    $sections[$name] = New-SortedMap $bySection[$name]
  }
  $relocTotal = ($byType.Values | Measure-Object -Sum).Sum
  if ($null -eq $relocTotal) { $relocTotal = 0 }
  return [ordered]@{
    total = [int]$relocTotal
    byType = New-SortedMap $byType
    bySection = $sections
  }
}

function ConvertFrom-ObjdumpSymbols {
  param([string[]]$Lines)
  $total = 0
  $external = 0
  $static = 0
  $weak = 0
  $common = 0
  $undefined = 0
  $undefinedNames = New-Object System.Collections.Generic.List[string]
  $weakNames = New-Object System.Collections.Generic.List[string]
  $commonNames = New-Object System.Collections.Generic.List[string]
  foreach ($line in $Lines) {
    if ($line -match '^AUX\s') { continue }
    if ($line -match '^\[\s*\d+\]\(sec\s+(-?\d+)\)\(fl\s+0x[0-9a-fA-F]+\)\(ty\s+\d+\)\(scl\s+(\d+)\)\s+\(nx\s+\d+\)\s+0x([0-9a-fA-F]+)\s*(.*)$') {
      $section = [int]$Matches[1]
      $scl = [int]$Matches[2]
      $value = [Convert]::ToUInt64($Matches[3], 16)
      $name = $Matches[4].Trim()
      if ($scl -eq 103) { continue }
      if ($name.Length -eq 0) { continue }
      $total++
      if ($scl -eq 2) {
        $external++
        if ($section -eq 0 -and $value -eq 0) {
          $undefined++
          $undefinedNames.Add($name)
        } elseif ($section -eq 0 -and $value -gt 0) {
          $common++
          $commonNames.Add($name)
        }
      } elseif ($scl -eq 3) {
        $static++
      } elseif ($scl -eq 105) {
        $weak++
        $weakNames.Add($name)
      }
    }
  }
  return [ordered]@{
    total = $total
    external = $external
    static = $static
    weak = $weak
    common = $common
    undefined = $undefined
    undefinedNames = @($undefinedNames | Sort-Object -Unique)
    weakNames = @($weakNames | Sort-Object -Unique)
    commonNames = @($commonNames | Sort-Object -Unique)
  }
}

function Get-Drectve {
  param([string]$ObjectPath, $Sections, [string]$Objcopy, [string]$TempDir)
  $sec = @($Sections | Where-Object { $_.name -eq '.drectve' }) | Select-Object -First 1
  if ($null -eq $sec) { return @() }
  New-Item -ItemType Directory -Force -Path $TempDir | Out-Null
  $tmp = Join-Path $TempDir ("drectve-" + [guid]::NewGuid().ToString('N') + '.bin')
  try {
    $r = Invoke-Exe $Objcopy @('--dump-section', ".drectve=$tmp", $ObjectPath) 60
    if ($r.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $tmp)) { return @() }
    $bytes = [System.IO.File]::ReadAllBytes($tmp)
    $text = [System.Text.Encoding]::ASCII.GetString($bytes)
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($text, '/[A-Za-z][A-Za-z0-9_]*(?::[^\s\x00]+)?')) {
      if ($m.Value.Length -gt 1 -and -not $found.Contains($m.Value)) { $found.Add($m.Value) }
    }
    if ($found.Count -eq 0) {
      foreach ($part in ($text -split "[\x00\r\n]+")) {
        $p = $part.Trim()
        if ($p.Length -gt 0 -and -not $found.Contains($p)) { $found.Add($p) }
      }
    }
    return @($found | Sort-Object)
  } catch {
    return @()
  } finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  }
}

function Get-ObjectCanon {
  param(
    [string]$Path,
    [string]$Name,
    [string]$Objdump,
    [string]$Objcopy,
    [string]$RawDir,
    [string]$TempDir
  )
  $h = Invoke-Exe $Objdump @('-h', $Path) 120
  $r = Invoke-Exe $Objdump @('-r', $Path) 120
  $t = Invoke-Exe $Objdump @('-t', $Path) 120
  if ($h.ExitCode -ne 0) { Fail "objdump -h не прочитал $Path`n$($h.Stderr)" 2 }
  if ($r.ExitCode -ne 0) { Fail "objdump -r не прочитал $Path`n$($r.Stderr)" 2 }
  if ($t.ExitCode -ne 0) { Fail "objdump -t не прочитал $Path`n$($t.Stderr)" 2 }
  if ($RawDir) {
    New-Item -ItemType Directory -Force -Path $RawDir | Out-Null
    $base = [IO.Path]::GetFileNameWithoutExtension($Name)
    Save-Raw (Join-Path $RawDir ($base + '.h.txt')) $h
    Save-Raw (Join-Path $RawDir ($base + '.r.txt')) $r
    Save-Raw (Join-Path $RawDir ($base + '.t.txt')) $t
  }
  $sections = ConvertFrom-ObjdumpSections ($h.Stdout -split "`r?`n")
  $relocs = ConvertFrom-ObjdumpRelocs ($r.Stdout -split "`r?`n")
  $symbols = ConvertFrom-ObjdumpSymbols ($t.Stdout -split "`r?`n")
  $drectve = Get-Drectve -ObjectPath $Path -Sections $sections -Objcopy $Objcopy -TempDir $TempDir
  return [ordered]@{
    name = $Name
    size = (Get-Item -LiteralPath $Path).Length
    sections = @($sections)
    relocations = $relocs
    symbols = $symbols
    drectve = @($drectve)
  }
}

function ConvertFrom-ObjdumpImports {
  param([string[]]$Lines)
  $dlls = @{}
  $cur = ''
  foreach ($line in $Lines) {
    if ($line -match 'DLL Name:\s*(\S+)') {
      $cur = $Matches[1]
      if (-not $dlls.ContainsKey($cur)) { $dlls[$cur] = New-Object System.Collections.Generic.List[string] }
      continue
    }
    if ($cur.Length -gt 0 -and $line -match '^\s+[0-9a-fA-F]+\s+\d+\s+(\S+)\s*$') {
      $fn = $Matches[1]
      if (-not $dlls[$cur].Contains($fn)) { $dlls[$cur].Add($fn) }
    }
  }
  $out = [ordered]@{}
  foreach ($dll in ($dlls.Keys | Sort-Object)) {
    $out[$dll] = @($dlls[$dll] | Sort-Object)
  }
  return $out
}

function Get-PeCanon {
  param([string]$Exe, [string]$Objdump, [string]$RawDir)
  $h = Invoke-Exe $Objdump @('-h', $Exe) 120
  $p = Invoke-Exe $Objdump @('-p', $Exe) 120
  if ($h.ExitCode -ne 0) { Fail "objdump -h не прочитал $Exe`n$($h.Stderr)" 2 }
  if ($p.ExitCode -ne 0) { Fail "objdump -p не прочитал $Exe`n$($p.Stderr)" 2 }
  if ($RawDir) {
    New-Item -ItemType Directory -Force -Path $RawDir | Out-Null
    $base = [IO.Path]::GetFileNameWithoutExtension($Exe)
    Save-Raw (Join-Path $RawDir ($base + '.h.txt')) $h
    Save-Raw (Join-Path $RawDir ($base + '.p.txt')) $p
  }
  $headers = [ordered]@{}
  foreach ($line in ($p.Stdout -split "`r?`n")) {
    if ($line -match '^\s*(AddressOfEntryPoint|ImageBase|SectionAlignment|FileAlignment|SizeOfImage|SizeOfHeaders|Subsystem)\s+([0-9a-fA-F]+)') {
      $headers[$Matches[1]] = ('0x' + $Matches[2].ToLowerInvariant())
    }
  }
  return [ordered]@{
    headers = $headers
    sections = @(ConvertFrom-ObjdumpSections ($h.Stdout -split "`r?`n"))
    imports = ConvertFrom-ObjdumpImports ($p.Stdout -split "`r?`n")
  }
}

function Get-LdMapCanon {
  param([string]$MapPath)
  $sections = New-Object System.Collections.Generic.List[object]
  $loads = New-Object System.Collections.Generic.List[string]
  $archiveMembers = New-Object System.Collections.Generic.List[string]
  $inMap = $false
  foreach ($line in (Get-Content -LiteralPath $MapPath -Encoding UTF8)) {
    if ($line -match '^Linker script and memory map') { $inMap = $true; continue }
    if (-not $inMap) { continue }
    if ($line -match '^LOAD\s+(.+)$') {
      $loads.Add([IO.Path]::GetFileName($Matches[1].Trim()))
      continue
    }
    if ($line -match '^(\.[A-Za-z0-9_.$]+)\s+0x([0-9a-fA-F]+)\s+0x([0-9a-fA-F]+)\s*$') {
      $sections.Add([ordered]@{
        name = $Matches[1]
        vma = ('0x' + $Matches[2].ToLowerInvariant())
        size = ('0x' + $Matches[3].ToLowerInvariant())
      })
      continue
    }
    if ($line -match '([^\\/]+\.a)\(([^)]+)\)\s*$') {
      $archiveMembers.Add($Matches[1] + '(' + $Matches[2] + ')')
    }
  }
  return [ordered]@{
    sections = @($sections | Sort-Object { [Convert]::ToUInt64($_.vma.Substring(2), 16) })
    inputs = @($loads | Sort-Object -Unique)
    archiveMembers = @($archiveMembers | Sort-Object -Unique)
  }
}

function Get-SelectedRuntimeObjects {
  param([string]$LogText, [string]$MapPath, [string]$RuntimeDir, [string[]]$InventoryNames)
  $selected = New-Object System.Collections.Generic.List[string]
  foreach ($line in ($LogText -split "`r?`n")) {
    if ($line -match 'команда ld:\s*(.+)$') {
      foreach ($token in ($Matches[1] -split '\s+')) {
        if ($token -match '\.o$') {
          $leaf = [IO.Path]::GetFileName($token)
          if ($InventoryNames -contains $leaf -and -not $selected.Contains($leaf)) { $selected.Add($leaf) }
        }
      }
    }
  }
  if ($selected.Count -eq 0 -and (Test-Path -LiteralPath $MapPath)) {
    foreach ($line in (Get-Content -LiteralPath $MapPath -Encoding UTF8)) {
      if ($line -match '^LOAD\s+(.+\.o)$') {
        $leaf = [IO.Path]::GetFileName($Matches[1])
        if ($InventoryNames -contains $leaf -and -not $selected.Contains($leaf)) { $selected.Add($leaf) }
      }
    }
  }
  return @($selected | Sort-Object)
}

# --- окружение -------------------------------------------------------------

if (-not $RepoRoot) {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
  $RepoRoot = (Resolve-Path (Join-Path $here '..\..')).Path
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath
$baselineDir = if ($OutDir) { (Resolve-Path -LiteralPath (New-Item -ItemType Directory -Force -Path $OutDir).FullName).ProviderPath }
               else { Join-Path $RepoRoot 'build\native-linker\baseline' }
$runDir = $baselineDir
if ($Verify) {
  $runDir = Join-Path $RepoRoot ('build\native-linker\verify-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
if (Test-Path -LiteralPath $runDir) { Remove-Item -LiteralPath $runDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

$cvn = Join-Path $RepoRoot 'bin\cvn.exe'
if (-not (Test-Path -LiteralPath $cvn)) { Fail "нет компилятора: $cvn (nimble test)" 2 }
$runtimeDir = Join-Path $RepoRoot ('build\native-rt\' + $Variant)
if (-not (Test-Path -LiteralPath $runtimeDir)) { Fail "нет пачки рантайма: $runtimeDir (pwsh tools/native/runtime-batch.ps1 -Variant $Variant)" 2 }
$profilePath = Join-Path $RepoRoot 'tools\native\link-profile.json'
if (-not (Test-Path -LiteralPath $profilePath)) { Fail "нет профиля: $profilePath" 2 }

try {
  $gcc = (Get-Command gcc -ErrorAction Stop).Source
} catch {
  Fail 'gcc не найден в PATH' 2
}
$ld = (& $gcc -print-prog-name=ld)
$objdump = (& $gcc -print-prog-name=objdump)
$nm = (& $gcc -print-prog-name=nm)
$objcopy = (& $gcc -print-prog-name=objcopy)
foreach ($tool in @($ld, $objdump, $nm, $objcopy)) {
  if (-not (Test-Path -LiteralPath $tool)) { Fail "инструмент не найден: $tool" 2 }
}

$gccVer = Invoke-Exe $gcc @('--version') 60
$ldVer = Invoke-Exe $ld @('--version') 60
$odVer = Invoke-Exe $objdump @('--version') 60
$nmVer = Invoke-Exe $nm @('--version') 60
$cvnVer = Invoke-Exe $cvn @('--version') 60

$profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$profileCc = [string]$profile.cc.path
$profileCcVersion = [string]$profile.cc.version
$profileLd = [string]$profile.ld.path
$versionMatch = ($profileCcVersion -eq (Get-FirstLine $gccVer.Stdout))
$pathMatch = ($profileCc -and ([IO.Path]::GetFullPath($profileCc) -ieq [IO.Path]::GetFullPath($gcc)))
$ldExists = ($profileLd -and (Test-Path -LiteralPath $profileLd))
$profileCheck = [ordered]@{
  profile = 'tools/native/link-profile.json'
  capturedAt = [string]$profile.capturedAt
  ccPathInProfile = $profileCc
  ccPathActual = $gcc
  ccPathMatch = $pathMatch
  ccVersionInProfile = $profileCcVersion
  ccVersionActual = (Get-FirstLine $gccVer.Stdout)
  ccVersionMatch = $versionMatch
  ldPathInProfile = $profileLd
  ldExists = [bool]$ldExists
  ldVersion = (Get-FirstLine $ldVer.Stdout)
  ok = [bool]($versionMatch -and $ldExists)
}
Write-Utf8File (Join-Path $runDir 'profile-check.json') (ConvertTo-Json $profileCheck -Depth 8)
if (-not $profileCheck.ok) {
  Fail "профиль не соответствует окружению: versionMatch=$versionMatch ldExists=$ldExists (см. profile-check.json)" 2
}

$gitCommit = 'unknown'
try {
  $git = Invoke-Exe 'git' @('-C', $RepoRoot, 'rev-parse', 'HEAD') 60
  if ($git.ExitCode -eq 0) { $gitCommit = (Get-FirstLine $git.Stdout) }
} catch { }

# --- инвентарь пачки -------------------------------------------------------

$objFiles = @(Get-ChildItem -LiteralPath $runtimeDir -Filter '*.o' | Sort-Object Name)
if ($objFiles.Count -eq 0) { Fail "в пачке нет .o: $runtimeDir" 2 }
Write-Host "инвентарь: $($objFiles.Count) объектов из $runtimeDir"
$inventoryRaw = Join-Path $runDir 'inventory\objdump'
New-Item -ItemType Directory -Force -Path $inventoryRaw | Out-Null
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('cvn-linker-baseline-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
try {
  $objects = New-Object System.Collections.Generic.List[object]
  $relocTypes = @{}
  $comdatSections = 0
  $weakTotal = 0
  $commonTotal = 0
  $undefinedTotal = 0
  $withDrectve = 0
  $inventoryNames = New-Object System.Collections.Generic.List[string]
  foreach ($file in $objFiles) {
    $inventoryNames.Add($file.Name)
    $canon = Get-ObjectCanon -Path $file.FullName -Name $file.Name -Objdump $objdump -Objcopy $objcopy -RawDir (Join-Path $inventoryRaw ([IO.Path]::GetFileNameWithoutExtension($file.Name))) -TempDir $tmpRoot
    foreach ($key in $canon.relocations.byType.Keys) {
      if (-not $relocTypes.ContainsKey($key)) { $relocTypes[$key] = 0 }
      $relocTypes[$key] = $relocTypes[$key] + [int]$canon.relocations.byType[$key]
    }
    foreach ($sec in $canon.sections) { if ($sec.comdat) { $comdatSections++ } }
    $weakTotal += [int]$canon.symbols.weak
    $commonTotal += [int]$canon.symbols.common
    $undefinedTotal += [int]$canon.symbols.undefined
    if ($canon.drectve.Count -gt 0) { $withDrectve++ }
    $objects.Add($canon)
  }
  $inventory = [ordered]@{
    schema = 1
    variant = $Variant
    objects = $objects.ToArray()
    totals = [ordered]@{
      objects = $objects.Count
      sections = (($objects | ForEach-Object { $_.sections.Count } | Measure-Object -Sum).Sum)
      relocations = (($objects | ForEach-Object { [int]$_.relocations.total } | Measure-Object -Sum).Sum)
      relocTypes = New-SortedMap $relocTypes
      comdatSections = $comdatSections
      weak = $weakTotal
      common = $commonTotal
      undefined = $undefinedTotal
      objectsWithDrectve = $withDrectve
    }
  }
  $inventoryJson = ConvertTo-CanonJson $inventory
  $inventoryPath = Join-Path $runDir ($Variant + '-inventory.json')
  Write-Utf8File $inventoryPath $inventoryJson
  $inventoryHash = Get-Sha256Text $inventoryJson
} finally {
  if (Test-Path -LiteralPath $tmpRoot) { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- примеры ---------------------------------------------------------------

$exampleResults = [ordered]@{}
foreach ($name in $Examples) {
  $entry = Join-Path $RepoRoot ('examples\' + $name + '.conv')
  if (-not (Test-Path -LiteralPath $entry)) { Fail "нет примера: $entry" 2 }
  $exDir = Join-Path $runDir $name
  New-Item -ItemType Directory -Force -Path $exDir | Out-Null
  $exe = Join-Path $exDir ($name + '.exe')
  $map = Join-Path $exDir ($name + '.map')
  $logPath = Join-Path $exDir 'build.log'
  Write-Host "пример: $name"

  $oldRt = $env:CVN_NATIVE_RT
  $oldProfile = $env:CVN_LINK_PROFILE
  $oldMap = $env:CVN_LD_MAP
  try {
    $env:CVN_NATIVE_RT = $runtimeDir
    $env:CVN_LINK_PROFILE = $profilePath
    $env:CVN_LD_MAP = $map
    $build = Invoke-Exe $cvn @('build', $entry, '--backend=native', '-o', $exe, '--keep-temp', '--verbose', '--no-cache') $TimeoutSec
  } finally {
    $env:CVN_NATIVE_RT = $oldRt
    $env:CVN_LINK_PROFILE = $oldProfile
    $env:CVN_LD_MAP = $oldMap
  }
  Save-Raw $logPath $build
  if ($build.ExitCode -ne 0) { Fail "сборка $name упала (exit $($build.ExitCode)); лог: $logPath`n$($build.Stderr)" 1 }

  $buildText = $build.Stdout + "`n" + $build.Stderr
  $tmpMatch = [regex]::Match($buildText, 'временный каталог сохранён:\s*(.+?)\s*$', 'Multiline')
  if (-not $tmpMatch.Success) { Fail "в логе $name нет временного каталога; проверьте --keep-temp`n$logPath" 1 }
  $tmpDir = $tmpMatch.Groups[1].Value.Trim()
  $objSrc = Join-Path $tmpDir 'cvn_native.obj'
  if (-not (Test-Path -LiteralPath $objSrc)) { Fail "нет нативного объекта: $objSrc" 1 }
  $objDst = Join-Path $exDir ($name + '.obj')
  Copy-Item -LiteralPath $objSrc -Destination $objDst -Force

  if (-not (Test-Path -LiteralPath $map)) { Fail "ld не создал карту: $map (пересоберите bin/cvn.exe)" 1 }
  if (-not (Test-Path -LiteralPath $exe)) { Fail "нет собранного exe: $exe" 1 }

  $run = Invoke-Exe $exe @() $TimeoutSec
  Write-Utf8File (Join-Path $exDir 'stdout.txt') $run.Stdout
  Write-Utf8File (Join-Path $exDir 'stderr.txt') $run.Stderr
  Save-Raw (Join-Path $exDir 'run.log') $run

  $objCanon = Get-ObjectCanon -Path $objDst -Name ($name + '.obj') -Objdump $objdump -Objcopy $objcopy -RawDir (Join-Path $exDir 'objdump-object') -TempDir $tmpRoot
  $peCanon = Get-PeCanon -Exe $exe -Objdump $objdump -RawDir (Join-Path $exDir 'objdump-exe')
  $mapCanon = Get-LdMapCanon $map
  $selected = Get-SelectedRuntimeObjects -LogText $buildText -MapPath $map -RuntimeDir $runtimeDir -InventoryNames $inventoryNames
  $missing = @($selected | Where-Object { $inventoryNames -notcontains $_ })
  $mapInputs = @($mapCanon.inputs)
  $missingInMap = @($selected | Where-Object { $mapInputs -notcontains $_ })

  $stdoutHash = Get-Sha256Text $run.Stdout
  $stderrHash = Get-Sha256Text $run.Stderr
  $canon = [ordered]@{
    schema = 1
    example = $name
    object = $objCanon
    pe = $peCanon
    map = $mapCanon
    selectedRuntimeObjects = @($selected)
    missingFromInventory = @($missing)
    missingFromMap = @($missingInMap)
    run = [ordered]@{
      arguments = @()
      encoding = 'utf-8'
      exitCode = [int]$run.ExitCode
      timedOut = [bool]$run.TimedOut
      stdoutSha256 = $stdoutHash
      stdoutBytes = $script:Utf8NoBom.GetByteCount($run.Stdout)
      stdout = $run.Stdout
      stderrSha256 = $stderrHash
      stderr = $run.Stderr
    }
  }
  $canonJson = ConvertTo-CanonJson $canon
  $canonPath = Join-Path $exDir ($name + '.canon.json')
  Write-Utf8File $canonPath $canonJson
  if ($missing.Count -gt 0) { Fail "объекты из линк-строки отсутствуют в инвентаре: $($missing -join ', ')" 1 }
  $exampleResults[$name] = [ordered]@{
    canon = ($name + '/' + $name + '.canon.json')
    sha256 = (Get-Sha256Text $canonJson)
    selectedRuntimeObjects = @($selected)
    imports = @($peCanon.imports.Keys | Sort-Object)
    exitCode = [int]$run.ExitCode
    stdout = $run.Stdout
  }
}

# --- manifest --------------------------------------------------------------

$manifest = [ordered]@{
  schema = 1
  variant = $Variant
  generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  repoCommit = $gitCommit
  command = 'pwsh tools/native/linker-baseline.ps1'
  tools = [ordered]@{
    cvn = [ordered]@{ path = $cvn; version = (Get-FirstLine $cvnVer.Stdout) }
    gcc = [ordered]@{ path = $gcc; version = (Get-FirstLine $gccVer.Stdout) }
    ld = [ordered]@{ path = $ld; version = (Get-FirstLine $ldVer.Stdout) }
    objdump = [ordered]@{ path = $objdump; version = (Get-FirstLine $odVer.Stdout) }
    nm = [ordered]@{ path = $nm; version = (Get-FirstLine $nmVer.Stdout) }
  }
  profile = $profileCheck
  inventory = [ordered]@{
    path = ($Variant + '-inventory.json')
    sha256 = $inventoryHash
    objects = $inventory.totals.objects
    relocations = $inventory.totals.relocations
    comdatSections = $inventory.totals.comdatSections
  }
  examples = $exampleResults
  checks = [ordered]@{
    profileMatches = [bool]$profileCheck.ok
    inventoryObjects = $inventory.totals.objects
    examples = @($Examples)
    allSelectedObjectsInInventory = $true
  }
  limitations = @(
    'COMDAT selection kind (any/same-size/associative) не выводится objdump 2.36.1: инвентарь фиксирует флаг и ключ, вид селекции требует COFF-парсера в Ф1.',
    '.drectve отсутствует во всех 38 объектах пачки: инвентарь фиксирует 0, парсер директив проверен только на отсутствии.'
  )
}
$manifestPath = Join-Path $runDir 'manifest.json'
Write-Utf8File $manifestPath (ConvertTo-Json $manifest -Depth 12)

if (-not $Verify) {
  Write-Host "PASS: baseline собран в $runDir"
  Write-Host "  объектов: $($inventory.totals.objects), релокаций: $($inventory.totals.relocations), COMDAT-секций: $($inventory.totals.comdatSections)"
  foreach ($name in $Examples) { Write-Host "  $name : $($exampleResults[$name].sha256.Substring(0,12))..." }
  exit 0
}

# --- verify ----------------------------------------------------------------

$compare = New-Object System.Collections.Generic.List[object]
$inventoryName = $Variant + '-inventory.json'
$compare.Add([pscustomobject]@{ Name = $inventoryName; Old = (Join-Path $baselineDir $inventoryName); New = (Join-Path $runDir $inventoryName) })
foreach ($name in $Examples) {
  $compare.Add([pscustomobject]@{
    Name = "$name/$name.canon.json"
    Old = (Join-Path $baselineDir "$name\$name.canon.json")
    New = (Join-Path $runDir "$name\$name.canon.json")
  })
}
$bad = $false
foreach ($item in $compare) {
  if (-not (Test-Path -LiteralPath $item.Old)) { Write-Host "FAIL: нет baseline-файла $($item.Old)" -ForegroundColor Red; $bad = $true; continue }
  $oldHash = Get-Sha256File $item.Old
  $newHash = Get-Sha256File $item.New
  if ($oldHash -ne $newHash) {
    Write-Host "FAIL: $($item.Name) расходится: $oldHash != $newHash" -ForegroundColor Red
    Write-Host "  baseline: $($item.Old)"
    Write-Host "  verify:   $($item.New)"
    $bad = $true
  } else {
    Write-Host "PASS: $($item.Name) $oldHash"
  }
}
if ($bad) {
  Write-Host "verify-каталог сохранён для разбора: $runDir" -ForegroundColor Yellow
  exit 1
}
Remove-Item -LiteralPath $runDir -Recurse -Force
Write-Host "PASS: baseline воспроизводится по каноническим хэшам"
exit 0
