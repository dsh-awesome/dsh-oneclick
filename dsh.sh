#!/usr/bin/env bash
# dsh-oneclick | https://github.com/dsh-awesome/dsh-oneclick
set -eu
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if ! command -v python3 >/dev/null; then
    echo '请先安装 Python 3 及 ca-certificates（apt-get install python3 ca-certificates）。' >&2
    exit 1
fi
stage=$(mktemp -d /tmp/dsh-oneclick.XXXXXXXX)
trap 'rm -f -- "$stage/manager.py"; rmdir -- "$stage"' EXIT
cat >"$stage/manager.py" <<'DSH_MANAGER_PY'
#!/usr/bin/python3 -I
"""DSH Web single-site manager. All prompts and generated files are UTF-8."""
import argparse
import fcntl
import grp
import hashlib
import http.client
import json
import os
import platform
import pwd
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

VERSION = "1.3.0"
APP = Path("/opt/dsh-web")
DATA = Path("/var/lib/dsh-web")
CONFIG = Path("/etc/dsh-oneclick.json")
DOMAIN_ENV = Path("/etc/dsh-web.env")
UNIT = Path("/etc/systemd/system/dsh-web.service")
CADDY = Path("/etc/caddy/Caddyfile")
SITE = Path("/etc/caddy/dsh-oneclick.conf")
CLI = Path("/usr/local/bin/dshctl")
BACKUPS = Path("/var/backups/dsh-oneclick")
RUNTIME = Path("/run/dsh-web")
WEB = "dsh-web"
DSH = "@deepseek-ai/dsh"
MANAGED = "# Managed by dsh-oneclick"
IMPORT = f"import {SITE}"
NODE = "24.24.0"
PNPM = "11.28.5"
PNPM_SHA512 = ("484563d30b4c2ad27cb48aa94ff2b302dbcebc8ff6bf28816c2589886e146ce7"
               "f76f354f3bc1a438e6f5e9768c302aa0a6f7add8232903cd4cf81426cbc14d9e")
# Node SHASUMS256.txt digests.
ASSETS = {
    "x86_64": ("x64", "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17"),
    "aarch64": ("arm64", "1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31"),
}
EXACT = r"[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.]+)?"


class Problem(Exception):
    pass


class StaleConfig(Problem):
    pass


def require(condition, message):
    if not condition:
        raise Problem(message)


def run(*args, capture=False, check=True, **kwargs):
    p = subprocess.run([str(x) for x in args], text=True, check=check,
                       stdout=subprocess.PIPE if capture else None, **kwargs)
    return p.stdout.strip() if capture else p.returncode


def ctl(*args):
    run("systemctl", *args)


def active(name, mode="is-active"):
    return run("systemctl", mode, "--quiet", name, check=False, stderr=subprocess.DEVNULL) == 0


def ask(label, default=""):
    hint = f" [{default}]" if default else ""
    result = input(f"{label}{hint}  ").strip() or default
    require(result, "输入不能为空。")
    return result


def confirm(label, default=False):
    while True:
        value = input(label + (" [Y/n] " if default else " [y/N] ")).strip().lower()
        if not value:
            return default
        if value in ("y", "yes", "是", "n", "no", "否"):
            return value in ("y", "yes", "是")


def hostname(value):
    value = value.lower().strip().rstrip(".")
    labels = value.split(".")
    require(1 < len(labels) and len(value) <= 253 and not labels[-1].isdigit()
            and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", s)
                    for s in labels), "请填写完整域名，不含协议、端口或路径。")
    return value


def validate(c):
    require(isinstance(c, dict) and set(c) == {"root", "domain", "release"},
            "无法识别单站点配置，请使用原有的 dshctl 管理。")
    require(type(c["root"]) is bool and isinstance(c["domain"], str)
            and isinstance(c["release"], str), "配置格式错误。")
    require(re.fullmatch(r"app|releases/[a-z0-9.-]+", c["release"])
            and Path(c["release"]).name not in ("", ".", "..", "releases"), "安装路径无效。")
    if c["domain"]:
        c["domain"] = hostname(c["domain"])


