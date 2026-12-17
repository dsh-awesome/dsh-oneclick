#!/usr/bin/env bash
# dsh-oneclick | https://github.com/dsh-awesome/dsh-oneclick
set -eu
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if ! command -v python3 >/dev/null; then
    echo '未找到 python3，请先运行 apt-get install python3 ca-certificates 安装。' >&2
    exit 1
fi
stage=$(mktemp -d /tmp/dsh-oneclick.XXXXXXXX)
trap 'rm -f -- "$stage/manager.py"; rmdir -- "$stage"' EXIT
cat >"$stage/manager.py" <<'DSH_MANAGER_PY'
#!/usr/bin/python3 -I
"""DSH Web single-site manager. All prompts and generated files are UTF-8."""
import argparse
import errno
import fcntl
import glob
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
import urllib.error
import urllib.request
from pathlib import Path

VERSION = "3.0.1"
APP = Path("/opt/dsh-web")
DATA = Path("/var/lib/dsh-web")
CONFIG = Path("/etc/dsh-oneclick.json")
DOMAIN_ENV = Path("/etc/dsh-web.env")
UNIT = Path("/etc/systemd/system/dsh-web.service")
CADDY = Path("/etc/caddy/Caddyfile")
CADDY_UNIT = Path("/etc/systemd/system/caddy.service")
CADDY_RUNTIME_UNIT = Path("/run/systemd/system/caddy.service")
CADDY_MASK = Path("/var/lib/systemd/deb-systemd-helper-masked/caddy.service")
CADDY_KEY = Path("/usr/share/keyrings/caddy-stable-archive-keyring.gpg")
CADDY_REPO = Path("/etc/apt/sources.list.d/caddy-stable.list")
CADDY_KEY_SHA256 = "783dfee04b19e851a928cd87b34710213ebbe7628f98d9f34595ab83be578c00"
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
RELEASE = r"releases/[0-9a-f]{16}"


class Problem(Exception):
    pass


class StaleConfig(Problem):
    pass


class UsageError(Problem):
    pass


class Arguments(argparse.ArgumentParser):
    def error(self, message):
        raise UsageError(f"命令行参数无效（{message}），请运行 --help 查看用法。")


FAILURES = (Problem, OSError, ValueError, KeyError, subprocess.CalledProcessError)
ERRNO = {errno.ENOENT: "不存在", errno.EACCES: "没有访问权限", errno.EPERM: "没有操作权限",
         errno.ENOSPC: "磁盘空间不足", errno.EROFS: "所在文件系统只读"}


def reason(exc):
    """Describe a failure in Chinese. Python's own messages are English."""
    if isinstance(exc, Problem):
        return str(exc)
    if isinstance(exc, subprocess.CalledProcessError):
        command = Path(str(exc.cmd[0])).name
        return f"{command} 执行失败（退出码 {exc.returncode}），请查看上方输出后重试。"
    if isinstance(exc, urllib.error.URLError):
        return "网络请求失败，请检查网络或代理后重试。"
    if isinstance(exc, OSError) and exc.filename:
        problem = ERRNO.get(exc.errno, f"错误码 {exc.errno}")
        return f"{exc.filename}：{problem}，请检查该路径后重试。"
    if isinstance(exc, OSError):
        return f"系统调用失败（错误码 {exc.errno}），请检查网络和磁盘后重试。"
    if isinstance(exc, KeyError):
        return "缺少必要的系统账号或数据项，请检查后重试。"
    return "数据格式错误，请检查配置文件和网络后重试。"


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
    require(result, "输入不能为空，请重新选择该操作并填写。")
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
                    for s in labels), "域名无效，请填写完整域名，不含协议、端口或路径。")
    return value


def atomic(path, data, mode=0o600, owner=None):
    require(not path.is_symlink(), f"拒绝覆盖符号链接 {path}，请先检查路径。")
    # Files set their own mode. Directories stay traversable, e.g. /usr/share/keyrings for _apt.
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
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
    require(h.hexdigest() == digest, "下载文件的哈希校验失败，请检查网络后重试。")


def apt(*args):
    run("apt-get", "-o", "DPkg::Lock::Timeout=300", *args,
        env=dict(os.environ, DEBIAN_FRONTEND="noninteractive"))


lists_current = False


