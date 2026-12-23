#!/usr/bin/env python3
"""Минимальный MCP-сервер для cvn.

Транспорт: JSON-RPC 2.0, по одному сообщению в строке stdin/stdout.
Методы: initialize, notifications/initialized, ping, tools/list, tools/call.
Инструменты — тонкие обёртки над CLI cvn и возвращают его stdout (JSON
фиксированной схемы) как текстовое содержимое result.content.
"""
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CVN = os.environ.get("CVN_BIN") or str(
    ROOT / "bin" / ("cvn.exe" if os.name == "nt" else "cvn")
)


def run_cvn(args, timeout=600):
    try:
        p = subprocess.run(
            [CVN] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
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


def error_result(message):
    return {
        "content": [{"type": "text", "text": str(message)}],
        "isError": True,
    }


def ok_json(doc):
    return {
        "content": [{"type": "text", "text": json.dumps(doc, ensure_ascii=False)}],
        "isError": False,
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
        args = ["explain", a["code"]]
        if a.get("json"):
            args.append("--json")
        return args
    return None


# ------------------------------------------------------- stage 1: run control ---


def pid_alive(pid):
    pid = int(pid)
    if pid <= 0:
        return False
    if os.name == "nt":
        import ctypes

        k32 = ctypes.windll.kernel32
        h = k32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            return False
        code = ctypes.c_ulong(0)
        ok = k32.GetExitCodeProcess(h, ctypes.byref(code))
        k32.CloseHandle(h)
        return bool(ok) and code.value == 259  # STILL_ACTIVE
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        stat = Path("/proc/%d/stat" % pid).read_text()
        rp = stat.rfind(")")
        if rp >= 0 and rp + 2 < len(stat) and stat[rp + 2] == "Z":
            return False
    except OSError:
        pass
    return True


def make_run_dir():
    base = Path.cwd() / "build"
    stamp = time.strftime("%Y%m%d-%H%M%S")
    n = 0
    while True:
        name = "run-" + stamp + (("-%d" % n) if n else "")
        d = (base / name).resolve()
        if not d.exists():
            d.mkdir(parents=True, exist_ok=True)
            return str(d)
        n += 1


def tool_start(a):
    entry = a["entry"]
    report_dir = str(Path(a["reportDir"]).resolve()) if a.get("reportDir") else make_run_dir()
    Path(report_dir).mkdir(parents=True, exist_ok=True)
    desc_path = str(Path(report_dir) / "cvn-run-1.json")
    args = ["run", entry, "--observe", "--json", "--quiet"]
    timeout = max(1.0, float(a.get("timeoutMs", 600000)) / 1000.0)
    prog_args = [str(x) for x in (a.get("args") or [])]
    if prog_args:
        args.append("--")
        args.extend(prog_args)
    args.extend(["--report-dir=" + report_dir, "--json-out=" + desc_path])
    env = os.environ.copy()
    for k, v in (a.get("env") or {}).items():
        k = str(k)
        if not k.startswith("CVN_"):
            return error_result("cvn_start: env допускает только переменные CVN_*: " + k)
        env[k] = str(v)
    out_path = Path(report_dir) / "stdout.log"
    err_path = Path(report_dir) / "stderr.log"
    with open(out_path, "ab") as out_f, open(err_path, "ab") as err_f:
        try:
            p = subprocess.run(
                [CVN] + args,
                stdout=out_f,
                stderr=err_f,
                env=env,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired:
            return error_result("cvn_start: таймаут сборки/запуска")
        except Exception as e:  # noqa: BLE001
            return error_result("cvn_start: " + str(e))
    if p.returncode != 0:
        err = ""
        try:
            err = err_path.read_text(encoding="utf-8", errors="replace")[-1200:]
        except OSError:
            pass
        return error_result(err.strip() or ("cvn_start: cvn exited %d" % p.returncode))
    try:
        text = Path(desc_path).read_text(encoding="utf-8")
    except OSError as e:
        return error_result("cvn_start: дескриптор не создан: " + str(e))
    return {"content": [{"type": "text", "text": text.strip()}], "isError": False}


def tool_stop(a):
    pid = int(a["pid"])
    graceful_ms = max(0, int(a.get("gracefulMs", 2000)))
    forced = False
    if os.name == "nt":
        subprocess.run(
            ["taskkill", "/PID", str(pid), "/T"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    else:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.time() + graceful_ms / 1000.0
    while time.time() < deadline and pid_alive(pid):
        time.sleep(0.05)
    if pid_alive(pid):
        forced = True
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/PID", str(pid), "/T", "/F"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
        else:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        deadline = time.time() + 2.0
        while time.time() < deadline and pid_alive(pid):
            time.sleep(0.05)
    return ok_json({
        "schema": "cvn-stop-1",
        "pid": pid,
        "stopped": not pid_alive(pid),
        "forced": forced,
    })


def tool_artifact(a):
    d = Path(a["dir"])
    name = a.get("name")
    schema = a.get("schema")
    path = None
    if name:
        path = d / name
        if not path.exists():
            return error_result("cvn_artifact: файл не найден: " + str(path))
    else:
        try:
            candidates = sorted(d.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
        except OSError as e:
            return error_result("cvn_artifact: каталог недоступен: " + str(e))
        for c in candidates:
            if not schema:
                path = c
                break
            try:
                doc = json.loads(c.read_text(encoding="utf-8"))
            except Exception:  # noqa: BLE001
                continue
            if isinstance(doc, dict) and doc.get("schema") == schema:
                path = c
                break
        if path is None:
            return error_result("cvn_artifact: артефакт не найден (schema=%s)" % schema)
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as e:
        return error_result("cvn_artifact: " + str(e))
    if schema:
        try:
            doc = json.loads(text)
        except Exception as e:  # noqa: BLE001
            return error_result("cvn_artifact: невалидный JSON: " + str(e))
        if not isinstance(doc, dict) or doc.get("schema") != schema:
            return error_result(
                "cvn_artifact: схема %r не совпадает с %r" % (
                    doc.get("schema") if isinstance(doc, dict) else None, schema)
            )
    return {"content": [{"type": "text", "text": text.strip()}], "isError": False}


def tool_wait_artifact(a):
    d = Path(a["dir"])
    pattern = a["pattern"]
    timeout_ms = int(a.get("timeoutMs", 10000))
    deadline = time.time() + timeout_ms / 1000.0
    while True:
        try:
            matches = sorted(d.glob(pattern), key=lambda p: p.stat().st_mtime)
        except OSError:
            matches = []
        if matches:
            m = matches[-1]
            return ok_json({
                "schema": "cvn-wait-1",
                "found": True,
                "file": str(m),
                "name": m.name,
            })
        if time.time() >= deadline:
            return error_result(
                "cvn_wait_artifact: %s не появился за %d мс в %s" % (
                    pattern, timeout_ms, d)
            )
        time.sleep(0.05)


def tool_run_simple(a):
    entry = a["entry"]
    args = ["run", entry, "--quiet"]
    prog_args = [str(x) for x in (a.get("args") or [])]
    if prog_args:
        args.append("--")
        args.extend(prog_args)
    timeout = max(1.0, float(a.get("timeoutMs", 600000)) / 1000.0)
    try:
        p = subprocess.run(
            [CVN] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return error_result("cvn_run_simple: таймаут")
    except Exception as e:  # noqa: BLE001
        return error_result("cvn_run_simple: " + str(e))
    return ok_json({
        "schema": "cvn-run-result-1",
        "exitCode": p.returncode,
        "stdout": p.stdout.decode("utf-8", errors="replace"),
        "stderr": p.stderr.decode("utf-8", errors="replace"),
    })


def tool_snapshot_all(a):
    args = cli_args("cvn_snapshot", a)
    if args is None:
        return error_result("cvn_snapshot: нет аргументов")
    return None


CUSTOM_TOOLS = {
    "cvn_start": tool_start,
    "cvn_stop": tool_stop,
    "cvn_artifact": tool_artifact,
    "cvn_wait_artifact": tool_wait_artifact,
    "cvn_run_simple": tool_run_simple,
}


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
        "description": "Запустить программу с контуром наблюдения (cvn run --observe); блокирует до завершения.",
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
        "name": "cvn_start",
        "description": "Неблокирующий запуск под наблюдением (cvn run --observe --json); возвращает дескриптор cvn-run-1 с pid, artifactDir и cmdFile.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entry": {"type": "string"},
                "args": {"type": "array", "items": {"type": "string"}},
                "env": {"type": "object", "additionalProperties": {"type": "string"}},
                "reportDir": {"type": "string"},
                "timeoutMs": {"type": "number"},
            },
            "required": ["entry"],
        },
    },
    {
        "name": "cvn_stop",
        "description": "Остановить процесс, запущенный cvn_start: вежливо, затем принудительно (taskkill/SIGKILL).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "pid": {"type": ["string", "number"]},
                "gracefulMs": {"type": "number"},
            },
            "required": ["pid"],
        },
    },
    {
        "name": "cvn_artifact",
        "description": "Прочитать артефакт из каталога запуска по имени или схеме с проверкой схемы.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string"},
                "name": {"type": "string"},
                "schema": {"type": "string"},
            },
            "required": ["dir"],
        },
    },
    {
        "name": "cvn_wait_artifact",
        "description": "Дождаться появления файла по маске в каталоге запуска.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string"},
                "pattern": {"type": "string"},
                "timeoutMs": {"type": "number"},
            },
            "required": ["dir", "pattern"],
        },
    },
    {
        "name": "cvn_run_simple",
        "description": "Короткий запуск программы до завершения (cvn run) с кодом выхода, stdout и stderr.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entry": {"type": "string"},
                "args": {"type": "array", "items": {"type": "string"}},
                "timeoutMs": {"type": "number"},
            },
            "required": ["entry"],
        },
    },
    {
        "name": "cvn_snapshot",
        "description": "Снять снимок работающего процесса (mem|prof|sample|stats|all); all возвращает манифест cvn-snapshot-1.",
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
        "description": "Расшифровать код диагностики (cvn explain [--json]).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {"type": "string"},
                "json": {"type": "boolean"},
            },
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
                "serverInfo": {"name": "cvn-mcp", "version": "0.2.0"},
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
        a = params.get("arguments") or {}
        if name in CUSTOM_TOOLS:
            try:
                res = CUSTOM_TOOLS[name](a)
            except Exception as e:  # noqa: BLE001
                res = error_result(str(e))
            return {"jsonrpc": "2.0", "id": rid, "result": res}
        args = cli_args(name, a)
        timeout = max(1.0, float(a.get("timeoutMs", 600000)) / 1000.0)
        code, out, err = run_cvn(args, timeout=timeout)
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
