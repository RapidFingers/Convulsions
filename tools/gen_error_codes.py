#!/usr/bin/env python3
"""Генератор реестра кодов диагностик компилятора `docs/error-codes.json`.

Сканирует строковые литералы `"E-..."` и `"W-..."` в `src/cvnc/*.nim`
(и `src/cvn.nim`, если он есть), собирает для каждого кода число вхождений и
сайты `basename.nim:line`, а описания берёт из таблицы раздела «11. Частые
ошибки компилятора» файла `docs/ERRORS.md`. Коды без строки в таблице и все
W-коды получают пустое описание.

Режимы:
  --write   (по умолчанию) перезаписать docs/error-codes.json
  --check   ничего не писать; exit 0, если файл совпадает со свежим
            результатом, иначе exit 1 с пояснением в stderr

Пример:
  python tools/gen_error_codes.py
  python tools/gen_error_codes.py --check
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

SCHEMA = "cvn-error-codes-1"
CODE_RE = re.compile(r"^(?:E|W)-[A-Z0-9-]+$")
ROW_CODE_RE = re.compile(r"^[EW]-[A-Z0-9-]+(?:/[EW]-[A-Z0-9-]+)*")
OUTPUT_REL = "docs/error-codes.json"
ERRORS_MD_REL = "docs/ERRORS.md"
SECTION_HEADING_RE = re.compile(r"^##\s*11\.")


def iter_code_sites(text: str) -> list[tuple[str, int]]:
    """(code, line) для каждого строкового литерала-кода в тексте Nim.

    Комментарии `#`, блочные комментарии `#[ ]#` и тройные кавычки
    пропускаются; обычные строки читаются с учётом `\\`-экранирования.
    """
    found: list[tuple[str, int]] = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "#":
            if i + 1 < n and text[i + 1] == "[":
                depth = 1
                i += 2
                while i < n and depth:
                    if text.startswith("#[", i):
                        depth += 1
                        i += 2
                    elif text.startswith("]#", i):
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                continue
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == "'" or text[j] == "\n":
                    break
                j += 1
            i = j + 1
            continue
        if c == '"':
            if text.startswith('"""', i):
                end = text.find('"""', i + 3)
                i = n if end < 0 else end + 3
                continue
            j = i + 1
            chars: list[str] = []
            while j < n:
                ch = text[j]
                if ch == "\\":
                    j += 2
                    continue
                if ch == '"':
                    break
                chars.append(ch)
                j += 1
            content = "".join(chars)
            if CODE_RE.match(content):
                line = text.count("\n", 0, i) + 1
                found.append((content, line))
            i = j + 1
            continue
        i += 1
    return found


def clean_cell(text: str) -> str:
    """Убрать markdown-бэктики и схлопнуть лишние пробелы."""
    text = text.replace("`", "")
    text = text.replace("\\|", "|")
    return re.sub(r"\s+", " ", text).strip()


def split_table_row(line: str) -> list[str]:
    """Разделить строку markdown-таблицы на ячейки с учётом `\\|`."""
    body = line.strip()
    if body.startswith("|"):
        body = body[1:]
    if body.endswith("|") and not body.endswith("\\|"):
        body = body[:-1]
    cells: list[str] = []
    buf: list[str] = []
    i = 0
    while i < len(body):
        if body[i] == "\\" and i + 1 < len(body) and body[i + 1] == "|":
            buf.append("|")
            i += 2
            continue
        if body[i] == "|":
            cells.append("".join(buf))
            buf = []
            i += 1
            continue
        buf.append(body[i])
        i += 1
    cells.append("".join(buf))
    return cells


def parse_error_descriptions(errors_md: Path) -> dict[str, str]:
    """Описания E-кодов из таблицы раздела 11 docs/ERRORS.md."""
    descriptions: dict[str, str] = {}
    if not errors_md.is_file():
        return descriptions
    with errors_md.open("r", encoding="utf-8", newline="") as fh:
        lines = fh.read().splitlines()
    in_section = False
    for line in lines:
        if line.startswith("## "):
            if in_section:
                break
            in_section = bool(SECTION_HEADING_RE.match(line))
            continue
        if not in_section or not line.lstrip().startswith("|"):
            continue
        cells = split_table_row(line)
        if len(cells) < 2:
            continue
        first = clean_cell(cells[0])
        if not ROW_CODE_RE.match(first):
            continue
        if all(ch in "-: " for ch in first):
            continue
        code_list = ROW_CODE_RE.match(first).group(0).split("/")
        cause = clean_cell(cells[1]) if len(cells) > 1 else ""
        action = clean_cell(cells[2]) if len(cells) > 2 else ""
        if cause and action:
            desc = cause + "; " + action
        elif cause or action:
            desc = cause or action
        else:
            desc = first
        for code in code_list:
            if code.startswith("E-") and code not in descriptions and desc:
                descriptions[code] = desc
    return descriptions