def apt_update():
    """Refresh package lists once per run. Adding a package source refreshes them again."""
    global lists_current
    if not lists_current:
        apt("update")
        lists_current = True


def prerequisites(caddy):
    missing = [pkg for exe, pkg in (("curl", "curl"), ("xz", "xz-utils"),
               ("runuser", "util-linux"), ("tar", "tar")) if not shutil.which(exe)]
    if missing:
        apt_update()
        apt("install", "-y", "ca-certificates", *missing)
    if caddy:
        ensure_caddy()


def has_caddyfile():
    require(not CADDY.parent.is_symlink() and not CADDY.is_symlink()
            and (not CADDY.parent.exists() or CADDY.parent.is_dir())
            and (not CADDY.exists() or CADDY.is_file()), f"{CADDY} 含符号链接或不是普通文件，请先核对。")
    return CADDY.is_file()


def caddy_service_conflict():
    # Only the mask left by deb-systemd-helper on removal belongs to the package.
    if os.path.lexists(CADDY_RUNTIME_UNIT):
        return True
    fragment = run("systemctl", "show", "caddy", "-p", "FragmentPath", "--value", capture=True,
                   check=False, stderr=subprocess.DEVNULL)
    if CADDY_UNIT.is_symlink() and os.readlink(CADDY_UNIT) == "/dev/null" and CADDY_MASK.is_file():
        return bool(fragment and fragment not in (str(CADDY_UNIT), "/dev/null"))
    return bool(fragment or os.path.lexists(CADDY_UNIT))


def prepare_caddy_repo():
    require(not CADDY_REPO.is_symlink() and not CADDY_KEY.is_symlink(),
            "Caddy 软件源或密钥是符号链接，请先检查。")
    apt_update()
    if CADDY_REPO.exists():
        return
    apt("install", "-y", "ca-certificates", "curl", "gnupg")
    url = "https://dl.cloudsmith.io/public/caddy/stable"
    if not CADDY_KEY.exists():
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "caddy.asc"
            key = Path(tmp) / "caddy.gpg"
            download(f"{url}/gpg.key", src, CADDY_KEY_SHA256)
            run("gpg", "--batch", "--dearmor", "-o", key, src)
            atomic(CADDY_KEY, key.read_bytes(), 0o644)
    atomic(CADDY_REPO, f"deb [signed-by={CADDY_KEY}] {url}/deb/debian any-version main\n", 0o644)
    apt("update")


def install_caddy_deb():
    backup = snapshot([CADDY]) if has_caddyfile() else None
    # dpkg remembers a deleted conffile across removal and reinstallation.
    option = "--force-confold" if backup else "--force-confmiss"
    # Keep postinst from starting the default or saved site before validation.
    ctl("mask", "--runtime", "caddy.service")
    try:
        apt("install", "-y", "-o", f"Dpkg::Options::={option}", "caddy")
    finally:
        try:
            if backup:
                restore(*backup)
        finally:
            ctl("unmask", "--runtime", "caddy.service")


def ensure_caddy():
    if not shutil.which("caddy"):
        require(not caddy_service_conflict(), "检测到已有 Caddy 服务，请先核对服务配置。")
        check_port(2019)
        created = [p for p in (CADDY_KEY, CADDY_REPO) if not os.path.lexists(p)]
        try:
            prepare_caddy_repo()
            install_caddy_deb()
        except BaseException:
            # Leave no package source behind for a Caddy that was never installed.
            for path in created:
                path.unlink(missing_ok=True)
            raise
    require(has_caddyfile(), f"未找到 {CADDY}，请先恢复标准路径的 Caddyfile。")
    require(run("systemctl", "show", "caddy", "-p", "User", "--value", capture=True)
            == "caddy", "Caddy 服务未以 caddy 用户运行，请改用官方软件包提供的 caddy 服务。")


def validate_caddy():
    try:
        run("runuser", "-u", "caddy", "--", "caddy", "validate", "--config", CADDY, "--adapter", "caddyfile")
    except subprocess.CalledProcessError:
        raise Problem(f"Caddy 配置校验失败，请检查 {CADDY} 及其导入的文件。") from None


def install_caddy():
    # A stopped or manually installed Caddy may be intentional. Leave it as-is.
    if shutil.which("caddy"):
        return
    if not has_caddyfile():
        check_port(80, public=True)
    ensure_caddy()
    try:
        validate_caddy()
        ctl("enable", "--now", "caddy")
        require(active("caddy"), "Caddy 未启动，请检查 journalctl -u caddy。")
    except BaseException:
        run("systemctl", "disable", "--now", "caddy", check=False)
        raise


