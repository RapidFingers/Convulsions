<#
.SYNOPSIS
  Пачка предкомпилированного debug-рантайма Convulsions: объекты + манифест
  «символ → юнит» для двух вариантов (fiber, threads).

.DESCRIPTION
  Собирает ВСЕ runtime\*.c в объекты отдельно для варианта fiber и варианта
  threads флагами C-бэкенда в debug (src/cvnc/toolchain.nim, compileArgs):
  -std=c11 -Wall -Wextra -Werror -Wno-discarded-qualifiers
  -Wno-incompatible-pointer-types -ffunction-sections -fdata-sections
  -I runtime -O0 -g3 -fno-omit-frame-pointer -DCVN_DEBUG_ALLOC=1,
  для threads дополнительно -DCVN_THREADS_RUNTIME=1.

  Затем строит build\native-rt\<variant>\manifest.json по nm -g --defined-only
  и проверяет инварианты варианта: в fiber есть cvn_exec_run_mode/cvn_exec_run
  и символы cvnrt_fiber.o, в threads их нет.

  Скрипт падает (throw, код возврата 1), если хотя бы один юнит не собрался
  или нарушен инвариант манифеста; имя юнита печатается в обоих случаях.

.PARAMETER Variant
  all (по умолчанию), fiber или threads.

.PARAMETER Jobs
  Предел параллельных компиляций, 1..64 (по умолчанию 8).

.EXAMPLE
  powershell -NoProfile -File tools\native\runtime-batch.ps1
  powershell -NoProfile -File tools\native\runtime-batch.ps1 -Variant threads -Jobs 4
#>
[CmdletBinding()]
param(
  [ValidateSet('all', 'fiber', 'threads')]
  [string]$Variant = 'all',

  [ValidateRange(1, 64)]
  [int]$Jobs = 8
)

$ErrorActionPreference = 'Stop'

if (-not $PSScriptRoot) {
  throw 'запускайте скрипт файлом: powershell -NoProfile -File tools\native\runtime-batch.ps1'
}

$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$RuntimeDir = Join-Path $Root 'runtime'
$BuildRoot = Join-Path $Root 'build\native-rt'

if (-not (Test-Path -LiteralPath $RuntimeDir)) {
  throw ("нет каталога рантайма: {0}" -f $RuntimeDir)
}

# --- инструменты ------------------------------------------------------

function Resolve-Executable {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$HintDir
  )
  if ($HintDir) {
    $candidate = Join-Path $HintDir ($Name + '.exe')
    if (Test-Path -LiteralPath $candidate) { return $candidate }
  }
  $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue
  if ($cmd) { return @($cmd)[0].Source }
  return $null
}

$Gcc = Resolve-Executable -Name 'gcc'
if (-not $Gcc) {
  throw 'gcc не найден в PATH: пачка собирается только на машине с MinGW-w64'
}
$GccDir = Split-Path -Parent $Gcc
$Ar = Resolve-Executable -Name 'ar' -HintDir $GccDir

$Nm = Resolve-Executable -Name 'nm' -HintDir $GccDir
$NmSource = 'рядом с gcc'
if (-not $Nm) {
  # nm лежит в дереве binutils, которое знает сам gcc (у choosenim это
  # ...\toolchains\mingw64\x86_64-w64-mingw32\bin\nm.exe, а в PATH его нет).
  $probe = & $Gcc '-print-prog-name=nm' 2>$null
  if ($probe) {
    try {
      $probePath = [System.IO.Path]::GetFullPath([string]$probe)
    } catch {
      $probePath = $null
    }
    if ($probePath -and (Test-Path -LiteralPath $probePath)) {
      $Nm = $probePath
      $NmSource = 'gcc -print-prog-name=nm'
    }
  }
}
if (-not $Nm) {
  throw ("nm не найден: ни рядом с gcc ({0}), ни через 'gcc -print-prog-name=nm', ни в PATH. Манифест строится по nm -g --defined-only." -f $GccDir)
}

