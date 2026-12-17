"""Manager tests with every managed path, package operation and service isolated.
LiveTests also run the entry script and the Caddy site on loopback when caddy and node exist."""
import ast
import http.client
import http.server
import io
import json
from contextlib import redirect_stdout, redirect_stderr
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "dsh.sh"
BODY = SCRIPT.read_text().split("<<'DSH_MANAGER_PY'\n", 1)[1].split("\nDSH_MANAGER_PY\n")[0]


def manager():
    m = types.ModuleType("manager")
    m.__file__ = str(SCRIPT)
    exec(compile(BODY, m.__file__, "exec"), vars(m))
    return m


def config():
    return dict(root=True, domain="dsh.example.org", release="app")


class ManagerTests(unittest.TestCase):
    def setUp(self):
        suppress = redirect_stdout(io.StringIO())
        suppress.__enter__()
        self.addCleanup(suppress.__exit__, None, None, None)
        m = self.m = manager()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.prefix = Path(tmp.name)
        for name in ("APP", "DATA", "CONFIG", "DOMAIN_ENV", "UNIT", "CADDY",
                     "SITE", "CLI", "BACKUPS", "RUNTIME"):
            setattr(m, name, self.prefix / str(getattr(m, name))[1:])
        m.IMPORT = "import " + str(m.SITE)
        m.__file__ = str(self.prefix / "manager.py")
        Path(m.__file__).write_text(BODY)
        self.original = "other.example.net {\n\trespond 404\n}\n"
        m.atomic(m.CADDY, self.original)
        self.calls = []
        m.run = lambda *a, **kw: self.calls.append(a) or 0
        m.active = lambda *a: True
        m.wait_ready = lambda c: None
        m.time = types.SimpleNamespace(sleep=lambda _: None, strftime=m.time.strftime)
        m.pwd = types.SimpleNamespace(getpwnam=lambda _: types.SimpleNamespace(pw_gid=os.getgid()))
        raw = m.atomic
        m.atomic = lambda path, data, mode=0o600, owner=None: raw(path, data, mode)
        self.c = config()

    def env(self, name):
        return re.search("^" + name + r"=(.+)$", self.m.UNIT.read_text(), re.M)[1]

    def test_syntax(self):
        ast.parse(BODY, feature_version=(3, 9))
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        output = subprocess.check_output(["bash", str(SCRIPT), "--help"], text=True)
        self.assertIn("dshctl", output)
        if shutil.which("node"):
            subprocess.run(["node", "--input-type=module", "--check"], input=self.m.ENTRY,
                           text=True, check=True)

    def test_registry_checks_the_requested_dsh_release(self):
        m = self.m
        package = dict(name=m.DSH, version="0.3.0-rc.3", dist={"integrity": "sha512-test"})
        with patch.object(m.urllib.request, "urlopen") as fetch:
            response = fetch.return_value.__enter__.return_value
            response.geturl.return_value = "https://registry.npmjs.org/"
            response.read.return_value = json.dumps(package)
            self.assertEqual(m.registry(), package)
            self.assertEqual(m.registry(package["version"]), package)
            with self.assertRaises(m.Problem):
                m.registry("0.3.0-rc.2")
            for invalid in [dict(package, name="other"), dict(package, dist={}), dict(package, version="latest")]:
                response.read.return_value = json.dumps(invalid)
                with self.assertRaises(m.Problem):
                    m.registry()

    def test_silent_install(self):
        m = self.m
        m.check_port = lambda _: None
        m.prerequisites = lambda caddy: self.assertTrue(caddy)
        m.binaries = lambda: None
        m.install_dsh = lambda cfg, pkg: None
        opts = m.silent_options(["--silent", "--user", "dsh-web", "--domain", "DSH.Example.org.",
                                 "--version", "0.3.0-rc.3"])
        with patch("builtins.input", side_effect=AssertionError("unexpected prompt")), \
                patch.object(shutil, "which", return_value=None), \
                patch.object(m, "registry", return_value={"version": opts.version}) as registry, \
                patch.object(m, "login_link", side_effect=AssertionError("token lookup")):
            m.install(opts)
            registry.assert_called_once_with("0.3.0-rc.3")
            self.assertEqual(m.load(), dict(self.c, root=False))
            self.assertEqual(self.env("User"), "dsh-web")
            self.assertIn("dsh.example.org {", m.SITE.read_text())
            with self.assertRaises(m.Problem):
                m.install(opts)
            self.assertEqual(registry.call_count, 1)

    def test_silent_local_cli_does_not_require_a_tty(self):
        m = self.m
        m.check_port = lambda _: None
        m.prerequisites = lambda caddy: self.assertFalse(caddy)
        m.binaries = lambda: None
        m.install_dsh = lambda cfg, pkg: None
        m.registry = lambda version: {"version": "0.3.0-rc.3"}
        m.sys = types.SimpleNamespace(argv=["dshctl", "--silent", "--user", "root", "--local"],
                                      platform="linux", stdin=io.StringIO())
        lock = self.prefix / "lock"
        real_open = open
        def open_file(path, *args, **kwargs):
            return real_open(lock if path == "/run/dsh-oneclick.lock" else path, *args, **kwargs)
        is_dir, exists = Path.is_dir, Path.exists
        with patch("builtins.input", side_effect=AssertionError("unexpected prompt")), \
                patch.object(m, "open", open_file, create=True), patch.dict(m.os.environ), \
                patch.object(m.os, "geteuid", return_value=0), patch.object(m.os, "dup2"), \
                patch.object(m.os, "umask"), patch.object(m.platform, "machine", return_value="x86_64"), \
                patch.object(Path, "is_dir", lambda p: str(p) == "/run/systemd/system" or is_dir(p)), \
                patch.object(Path, "exists", lambda p: str(p) == "/etc/debian_version" or exists(p)), \
                patch.object(shutil, "which", return_value=None):
            m.main()
            self.assertEqual(m.load(), dict(self.c, domain=""))
            self.assertEqual(m.CADDY.read_text(), self.original)
            with self.assertRaises(m.Problem):
                m.main()
            m.package_version = lambda c: "0.3.0-rc.3"
            m.sys.argv = ["dshctl", "--show-config"]
            with redirect_stdout(io.StringIO()) as output:
                m.main()
                info = json.loads(output.getvalue())
            revision = info.pop("revision")
            self.assertRegex(revision, r"^[a-f0-9]{64}$")
            self.assertEqual(info, dict(user="root", domain="", version="0.3.0-rc.3"))
            m.sys.argv = ["dshctl", "--silent", "--configure", "--user", "dsh-web", "--if-match", revision]
            m.main()
            self.assertEqual(self.env("User"), "dsh-web")
            with self.assertRaises(m.StaleConfig):
                m.main()

    def test_configure_preserves_release_and_skips_unnecessary_work(self):
        m = self.m
        m.package_version = lambda c: "0.3.0-rc.2"
        m.apply(None, self.c)
        self.calls.clear()
        with patch.object(m, "registry") as registry, patch.object(m, "prerequisites") as deps:
            def edit(*args):
                m.configure(m.silent_options(["--silent", "--configure", *args]))
            edit("--version", "0.3.0-rc.2", "--domain", "DSH.Example.org.")
            self.assertEqual(self.calls, [])
            edit("--local")
            self.assertEqual(m.load(), dict(self.c, domain=""))
            self.assertFalse(m.SITE.exists())
            deps.assert_not_called()
            edit("--domain", "new.example.org", "--user", "dsh-web")
            self.assertEqual(m.load(), dict(self.c, domain="new.example.org", root=False))
            self.assertIn("new.example.org", m.SITE.read_text())
            deps.assert_called_once_with(True)
            registry.assert_not_called()

    def test_configure_version_and_restore_on_failure(self):
        m = self.m
        m.package_version = lambda c: "0.3.0-rc.2"
        m.apply(None, self.c)
        opts = m.silent_options(["--silent", "--configure", "--version", "0.3.0-rc.3"])
        m.registry = lambda version: {"version": version}
        m.binaries = lambda: None
        m.install_dsh = lambda c, meta: c.update(release="releases/abcd")
        m.wait_ready = lambda c: m.require(c == self.c, "service error")
        with self.assertRaises(m.Problem):
            m.configure(opts)
        self.assertEqual(m.load(), self.c)
        m.wait_ready = lambda c: None
        m.configure(opts)
        self.assertEqual(m.load(), dict(self.c, release="releases/abcd"))

    def test_configure_refuses_missing_or_unknown_configuration(self):
        m = self.m
        opts = m.silent_options(["--silent", "--configure", "--local"])
        with self.assertRaises(FileNotFoundError):
            m.configure(opts)
        m.apply(None, self.c)
        m.atomic(m.CONFIG, json.dumps(dict(self.c, extra="legacy")))
        with self.assertRaises(m.Problem):
            m.configure(opts)
        with self.assertRaises(m.Problem):
            m.menu()
        self.assertEqual(json.loads(m.CONFIG.read_text())["extra"], "legacy")
        for args in [[], ["--if-match", "bad", "--local"], ["--domain", ""]]:
            with self.assertRaises(m.Problem):
                m.silent_options(["--silent", "--configure", *args])

    def test_silent_refuses_ambiguous_installations(self):
        m = self.m
        opts = m.silent_options(["--silent", "--user", "dsh-web", "--local"])
        with patch("builtins.input", side_effect=AssertionError("unexpected prompt")), \
                patch.object(m, "registry", side_effect=AssertionError("unexpected download")):
            with patch.object(shutil, "which", return_value="/usr/bin/dsh"), self.assertRaises(m.Problem):
                m.install(opts)
            with patch.object(shutil, "which", return_value=None):
                with patch.object(m, "check_port", side_effect=m.Problem("port")), self.assertRaises(m.Problem):
                    m.install(opts)
                m.atomic(m.DATA / "workspace", "keep")
                with self.assertRaises(m.Problem):
                    m.install(opts)
                self.assertEqual((m.DATA / "workspace").read_text(), "keep")

    def test_silent_options_require_explicit_choices(self):
        for args in [["--local"], ["--user", "root"], ["--user", "other", "--local"],
                     ["--user", "root", "--local", "--domain", "a.test"],
                     ["--user", "root", "--domain", "a.test;id"],
                     ["--user", "root", "--local", "--version", "file:/tmp/p"]]:
            with redirect_stderr(io.StringIO()), self.assertRaises((SystemExit, self.m.Problem)):
                self.m.silent_options(["--silent", *args])

    def test_service_status(self):
        m = manager()
        with patch.object(m.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as call:
            self.assertTrue(m.active("caddy"))
            self.assertEqual(call.call_args.args[0], ["systemctl", "is-active", "--quiet", "caddy"])

    def test_pnpm_repair_on_current_release(self):
        m = self.m
        m.apply(None, dict(self.c, domain=""))
        m.package_version = lambda c: "test"
        m.registry = lambda: {"version": "test"}
        m.atomic(m.APP / "node/bin/node", "", 0o755)
        self.calls.clear()

        def unpack(*args):
            self.assertEqual(args[0], "tar")
            m.atomic(Path(args[-1]) / "package/bin/pnpm.mjs", "#!/usr/bin/env node\n", 0o755)

        with patch.object(m, "download") as download, patch.object(m, "run", side_effect=unpack), \
                patch("builtins.input", side_effect=["3", "y", "3", "0"]):
            m.menu()
        download.assert_called_once()
        self.assertEqual(shutil.which("pnpm", path=self.env("Environment=PATH")),
                         str(m.APP / "node/bin/pnpm"))

    def test_pnpm_preserves_existing_command(self):
        m = self.m
        command = m.APP / "node/bin/pnpm"
        m.atomic(command, "existing", 0o755)
        m.install_pnpm()
        self.assertEqual(command.read_text(), "existing")
        self.assertFalse(self.calls)

    def test_new_install_local_and_switch(self):
        m = self.m
        m.check_port = lambda _: None
        m.prerequisites = lambda caddy: None
        m.binaries = lambda: None
        m.registry = lambda version: {"version": "test-version"}
        m.install_dsh = lambda cfg, pkg: None
        m.atomic(m.RUNTIME / "login-url", "http://127.0.0.1:3080/?token=" + "x" * 36 + "\n")
        # Answers: install, run as root, no domain, confirm, do not show the link.
        with patch.object(shutil, "which", return_value=None), \
                patch("builtins.input", side_effect=["", "", "n", "y", "n"]):
            m.install()
        local = m.load()
        self.assertEqual(local, dict(self.c, domain=""))
        self.assertNotIn("dsh-oneclick", m.CADDY.read_text())
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_DOMAIN=localhost\n")
        self.assertEqual(m.CLI.read_text(), BODY)
        self.assertTrue(os.access(m.CLI, os.X_OK))
        self.assertEqual(json.loads(m.CONFIG.read_text()), local)

        m.apply(local, self.c)
        self.assertEqual(m.load(), self.c)
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_DOMAIN=dsh.example.org\n")
        self.assertIn("reverse_proxy 127.0.0.1:3080", m.SITE.read_text())
        self.assertEqual(self.env("User"), "root")
        nonroot = dict(self.c, root=False)
        m.apply(self.c, nonroot)
        self.assertEqual(self.env("User"), "dsh-web")
        self.assertIn("ReadWritePaths=-/run/dsh-web", m.UNIT.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        m.apply(nonroot, dict(nonroot, domain=""))
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertNotIn(m.IMPORT, m.CADDY.read_text())
        self.assertFalse(m.SITE.exists())

    def test_menu_domain_toggle(self):
        m = self.m
        m.apply(None, dict(self.c, domain=""))
        m.package_version = lambda c: "test"
        m.prerequisites = lambda caddy: None
        # 6 enable: domain, DNS ready, apply; 6 disable: apply; exit. No login link exists here.
        with patch("builtins.input", side_effect=["6", "dsh.example.org", "", "y",
                                                  "6", "y", "0"]):
            m.menu()
        self.assertEqual(m.load(), dict(self.c, domain=""))
        self.assertFalse(m.SITE.exists())
        self.assertIn(("systemctl", "reload", "caddy"), self.calls)

    def test_invalid_caddy_restores_without_restart(self):
        m = self.m
        m.apply(None, self.c)
        self.calls.clear()
        before = m.SITE.read_bytes()
        saved = m.run

        def reject(*args, **kwargs):
            if args[0] == "caddy":
                raise m.Problem("invalid")
            return saved(*args, **kwargs)
        m.run = reject
        with redirect_stderr(io.StringIO()), self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, domain="new.example.org"))
        self.assertEqual(m.SITE.read_bytes(), before)
        self.assertNotIn(("systemctl", "restart", m.WEB), self.calls)

    def test_validation(self):
        m = self.m
        for bad in ["*.example.net", "https://host.xyz", "a.com:345", "127.0.0.1",
                    "bad_example.org", "xyz.org\n}", "host..net"]:
            with self.assertRaises(m.Problem):
                m.hostname(bad)
        with self.assertRaises(m.Problem):
            m.validate(dict(self.c, release="releases/.."))
        with self.assertRaises(m.Problem):
            m.validate(dict(self.c, domain=None))
        with self.assertRaises(m.Problem):
            m.caddyfile(self.original, "other.example.net")

    def test_domain_change(self):
        m = self.m
        m.apply(None, self.c)
        m.apply(self.c, dict(self.c, domain="updated.example.net"))
        self.assertIn("updated.example.net {", m.SITE.read_text())
        self.assertNotIn("dsh.example.org", m.SITE.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)

    def test_rollback_and_preserve_data(self):
        m = self.m
        m.apply(None, self.c)
        old = {p: p.read_bytes() for p in m.protected_paths() if p.exists()}
        with redirect_stderr(io.StringIO()), patch.object(m, "wait_ready", side_effect=m.Problem("failed")), \
                self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, root=False, domain="changed.example.net"))
        self.assertEqual(old, {p: p.read_bytes() for p in m.protected_paths() if p.exists()})
        m.atomic(m.DATA / "workspace/example", "preserve")
        with patch("builtins.input", side_effect=["y", ""]):
            self.assertTrue(m.uninstall(self.c))
        self.assertTrue((m.DATA / "workspace/example").exists())
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertFalse(m.CLI.exists())
        self.assertFalse(m.SITE.exists())