def install_pnpm():
    node = APP / "node"
    command = node / "bin/pnpm"
    if os.access(command, os.X_OK) and command.is_file():
        return
    require(node.resolve().parent == APP.resolve() and not (node / "bin").is_symlink(),
            f"Node.js 安装目录异常，请检查 {node}。")
    require(not command.exists() and not command.is_symlink(), f"{command} 不是可执行文件，请先移走或核对。")
    target = node / f"pnpm-{PNPM}"
    if not target.exists():
        print(f"正在安装 pnpm {PNPM}…", flush=True)
        with tempfile.TemporaryDirectory(dir=node) as tmp:
            archive = Path(tmp) / "pnpm.tgz"
            download(f"https://registry.npmjs.org/pnpm/-/pnpm-{PNPM}.tgz", archive, PNPM_SHA512)
            run("tar", "--no-same-owner", "-xzf", archive, "-C", tmp)
            (Path(tmp) / "package").rename(target)
    entry = target / "bin/pnpm.mjs"
    require(not target.is_symlink() and entry.is_file() and os.access(entry, os.X_OK),
            f"pnpm 安装不完整，请删除 {target} 后重试。")
    command.symlink_to(Path("..") / entry.relative_to(node))


def binaries():
    require(not APP.is_symlink() and APP.stat().st_uid == 0 and not APP.stat().st_mode & 0o022,
            f"{APP} 不归 root 所有或允许其他用户写入，请先修正权限。")
    groups = {g.gr_name: g.gr_gid for g in grp.getgrall()}
    for user in (WEB, "dsh-build"):
        try:
            p = pwd.getpwnam(user)
        except KeyError:
            run("useradd", "--system", "--user-group", "--home-dir",
                DATA if user == WEB else "/nonexistent", "--shell", "/usr/sbin/nologin", user)
            continue
        require(p.pw_uid != 0 and p.pw_gid == groups.get(user)
                and p.pw_shell in ("/bin/false", "/sbin/nologin", "/usr/sbin/nologin")
                and (user != WEB or p.pw_dir == str(DATA)), f"本机已有同名账号 {user}，请核查。")
    if not (APP / "node/bin/node").exists():
        print(f"正在安装 Node.js {NODE}…", flush=True)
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
        require(resp.geturl().startswith("https://"), "npm 返回了非 HTTPS 响应，请检查网络或代理后重试。")
        meta = json.loads(resp.read(1024 * 1024))
    require(meta.get("name") == DSH and re.fullmatch(EXACT, meta.get("version", ""))
            and meta.get("dist", {}).get("integrity", "").startswith("sha512-"),
            "npm 返回的包信息无效，请稍后重试。")
    require(version in ("latest", meta["version"]), "npm 返回的 DSH 版本与请求不符，请稍后重试。")
    return meta


def install_dsh(c, meta):
    version = meta["version"]
    print(f"正在从官方 npm 安装 {DSH}@{version}…", flush=True)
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
                and (stage / "node_modules/.bin/dsh").is_file(), "DSH 包校验失败，请稍后重试。")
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

const origin = process.env.DSH_ORIGIN
if (!origin || !/^https?:\/\/[a-z0-9.-]+(:3080)?$/.test(origin)) throw new Error('Set DSH_ORIGIN')
const host = origin === 'http://127.0.0.1:3080' ? 'localhost' : new URL(origin).hostname
const loginFile = '/run/dsh-web/login-url'
if (lstatSync(loginFile,{throwIfNoEntry:false})) unlinkSync(loginFile)
const args = ['web', '--no-open', '--host', '127.0.0.1', '--port', '3080',
  '--public-url', origin + '/', '--trusted-host', host]
const child = spawn(process.env.DSH_BIN, args, { stdio: ['ignore', 'pipe', 'pipe'] })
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

SITE_TEMPLATE = r'''@ORIGIN@ {
	header {
		>Cache-Control "private, no-store"
		Referrer-Policy no-referrer
		X-Content-Type-Options nosniff
		X-Frame-Options DENY
	}
	reverse_proxy 127.0.0.1:3080 {
		stream_timeout 1h
		header_down Cache-Control "private, no-store"@COOKIE@
	}
}
'''