# mbedtls нужен одному юниту — cvnrt_tls.c; include-путь ищется так же, как в
# src/cvnc/driver.nim (resolveMbedtlsDir): env, затем стандартные места.
function Find-MbedtlsDir {
  $candidates = New-Object System.Collections.Generic.List[string]
  if ($env:CVN_MBEDTLS_DIR) { $candidates.Add($env:CVN_MBEDTLS_DIR) }
  foreach ($c in @('C:\msys64\mingw64', 'C:\msys64\ucrt64', 'C:\msys64\clang64', 'C:\msys64\mingw32')) {
    $candidates.Add($c)
  }
  if ($env:VCPKG_ROOT) {
    $candidates.Add((Join-Path $env:VCPKG_ROOT 'installed\x64-windows'))
  }
  foreach ($dir in $candidates) {
    if (-not $dir) { continue }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'include\mbedtls\ssl.h'))) { continue }
    foreach ($lib in @('libmbedtls.a', 'libmbedtls.dll.a', 'mbedtls.lib')) {
      if (Test-Path -LiteralPath (Join-Path $dir ('lib\' + $lib))) { return $dir }
    }
  }
  return $null
}

$MbedtlsDir = Find-MbedtlsDir

$GccVersion = (& $Gcc --version 2>&1 | Select-Object -First 1)
$NmVersion = (& $Nm --version 2>&1 | Select-Object -First 1)

# --- флаги ------------------------------------------------------------

function Get-VariantFlags {
  param(
    [Parameter(Mandatory = $true)][string]$VariantName,
    [string]$Mbedtls
  )
  $flags = @(
    '-std=c11', '-Wall', '-Wextra', '-Werror',
    '-Wno-discarded-qualifiers', '-Wno-incompatible-pointer-types',
    '-ffunction-sections', '-fdata-sections',
    '-I', $RuntimeDir
  )
  if ($Mbedtls) {
    # C-бэкенд подмешивает этот include всем юнитам, когда находит mbedtls.
    $flags += @('-I', (Join-Path $Mbedtls 'include'))
  }
  $flags += @('-O0', '-g3', '-fno-omit-frame-pointer', '-DCVN_DEBUG_ALLOC=1')
  if ($VariantName -eq 'threads') {
    $flags += '-DCVN_THREADS_RUNTIME=1'
  }
  return $flags
}

# --- сборка -----------------------------------------------------------

function Quote-Argument {
  param([string]$Value)
  if ($Value -match '[\s"]' -and $Value -notmatch '^-') {
    return '"' + $Value + '"'
  }
  return $Value
}

function Invoke-UnitBuild {
  param(
    [Parameter(Mandatory = $true)][string]$VariantName,
    [Parameter(Mandatory = $true)][string[]]$Flags,
    [Parameter(Mandatory = $true)][string[]]$Units,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [Parameter(Mandatory = $true)][string]$LogDir,
    [Parameter(Mandatory = $true)][int]$Parallel
  )

  if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  } else {
    Get-ChildItem -LiteralPath $OutDir -Filter '*.o' -File | Remove-Item -Force
  }
  New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
  Get-ChildItem -LiteralPath $LogDir -Filter '*.txt' -File -ErrorAction SilentlyContinue | Remove-Item -Force

  $queue = New-Object System.Collections.Queue
  foreach ($unit in $Units) { $queue.Enqueue($unit) }
  $running = New-Object System.Collections.ArrayList
  $failed = New-Object System.Collections.ArrayList

  while ($queue.Count -gt 0 -or $running.Count -gt 0) {
    while ($queue.Count -gt 0 -and $running.Count -lt $Parallel) {
      $unit = $queue.Dequeue()
      $base = [System.IO.Path]::GetFileNameWithoutExtension($unit)
      $obj = Join-Path $OutDir ($base + '.o')
      $errLog = Join-Path $LogDir ($base + '.stderr.txt')
      $outLog = Join-Path $LogDir ($base + '.stdout.txt')
      $gccArgs = @($Flags) + @('-c', $unit, '-o', $obj)
      $argLine = (($gccArgs | ForEach-Object { Quote-Argument ([string]$_) }) -join ' ')

      # System.Diagnostics.Process, а не Start-Process: у Start-Process с
      # -PassThru ExitCode иногда остаётся пустым, и тогда «пусто -ne 0» даёт
      # ложное падение на каждом юните.
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = $Gcc
      $psi.Arguments = $argLine
      $psi.UseShellExecute = $false
      $psi.CreateNoWindow = $true
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $proc = New-Object System.Diagnostics.Process
      $proc.StartInfo = $psi
      [void]$proc.Start()
      [void]$running.Add([pscustomobject]@{
          Unit    = $unit
          Object  = $obj
          Process = $proc
          ErrTask = $proc.StandardError.ReadToEndAsync()
          OutTask = $proc.StandardOutput.ReadToEndAsync()
          ErrLog  = $errLog
          OutLog  = $outLog
        })
    }
    Start-Sleep -Milliseconds 25
    $finished = @($running | Where-Object { $_.Process.HasExited })
    foreach ($item in $finished) {
      [void]$running.Remove($item)
      [void]$item.Process.WaitForExit()
      $stderrText = [string]$item.ErrTask.Result
      $stdoutText = [string]$item.OutTask.Result
      if ($stderrText) {
        [System.IO.File]::WriteAllText($item.ErrLog, $stderrText, (New-Object System.Text.UTF8Encoding($false)))
      }
      if ($stdoutText) {
        [System.IO.File]::WriteAllText($item.OutLog, $stdoutText, (New-Object System.Text.UTF8Encoding($false)))
      }
      $exitCode = $item.Process.ExitCode
      $objectBuilt = Test-Path -LiteralPath $item.Object
      $item.Process.Dispose()
      if ($exitCode -ne 0 -or -not $objectBuilt) {
        $reason = if ($exitCode -ne 0) { "gcc exit $exitCode" } else { 'объект не создан' }
        [void]$failed.Add([pscustomobject]@{
            Unit    = $item.Unit
            Object  = $item.Object
            ErrLog  = $item.ErrLog
            Tail    = $stderrText
            Reason  = $reason
          })
      }
    }
  }
  return , $failed.ToArray()
}