def iter_source_files(root: Path) -> list[Path]:
    files: list[Path] = []
    cvnc = root / "src" / "cvnc"
    if cvnc.is_dir():
        files.extend(sorted(p for p in cvnc.glob("*.nim") if p.is_file()))
    entry = root / "src" / "cvn.nim"
    if entry.is_file():
        files.append(entry)
    return files


def collect_codes(root: Path) -> dict[str, list[str]]:
    """code -> отсортированный список сайтов basename.nim:line."""
    sites: dict[str, list[str]] = {}
    for path in iter_source_files(root):
        with path.open("r", encoding="utf-8", newline="") as fh:
            text = fh.read()
        for code, line in iter_code_sites(text):
            sites.setdefault(code, []).append(f"{path.name}:{line}")
    for code in sites:
        sites[code].sort()
    return sites


def build_registry(root: Path) -> dict:
    sites = collect_codes(root)
    descriptions = parse_error_descriptions(root / ERRORS_MD_REL)
    codes = []
    for code in sorted(sites):
        kind = "error" if code.startswith("E-") else "warning"
        description = ""
        if kind == "error":
            description = descriptions.get(code, "")
        code_sites = sites[code]
        codes.append({
            "code": code,
            "kind": kind,
            "count": len(code_sites),
            "sites": code_sites,
            "description": description,
        })
    return {"schema": SCHEMA, "codes": codes}


def render(registry: dict) -> str:
    return json.dumps(registry, ensure_ascii=False, indent=2) + "\n"


def normalize(text: str) -> str:
    if text.startswith("\ufeff"):
        text = text[1:]
    return text.replace("\r\n", "\n").replace("\r", "\n")


def main(argv: list[str]) -> int:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except Exception:
            pass
    ap = argparse.ArgumentParser(
        description="Генератор реестра кодов диагностик docs/error-codes.json")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true",
                      help="перезаписать docs/error-codes.json (по умолчанию)")
    mode.add_argument("--check", action="store_true",
                      help="проверить, что docs/error-codes.json актуален")
    args = ap.parse_args(argv[1:])

    root = Path(__file__).resolve().parent.parent
    out_path = root / OUTPUT_REL
    registry = build_registry(root)
    fresh = render(registry)

    if args.check:
        if not out_path.is_file():
            print(f"ОШИБКА: файл не найден: {OUTPUT_REL}", file=sys.stderr)
            return 1
        with out_path.open("r", encoding="utf-8", newline="") as fh:
            existing = normalize(fh.read())
        fresh_norm = normalize(fresh)
        if existing == fresh_norm:
            print(f"OK: {OUTPUT_REL} актуален "
                  f"(кодов: {len(registry['codes'])})")
            return 0
        old_lines = existing.split("\n")
        new_lines = fresh_norm.split("\n")
        line_no = 1
        while (line_no <= len(old_lines) and line_no <= len(new_lines)
               and old_lines[line_no - 1] == new_lines[line_no - 1]):
            line_no += 1
        print(f"ОШИБКА: {OUTPUT_REL} устарел — перегенерируйте "
              f"`python tools/gen_error_codes.py` "
              f"(первое расхождение: строка {line_no}; "
              f"строк сейчас {len(old_lines)}, ожидается {len(new_lines)})",
              file=sys.stderr)
        return 1

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w", encoding="utf-8", newline="") as fh:
        fh.write(fresh)
    codes = registry["codes"]
    errors = sum(1 for c in codes if c["kind"] == "error")
    warnings = sum(1 for c in codes if c["kind"] == "warning")
    described = sum(1 for c in codes if c["description"])
    print(f"записано {OUTPUT_REL}: E-{errors}, W-{warnings}, "
          f"с описанием: {described}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