def atomic(path, data, mode=0o600, owner=None):
    require(not path.is_symlink(), f"拒绝覆盖符号链接 {path}")
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".dsh-")
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(data if isinstance(data, bytes) else data.encode())
            out.flush()
            os.fsync(out.fileno())
            if owner:
                os.fchown(fd, *owner)
            os.fchmod(fd, mode)
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def download(url, dest, digest):
    run("curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
        "--max-time", "600", "--retry", "2", "-o", dest, url)
    with dest.open("rb") as src:
        h = hashlib.sha512() if len(digest) == 128 else hashlib.sha256()
        for data in iter(lambda: src.read(1024 * 1024), b""):
            h.update(data)
    require(h.hexdigest() == digest, "下载文件的哈希校验失败。")


def apt(*args):
    run("apt-get", "-o", "DPkg::Lock::Timeout=300", *args,
        env=dict(os.environ, DEBIAN_FRONTEND="noninteractive"))


def prerequisites(caddy):
    missing = [pkg for exe, pkg in (("curl", "curl"), ("xz", "xz-utils"),
               ("runuser", "util-linux"), ("tar", "tar")) if not shutil.which(exe)]
    if missing:
        apt("update")
        apt("install", "-y", "ca-certificates", *missing)
    if caddy and not shutil.which("caddy"):
        apt("update")
        apt("install", "-y", "ca-certificates", "gnupg")
        key = Path("/usr/share/keyrings/caddy-stable-archive-keyring.gpg")
        repo = Path("/etc/apt/sources.list.d/caddy-stable.list")
        if not repo.exists():
            with tempfile.TemporaryDirectory() as tmp:
                src = Path(tmp) / "caddy.asc"
                run("curl", "-fsS", "--proto", "=https", "--proto-redir", "=https",
                    "-L", "https://dl.cloudsmith.io/public/caddy/stable/gpg.key", "-o", src)
                run("gpg", "--batch", "--dearmor", "-o", str(src) + ".gpg", src)
                if not key.exists():
                    atomic(key, Path(str(src) + ".gpg").read_bytes(), 0o644)
                atomic(repo, f"deb [signed-by={key}] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main\n", 0o644)
        apt("update")
        apt("install", "-y", "caddy")
    if caddy:
        require(CADDY.is_file() and not CADDY.is_symlink(), "需要使用标准路径的 Caddyfile。")
        require(run("systemctl", "show", "caddy", "-p", "User", "--value", capture=True)
                == "caddy", "需要由 systemd 管理且使用 caddy 用户的 Caddy 服务。")


def install_pnpm():
    node = APP / "node"
    command = node / "bin/pnpm"
    if os.access(command, os.X_OK) and command.is_file():
        return
    require(node.resolve().parent == APP.resolve() and not (node / "bin").is_symlink(),
            "请检查 DSH 的 Node.js 安装目录。")
    require(not command.exists() and not command.is_symlink(), f"请检查 {command}。")
    target = node / f"pnpm-{PNPM}"
    if not target.exists():
        print("正在安装 pnpm", PNPM, flush=True)
        with tempfile.TemporaryDirectory(dir=node) as tmp:
            archive = Path(tmp) / "pnpm.tgz"
            download(f"https://registry.npmjs.org/pnpm/-/pnpm-{PNPM}.tgz", archive, PNPM_SHA512)
            run("tar", "--no-same-owner", "-xzf", archive, "-C", tmp)
            (Path(tmp) / "package").rename(target)
    entry = target / "bin/pnpm.mjs"
    require(not target.is_symlink() and entry.is_file() and os.access(entry, os.X_OK),
            "pnpm 安装不完整。")
    command.symlink_to(Path("..") / entry.relative_to(node))