# --- манифест ---------------------------------------------------------

function Get-ObjectSymbols {
  param(
    [Parameter(Mandatory = $true)][string]$ObjectPath
  )
  $lines = & $Nm '-g' '--defined-only' $ObjectPath
  if ($LASTEXITCODE -ne 0) {
    throw ("nm упал на объекте {0}" -f $ObjectPath)
  }
  $symbols = New-Object System.Collections.Generic.List[string]
  $auxiliary = New-Object System.Collections.Generic.List[string]
  foreach ($line in @($lines)) {
    if (-not $line) { continue }
    $text = $line.Trim()
    # Формат binutils: "0000000000000000 T cvn_name" (адрес может отсутствовать).
    $m = [regex]::Match($text, '^(?:[0-9A-Fa-f]+\s+)?(?<type>[A-Za-z?])\s+(?<name>.+)$')
    if (-not $m.Success) { continue }
    $name = $m.Groups['name'].Value.Trim()
    if (-not $name) { continue }
    if ($name -match '^[A-Za-z_][A-Za-z0-9_]*$') {
      $symbols.Add($name)
    } else {
      # Имена вроде ".refptr.<символ>" — артефакты COFF/линкера, а не ABI.
      $auxiliary.Add($name)
    }
  }
  $symbols.Sort([System.StringComparer]::Ordinal)
  $auxiliary.Sort([System.StringComparer]::Ordinal)
  return [pscustomobject]@{
    Symbols   = $symbols.ToArray()
    Auxiliary = $auxiliary.ToArray()
  }
}

