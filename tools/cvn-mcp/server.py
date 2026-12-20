#!/usr/bin/env python3
"""Минимальный MCP-сервер для cvn.

Транспорт: JSON-RPC 2.0, по одному сообщению в строке stdin/stdout.
Методы: initialize, notifications/initialized, ping, tools/list, tools/call.
Инструменты — тонкие обёртки над CLI cvn и возвращают его stdout (JSON
фиксированной схемы) как текстовое содержимое result.content.
"""
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CVN = os.environ.get("CVN_BIN") or str(
    ROOT / "bin" / ("cvn.exe" if os.name == "nt" else "cvn")
)


def run_cvn(args):
    try:
        p = subprocess.run(
            [CVN] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=600,
        )
        return (
            p.returncode,
            p.stdout.decode("utf-8", errors="replace"),
            p.stderr.decode("utf-8", errors="replace"),
        )
    except Exception as e:  # noqa: BLE001
        return 1, "", str(e)


def tool_result(code, stdout, stderr):
    text = stdout.strip() or stderr.strip()
    return {
        "content": [{"type": "text", "text": text}],
        "isError": code != 0,
    }


def cli_args(name, a):
    a = a or {}
    if name == "cvn_check":
        args = ["check", a["entry"], "--diagnostics=json"]
        args.extend(a.get("flags") or [])
        return args
    if name == "cvn_build":
        args = ["build", a["entry"], "--diagnostics=json"]
        if a.get("out"):
            args.extend(["-o", a["out"]])
        args.extend(a.get("flags") or [])
        return args
    if name == "cvn_run_observe":
        args = ["run", a["entry"], "--observe"]
        if a.get("mem"):
            args.append("--mem=" + str(a["mem"]))
        if a.get("profile"):
            args.append("--profile")
        if a.get("analyze"):
            args.append("--analyze")
        return args
    if name == "cvn_snapshot":
        args = ["snapshot", str(a["pid"]), a["kind"]]
        if a.get("label"):
            args.append("--label=" + str(a["label"]))
        if a.get("reportDir"):
            args.append("--report-dir=" + str(a["reportDir"]))
        if a.get("reset"):
            args.append("--reset")
        return args
    if name == "cvn_memdiff":
        return ["memdiff", a["a"], a["b"], "--top=" + str(a.get("top", 10))]
    if name == "cvn_analyze":
        return ["analyze", a["dir"]]
    if name == "cvn_bench":
        args = ["bench", a["dir"]]
        args.extend(a.get("flags") or [])
        return args
    if name == "cvn_explain":
        return ["explain", a["code"]]
    return None


TOOLS = [
    {
        "name": "cvn_check",
        "description": "Проверить код Convulsions (cvn check --diagnostics=json); возвращает cvn-diag-1.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entry": {"type": "string"},
                "flags": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["entry"],
        },
    },
    {
        "name": "cvn_build",
        "description": "Собрать программу Convulsions (cvn build); возвращает cvn-diag-1.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entry": {"type": "string"},
                "out": {"type": "string"},
                "flags": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["entry"],
        },
    },
    {
        "name": "cvn_run_observe",
        "description": "Запустить программу с контуром наблюдения (cvn run --observe).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entry": {"type": "string"},
                "mem": {"type": "string"},
                "profile": {"type": "boolean"},
                "analyze": {"type": "boolean"},
            },
            "required": ["entry"],
        },
    },
    {
        "name": "cvn_snapshot",
        "description": "Снять снимок работающего процесса (mem|prof|sample|stats).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "pid": {"type": ["string", "number"]},
                "kind": {"type": "string"},
                "label": {"type": "string"},
                "reportDir": {"type": "string"},
                "reset": {"type": "boolean"},
            },
            "required": ["pid", "kind"],
        },
    },
    {
        "name": "cvn_memdiff",
        "description": "Сравнить два снимка памяти и вернуть cvn-mem-diff-1.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "a": {"type": "string"},
                "b": {"type": "string"},
                "top": {"type": "number"},
            },
            "required": ["a", "b"],
        },
    },
    {
        "name": "cvn_analyze",
        "description": "Свести артефакты каталога в cvn-analysis-1.",
        "inputSchema": {
            "type": "object",
            "properties": {"dir": {"type": "string"}},
            "required": ["dir"],
        },
    },
    {
        "name": "cvn_bench",
        "description": "Запустить бенчмарк (cvn bench).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string"},
                "flags": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["dir"],
        },
    },
    {
        "name": "cvn_explain",
        "description": "Расшифровать код диагностики (cvn explain).",
        "inputSchema": {
            "type": "object",
            "properties": {"code": {"type": "string"}},
            "required": ["code"],
        },
    },
]


def handle(req):
    rid = req.get("id")
    method = req.get("method")
    params = req.get("params") or {}
    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "cvn-mcp", "version": "0.1.0"},
            },
        }
    if method == "notifications/initialized":
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        name = params.get("name")
        known = {t["name"] for t in TOOLS}
        if name not in known:
            return {
                "jsonrpc": "2.0",
                "id": rid,
                "error": {"code": -32601, "message": "unknown tool: " + str(name)},
            }
        args = cli_args(name, params.get("arguments") or {})
        code, out, err = run_cvn(args)
        return {"jsonrpc": "2.0", "id": rid, "result": tool_result(code, out, err)}
    if rid is None:
        return None
    return {
        "jsonrpc": "2.0",
        "id": rid,
        "error": {"code": -32601, "message": "method not found: " + str(method)},
    }


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            resp = {
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": "parse error"},
            }
        else:
            resp = handle(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
