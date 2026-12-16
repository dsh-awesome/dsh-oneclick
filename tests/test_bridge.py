"""Optional live localhost integration with actual Caddy and a mock DSH + IdP."""
import http.client
import http.server
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from test_manager import manager, config


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        cookie = self.headers.get("Cookie", "")
        session = cookie_for(self.headers.get("Host", ""))
        if self.server.auth:
            if cookie.startswith("sso="):
                self.send_response(202)
                self.send_header("X-Auth-Request-Email", cookie.split(";", 1)[0][4:])
            else:
                self.send_response(401)
        elif self.path == "/?token=" + "x" * 36:
            self.send_response(303)
            self.send_header("Set-Cookie", session + "; Path=/; HttpOnly; SameSite=Strict")
        elif cookie == session:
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

    def setUp(self):
        self.m = manager()
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)
        self.env = {**os.environ, "HOME": tmp.name, "XDG_CONFIG_HOME": tmp.name,
                    "XDG_DATA_HOME": tmp.name, "DSH_ENTRY_SOCKET": str(self.d / "entry.sock"),
                    "DSH_BIN": str(self.d / "mock"),
                    "DSH_PORT": self.start_server(False)}
        self.entry = self.d / "entry.mjs"
        self.entry.write_text(self.m.ENTRY.replace("/run/dsh-web/login-url", str(self.d / "login-url")))
        mock = self.d / "mock"
        mock.write_text("#!/bin/sh\necho \"dsh web: ${DSH_ORIGIN}/?token=" + "x" * 36 + "\"\nexec sleep 60\n")
        mock.chmod(0o700)

    def check_token_link(self, origin):
        login = self.d / "login-url"
        for _ in range(50):
            if login.exists() and login.stat().st_size:
                break
            time.sleep(.05)
        self.assertEqual(login.read_text().strip(), origin + "/?token=" + "x" * 36)
        self.assertEqual(login.stat().st_mode & 0o777, 0o600)
        self.assertFalse((self.d / "entry.sock").exists())

    def test_local_only(self):
        origin = "http://127.0.0.1:3080"
        self.start_process(["node", self.entry], dict(self.env, DSH_SSO="0", DSH_ORIGIN=origin))
        self.check_token_link(origin)

    def test_http_sso_ip(self):
        self.exercise(secure=False, sso=True)

    def test_https_sso_domain(self):
        self.exercise(secure=True, sso=True)

    def test_http_token(self):
        self.exercise(secure=False, sso=False)

    def test_https_token(self):
        self.exercise(secure=True, sso=False)

    def exercise(self, secure, sso):
        auth_port = self.start_server(True)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        m = self.m
        c = dict(config(), ssl=secure, sso=sso, port=port, cert="manual",
                 domain=HOST if secure else "", ip="127.0.0.1")
        m.APP = self.d
        m.ADMIN = "unix/" + str(self.d / "admin.sock")
        host = m.authority(c)
        session = cookie_for(host)
        m.gateway().mkdir()
        if secure:
            if not shutil.which("openssl"):
                self.skipTest("openssl required for temporary test certificate")
            cert = m.gateway() / "fullchain.pem"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-subj", "/CN=" + HOST, "-addext", "subjectAltName=DNS:" + HOST,
                            "-days", "1", "-keyout", m.gateway() / "privkey.pem", "-out", cert],
                           check=True, capture_output=True)
            context = ssl.create_default_context(cafile=str(cert))
            trust = patch.object(m.ssl, "create_default_context", return_value=context)
            trust.start()
            self.addCleanup(trust.stop)

        def configure(pending):
            address = m.origin(c) + " {"
            cfg = m.render_site(c, pending).replace(address, address + "\n\tbind 127.0.0.1")
            cfg = cfg.replace(":4180", ":" + auth_port).replace(":3080", ":" + self.env["DSH_PORT"])
            cfg = cfg.replace("/run/dsh-web/entry.sock", self.env["DSH_ENTRY_SOCKET"])
            m.site().write_text(cfg)

        configure(secure)
        options = ["--config", m.site(), "--adapter", "caddyfile"]
        self.start_process(["node", self.entry], dict(self.env, DSH_ORIGIN=m.origin(c), DSH_SSO=str(int(sso))))
        # Mirror the installer's backend readiness check before exposing the route.
        if sso:
            m.RUNTIME = self.d
            for _ in range(100):
                conn = m.EntryConnection(host)
                try:
                    conn.request("GET", "/", headers={"Host": host})
                    response = conn.getresponse()
                    response.read()
                    if response.status == 200:
                        break
                except OSError:
                    pass
                finally:
                    conn.close()
                time.sleep(.05)
            else:
                self.fail("login helper never exchanged the mock DSH token")
        else:
            self.check_token_link(m.origin(c))
        self.start_process(["caddy", "run", *options], self.env)
        m.active = lambda name: True
        if secure:
            m.wait_gateway(c, pending=True)
            with patch.object(m.ssl, "create_default_context", return_value=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)):
                with self.assertRaises(ssl.SSLCertVerificationError):
                    m.probe_gateway(c, pending=True)
            with self.assertRaises(ssl.SSLError):
                m.probe_gateway(dict(c, domain="wrong.example.org"), pending=True)
            configure(False)
            subprocess.run(["caddy", "reload", *options, "--address", m.ADMIN], env=self.env,
                           check=True, capture_output=True)
        m.wait_gateway(c)

        def req(cookie="", url="/"):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
            try:
                if secure:
                    conn.sock = context.wrap_socket(socket.create_connection(("127.0.0.1", port), timeout=4),
                                                    server_hostname=HOST)
                conn.request("GET", url, headers={"Host": host, "Cookie": cookie,
                                                  "X-Auth-Request-Email": "two@example.net"})
                r = conn.getresponse()
                r.read()
                return r.status, r.getheader("Set-Cookie", "")
            finally:
                conn.close()

        if not sso:
            self.assertEqual(req()[0], 401)
            status, cookie = req(url="/?token=" + "x" * 36)
            self.assertEqual(status, 303)
            self.assertEqual("Secure" in cookie, secure)
            self.assertEqual(req(session, "/api/check")[0], 200)
            return
        self.assertFalse((self.d / "login-url").exists())
        self.assertEqual(req()[0], 302)
        self.assertEqual(req("sso=outsider@example.net")[0], 403)
        self.assertEqual(req("sso=one+test@example.org")[0], 200)
        status, cookie = req("sso=two@example.net")
        self.assertEqual(status, 200)
        self.assertIn("HttpOnly", cookie)
        self.assertEqual("Secure" in cookie, secure)
        self.assertEqual(req(session, "/api/check")[0], 302)
        self.assertEqual(req("sso=two@example.net; " + session, "/api/check")[0], 200)
