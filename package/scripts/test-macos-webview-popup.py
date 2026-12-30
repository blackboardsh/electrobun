"""Verify a real WebKit target=_blank submission without outbound network."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
from threading import Thread

requests = []


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/":
            requests.append(("GET", self.path))
            return self.send_error(405)
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Set-Cookie", "session=fixture; HttpOnly; Path=/")
        self.end_headers()
        self.wfile.write(b'''<form method="post" action="/submit" target="_blank">
            <input name="a" value="1"></form><script>document.forms[0].submit()</script>''')

    def do_POST(self):
        requests.append((self.path, self.headers.get("Cookie"), self.headers.get("Content-Type"),
                         self.rfile.read(int(self.headers["Content-Length"]))))
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b'<script>if (!window.marker) document.title="accepted"</script>')


with TemporaryDirectory() as tmp, HTTPServer(("127.0.0.1", 0), Handler) as server:
    binary = Path(tmp) / "fixture"
    source = Path(__file__).resolve().parents[1] / "src/native/macos/webview_popup.test.mm"
    run(["xcrun", "clang++", "-std=c++20", "-fobjc-arc", "-framework", "Cocoa",
         "-framework", "WebKit", source, "-o", binary], check=True)
    Thread(target=server.serve_forever, daemon=True).start()
    run([binary, f"http://127.0.0.1:{server.server_port}"], check=True, timeout=15)
    server.shutdown()
    assert requests == [("/submit", "session=fixture", "application/x-www-form-urlencoded", b"a=1")], requests
    print("PASS WebKit native popup retained POST, body and session cookie exactly once")