# Объекты поддержки, которые ld обычно достаёт из .a: emulated TLS
# (__emutls_get_address из libgcc_eh.a) и обёртка stdio
# (__acrt_iob_func из libmsvcrt.a). Разбор .a в линкере — вне объёма,
# поэтому нужные члены извлекаются в пачку один раз и попадают в манифест.
function Add-SupportUnits {
  param(
    [Parameter(Mandatory = $true)]$Built,
    [Parameter(Mandatory = $true)][string]$OutDir
  )
  $arExe = $Ar
  if (-not $arExe) {
    $probe = & $Gcc '-print-prog-name=ar' 2>$null
    if ($probe) {
      try { $probePath = [System.IO.Path]::GetFullPath([string]$probe) } catch { $probePath = $null }
      if ($probePath -and (Test-Path -LiteralPath $probePath)) { $arExe = $probePath }
    }
  }
  if (-not $arExe) { return $false }

  $specs = New-Object System.Collections.Generic.List[object]
  $libGcc = & $Gcc '-print-libgcc-file-name' 2>$null
  if ($libGcc) {
    $eh = Join-Path (Split-Path -Parent ([string]$libGcc)) 'libgcc_eh.a'
    if (Test-Path -LiteralPath $eh) {
      $specs.Add([pscustomobject]@{ Lib = $eh; Member = 'emutls.o' })
    }
  }
  $nmPath = & $Gcc '-print-prog-name=nm' 2>$null
  if ($nmPath) {
    $mingwRoot = Split-Path -Parent (Split-Path -Parent ([string]$nmPath))
    $msvcrt = Join-Path $mingwRoot 'lib\libmsvcrt.a'
    if (Test-Path -LiteralPath $msvcrt) {
      $specs.Add([pscustomobject]@{ Lib = $msvcrt; Pattern = '*acrt_iob_func.o' })
    }
  }
  if ($specs.Count -eq 0) { return $false }

  $manifest = $Built.Manifest
  $added = New-Object System.Collections.Generic.List[string]
  foreach ($spec in $specs) {
    $member = $spec.Member
    if (-not $member) {
      $member = @(& $arExe 't' $spec.Lib | Where-Object { $_ -like $spec.Pattern } | Select-Object -First 1)
      if ($member.Count -gt 0) { $member = $member[0] } else { $member = $null }
    }
    if (-not $member) { continue }
    $objectName = [string]$member
    $objectPath = Join-Path $OutDir $objectName
    if (-not (Test-Path -LiteralPath $objectPath)) {
      Push-Location -LiteralPath $OutDir
      try {
        & $arExe 'x' $spec.Lib $objectName 2>$null
        if ($LASTEXITCODE -ne 0) {
          throw ("ar не извлёк {0} из {1}" -f $objectName, $spec.Lib)
        }
      } finally {
        Pop-Location
      }
    }
    if ($manifest.units.Contains($objectName)) { continue }
    $found = Get-ObjectSymbols -ObjectPath $objectPath
    $manifest.units[$objectName] = @($found.Symbols)
    foreach ($sym in $found.Symbols) {
      $manifest.symbols[$sym] = [ordered]@{ unit = $objectName; object = $objectName }
    }
    $added.Add($objectName)
  }
  if ($added.Count -eq 0) { return $false }
  $manifest.counts.units = $manifest.units.Count
  $manifest.counts.symbols = $manifest.symbols.Count
  $json = $manifest | ConvertTo-Json -Depth 8
  [System.IO.File]::WriteAllText($Built.Path, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
  Write-Output ("объекты поддержки: {0}" -f ($added -join ', '))
  return $true
}

function Invoke-ManifestBuild {
  param(
    [Parameter(Mandatory = $true)][string]$VariantName,
    [Parameter(Mandatory = $true)][string[]]$Units,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [Parameter(Mandatory = $true)][string[]]$Flags,
    [string[]]$FiberOnlySymbols = @(),
    [string[]]$ExcludedUnits = @(),
    [string[]]$FiberSymbolsAbsent = @()
  )

  $unitsMap = [ordered]@{}
  $symbolsMap = [ordered]@{}
  $auxiliaryMap = [ordered]@{}
  $auxCount = 0

  foreach ($unit in ($Units | Sort-Object)) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($unit)
    $objectName = $base + '.o'
    $objectPath = Join-Path $OutDir $objectName
    if (-not (Test-Path -LiteralPath $objectPath)) {
      throw ("нет объекта {0} для юнита {1}" -f $objectPath, $unit)
    }
    $found = Get-ObjectSymbols -ObjectPath $objectPath
    $unitsMap[$objectName] = @($found.Symbols)
    foreach ($sym in $found.Symbols) {
      $symbolsMap[$sym] = [ordered]@{ unit = $unit; object = $objectName }
    }
    $auxiliaryMap[$objectName] = @($found.Auxiliary)
    $auxCount += @($found.Auxiliary).Count
  }

  $manifestPath = Join-Path $OutDir 'manifest.json'
  $manifest = [ordered]@{
    variant           = $VariantName
    generated         = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    runtimeDir        = 'runtime'
    toolchain         = [ordered]@{
      cc           = $Gcc
      ccVersion    = $GccVersion
      nm           = $Nm
      nmVersion    = $NmVersion
      flags        = @($Flags)
      mbedtlsInclude = $(if ($MbedtlsDir) { (Join-Path $MbedtlsDir 'include') } else { $null })
    }
    counts            = [ordered]@{
      units            = $unitsMap.Count
      symbols          = $symbolsMap.Count
      auxiliarySymbols = $auxCount
      fiberOnlySymbols = @($FiberOnlySymbols).Count
    }
    excludedUnits     = @($ExcludedUnits)
    fiberSymbolsAbsent = @($FiberSymbolsAbsent)
    fiberOnlySymbols  = @($FiberOnlySymbols)
    units             = $unitsMap
    symbols           = $symbolsMap
    auxiliarySymbols  = $auxiliaryMap
  }

  $json = $manifest | ConvertTo-Json -Depth 8
  [System.IO.File]::WriteAllText($manifestPath, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))

  return [pscustomobject]@{
    Path      = $manifestPath
    Units     = $unitsMap
    Symbols   = $symbolsMap
    AuxCount  = $auxCount
    Manifest  = $manifest
  }
}

