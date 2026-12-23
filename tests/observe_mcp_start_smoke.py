#!/usr/bin/env python3
"""Smoke stage 1: cvn_start -> wait_artifact -> snapshot all -> memdiff ->
analyze -> artifact -> cvn_stop -> run-result, целиком через MCP."""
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
OUT = ROOT / "build" / "obs-mcp-start-smoke"


def fail(msg):
    raise RuntimeError(msg)


class Server:
    def __init__(self, env):
        self.p = subprocess.Popen(
            [sys.executable, str(MCP)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, encoding="utf-8", env=env,
        )
        self.next_id = 1
        self.call("initialize", {})
        self.p.stdin.write(json.dumps(
            {"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()

    def call(self, method, params):
        rid = self.next_id
        self.next_id += 1
        req = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params}
        self.p.stdin.write(json.dumps(req) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            err = self.p.stderr.read() if self.p.stderr else ""
            fail("MCP server closed the stream: " + err[:400])
        obj = json.loads(line)
        if "error" in obj:
            fail("MCP error: " + json.dumps(obj["error"], ensure_ascii=False))
        return obj["result"]

    def tool(self, name, args):
        res = self.call("tools/call", {"name": name, "arguments": args})
        text = (res.get("content") or [{}])[0].get("text", "")
        return res, text

    def close(self):
        try:
            self.p.stdin.close()
        except Exception:
            pass
        try:
            self.p.wait(timeout=5)
        except Exception:
            self.p.kill()


def main():
    if not CVN.exists():
        fail("compiler missing: " + str(CVN))
    shutil.rmtree(OUT, ignore_errors=True)
    OUT.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["CVN_BIN"] = str(CVN)
    env["PYTHONUTF8"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    srv = Server(env)
    pid = None
    try:
        entry = str(ROOT / "bench" / "echo_server" / "echo_server.conv")
        res, text = srv.tool("cvn_start", {
            "entry": entry, "reportDir": str(OUT), "timeoutMs": 180000,
        })
        if res.get("isError"):
            fail("cvn_start failed: " + text[:400])
        desc = json.loads(text)
        if desc.get("schema") != "cvn-run-1":
            fail("cvn_start: unexpected schema %r" % desc.get("schema"))
        pid = int(desc["pid"])
        if not pathlib.Path(desc["artifactDir"]).exists():
            fail("cvn_start: artifactDir missing")

        res, text = srv.tool("cvn_wait_artifact", {
            "dir": str(OUT), "pattern": "cvn-pid.txt", "timeoutMs": 10000,
        })
        if res.get("isError"):
            fail("wait cvn-pid.txt failed: " + text[:400])
        time.sleep(0.4)

        res, text = srv.tool("cvn_snapshot", {
            "pid": pid, "kind": "all", "label": "load",
            "reportDir": str(OUT),
        })
        if res.get("isError"):
            fail("snapshot all failed: " + text[:400])
        man = json.loads(text)
        if man.get("schema") != "cvn-snapshot-1":
            fail("snapshot all: unexpected schema %r" % man.get("schema"))
        files = man.get("files") or {}
        for kind in ("mem", "prof", "sample", "stats"):
            if kind not in files:
                fail("snapshot all: missing " + kind)
        if man.get("missing"):
            fail("snapshot all: missing kinds %r" % man.get("missing"))

        res, text = srv.tool("cvn_artifact", {
            "dir": str(OUT), "name": files["mem"], "schema": "cvn-mem-1",
        })
        if res.get("isError"):
            fail("cvn_artifact mem failed: " + text[:400])
        if json.loads(text).get("schema") != "cvn-mem-1":
            fail("cvn_artifact: schema mismatch")

        res, text = srv.tool("cvn_artifact", {
            "dir": str(OUT), "schema": "cvn-prof-1",
        })
        if res.get("isError"):
            fail("cvn_artifact by schema failed: " + text[:400])

        res, text = srv.tool("cvn_snapshot", {
            "pid": pid, "kind": "mem", "label": "load2",
            "reportDir": str(OUT),
        })
        if res.get("isError"):
            fail("snapshot mem load2 failed: " + text[:400])

        res, text = srv.tool("cvn_memdiff", {
            "a": str(OUT / files["mem"]),
            "b": str(OUT / "cvn-mem-1.load2.json"),
            "top": 5,
        })
        if res.get("isError"):
            fail("cvn_memdiff failed: " + text[:400])
        if json.loads(text).get("schema") != "cvn-mem-diff-1":
            fail("cvn_memdiff: unexpected schema")

        res, text = srv.tool("cvn_analyze", {"dir": str(OUT)})
        if res.get("isError"):
            fail("cvn_analyze failed: " + text[:400])
        if json.loads(text).get("schema") != "cvn-analysis-1":
            fail("cvn_analyze: unexpected schema")

        res, text = srv.tool("cvn_stop", {"pid": pid, "gracefulMs": 1000})
        if res.get("isError"):
            fail("cvn_stop failed: " + text[:400])
        stop_doc = json.loads(text)
        if stop_doc.get("schema") != "cvn-stop-1" or not stop_doc.get("stopped"):
            fail("cvn_stop: process still alive")
        pid = None

        res, text = srv.tool("cvn_wait_artifact", {
            "dir": str(OUT), "pattern": "cvn-run-result.json", "timeoutMs": 8000,
        })
        if res.get("isError"):
            fail("cvn-run-result.json not written: " + text[:400])
        res, text = srv.tool("cvn_artifact", {
            "dir": str(OUT), "name": "cvn-run-result.json",
            "schema": "cvn-run-result-1",
        })
        if res.get("isError"):
            fail("cvn-run-result read failed: " + text[:400])
        rr = json.loads(text)
        if "exitCode" not in rr:
            fail("cvn-run-result: no exitCode")
        print("observe-mcp-start-smoke: ok (cvn_start -> pid file -> snapshot all"
              " -> artifact -> memdiff -> analyze -> cvn_stop -> run-result)")
        return 0
    finally:
        if pid is not None:
            try:
                if os.name == "nt":
                    subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"],
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
                else:
                    os.kill(pid, 9)
            except Exception:
                pass
        srv.close()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print("observe-mcp-start-smoke: FAIL: " + str(exc), file=sys.stderr)
        sys.exit(1)