def origin(c):
    if not c["domain"]:
        return "http://127.0.0.1:3080"
    return ("https://" if c["https"] else "http://") + c["domain"]


def render_site(c):
    # Only the TLS site can require Secure cookies from the loopback HTTP upstream.
    cookie = '\n\t\theader_down Set-Cookie "^(.*)$" "$1; Secure"' if c["https"] else ""
    return MANAGED + "\n" + SITE_TEMPLATE.replace("@ORIGIN@", origin(c)).replace("@COOKIE@", cookie)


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
    try:
        c = json.loads(CONFIG.read_text())
    except FileNotFoundError:
        raise Problem("未找到 DSH 安装，请先运行 sudo bash dsh.sh 安装。") from None
    except ValueError:
        raise Problem(f"{CONFIG} 格式错误，请检查该文件。") from None
    require(isinstance(c, dict) and set(c) == {"root", "domain", "https", "release"}
            and type(c["root"]) is bool and type(c["https"]) is bool and isinstance(c["domain"], str)
            and (c["domain"] or not c["https"])
            and isinstance(c["release"], str) and re.fullmatch(RELEASE, c["release"]),
            f"{CONFIG} 格式错误，请检查该文件。")
    if c["domain"]:
        c["domain"] = hostname(c["domain"])
    return c


def top_level(source):
    """Return the top-level Caddyfile lines, with address lists continued after a comma joined."""
    depth, lines = 0, []
    for raw in source.splitlines():
        line = re.sub(r"(?:^|[ \t])#.*", "", raw).strip()
        if not line:
            continue
        if depth == 0:
            if lines and lines[-1].endswith(","):
                lines[-1] += " " + line
            else:
                lines.append(line)
        depth = max(0, depth + line.count("{") - line.count("}"))
    return lines


def site_hosts(path, source, seen):
    """Collect site hosts from a Caddyfile and the files it imports at the top level."""
    hosts = set()
    for line in top_level(source):
        words = line.split()
        if words[0] == "import" and len(words) > 1:
            # Caddy resolves relative imports from the importing file's directory.
            for name in sorted(glob.glob(os.path.join(path.parent, words[1]))):
                child = Path(name)
                real = child.resolve()
                if real in seen or real == SITE.resolve() or not child.is_file():
                    continue
                seen.add(real)
                try:
                    hosts |= site_hosts(child, child.read_text(), seen)
                except (OSError, UnicodeDecodeError):
                    pass
        elif line.endswith("{"):
            for address in re.split(r"[\s,]+", line[:-1].strip().lower()):
                host = re.sub(r"^[a-z][a-z0-9+.-]*://", "", address).split("/")[0]
                hosts.add(re.sub(r":[0-9]*$", "", host))
    return hosts


def caddyfile(source, domain):
    source = re.sub(r"^" + re.escape(IMPORT) + r"(?:[ \t]+#.*)?[ \t]*(?:\r?\n|\Z)", "", source, flags=re.M)
    if not domain:
        return source
    # Appending the import to a brace-less site would put the managed site inside it.
    require(all(s.endswith(("{", ",", "}")) or s.split()[0] == "import" for s in top_level(source)),
            f"{CADDY} 使用无花括号的单站点写法，请先为该站点加上花括号。")
    require(domain not in site_hosts(CADDY, source, {CADDY.resolve()}),
            f"{domain} 已在其他 Caddy 站点中使用，请更换域名或先移除该站点。")
    if source and not source.endswith("\n"):
        source += "\n"
    return source + IMPORT + "\n"


def protected_paths():
    return [CONFIG, DOMAIN_ENV, UNIT, CLI, APP / "entry.mjs", CADDY, SITE]


def snapshot(paths):
    BACKUPS.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=BACKUPS))
    files = []
    for path in paths:
        require(not path.is_symlink(), f"发现符号链接，未改动 {path}，请先检查路径。")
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
    require(not SITE.exists() or text(SITE).startswith(MANAGED + "\n"),
            f"{SITE} 不是脚本管理的文件，请先移走或核对。")
    new = caddyfile(source, domain)
    if domain:
        atomic(SITE, render_site(c), 0o640, (0, pwd.getpwnam("caddy").pw_gid))
    else:
        SITE.unlink(missing_ok=True)
    if source != new:
        st = CADDY.stat()
        atomic(CADDY, new, st.st_mode & 0o777, (st.st_uid, st.st_gid))
    validate_caddy()


