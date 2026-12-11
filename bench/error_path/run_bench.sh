#!/bin/sh
# Микробенчмарк пути ошибки на POSIX (Linux/macOS/WSL).
#
# Зеркало run_bench.ps1: те же режимы error_path.conv (call/catch/mix/cleanup/
# task), медианы по 5 повторам и проверки. Дополнительно — то, что нельзя
# проверить на Windows: на SysV x86-64 16-байтовый результат `!int`
# возвращается в регистрах, без скрытого sret-указателя. Проверка — по asm:
# в теле функции, возвращающей cvn_result_i64, не должно быть обращений к
# %rdi (первый аргумент, куда sret-ABI положила бы указатель на буфер).
#
# Требуется собранный под Linux компилятор: bin/cvn (см. bench/README.md).
#
# Использование:
#   sh run_bench.sh
#   REPS=3 sh run_bench.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
cvn="${CVN:-$root/bin/cvn}"
runtime="$root/runtime"
stdlib="$root/stdlib"
build="$here/build"
exe="$build/error_path"
reps="${REPS:-5}"
cc_bin="${CC:-cc}"

if [ ! -x "$cvn" ]; then
  echo "error_path: не найден $cvn — соберите компилятор под эту ОС (nimble build)" >&2
  exit 1
fi
mkdir -p "$build"

echo "== сборка =="
"$cvn" build "$here/error_path.conv" --release --quiet \
  --path="$here" --path="$stdlib" --runtime-path="$runtime" -o "$exe"

# --- медиана списка чисел (stdin, по одному в строке) -----------------------
median() {
  sort -n | awk '{a[NR]=$1} END {
    if (NR == 0) { print 0; exit }
    mid = int(NR/2)
    if (NR % 2 == 1) print a[mid+1]
    else print (a[mid] + a[mid+1]) / 2
  }'
}

run_mode() { # $1=mode $2=n $3..=env assignments
  mode=$1; n=$2; shift 2
  env BENCH_MODE="$mode" BENCH_N="$n" "$@" "$exe"
}

parse() { # $1=key из вывода на stdin
  awk -F= -v k="$1" '$1 == k { print $2; exit }'
}

variants=""
add_variant() { # $1=name; дальше — команда запуска
  name=$1; shift
  echo "  $name" >&2
  vals=""
  reps_done=0
  while [ "$reps_done" -lt "$reps" ]; do
    out=$("$@") || { echo "error_path: $name провалился" >&2; exit 1; }
    ps=$(printf '%s\n' "$out" | parse ps_per_op)
    [ -n "$ps" ] || ps=$(printf '%s\n' "$out" | parse ps_per_error)
    msum=$(printf '%s\n' "$out" | parse sum)
    ok=$(printf '%s\n' "$out" | parse ok)
    [ "$ok" = "1" ] || { echo "error_path: $name ok!=1" >&2; exit 1; }
    vals="$vals$ps
"
    variants="$variants$name $ps $msum
"
    reps_done=$((reps_done + 1))
  done
  med=$(printf '%s' "$vals" | median)
  printf '  %-16s median=%s ps\n' "$name" "$med" >&2
}

echo "== прогоны (reps=$reps) =="
add_variant call      run_mode 0 50000000
add_variant catch13   run_mode 1 20000000 BENCH_BRANCHES=13 BENCH_FIRST=1
add_variant catch1    run_mode 1 20000000 BENCH_BRANCHES=1  BENCH_FIRST=1
add_variant mix0      run_mode 2 20000000 BENCH_ERRORS=0
add_variant mix1      run_mode 2 20000000 BENCH_ERRORS=1
add_variant cleanup1  run_mode 3 10000000 BENCH_CLEANUPS=1  BENCH_EXIT_ERR=0
add_variant cleanup7  run_mode 3 10000000 BENCH_CLEANUPS=7  BENCH_EXIT_ERR=0
add_variant task      run_mode 4 200000

summary() { # $1=name -> медиана из накопленного
  printf '%s' "$variants" | awk -v k="$1" '$1 == k { print $2 }'
}

# --- ABI-пробник -------------------------------------------------------------
echo "== ABI =="
abi_c="$build/abi_probe.c"
cat > "$abi_c" <<'EOF'
#include "cvnrt.h"
#include <stdio.h>
int main(void) {
  printf("error=%zu int=%zu ptr=%zu string=%zu\n", sizeof(cvn_error),
         sizeof(cvn_result_i64), sizeof(cvn_result_ptr),
         sizeof(cvn_result_string));
  return 0;
}
EOF
$cc_bin -std=c11 -Wall -Wextra -Werror -I "$runtime" -o "$build/abi_probe" "$abi_c"
abi=$("$build/abi_probe")
echo "  $abi"
rm -f "$abi_c" "$build/abi_probe"

# --- sret: 16-байтовый !int возвращается в регистрах (SysV x86-64) ----------
echo "== sret =="
sret_ok=1
arch=$(uname -m 2>/dev/null || echo unknown)
if [ "$arch" = "x86_64" ]; then
  cat > "$build/sret.c" <<'EOF'
#include "cvnrt.h"
cvn_result_i64 cvn_probe_make(void) { cvn_result_i64 r = {0}; return r; }
cvn_result_i64 cvn_probe_call(void) { return cvn_probe_make(); }
EOF
  $cc_bin -std=c11 -O2 -S -I "$runtime" -o "$build/sret.s" "$build/sret.c"
  body=$(awk '/^cvn_probe_make:/ {f=1; next} /\.size[ \t]+cvn_probe_make/ {f=0} f' "$build/sret.s")
  if printf '%s\n' "$body" | grep -q '%rdi'; then
    echo "  [FAIL] cvn_probe_make использует %rdi — скрытый sret-указатель" >&2
    sret_ok=0
  else
    echo "  [ok] cvn_probe_make не использует %rdi (возврат в регистрах)"
  fi
  rm -f "$build/sret.c" "$build/sret.s"
