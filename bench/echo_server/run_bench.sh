#!/bin/sh
# POSIX-прогон bench/echo_server: сборка, матрица соединений, медианы, проверки.
#
# Это ГЕЙТ этапа 6 для epoll-пути (Linux/WSL): правки event loop 6.1 касаются
# именно его. Windows-прогон (run_bench.ps1) — регресс-контроль, потому что
# сокеты там работают через IOCP.
#
# Использование:
#   ./run_bench.sh                    # результаты в results_posix.{json,md}
#   TAG=baseline ./run_bench.sh       # ... в results_posix_baseline.*
#   BASELINE_TSV=results_posix_baseline.tsv ./run_bench.sh   # сравнение
#   CONNS="1 64" REPEATS=5 MSGS=100 ./run_bench.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
cvn=${CVN:-"$root/bin/cvn"}
conns_list=${CONNS:-"1 64 512"}
repeats=${REPEATS:-3}
msgs=${MSGS:-50}
payload=${PAYLOAD:-64}
workers=${WORKERS:-1}
extra_flags=${EXTRA_FLAGS:-""}
tag=${TAG:-}
baseline=${BASELINE_TSV:-""}
build="$here/build"
mkdir -p "$build"

[ -x "$cvn" ] || { echo "echo_server: нет компилятора $cvn (POSIX-сборка: см. bench/README.md)" >&2; exit 1; }

suffix=""
[ -n "$tag" ] && suffix="_$tag"
results_tsv="$here/results_posix${suffix}.tsv"
results_json="$here/results_posix${suffix}.json"
results_md="$here/results_posix${suffix}.md"
server="$build/echo_server"
client="$build/echo_client"

echo "== сборка =="
"$cvn" build "$here/echo_server.conv" -o "$server" --release \
    --fiber-workers="$workers" $extra_flags --quiet
gcc -O2 -o "$client" "$here/client.c" -pthread

val() { sed -n "s/^$2=//p" "$1" | head -1; }

median() {
  sort -n | awk '{ a[NR] = $1 } END {
    if (NR == 0) { print "nan"; exit }
    if (NR % 2 == 1) printf "%.3f", a[int((NR + 1) / 2)];
    else printf "%.3f", (a[NR / 2] + a[NR / 2 + 1]) / 2
  }'
}

printf 'conns\trepeat\tmsgs\terrors\tserver_msgs\tqps\tp50_us\tp99_us\tmax_us\tok\n' > "$results_tsv"
fails=0

for c in $conns_list; do
  rep=1
  while [ "$rep" -le "$repeats" ]; do
    out="$build/server_${c}_${rep}.out"
    err="$build/server_${c}_${rep}.err"
    cli="$build/client_${c}_${rep}.out"
    rm -f "$out" "$err" "$cli"

    BENCH_CONNS="$c" BENCH_PAYLOAD="$payload" BENCH_PORT=0 BENCH_WAIT_MS=180000 \
      "$server" > "$out" 2> "$err" &
    spid=$!
    port=""
    i=0
    while [ "$i" -lt 1200 ]; do
      if [ -s "$out" ]; then
        port=$(sed -n 's/^port=\([0-9][0-9]*\)$/\1/p' "$out" | head -1)
        [ -n "$port" ] && break
      fi
      sleep 0.05
      i=$((i + 1))
    done
    if [ -z "$port" ]; then
      kill "$spid" 2>/dev/null || true
      echo "echo_server: сервер не сообщил port (conns=$c rep=$rep)" >&2
      cat "$err" >&2 || true
      exit 1
    fi

    BENCH_CONNS="$c" BENCH_MSGS="$msgs" BENCH_PAYLOAD="$payload" \
      BENCH_PORT="$port" "$client" > "$cli" || true
    wait "$spid" 2>/dev/null || true

    r_err=$(val "$cli" errors)
    r_qps=$(val "$cli" qps)
    r_p50=$(val "$cli" p50_us)
    r_p99=$(val "$cli" p99_us)
    r_max=$(val "$cli" max_us)
    r_msgs=$(val "$cli" msgs)
    r_ok=$(val "$cli" ok)
    s_msgs=$(val "$out" msgs)
    s_ok=$(val "$out" ok)
    [ -n "$r_err" ] || r_err=-1
    [ -n "$r_qps" ] || r_qps=0
    [ -n "$r_p50" ] || r_p50=-1
    [ -n "$r_p99" ] || r_p99=-1
    [ -n "$r_max" ] || r_max=-1
    [ -n "$r_msgs" ] || r_msgs=0
    [ -n "$s_msgs" ] || s_msgs=0

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$c" "$rep" "$r_msgs" "$r_err" "$s_msgs" "$r_qps" "$r_p50" "$r_p99" \
      "$r_max" "$r_ok" >> "$results_tsv"

    printf '  conns=%-4s rep=%s qps=%10s p50=%7s us p99=%7s us errors=%s\n' \
      "$c" "$rep" "$r_qps" "$r_p50" "$r_p99" "$r_err"
    rep=$((rep + 1))
  done