def binaries():
    require(not APP.is_symlink() and APP.stat().st_uid == 0 and not APP.stat().st_mode & 0o022,
            "程序目录必须由 root 管理，且不能允许其他用户写入。")
    for user in (WEB, "dsh-build"):
        try:
            p = pwd.getpwnam(user)
            require(p.pw_uid != 0 and p.pw_gid == grp.getgrnam(user).gr_gid
                    and p.pw_shell in ("/bin/false", "/sbin/nologin", "/usr/sbin/nologin")
                    and (user != WEB or p.pw_dir == str(DATA)), f"本机已有同名账号 {user}，请核查。")
        except KeyError:
            run("useradd", "--system", "--user-group", "--home-dir",
                DATA if user == WEB else "/nonexistent", "--shell", "/usr/sbin/nologin", user)
    if not (APP / "node/bin/node").exists():
        print("正在安装 Node.js", NODE, flush=True)
        node_arch, node_sha = ASSETS[platform.machine()]
        stem = f"node-v{NODE}-linux-{node_arch}"
        with tempfile.TemporaryDirectory(dir=APP) as tmp:
            archive = Path(tmp) / "package"
            download(f"https://nodejs.org/dist/v{NODE}/{stem}.tar.xz", archive, node_sha)
            run("tar", "--no-same-owner", "-xJf", archive, "-C", tmp)
            (Path(tmp) / stem).rename(APP / "node")
    install_pnpm()


def package_version(c):
    meta = APP / c["release"] / "node_modules/@deepseek-ai/dsh/package.json"
    return json.loads(meta.read_text())["version"]


def registry(version="latest"):
    url = f"https://registry.npmjs.org/{DSH.replace('/', '%2f')}/{version}"
    with urllib.request.urlopen(url, timeout=15) as resp:
        require(resp.geturl().startswith("https://"), "拒绝非 HTTPS 响应。")
        meta = json.loads(resp.read(1024 * 1024))
    require(meta.get("name") == DSH and re.fullmatch(EXACT, meta.get("version", ""))
            and meta.get("dist", {}).get("integrity", "").startswith("sha512-"), "npm 返回的包信息无效。")
    require(version in ("latest", meta["version"]), "npm 返回的 DSH 版本与请求不符。")
    return meta


def install_dsh(c, meta):
    version = meta["version"]
    print(f"正在从官方 npm 安装 {DSH}@{version}", flush=True)
    releases = APP / "releases"
    releases.mkdir(mode=0o755, exist_ok=True)
    target = releases / secrets.token_hex(8)
    with tempfile.TemporaryDirectory(dir=releases) as tmp:
        build = Path(tmp)
        stage = build / "app"
        stage.mkdir()
        (stage / "package.json").write_text('{"name":"dsh-oneclick","private":true}')
        for path in (build, stage, stage / "package.json"):
            shutil.chown(path, "dsh-build", "dsh-build")
        run("runuser", "-u", "dsh-build", "--", "/usr/bin/env", "-i", f"HOME={build}",
            f"PATH={APP}/node/bin:/usr/bin:/bin", str(APP / "node/bin/npm"), "install",
            "--engine-strict", "--no-audit", "--no-fund", "--registry=https://registry.npmjs.org",
            "--save-exact", f"{DSH}@{version}", cwd=stage)
        lock = json.loads((stage / "package-lock.json").read_text())
        info = lock["packages"]["node_modules/@deepseek-ai/dsh"]
        require(info["integrity"] == meta["dist"]["integrity"] and info["version"] == version
                and (stage / "node_modules/.bin/dsh").is_file(), "DSH 包校验失败。")
        run("chown", "-hR", "root:root", stage)
        run("chmod", "-R", "go-w,a+rX", stage)
        stage.rename(target)
        atomic(target / ".dsh-release", version + "\n")
    c["release"] = str(target.relative_to(APP))