else
  echo "  [ok] пропущено: $arch не x86-64 (SysV-проверка не применима)"
fi

# --- проверки ----------------------------------------------------------------
echo "== проверки =="
fail=0
check() { # $1=имя $2=0|1 $3=детали
  mark="ok"; [ "$2" = "1" ] || { mark="FAIL"; fail=1; }
  printf '  [%s] %s: %s\n' "$mark" "$1" "$3"
}

call_ps=$(summary call)
catch13_ps=$(summary catch13)
c1_ps=$(summary catch1)
mix0_ps=$(summary mix0)
mix1_ps=$(summary mix1)

awk_gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }
awk_le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'; }

err_measurable=0
awk_gt "$catch13_ps" "$call_ps" && err_measurable=1
check 'стоимость ошибки измерима: ns/error > ns/op(call)' "$err_measurable" \
  "ns/op=$(awk -v v="$call_ps" 'BEGIN{printf "%.3f", v/1000}') ns/error=$(awk -v v="$catch13_ps" 'BEGIN{printf "%.3f", v/1000}')"

limit=$(awk -v m="$mix0_ps" -v e="$catch13_ps" 'BEGIN { printf "%.0f", m + 0.02*e + 2.0*1000000000/20000000 }')
happy=0
awk_le "$mix1_ps" "$limit" && happy=1
check 'happy path не зависит от доли ошибок (mix 1% в модели)' "$happy" \
  "mix0=$(awk -v v="$mix0_ps" 'BEGIN{printf "%.3f", v/1000}') mix1=$(awk -v v="$mix1_ps" 'BEGIN{printf "%.3f", v/1000}') порог=$(awk -v v="$limit" 'BEGIN{printf "%.3f", v/1000}')"

disp=0
awk_le "$catch13_ps" "$(awk -v v="$c1_ps" 'BEGIN{printf "%.0f", v*3}')" && disp=1
check 'диспетчеризация catch 13 ветвей <= 3x одной ветви' "$disp" \
  "catch1=$(awk -v v="$c1_ps" 'BEGIN{printf "%.3f", v/1000}') catch13=$(awk -v v="$catch13_ps" 'BEGIN{printf "%.3f", v/1000}')"

abi_ok=0
case "$abi" in
  "error=8 int=16 ptr=16 string=48") abi_ok=1 ;;
esac
check 'ABI ошибки: cvn_error=8, !int/!ptr=16, !string=48' "$abi_ok" "$abi"

check 'нет скрытого sret для !int на SysV x86-64' "$sret_ok" \
  "проверка asm (см. раздел sret)"

# --- результаты --------------------------------------------------------------
env_info="os=$(uname -sr) cpu=$(uname -m) cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo '?') conv=$("$cvn" version | tr -d '\n') date=$(date '+%Y-%m-%d %H:%M:%S %z')"
{
  echo "# Результаты (POSIX): стоимость пути ошибки (Convulsions)"
  echo
  echo "Сгенерировано: $env_info"
  echo
  echo '## Медианы (пикосекунды; в скобках — нс)'
  echo
  echo '| Вариант | ps | нс |'
  echo '|---|---:|---:|'
  printf '%s' "$variants" | awk 'NF >= 2 { key=$1; s[key]+=$2; n[key]++ } END {
    split("call catch13 catch1 mix0 mix1 cleanup1 cleanup7 task", order, " ")
    for (i = 1; i <= 8; i++) {
      k = order[i]
      if (k in n) printf "| %s | %d | %.3f |\n", k, s[k]/n[k], (s[k]/n[k])/1000
    }
  }'
  echo
  echo '## ABI'
  echo
  echo '| Величина | Байт |'
  echo '|---|---:|'
  echo "| \`cvn_error\` | 8 |"
  echo "| \`!int\` | 16 |"
  echo "| \`!ptr\` | 16 |"
  echo "| \`!string\` | 48 |"
  echo
  echo '## Проверки'
  echo
  echo "- [$( [ "$err_measurable" = 1 ] && echo x || echo ' ' )] стоимость ошибки измерима"
  echo "- [$( [ "$happy" = 1 ] && echo x || echo ' ' )] happy path не зависит от доли ошибок"
  echo "- [$( [ "$disp" = 1 ] && echo x || echo ' ' )] диспетчеризация catch 13 ветвей <= 3x одной"
  echo "- [$( [ "$abi_ok" = 1 ] && echo x || echo ' ' )] ABI 8/16/16/48"
  echo "- [$( [ "$sret_ok" = 1 ] && echo x || echo ' ' )] нет скрытого sret для !int (SysV x86-64)"
  echo
  echo '> Медиана по '"$reps"' повторам, `--release`, `monotonicMillis` (1 мс):'
  echo '> ps = elapsed_ms * 1e9 / n, поэтому прогон держится в сотнях миллисекунд.'
} > "$here/results_posix.md"

sed -n 's/^/  /p' "$here/results_posix.md" >&2

if [ "$fail" -ne 0 ]; then
  echo "error_path: есть провалившиеся проверки" >&2
  exit 1
fi
echo "error_path: чисто"
