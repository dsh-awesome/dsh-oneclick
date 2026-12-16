"""Offline tests. Every managed path, package operation and service is isolated."""
import ast
import copy
import io
from contextlib import redirect_stdout, redirect_stderr
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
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
    return dict(root=True, sso=True, domain="dsh.example.org", issuer="https://id.example.org",
                emails=["one+test@example.org", "two@example.net"], client_id="test-app",
                secret="dummy-not-a-real-key", release="app")


class ManagerTests(unittest.TestCase):
    def setUp(self):
        suppress = redirect_stdout(io.StringIO())
        suppress.__enter__()
        self.addCleanup(suppress.__exit__, None, None, None)
        m = self.m = manager()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.prefix = Path(tmp.name)
        for name in ("APP", "DATA", "SSO", "CONFIG", "DOMAIN_ENV", "UNITS", "CADDY",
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
        m.pwd = types.SimpleNamespace(getpwnam=lambda _: types.SimpleNamespace(pw_gid=os.getgid()))
        raw = m.atomic
        m.atomic = lambda path, data, mode=0o600, owner=None: raw(path, data, mode)
        self.c = config()

    def test_syntax(self):
        ast.parse(BODY, feature_version=(3, 9))
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        output = subprocess.check_output(["bash", str(SCRIPT), "--help"], text=True)
        self.assertIn("dshctl", output)
        if shutil.which("node"):
            subprocess.run(["node", "--input-type=module", "--check"], input=self.m.ENTRY,
                           text=True, check=True)

    def test_new_install_local_and_switch(self):
        m = self.m
        m.check_port = lambda _: None
        m.prerequisites = lambda enabled: None
        m.binaries = lambda enabled: None
        m.get_package = lambda: {"version": "test-version"}
        m.install_dsh = lambda cfg, pkg: None
        with patch.object(shutil, "which", return_value=None), patch("builtins.input", side_effect=["", "", "n", "y", "n"]):
            m.install()
        local = m.load()
        self.assertTrue(local["root"])
        self.assertFalse(local["sso"])
        self.assertNotIn("dsh-oneclick", m.CADDY.read_text())
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_DOMAIN=localhost\n")
        self.assertEqual(m.CLI.read_text(), BODY)
        self.assertTrue(os.access(m.CLI, os.X_OK))
        m.apply(local, self.c)
        self.assertEqual(m.load(), self.c)
        self.assertNotIn(self.c["secret"], m.CONFIG.read_text())
        self.assertEqual((m.SSO / "client-secret").stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.c["secret"], m.SITE.read_text())
        self.assertIn("User=root", m.unit(m.WEB).read_text())
        nonroot = dict(self.c, root=False)
        m.apply(self.c, nonroot)
        self.assertIn("User=dsh-web", m.unit(m.WEB).read_text())
        self.assertIn("ReadWritePaths=-/run/dsh-web", m.unit(m.WEB).read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        m.apply(nonroot, dict(nonroot, sso=False))
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertNotIn(m.IMPORT, m.CADDY.read_text())
        self.assertFalse(m.SITE.exists())
        self.assertIn(("systemctl", "disable", "--now", m.AUTH), self.calls)

    def test_sso_interactive_and_offline_metadata(self):
        m = self.m
        new = dict(root=False, sso=True, release="app")
        answers = ["dsh.example.org", "https://id.example.org", "app-id", "one@example.org"]
        metadata = dict(issuer=answers[1], authorization_endpoint=answers[1] + "/auth",
                        token_endpoint=answers[1] + "/token", jwks_uri=answers[1] + "/keys",
                        code_challenge_methods_supported=["S256"])
        with patch("builtins.input", side_effect=answers), patch.object(m.getpass, "getpass", return_value="dummy"), \
                patch.object(m, "fetch_json", return_value=metadata):
            m.configure_sso(new)
        m.apply(None, new)
        self.assertEqual(m.load(), new)
        self.assertEqual((m.SSO / "cookie-secret").stat().st_size, 32)
        with patch.object(m, "fetch_json", return_value=dict(metadata, issuer="https://other.example.org")), \
                self.assertRaises(m.Problem):
            m.discovery(new)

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
        self.assertEqual(m.emails("Alice+1@Example.ORG，b@test.org, alice+1@example.org"),
                         ["alice+1@example.org", "b@test.org"])
        for bad in ["*.example.net", "https://host.xyz", "a.com:345", "127.0.0.1",
                    "bad_example.org", "xyz.org\n}", "host..net"]:
            with self.assertRaises(m.Problem):
                m.hostname(bad)
        for bad in ["", "*@example.net", "a@y.net,wrong", "user@a.b;foo", "u@x..org"]:
            with self.assertRaises(m.Problem):
                m.emails(bad)
        for bad in ["http://id.example.org", "https://id.example.net/?bad=x",
                    "https://user@id.example.net", "https://id.example.net\nEXTRA=1"]:
            with self.assertRaises(m.Problem):
                m.issuer(bad)
        self.assertEqual(m.issuer("https://id.example.org/realms/dsh"), "https://id.example.org/realms/dsh")
        with self.assertRaises(m.Problem):
            m.validate(dict(self.c, release="releases/.."))

    def test_emails_and_domain(self):
        m = self.m
        m.apply(None, self.c)
        new = copy.deepcopy(self.c)
        with patch("builtins.input", side_effect=["a", "user@example.net,USER@example.net"]):
            m.manage_users(new)
        m.apply(self.c, new)
        self.assertEqual(len(m.load()["emails"]), 3)
        self.assertIn(r"user@example\.net", m.SITE.read_text())
        before = copy.deepcopy(new)
        with patch("builtins.input", side_effect=["d", "2"]):
            m.manage_users(new)
        new["domain"] = "updated.example.net"
        m.apply(before, new)
        self.assertNotIn("two@", m.SITE.read_text())
        self.assertNotIn("two@", (m.SSO / "allowed-emails").read_text())
        self.assertIn("https://updated.example.net/oauth2/callback", m.unit(m.AUTH).read_text())
        self.assertNotIn("dsh.example.org", m.SITE.read_text())
        with patch("builtins.input", return_value="d"), self.assertRaises(m.Problem):
            m.manage_users(dict(self.c, emails=["last@example.com"]))

    def test_legacy_adoption(self):
        m = self.m
        m.write_settings(self.c, False)
        m.CONFIG.unlink()
        m.CLI.unlink()
        m.atomic(m.APP / "node/bin/node", "placeholder")
        m.atomic(m.APP / "app/node_modules/@deepseek-ai/dsh/package.json", '{"version":"test"}')
        m.atomic(m.CADDY, self.original + m.render_site(self.c).split("\n", 1)[1])
        # Replace the temporary installation prefix with the historical executable paths.
        u = m.unit(m.WEB)
        u.write_text(u.read_text().replace(str(m.APP), "/opt/dsh-web"))
        c = m.legacy()
        self.assertEqual(c, self.c)
        m.apply(c, c, adopt=True)
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        self.assertEqual(m.load(), c)
        with self.assertRaises(m.Problem):
            m.caddyfile(self.original, "other.example.net", True)
        with self.assertRaises(m.Problem):
            m.caddyfile(self.original, "other.example.net")

    def test_rollback_and_preserve_data(self):
        m = self.m
        m.apply(None, self.c)
        old = {p: p.read_bytes() for p in m.protected_paths() if p.exists()}
        with redirect_stderr(io.StringIO()), patch.object(m, "wait_ready", side_effect=m.Problem("failed")), self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, root=False, domain="changed.example.net"))
        self.assertEqual(old, {p: p.read_bytes() for p in m.protected_paths() if p.exists()})
        m.atomic(m.DATA / "workspace/example", "preserve")
        with patch("builtins.input", side_effect=["y", ""]):
            self.assertTrue(m.uninstall(self.c))
        self.assertTrue((m.DATA / "workspace/example").exists())
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertFalse(m.CLI.exists())
        self.assertFalse(m.SITE.exists())

    @unittest.skipUnless(shutil.which("caddy"), "caddy not installed")
    def test_real_caddy_parser(self):
        m = self.m
        m.apply(None, self.c)
        data = json.loads(subprocess.check_output(["caddy", "adapt", "--config", m.CADDY,
                                                   "--adapter", "caddyfile"]))
        conf = json.dumps(data)
        self.assertIn('"Location": ["/oauth2/start?rd=/"]', conf)
        self.assertIn("unix//run/dsh-web/entry.sock", conf)
        self.assertIn("127.0.0.1:4180", conf)
        self.assertIn("127.0.0.1:3080", conf)


if __name__ == "__main__":
    unittest.main()
