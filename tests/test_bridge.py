"""Optional live localhost integration with actual Caddy and a mock DSH + IdP."""
import http.client
import http.server
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unittest
from test_manager import manager, config


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        cookie = self.headers.get("Cookie", "")
        if self.server.auth:
            if cookie.startswith("sso="):
                self.send_response(202)
                self.send_header("X-Auth-Request-Email", cookie.split(";", 1)[0][4:])
            else:
                self.send_response(401)
        elif self.path == "/?token=" + "x" * 36:
            self.send_response(303)
            self.send_header("Set-Cookie", SESSION + "; Path=/; HttpOnly; SameSite=Strict")
        elif cookie == SESSION:
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
        else:
            self.send_response(401)
        self.end_headers()

    def log_message(self, *args):
        pass


def cookie_for(host):
    import base64
    import hashlib
    return "dsh-auth-" + base64.urlsafe_b64encode(hashlib.sha256(host.encode()).digest()).decode().rstrip("=") + "=testing"


HOST = config()["domain"]
SESSION = cookie_for(HOST)


@unittest.skipUnless(os.getenv("DSH_TEST_LOCAL") == "1" and shutil.which("caddy") and shutil.which("node"),
                     "set DSH_TEST_LOCAL=1 with caddy and node to run")
class ProxyTests(unittest.TestCase):
    def start_server(self, auth):
        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        server.auth = auth
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        return str(server.server_port)

    def start_process(self, command, env):
        p = subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(p.wait, 5)
        self.addCleanup(p.terminate)
        return p

    def setUp(self):
        self.m = manager()
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)
        self.env = {**os.environ, "HOME": tmp.name, "XDG_CONFIG_HOME": tmp.name,
                    "XDG_DATA_HOME": tmp.name, "DSH_ENTRY_SOCKET": str(self.d / "entry.sock"),
                    "DSH_BIN": str(self.d / "mock"), "DSH_DOMAIN": HOST,
                    "DSH_PORT": self.start_server(False)}
        self.entry = self.d / "entry.mjs"
        self.entry.write_text(self.m.ENTRY.replace("/run/dsh-web/login-url", str(self.d / "login-url")))
        mock = self.d / "mock"
        mock.write_text("#!/bin/sh\necho \"dsh web: $MOCK_ORIGIN/?token=" + "x" * 36 + "\"\nexec sleep 60\n")
        mock.chmod(0o700)

    def test_local_only(self):
        self.start_process(["node", self.entry], dict(self.env, DSH_DOMAIN="localhost",
                           MOCK_ORIGIN="http://127.0.0.1:3080"))
        login = self.d / "login-url"
        for _ in range(50):
            if login.exists():
                break
            time.sleep(.05)
        self.assertEqual(login.stat().st_mode & 0o777, 0o600)
        self.assertFalse((self.d / "entry.sock").exists())

    def test_gate(self):
        auth_port = self.start_server(True)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        cfg = self.m.render_site(config()).replace(HOST + " {", f"http://{HOST}:{port} {{\n bind 127.0.0.1")
        cfg = cfg.replace(":4180", ":" + auth_port).replace(":3080", ":" + self.env["DSH_PORT"])
        cfg = cfg.replace("/run/dsh-web/entry.sock", self.env["DSH_ENTRY_SOCKET"])
        path = self.d / "Caddyfile"
        path.write_text("{\nadmin off\n}\n" + cfg)
        self.start_process(["node", self.entry], dict(self.env, MOCK_ORIGIN="https://" + HOST))
        self.start_process(["caddy", "run", "--config", path], self.env)

        def req(cookie="", url="/"):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
            try:
                c.request("GET", url, headers={"Host": HOST, "Cookie": cookie,
                                               "X-Auth-Request-Email": "two@example.net"})
                r = c.getresponse()
                r.read()
                return r.status, r.getheader("Set-Cookie", "")
            finally:
                c.close()

        for _ in range(50):
            time.sleep(.05)
            try:
                if req()[0] == 302 and req("sso=two@example.net")[0] == 200:
                    break
            except OSError:
                continue
        self.assertEqual(req()[0], 302)
        self.assertEqual(req("sso=outsider@example.net")[0], 403)
        self.assertEqual(req("sso=one+test@example.org")[0], 200)
        status, cookie = req("sso=two@example.net")
        self.assertEqual(status, 200)
        self.assertIn("HttpOnly", cookie)
        self.assertIn("Secure", cookie)
        self.assertEqual(req(SESSION, "/api/check")[0], 302)
        self.assertEqual(req("sso=two@example.net; " + SESSION, "/api/check")[0], 200)