# Never write the DSH startup token to journald. Keep the login link in a private file instead.
ENTRY = r'''// Starts DSH Web for dsh-oneclick and stores its token login link for dshctl.
import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'
import { lstatSync, unlinkSync, writeFileSync } from 'node:fs'

const host = process.env.DSH_DOMAIN
if (!host || !/^[a-z0-9.-]+$/.test(host)) throw new Error('Set DSH_DOMAIN')
const local = host === 'localhost'
const origin = local ? 'http://127.0.0.1:3080' : 'https://' + host
const loginFile = '/run/dsh-web/login-url'
if (lstatSync(loginFile,{throwIfNoEntry:false})) unlinkSync(loginFile)
const args = ['web', '--no-open', '--host', '127.0.0.1', '--port', '3080',
  '--public-url', origin + '/', '--trusted-host', host]
const child = spawn(process.env.DSH_BIN || 'dsh', args, { stdio: ['ignore', 'pipe', 'pipe'] })
for (const stream of [child.stdout, child.stderr]) {
  createInterface({ input: stream }).on('line', line => {
    // Never log the printed startup URL, its token, or other private application data.
    const prefix = 'dsh web: ' + origin + '/?token='
    const value = line.replace(/\x1b\[[\d;]*m/g, '').split(prefix)[1]?.trim()
    if (value && /^[A-Za-z0-9_-]{20,256}$/.test(value)) {
      if (lstatSync(loginFile,{throwIfNoEntry:false})) unlinkSync(loginFile)
      writeFileSync(loginFile, origin + '/?token=' + value + '\n', {mode:0o600, flag:'wx'})
      console.log('DSH Web ready')
    }
  })
}
child.on('exit', code => process.exit(code ?? 1))
for (const signal of ['SIGTERM','SIGINT']) process.on(signal, () => child.kill(signal))
'''

SITE_TEMPLATE = r'''@DOMAIN@ {
	header {
		>Cache-Control "private, no-store"
		Referrer-Policy no-referrer
		X-Content-Type-Options nosniff
		X-Frame-Options DENY
	}
	reverse_proxy 127.0.0.1:3080 {
		stream_timeout 1h
		header_down Cache-Control "private, no-store"
		# DSH listens on plain HTTP behind Caddy, so mark its cookies Secure here.
		header_down Set-Cookie "^(.*)$" "$1; Secure"
	}
}
'''


def render_site(c):
    return MANAGED + "\n" + SITE_TEMPLATE.replace("@DOMAIN@", c["domain"])


def render_web(c):
    user = "root" if c["root"] else WEB
    limits = "" if c["root"] else """NoNewPrivileges=true
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=-/run/dsh-web
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
CapabilityBoundingSet=
"""
    return f"""{MANAGED}
[Unit]
Description=DeepSeek Harness Web
After=network.target

[Service]
User={user}
Group={user}
StateDirectory=dsh-web
StateDirectoryMode=0700
WorkingDirectory={DATA}
Environment=HOME={DATA}
Environment=DSH_HOME={DATA}/.dsh
Environment=DSH_BIN={APP}/{c["release"]}/node_modules/.bin/dsh
Environment=PATH={APP}/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile={DOMAIN_ENV}
ExecStartPre=+/usr/bin/install -d -o {user} -g {user} -m 0700 {RUNTIME}
ExecStart={APP}/node/bin/node {APP}/entry.mjs
Restart=always
RestartSec=5
UMask=0077
{limits}
[Install]
WantedBy=multi-user.target
"""


def text(path):
    return path.read_text() if path.exists() else ""


def load():
    c = json.loads(CONFIG.read_text())
    validate(c)
    return c


def caddyfile(source, domain):
    source = re.sub(r"^" + re.escape(IMPORT) + r"\n?", "", source, flags=re.M)
    if domain:
        require(not re.search(r"(?im)^[ \t]*(?:https?://)?" + re.escape(domain)
                              + r"(?=[:\s,{]|$)", source), "该域名已在其他 Caddy 站点中使用。")
        return source.rstrip() + "\n\n" + IMPORT + "\n"
    return source


def protected_paths():
    return [CONFIG, DOMAIN_ENV, UNIT, CLI, APP / "entry.mjs", CADDY, SITE]


def snapshot(paths):
    BACKUPS.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=BACKUPS))
    files = []
    for path in paths:
        require(not path.is_symlink(), f"发现符号链接，未改动 {path}")
        if path.exists():
            st = path.stat()
            atomic(directory / path.name, path.read_bytes())
            files.append((path, st.st_mode & 0o777, st.st_uid, st.st_gid))
        else:
            files.append((path, None, None, None))
    atomic(directory / "manifest.json", json.dumps(files, default=str))
    print("配置备份", directory)
    return directory, files