done

# --- проверки ---------------------------------------------------------------
check() {
  name=$1
  okv=$2
  detail=$3
  if [ "$okv" = "1" ]; then
    echo "  [ok]   $name: $detail"
  else
    echo "  [FAIL] $name: $detail"
    fails=$((fails + 1))
  fi
}

bad_runs=$(awk -F'\t' 'NR > 1 && ($4 != 0 || $10 != 1) { n++ } END { print n + 0 }' "$results_tsv")
check "все прогоны без ошибок" "$([ "$bad_runs" -eq 0 ] && echo 1 || echo 0)" "$bad_runs прогонов с errors>0 или ok!=1"

bad_msgs=$(awk -F'\t' -v m="$msgs" 'NR > 1 && $3 != $1 * m { n++ } END { print n + 0 }' "$results_tsv")
check "клиент отправил ровно conns*msgs" "$([ "$bad_msgs" -eq 0 ] && echo 1 || echo 0)" "$bad_msgs прогонов с неверным числом сообщений"

bad_metrics=$(awk -F'\t' 'NR > 1 && ($6 <= 0 || $8 <= 0) { n++ } END { print n + 0 }' "$results_tsv")
check "qps и p99 измеримы" "$([ "$bad_metrics" -eq 0 ] && echo 1 || echo 0)" "$bad_metrics прогонов без метрик"

med() { awk -F'\t' -v c="$1" 'NR > 1 && $1 == c { print $6 }' "$results_tsv" | median; }
med99() { awk -F'\t' -v c="$1" 'NR > 1 && $1 == c { print $8 }' "$results_tsv" | median; }

for c in $conns_list; do
  check "qps(conns=$c) > 0" "$(awk -v v="$(med "$c")" 'BEGIN { print (v > 0) ? 1 : 0 }')" "медиана $(med "$c")"
done

first=$(echo "$conns_list" | awk '{ print $1 }')
last=$(echo "$conns_list" | awk '{ print $NF }')
if [ "$first" != "$last" ]; then
  check "qps растёт с числом соединений" \
    "$(awk -v a="$(med "$first")" -v b="$(med "$last")" 'BEGIN { print (b > a) ? 1 : 0 }')" \
    "$first:$(med "$first") -> $last:$(med "$last")"
fi

