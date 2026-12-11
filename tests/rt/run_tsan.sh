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
tflags="-std=c11 -g -O1 -fsanitize=thread"
objdir="$out/obj"
stamp="$objdir/.stamp"
flags_line="$cc_bin $tflags -pthread"
fail=0

build_objects() {
  newest=""
  for f in $runtime_cs "$runtime"/*.h; do
    if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then
      newest="$f"
    fi
  done
  if [ -f "$stamp" ] && [ -f "$objdir/.flags" ] &&
     [ "$(cat "$objdir/.flags")" = "$flags_line" ] &&
     [ -n "$newest" ] && [ ! "$newest" -nt "$stamp" ] &&
     [ "$(ls "$objdir"/*.o 2>/dev/null | wc -l | tr -d ' ')" = \
       "$(printf '%s\n' $runtime_cs | wc -l | tr -d ' ')" ]; then
    echo "tsan: объекты рантайма из кэша"
    return 0
  fi
  echo "tsan: сборка объектов рантайма"
  rm -rf "$objdir"
  mkdir -p "$objdir"
  for f in $runtime_cs; do
    obj="$objdir/$(basename "$f" .c).o"
    # shellcheck disable=SC2086
    if ! $cc_bin $tflags -I "$runtime" -pthread -c "$f" -o "$obj"; then
      echo "tsan: не удалось собрать объект $f" >&2
      return 1
    fi
  done
  printf '%s\n' "$flags_line" > "$objdir/.flags"
  : > "$stamp"
}

if ! build_objects; then
  exit 1
fi

for t in test_park test_lane test_fiber test_channel test_fdwait test_timer_batch test_pool test_thread test_thread_sync; do
  src="$here/$t.c"
  [ -f "$src" ] || continue
  exe="$out/$t"
  echo "tsan: сборка $t"
  # shellcheck disable=SC2086
  if ! "$cc_bin" $tflags -I "$runtime" \
        -o "$exe" "$src" "$objdir"/*.o -pthread; then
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
