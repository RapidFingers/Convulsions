#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export BENCH_N="${BENCH_N:-20000}"
echo "== ucontext =="
i=1
while [ "$i" -le 3 ]; do
  ./build/fp0/fiber_park_uc
  i=$((i + 1))
done
echo "== asm =="
i=1
while [ "$i" -le 3 ]; do
  ./build/fp0/fiber_park_asm
  i=$((i + 1))
done