def ready(c):
    # Plugins can disable token login, so check the HTTP service instead of the login file.
    conn = http.client.HTTPConnection("127.0.0.1", 3080, timeout=2)
    try:
        conn.request("GET", "/", headers={"Host": c["domain"]} if c["domain"] else {})
        return conn.getresponse().status in (200, 302, 401, 403)
    finally:
        conn.close()


def wait_ready(c):
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        try:
            if active(WEB) and ready(c):
                return
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(1)
    raise Problem(f"DSH Web 未在 45 秒内就绪，请运行 systemctl status {WEB} 查看服务状态。")


def write_settings(c):
    atomic(CONFIG, json.dumps(c, indent=2) + "\n")
    atomic(DOMAIN_ENV, "DSH_ORIGIN=" + origin(c) + "\n")
    atomic(APP / "entry.mjs", ENTRY, 0o644)
    atomic(UNIT, render_web(c), 0o644)
    atomic(CLI, Path(__file__).read_bytes(), 0o755)


def rollback(backup, states, services_changed):
    print("操作失败，正在还原配置…", file=sys.stderr)
    if services_changed and UNIT.exists():
        run("systemctl", "disable", "--now", WEB, check=False)
    restore(*backup)
    ctl("daemon-reload")
    if not services_changed:
        return
    for name, (running, enabled) in states.items():
        # Restore every service even if one fails, and keep the original error for the caller.
        try:
            restore_service(name, running, enabled)
        except (Problem, OSError, subprocess.CalledProcessError):
            print(f"未能恢复 {name} 的运行状态，请运行 systemctl status {name} 检查。", file=sys.stderr)


def restore_service(name, running, enabled):
    if name == WEB:
        if enabled:
            ctl("enable", WEB)
        if running:
            ctl("start", WEB)
        return
    if running:
        validate_caddy()
        ctl("reload" if active("caddy") else "start", "caddy")
    else:
        ctl("stop", "caddy")
    if enabled != active("caddy", "is-enabled"):
        ctl("enable" if enabled else "disable", "caddy")


def apply(old, new):
    """Make changes only after all downloads. Roll back managed files and service states."""
    public = bool(new and new["domain"])
    site = bool(old and old["domain"]) or public
    if old:
        require(text(CLI).startswith("#!/usr/bin/python3 -I\n"), f"{CLI} 已被替换，未做改动，请先核对。")
        require(text(UNIT).startswith(MANAGED + "\n"), f"{UNIT} 已被替换，未做改动，请先核对。")
        if public and not old["domain"]:
            prerequisites(True)
    if site:
        require(has_caddyfile(), "未找到 Caddyfile，请先检查 Caddy 配置。")
    paths = [p for p in protected_paths() if site or p not in (SITE, CADDY)]
    backup = snapshot(paths)
    states = {n: (active(n), active(n, "is-enabled")) for n in [WEB] + (["caddy"] if site else [])}
    services_changed = False
    try:
        if site:
            write_caddy(new)
        if new:
            write_settings(new)
            run("systemd-analyze", "verify", UNIT)
        services_changed = True
        if old and old["domain"] and not public and active("caddy"):
            # Close the public site before DSH changes its address. A stopped Caddy stays stopped.
            ctl("reload", "caddy")
        if not new:
            ctl("disable", "--now", WEB)
            for path in paths:
                if path != CADDY:
                    path.unlink(missing_ok=True)
            ctl("daemon-reload")
            return
        ctl("daemon-reload")
        ctl("enable", WEB)
        ctl("restart", WEB)
        wait_ready(new)
        if public and active("caddy"):
            ctl("reload", "caddy")
        elif public:
            ctl("enable", "--now", "caddy")
    except BaseException:
        rollback(backup, states, services_changed)
        raise


def describe(c):
    print("\n运行账号", "root" if c["root"] else WEB)
    if c["root"]:
        print("注意：所有能登录 DSH 的人都能管理整台服务器。")
    if c["domain"]:
        print("访问地址 " + origin(c))
        if not c["https"]:
            print("HTTP 不加密登录令牌和会话内容，请仅在可信网络使用。")
    else:
        print("仅本机访问，关闭外部入口。")


