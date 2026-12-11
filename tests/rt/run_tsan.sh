#!/bin/sh
# Прогон C-юнитов рантайма под ThreadSanitizer.
#
# Только POSIX: на Windows/MinGW ThreadSanitizer недоступен, поэтому
# tests/tester.nim этот скрипт не вызывает — он для CI на Linux/macOS.
# Заменяет собой требование «TSan чист» из плана этапа 2: локально проверка
# идёт стрессом (tests/rt/test_park.c) и инвариантами рантайма, а здесь —
# полноценным детектором гонок.
#
# Использование:  sh tests/rt/run_tsan.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
runtime="$root/runtime"
out="${TMPDIR:-/tmp}/cvn-tsan"
mkdir -p "$out"

# TLS, sqlite и динамический загрузчик требуют внешних библиотек и в общий
# набор не входят (dynlib к тому же не покрыт TSan-сценариями).
runtime_cs=""
for f in "$runtime"/*.c; do
  case "$f" in
    *cvnrt_tls.c|*cvnrt_sqlite.c|*cvnrt_dynlib.c) continue ;;
  esac
  runtime_cs="$runtime_cs $f"
done

cc_bin="${CC:-cc}"
fail=0

for t in test_park test_lane test_fiber test_channel test_fdwait test_timer_batch test_pool test_thread test_thread_sync; do
  src="$here/$t.c"
  [ -f "$src" ] || continue
  exe="$out/$t"
  echo "tsan: сборка $t"
  # shellcheck disable=SC2086
  if ! "$cc_bin" -std=c11 -g -O1 -fsanitize=thread -I "$runtime" \
        -o "$exe" "$src" $runtime_cs -pthread; then
    echo "tsan: не удалось собрать $t" >&2
    fail=1
    continue
  fi
  case "$t" in
    test_lane) args="4" ;;
    test_park) args="8" ;;
    test_fdwait) args="64 4" ;;
    test_timer_batch) args="64 4" ;;
    test_pool) args="6" ;;
    *) args="" ;;
  esac
  echo "tsan: запуск $t $args"
  # shellcheck disable=SC2086
  if ! TSAN_OPTIONS="${TSAN_OPTIONS:-halt_on_error=1}" "$exe" $args; then
    echo "tsan: $t сообщил об ошибках" >&2
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "tsan: есть проблемы" >&2
  exit 1
fi
echo "tsan: чисто"
