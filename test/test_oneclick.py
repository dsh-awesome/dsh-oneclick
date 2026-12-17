"""Manager tests with every managed path, package operation and service isolated.
LiveTests also run the entry script and the Caddy site on loopback when caddy and node exist."""
import ast
import http.client
import http.server
import io
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import tempfile
import textwrap
import threading
import time
import types
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "dsh.sh"
BODY = SCRIPT.read_text().split("<<'DSH_MANAGER_PY'\n", 1)[1].split("\nDSH_MANAGER_PY\n")[0]
HOST = "dsh.example.org"
RELEASE = "releases/" + "a" * 16
OTHER = "releases/" + "b" * 16
TOKEN = "x" * 36
PATHS = ("APP", "DATA", "CONFIG", "DOMAIN_ENV", "UNIT", "CADDY", "CADDY_UNIT", "CADDY_RUNTIME_UNIT",
         "CADDY_MASK", "CADDY_KEY", "CADDY_REPO", "SITE", "CLI", "BACKUPS", "RUNTIME")
# ensure_caddy() asks systemd for the Caddy account whenever a domain needs Caddy.
CADDY_USER = ("systemctl", "show", "caddy", "-p", "User", "--value")
APT_CADDY = ("apt-get", "-o", "DPkg::Lock::Timeout=300", "install", "-y", "-o")


def manager():
    m = types.ModuleType("manager")
    m.__file__ = str(SCRIPT)
    exec(compile(BODY, m.__file__, "exec"), vars(m))
    return m


def config(**changes):
    return dict(dict(root=True, domain=HOST, https=True, release=RELEASE), **changes)


LOCAL = config(domain="", https=False)