def login_link(c):
    path = RUNTIME / "login-url"
    for _ in range(10):
        if path.exists():
            break
        time.sleep(.5)
    else:
        print("没有令牌登录链接。若已在插件中关闭令牌登录，请改用插件提供的登录方式。")
        return
    if not c["domain"]:
        print("请通过 SSH 将本机 3080 转发到服务器 127.0.0.1:3080。")
    if confirm("在当前终端显示含私密令牌的登录链接？"):
        print(path.read_text().strip())


def check_port(port, public=False):
    # Binding finds listeners on any address that would conflict, not only those on loopback.
    if public:
        candidates = ((socket.AF_INET6, "::"), (socket.AF_INET, "0.0.0.0"))
    else:
        candidates = ((socket.AF_INET, "127.0.0.1"),)
    for family, address in candidates:
        try:
            with socket.socket(family) as sock:
                if family == socket.AF_INET6:
                    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.bind((address, port))
                return
        except OSError as exc:
            require(exc.errno != errno.EADDRINUSE, f"端口 {port} 已占用，请先确认已有服务。")


def check_site(c):
    """Refuse a domain that Caddy cannot serve before anything is downloaded or installed."""
    if not c["domain"]:
        return
    if has_caddyfile():
        caddyfile(CADDY.read_text(), c["domain"])
    if not shutil.which("caddy") or not active("caddy"):
        for port in (80, 443) if c["https"] else (80,):
            check_port(port, public=True)


def ask_domain(c):
    https = confirm("启用 HTTPS？", c["https"] if c["domain"] else True)
    c["domain"] = hostname(ask("DSH 访问域名是什么？", c["domain"]))
    c["https"] = https
    ports = "80 和 443" if https else "80"
    require(confirm(f"域名已解析到本机，并已放行 TCP {ports}？", True), "已取消。")


def silent_options(args):
    if "--silent" not in args:
        raise UsageError("命令行参数需要与 --silent 一起使用，请运行 --help 查看用法。")
    parser = Arguments(prog="dsh.sh", allow_abbrev=False, add_help=False)
    for flag in ("--silent", "--caddy-only", "--configure", "--http"):
        parser.add_argument(flag, action="store_true")
    parser.add_argument("--if-match")
    parser.add_argument("--user", choices=("root", WEB))
    access = parser.add_mutually_exclusive_group()
    access.add_argument("--local", action="store_true")
    access.add_argument("--domain")
    parser.add_argument("--version")
    options = parser.parse_args(args)
    if options.caddy_only:
        require(not options.configure and options.if_match is None and options.user is None
                and not options.local and options.domain is None and not options.http
                and options.version is None,
                "--caddy-only 不能与 DSH 安装或配置参数一起使用，请只保留 --silent --caddy-only。")
        return options
    require(not options.http or options.domain, "--http 需要同时指定 --domain。")
    options.https = bool(options.domain) and not options.http
    if options.configure:
        require(options.user or options.local or options.domain or options.version,
                "未指定需要修改的设置，请至少指定 --user、--local、--domain 或 --version 之一。")
        require(options.if_match is None or re.fullmatch("[0-9a-f]{64}", options.if_match),
                "配置修订无效，请使用 --show-config 返回的 revision。")
    else:
        require(options.user and (options.local or options.domain) and options.if_match is None,
                "全新安装需要指定运行账号和访问方式，请指定 --user 及 --local 或 --domain。")
        if options.version is None:
            options.version = "latest"
    require(options.version in (None, "latest") or re.fullmatch(EXACT, options.version),
            "DSH 版本无效，请填写 latest 或确切的版本号。")
    if options.domain is not None:
        options.domain = hostname(options.domain)
    return options


def current_settings(c):
    version = package_version(c)
    revision = hashlib.sha256(json.dumps([c, version], sort_keys=True).encode()).hexdigest()
    return dict(user="root" if c["root"] else WEB, domain=c["domain"], https=c["https"],
                version=version, revision=revision)


def configure(options):
    old = load()
    settings = current_settings(old)
    if options.if_match and options.if_match != settings["revision"]:
        raise StaleConfig("配置已被修改，请用 --show-config 重新读取后再修改。")
    new = old.copy()
    if options.user:
        new["root"] = options.user == "root"
    if options.local or options.domain:
        new.update(domain=options.domain or "", https=options.https)
    check_site(new)
    meta = None
    if options.version and options.version != settings["version"]:
        meta = registry(options.version)
        if meta["version"] == settings["version"]:
            meta = None
    if meta or new != old:
        change(old, new, meta)