def restore(directory, files):
    for path, mode, uid, gid in files:
        if mode is None:
            path.unlink(missing_ok=True)
        else:
            atomic(path, (directory / path.name).read_bytes(), mode, (uid, gid))


def write_caddy(c):
    domain = c["domain"] if c else None
    source = CADDY.read_text()
    require(not SITE.exists() or text(SITE).startswith(MANAGED + "\n"), "站点片段不是脚本管理的文件。")
    new = caddyfile(source, domain)
    if domain:
        atomic(SITE, render_site(c), 0o640, (0, pwd.getpwnam("caddy").pw_gid))
    else:
        SITE.unlink(missing_ok=True)
    if source != new:
        st = CADDY.stat()
        atomic(CADDY, new, st.st_mode & 0o777, (st.st_uid, st.st_gid))
    run("caddy", "validate", "--config", CADDY, "--adapter", "caddyfile")


def reload_caddy():
    if active("caddy"):
        ctl("reload", "caddy")
    else:
        ctl("enable", "--now", "caddy")


def ready(c):
    # A token link only exists while DSH's own token login is on; an SSO plugin can turn it off.
    if not c["domain"] and not text(RUNTIME / "login-url").startswith("http://127.0.0.1:3080/?token="):
        return False
    conn = http.client.HTTPConnection("127.0.0.1", 3080, timeout=2)
    try:
        conn.request("GET", "/", headers={"Host": c["domain"]} if c["domain"] else {})
        return conn.getresponse().status in (200, 302, 401, 403)
    finally:
        conn.close()


def wait_ready(c):
    for _ in range(45):
        try:
            if active(WEB) and ready(c):
                return
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(1)
    raise Problem("服务就绪检查超时，请检查 journalctl -u dsh-web。")


def check_managed():
    require(text(CLI).startswith("#!/usr/bin/python3 -I\n"), "管理命令被替换，停止操作。")
    require(text(UNIT).startswith(MANAGED + "\n"), "DSH 服务配置已被替换，停止操作。")


def write_settings(c):
    atomic(CONFIG, json.dumps(c, indent=2) + "\n")
    atomic(DOMAIN_ENV, "DSH_DOMAIN=" + (c["domain"] or "localhost") + "\n")
    atomic(APP / "entry.mjs", ENTRY, 0o644)
    atomic(UNIT, render_web(c), 0o644)
    CLI.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    atomic(CLI, Path(__file__).read_bytes(), 0o755)


def apply(old, new):
    """Make changes only after all downloads. Roll back managed files and service states."""
    public = bool(new and new["domain"])
    site = bool(old and old["domain"]) or public
    if new:
        validate(new)
    if old:
        check_managed()
        if public and not old["domain"]:
            prerequisites(True)
    paths = [p for p in protected_paths() if site or p not in (SITE, CADDY)]
    backup = snapshot(paths)
    units = [WEB] + (["caddy"] if site else [])
    states = {n: (active(n), active(n, "is-enabled")) for n in units}
    started = False
    try:
        if site:
            write_caddy(new)
        if new:
            write_settings(new)
            run("systemd-analyze", "verify", UNIT)
        started = True
        if old and old["domain"] and not public:
            # Close the public site before DSH changes its address.
            reload_caddy()
        if not new:
            ctl("disable", "--now", WEB)
            for path in paths:
                if path != CADDY:
                    path.unlink(missing_ok=True)
            ctl("daemon-reload")
            return
        ctl("daemon-reload")
        ctl("enable", WEB)
        if new != old or not active(WEB):
            ctl("restart", WEB)
        wait_ready(new)
        if public:
            reload_caddy()
    except BaseException:
        print("操作失败，正在还原配置。", file=sys.stderr)
        if started and UNIT.exists():
            run("systemctl", "disable", "--now", WEB, check=False)
        restore(*backup)
        ctl("daemon-reload")
        if started:
            for name, (running, enabled) in states.items():
                if enabled:
                    ctl("enable", name)
                if running:
                    if name == "caddy":
                        reload_caddy()
                    else:
                        ctl("start", name)
                elif name == "caddy":
                    ctl("stop", name)
                    if not enabled:
                        ctl("disable", name)
        raise


