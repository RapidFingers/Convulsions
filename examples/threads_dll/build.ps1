# Собирает threads-плагин как DLL и C-хост, затем запускает хост.
#
# Плагин — Convulsions-программа в режиме {.threads: threads.} без main:
# `--lib` собирает разделяемую библиотеку (точки входа ABI — экспортируемые
# `*`-процедуры), а `--extra-c` добавляет bridge.c в ту же линковку.
# Runtime-юниты компилятор выбирает сам, как и -DCVN_THREADS_RUNTIME, -shared и
# флаги видимости; скрипт запускается из любого каталога.
$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
$root = (Resolve-Path (Join-Path $here '..\..')).Path
$cvn = Join-Path $root 'bin\cvn.exe'
$build = Join-Path $here 'build'
$pluginDll = Join-Path $build 'plugin.dll'
$hostExe = Join-Path $build 'host.exe'

if (-not (Test-Path $cvn)) {
  Write-Error "не найден $cvn — сначала соберите компилятор (nimble build)"
}

# Имя модуля в C-именах (cvn_m_plugin_*) вычисляется от текущего каталога:
# сборка обязана идти из каталога примера.
Push-Location $here
try {
  New-Item -ItemType Directory -Force -Path $build | Out-Null

  Write-Host 'threads_dll: собираем plugin.dll'
  & $cvn build plugin.conv --lib --extra-c=bridge.c -o $pluginDll --release
  if ($LASTEXITCODE -ne 0) {
    throw "не удалось собрать plugin.dll (код $LASTEXITCODE)"
  }

  Write-Host 'threads_dll: собираем host.exe'
  & gcc -std=c11 -O2 -Wall -Wextra -Werror -o $hostExe (Join-Path $here 'host.c')
  if ($LASTEXITCODE -ne 0) { throw 'не удалось собрать host.exe' }

  Write-Host 'threads_dll: запускаем хост'
  & $hostExe $pluginDll
  if ($LASTEXITCODE -ne 0) { throw "хост завершился с кодом $LASTEXITCODE" }
} finally {
  Pop-Location
}