class ManagerTests(unittest.TestCase):
    def setUp(self):
        for quiet in (redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
            quiet.__enter__()
            self.addCleanup(quiet.__exit__, None, None, None)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        m = self.m = manager()
        for name in PATHS:
            setattr(m, name, self.root / str(getattr(m, name)).lstrip("/"))
        m.IMPORT = f"import {m.SITE}"
        m.__file__ = str(self.root / "manager.py")
        Path(m.__file__).write_text(BODY)
        self.sites = "other.example.net {\n\trespond 404\n}\n"
        m.atomic(m.CADDY, self.sites)
        self.calls, self.service, self.hook = [], "", None
        m.run = self.run_command
        m.active = lambda *a: True
        m.wait_ready = lambda c: None
        m.download = lambda url, dest, digest: None
        self.check_port, m.check_port = m.check_port, lambda port, public=False: None
        m.time = types.SimpleNamespace(sleep=lambda _: None, strftime=m.time.strftime)
        m.pwd = types.SimpleNamespace(getpwnam=lambda _: types.SimpleNamespace(pw_gid=os.getgid()))
        atomic = m.atomic
        m.atomic = lambda path, data, mode=0o600, owner=None: atomic(path, data, mode)

    def run_command(self, *args, **kwargs):
        """Record commands, answer systemctl show and fake the Caddy key."""
        self.calls.append(args)
        if args[:2] == ("systemctl", "show"):
            return "caddy" if args[4] == "User" else self.service
        if args[0] == "gpg":
            Path(args[-2]).write_bytes(b"key")
        return self.hook(*args) if self.hook else 0

    def stub_install(self, version="0.3.0-rc.3"):
        m = self.m
        m.binaries = lambda: None
        m.install_dsh = lambda c, meta: c.update(release=RELEASE)
        m.registry = lambda version="latest": {"version": version}
        m.package_version = lambda c: version

    def npm(self, version="0.3.0-rc.3"):
        """Answer registry requests with a valid DSH package and return the urlopen mock."""
        patcher = patch.object(self.m.urllib.request, "urlopen")
        fetch = patcher.start()
        self.addCleanup(patcher.stop)
        response = fetch.return_value.__enter__.return_value
        response.geturl.return_value = "https://registry.npmjs.org/"
        response.read.return_value = json.dumps(dict(name=self.m.DSH, version=version,
                                                     dist={"integrity": "sha512-test"}))
        return fetch

    def env(self, name):
        return re.search(f"^{name}=(.+)$", self.m.UNIT.read_text(), re.M)[1]

    def edit(self, *args):
        self.m.configure(self.m.silent_options(["--silent", "--configure", *args]))

    def services(self, unit):
        return [c for c in self.calls if c[0] == "systemctl" and unit in c]

    def main(self, *argv):
        """Run main() as root on a supported system without a terminal and return its stdout."""
        m = self.m
        m.sys = types.SimpleNamespace(argv=["dshctl", *argv], platform="linux", stdin=io.StringIO())
        real_open, is_dir, exists = open, Path.is_dir, Path.exists
        lock = self.root / "lock"
        with ExitStack() as stack, redirect_stdout(io.StringIO()) as out:
            for context in [
                    patch("builtins.input", side_effect=AssertionError("prompt")),
                    patch.object(m, "open", create=True, new=lambda path, *a, **kw: real_open(
                        lock if path == "/run/dsh-oneclick.lock" else path, *a, **kw)),
                    patch.dict(m.os.environ), patch.object(m.os, "geteuid", return_value=0),
                    patch.object(m.os, "dup2"), patch.object(m.os, "umask"),
                    patch.object(m.platform, "machine", return_value="x86_64"),
                    patch.object(Path, "is_dir", lambda p: str(p) == "/run/systemd/system" or is_dir(p)),
                    patch.object(Path, "exists", lambda p: str(p) == "/etc/debian_version" or exists(p)),
                    patch.object(shutil, "which", return_value=None)]:
                stack.enter_context(context)
            m.main()
        return out.getvalue()

    def test_syntax(self):
        ast.parse(BODY, feature_version=(3, 9))
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        if shutil.which("node"):
            subprocess.run(["node", "--input-type=module", "--check"], input=self.m.ENTRY,
                           text=True, check=True)

    def test_help_readme_and_usage_errors(self):
        m = self.m
        help_text = subprocess.check_output(["bash", str(SCRIPT), "--help"], text=True)
        for line in ["sudo dshctl --show-config", "sudo dshctl --silent --configure", "sudo dshctl",
                     "sudo bash dsh.sh --silent --caddy-only"]:
            self.assertIn(line, help_text)
        readme = (SCRIPT.parent / ".github/README.md").read_text()
        commands = re.findall(r"(?m)^(?:sudo dshctl|.*\| sudo bash -s --) (.+)$", readme)
        self.assertGreater(len(commands), 5)
        for args in map(shlex.split, commands):
            if args != ["--show-config"]:
                m.silent_options(args)
        for args in [["--local"], ["--silent", "-h"], ["--silent", "--unknown"],
                     ["--silent", "--user", "other", "--local"],
                     ["--silent", "--user", "root", "--local", "--domain", "a.test"]]:
            with self.subTest(args=args), self.assertRaisesRegex(m.UsageError, "请运行 --help 查看用法"):
                m.silent_options(args)
        result = subprocess.run(["bash", str(SCRIPT), "--local"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("命令行参数需要与 --silent 一起使用", result.stderr)

    def test_exit_codes(self):
        m = self.m
        guard = textwrap.dedent(BODY.split('\nif __name__ == "__main__":\n')[1])
        for error, code in [(m.StaleConfig("stale"), 3), (m.UsageError("usage"), 2),
                            (m.Problem("x"), "操作未完成。x"),
                            (BlockingIOError(), "已有一个管理进程正在运行，请等待其结束后重试。")]:
            with self.subTest(error=error), patch.object(m, "main", side_effect=error), \
                    self.assertRaises(SystemExit) as exit:
                exec(guard, vars(m))
            self.assertEqual(exit.exception.code, code)

    def test_silent_options(self):
        m = self.m
        for args in [["--local"], ["--user", "root"], ["--user", "root", "--local", "--http"],
                     ["--user", "root", "--domain", "a.test;id"],
                     ["--user", "root", "--local", "--version", ""],
                     ["--user", "root", "--local", "--version", "file:/tmp/p"],
                     ["--user", "root", "--local", "--if-match", "0" * 64],
                     ["--configure"], ["--configure", "--local", "--if-match", "bad"],
                     ["--configure", "--domain", ""]]:
            with self.subTest(args=args), self.assertRaises(m.Problem):
                m.silent_options(["--silent", *args])
        for extra in [["--configure"], ["--if-match", ""], ["--user", "root"], ["--local"],
                      ["--domain", ""], ["--http"], ["--version", "latest"]]:
            with self.subTest(extra=extra), self.assertRaisesRegex(m.Problem, "不能与 DSH 安装或配置参数"):
                m.silent_options(["--silent", "--caddy-only", *extra])
        opts = m.silent_options(["--silent", "--user", "root", "--domain", "DSH.Example.org."])
        self.assertEqual((opts.domain, opts.https, opts.version), (HOST, True, "latest"))
        opts = m.silent_options(["--silent", "--configure", "--domain", HOST, "--http"])
        self.assertEqual((opts.https, opts.version), (False, None))

    def test_config_and_hostname_validation(self):
        m = self.m
        with self.assertRaisesRegex(m.Problem, "未找到 DSH 安装"):
            m.load()
        for bad in ["{", "[]", json.dumps(config(https="false")), json.dumps(config(domain="")),
                    json.dumps(config(domain=None)), json.dumps(config(release="releases/..")),
                    json.dumps(config(extra=1)), json.dumps(config(domain="a.com:345"))]:
            m.atomic(m.CONFIG, bad)
            with self.subTest(config=bad), self.assertRaisesRegex(m.Problem, "格式错误|域名无效"):
                m.load()
        m.atomic(m.CONFIG, json.dumps(config(domain="DSH.example.org.")))
        self.assertEqual(m.load(), config())
        for bad in ["*.example.net", "https://host.xyz", "a.com:345", "127.0.0.1", "bad_example.org",
                    "xyz.org\n}", "host..net"]:
            with self.subTest(host=bad), self.assertRaises(m.Problem):
                m.hostname(bad)

    def test_unknown_configuration_is_left_alone(self):
        m = self.m
        with self.assertRaisesRegex(m.Problem, "未找到 DSH 安装"):
            self.edit("--local")
        m.apply(None, config())
        m.atomic(m.CONFIG, json.dumps(config(extra="unknown")))
        with self.assertRaises(m.Problem):
            self.edit("--local")
        with self.assertRaises(m.Problem):
            m.menu()
        self.assertEqual(json.loads(m.CONFIG.read_text())["extra"], "unknown")

    def test_registry_checks_the_requested_release(self):
        m = self.m
        package = dict(name=m.DSH, version="0.3.0-rc.3", dist={"integrity": "sha512-test"})
        fetch = self.npm()
        response = fetch.return_value.__enter__.return_value
        self.assertEqual(m.registry(), package)
        self.assertEqual(m.registry("0.3.0-rc.3"), package)
        self.assertTrue(fetch.call_args.args[0].endswith("/@deepseek-ai%2fdsh/0.3.0-rc.3"))
        with self.assertRaises(m.Problem):
            m.registry("0.3.0-rc.2")
        for invalid in [dict(package, name="other"), dict(package, dist={}), dict(package, version="latest")]:
            response.read.return_value = json.dumps(invalid)
            with self.assertRaises(m.Problem):
                m.registry()
        response.read.return_value = json.dumps(package)
        response.geturl.return_value = "http://registry.npmjs.org/"
        with self.assertRaises(m.Problem):
            m.registry()

    def test_silent_install_show_config_and_configure(self):
        m = self.m
        self.stub_install()
        m.atomic(m.RUNTIME / "login-url", f"http://127.0.0.1:3080/?token={TOKEN}\n")
        self.assertNotIn(TOKEN, self.main("--silent", "--user", "root", "--local"))
        self.assertEqual(m.load(), LOCAL)
        self.assertEqual(m.CADDY.read_text(), self.sites)
        self.assertNotIn(CADDY_USER, self.calls)
        self.assertEqual(m.CLI.read_text(), BODY)
        self.assertTrue(os.access(m.CLI, os.X_OK))
        self.assertEqual(json.loads(m.CONFIG.read_text()), LOCAL)
        self.assertEqual(m.DOMAIN_ENV.read_text(), "DSH_ORIGIN=http://127.0.0.1:3080\n")
        self.assertEqual(self.env("User"), "root")
        self.assertEqual(self.env("Environment=DSH_BIN"), f"{m.APP}/{RELEASE}/node_modules/.bin/dsh")
        self.assertTrue(m.UNIT.read_text().startswith(m.MANAGED + "\n"))
        with self.assertRaisesRegex(m.Problem, "已存在 DSH 配置"):
            self.main("--silent", "--user", "root", "--local")
        output = self.main("--show-config")
        self.assertEqual(output.count("\n"), 1)
        info = json.loads(output)
        revision = info.pop("revision")
        self.assertRegex(revision, "^[0-9a-f]{64}$")
        self.assertEqual(info, dict(user="root", domain="", https=False, version="0.3.0-rc.3"))
        self.main("--silent", "--configure", "--user", "dsh-web", "--if-match", revision)
        self.assertEqual(self.env("User"), "dsh-web")
        self.assertIn("ProtectSystem=strict", m.UNIT.read_text())
        with self.assertRaises(m.StaleConfig):
            self.main("--silent", "--configure", "--user", "root", "--if-match", revision)

    def test_caddy_only_leaves_dsh_untouched(self):
        m = self.m
        self.stub_install()
        self.main("--silent", "--user", "root", "--local")
        before = {p: p.read_bytes() for p in m.protected_paths() if p.exists()}
        self.calls.clear()
        self.main("--silent", "--caddy-only")
        self.assertIn(("systemctl", "enable", "--now", "caddy"), self.calls)
        self.assertTrue(any(c[:len(APT_CADDY)] == APT_CADDY and c[-1] == "caddy" for c in self.calls))
        self.assertEqual(before, {p: p.read_bytes() for p in m.protected_paths() if p.exists()})
        self.assertFalse(self.services(m.WEB))

    def test_silent_domain_install(self):
        m = self.m
        m.binaries = lambda: None
        m.install_dsh = lambda c, meta: c.update(release=RELEASE)
        fetch = self.npm()
        opts = m.silent_options(["--silent", "--user", "dsh-web", "--domain", "DSH.Example.org.",
                                 "--version", "0.3.0-rc.3"])
        with patch("builtins.input", side_effect=AssertionError("prompt")), \
                patch.object(shutil, "which", return_value=None):
            m.install(opts)
            self.assertEqual(fetch.call_count, 1)
            self.assertTrue(fetch.call_args.args[0].endswith("/0.3.0-rc.3"))
            with self.assertRaises(m.Problem):
                m.install(opts)
        self.assertEqual(fetch.call_count, 1)
        self.assertIn(CADDY_USER, self.calls)
        self.assertEqual(m.load(), config(root=False))
        self.assertEqual(self.env("User"), "dsh-web")
        self.assertTrue(m.SITE.read_text().startswith(f"{m.MANAGED}\nhttps://{HOST} {{"))
        self.assertIn('header_down Set-Cookie "^(.*)$" "$1; Secure"', m.SITE.read_text())
        self.assertTrue(m.CADDY.read_text().endswith(self.sites + m.IMPORT + "\n"))
        self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=https://{HOST}\n")

    def test_silent_install_refuses_ambiguous_states_before_downloads(self):
        m = self.m
        opts = m.silent_options(["--silent", "--user", "dsh-web", "--local"])
        with patch("builtins.input", side_effect=AssertionError("prompt")), \
                patch.object(m, "registry", side_effect=AssertionError("download")):
            with patch.object(shutil, "which", return_value="/usr/bin/dsh"), self.assertRaises(m.Problem):
                m.install(opts)
            with patch.object(shutil, "which", return_value=None):
                with patch.object(m, "check_port", side_effect=m.Problem("port")), \
                        self.assertRaises(m.Problem):
                    m.install(opts)
                m.atomic(m.DATA / "workspace", "keep")
                with self.assertRaisesRegex(m.Problem, "数据目录非空"):
                    m.install(opts)
                self.assertEqual((m.DATA / "workspace").read_text(), "keep")
                (m.DATA / "workspace").unlink()
                m.atomic(m.APP / "foreign", "x")
                with self.assertRaisesRegex(m.Problem, "中有其他内容"):
                    m.install(opts)
                (m.APP / "foreign").unlink()
                self.service = "/etc/systemd/system/dsh-web.service"
                with self.assertRaisesRegex(m.Problem, "已有 dsh-web 服务"):
                    m.install(opts)
                m.CONFIG.parent.mkdir(parents=True, exist_ok=True)
                m.CONFIG.symlink_to(self.root / "missing")
                with self.assertRaisesRegex(m.Problem, "已存在 DSH 配置"):
                    m.install(opts)

    def test_domain_checks_run_before_downloads(self):
        m = self.m
        m.atomic(m.CADDY.parent / "sites/a.caddy", f"{HOST} {{\n}}\n")
        m.atomic(m.CADDY, self.sites + "import sites/*\n")
        opts = m.silent_options(["--silent", "--user", "root", "--domain", HOST])
        with patch.object(shutil, "which", return_value=None), \
                patch.object(m, "registry", side_effect=AssertionError("download")):
            with self.assertRaisesRegex(m.Problem, "已在其他 Caddy 站点中使用"):
                m.install(opts)
            m.atomic(m.CADDY, self.sites)
            port = lambda number, public=False: m.require(number != 443, "port 443")
            with patch.object(m, "check_port", side_effect=port), self.assertRaisesRegex(m.Problem, "443"):
                m.install(opts)
            with patch.object(m, "check_port") as check:
                m.check_site(config(https=False))
            self.assertEqual(check.call_args_list, [call(80, public=True)])
        self.assertFalse([c for c in self.calls if c[0] == "apt-get"])
        with patch.object(shutil, "which", return_value="/usr/bin/caddy"), \
                patch.object(m, "check_port", side_effect=AssertionError("port")):
            m.check_site(config())

    def test_interactive_install_and_menu(self):
        m = self.m
        self.stub_install("test")
        m.atomic(m.RUNTIME / "login-url", f"http://127.0.0.1:3080/?token={TOKEN}\n")
        # Install, run as root, no domain, confirm, hide the link.
        with patch.object(shutil, "which", return_value=None), \
                patch("builtins.input", side_effect=["", "", "n", "y", "n"]), \
                redirect_stdout(io.StringIO()) as out:
            m.install()
        self.assertNotIn(TOKEN, out.getvalue())
        self.assertEqual(m.load(), LOCAL)
        self.assertNotIn("dsh-oneclick", m.CADDY.read_text())
        m.RUNTIME.joinpath("login-url").unlink()
        # 6 on: HTTPS, domain, DNS ready, apply; 4: HTTP, keep domain, ready, apply; 6 off; invalid; exit.
        answers = ["6", "", HOST, "", "y", "4", "n", "", "", "y", "6", "y", "x", "0"]
        with patch.object(shutil, "which", return_value=None), patch("builtins.input", side_effect=answers), \
                redirect_stdout(io.StringIO()) as out:
            m.menu()
        self.assertEqual(m.load(), LOCAL)
        self.assertFalse(m.SITE.exists())
        self.assertNotIn(m.IMPORT, m.CADDY.read_text())
        self.assertIn(("systemctl", "reload", "caddy"), self.calls)
        self.assertIn(f"访问地址 http://{HOST}", out.getvalue())
        self.assertIn("选项无效", out.getvalue())
        with patch("builtins.input", side_effect=["4", "0"]), redirect_stderr(io.StringIO()) as err:
            m.menu()
        self.assertIn("操作未完成。仅本机模式没有公开域名，请选择 6。", err.getvalue())

    def test_apply_switches_access_account_and_domain(self):
        m = self.m
        m.apply(None, LOCAL)
        # Opening the domain starts a stopped Caddy only after DSH is ready.
        m.active = lambda name, mode="is-active": name == m.WEB
        with patch.object(shutil, "which", return_value=None):
            m.apply(LOCAL, config())
        self.assertEqual(self.services("caddy")[-1], ("systemctl", "enable", "--now", "caddy"))
        m.active = lambda *a: True
        self.assertEqual(m.load(), config())
        self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=https://{HOST}\n")
        self.assertIn("reverse_proxy 127.0.0.1:3080", m.SITE.read_text())
        self.assertEqual(self.env("User"), "root")
        self.assertNotIn("NoNewPrivileges", m.UNIT.read_text())
        m.apply(config(), config(root=False))
        self.assertEqual(self.env("User"), "dsh-web")
        self.assertIn("ReadWritePaths=-/run/dsh-web", m.UNIT.read_text())
        m.apply(config(root=False), config(root=False, domain="updated.example.net"))
        self.assertIn("updated.example.net {", m.SITE.read_text())
        self.assertNotIn(HOST, m.SITE.read_text())
        self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
        m.apply(config(root=False, domain="updated.example.net"), config(root=False, domain="", https=False))
        self.assertEqual(m.CADDY.read_text(), self.sites)
        self.assertFalse(m.SITE.exists())
        local = config(root=False, domain="", https=False)
        for path in (m.UNIT, m.CLI):
            saved = path.read_bytes()
            m.atomic(path, "replaced by someone else\n")
            with self.subTest(path=path), self.assertRaisesRegex(m.Problem, "已被替换，未做改动"):
                m.apply(local, config())
            self.assertEqual(path.read_text(), "replaced by someone else\n")
            m.atomic(path, saved)

    def test_configure_changes_only_what_is_requested(self):
        m = self.m
        m.package_version = lambda c: "0.3.0-rc.2"
        fetch = self.npm()
        m.apply(None, config())
        self.calls.clear()
        with patch.object(shutil, "which", return_value="/usr/bin/tool"):
            self.edit("--version", "0.3.0-rc.2", "--domain", "DSH.Example.org.")
            self.assertEqual(self.calls, [])
            previous = m.current_settings(m.load())
            self.edit("--domain", HOST, "--http", "--if-match", previous["revision"])
            self.assertIn(f"http://{HOST} {{", m.SITE.read_text())
            self.assertNotIn("Secure", m.SITE.read_text())
            self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=http://{HOST}\n")
            self.assertNotEqual(m.current_settings(m.load())["revision"], previous["revision"])
            with self.assertRaises(m.StaleConfig):
                self.edit("--domain", HOST, "--if-match", previous["revision"])
            self.edit("--user", "dsh-web")
            self.assertEqual(m.load(), config(root=False, https=False))
            self.edit("--domain", HOST)
            self.assertIn("Secure", m.SITE.read_text())
            self.assertEqual(m.DOMAIN_ENV.read_text(), f"DSH_ORIGIN=https://{HOST}\n")
            self.assertEqual(m.CADDY.read_text().count(m.IMPORT), 1)
            self.edit("--local")
            self.assertEqual(m.load(), config(root=False, domain="", https=False))
            self.assertFalse(m.SITE.exists())
            self.assertNotIn(CADDY_USER, self.calls)
            self.edit("--domain", HOST, "--http")
            self.assertEqual(m.load(), config(root=False, https=False))
            self.assertEqual(self.calls.count(CADDY_USER), 1)
            self.edit("--domain", "new.example.org", "--user", "root")
            self.assertEqual(m.load(), config(domain="new.example.org"))
            self.assertIn("new.example.org", m.SITE.read_text())
            self.assertEqual(self.calls.count(CADDY_USER), 1)
        fetch.assert_not_called()

    def test_version_change_keeps_only_the_release_in_use(self):
        m = self.m
        for release in (RELEASE, OTHER):
            m.atomic(m.APP / release / ".dsh-release", "test\n")
        (m.APP / OTHER).rename(m.APP / "staged")
        m.apply(None, config())
        m.package_version = lambda c: "0.3.0-rc.2"
        m.registry = lambda version: {"version": version}
        m.binaries = lambda: None
        m.install_dsh = lambda c, meta: (shutil.copytree(m.APP / "staged", m.APP / OTHER),
                                         c.update(release=OTHER))
        m.wait_ready = lambda c: m.require(c == config(), "failed")
        with self.assertRaises(m.Problem):
            self.edit("--version", "0.3.0-rc.3")
        self.assertEqual(m.load(), config())
        self.assertTrue((m.APP / RELEASE).is_dir())
        self.assertFalse((m.APP / OTHER).exists())
        m.wait_ready = lambda c: None
        self.edit("--version", "0.3.0-rc.3")
        self.assertEqual(m.load(), config(release=OTHER))
        self.assertFalse((m.APP / RELEASE).exists())
        self.assertTrue((m.APP / OTHER / ".dsh-release").is_file())

    def test_apply_rollback(self):
        m = self.m
        m.apply(None, config())
        saved = {p: p.read_bytes() for p in m.protected_paths() if p.exists()}
        self.calls.clear()
        m.active = lambda name, mode="is-active": name == m.WEB or mode == "is-active"
        m.wait_ready = lambda c: m.require(False, "failed")
        with self.assertRaises(m.Problem):
            m.apply(config(), config(root=False, domain="changed.example.net", https=False))
        self.assertEqual(saved, {p: p.read_bytes() for p in m.protected_paths() if p.exists()})
        self.assertIn(("systemctl", "start", m.WEB), self.calls)
        self.assertIn("validate", self.calls[-2])
        self.assertEqual(self.calls[-1], ("systemctl", "reload", "caddy"))
        self.assertNotIn(("systemctl", "enable", "caddy"), self.calls)
        # A broken Caddy config never restarts DSH and leaves files untouched.
        self.calls.clear()
        self.hook = lambda *args: m.require("validate" not in args, "invalid")
        m.wait_ready = lambda c: None
        with self.assertRaises(m.Problem):
            m.apply(config(), config(domain="new.example.org"))
        self.assertEqual(saved, {p: p.read_bytes() for p in m.protected_paths() if p.exists()})
        self.assertNotIn(("systemctl", "restart", m.WEB), self.calls)
        self.assertNotIn(("systemctl", "disable", "--now", m.WEB), self.calls)

    def test_rollback_restores_each_service(self):
        m = self.m
        m.rollback(m.snapshot([]), {m.WEB: (False, False), "caddy": (False, False)}, True)
        self.assertEqual(self.calls[-2:], [("systemctl", "stop", "caddy"), ("systemctl", "disable", "caddy")])
        self.calls.clear()

        def fail_start(*args):
            if args == ("systemctl", "start", m.WEB):
                raise subprocess.CalledProcessError(1, args)
        self.hook = fail_start
        with redirect_stderr(io.StringIO()) as err:
            m.rollback(m.snapshot([]), {m.WEB: (True, True), "caddy": (True, True)}, True)
        self.assertIn(f"未能恢复 {m.WEB} 的运行状态", err.getvalue())
        self.assertIn("validate", self.calls[-2])
        self.assertEqual(self.calls[-1], ("systemctl", "reload", "caddy"))

    def test_closing_the_domain_and_uninstall(self):
        m = self.m
        m.apply(None, config())
        self.calls.clear()
        m.active = lambda name, mode="is-active": name == m.WEB
        m.apply(config(), LOCAL)
        m.atomic(m.DATA / "workspace/example", "keep")
        m.atomic(m.APP / RELEASE / ".dsh-release", "test\n")
        m.atomic(m.APP / "node/bin/node", "")
        m.atomic(m.APP / ".oneclick", m.MANAGED)
        with patch("builtins.input", side_effect=["y", ""]):
            self.assertTrue(m.uninstall(LOCAL))
        self.assertFalse(self.services("caddy"))
        self.assertIn(("systemctl", "disable", "--now", m.WEB), self.calls)
        self.assertTrue((m.DATA / "workspace/example").exists())
        self.assertFalse(m.APP.exists())
        self.assertEqual(m.CADDY.read_text(), self.sites)
        for path in m.protected_paths():
            self.assertEqual(path.exists(), path == m.CADDY, path)

    def test_caddyfile(self):
        m = self.m
        kept = self.sites + m.IMPORT + ".other\n\n"
        source = self.sites + m.IMPORT + ".other\n" + m.IMPORT + " # manual\n\n"
        self.assertEqual(m.caddyfile(source, None), kept)
        added = m.caddyfile(source, HOST)
        self.assertEqual(added.count(m.IMPORT + "\n"), 1)
        self.assertEqual(m.caddyfile(added, HOST), added)
        self.assertEqual(m.caddyfile(kept + m.IMPORT, None), kept)
        crlf = "other.example.net {\r\n}\r\n"
        self.assertEqual(m.caddyfile(crlf + m.IMPORT + " \t\r\n", None), crlf)
        self.assertEqual(m.caddyfile(crlf + m.IMPORT + "\r\n", HOST).count(m.IMPORT), 1)
        with self.assertRaisesRegex(m.Problem, "已在其他 Caddy 站点中使用"):
            m.caddyfile(self.sites, "other.example.net")
        for taken in [f"a.example.net, {HOST} {{\n}}\n", f"a.example.net {HOST}:443 {{\n}}\n",
                      f"a.example.net,\n\thttp://{HOST} {{ # comment\n}}\n",
                      f"HTTPS://{HOST.upper()}/x {{\n}}\n"]:
            with self.subTest(taken=taken), self.assertRaisesRegex(m.Problem, "已在其他 Caddy 站点中使用"):
                m.caddyfile(self.sites + taken, HOST)
        unrelated = (f"other.example.net {{\n\treverse_proxy {HOST}:8080 {{\n\t}}\n"
                     f"\tredir https://{HOST}{{uri}}\n}}\n# {HOST} {{\nx{HOST} {{\n}}\n")
        self.assertTrue(m.caddyfile(unrelated, HOST).endswith(m.IMPORT + "\n"))
        m.atomic(m.CADDY.parent / "sites/a.caddy", f"{HOST} {{\n}}\n")
        with self.assertRaisesRegex(m.Problem, "已在其他 Caddy 站点中使用"):
            m.caddyfile(self.sites + "import sites/*\n", HOST)
        # The managed site itself and imports inside a site block do not count.
        m.atomic(m.SITE, f"{HOST} {{\n}}\n")
        nested = f"other.example.net {{\n\timport sites/*\n}}\nimport {m.SITE}\n"
        self.assertEqual(m.caddyfile(nested, HOST).count(HOST), 0)
        for braceless in ["example.net\nrespond hi\n", "import common\nexample.net\n",
                          "{\n\temail a@example.net\n}\nexample.net\nrespond hi\n"]:
            with self.subTest(braceless=braceless), self.assertRaisesRegex(m.Problem, "无花括号"):
                m.caddyfile(braceless, HOST)
            self.assertEqual(m.caddyfile(braceless, None), braceless)
        for fine in ["", ":80 {\n\troot * /usr/share/caddy\n\tfile_server\n}\n",
                     "{\n\temail a@example.net\n}\n(common) {\n\tencode gzip\n}\nimport sites/*\n",
                     "a.example.net,\nb.example.net {\n\timport common\n}\n"]:
            with self.subTest(fine=fine):
                self.assertTrue(m.caddyfile(fine, "new.example.org").endswith(m.IMPORT + "\n"))

    def test_caddy_only_fresh_install(self):
        m = self.m
        m.CADDY.unlink()
        self.hook = lambda *args: (args[0] == "apt-get" and args[-1] == "caddy"
                                   and m.atomic(m.CADDY, "default"))
        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port") as port, \
                patch.object(m, "download") as download:
            m.install_caddy()
        self.assertEqual(download.call_args.args[2], m.CADDY_KEY_SHA256)
        self.assertEqual(m.CADDY_KEY.read_bytes(), b"key")
        self.assertEqual(port.call_args_list, [call(80, public=True), call(2019)])
        self.assertTrue(any("Dpkg::Options::=--force-confmiss" in c for c in self.calls))
        self.assertIn(("systemctl", "unmask", "--runtime", "caddy.service"), self.calls)
        self.assertEqual(self.calls[-2:], [
            ("runuser", "-u", "caddy", "--", "caddy", "validate", "--config", m.CADDY,
             "--adapter", "caddyfile"),
            ("systemctl", "enable", "--now", "caddy"),
        ])
        self.assertEqual(m.CADDY.read_text(), "default")
        for path in [m.APP, m.CONFIG, m.UNIT, m.DOMAIN_ENV, m.SITE, m.CLI, m.DATA]:
            self.assertFalse(path.exists())

    def test_caddy_reinstall_keeps_saved_sites_and_package_mask(self):
        m = self.m
        m.atomic(m.CADDY_REPO, "repo")
        m.atomic(m.SITE, "saved site")
        original = self.sites + m.IMPORT + "\n"
        m.atomic(m.CADDY, original, 0o640)
        m.CADDY_UNIT.parent.mkdir(parents=True)
        m.CADDY_UNIT.symlink_to("/dev/null")
        m.atomic(m.CADDY_MASK, "")
        self.service = str(m.CADDY_UNIT)

        def hook(*args):
            if args[0] == "apt-get" and args[-1] == "caddy":
                self.assertEqual(self.calls[-2], ("systemctl", "mask", "--runtime", "caddy.service"))
                self.assertIn("Dpkg::Options::=--force-confold", args)
                self.assertEqual(next(m.BACKUPS.glob("*/Caddyfile")).read_text(), original)
                m.atomic(m.CADDY, "package default", 0o644)
            if "validate" in args:
                self.assertEqual((m.CADDY.read_text(), m.CADDY.stat().st_mode & 0o777), (original, 0o640))
        self.hook = hook
        with patch.object(shutil, "which", return_value=None), patch.object(m, "check_port") as port:
            m.install_caddy()
        port.assert_called_once_with(2019)
        self.assertEqual((m.CADDY.read_text(), m.SITE.read_text()), (original, "saved site"))
        self.assertIn(("systemctl", "unmask", "--runtime", "caddy.service"), self.calls)
        self.assertIn("validate", self.calls[-2])
        self.assertEqual(self.calls[-1], ("systemctl", "enable", "--now", "caddy"))

    def test_domain_prerequisites_install_caddy_without_starting_it(self):
        m = self.m
        m.atomic(m.CADDY_REPO, "repo")
        self.hook = lambda *args: (args[0] == "apt-get" and args[-1] == "caddy"
                                   and m.atomic(m.CADDY, "default"))
        with patch.object(shutil, "which", return_value=None):
            m.prerequisites(True)
        updates = [c for c in self.calls if c[:4] == ("apt-get", "-o", "DPkg::Lock::Timeout=300", "update")]
        self.assertEqual(len(updates), 1)
        self.assertEqual(m.CADDY.read_text(), self.sites)
        self.assertIn(("systemctl", "unmask", "--runtime", "caddy.service"), self.calls)
        self.assertNotIn(("systemctl", "enable", "--now", "caddy"), self.calls)

    def test_caddy_install_failures_leave_no_trace(self):
        m = self.m

        def apt_fails(*args):
            # A failed package install that already removed the Caddyfile must restore it.
            if args[0] == "apt-get" and args[-1] == "caddy":
                m.CADDY.unlink()
                raise subprocess.CalledProcessError(100, args)
        self.hook = apt_fails
        with patch.object(shutil, "which", return_value=None), \
                self.assertRaises(subprocess.CalledProcessError):
            m.install_caddy()
        self.assertFalse(os.path.lexists(m.CADDY_KEY) or os.path.lexists(m.CADDY_REPO))
        self.assertEqual(m.CADDY.read_text(), self.sites)
        self.assertEqual(self.calls[-1], ("systemctl", "unmask", "--runtime", "caddy.service"))
        with patch.object(m, "download", side_effect=m.Problem("digest")), self.assertRaises(m.Problem):
            m.prepare_caddy_repo()
        self.assertFalse(m.CADDY_KEY.exists() or m.CADDY_REPO.exists())

    def test_caddy_only_does_not_start_with_invalid_config(self):
        m = self.m

        def reject(*args):
            if "validate" in args:
                raise subprocess.CalledProcessError(1, args)
        self.hook = reject
        with patch.object(shutil, "which", return_value=None), \
                self.assertRaisesRegex(m.Problem, "Caddy 配置校验失败"):
            m.install_caddy()
        self.assertEqual(m.CADDY.read_text(), self.sites)
        self.assertNotIn(("systemctl", "enable", "--now", "caddy"), self.calls)
        self.assertEqual(self.calls[-1], ("systemctl", "disable", "--now", "caddy"))
        self.calls.clear()
        self.hook = None
        m.active = lambda *a: False
        with patch.object(shutil, "which", return_value=None), \
                self.assertRaisesRegex(m.Problem, "Caddy 未启动"):
            m.install_caddy()
        self.assertEqual(self.calls[-1], ("systemctl", "disable", "--now", "caddy"))

    def test_caddy_only_respects_existing_installations(self):
        m = self.m
        with patch.object(shutil, "which", return_value="/usr/bin/caddy"):
            m.install_caddy()
        self.assertFalse(self.calls)
        with patch.object(shutil, "which", return_value=None):
            m.CADDY_UNIT.parent.mkdir(parents=True)
            m.CADDY_UNIT.symlink_to("/dev/null")
            with self.assertRaisesRegex(m.Problem, "已有 Caddy 服务"):
                m.install_caddy()
            self.assertEqual(m.CADDY.read_text(), self.sites)
            m.CADDY_UNIT.unlink()
            m.CADDY.unlink()
            m.CADDY.symlink_to(m.SITE)
            with self.assertRaisesRegex(m.Problem, "含符号链接"):
                m.install_caddy()
            m.CADDY.unlink()
            self.service = "/custom/caddy.service"
            with self.assertRaisesRegex(m.Problem, "已有 Caddy 服务"):
                m.install_caddy()
            self.service = ""
            with patch.object(m, "check_port", side_effect=m.Problem("port")), self.assertRaises(m.Problem):
                m.install_caddy()
        self.assertFalse([c for c in self.calls if c[0] == "apt-get"])
        self.assertFalse(m.CADDY_REPO.exists())

    def test_check_port_finds_listeners(self):
        families = [(socket.AF_INET, "127.0.0.1", False)]
        if socket.has_ipv6:
            families.append((socket.AF_INET6, "::", True))
        for family, address, public in families:
            with socket.socket(family) as sock:
                sock.bind((address, 0))
                port = sock.getsockname()[1]
            self.check_port(port, public=public)
            with socket.socket(family) as sock:
                if family == socket.AF_INET6:
                    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                sock.bind((address, port))
                sock.listen()
                with self.assertRaisesRegex(self.m.Problem, f"端口 {port} 已占用"):
                    self.check_port(port, public=public)

    def test_small_helpers(self):
        m = self.m
        with patch.object(m.http.client, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 302
            self.assertTrue(m.ready(LOCAL))
            response.status = 503
            self.assertFalse(m.ready(LOCAL))
        self.assertEqual(connection.return_value.close.call_count, 2)
        command = m.APP / "node/bin/pnpm"
        m.atomic(command, "existing", 0o755)
        m.install_pnpm()
        self.assertEqual((command.read_text(), self.calls), ("existing", []))
        previous = os.umask(0o022)
        try:
            m.atomic(self.root / "usr/share/keyrings/key.gpg", b"key", 0o644)
        finally:
            os.umask(previous)
        self.assertEqual((self.root / "usr/share/keyrings").stat().st_mode & 0o777, 0o755)
        link = self.root / "link"
        link.symlink_to(self.root / "target")
        with self.assertRaisesRegex(m.Problem, "拒绝覆盖符号链接"):
            m.atomic(link, "x")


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
        self.dir = Path(tmp.name)
        self.login = self.dir / "login-url"

    def start(self, *command, **env):
        p = subprocess.Popen(command, env={**os.environ, "HOME": str(self.dir), **env},
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(p.wait, 5)
        self.addCleanup(p.terminate)

    def test_login_link(self):
        entry = self.dir / "entry.mjs"
        entry.write_text(self.m.ENTRY.replace("/run/dsh-web/login-url", str(self.login)))
        mock = self.dir / "mock"
        mock.write_text(f'#!/bin/sh\necho "dsh web: $MOCK_ORIGIN/?token={TOKEN}"\nexec sleep 60\n')
        mock.chmod(0o700)
        for cfg in (LOCAL, config(), config(https=False)):
            origin = self.m.origin(cfg)
            with self.subTest(origin=origin):
                self.login.unlink(missing_ok=True)
                self.start("node", entry, DSH_BIN=str(mock), DSH_ORIGIN=origin, MOCK_ORIGIN=origin)
                for _ in range(50):
                    if self.login.exists():
                        break
                    time.sleep(.05)
                self.assertEqual(self.login.stat().st_mode & 0o777, 0o600)
                self.assertEqual(self.login.read_text(), f"{origin}/?token={TOKEN}\n")

    def test_site(self):
        upstream = http.server.HTTPServer(("127.0.0.1", 0), Upstream)
        self.addCleanup(upstream.server_close)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.shutdown)
        for https in (True, False):
            with self.subTest(https=https):
                with socket.socket() as sock:
                    sock.bind(("127.0.0.1", 0))
                    port = sock.getsockname()[1]
                cfg = config(https=https)
                generated = self.m.render_site(cfg)
                self.assertIn(self.m.origin(cfg) + " {", generated)
                site = generated.replace(self.m.origin(cfg) + " {",
                                         f"http://{HOST}:{port} {{\n bind 127.0.0.1")
                caddyfile = self.dir / f"Caddyfile-{https}"
                caddyfile.write_text("{\nadmin off\n}\n" + site.replace(":3080", f":{upstream.server_port}"))
                self.start("caddy", "run", "--config", str(caddyfile))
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
