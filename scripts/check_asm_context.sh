#!/bin/sh
# Проверка: asm-переключатель контекста не делает syscall и не вызывает
# swapcontext. Использование: sh scripts/check_asm_context.sh [binary]
set -eu
bin=${1:-build/fp0/fiber_park_asm}
dis=$(mktemp)
trap 'rm -f "$dis"' EXIT
objdump -d --disassemble=cvn_asm_switch "$bin" > "$dis"
if ! grep -q 'cvn_asm_switch' "$dis"; then
  echo "asm-check: символ cvn_asm_switch не найден в $bin" >&2
  exit 1
fi
if grep -q 'syscall' "$dis"; then
  echo "asm-check: в cvn_asm_switch найден syscall" >&2
  grep 'syscall' "$dis" >&2
  exit 1
fi
if grep -q 'swapcontext' "$dis"; then
  echo "asm-check: в cvn_asm_switch найден swapcontext" >&2
  exit 1
fi
echo "asm-check: cvn_asm_switch без syscall и swapcontext — ok"
