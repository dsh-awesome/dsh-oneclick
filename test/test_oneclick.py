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
    return dict(root=True, domain="dsh.example.org", https=True, release="app")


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
                     "CADDY_UNIT", "CADDY_RUNTIME_UNIT", "CADDY_MASK",
                     "CADDY_KEY", "CADDY_REPO", "SITE", "CLI", "BACKUPS", "RUNTIME"):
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
        self.assertIn("--silent --caddy-only", output)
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
            for invalid in [dict(package, name="other"), dict(package, dist={}),
                            dict(package, version="latest")]:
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

    def test_silent_http_domain_install(self):
        m = self.m
        m.check_port = lambda _: None
        m.binaries = lambda: None
        m.install_dsh = lambda cfg, pkg: None
        m.registry = lambda version: {"version": "0.3.0-rc.3"}
        opts = m.silent_options(["--silent", "--user", "root", "--domain", HOST, "--http"])
        with patch.object(shutil, "which", return_value=None), patch.object(m, "prerequisites") as deps:
            m.install(opts)
            deps.assert_called_once_with(True)
        self.assertEqual(m.load(), dict(self.c, https=False))
        self.assertIn("http://" + HOST + " {", m.SITE.read_text())
        self.assertNotIn("Secure", m.SITE.read_text())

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
            self.assertEqual(m.load(), dict(self.c, domain="", https=False))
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
            self.assertEqual(info, dict(user="root", domain="", https=False, version="0.3.0-rc.3"))
            m.sys.argv = ["dshctl", "--silent", "--configure", "--user", "dsh-web", "--if-match", revision]
            m.main()
            self.assertEqual(self.env("User"), "dsh-web")
            with self.assertRaises(m.StaleConfig):
                m.main()
            m.sys.argv = ["dsh.sh", "--silent", "--caddy-only"]
            before = m.CONFIG.read_bytes()
            with patch.object(m, "install_caddy") as install:
                m.main()
                install.assert_called_once_with()
            self.assertEqual(m.CONFIG.read_bytes(), before)

    def test_caddy_only_rejects_dsh_settings(self):
        for extra in [["--configure"], ["--if-match", ""], ["--user", "root"], ["--local"],
                      ["--domain", ""], ["--http"], ["--version", "latest"]]:
            with self.subTest(extra=extra), self.assertRaises(self.m.Problem):
                self.m.silent_options(["--silent", "--caddy-only", *extra])

    def test_caddy_only_installs_the_system_service_without_dsh(self):
        m = self.m
        m.CADDY.unlink()

        def run(*args, **kwargs):
            self.calls.append(args)
            if args[:2] == ("systemctl", "show"):
                return "caddy" if args[4] == "User" else ""
            if args[0] == "gpg":
                Path(args[-2]).write_bytes(b"key")
            if args[0] == "apt-get" and args[-1] == "caddy":
                m.atomic(m.CADDY, self.original)

        m.run = run
        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port") as port, \
                patch.object(m, "download") as download:
            m.install_caddy()
            download.assert_called_once()
            self.assertEqual(download.call_args.args[2], m.CADDY_KEY_SHA256)
            self.assertEqual(m.CADDY_KEY.read_bytes(), b"key")
            self.assertEqual([c.args[0] for c in port.call_args_list], [80, 2019])
        self.assertEqual([c[5:] for c in self.calls if c[0] == "apt-get" and c[3] == "install"],
                         [("ca-certificates", "curl", "gnupg"),
                          ("-o", "Dpkg::Options::=--force-confmiss", "caddy")])
        self.assertEqual(self.calls[-2:], [
            ("runuser", "-u", "caddy", "--", "caddy", "validate", "--config", m.CADDY,
             "--adapter", "caddyfile"),
            ("systemctl", "enable", "--now", "caddy"),
        ])
        self.assertEqual(m.CADDY.read_text(), self.original)
        for path in [m.APP, m.CONFIG, m.UNIT, m.DOMAIN_ENV, m.SITE, m.CLI, m.DATA]:
            self.assertFalse(path.exists())

    def test_caddy_only_reinstalls_with_saved_sites_and_package_mask(self):
        m = self.m
        m.atomic(m.CADDY_REPO, "repo")
        m.atomic(m.SITE, "saved site")
        original = self.original + m.IMPORT + "\n"
        m.atomic(m.CADDY, original, 0o640)
        m.CADDY_UNIT.parent.mkdir(parents=True)
        m.CADDY_UNIT.symlink_to("/dev/null")
        m.atomic(m.CADDY_MASK, "")

        def run(*args, **kwargs):
            self.calls.append(args)
            if args[:2] == ("systemctl", "show"):
                return "caddy" if args[4] == "User" else str(m.CADDY_UNIT)
            if args[0] == "apt-get" and args[-1] == "caddy":
                self.assertEqual(self.calls[-2], ("systemctl", "mask", "--runtime", "caddy.service"))
                self.assertIn("Dpkg::Options::=--force-confold", args)
                self.assertEqual(next(m.BACKUPS.glob("*/Caddyfile")).read_text(), original)
                m.atomic(m.CADDY, "package default", 0o644)
            if "validate" in args:
                self.assertEqual(m.CADDY.read_text(), original)
                self.assertEqual(m.CADDY.stat().st_mode & 0o777, 0o640)

        m.run = run
        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port") as port:
            m.install_caddy()
            port.assert_called_once_with(2019)
        self.assertEqual(m.CADDY.read_text(), original)
        self.assertEqual(m.SITE.read_text(), "saved site")
        self.assertIn(("systemctl", "unmask", "--runtime", "caddy.service"), self.calls)
        self.assertIn("validate", self.calls[-2])
        self.assertEqual(self.calls[-1], ("systemctl", "enable", "--now", "caddy"))

    def test_caddy_only_restores_config_and_removes_runtime_mask_on_apt_failure(self):
        m = self.m
        m.atomic(m.CADDY_REPO, "repo")

        def apt(*args):
            if args[-1] == "caddy":
                m.CADDY.unlink()
                raise m.Problem("apt error")

        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port"), \
                patch.object(m, "apt", apt), self.assertRaisesRegex(m.Problem, "apt error"):
            m.install_caddy()
        self.assertEqual(m.CADDY.read_text(), self.original)
        self.assertEqual(self.calls[-1], ("systemctl", "unmask", "--runtime", "caddy.service"))

    def test_caddy_only_does_not_start_with_invalid_config(self):
        m = self.m

        def run(*args, **kwargs):
            self.calls.append(args)
            if "validate" in args:
                raise subprocess.CalledProcessError(1, args)

        m.run = run
        with patch.object(shutil, "which", return_value=None), patch.object(m, "ensure_caddy"), \
                patch.object(m, "check_port"), self.assertRaises(subprocess.CalledProcessError):
            m.install_caddy()
        self.assertEqual(m.CADDY.read_text(), self.original)
        self.assertNotIn(("systemctl", "enable", "--now", "caddy"), self.calls)
        self.assertEqual(self.calls[-1], ("systemctl", "disable", "--now", "caddy"))

    def test_caddy_only_preserves_existing_installations_and_refuses_conflicts(self):
        m = self.m
        with patch.object(shutil, "which", return_value="/usr/bin/caddy"):
            m.install_caddy()
        self.assertFalse(self.calls)
        with patch.object(shutil, "which", return_value=None), patch.object(m, "prepare_caddy_repo") as repo:
            m.CADDY_UNIT.parent.mkdir(parents=True)
            m.CADDY_UNIT.symlink_to("/dev/null")
            with self.assertRaises(m.Problem):
                m.install_caddy()
            self.assertEqual(m.CADDY.read_text(), self.original)
            m.CADDY_UNIT.unlink()
            m.CADDY.unlink()
            m.CADDY.symlink_to(m.SITE)
            with self.assertRaises(m.Problem):
                m.install_caddy()
            m.CADDY.unlink()
            with patch.object(m, "run", return_value="/custom/caddy.service"), self.assertRaises(m.Problem):
                m.install_caddy()
            with patch.object(m, "check_port", side_effect=m.Problem("port")), self.assertRaises(m.Problem):
                m.install_caddy()
            repo.assert_not_called()

    def test_domain_install_protects_saved_sites_before_starting_caddy(self):
        m = self.m
        m.atomic(m.CADDY_REPO, "repo")

        def run(*args, **kwargs):
            self.calls.append(args)
            if args[:2] == ("systemctl", "show"):
                return "caddy" if args[4] == "User" else ""
            if args[0] == "apt-get" and args[-1] == "caddy":
                self.assertEqual(self.calls[-2], ("systemctl", "mask", "--runtime", "caddy.service"))
                m.atomic(m.CADDY, "default")

        m.run = run
        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port"):
            m.prerequisites(True)
        self.assertEqual(m.CADDY.read_text(), self.original)
        self.assertIn(("systemctl", "unmask", "--runtime", "caddy.service"), self.calls)
        self.assertNotIn(("systemctl", "enable", "--now", "caddy"), self.calls)

    def test_caddy_repo_rejects_unverified_key(self):
        m = self.m
        with patch.object(m, "download", side_effect=m.Problem("digest")), self.assertRaises(m.Problem):
            m.prepare_caddy_repo()
        self.assertFalse(m.CADDY_KEY.exists())
        self.assertFalse(m.CADDY_REPO.exists())

    def test_caddy_only_requires_a_running_service(self):
        m = self.m
        m.CADDY.unlink()
        m.active = lambda name: False
        with patch.object(shutil, "which", return_value=None), patch.object(m, "ensure_caddy"), \
                patch.object(m, "check_port"), self.assertRaisesRegex(m.Problem, "Caddy 未启动"):
            m.install_caddy()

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
            self.assertEqual(m.load(), dict(self.c, domain="", https=False))
            self.assertFalse(m.SITE.exists())
            deps.assert_not_called()
            edit("--domain", "new.example.org", "--user", "dsh-web")
            self.assertEqual(m.load(), dict(self.c, domain="new.example.org", root=False))
            self.assertIn("new.example.org", m.SITE.read_text())
            deps.assert_called_once_with(True)
            registry.assert_not_called()

    def test_switch_protocol_without_changing_domain(self):
        m = self.m
        m.package_version = lambda c: "0.3.0-rc.3"
        m.apply(None, self.c)
        previous = m.current_settings(self.c)
        self.assertTrue(previous["https"])
        def edit(*args):
            m.configure(m.silent_options(["--silent", "--configure", *args]))
        edit("--domain", HOST, "--http", "--if-match", previous["revision"])
        current = m.current_settings(m.load())
        self.assertFalse(current["https"])
        self.assertNotEqual(current["revision"], previous["revision"])
        self.assertIn("http://" + HOST + " {", m.SITE.read_text())
        self.assertNotIn("Secure", m.SITE.read_text())
        self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=http://{HOST}\n")
        with self.assertRaises(m.StaleConfig):
            edit("--domain", HOST, "--if-match", previous["revision"])
        edit("--user", "dsh-web")
        self.assertFalse(m.load()["https"])
        edit("--domain", HOST)
        self.assertTrue(m.load()["https"])
        self.assertIn("Secure", m.SITE.read_text())
        self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=https://{HOST}\n")
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        edit("--local")
        self.assertFalse(m.load()["https"])
        self.assertFalse(m.SITE.exists())
        with patch.object(m, "prerequisites") as deps:
            edit("--domain", HOST, "--http")
            deps.assert_called_once_with(True)
        self.assertFalse(m.load()["https"])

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
                with patch.object(m, "check_port", side_effect=m.Problem("port")), \
                        self.assertRaises(m.Problem):
                    m.install(opts)
                m.atomic(m.DATA / "workspace", "keep")
                with self.assertRaises(m.Problem):
                    m.install(opts)
                self.assertEqual((m.DATA / "workspace").read_text(), "keep")

    def test_silent_options_require_explicit_choices(self):
        for args in [["--local"], ["--user", "root"], ["--user", "root", "--local", "--http"],
                     ["--user", "other", "--local"],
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

    def test_local_readiness_does_not_require_token_login(self):
        m = self.m
        local = dict(self.c, domain="", https=False)
        with patch.object(m.http.client, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 302
            self.assertTrue(m.ready(local))
            response.status = 503
            self.assertFalse(m.ready(local))
            self.assertEqual(connection.return_value.close.call_count, 2)

    def test_pnpm_repair_on_current_release(self):
        m = self.m
        m.apply(None, dict(self.c, domain="", https=False))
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
        self.assertEqual(local, dict(self.c, domain="", https=False))
        self.assertNotIn("dsh-oneclick", m.CADDY.read_text())
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_ORIGIN=http://127.0.0.1:3080\n")
        self.assertEqual(m.CLI.read_text(), BODY)
        self.assertTrue(os.access(m.CLI, os.X_OK))
        self.assertEqual(json.loads(m.CONFIG.read_text()), local)

        m.apply(local, self.c)
        self.assertEqual(m.load(), self.c)
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_ORIGIN=https://dsh.example.org\n")
        self.assertIn("reverse_proxy 127.0.0.1:3080", m.SITE.read_text())
        self.assertEqual(self.env("User"), "root")
        nonroot = dict(self.c, root=False)
        m.apply(self.c, nonroot)
        self.assertEqual(self.env("User"), "dsh-web")
        self.assertIn("ReadWritePaths=-/run/dsh-web", m.UNIT.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        m.apply(nonroot, dict(nonroot, domain="", https=False))
        self.assertIn(self.original, m.CADDY.read_text())
        self.assertNotIn(m.IMPORT, m.CADDY.read_text())
        self.assertFalse(m.SITE.exists())

    def test_menu_domain_toggle(self):
        m = self.m
        m.apply(None, dict(self.c, domain="", https=False))
        m.package_version = lambda c: "test"
        m.prerequisites = lambda caddy: None
        # 6 enable: HTTPS, domain, DNS ready, apply; 6 disable: apply; exit. No login link exists here.
        with patch("builtins.input", side_effect=["6", "", "dsh.example.org", "", "y",
                                                  "6", "y", "0"]):
            m.menu()
        self.assertEqual(m.load(), dict(self.c, domain="", https=False))
        self.assertFalse(m.SITE.exists())
        self.assertIn(("systemctl", "reload", "caddy"), self.calls)

    def test_invalid_caddy_restores_without_restart(self):
        m = self.m
        m.apply(None, self.c)
        self.calls.clear()
        before = m.SITE.read_bytes()
        saved = m.run

        def reject(*args, **kwargs):
            if "validate" in args:
                self.assertEqual(args[:4], ("runuser", "-u", "caddy", "--"))
                raise m.Problem("invalid")
            return saved(*args, **kwargs)
        m.run = reject
        with redirect_stderr(io.StringIO()), self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, domain="new.example.org"))
        self.assertEqual(m.SITE.read_bytes(), before)
        self.assertNotIn(("systemctl", "restart", m.WEB), self.calls)

    def test_validation(self):
        m = self.m
        for cfg in [dict(self.c, https="false"), dict(self.c, domain="")]:
            with self.assertRaises(m.Problem):
                m.validate(cfg)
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

    def test_caddyfile_only_removes_the_managed_import(self):
        m = self.m
        source = self.original + m.IMPORT + ".other\n" + m.IMPORT + " # manual\n\n"
        self.assertEqual(m.caddyfile(source, None), source)
        updated = m.caddyfile(source, HOST)
        self.assertEqual(m.caddyfile(updated, HOST), updated)
        self.assertEqual(m.caddyfile(updated, None), source)
        self.assertEqual(m.caddyfile(source + m.IMPORT, None), source)

    def test_domain_change(self):
        m = self.m
        m.apply(None, self.c)
        m.apply(self.c, dict(self.c, domain="updated.example.net"))
        self.assertIn("updated.example.net {", m.SITE.read_text())
        self.assertNotIn("dsh.example.org", m.SITE.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)

    def test_rollback_restores_a_running_but_disabled_caddy(self):
        m = self.m
        m.apply(None, self.c)
        self.calls.clear()
        m.active = lambda name, mode="is-active": name == m.WEB or mode == "is-active"
        m.wait_ready = lambda c: m.require(False, "failed")
        with redirect_stderr(io.StringIO()), self.assertRaises(m.Problem):
            m.apply(self.c, dict(self.c, https=False))
        self.assertEqual(m.load(), self.c)
        self.assertIn(("systemctl", "start", m.WEB), self.calls)
        self.assertIn("validate", self.calls[-2])
        self.assertEqual(self.calls[-1], ("systemctl", "reload", "caddy"))
        self.assertNotIn(("systemctl", "enable", "caddy"), self.calls)

    def test_rollback_reverts_caddy_start_and_enable(self):
        m = self.m
        backup = m.snapshot([])
        m.rollback(backup, {m.WEB: (False, False), "caddy": (False, False)}, True)
        self.assertEqual(self.calls[-2:], [("systemctl", "stop", "caddy"),
                                           ("systemctl", "disable", "caddy")])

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

    def link(self, cfg, origin):
        self.start("node", self.entry, DSH_ORIGIN=self.m.origin(cfg), MOCK_ORIGIN=origin)
        for _ in range(50):
            if self.login.exists():
                self.assertEqual(self.login.stat().st_mode & 0o777, 0o600)
                return self.login.read_text().strip()
            time.sleep(.05)
        self.fail("no login link")

    def test_login_link(self):
        self.assertEqual(self.link(dict(config(), domain="", https=False), "http://127.0.0.1:3080"),
                         "http://127.0.0.1:3080/?token=" + TOKEN)

    def test_domain_login_link(self):
        self.assertEqual(self.link(config(), "https://" + HOST), f"https://{HOST}/?token=" + TOKEN)

    def test_http_domain_login_link(self):
        self.assertEqual(self.link(dict(config(), https=False), "http://" + HOST),
                         f"http://{HOST}/?token=" + TOKEN)

    def test_https_site(self):
        self.check_site(True)

    def test_http_site(self):
        self.check_site(False)

    def check_site(self, https):
        upstream = http.server.HTTPServer(("127.0.0.1", 0), Upstream)
        self.addCleanup(upstream.server_close)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.shutdown)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        cfg = dict(config(), https=https)
        generated = self.m.render_site(cfg)
        self.assertIn(self.m.origin(cfg) + " {", generated)
        site = generated.replace(self.m.origin(cfg) + " {", f"http://{HOST}:{port} {{\n bind 127.0.0.1")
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
        self.assertEqual("Secure" in resp.getheader("Set-Cookie"), https)
        self.assertEqual(resp.getheader("Referrer-Policy"), "no-referrer")
        self.assertEqual(resp.getheader("Cache-Control"), "private, no-store")


if __name__ == "__main__":
    unittest.main()