cmp_status="skipped"
cmp_detail="базовый TSV не задан (BASELINE_TSV)"
if [ -n "$baseline" ] && [ -f "$baseline" ]; then
  bmed() { awk -F'\t' -v c="$1" 'NR > 1 && $1 == c { print $6 }' "$baseline" | median; }
  bmed99() { awk -F'\t' -v c="$1" 'NR > 1 && $1 == c { print $8 }' "$baseline" | median; }
  # Гейт этапа 6 — на максимальном числе соединений (приёмка: «echo_server при
  # 512 соединениях»). qps и p50 растут вместе: p50 — это очередь из 512
  # клиентов против одной serial lane (Little's law), поэтому он напрямую
  # отражает пропускную способность. p99 на 512 — величина, которую задаёт
  # планировщик ОС клиента (512 потоков на 12 ядрах), а не сервер: в baseline и
  # после он одинаков в пределах шума, поэтому здесь требуется лишь отсутствие
  # регрессии. На малых точках loop не узкое место, там проверяется только qps.
  gate_c=$(echo "$conns_list" | awk '{ print $NF }')
  ok=1
  detail=""
  for c in $conns_list; do
    qa=$(med "$c")
    qb=$(bmed "$c")
    pa=$(med99 "$c")
    pb=$(bmed99 "$c")
    p50a=$(awk -F'\t' -v c="$c" 'NR > 1 && $1 == c { print $7 }' "$results_tsv" | median)
    p50b=$(awk -F'\t' -v c="$c" 'NR > 1 && $1 == c { print $7 }' "$baseline" | median)
    detail="$detail conns=$c qps ${qb}->${qa} p50 ${p50b}->${p50a} p99 ${pb}->${pa};"
    awk -v a="$qa" -v b="$qb" 'BEGIN { exit !(a >= 0.9 * b) }' || ok=0
    if [ "$c" = "$gate_c" ]; then
      awk -v a="$qa" -v b="$qb" 'BEGIN { exit !(a >= 1.3 * b) }' || ok=0
      awk -v a="$p50a" -v b="$p50b" 'BEGIN { exit !(a <= 0.7 * b) }' || ok=0
      awk -v a="$pa" -v b="$pb" 'BEGIN { exit !(a <= 1.1 * b) }' || ok=0
    fi
  done
  cmp_status=$([ "$ok" -eq 1 ] && echo "ok" || echo "FAIL")
  cmp_detail=$detail
  check "conns=$gate_c: qps >= 1.3x, p50 <= 0.7x, p99 без регрессии (<= 1.1x)" \
    "$ok" "$detail"
fi

# --- результаты -------------------------------------------------------------
{
  echo "# Результаты: echo_server на POSIX (event loop)"
  echo
  echo "Сгенерировано: $(date '+%Y-%m-%d %H:%M:%S %z')${tag:+ (tag: $tag)}"
  echo
  echo "Компилятор: \`$("$cvn" version 2>/dev/null | head -1)\`"
  echo "Сборка сервера: \`$cvn build bench/echo_server/echo_server.conv --release --fiber-workers=$workers $extra_flags\`"
  echo "Клиент: \`gcc -O2 -o echo_client client.c -pthread\`"
  echo
  echo "| соединений | повторов | qps (медиана) | p50, µs | p99, µs |"
  echo "|---:|---:|---:|---:|---:|"
  for c in $conns_list; do
    printf '| %s | %s | %s | %s | %s |\n' "$c" "$repeats" "$(med "$c")" \
      "$(awk -F'\t' -v c="$c" 'NR > 1 && $1 == c { print $7 }' "$results_tsv" | median)" \
      "$(med99 "$c")"
  done
  echo
  echo "## Проверки"
  echo
  echo "- прогонов с errors>0 или ok!=1: $bad_runs;"
  echo "- прогонов с неверным числом сообщений: $bad_msgs;"
  echo "- прогонов без метрик: $bad_metrics;"
  echo "- сравнение с baseline: $cmp_status ($cmp_detail)."
  echo
  echo 'Сырые прогоны: `results_posix'"${suffix}"'.tsv`.'
} > "$results_md"

{
  echo "{"
  echo '  "tool": "echo_server",'
  echo '  "platform": "posix",'
  printf '  "tag": "%s",\n' "$tag"
  printf '  "workers": %s,\n' "$workers"
  printf '  "msgs_per_conn": %s,\n' "$msgs"
  printf '  "payload": %s,\n' "$payload"
  printf '  "repeats": %s,\n' "$repeats"
  echo '  "medians": ['
  n=0
  total=$(echo "$conns_list" | wc -w)
  for c in $conns_list; do
    n=$((n + 1))
    printf '    {"conns": %s, "qps": %s, "p50_us": %s, "p99_us": %s}%s\n' \
      "$c" "$(med "$c")" \
      "$(awk -F'\t' -v c="$c" 'NR > 1 && $1 == c { print $7 }' "$results_tsv" | median)" \
      "$(med99 "$c")" \
      "$([ "$n" -lt "$total" ] && echo , || echo)"
  done
  echo '  ],'
  printf '  "baseline_compare": "%s",\n' "$cmp_status"
  printf '  "ok": %s\n' "$([ "$fails" -eq 0 ] && echo true || echo false)"
  echo "}"
} > "$results_json"

echo
echo "results: $results_md"
echo "results: $results_json"
echo "results: $results_tsv"
if [ "$fails" -ne 0 ]; then
  echo "echo_server: есть провалившиеся проверки" >&2
  exit 1
fi
exit 0
