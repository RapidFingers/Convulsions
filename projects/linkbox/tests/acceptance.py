#!/usr/bin/env python3
"""Приёмка LinkBox: MVP (ТЗ §1–6) + бонусные уровни §8.

Скрипт использует только stdlib (Python 3.7+) и запускает собранный бинарник
LinkBox на свободном порту с временным каталогом данных.

    python tests/acceptance.py --bin build/linkbox
    python tests/acceptance.py --bin build/linkbox --load

Проверки: HTTP API, валидация, TTL, SQLite-персистентность, статика и HTML,
пагинация, stats, per-IP rate limit, CORS/request-id/recovery, WebSocket-чат,
graceful shutdown (SIGTERM/CTRL_BREAK), 100 параллельных созданий и (--load)
1000 редиректов со 100 клиентов.
"""

import argparse
import base64
import http.client
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

PASS = 0
FAIL = 0
FAILURES = []


def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("PASS  " + name)
    else:
        FAIL += 1
        FAILURES.append(name + ((" - " + str(detail)) if detail else ""))
        print("FAIL  " + name + ((" - " + str(detail)) if detail else ""))


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def http_req(port, method, path, body=None, headers=None, timeout=20):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    hdrs = {"Connection": "close"}
    if headers:
        hdrs.update(headers)
    data = None
    if body is not None:
        if isinstance(body, str):
            data = body.encode("utf-8")
        else:
            data = body
    try:
        conn.request(method, path, body=data, headers=hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        return resp.status, dict((k.lower(), v) for k, v in resp.getheaders()), raw
    finally:
        conn.close()


def json_body(raw):
    return json.loads(raw.decode("utf-8"))


class Server:
    def __init__(self, exe, port, data_dir, static_dir, extra=None):
        self.exe = exe
        self.port = port
        self.data_dir = data_dir
        self.static_dir = static_dir
        self.extra = list(extra or [])
        self.proc = None
        self.log_path = data_dir + ".log"
        self.log_file = None

    def start(self):
        args = [
            self.exe, "serve",
            "--port", str(self.port),
            "--data", self.data_dir,
            "--static", self.static_dir,
        ] + self.extra
        self.log_file = open(self.log_path, "ab", buffering=0)
        flags = 0
        if os.name == "nt":
            flags = subprocess.CREATE_NEW_PROCESS_GROUP
        self.proc = subprocess.Popen(
            args,
            cwd=os.path.dirname(os.path.abspath(self.exe)) or ".",
            stdout=self.log_file,
            stderr=subprocess.STDOUT,
            creationflags=flags,
        )
        self.wait_ready()

    def wait_ready(self, timeout=15.0):
        deadline = time.time() + timeout
        last = None
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError("server exited early, see " + self.log_path)
            try:
                st, _, _ = http_req(self.port, "GET", "/healthz", timeout=2)
                if st == 200:
                    return
            except Exception as exc:  # connection refused while starting
                last = exc
            time.sleep(0.05)
        raise RuntimeError("server did not become ready: %r" % (last,))

    def stop(self, graceful=True):
        if self.proc is None:
            return None
        code = None
        if graceful:
            if os.name == "nt":
                self.proc.send_signal(signal.CTRL_BREAK_EVENT)
            else:
                self.proc.send_signal(signal.SIGTERM)
            try:
                code = self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                code = self.proc.wait()
        else:
            self.proc.kill()
            code = self.proc.wait()
        self.proc = None
        if self.log_file is not None:
            self.log_file.close()
            self.log_file = None
        return code


# ------------------------------------------------------------------ checks ---

def test_http_api(port, state):
    st, h, b = http_req(port, "GET", "/healthz")
    check("healthz: 200", st == 200, st)
    check("healthz: content-type json",
          h.get("content-type", "").startswith("application/json"))
    check("healthz: body", b.strip() == b'{"status":"ok"}', b)

    st, h, b = http_req(port, "POST", "/api/links",
                        '{"url":"https://example.com"}',
                        {"Content-Type": "application/json"})
    check("create: 201", st == 201, st)
    doc = json_body(b)
    code = doc.get("code", "")
    check("create: code 7 base62", bool(re.fullmatch(r"[A-Za-z0-9]{7}", code)),
          code)
    check("create: Location", h.get("location") == "/" + code,
          h.get("location"))
    check("create: fields",
          doc.get("url") == "https://example.com"
          and doc.get("short_url") == "/" + code
          and doc.get("hits") == 0
          and doc.get("expires_at") is None, doc)
    check("create: X-Request-Id", h.get("x-request-id", "").isdigit(),
          h.get("x-request-id"))
    check("create: CORS", h.get("access-control-allow-origin") == "*",
          h.get("access-control-allow-origin"))
    state["link"] = {"code": code, "url": "https://example.com"}

    st, h, b = http_req(port, "GET", "/" + code)
    check("redirect: 302", st == 302, st)
    check("redirect: Location", h.get("location") == "https://example.com",
          h.get("location"))

    st, _, b = http_req(port, "GET", "/api/links/" + code)
    doc = json_body(b)
    check("metadata: 200", st == 200, st)
    check("metadata: hits incremented", doc.get("hits") == 1, doc)
    check("metadata: code", doc.get("code") == code)

    st, _, b = http_req(port, "GET", "/api/links/%s/stats" % code)
    sdoc = json_body(b)
    check("stats: 200", st == 200, st)
    check("stats: hits", sdoc.get("hits") == 1, sdoc)
    check("stats: created_at", sdoc.get("created_at") == doc.get("created_at"),
          sdoc)
    check("stats: last_access_at set", isinstance(sdoc.get("last_access_at"), int)
          and sdoc.get("last_access_at") > 0, sdoc)

    st, _, b = http_req(port, "DELETE", "/api/links/" + code)
    check("delete: 200", st == 200 and json_body(b).get("deleted") is True, b)
    st, _, _ = http_req(port, "GET", "/" + code)
    check("delete: redirect 404", st == 404, st)
    st, _, _ = http_req(port, "GET", "/api/links/%s/stats" % code)
    check("delete: stats 404", st == 404, st)
    st, _, _ = http_req(port, "DELETE", "/api/links/" + code)
    check("delete: repeated 404", st == 404, st)

    for bad in ("javascript:alert(1)", "ftp://example.com/x",
                "https://example.com/" + ("a" * 2100),
                "https://exa mple.com"):
        st, _, _ = http_req(port, "POST", "/api/links",
                            json.dumps({"url": bad}),
                            {"Content-Type": "application/json"})
        check("invalid url rejected: " + bad[:24], st == 400, st)

    st, _, b = http_req(port, "POST", "/api/links",
                        '{"url":"https://example.com/t","ttl_seconds":1}',
                        {"Content-Type": "application/json"})
    tdoc = json_body(b)
    check("ttl: created", st == 201 and tdoc.get("expires_at"), tdoc)
    time.sleep(2.1)
    st, _, _ = http_req(port, "GET", "/api/links/" + tdoc["code"])
    check("ttl: expired 404", st == 404, st)
    st, _, _ = http_req(port, "GET", "/" + tdoc["code"])
    check("ttl: no redirect", st == 404, st)

    st, _, b = http_req(port, "POST", "/api/links",
                        '{"url":"https://example.com/c","code":"my-link"}',
                        {"Content-Type": "application/json"})
    check("custom code: 201", st == 201 and json_body(b).get("code") == "my-link",
          b)
    st, _, _ = http_req(port, "POST", "/api/links",
                        '{"url":"https://example.com/c2","code":"my-link"}',
                        {"Content-Type": "application/json"})
    check("custom code: duplicate 409", st == 409, st)
    for reserved in ("api", "static", "healthz", "ws"):
        st, _, _ = http_req(port, "POST", "/api/links",
                            json.dumps({"url": "https://example.com/r",
                                        "code": reserved}),
                            {"Content-Type": "application/json"})
        check("reserved code rejected: " + reserved, st == 400, st)
    st, _, _ = http_req(port, "POST", "/api/links",
                        '{"url":"https://example.com/b","code":"bad code!"}',
                        {"Content-Type": "application/json"})
    check("bad custom code: 400", st == 400, st)

    big = json.dumps({"url": "https://example.com/" + "a" * 9000})
    st, _, _ = http_req(port, "POST", "/api/links", big,
                        {"Content-Type": "application/json"})
    check("body > 8 KiB: 413", st == 413, st)

    st, _, _ = http_req(port, "PUT", "/api/links", "{}",
                        {"Content-Type": "application/json"})
    check("unsupported method: 405", st == 405, st)

    st, h, b = http_req(port, "GET", "/static/style.css")
    check("static: 200 css", st == 200
          and h.get("content-type", "").startswith("text/css"), h)
    st, _, _ = http_req(port, "GET", "/static/../linkbox.conv")
    check("static: traversal 404", st == 404, st)

    st, h, _ = http_req(port, "OPTIONS", "/api/links",
                        headers={"Origin": "http://localhost"})
    check("cors preflight: 204", st == 204, st)
    check("cors preflight: methods",
          "OPTIONS" in h.get("access-control-allow-methods", ""), h)

    # HTML + экранирование: ссылка с <script> появляется последней.
    st, _, b = http_req(port, "POST", "/api/links",
                        json.dumps({"url": "https://example.com/<script>alert(1)</script>"}),
                        {"Content-Type": "application/json"})
    check("xss link: created", st == 201, st)
    st, _, page = http_req(port, "GET", "/")
    text = page.decode("utf-8", "replace")
    check("index: 200 html", st == 200)
    check("index: escaped", "&lt;script&gt;alert(1)&lt;/script&gt;" in text
          and "<script>alert" not in text)

    # Пагинация: сначала добиваем количество ссылок.
    for i in range(25):
        http_req(port, "POST", "/api/links",
                 json.dumps({"url": "https://example.com/p%d" % i}),
                 {"Content-Type": "application/json"})
    st, _, page = http_req(port, "GET", "/")
    text = page.decode("utf-8", "replace")
    check("index: 20 rows", text.count("<tr><td>") == 20,
          text.count("<tr><td>"))
    st, _, b = http_req(port, "GET", "/api/links?limit=2&offset=0")
    page1 = json_body(b)
    check("list: 200", st == 200, st)
    check("list: limit", len(page1.get("items", [])) == 2, page1)
    check("list: total", page1.get("total", 0) >= 27, page1.get("total"))
    st, _, b = http_req(port, "GET", "/api/links?limit=2&offset=2")
    page2 = json_body(b)
    check("list: offset differs",
          page2["items"][0]["code"] != page1["items"][0]["code"])
    for path in ("/api/links?limit=0", "/api/links?limit=101",
                 "/api/links?limit=abc", "/api/links?offset=-1",
                 "/api/links?offset=abc"):
        st, _, _ = http_req(port, "GET", path)
        check("list: invalid " + path, st == 400, st)

    # recovery: паника в хендлере не убивает процесс.
    st, _, b = http_req(port, "GET", "/api/_panic")
    check("recovery: 500", st == 500, st)
    check("recovery: json", json_body(b).get("error") == "internal", b)
    st, _, _ = http_req(port, "GET", "/healthz")
    check("recovery: server alive", st == 200, st)

    state["count"] = page1.get("total", 0)


def test_parallel_create(port):
    results = []
    lock = threading.Lock()

    def worker(i):
        try:
            st, _, b = http_req(port, "POST", "/api/links",
                                json.dumps({"url": "https://example.com/par%d" % i}),
                                {"Content-Type": "application/json"})
            code = None
            if st == 201:
                code = json_body(b).get("code")
            with lock:
                results.append((st, code))
        except Exception as exc:
            with lock:
                results.append((0, repr(exc)))

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(100)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    ok = [r for r in results if r[0] == 201 and r[1]]
    codes = set(r[1] for r in ok)
    check("parallel: 100 x 201", len(ok) == 100,
          "ok=%d total=%d" % (len(ok), len(results)))
    check("parallel: 100 unique codes", len(codes) == 100, len(codes))


# --------------------------------------------------------------- websocket ---

def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise RuntimeError("socket closed")
        data += chunk
    return data


def ws_connect(port, path="/ws", timeout=10):
    sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = ("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
           "Upgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
           % (path, port, key)).encode("ascii")
    sock.sendall(req)
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("handshake closed")
        resp += chunk
    status = resp.split(b"\r\n")[0]
    if b"101" not in status:
        raise RuntimeError("handshake failed: " + status.decode("latin-1"))
    return sock


def ws_send_text(sock, text):
    data = text.encode("utf-8")
    mask = os.urandom(4)
    header = bytearray([0x81])
    n = len(data)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header += struct.pack("!H", n)
    else:
        header.append(0x80 | 127)
        header += struct.pack("!Q", n)
    header += mask
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    sock.sendall(bytes(header) + masked)


def ws_recv_text(sock):
    hdr = recv_exact(sock, 2)
    opcode = hdr[0] & 0x0F
    masked = (hdr[1] & 0x80) != 0
    n = hdr[1] & 0x7F
    if n == 126:
        n = struct.unpack("!H", recv_exact(sock, 2))[0]
    elif n == 127:
        n = struct.unpack("!Q", recv_exact(sock, 8))[0]
    mask = recv_exact(sock, 4) if masked else None
    payload = recv_exact(sock, n)
    if mask is not None:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return opcode, payload


def test_websocket(port):
    st, _, _ = http_req(port, "GET", "/ws")
    check("ws: non-upgrade 400", st == 400, st)

    c1 = ws_connect(port)
    c2 = ws_connect(port)
    try:
        c1.settimeout(10)
        c2.settimeout(10)
        ws_send_text(c1, "hello-chat")
        op1, p1 = ws_recv_text(c1)
        op2, p2 = ws_recv_text(c2)
        check("ws: sender receives", op1 == 1 and p1 == b"hello-chat",
              (op1, p1))
        check("ws: peer receives", op2 == 1 and p2 == b"hello-chat",
              (op2, p2))
        ws_send_text(c2, "reply")
        _, p1b = ws_recv_text(c1)
        check("ws: broadcast both ways", p1b == b"reply", p1b)
    finally:
        c1.close()
        c2.close()
    time.sleep(0.2)
    st, _, _ = http_req(port, "GET", "/healthz")
    check("ws: server alive after close", st == 200, st)


def test_rate_limit(exe, static_dir, tmp_root):
    statuses = None
    h429 = None
    b429 = None
    for attempt in range(3):
        # 11 запросов должны попасть в одно 60-секундное окно.
        now = int(time.time())
        rem = now % 60
        if rem > 50:
            time.sleep(62 - rem)
        port = free_port()
        data_dir = os.path.join(tmp_root, "rate%d" % attempt)
        srv = Server(exe, port, data_dir, static_dir)
        srv.start()
        try:
            statuses = []
            for i in range(11):
                st, h, b = http_req(port, "POST", "/api/links",
                                    json.dumps({"url": "https://example.com/rl%d" % i}),
                                    {"Content-Type": "application/json"})
                statuses.append(st)
                if i == 10:
                    h429, b429 = h, b
        finally:
            srv.stop(graceful=False)
        if statuses[:10] == [201] * 10 and statuses[10] == 429:
            break

    check("rate limit: first 10 created", statuses[:10] == [201] * 10,
          statuses)
    check("rate limit: 11th = 429", statuses[10] == 429, statuses)
    check("rate limit: retry-after",
          h429 is not None and h429.get("retry-after", "").isdigit()
          and int(h429["retry-after"]) >= 1,
          h429.get("retry-after") if h429 else None)
    check("rate limit: json error",
          b429 is not None and json_body(b429).get("error") == "rate limit exceeded",
          b429)


def test_load(exe, static_dir, tmp_root):
    port = free_port()
    srv = Server(exe, port, os.path.join(tmp_root, "load"), static_dir,
                 ["--rate-limit", "0"])
    srv.start()
    try:
        st, _, b = http_req(port, "POST", "/api/links",
                            json.dumps({"url": "https://example.com/load"}),
                            {"Content-Type": "application/json"})
        code = json_body(b)["code"]
        results = []
        lock = threading.Lock()

        def worker():
            local = []
            for _ in range(10):
                try:
                    st, _, _ = http_req(port, "GET", "/" + code, timeout=30)
                    local.append(st)
                except Exception as exc:
                    local.append(repr(exc))
            with lock:
                results.extend(local)

        threads = [threading.Thread(target=worker) for _ in range(100)]
        started = time.time()
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        elapsed = time.time() - started
        ok = results.count(302)
        check("load: 1000/1000 redirects", ok == 1000,
              "ok=%d total=%d" % (ok, len(results)))
        st, _, b = http_req(port, "GET", "/api/links/%s/stats" % code)
        hits = json_body(b).get("hits")
        check("load: hits == 1000", hits == 1000, hits)
        print("      load elapsed: %.2fs" % elapsed)
    finally:
        srv.stop(graceful=False)


# -------------------------------------------------------------------- main ---

def main():
    project = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    default_bin = os.path.join(project, "build", "linkbox")
    if os.name == "nt":
        default_bin += ".exe"

    ap = argparse.ArgumentParser(description="LinkBox acceptance tests")
    ap.add_argument("--bin", default=default_bin)
    ap.add_argument("--static", default=os.path.join(project, "static"))
    ap.add_argument("--load", action="store_true",
                    help="run 1000 redirects / 100 clients load test")
    ap.add_argument("--keep", action="store_true", help="keep temp data dir")
    args = ap.parse_args()

    exe = os.path.abspath(args.bin)
    static_dir = os.path.abspath(args.static)
    if not os.path.exists(exe):
        print("FAIL  binary not found: " + exe)
        return 1
    if not os.path.isdir(static_dir):
        print("FAIL  static dir not found: " + static_dir)
        return 1

    tmp_root = tempfile.mkdtemp(prefix="linkbox-acc-")
    print("LinkBox acceptance: %s, temp %s" % (exe, tmp_root))

    try:
        port = free_port()
        srv = Server(exe, port, os.path.join(tmp_root, "main"), static_dir,
                     ["--rate-limit", "0", "--debug-endpoints"])
        srv.start()
        state = {}
        check("startup: data dir created",
              os.path.isdir(srv.data_dir)
              and os.path.isfile(os.path.join(srv.data_dir, "links.db")))
        try:
            test_http_api(port, state)
            test_parallel_create(port)
            test_websocket(port)

            # Ссылка для проверки персистентности: два перехода -> hits = 2.
            st, _, b = http_req(port, "POST", "/api/links",
                                '{"url":"https://example.com/persist"}',
                                {"Content-Type": "application/json"})
            pcode = json_body(b)["code"]
            for _ in range(2):
                http_req(port, "GET", "/" + pcode)
            st, _, b = http_req(port, "GET", "/api/links/" + pcode)
            phits = json_body(b)["hits"]
            check("persistence: seed hits", st == 200 and phits == 2, phits)
            state["persist"] = (pcode, phits)
        finally:
            code = srv.stop(graceful=True)
        check("shutdown: graceful exit 0", code == 0, code)

        # Персистентность: перезапуск на том же каталоге данных.
        port2 = free_port()
        srv2 = Server(exe, port2, os.path.join(tmp_root, "main"), static_dir,
                      ["--rate-limit", "0"])
        srv2.start()
        try:
            pcode, phits = state["persist"]
            st, _, b = http_req(port2, "GET", "/api/links/" + pcode)
            check("persistence: link survives restart", st == 200, st)
            check("persistence: hits survive restart",
                  json_body(b).get("hits") == phits, b)
            st, _, _ = http_req(port2, "GET", "/" + pcode)
            check("persistence: redirect works", st == 302, st)
            st, _, b = http_req(port2, "GET", "/api/links/" + pcode)
            check("persistence: hits increment after restart",
                  json_body(b).get("hits") == phits + 1, b)
            st, _, b = http_req(port2, "GET", "/api/links?limit=100")
            items = json_body(b).get("items", [])
            check("persistence: list non-empty",
                  st == 200 and len(items) > 0, len(items))
        finally:
            srv2.stop(graceful=True)

        test_rate_limit(exe, static_dir, tmp_root)
        if args.load:
            test_load(exe, static_dir, tmp_root)
    finally:
        if not args.keep:
            shutil.rmtree(tmp_root, ignore_errors=True)

    print("\n%d passed, %d failed" % (PASS, FAIL))
    if FAIL:
        print("Failures:")
        for f in FAILURES:
            print("  - " + f)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
