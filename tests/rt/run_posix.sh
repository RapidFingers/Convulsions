#!/bin/sh
# POSIX-проверка рантайма Convulsions.
#
# Запускается на Linux/macOS (или в WSL). Windows-набор гоняет tests/tester.nim;
# здесь — тот же runtime, собранный gcc/cc, чтобы проверять POSIX-ветку
# (epoll/eventfd), которую на Windows не собрать. Этап 6 (event loop) сделал
# этот скрипт обязательным гейтом: до него POSIX-ветка вообще не собиралась
# под -std=c11 (см. FIBER-PLAN.md, этап 6).
#
# Использование:
#   sh tests/rt/run_posix.sh
#   CC=clang sh tests/rt/run_posix.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
runtime="$root/runtime"
out="${TMPDIR:-/tmp}/cvn-posix"
mkdir -p "$out"

runtime_cs=""
for f in "$runtime"/*.c; do
  case "$f" in
    *cvnrt_tls.c|*cvnrt_sqlite.c) continue ;;
  esac
  runtime_cs="$runtime_cs $f"
done

cc_bin="${CC:-gcc}"
# Те же флаги, что у драйвера (release), плюс отключение двух предупреждений,
# которые на MinGW не срабатывают, а на glibc срабатывают на существующем коде.
cflags="-std=c11 -O2 -Wall -Wextra -Werror -Wno-discarded-qualifiers -Wno-incompatible-pointer-types"
# dlopen: на Linux (до glibc 2.34) нужен -ldl; на macOS он в libSystem.
dl_lib=""
case "$(uname -s)" in
  Linux*) dl_lib="-ldl" ;;
esac
fail=0

run_unit() {
  name=$1
  shift
  echo "posix: сборка $name"
  # shellcheck disable=SC2086
  if ! $cc_bin $cflags -I "$runtime" -o "$out/$name" "$here/$name.c" \
        $runtime_cs -pthread $dl_lib; then
    echo "posix: не удалось собрать $name" >&2
    fail=1
    return
  fi
  echo "posix: запуск $name $*"
  if ! "$out/$name" "$@"; then
    echo "posix: $name провалился" >&2
    fail=1
  fi
}

run_unit test_fiber
run_unit test_error_abi
run_unit test_lane 4
run_unit test_park 8
run_unit test_channel
run_unit test_sync
run_unit test_thread
run_unit test_thread_sync
run_unit test_net
run_unit test_idle 4
run_unit test_steal 4
run_unit test_fdwait 256 4
run_unit test_timer_batch 64 4
run_unit test_pool 6
run_unit test_dynlib

# --- OS-уровневое подтверждение «один syscall на парковку» -------------------
# test_fdwait с малым N: парковок ~ 2N+3, epoll_ctl должен быть ровно столько
# же плюс одна регистрация wake-fd. Запасные MOD->ADD не возникают, потому что
# закрытие идёт через notify (контракт cvn_net_close).
if command -v strace >/dev/null 2>&1; then
  echo "posix: strace на epoll_ctl (test_fdwait 8 4)"
  if ! CVN_STATS=1 strace -f -e trace=epoll_ctl -o "$out/trace_fdwait.txt" \
        "$out/test_fdwait" 8 4 > "$out/fdwait.out" 2> "$out/fdwait.err"; then
    echo "posix: test_fdwait под strace провалился" >&2
    fail=1
  fi
  ctls=$(grep -c 'epoll_ctl(' "$out/trace_fdwait.txt" 2>/dev/null || true)
  waits=$(sed -n 's/.*fd_waits=\([0-9][0-9]*\).*/\1/p' "$out/fdwait.err" | head -1)
  conflicts=$(sed -n 's/.*fd_conflicts=\([0-9][0-9]*\).*/\1/p' "$out/fdwait.err" | head -1)
  if [ -n "$waits" ] && [ -n "$conflicts" ]; then
    want=$((waits - conflicts))
    if [ "$ctls" -eq "$want" ]; then
      echo "  [ok]   epoll_ctl: $ctls на $want взведений (было бы 2x до этапа 6)"
    elif [ "$ctls" -gt "$want" ] && [ "$ctls" -le $((want + 2)) ]; then
      echo "  [ok]   epoll_ctl: $ctls на $want взведений (в пределах wake-fd)"
    else
      echo "  [FAIL] epoll_ctl: $ctls вызовов на $want взведений" >&2
      fail=1
    fi
  else
    echo "  [FAIL] не удалось прочитать fd_waits/fd_conflicts из cvn-stats" >&2
    fail=1
  fi
else
  echo "posix: strace не найден — проверка syscall'ов пропущена"
fi

if [ "$fail" -ne 0 ]; then
  echo "posix: есть проблемы" >&2
  exit 1
fi
echo "posix: чисто"
