#!/usr/bin/env python3
"""V for Mac: serves the V page on 127.0.0.1 and proxies /api/* to the assistant server.

    v-mac            start the server if it isn't running, then open V in Chrome
    v-mac --serve    run the server in the foreground

Env: V_MAC_PORT (default 8790), V_MAC_UPSTREAM (default http://127.0.0.1:8801).
The proxy streams responses through unbuffered, so server-sent events arrive as they are sent.
It never logs or stores request headers or bodies: the key lives only in the page's localStorage.
"""
import http.client
import json
import os
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.realpath(__file__))
PORT = int(os.environ.get("V_MAC_PORT", "8790"))
UPSTREAM = urllib.parse.urlsplit(os.environ.get("V_MAC_UPSTREAM", "http://127.0.0.1:8801"))
PASS_REQ = ("authorization", "content-type", "accept")
PASS_RESP = ("content-type", "cache-control", "retry-after")
MAX_BODY = 1 << 20


class Handler(BaseHTTPRequestHandler):
    server_version = "v-mac"

    def log_message(self, fmt, *args):  # method, path and status only; never headers
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def do_GET(self):
        if self.path.startswith("/api/"):
            return self.proxy()
        if self.path == "/healthz":
            return self.reply(200, "application/json", b'{"v":"mac"}')
        if self.path in ("/", "/index.html"):
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                return self.reply(200, "text/html; charset=utf-8", f.read())
        self.reply(404, "text/plain", b"not found")

    def do_POST(self):
        if self.path.startswith("/api/"):
            return self.proxy()
        self.reply(404, "text/plain", b"not found")

    do_DELETE = do_POST

    def reply(self, status, ctype, body):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def proxy(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > MAX_BODY:
            return self.reply(413, "application/json", b'{"error":"request too large"}')
        body = self.rfile.read(n) if n else None
        headers = {k: v for k, v in self.headers.items() if k.lower() in PASS_REQ}
        conn = http.client.HTTPConnection(UPSTREAM.hostname, UPSTREAM.port or 80, timeout=120)
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            r = conn.getresponse()
        except OSError:
            conn.close()
            msg = {"error": "unreachable", "upstream": "%s:%s" % (UPSTREAM.hostname, UPSTREAM.port)}
            return self.reply(502, "application/json", json.dumps(msg).encode())
        try:
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() in PASS_RESP:
                    self.send_header(k, v)
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()  # no Content-Length: the body ends when the connection closes
            self.close_connection = True
            while True:
                chunk = r.read1(8192)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (OSError, http.client.HTTPException):
            pass  # the page went away mid-answer, or the server dropped the stream
        finally:
            conn.close()


def running():
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d/healthz" % PORT, timeout=1) as r:
            return r.status == 200
    except OSError:
        return False


def main():
    if "--serve" in sys.argv:
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
        return
    if not running():
        log = open(os.path.expanduser("~/Library/Logs/v-mac.log"), "ab")
        subprocess.Popen([sys.executable, os.path.realpath(__file__), "--serve"], stdout=log, stderr=log,
                         stdin=subprocess.DEVNULL, start_new_session=True)
        for _ in range(50):
            if running():
                break
            time.sleep(0.1)
    url = "http://127.0.0.1:%d/" % PORT
    if subprocess.call(["open", "-a", "Google Chrome", url]) != 0:
        subprocess.call(["open", url])
    print("V is at " + url)


if __name__ == "__main__":
    main()