def describe(c):
    print("\n运行身份", "root" if c["root"] else WEB)
    if c["root"]:
        print("⚠ 所有能登录 DSH 的人都能管理整台服务器。")
    if c["domain"]:
        print("访问地址 https://" + c["domain"])
    else:
        print("仅本机访问，关闭外部入口。")


def login_link(c):
    path = RUNTIME / "login-url"
    for _ in range(10):
        if path.exists():
            break
        time.sleep(.5)
    else:
        print("没有 Token 登录链接。若已在插件中关闭 Token 登录，请改用插件提供的登录方式。")
        return
    if not c["domain"]:
        print("请通过 SSH 将本机 3080 转发到服务器 127.0.0.1:3080。")
    if confirm("在当前终端显示含私密令牌的登录链接？"):
        print(path.read_text().strip())


def check_port(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            raise Problem(f"端口 {port} 已占用，请先确认已有服务。")
    except ConnectionRefusedError:
        pass


def ask_domain(c):
    c["domain"] = hostname(ask("DSH 访问域名", c["domain"]))
    require(confirm("域名已解析到本机，并已放行 TCP 80 和 443？", True), "已取消。")


def silent_options(args):
    parser = argparse.ArgumentParser(prog="dsh.sh", allow_abbrev=False,
                                     description="静默安装或修改 DSH Web 配置。")
    parser.add_argument("--silent", required=True, action="store_true", help="无需交互，不显示登录令牌")
    parser.add_argument("--configure", action="store_true", help="修改已有安装，保留未指定的设置")
    parser.add_argument("--if-match", help="只修改指定修订的配置")
    parser.add_argument("--user", choices=("root", WEB), help="DSH 运行账号")
    access = parser.add_mutually_exclusive_group()
    access.add_argument("--local", action="store_true", help="仅本机访问")
    access.add_argument("--domain", help="通过系统 Caddy 提供 HTTPS，需已解析域名并开放 80 和 443")
    parser.add_argument("--version", help="指定 DSH 版本，全新安装默认 latest")
    options = parser.parse_args(args)
    if options.configure:
        require(options.user or options.local or options.domain or options.version, "请指定需要修改的设置。")
        require(options.if_match is None or re.fullmatch("[0-9a-f]{64}", options.if_match), "配置修订无效。")
    else:
        require(options.user and (options.local or options.domain) and options.if_match is None,
                "全新安装需要指定运行账号和访问方式。")
        if options.version is None:
            options.version = "latest"
    require(options.version in (None, "latest") or re.fullmatch(EXACT, options.version), "DSH 版本无效。")
    if options.domain is not None:
        options.domain = hostname(options.domain)
    return options


def current_settings(c):
    check_managed()
    version = package_version(c)
    require(re.fullmatch(EXACT, version), "已安装的 DSH 版本无效。")
    revision = hashlib.sha256(json.dumps([c, version], sort_keys=True).encode()).hexdigest()
    return dict(user="root" if c["root"] else WEB, domain=c["domain"], version=version, revision=revision)


def configure(options):
    old = load()
    settings = current_settings(old)
    if options.if_match and options.if_match != settings["revision"]:
        raise StaleConfig("配置已更改，请重新读取。")
    new = old.copy()
    if options.user:
        new["root"] = options.user == "root"
    if options.local or options.domain:
        new["domain"] = options.domain or ""
    if options.version and options.version != settings["version"]:
        meta = registry(options.version)
        if meta["version"] != settings["version"]:
            binaries()
            install_dsh(new, meta)
    if new != old:
        apply(old, new)


def install(options=None):
    silent = options is not None
    require(not CONFIG.exists() and not CONFIG.is_symlink(), "已存在 DSH 配置，请使用 dshctl 管理。")
    require(not any(p.exists() or p.is_symlink() for p in (CLI, SITE, DOMAIN_ENV, UNIT)),
            "目标路径已有配置，停止安装以避免覆盖。")
    require(not APP.is_symlink() and
            (not APP.exists() or not any(APP.iterdir()) or text(APP / ".oneclick") == MANAGED)
            and not (APP / "entry.mjs").exists(), "程序目录有其他内容，停止安装以避免覆盖。")
    require(not DATA.is_symlink() and not DATA.is_mount(), "请先核对工作目录及挂载点。")
    require(not run("systemctl", "show", WEB, "-p", "FragmentPath", "--value", capture=True,
                    check=False, stderr=subprocess.DEVNULL), f"检测到现有 {WEB} 服务，停止安装。")
    if not silent and not confirm("未检测到受管的 DSH Web，是否安装？", True):
        return
    if shutil.which("dsh"):
        require(not silent, "检测到独立 dsh 命令，请在交互模式确认。")
        require(confirm("已检测到独立 dsh 命令。另行安装 Web 实例并保留原命令？"), "已取消。")
    if DATA.exists() and any(DATA.iterdir()):
        require(not silent, "数据目录非空，请在交互模式确认是否复用。")
        require(confirm(f"发现 {DATA} 中有数据。确认复用并更新目录属主？"), "已取消。")
    check_port(3080)
    if silent:
        c = dict(root=options.user == "root", release="app", domain=options.domain or "")
    else:
        c = dict(root=confirm("以 root 身份运行 DSH？", True), release="app", domain="")
        if confirm("通过域名访问？将使用 Caddy 提供 HTTPS", True):
            ask_domain(c)
    meta = registry(options.version if silent else "latest")
    if not silent:
        print("将安装官方 " + DSH + "@" + meta["version"])
        describe(c)
        if not confirm("确认安装？"):
            return
    prerequisites(bool(c["domain"]))
    APP.mkdir(mode=0o755, parents=True, exist_ok=True)
    atomic(APP / ".oneclick", MANAGED)
    binaries()
    install_dsh(c, meta)
    apply(None, c)
    if silent:
        return
    print("安装成功。以后运行 sudo dshctl 即可管理。")
    login_link(c)


def uninstall(c):
    print("将移除 DSH 服务、管理命令、登录配置和受管站点，保留共享 Caddy。")
    if not confirm("确认卸载？"):
        return False
    keep = confirm("保留 DSH 数据、模型配置和工作区？", True)
    if not keep:
        require(input(f"永久删除 {DATA} 下的全部内容，请输入 DELETE  ") == "DELETE",
                "已取消卸载。")
        require(not DATA.is_symlink() and not DATA.is_mount()
                and not any(s.split()[4].startswith(str(DATA) + "/")
                            for s in Path("/proc/self/mountinfo").read_text().splitlines()),
                "数据目录含挂载点或符号链接，请手动处理。")
    apply(c, None)
    (RUNTIME / "login-url").unlink(missing_ok=True)
    if RUNTIME.is_dir() and not any(RUNTIME.iterdir()):
        RUNTIME.rmdir()
    # Preserve unrecognized files and pre-existing installation backups.
    releases = APP / "releases"
    if releases.is_dir() and not releases.is_symlink():
        for release in releases.iterdir():
            if (re.fullmatch(r"[0-9a-f]{16}", release.name) and not release.is_symlink()
                    and (release / ".dsh-release").is_file()):
                shutil.rmtree(release)
        if not any(releases.iterdir()):
            releases.rmdir()
    installed = ["node", ".oneclick"]
    if text(APP / "app/package.json") and (APP / "app/node_modules/@deepseek-ai/dsh/package.json").exists():
        installed.append("app")
    for name in installed:
        path = APP / name
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)
    if APP.is_dir():
        if any(APP.iterdir()):
            # Older installations can contain a private setup/ backup directory.
            atomic(APP / ".oneclick", MANAGED)
        else:
            APP.rmdir()
    if not keep and DATA.exists():
        shutil.rmtree(DATA)
    print(f"已卸载。保留系统账号、共享依赖与私有备份 {BACKUPS}。")
    return True


