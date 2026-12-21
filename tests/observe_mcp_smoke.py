#!/usr/bin/env python3
"""Smoke test for the full MCP observe cycle on a debug echo_server."""
import json
import os
import pathlib
import shutil
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
CVN = ROOT / "bin" / ("cvn.exe" if os.name == "nt" else "cvn")
MCP = ROOT / "tools" / "cvn-mcp" / "server.py"


def fail(msg):
    raise RuntimeError(msg)


def main():
    if not CVN.exists():
        fail("compiler missing: " + str(CVN))
    echo_exe = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "observe_mcp_echo.exe"
    if len(sys.argv) <= 1 or not echo_exe.exists():
        subprocess.run(
            [str(CVN), "build", str(ROOT / "bench" / "echo_server" / "echo_server.conv"),
             "--debug", "-o", str(echo_exe), "--quiet", "--no-cache"],
            check=True,
        )
    out = ROOT / "build" / "obs-mcp-smoke"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["CVN_SNAPSHOT_ENABLE"] = "1"
    env["CVN_PROF"] = "1"
    env["CVN_REPORT_DIR"] = str(out)
    srv = subprocess.Popen([str(echo_exe)], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, env=env)
    try:
        pidfile = out / "cvn-pid.txt"
        deadline = time.time() + 8.0
        while not pidfile.exists():
            if srv.poll() is not None:
                fail("echo_server exited before cvn-pid.txt")
            if time.time() > deadline:
                fail("echo_server pid file timeout")
            time.sleep(0.05)
        pid = pidfile.read_text(encoding="utf-8").strip()
        time.sleep(0.4)
        menv = os.environ.copy()
        menv["CVN_BIN"] = str(CVN)
        menv["PYTHONUTF8"] = "1"
        menv["PYTHONIOENCODING"] = "utf-8"
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
             "params": {"name": "cvn_snapshot",
                        "arguments": {"pid": pid, "kind": "mem", "label": "m0", "reportDir": str(out)}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "cvn_snapshot",
                        "arguments": {"pid": pid, "kind": "mem", "label": "m1", "reportDir": str(out)}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
             "params": {"name": "cvn_memdiff",
                        "arguments": {"a": str(out / "cvn-mem-1.m0.json"),
                                      "b": str(out / "cvn-mem-1.m1.json"), "top": 5}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
             "params": {"name": "cvn_snapshot",
                        "arguments": {"pid": pid, "kind": "prof", "label": "P0", "reportDir": str(out)}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call",
             "params": {"name": "cvn_snapshot",
                        "arguments": {"pid": pid, "kind": "prof", "label": "P1", "reportDir": str(out), "reset": True}}},
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call",
             "params": {"name": "cvn_analyze", "arguments": {"dir": str(out)}}},
        ]
        p = subprocess.run(
            [sys.executable, str(MCP)],
            input="\n".join(json.dumps(r) for r in reqs) + "\n",
            text=True, encoding="utf-8", capture_output=True, env=menv, timeout=120,
        )
        if p.returncode != 0:
            fail("MCP server exited with code %d: %s" % (p.returncode, p.stderr[:300]))
        responses = {}
        for line in p.stdout.splitlines():
            if not line.strip():
                continue
            obj = json.loads(line)
            if obj.get("id") in (2, 3, 4, 5, 6, 7):
                responses[obj["id"]] = obj
        for rid in (2, 3, 4, 5, 6, 7):
            if rid not in responses:
                fail("MCP response missing: %d" % rid)
            result = responses[rid].get("result", {})
            if result.get("isError"):
                text = result.get("content", [{}])[0].get("text", "")
                fail("MCP tool id=%d failed: %s" % (rid, text[:300]))

        def tool_json(rid):
            text = responses[rid]["result"]["content"][0]["text"]
            return json.loads(text)

        for rid, label in ((2, "m0"), (3, "m1")):
            doc = tool_json(rid)
            if doc.get("schema") != "cvn-mem-1" or doc.get("label") != label:
                fail("unexpected mem snapshot for %s" % label)
            if doc.get("consistent") is not True:
                fail("live mem snapshot %s is not consistent (stop-the-world barrier)" % label)
        diff = tool_json(4)
        if diff.get("schema") != "cvn-mem-diff-1":
            fail("unexpected memdiff schema: %s" % diff.get("schema"))
        p0 = tool_json(5)
        p1 = tool_json(6)
        for doc, label in ((p0, "P0"), (p1, "P1")):
            if doc.get("schema") != "cvn-prof-1" or doc.get("label") != label:
                fail("unexpected prof snapshot for %s" % label)
        if not p0.get("procs"):
            fail("MCP prof P0 has no procs")
        analysis = tool_json(7)
        if analysis.get("schema") != "cvn-analysis-1":
            fail("unexpected analysis schema: %s" % analysis.get("schema"))
        artifacts = analysis.get("artifacts", [])
        for required in ("cvn-mem-1.m0.json", "cvn-mem-1.m1.json",
                         "cvn-prof-1.P0.json", "cvn-prof-1.P1.json"):
            if required not in artifacts:
                fail("analysis missing artifact: " + required)
        print("observe-mcp-smoke: ok (mem m0/m1, memdiff, prof P0/P1 reset, analyze)")
        return 0
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=3)
        except Exception:
            srv.kill()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print("observe-mcp-smoke: FAIL: " + str(exc), file=sys.stderr)
        sys.exit(1)