# --- инварианты -------------------------------------------------------

function Test-VariantInvariants {
  param(
    [Parameter(Mandatory = $true)][string]$VariantName,
    [Parameter(Mandatory = $true)]$Manifest
  )

  $errors = New-Object System.Collections.Generic.List[string]
  $required = @('cvn_exec_run_mode', 'cvn_exec_run')
  $fiberObject = 'cvnrt_fiber.o'

  if ($VariantName -eq 'fiber') {
    foreach ($sym in $required) {
      if (-not $Manifest.symbols.Contains($sym)) {
        $errors.Add(("fiber: в манифесте нет символа {0}" -f $sym))
      }
    }
    if (-not $Manifest.units.Contains($fiberObject)) {
      $errors.Add(("fiber: в манифесте нет юнита {0}" -f $fiberObject))
    } elseif (@($Manifest.units[$fiberObject]).Count -eq 0) {
      $errors.Add(("fiber: юнит {0} не определяет ни одного символа" -f $fiberObject))
    }
  } else {
    foreach ($sym in $required) {
      if ($Manifest.symbols.Contains($sym)) {
        $where = $Manifest.symbols[$sym]
        $errors.Add(("threads: присутствует fiber-символ {0} (юнит {1})" -f $sym, $where.unit))
      }
    }
    if ($Manifest.units.Contains($fiberObject)) {
      $errors.Add(("threads: в манифесте есть юнит {0} — fiber-исполнитель попал в threads-пачку" -f $fiberObject))
    }
    foreach ($key in @($Manifest.symbols.Keys)) {
      if ($Manifest.symbols[$key].unit -eq 'cvnrt_fiber.c') {
        $errors.Add(("threads: символ {0} объявлен в cvnrt_fiber.c" -f $key))
        break
      }
    }
  }
  return , $errors.ToArray()
}

# --- основной проход --------------------------------------------------

$AllUnits = @(Get-ChildItem -LiteralPath $RuntimeDir -Filter '*.c' -File |
    Sort-Object Name | ForEach-Object { $_.FullName })
if ($AllUnits.Count -eq 0) {
  throw ("в {0} нет ни одного .c — пачка пуста" -f $RuntimeDir)
}

$Variants = switch ($Variant) {
  'all' { @('fiber', 'threads') }
  default { @($Variant) }
}