def menu():
    while True:
        c = load()
        version = package_version(c)
        print(f"\n── DSH Web {version} · {'运行中' if active(WEB) else '已停止'} ──")
        describe(c)
        print("""
 1  重启服务       2  查看日志       3  更新 DSH
 4  修改域名       5  切换运行权限   6  开启/关闭域名访问
 7  卸载           L  登录链接       0  退出""")
        op = ask("选择操作", "0").lower()
        if op == "0":
            return
        new = c.copy()
        try:
            if op == "1":
                ctl("restart", WEB)
                wait_ready(c)
                print("服务已就绪。")
                continue
            if op == "2":
                run("journalctl", "--no-pager", "-n", "50", "-u", WEB)
                continue
            if op == "l":
                login_link(c)
                continue
            if op == "3":
                meta = registry()
                if meta["version"] == version:
                    print("DSH 已是最新版本。")
                    if not os.access(APP / "node/bin/pnpm", os.X_OK) and confirm("缺少 pnpm，是否安装？", True):
                        install_pnpm()
                        print("pnpm 已安装。")
                    continue
                if not confirm(f"更新到 {meta['version']} 并重启 DSH？"):
                    continue
                binaries()
                install_dsh(new, meta)
            elif op == "4":
                require(c["domain"], "仅本机模式没有公开域名，请选择 6。")
                ask_domain(new)
            elif op == "5":
                new["root"] = not c["root"]
                print("切换身份将重启 DSH 并更新数据目录的属主。")
            elif op == "6":
                if c["domain"]:
                    new["domain"] = ""
                else:
                    ask_domain(new)
            elif op == "7":
                if uninstall(c):
                    return
                continue
            else:
                print("选项无效。")
                continue
            if new == c:
                continue
            if op != "3":
                describe(new)
                if not confirm("确认应用以上配置？"):
                    continue
            apply(c, new)
            print("已更新。")
            if new["domain"] != c["domain"] or new["root"] != c["root"]:
                login_link(new)
        except (Problem, ValueError, OSError, subprocess.CalledProcessError) as exc:
            print("操作未完成，", exc, file=sys.stderr)