def remove_release(release):
    path = APP / release
    if re.fullmatch(RELEASE, release) and not path.is_symlink() and (path / ".dsh-release").is_file():
        shutil.rmtree(path)


def change(old, new, meta=None):
    """Install the DSH release in meta if given, apply the settings and keep only the release in use."""
    if meta:
        binaries()
        install_dsh(new, meta)
    previous = old["release"] if old else None
    try:
        apply(old, new)
    except BaseException:
        if new["release"] != previous:
            remove_release(new["release"])
        raise
    if previous and new["release"] != previous:
        remove_release(previous)


def install(options=None):
    silent = options is not None
    require(not os.path.lexists(CONFIG), "已存在 DSH 配置，请使用 dshctl 管理。")
    require(not any(os.path.lexists(p) for p in (CLI, SITE, DOMAIN_ENV, UNIT)),
            f"{CLI}、{SITE}、{DOMAIN_ENV} 或 {UNIT} 已存在，请先核对后移走。")
    require(not APP.is_symlink() and
            (not APP.exists() or not any(APP.iterdir()) or text(APP / ".oneclick") == MANAGED)
            and not (APP / "entry.mjs").exists(), f"{APP} 中有其他内容，请先清空或移走。")
    require(not DATA.is_symlink() and not DATA.is_mount(), f"{DATA} 是符号链接或挂载点，请先核对。")
    require(not run("systemctl", "show", WEB, "-p", "FragmentPath", "--value", capture=True,
                    check=False, stderr=subprocess.DEVNULL), f"已有 {WEB} 服务，请先核对后停用并移除。")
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
        c = dict(root=options.user == "root", domain=options.domain or "", https=options.https)
    else:
        c = dict(root=confirm("以 root 账号运行 DSH？", True), domain="", https=False)
        if confirm("通过域名访问？", True):
            ask_domain(c)
    check_site(c)
    meta = registry(options.version if silent else "latest")
    if not silent:
        print("将安装官方 " + DSH + "@" + meta["version"])
        describe(c)
        if not confirm("确认安装？"):
            return
    prerequisites(bool(c["domain"]))
    atomic(APP / ".oneclick", MANAGED)
    change(None, c, meta)
    if silent:
        return
    print("安装成功。以后运行 sudo dshctl 即可管理。")
    login_link(c)


def uninstall(c):
    print("将移除 DSH 服务、管理命令和受管站点，保留系统 Caddy 和其他站点。")
    if not confirm("确认卸载？"):
        return False
    keep = confirm("保留 DSH 数据、模型配置和工作区？", True)
    if not keep:
        require(input(f"永久删除 {DATA} 下的全部内容，请输入 DELETE  ") == "DELETE", "已取消。")
        require(not DATA.is_symlink() and not DATA.is_mount()
                and not any(s.split()[4].startswith(str(DATA) + "/")
                            for s in Path("/proc/self/mountinfo").read_text().splitlines()),
                "数据目录含挂载点或符号链接，请手动处理。")
    apply(c, None)
    (RUNTIME / "login-url").unlink(missing_ok=True)
    if RUNTIME.is_dir() and not any(RUNTIME.iterdir()):
        RUNTIME.rmdir()
    releases = APP / "releases"
    if releases.is_dir() and not releases.is_symlink():
        for release in releases.iterdir():
            remove_release(f"releases/{release.name}")
        if not any(releases.iterdir()):
            releases.rmdir()
    for name in ("node", ".oneclick"):
        path = APP / name
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)
    if APP.is_dir() and not any(APP.iterdir()):
        APP.rmdir()
    if not keep and DATA.exists():
        shutil.rmtree(DATA)
    print(f"已卸载。保留系统 Caddy、系统账号和备份 {BACKUPS}。")
    return True


def update_dsh(c, version):
    meta = registry()
    if meta["version"] == version:
        print("DSH 已是最新版本。")
    elif confirm(f"更新到 {meta['version']} 并重启 DSH？"):
        change(c, c.copy(), meta)
        print("已更新。")