Write-Output ("gcc: {0}" -f $Gcc)
Write-Output ("nm:  {0} ({1})" -f $Nm, $NmSource)
Write-Output ("mbedtls: {0}" -f $(if ($MbedtlsDir) { $MbedtlsDir } else { 'не найден (cvnrt_tls.c не соберётся)' }))
Write-Output ("юнитов в runtime: {0}; параллельных компиляций: {1}" -f $AllUnits.Count, $Jobs)

$objectsByVariant = @{}
$manifestByVariant = @{}
$buildFailures = New-Object System.Collections.Generic.List[object]

foreach ($variantName in $Variants) {
  $flags = Get-VariantFlags -VariantName $variantName -Mbedtls $MbedtlsDir
  $outDir = Join-Path $BuildRoot $variantName
  $logDir = Join-Path $outDir 'logs'

  Write-Output ''
  Write-Output ("=== {0}: сборка {1} юнитов ===" -f $variantName, $AllUnits.Count)
  $failed = Invoke-UnitBuild -VariantName $variantName -Flags $flags -Units $AllUnits `
    -OutDir $outDir -LogDir $logDir -Parallel $Jobs

  foreach ($item in $failed) {
    $unitName = Split-Path -Leaf $item.Unit
    Write-Output ("FAIL {0} [{1}]: {2}" -f $unitName, $variantName, $item.Reason)
    $tail = @()
    if ($item.Tail) {
      $tail = @($item.Tail -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 12)
    }
    foreach ($line in $tail) { Write-Output ("    " + $line) }
    $buildFailures.Add([pscustomobject]@{
        Variant = $variantName
        Unit    = $unitName
        Log     = $item.ErrLog
        Tail    = ($tail -join "`n")
      })
  }

  $objects = @(Get-ChildItem -LiteralPath $outDir -Filter '*.o' -File | Sort-Object Name | ForEach-Object { $_.Name })
  $objectsByVariant[$variantName] = $objects
  Write-Output ("объектов собрано: {0} из {1}" -f $objects.Count, $AllUnits.Count)
}

if ($buildFailures.Count -gt 0) {
  Write-Output ''
  Write-Output ("ОШИБКА: не собраны юниты ({0}):" -f $buildFailures.Count)
  foreach ($f in $buildFailures) {
    Write-Output ("  {0} [{1}] — см. {2}" -f $f.Unit, $f.Variant, $f.Log)
  }
  throw ("пачка рантайма не собрана: {0} юнит(ов) с ошибкой" -f $buildFailures.Count)
}

# Какие объекты вообще определяют fiber-исполнитель. В cvnrt_fiber.c нет
# #if-защиты по CVN_THREADS_RUNTIME, поэтому юнит собирается и в threads-пачке,
# а по контракту (cvnrt.h:351) в threads-сборке fiber-единицы не линкуются:
# объекты, определяющие cvn_exec_run*, из threads-манифеста исключаются явно.
$fiberExecutorSymbols = @('cvn_exec_run', 'cvn_exec_run_mode', 'cvn_exec_run_pools')

function Get-FiberExecutorUnits {
  param([string]$OutDir, [string[]]$ObjectNames)
  $result = New-Object System.Collections.Generic.List[string]
  foreach ($objectName in $ObjectNames) {
    $found = Get-ObjectSymbols -ObjectPath (Join-Path $OutDir $objectName)
    foreach ($sym in $fiberExecutorSymbols) {
      if ($found.Symbols -contains $sym) {
        $result.Add($objectName)
        break
      }
    }
  }
  return , $result.ToArray()
}

function Get-VariantSymbols {
  param([string]$OutDir, [string[]]$ObjectNames)
  $set = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($objectName in $ObjectNames) {
    $found = Get-ObjectSymbols -ObjectPath (Join-Path $OutDir $objectName)
    foreach ($sym in $found.Symbols) { [void]$set.Add($sym) }
  }
  $sorted = @($set)
  [array]::Sort($sorted, [System.StringComparer]::Ordinal)
  return , $sorted
}