def main():
    if sys.argv[1:] in (["--help"], ["-h"]):
        print("dsh-oneclick " + VERSION + " · sudo bash dsh.sh 安装，sudo dshctl 管理。")
        print("静默安装：sudo bash dsh.sh --silent --user root|dsh-web (--local | --domain 域名) [--version 版本号]")
        print("查看配置：sudo bash dsh.sh --show-config")
        print("修改配置：sudo bash dsh.sh --silent --configure [--if-match 修订] [--user root|dsh-web] [--local | --domain 域名] [--version 版本号]")
        return
    show = sys.argv[1:] == ["--show-config"]
    options = silent_options(sys.argv[1:]) if sys.argv[1:] and not show else None
    require(sys.platform == "linux" and Path("/run/systemd/system").is_dir()
            and Path("/etc/debian_version").exists() and platform.machine() in ASSETS,
            "需要使用 systemd 的 Debian / Ubuntu，架构为 amd64 或 arm64。")
    require(os.geteuid() == 0, "安装和管理服务需要 sudo 或 root。")
    require(show or options or sys.stdin.isatty(), "请在交互终端中运行，或使用 --silent。")
    os.environ["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    os.umask(0o022)
    with open("/run/dsh-oneclick.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if show:
            print(json.dumps(current_settings(load())))
            return
        if options:
            # Never let package managers consume the SSH input or mix their logs into stdout.
            with open(os.devnull, "r+b") as null:
                os.dup2(null.fileno(), 0)
                os.dup2(null.fileno(), 1)
            if options.configure:
                configure(options)
            else:
                install(options)
            return
        if not CONFIG.exists():
            install()
            return
        menu()


if __name__ == "__main__":
    try:
        main()
    except (EOFError, KeyboardInterrupt):
        sys.exit("\n已中止。")
    except BlockingIOError:
        sys.exit("已有一个管理进程正在运行。")
    except StaleConfig as exc:
        print(exc, file=sys.stderr)
        sys.exit(3)
    except (Problem, KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"操作未完成。{exc}")
DSH_MANAGER_PY

if [[ $# -eq 0 && ! -t 0 ]]; then
    python3 -I "$stage/manager.py" </dev/tty
else
    python3 -I "$stage/manager.py" "$@"
fi