def edit_settings(c, op):
    new = c.copy()
    if op == "4":
        require(c["domain"], "仅本机模式没有公开域名，请选择 6。")
        ask_domain(new)
    elif op == "5":
        new["root"] = not c["root"]
        print("切换运行账号将重启 DSH 并更新数据目录的属主。")
    elif op == "6":
        if c["domain"]:
            new.update(domain="", https=False)
        else:
            ask_domain(new)
    if new == c:
        return
    check_site(new)
    describe(new)
    if confirm("确认应用以上配置？"):
        change(c, new)
        print("已更新。")
        login_link(new)


def menu():
    while True:
        c = load()
        version = package_version(c)
        print(f"\nDSH Web {version}，{'运行中' if active(WEB) else '已停止'}")
        describe(c)
        print("""
 1  重启服务       2  查看日志       3  更新 DSH
 4  域名与 HTTPS   5  切换运行账号   6  开启/关闭域名访问
 7  卸载           L  登录链接       0  退出""")
        op = ask("要执行哪项操作？", "0").lower()
        if op == "0":
            return
        try:
            if op == "1":
                ctl("restart", WEB)
                wait_ready(c)
                print("服务已就绪。")
            elif op == "2":
                run("journalctl", "--no-pager", "-n", "50", "-u", WEB)
            elif op == "3":
                update_dsh(c, version)
            elif op in ("4", "5", "6"):
                edit_settings(c, op)
            elif op == "7":
                if uninstall(c):
                    return
            elif op == "l":
                login_link(c)
            else:
                print("选项无效，请输入菜单中的编号或字母。")
        except FAILURES as exc:
            print(f"操作未完成。{reason(exc)}", file=sys.stderr)


def run_silent(options):
    # Never let package managers consume the SSH input or mix their logs into stdout.
    with open(os.devnull, "r+b") as null:
        os.dup2(null.fileno(), 0)
        os.dup2(null.fileno(), 1)
    if options.caddy_only:
        install_caddy()
    elif options.configure:
        configure(options)
    else:
        install(options)


def main():
    if sys.argv[1:] in (["--help"], ["-h"]):
        print("dsh-oneclick " + VERSION)
        print("安装：sudo bash dsh.sh")
        print("管理：sudo dshctl")
        print("仅安装 Caddy：sudo bash dsh.sh --silent --caddy-only")
        print("静默安装：sudo bash dsh.sh --silent --user root|dsh-web "
              "(--local | --domain 域名 [--http]) [--version 版本号]")
        print("查看配置：sudo dshctl --show-config")
        print("修改配置：sudo dshctl --silent --configure [--if-match 修订] [--user root|dsh-web] "
              "[--local | --domain 域名 [--http]] [--version 版本号]")
        return
    show = sys.argv[1:] == ["--show-config"]
    options = silent_options(sys.argv[1:]) if sys.argv[1:] and not show else None
    require(sys.platform == "linux" and Path("/run/systemd/system").is_dir()
            and Path("/etc/debian_version").exists() and platform.machine() in ASSETS,
            "当前系统不受支持，请在使用 systemd 的 Debian 或 Ubuntu（amd64 或 arm64）上运行。")
    require(os.geteuid() == 0, "需要 root 权限，请使用 sudo 运行。")
    require(show or options or sys.stdin.isatty(), "未检测到交互终端，请在终端中运行，或使用 --silent。")
    os.environ["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    os.umask(0o022)
    with open("/run/dsh-oneclick.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if show:
            print(json.dumps(current_settings(load())))
        elif options:
            run_silent(options)
        elif CONFIG.exists():
            menu()
        else:
            install()


if __name__ == "__main__":
    try:
        main()
    except (EOFError, KeyboardInterrupt):
        sys.exit("\n已中止。")
    except BlockingIOError:
        sys.exit("已有一个管理进程正在运行，请等待其结束后重试。")
    except StaleConfig as exc:
        print(exc, file=sys.stderr)
        sys.exit(3)
    except UsageError as exc:
        # Keep argparse's exit status for invalid arguments.
        print(f"操作未完成。{exc}", file=sys.stderr)
        sys.exit(2)
    except FAILURES as exc:
        sys.exit(f"操作未完成。{reason(exc)}")
DSH_MANAGER_PY

if [[ $# -eq 0 && ! -t 0 ]]; then
    python3 -I "$stage/manager.py" </dev/tty
else
    python3 -I "$stage/manager.py" "$@"
fi
