#!/bin/sh
# Собирает raw-плагин как .so и C-хост, затем запускает хост (POSIX).
#
# Плагин — Convulsions-программа в режиме {.threads: raw.} без main:
# `--lib` собирает разделяемую библиотеку (точки входа ABI — экспортируемые
# `*`-процедуры), а `--extra-c` добавляет bridge.c в ту же линковку.
# Runtime-юниты компилятор выбирает сам, как и -DCVN_RAW_RUNTIME, -shared,
# -fPIC и флаги видимости; скрипт запускается из любого каталога.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
cvn="${CVN:-$root/bin/cvn}"
build="$here/build"

if [ ! -x "$cvn" ]; then
  echo "raw_dll: не найден $cvn — сначала соберите компилятор (nimble build)" >&2
  exit 1
fi

# Имя модуля в C-именах (cvn_m_plugin_*) вычисляется от текущего каталога:
# сборка обязана идти из каталога примера. Пути к выходу — относительные:
# так скрипт работает и на POSIX, и через WSL-интероп с бинарником Windows.
cd "$here"
mkdir -p "$build"

echo "raw_dll: собираем plugin.so"
"$cvn" build plugin.conv --lib --extra-c=bridge.c -o build/plugin.so --release

echo "raw_dll: собираем host"
gcc -std=c11 -O2 -Wall -Wextra -Werror -o "$build/host" "$here/host.c"

echo "raw_dll: запускаем хост"
"$build/host" "$build/plugin.so"