HOST = config()["domain"]
TOKEN = "x" * 36


class Upstream(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.headers.get("Host") == HOST else 403)
        self.send_header("Set-Cookie", "dsh-auth-test=value; Path=/; HttpOnly; SameSite=Strict")
        self.end_headers()

    def log_message(self, *args):
        pass


@unittest.skipUnless(shutil.which("caddy") and shutil.which("node"), "caddy and node required")
class LiveTests(unittest.TestCase):
    def setUp(self):
        self.m = manager()
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)
        self.login = self.d / "login-url"
        self.entry = self.d / "entry.mjs"
        self.entry.write_text(self.m.ENTRY.replace("/run/dsh-web/login-url", str(self.login)))
        mock = self.d / "mock"
        mock.write_text("#!/bin/sh\necho \"dsh web: $MOCK_ORIGIN/?token=" + TOKEN + "\"\nexec sleep 60\n")
        mock.chmod(0o700)
        self.env = {**os.environ, "HOME": tmp.name, "DSH_BIN": str(mock)}

    def start(self, *command, **env):
        p = subprocess.Popen(command, env={**self.env, **env},
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(p.wait, 5)
        self.addCleanup(p.terminate)

    def link(self, domain, origin):
        self.start("node", self.entry, DSH_DOMAIN=domain, MOCK_ORIGIN=origin)
        for _ in range(50):
            if self.login.exists():
                self.assertEqual(self.login.stat().st_mode & 0o777, 0o600)
                return self.login.read_text().strip()
            time.sleep(.05)
        self.fail("no login link")

    def test_login_link(self):
        self.assertEqual(self.link("localhost", "http://127.0.0.1:3080"),
                         "http://127.0.0.1:3080/?token=" + TOKEN)

    def test_domain_login_link(self):
        self.assertEqual(self.link(HOST, "https://" + HOST), f"https://{HOST}/?token=" + TOKEN)

    def test_site(self):
        upstream = http.server.HTTPServer(("127.0.0.1", 0), Upstream)
        self.addCleanup(upstream.server_close)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.shutdown)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        site = self.m.render_site(config()).replace(HOST + " {", f"http://{HOST}:{port} {{\n bind 127.0.0.1")
        caddyfile = self.d / "Caddyfile"
        caddyfile.write_text("{\nadmin off\n}\n" + site.replace(":3080", f":{upstream.server_port}"))
        self.start("caddy", "run", "--config", caddyfile)
        for _ in range(50):
            time.sleep(.05)
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
            try:
                conn.request("GET", "/", headers={"Host": HOST})
                resp = conn.getresponse()
                break
            except OSError:
                continue
            finally:
                conn.close()
        self.assertEqual(resp.status, 200)
        self.assertIn("Secure", resp.getheader("Set-Cookie"))
        self.assertEqual(resp.getheader("Referrer-Policy"), "no-referrer")
        self.assertEqual(resp.getheader("Cache-Control"), "private, no-store")


if __name__ == "__main__":
    unittest.main()
