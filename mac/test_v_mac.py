"""python3 -m unittest mac/test_v_mac.py: the proxy streams SSE through as it arrives."""
import http.client
import importlib.util
import os
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("vmac", os.path.join(os.path.dirname(__file__), "v-mac.py"))
vmac = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vmac)

seen = {}


class Upstream(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        seen["auth"] = self.headers.get("Authorization")
        seen["body"] = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b'event: sentence\ndata: {"text":"One."}\n\n')
        self.wfile.flush()
        time.sleep(0.6)
        self.wfile.write(b'event: done\ndata: {"turnId":"t"}\n\n')


def serve(handler):
    s = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


class ProxyTest(unittest.TestCase):
    def test_streams_sse_and_passes_the_key(self):
        up = serve(Upstream)
        vmac.UPSTREAM = vmac.urllib.parse.urlsplit("http://127.0.0.1:%d" % up.server_port)
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        t0 = time.monotonic()
        c.request("POST", "/api/x/assistant/ask", body=b'{"text":"hi"}',
                  headers={"Authorization": "Bearer k1", "Accept": "text/event-stream", "Content-Type": "application/json", "Cookie": "no"})
        r = c.getresponse()
        self.assertEqual(r.status, 200)
        self.assertEqual(r.getheader("Content-Type"), "text/event-stream")
        first = r.read1(100)
        self.assertIn(b"One.", first)
        self.assertLess(time.monotonic() - t0, 0.5, "first event was held back")
        self.assertIn(b"event: done", r.read())
        self.assertEqual(seen["auth"], "Bearer k1")
        self.assertEqual(seen["body"], b'{"text":"hi"}')

    def test_unreachable_server_is_a_502_with_a_reason(self):
        vmac.UPSTREAM = vmac.urllib.parse.urlsplit("http://127.0.0.1:9")
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("GET", "/api/x/assistant/open")
        r = c.getresponse()
        self.assertEqual(r.status, 502)
        self.assertIn(b"unreachable", r.read())

    def test_page_is_served(self):
        px = serve(vmac.Handler)
        c = http.client.HTTPConnection("127.0.0.1", px.server_port, timeout=5)
        c.request("GET", "/")
        self.assertIn(b"<!DOCTYPE html>", c.getresponse().read())


if __name__ == "__main__":
    unittest.main()
