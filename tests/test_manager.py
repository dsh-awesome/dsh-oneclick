"""Offline tests. Every managed path, package operation and service is isolated."""
import copy
import io
from contextlib import redirect_stdout, redirect_stderr
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

SCRIPT = Path(__file__).resolve().parents[1] / "dsh.sh"
BODY = SCRIPT.read_text().split("<<'DSH_MANAGER_PY'\n", 1)[1].split("\nDSH_MANAGER_PY\n")[0]


def manager():
    m = types.ModuleType("manager")
    m.__file__ = str(SCRIPT)
    exec(compile(BODY, m.__file__, "exec"), vars(m))
    return m


def config():
    return dict(root=True, remote=True, ssl=True, port=443, cert="alpn", sso=True, domain="dsh.example.org", issuer="https://id.example.org",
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
        for name in ("APP", "DATA", "SSO", "CONFIG", "DOMAIN_ENV", "UNITS", "LEGACY_MAIN",
                     "LEGACY_SITE", "CLI", "BACKUPS", "RUNTIME"):
            setattr(m, name, self.prefix / str(getattr(m, name))[1:])
        m.__file__ = str(self.prefix / "manager.py")
        Path(m.__file__).write_text(BODY)
        self.original = "other.example.net {\n\trespond 404\n}\n"
        m.atomic(m.LEGACY_MAIN, self.original)
        self.calls = []
        m.run = lambda *a, **kw: self.calls.append(a) or 0
        m.active = lambda *a: True
        m.wait_ready = lambda c: None
        m.wait_gateway = lambda c, pending=False: None
        m.local_addresses = lambda: ["192.0.2.1"]
        m.prerequisites = lambda: None
        m.binaries = lambda c: None
        m.check_port = lambda *a, **kw: None
        m.pwd = types.SimpleNamespace(getpwnam=lambda _: types.SimpleNamespace(pw_gid=os.getgid()))
        raw = m.atomic
        m.atomic = lambda path, data, mode=0o600, owner=None: raw(path, data, mode)
        self.c = config()

    def tearDown(self):
        self.assertEqual(self.m.LEGACY_MAIN.read_text(), self.original)
        self.assertFalse(any("caddy" in call for call in self.calls))

    def test_syntax(self):
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        output = subprocess.check_output(["bash", str(SCRIPT), "--help"], text=True)
        self.assertIn("dshctl", output)
        if shutil.which("node"):
            subprocess.run(["node", "--input-type=module", "--check"], input=self.m.ENTRY,
                           text=True, check=True)
        if shutil.which("caddy"):
            subprocess.run(["caddy", "adapt", "--config", "-", "--adapter", "caddyfile"],
                           input=self.m.render_site(self.c), text=True, check=True, stdout=subprocess.DEVNULL)

    def test_pnpm_repair_on_current_release(self):
        m = self.m
        m.apply(None, dict(self.c, remote=False, sso=False))
        m.package_version = lambda c: "test"
        m.get_package = lambda: {"version": "test"}
        m.atomic(m.APP / "node/bin/node", "", 0o755)
        self.calls.clear()

        def unpack(*args):
            self.assertEqual(args[0], "tar")
            m.atomic(Path(args[-1]) / "package/bin/pnpm.mjs", "#!/usr/bin/env node\n", 0o755)

        with patch.object(m, "download") as download, patch.object(m, "run", side_effect=unpack), \
                patch("builtins.input", side_effect=["3", "y", "3", "0"]):
            m.menu()
        download.assert_called_once()
        path = m.read_env(m.unit(m.WEB), "Environment=PATH")
        self.assertEqual(shutil.which("pnpm", path=path), str(m.APP / "node/bin/pnpm"))

    def test_pnpm_preserves_existing_command(self):
        m = self.m
        command = m.APP / "node/bin/pnpm"
        m.atomic(command, "existing", 0o755)
        m.install_pnpm()
        self.assertEqual(command.read_text(), "existing")
        self.assertFalse(self.calls)

    def test_new_install_local_and_switch(self):
        m = self.m
        local = self.run_install(["", "", "n", "y", "n"])
        self.assertTrue(local["root"])
        self.assertFalse(local["sso"])
        self.assertFalse(m.gateway().exists())
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_ORIGIN=http://127.0.0.1:3080\nDSH_SSO=0\n")
        self.assertEqual(m.CLI.read_text(), BODY)
        self.assertTrue(os.access(m.CLI, os.X_OK))
        m.apply(local, self.c)
        self.assertEqual(m.load(), self.c)
        self.assertNotIn(self.c["secret"], m.CONFIG.read_text())
        self.assertEqual((m.SSO / "client-secret").stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.c["secret"], m.site().read_text())
        self.assertIn("User=root", m.unit(m.WEB).read_text())
        nonroot = dict(self.c, root=False)
        m.apply(self.c, nonroot)
        self.assertIn("User=dsh-web", m.unit(m.WEB).read_text())
        self.assertIn("ReadWritePaths=-/run/dsh-web", m.unit(m.WEB).read_text())

    def test_sso_interactive_and_offline_metadata(self):
        m = self.m
        new = dict(root=False, remote=True, ssl=True, sso=True, domain="dsh.example.org", port=443, cert="alpn", release="app")
        answers = ["https://id.example.org", "app-id", "one@example.org"]
        metadata = dict(issuer=answers[0], authorization_endpoint=answers[0] + "/auth",
                        token_endpoint=answers[0] + "/token", jwks_uri=answers[0] + "/keys",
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
        before = m.site().read_bytes()
        saved = m.run

        def reject(*args, **kwargs):
            if m.binary() in args:
                raise m.Problem("invalid")
            return saved(*args, **kwargs)
        m.run = reject
        with redirect_stderr(io.StringIO()), self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, domain="new.example.org"))
        self.assertEqual(m.site().read_bytes(), before)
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
        self.assertIn(r"user@example\.net", m.site().read_text())
        before = copy.deepcopy(new)
        with patch("builtins.input", side_effect=["d", "2"]):
            m.manage_users(new)
        new["domain"] = "updated.example.net"
        m.apply(before, new)
        self.assertNotIn("two@", m.site().read_text())
        self.assertNotIn("two@", (m.SSO / "allowed-emails").read_text())
        self.assertIn("https://updated.example.net/oauth2/callback", m.unit(m.AUTH).read_text())
        self.assertNotIn("dsh.example.org", m.site().read_text())
        with patch("builtins.input", return_value="d"), self.assertRaises(m.Problem):
            m.manage_users(dict(self.c, emails=["last@example.com"]))

    def run_install(self, answers):
        m = self.m
        m.install_dsh = Mock()
        m.get_package = lambda: {"version": "test"}
        with patch.object(shutil, "which", return_value=None), patch("builtins.input", side_effect=answers), \
                patch.object(m.getpass, "getpass", return_value="dummy"), patch.object(m, "discovery"):
            m.install()
        return m.load()

    def test_install_defaults_dns_retry_then_tls_retry(self):
        m = self.m
        checked = []
        def probe(c, pending=False):
            checked.append(pending)
            if pending:
                self.assertIn("respond 503", m.site().read_text())
                self.assertNotIn("reverse_proxy", m.site().read_text())
            if len(checked) == 1:
                raise m.GatewayError("timeout")
        m.wait_gateway = probe
        responses = [socket.gaierror("no record")] + [[(None, None, None, None, ("192.0.2.1", 0))]] * 2
        with patch.object(m.socket, "getaddrinfo", side_effect=responses), redirect_stderr(io.StringIO()):
            c = self.run_install(["", "", "", "", "dsh.example.org", "", "", "1", "",
                                  "", "https://id.example.org", "client", "user@example.org", "y", "1", "", "y"])
        self.assertTrue(c["remote"] and c["ssl"] and c["sso"])
        self.assertEqual(m.origin(c), "https://dsh.example.org")
        self.assertEqual(checked, [True, True, False])
        self.assertEqual(m.install_dsh.call_count, 1)
        self.assertIn(("systemctl", "reload", m.GATE), self.calls)

    def test_tls_failure_back_to_custom_port(self):
        m = self.m
        m.wait_gateway = Mock(side_effect=[m.GatewayError("failed"), None, None])
        with patch.object(m, "check_dns"), redirect_stderr(io.StringIO()):
            c = self.run_install(["", "", "", "", "old.example.org", "", "", "n", "y", "2",
                                  "", "new.example.org", "8443", "2", "", "y", "n"])
        self.assertEqual(m.origin(c), "https://new.example.org:8443")
        self.assertFalse(c["sso"])
        self.assertIn("alt_tlsalpn_port 8443", m.site().read_text())
        self.assertIn("disable_http_challenge", m.site().read_text())
        self.assertEqual(m.install_dsh.call_count, 1)

    def test_tls_cancel_restores_active_config(self):
        m = self.m
        m.apply(None, self.c)
        self.calls.clear()
        protected = {p: p.read_bytes() for p in m.protected_paths() if p.exists()}
        m.wait_gateway = Mock(side_effect=m.GatewayError("invalid certificate"))
        with patch("builtins.input", side_effect=["y", "0"]), redirect_stderr(io.StringIO()):
            self.assertFalse(m.apply_interactive(self.c, dict(self.c, domain="new.example.org")))
        self.assertEqual({p: p.read_bytes() for p in m.protected_paths() if p.exists()}, protected)
        self.assertEqual(m.load(), self.c)
        self.assertIn(("systemctl", "start", m.GATE), self.calls)
        self.assertNotIn(("systemctl", "disable", "--now", m.WEB), self.calls)

    def test_install_http_ip_sso(self):
        m = self.m
        with patch.object(m, "check_dns", side_effect=AssertionError):
            c = self.run_install(["", "n", "", "n", "", "", "", "", "https://id.example.org",
                                  "client", "user@example.org", "y"])
        self.assertTrue(c["sso"])
        self.assertEqual(m.callback(c), "http://192.0.2.1:8080/oauth2/callback")
        auth = m.unit(m.AUTH).read_text()
        self.assertIn("--redirect-url=" + m.callback(c), auth)
        self.assertIn("--cookie-secure=false", auth)
        self.assertNotIn("__Host-", auth)
        self.assertNotIn("; Secure", m.site().read_text())
        self.assertIn("auto_https off", m.site().read_text())
        self.assertIn("DSH_SSO=1", m.DOMAIN_ENV.read_text())
        with self.assertRaises(m.Problem):
            m.login(c)

    def test_install_http_token_after_port_conflict(self):
        m = self.m
        m.check_port = Mock(side_effect=[None, m.Problem("occupied"), None, None])
        c = self.run_install(["", "", "", "n", "test.example.org", "8080", "y",
                              "", "test.example.org", "9000", "n", "y", "n"])
        self.assertEqual(m.origin(c), "http://test.example.org:9000")
        self.assertFalse(c["sso"])
        self.assertFalse(m.unit(m.AUTH).exists())
        self.assertNotIn("entry.sock", m.site().read_text())
        self.assertNotIn("4180", m.site().read_text())
        self.assertIn("DSH_SSO=0", m.DOMAIN_ENV.read_text())

    def test_custom_port_ssl_and_isolation(self):
        m = self.m
        c = dict(self.c, port=8443, cert="http")
        m.check_port = Mock()
        m.check_ports(c, None)
        self.assertEqual([call.args[0] for call in m.check_port.call_args_list], [8443, 80, 4180])
        m.apply(None, c)
        self.assertEqual(m.callback(c), "https://dsh.example.org:8443/oauth2/callback")
        self.assertIn(m.callback(c), m.unit(m.AUTH).read_text())
        self.assertIn("--cookie-name=__Host-dsh_sso --cookie-secure=true", m.unit(m.AUTH).read_text())
        self.assertIn("disable_tlsalpn_challenge", m.site().read_text())
        self.assertIn("admin unix//run/dsh-caddy/admin.sock", m.site().read_text())
        self.assertNotIn("2019", m.site().read_text())
        unit = m.unit(m.GATE).read_text()
        self.assertIn("User=dsh-caddy", unit)
        self.assertIn(str(m.binary()), unit)
        self.assertIn("XDG_DATA_HOME=", unit)
        self.assertIn("XDG_CONFIG_HOME=", unit)
        self.assertIn("CAP_NET_BIND_SERVICE", unit)
        self.assertNotIn("/etc/caddy", unit)
        m.check_port.reset_mock()
        m.check_ports(dict(c, cert="manual"), c)
        m.check_port.assert_not_called()

    def test_ipv6_and_invalid_settings(self):
        m = self.m
        c = dict(self.c, ssl=False, port=80, domain="", ip="2001:db8::1")
        m.validate(c)
        self.assertEqual(m.callback(c), "http://[2001:db8::1]/oauth2/callback")
        for bad in (dict(c, ssl=True, port=443), dict(c, ip="0.0.0.0"), dict(c, ip="bad"),
                    dict(c, port=443), dict(c, remote=False), dict(self.c, port=80)):
            with self.assertRaises(m.Problem):
                m.validate(bad)
        for port in (0, -1, True, 3080, 4180, 65536):
            with self.assertRaises(m.Problem):
                m.validate(dict(self.c, port=port))

    def test_menu_toggle_preserves_sso_credentials(self):
        m = self.m
        c = dict(self.c, port=8000, ssl=False)
        m.apply(None, c)
        m.package_version = lambda c: "test"
        with patch("builtins.input", side_effect=["8", "y", "n", "10", "y", "n", "0"]):
            m.menu()
        local = m.load()
        self.assertFalse(local["remote"] or local["sso"])
        self.assertFalse(m.unit(m.GATE).exists())
        self.assertFalse(m.unit(m.AUTH).exists())
        self.assertFalse(m.site().exists())
        for unit in (m.GATE, m.AUTH):
            self.assertIn(("systemctl", "disable", "--now", unit), self.calls)
        self.assertEqual(local["secret"], c["secret"])
        with patch("builtins.input", side_effect=["10", "", c["domain"], "", "", "y", "n", "0"]):
            m.menu()
        self.assertEqual(m.origin(m.load()), m.origin(c))
        self.assertFalse(m.load()["sso"])
        self.assertNotIn("4180", m.site().read_text())
        self.assertNotIn("entry.sock", m.site().read_text())

    def test_no_touch_unrelated_service(self):
        m = self.m
        m.atomic(m.unit(m.GATE), "unrelated unit")
        with self.assertRaises(m.Problem):
            m.apply(None, self.c)
        self.assertEqual(m.unit(m.GATE).read_text(), "unrelated unit")
        self.assertFalse(m.site().exists())
        self.assertFalse(any(a[0] == "systemctl" and a[1] != "show" for a in self.calls))

    def test_private_caddy_uninstall_after_remote_disabled(self):
        m = self.m
        m.atomic(m.gateway() / ".oneclick", m.MANAGED)
        m.atomic(m.binary(), "caddy")
        m.atomic(m.gateway() / "data/caddy/local", "state")
        m.atomic(m.gateway() / "notes", "keep")
        m.apply(None, dict(self.c, cert="manual"), pem=(b"fake cert", b"fake key"))
        local = dict(m.load(), remote=False, sso=False)
        m.apply(m.load(), local)
        self.assertTrue((m.gateway() / "privkey.pem").exists())
        with patch("builtins.input", side_effect=["y", ""]):
            self.assertTrue(m.uninstall(local))
        self.assertEqual([p.name for p in m.gateway().iterdir()], ["notes"])

    def test_rejected_sso_input_does_not_poison_token_mode(self):
        m = self.m
        c = dict(remote=True, domain="example.org", port=8080, ssl=False, root=False, release="app")
        with patch("builtins.input", side_effect=["", "https://id.example.org", "id", "bad!", "", "n"]), \
                patch.object(m.getpass, "getpass", return_value="dummy"):
            m.select_sso(c, None)
        m.validate(c)
        self.assertFalse(c["sso"])
        self.assertNotIn("secret", c)
        self.assertNotIn("issuer", c)

    def test_legacy_adoption(self):
        m = self.m
        m.write_settings(self.c, False)
        m.CONFIG.unlink()
        m.unit(m.GATE).unlink()
        m.CLI.unlink()
        m.atomic(m.APP / "node/bin/node", "placeholder")
        m.atomic(m.APP / "app/node_modules/@deepseek-ai/dsh/package.json", '{"version":"test"}')
        m.atomic(m.DOMAIN_ENV, "DSH_DOMAIN=dsh.example.org\n")
        # Replace the temporary installation prefix with the historical executable paths.
        u = m.unit(m.WEB)
        u.write_text(u.read_text().replace(str(m.APP), "/opt/dsh-web"))
        c = m.legacy()
        m.atomic(m.LEGACY_SITE, "old site")
        with self.assertRaises(m.Problem):
            m.migrate(c)
        self.assertEqual(m.LEGACY_SITE.read_text(), "old site")
        m.LEGACY_SITE.unlink()
        with patch("builtins.input", side_effect=["y", "n", "y"]):
            self.assertTrue(m.migrate(c))
        self.assertFalse(m.load()["remote"])
        self.assertEqual(m.load()["secret"], c["secret"])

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
        self.assertFalse(m.CLI.exists())
        self.assertFalse(m.site().exists())


if __name__ == "__main__":
    unittest.main()