# Разведка: какие юниты реально попадают в манифест каждого варианта.
# В threads fiber-исполнитель исключается до подсчёта fiber-only, иначе
# сравнение шло бы с объектом, которого в threads-пачке быть не должно.
$raw = @{}
foreach ($variantName in $Variants) {
  $outDir = Join-Path $BuildRoot $variantName
  $allObjectNames = @($objectsByVariant[$variantName])
  $excludedUnits = @()
  $excludedObjectNames = @()

  if ($variantName -eq 'threads') {
    $executorObjects = Get-FiberExecutorUnits -OutDir $outDir -ObjectNames $allObjectNames
    foreach ($objectName in $executorObjects) {
      $excludedObjectNames += $objectName
      $excludedUnits += [ordered]@{
        unit   = ($objectName -replace '\.o$', '.c')
        object = $objectName
        reason = 'fiber-исполнитель: определяет cvn_exec_run*; в threads-сборке по контракту cvnrt.h:351 fiber-единицы не линкуются'
      }
    }
  }

  $objectNames = @($allObjectNames | Where-Object { $excludedObjectNames -notcontains $_ })
  $raw[$variantName] = [pscustomobject]@{
    OutDir        = $outDir
    ObjectNames   = $objectNames
    ExcludedUnits = $excludedUnits
    Units         = @($objectNames | ForEach-Object { $_ -replace '\.o$', '.c' })
    Flags         = (Get-VariantFlags -VariantName $variantName -Mbedtls $MbedtlsDir)
    Symbols       = (Get-VariantSymbols -OutDir $outDir -ObjectNames $objectNames)
  }
}

$fiberOnly = @()
if ($raw.ContainsKey('fiber') -and $raw.ContainsKey('threads')) {
  $threadSet = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($s in $raw['threads'].Symbols) { [void]$threadSet.Add($s) }
  $fiberOnly = @($raw['fiber'].Symbols | Where-Object { -not $threadSet.Contains($_) } | Sort-Object)
} else {
  Write-Output ''
  Write-Output 'внимание: собрана одна варианта — fiberOnlySymbols не вычислен (пустой список)'
}

foreach ($variantName in $Variants) {
  $ctx = $raw[$variantName]
  Write-Output ''
  Write-Output ("=== {0}: манифест ===" -f $variantName)

  foreach ($excluded in $ctx.ExcludedUnits) {
    Write-Output ("исключён из threads-пачки: {0} (fiber-исполнитель)" -f $excluded.object)
  }

  $built = Invoke-ManifestBuild -VariantName $variantName -Units $ctx.Units `
    -OutDir $ctx.OutDir -Flags $ctx.Flags `
    -FiberOnlySymbols $(if ($variantName -eq 'fiber') { $fiberOnly } else { @() }) `
    -ExcludedUnits $ctx.ExcludedUnits `
    -FiberSymbolsAbsent $(if ($variantName -eq 'threads') { $fiberOnly } else { @() })

  if (Add-SupportUnits -Built $built -OutDir $ctx.OutDir) { }

  $counts = $built.Manifest.counts
  Write-Output ("манифест: {0}" -f $built.Path)
  Write-Output ("юнитов: {0}, символов: {1}, вспомогательных (не C-имена): {2}, fiber-only: {3}" -f `
      $counts.units, $counts.symbols, $counts.auxiliarySymbols, $counts.fiberOnlySymbols)

  $violations = Test-VariantInvariants -VariantName $variantName -Manifest $built.Manifest
  if ($violations.Count -gt 0) {
    Write-Output ("FAIL инвариант {0}:" -f $variantName)
    foreach ($v in $violations) { Write-Output ("    " + $v) }
    throw ("инвариант манифеста {0} нарушен: {1} замечание(й)" -f $variantName, $violations.Count)
  }
  Write-Output ("инвариант {0}: OK" -f $variantName)
  $manifestByVariant[$variantName] = $built
}

Write-Output ''
Write-Output 'итог:'
foreach ($variantName in $Variants) {
  $counts = $manifestByVariant[$variantName].Manifest.counts
  Write-Output ("  {0}: объектов {1}, символов {2}, fiber-only {3}" -f `
      $variantName, $counts.units, $counts.symbols, $counts.fiberOnlySymbols)
}


