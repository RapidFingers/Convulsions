#!/usr/bin/env python3
"""Миграция числовых кодов ошибок `fail[T](N)` на канонические имена `error.X`.

Этап 1 плана ERROR_HANDLE_PLAN.md: `fail` принимает только `ErrorCode`, поэтому
литеральные коды в исходниках заменяются именами (1 -> error.OutOfMemory, ...,
13 -> error.Panic). Комментарии `#`, строковые и символьные литералы не
трогаются; меняется только сам числовой литерал первого аргумента, весь
остальной текст (тип, отступы, хвостовой комментарий) сохраняется.

Режимы:
  --check   только найти (exit 1, если есть что мигрировать)
  --write   заменить найденные литералы

Пример:
  python tools/migrate_error_codes.py --check
  python tools/migrate_error_codes.py --write
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

ERROR_CODES = {
    1: "OutOfMemory",
    2: "NoAllocator",
    3: "Invalid",
    4: "BadAlignment",
    5: "Bounds",
    6: "Io",
    7: "Eof",
    8: "Cancelled",
    9: "Task",
    10: "Closed",
    11: "WouldBlock",
    12: "Timeout",
    13: "Panic",
}

DEFAULT_ROOTS = ["stdlib", "examples", "projects", "bench", "tests/fixtures"]

# Осознанный негатив: проверяет сам E-FAIL-CODE, поэтому остаётся числовым.
ALLOWED = {"tests/fixtures/err_fail_numeric.conv"}

# Каталоги, которые не являются исходниками.
SKIP_DIRS = {"build", "tmp", "nimcache", ".git"}


class Site:
    __slots__ = ("path", "line", "value", "start", "end", "type_text")

    def __init__(self, path: str, line: int, value: int, start: int, end: int,
                 type_text: str):
        self.path = path
        self.line = line
        self.value = value
        self.start = start
        self.end = end
        self.type_text = type_text


def _is_ident_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def _is_ident(text: str, idx: int) -> bool:
    return 0 <= idx < len(text) and _is_ident_char(text[idx])


def find_numeric_fail_args(text: str) -> list[tuple[int, int, int, str]]:
    """(start, end, value, type_text) числового литерала в первом аргументе `fail`.

    Скобки типа разбираются с учётом вложенности: fail[Option[WsFrame]](3).
    """
    result: list[tuple[int, int, int, str]] = []
    i, n = 0, len(text)
    in_str = False
    in_char = False
    in_comment = False
    while i < n:
        c = text[i]
        if in_comment:
            if c == "\n":
                in_comment = False
            i += 1
            continue
        if in_str or in_char:
            if c == "\\":
                i += 2
                continue
            if in_str and c == '"':
                in_str = False
            elif in_char and c == "'":
                in_char = False
            i += 1
            continue
        if c == "#":
            in_comment = True
            i += 1
            continue
        if c == '"':
            in_str = True
            i += 1
            continue
        if c == "'":
            in_char = True
            i += 1
            continue
        if (c == "f" and text.startswith("fail", i)
                and not _is_ident(text, i - 1) and not _is_ident(text, i + 4)):
            j = i + 4
            while j < n and text[j] in " \t":
                j += 1
            if j < n and text[j] == "[":
                type_start = j
                depth = 0
                while j < n:
                    if text[j] == "[":
                        depth += 1
                    elif text[j] == "]":
                        depth -= 1
                        if depth == 0:
                            j += 1
                            break
                    j += 1
                type_text = text[type_start:j]
                while j < n and text[j] in " \t":
                    j += 1
                if j < n and text[j] == "(":
                    j += 1
                    while j < n and text[j] in " \t\r\n":
                        j += 1
                    k = j
                    while k < n and text[k].isdigit():
                        k += 1
                    if k > j:
                        m = k
                        while m < n and text[m] in " \t\r\n":
                            m += 1
                        if m < n and text[m] in ",)":
                            result.append((j, k, int(text[j:k]), type_text))
                    i = k
                    continue
            i = j
            continue
        i += 1
    return result


def iter_conv_files(root: Path, roots: list[str], explicit: list[str] | None):
    if explicit:
        for rel in explicit:
            p = root / rel
            if p.is_file() and p.suffix == ".conv":
                yield p
        return
    for rel_root in roots:
        base = root / rel_root
        if not base.is_dir():
            continue
        for p in sorted(base.rglob("*.conv")):
            if any(part in SKIP_DIRS for part in p.parts):
                continue
            yield p


def rel_path(root: Path, path: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        return path.as_posix()


def collect(root: Path, roots: list[str], explicit: list[str] | None):
    sites: list[Site] = []
    allowed: list[Site] = []
    bad: list[Site] = []
    for path in iter_conv_files(root, roots, explicit):
        rel = rel_path(root, path)
        with path.open("r", encoding="utf-8", newline="") as fh:
            text = fh.read()
        for start, end, value, type_text in find_numeric_fail_args(text):
            line = text.count("\n", 0, start) + 1
            site = Site(rel, line, value, start, end, type_text)
            if value not in ERROR_CODES:
                bad.append(site)
            elif rel in ALLOWED:
                allowed.append(site)
            else:
                sites.append(site)
    return sites, allowed, bad


def apply_sites(path: Path, text: str, sites: list[Site]) -> str:
    for site in sorted(sites, key=lambda s: s.start, reverse=True):
        text = text[:site.start] + "error." + ERROR_CODES[site.value] + text[site.end:]
    return text


def main(argv: list[str]) -> int:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except Exception:
            pass
    ap = argparse.ArgumentParser(
        description="Миграция fail[T](N) на канонические error.X")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="только проверить (exit 1, если есть числовые коды)")
    mode.add_argument("--write", action="store_true",
                      help="заменить найденные числовые коды именами")
    ap.add_argument("--root", default=".", help="корень репозитория (по умолчанию .)")
    ap.add_argument("--paths", nargs="*", default=None,
                    help="явный список файлов вместо обхода корней")
    args = ap.parse_args(argv[1:])
    if not args.check and not args.write:
        ap.print_help()
        return 2

    root = Path(args.root).resolve()
    sites, allowed, bad = collect(root, DEFAULT_ROOTS, args.paths)

    if bad:
        print("ОШИБКА: код вне диапазона 1..13 (или не литерал):", file=sys.stderr)
        for s in bad:
            print(f"  {s.path}:{s.line}: fail{s.type_text}({s.value})",
                  file=sys.stderr)
        return 2

    for s in sites:
        print(f"{s.path}:{s.line}: fail{s.type_text}({s.value}) -> "
              f"error.{ERROR_CODES[s.value]}")
    for s in allowed:
        print(f"{s.path}:{s.line}: осознанный негатив, оставлен числовым")

    if args.write:
        by_file: dict[str, list[Site]] = {}
        for s in sites:
            by_file.setdefault(s.path, []).append(s)
        for rel, file_sites in by_file.items():
            path = root / rel
            with path.open("r", encoding="utf-8", newline="") as fh:
                text = fh.read()
            with path.open("w", encoding="utf-8", newline="") as fh:
                fh.write(apply_sites(path, text, file_sites))
        left, _, _ = collect(root, DEFAULT_ROOTS, args.paths)
        print(f"\nмигрировано: {len(sites)}; осталось: {len(left)}; "
              f"allowlist: {len(allowed)}")
        return 0 if not left else 1

    if sites:
        print(f"\nнайдено к миграции: {len(sites)} (allowlist: {len(allowed)})")
        return 1
    print(f"OK: числовых fail нет (allowlist: {len(allowed)})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
