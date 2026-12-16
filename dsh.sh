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
import base64
import copy
import errno
import fcntl
import getpass
import hashlib
import http.client
import ipaddress
import ssl
import json
import os
import platform
import grp
import pwd
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

VERSION = "2.0.0"
APP = Path("/opt/dsh-web")
DATA = Path("/var/lib/dsh-web")
SSO = Path("/etc/dsh-sso")
CONFIG = Path("/etc/dsh-oneclick.json")
DOMAIN_ENV = Path("/etc/dsh-web.env")
UNITS = Path("/etc/systemd/system")
GATE = "dsh-caddy"
ADMIN = "unix//run/dsh-caddy/admin.sock"
LEGACY_SITE = Path("/etc/caddy/dsh-oneclick.conf")
LEGACY_MAIN = Path("/etc/caddy/Caddyfile")
CLI = Path("/usr/local/bin/dshctl")
BACKUPS = Path("/var/backups/dsh-oneclick")
RUNTIME = Path("/run/dsh-web")
WEB = "dsh-web"
AUTH = "dsh-sso"
MANAGED = "# Managed by dsh-oneclick"
CADDY_VERSION = "2.11.9"
# SHA-512 from the official caddy_2.11.9_checksums.txt.
CADDY_DIGESTS = {
    "amd64": "0e85544340290a16ce4bfb76fe7d65e9de1bf3a6e67f5ccfff30b30d27ea4c73e078077b7bf3e58ae60b6b12e44327705287059c775bca5782e8ee85ea7edd75",
    "arm64": "9e5e76d7888542924de2c25353ae87c5f77e2a22c5b1198633cae13688922282e05383d142599205c88d8d80eee5e967d291214d7abce4835329a191b20dd6e0",
}
NODE = "24.24.0"
PNPM = "11.28.5"
PNPM_SHA512 = ("484563d30b4c2ad27cb48aa94ff2b302dbcebc8ff6bf28816c2589886e146ce7"
               "f76f354f3bc1a438e6f5e9768c302aa0a6f7add8232903cd4cf81426cbc14d9e")
PROXY = "7.15.6"
# Node SHASUMS256.txt and oauth2-proxy GitHub release digests, pinned together.
ASSETS = {
    "x86_64": ("x64", "amd64",
        "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17",
        "91b3e86d9c2de679a516e6696704e3fd1acf67e8b8f7be77b618f086f72fb1f0"),
    "aarch64": ("arm64", "arm64",
        "1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31",
        "3593e50daa517eaa8f8d0966b95786a61a4cdf491694dc9091b8cd32daa85d56"),
}


def gateway():
    return APP / "caddy"


def site():
    return gateway() / "Caddyfile"


def binary():
    return gateway() / ("caddy-" + CADDY_VERSION)


class Problem(Exception):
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
    return run("systemctl", mode, "--quiet", name, check=False,
               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0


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


def issuer(value):
    value = value.strip()
    parsed = urllib.parse.urlsplit(value)
    require(re.fullmatch(r"https://[a-zA-Z0-9.-]+(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~/-]*)?", value)
            and parsed.hostname and parsed.port != 0, "Issuer 必须是 HTTPS 地址。")
    hostname(parsed.hostname)
    return value


def emails(value):
    result = []
    for item in re.split(r"[\s,，]+", value.strip()):
        if not item:
            continue
        item = item.lower()
        local, _, domain = item.partition("@")
        require(re.fullmatch(r"[a-z0-9_+.-]{1,64}", local)
                and not local.startswith(".") and not local.endswith(".")
                and ".." not in local and domain and not domain.endswith("."),
                "请填写有效的邮箱地址。")
        address = local + "@" + hostname(domain)
        if address not in result:
            result.append(address)
    require(0 < len(result) <= 100, "请保留 1 到 100 个授权邮箱。")
    return result


def ip_literal(value):
    require("%" not in value, "IP 地址不能带接口名称。")
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        raise Problem("请输入有效的访问 IP。") from None
    require(not address.is_unspecified and not address.is_multicast, "请填写具体访问 IP。")
    return str(address)


def authority(c):
    if not c["remote"]:
        return "127.0.0.1:3080"
    host = c["domain"] or c["ip"]
    if ":" in host:
        host = f"[{host}]"
    default = 443 if c["ssl"] else 80
    return host if c["port"] == default else f'{host}:{c["port"]}'


def origin(c):
    return ("https://" if c["remote"] and c["ssl"] else "http://") + authority(c)


def validate(c):
    require(all(type(c[k]) is bool for k in ("root", "sso", "remote", "ssl")), "配置格式错误。")
    require(re.fullmatch(r"app|releases/[a-z0-9.-]+", c["release"])
            and Path(c["release"]).name not in ("", ".", "..", "releases"), "安装路径无效。")
    require(c["remote"] or not c["sso"], "仅本机模式不能开启 SSO。")
    if c.get("domain"):
        c["domain"] = hostname(c["domain"])
    if c["remote"]:
        check_number(c["port"], c["ssl"])
        if c["ssl"]:
            require(c["domain"], "启用 SSL 必须填写域名。")
            require(c["cert"] in ("alpn", "http", "manual"), "证书模式无效。")
        elif not c["domain"]:
            c["ip"] = ip_literal(c["ip"])
    if c.get("issuer") or c["sso"]:
        c["issuer"] = issuer(c["issuer"])
        require(re.fullmatch(r"[a-zA-Z0-9._:@/+~-]{1,512}", c["client_id"]),
                "Client ID 无效，请检查特殊字符。")
        c["emails"] = emails(",".join(c["emails"]))
        require(c["secret"] and len(c["secret"]) <= 8192 and
                not any(x in c["secret"] for x in "\x00\r\n"), "Client Secret 无效。")


def fetch_json(url):
    with urllib.request.urlopen(url, timeout=15) as resp:
        require(resp.geturl().startswith("https://"), "拒绝非 HTTPS 响应。")
        return json.loads(resp.read(1024 * 1024))


def discovery(c):
    url = c["issuer"]
    meta = fetch_json(url.rstrip("/") + "/.well-known/openid-configuration")
    require(meta.get("issuer") == url, "OIDC Issuer 与发现文档不匹配，请核对路径和结尾斜线。")
    for key in ("authorization_endpoint", "token_endpoint", "jwks_uri"):
        endpoint = urllib.parse.urlsplit(meta.get(key, ""))
        require(endpoint.scheme == "https" and endpoint.hostname, f"无效的 OIDC 端点 {key}")
    methods = meta.get("code_challenge_methods_supported")
    require(methods is None or "S256" in methods, "登录服务需要支持 S256 PKCE。")


def callback(c):
    return origin(c) + "/oauth2/callback"


def show_callback(c):
    print("\n请在身份服务的 OIDC 应用里登记下列回调地址")
    print(callback(c))
    if not c["ssl"]:
        print("⚠ 身份服务必须允许该 HTTP 回调。仅建议在可信内网或 VPN 中使用。")
    print("授权码模式，需支持 S256、openid profile email 和已验证的邮箱。")


def configure_sso(c):
    require(c["remote"], "请先启用远程访问。")
    show_callback(c)
    c["issuer"] = issuer(ask("SSO 地址（OIDC Issuer）", c.get("issuer", "")))
    c["client_id"] = ask("Client ID", c.get("client_id", ""))
    hint = "（回车保留原值）" if c.get("secret") else ""
    c["secret"] = getpass.getpass(f"Client Secret{hint}  ") or c.get("secret", "")
    c["emails"] = emails(ask("授权邮箱，多个用逗号隔开", ",".join(c.get("emails", []))))
    c["sso"] = True
    validate(c)
    discovery(c)


def manage_users(c):
    require(c.get("emails"), "请先配置 SSO。")
    users = c["emails"]
    for i, user in enumerate(users, 1):
        print(f"  {i}. {user}")
    action = ask("a 添加    d 删除    0 返回", "0").lower()
    if action == "a":
        c["emails"] = emails(",".join(users) + "," + ask("新增邮箱"))
    elif action == "d":
        require(len(users) > 1, "不能删除最后一个邮箱，可先添加替代账号。")
        i = int(ask("删除序号")) - 1
        require(0 <= i < len(users), "序号无效。")
        print("将删除", users.pop(i))
    else:
        require(action == "0", "选项无效。")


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


def prerequisites():
    missing = [pkg for exe, pkg in (("curl", "curl"), ("xz", "xz-utils"),
               ("runuser", "util-linux"), ("tar", "tar")) if not shutil.which(exe)]
    if missing:
        apt("update")
        apt("install", "-y", "ca-certificates", *missing)


def gateway_env():
    return {"HOME": str(gateway() / "state"),
            "XDG_DATA_HOME": str(gateway() / "data"),
            "XDG_CONFIG_HOME": str(gateway() / "config")}


def install_gateway(arch, tmp, archive):
    directory = gateway()
    require(not directory.is_symlink(), "Caddy 目录不能是符号链接。")
    directory.mkdir(mode=0o755, exist_ok=True)
    require(directory.stat().st_uid == 0 and not directory.stat().st_mode & 0o022,
            "Caddy 安装目录必须由 root 管理。")
    require(not any(directory.iterdir()) or text(directory / ".oneclick") == MANAGED,
            "项目内 caddy 目录含非受管文件，停止安装。")
    atomic(directory / ".oneclick", MANAGED)
    for path in gateway_env().values():
        require(not Path(path).is_symlink(), f"拒绝使用符号链接 {path}")
        run("install", "-d", "-o", GATE, "-g", GATE, "-m", "0700", path)
    if not binary().is_file():
        print("正在安装项目独立 Caddy", CADDY_VERSION, flush=True)
        stem = f"caddy_{CADDY_VERSION}_linux_{arch}.tar.gz"
        download(f"https://github.com/caddyserver/caddy/releases/download/v{CADDY_VERSION}/{stem}",
                 archive, CADDY_DIGESTS[arch])
        run("tar", "--no-same-owner", "-xzf", archive, "-C", tmp, "caddy")
        atomic(binary(), (Path(tmp) / "caddy").read_bytes(), 0o755)
    require(not binary().is_symlink() and binary().stat().st_uid == 0 and
            not binary().stat().st_mode & 0o022, "请检查项目 Caddy 文件权限。")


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


def binaries(c):
    node_arch, go_arch, node_sha, proxy_sha = ASSETS[platform.machine()]
    APP.mkdir(mode=0o755, parents=True, exist_ok=True)
    require(not APP.is_symlink() and APP.stat().st_uid == 0 and not APP.stat().st_mode & 0o022,
            "程序目录必须由 root 管理，且不能允许其他用户写入。")
    for user in [WEB, "dsh-build"] + ([GATE] if c["remote"] else []):
        try:
            p = pwd.getpwnam(user)
            require(p.pw_uid != 0 and p.pw_gid == grp.getgrnam(user).gr_gid
                    and p.pw_shell in ("/bin/false", "/sbin/nologin", "/usr/sbin/nologin")
                    and (user != WEB or p.pw_dir == str(DATA)), f"本机已有同名账号 {user}，请核查。")
        except KeyError:
            run("useradd", "--system", "--user-group", "--home-dir",
                DATA if user == WEB else "/nonexistent", "--shell", "/usr/sbin/nologin", user)
    with tempfile.TemporaryDirectory(dir=APP) as tmp:
        archive = Path(tmp) / "package"
        if not (APP / "node/bin/node").exists():
            print("正在安装 Node.js", NODE, flush=True)
            stem = f"node-v{NODE}-linux-{node_arch}"
            download(f"https://nodejs.org/dist/v{NODE}/{stem}.tar.xz", archive, node_sha)
            run("tar", "--no-same-owner", "-xJf", archive, "-C", tmp)
            (Path(tmp) / stem).rename(APP / "node")
        install_pnpm()
        if c["remote"]:
            install_gateway(go_arch, tmp, archive)
        if c["sso"] and not (APP / "oauth2-proxy").exists():
            stem = f"oauth2-proxy-v{PROXY}.linux-{go_arch}"
            download(f"https://github.com/oauth2-proxy/oauth2-proxy/releases/download/v{PROXY}/{stem}.tar.gz",
                     archive, proxy_sha)
            run("tar", "--no-same-owner", "-xzf", archive, "-C", tmp, stem + "/oauth2-proxy")
            atomic(APP / "oauth2-proxy", (Path(tmp) / stem / "oauth2-proxy").read_bytes(), 0o755)


def package_version(c):
    meta = APP / c["release"] / "node_modules/@deepseek-ai/dsh/package.json"
    return json.loads(meta.read_text())["version"]


def install_dsh(c, meta):
    version = meta["version"]
    require(meta["name"] == "@deepseek-ai/dsh" and re.fullmatch(r"[a-zA-Z0-9.+-]+", version)
            and meta["dist"]["integrity"].startswith("sha512-"), "npm 返回的包信息无效。")
    print("正在从官方 npm 安装 @deepseek-ai/dsh@" + version, flush=True)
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
            "--save-exact", f"@deepseek-ai/dsh@{version}", cwd=stage)
        lock = json.loads((stage / "package-lock.json").read_text())
        info = lock["packages"]["node_modules/@deepseek-ai/dsh"]
        require(info["integrity"] == meta["dist"]["integrity"] and info["version"] == version
                and (stage / "node_modules/.bin/dsh").is_file(), "DSH 包校验失败。")
        run("chown", "-hR", "root:root", stage)
        run("chmod", "-R", "go-w,a+rX", stage)
        stage.rename(target)
        atomic(target / ".dsh-release", version + "\n")
    c["release"] = str(target.relative_to(APP))


# Keep the DSH process credential out of browser URLs and journald in SSO mode.
ENTRY = r'''// Private entry socket. Caddy must perform SSO and check the email allowlist before proxying here.
import { spawn } from 'node:child_process'
import { createServer, request } from 'node:http'
import { createInterface } from 'node:readline'
import { chmodSync, lstatSync, unlinkSync, writeFileSync } from 'node:fs'
import { createHash } from 'node:crypto'

const url = new URL(process.env.DSH_ORIGIN)
const {origin, host} = url
const sso = process.env.DSH_SSO === '1'
const secure = url.protocol === 'https:'
const loginFile = '/run/dsh-web/login-url'
if (lstatSync(loginFile,{throwIfNoEntry:false})) unlinkSync(loginFile)
const port = Number(process.env.DSH_PORT || 3080)
const socket = process.env.DSH_ENTRY_SOCKET || '/run/dsh-web/entry.sock'
const cookieName = 'dsh-auth-' + createHash('sha256').update(host).digest('base64url')
const child = spawn(process.env.DSH_BIN || 'dsh', [
  'web', '--no-open', '--host', '127.0.0.1', '--port', String(port),
  '--public-url', origin + '/', '--trusted-host', host
], { stdio: ['ignore', 'pipe', 'pipe'] })
let loginPath
for (const stream of [child.stdout, child.stderr]) {
  createInterface({ input: stream }).on('line', line => {
    // Never log the printed startup URL, its token, or other private application data.
    const prefix = 'dsh web: ' + origin + '/?token='
    const plain = line.replace(/\x1b\[[\d;]*m/g, '')
    const value = plain.split(prefix)[1]?.trim()
    if (value && /^[A-Za-z0-9_-]{20,256}$/.test(value)) {
      loginPath = '/?token=' + value
      if (!sso) {
        if (lstatSync(loginFile,{throwIfNoEntry:false})) unlinkSync(loginFile)
        writeFileSync(loginFile,origin + loginPath + '\n',{mode:0o600,flag:'wx'})
      }
      console.log('DSH Web ready')
    }
  })
}
child.on('exit', code => process.exit(code ?? 1))
for (const signal of ['SIGTERM','SIGINT']) process.on(signal, () => child.kill(signal))

function upstream(path, cookie, agent) {
  return new Promise((resolve,reject) => {
    const req = request({
      hostname: '127.0.0.1', port, method: 'GET', path,
      headers: { host, 'user-agent': agent, ...(cookie ? {cookie} : {}) },
      signal: AbortSignal.timeout(15000)
    }, resolve)
    req.on('error', reject)
    req.end()
  })
}
const server = createServer(async (req,res) => {
  const fail = status => { res.writeHead(status, {'Cache-Control':'no-store'}); res.end() }
  if (req.method !== 'GET' || !['/', '/index.html'].includes(req.url.split('?')[0]) ||
      req.headers.host !== host || (req.headers.origin && req.headers.origin !== origin) ||
      (req.headers['sec-fetch-site'] === 'cross-site' && req.headers['sec-fetch-mode'] !== 'navigate'))
    return fail(403)
  if (!loginPath) return fail(503)
  try {
    const agent = req.headers['user-agent'] || 'DSH Web'
    const current = req.headers.cookie?.split(/;\s*/).find(c => c.startsWith(cookieName + '='))
    const login = await upstream(loginPath,current,agent)
    login.resume()
    const session = login.headers['set-cookie']?.find(c => c.startsWith(cookieName + '='))
    if (login.statusCode !== 303 || !session || !session.includes('HttpOnly') || !session.includes('SameSite=Strict')) return fail(502)
    const page = await upstream('/',session.split(';')[0],agent)
    if (page.statusCode !== 200 || !page.headers['content-type']?.includes('text/html')) {
      page.resume()
      return fail(502)
    }
    const headers = {...page.headers, 'cache-control':'no-store', 'set-cookie':session + (secure ? '; Secure' : '')}
    for (const key of ['connection','keep-alive','transfer-encoding','upgrade']) delete headers[key]
    res.writeHead(200,headers)
    page.on('error', () => res.destroy())
    page.pipe(res)
  } catch { fail(502) }
})
if (lstatSync(socket,{throwIfNoEntry:false})?.isSocket()) unlinkSync(socket)
if (sso) server.listen(socket, () => chmodSync(socket,0o660))
'''

SSO_ROUTE = r'''		request_header -X-Auth-Request-Redirect
		request_header -X-Auth-Request-Email
		request_header -X-Forwarded-Uri
		request_header -X-Forwarded-Method
		request_header -X-Forwarded-User
		request_header -X-Original-URL
		request_header -Authorization
		@oidc path /oauth2 /oauth2/*
		reverse_proxy @oidc 127.0.0.1:4180

		reverse_proxy 127.0.0.1:4180 {
			method GET
			rewrite /oauth2/auth
			header_up X-Forwarded-Method {method}
			header_up X-Forwarded-Uri {uri}
			@ok status 202
			handle_response @ok {
				request_header X-Auth-Request-Email {rp.header.X-Auth-Request-Email}
			}
			@signIn status 401
			handle_response @signIn {
				redir * /oauth2/start?rd=/ 302
			}
		}
		@unauthorized not header_regexp Email X-Auth-Request-Email `(?i)^(@EMAILS@)$`
		respond @unauthorized 403
		request_header -X-Auth-Request-Email
		request_header -Remote-User
		@dshCookie header_regexp dshcookie Cookie "(?:^|;[ ]*)(dsh-auth-@SESSION_ID@=[a-zA-Z0-9_.-]+)(?:;|$)"
		vars @dshCookie dsh_session {re.dshcookie.1}
		request_header -Cookie
		request_header Cookie {vars.dsh_session}
		@entry {
			method GET
			path / /index.html
		}
		reverse_proxy @entry unix//run/dsh-web/entry.sock {
			header_up Host @AUTHORITY@
		}
'''


def render_site(c, pending=False):
    # Disable implicit listeners. ACME sees port 80 only by explicit opt-in.
    automatic = "disable_redirects" if c["ssl"] and c["cert"] != "manual" else "off"
    lines = ["{", f"\tadmin {ADMIN}", "\tpersist_config off",
             f"\tauto_https {automatic}", "\tservers {", "\t\tprotocols h1 h2", "\t}", "}",
             origin(c) + " {"]
    if c["ssl"]:
        if c["cert"] == "manual":
            lines.append(f"\ttls {gateway()}/fullchain.pem {gateway()}/privkey.pem")
        else:
            lines.extend(["\ttls {", "\t\tissuer acme {"])
            if c["cert"] == "alpn":
                lines.extend(["\t\t\tdisable_http_challenge",
                              f'\t\t\talt_tlsalpn_port {c["port"]}'])
            else:
                lines.append("\t\t\tdisable_tlsalpn_challenge")
            lines.extend(["\t\t}", "\t}"])
    if pending:
        lines.extend(["\trespond 503", "}"])
        return "\n".join(lines) + "\n"
    lines.extend(["\theader {", '\t\t>Cache-Control "private, no-store"',
                  "\t\tReferrer-Policy no-referrer", "\t\tX-Content-Type-Options nosniff",
                  "\t\tX-Frame-Options DENY", "\t}", "\troute {",
                  "\t\trequest_header Host " + authority(c)])
    if c["sso"]:
        pattern = "|".join(re.escape(addr) for addr in c["emails"])
        digest = hashlib.sha256(authority(c).encode()).digest()
        session_id = base64.urlsafe_b64encode(digest).decode().rstrip("=")
        lines.append(SSO_ROUTE.replace("@AUTHORITY@", authority(c)).replace("@SESSION_ID@", session_id)
                     .replace("@EMAILS@", pattern).rstrip())
    lines.extend(["\t\treverse_proxy 127.0.0.1:3080 {", "\t\t\tstream_timeout 1h",
                  '\t\t\theader_down Cache-Control "private, no-store"'])
    if c["ssl"]:
        lines.append('\t\t\theader_down Set-Cookie "^(.*)$" "$1; Secure"')
    lines.extend(["\t\t}", "\t}", "}"])
    return "\n".join(lines) + "\n"


def render_gateway(c):
    capability = "CAP_NET_BIND_SERVICE" if c["port"] < 1024 or uses_http_challenge(c) else ""
    env = "\n".join(f"Environment={k}={v}" for k, v in gateway_env().items())
    return f"""{MANAGED}
[Unit]
Description=DSH private Caddy
Wants=network-online.target
After=network-online.target dsh-web.service dsh-sso.service

[Service]
User={GATE}
Group={GATE}
RuntimeDirectory={GATE}
RuntimeDirectoryMode=0700
WorkingDirectory={gateway()}
{env}
ExecStart={binary()} run --config {site()} --adapter caddyfile
ExecReload={binary()} reload --config {site()} --adapter caddyfile --address {ADMIN}
Restart=on-failure
RestartSec=5
AmbientCapabilities={capability}
CapabilityBoundingSet={capability}
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths={' '.join(gateway_env().values())}
PrivateTmp=yes
PrivateDevices=yes
UMask=0077

[Install]
WantedBy=multi-user.target
"""


def render_web(c):
    user = "root" if c["root"] else WEB
    directory = f"-g {GATE} -m 2750" if c["sso"] else f"-g {user} -m 0700"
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
ExecStartPre=+/usr/bin/install -d -o {user} {directory} {RUNTIME}
ExecStart={APP}/node/bin/node {APP}/entry.mjs
Restart=always
RestartSec=5
UMask=0077
{limits}
[Install]
WantedBy=multi-user.target
"""


AUTH_UNIT = r"""# Managed by dsh-oneclick
[Unit]
Description=DSH Web OIDC sign-in
Wants=network-online.target
After=network-online.target

[Service]
DynamicUser=yes
EnvironmentFile=/etc/dsh-sso/client.env
EnvironmentFile=/etc/dsh-sso/provider.env
LoadCredential=client-secret:/etc/dsh-sso/client-secret
LoadCredential=cookie-secret:/etc/dsh-sso/cookie-secret
LoadCredential=allowed-emails:/etc/dsh-sso/allowed-emails
ExecStart=/opt/dsh-web/oauth2-proxy \
  --provider=oidc --code-challenge-method=S256 --insecure-oidc-skip-nonce=false \
  "--scope=openid profile email" --client-secret-file=%d/client-secret \
  --cookie-secret-file=%d/cookie-secret --authenticated-emails-file=%d/allowed-emails \
  --redirect-url=@CALLBACK@ \
  --http-address=127.0.0.1:4180 --upstream=static://404 \
  --skip-provider-button --reverse-proxy --trusted-proxy-ip=127.0.0.1/32 \
  --set-xauthrequest --pass-basic-auth=false --pass-user-headers=false \
  --cookie-name=@COOKIE@ --cookie-secure=@SECURE@ --cookie-httponly --cookie-samesite=lax \
  --cookie-expire=8h --request-logging=false
Restart=on-failure
RestartSec=10
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=true
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
"""


def render_auth(c):
    cookie = "__Host-dsh_sso" if c["ssl"] else "dsh_sso"
    return (AUTH_UNIT.replace("@CALLBACK@", callback(c)).replace("@COOKIE@", cookie)
            .replace("@SECURE@", str(c["ssl"]).lower()))


def text(path):
    return path.read_text() if path.exists() else ""


def unit(name):
    return UNITS / (name + ".service")


def read_env(path, name):
    match = re.search("^" + name + r"=(.+)$", path.read_text(), re.M)
    require(match, f"缺少 {name}，请检查 {path}")
    return match[1].strip()


def load_auth(c):
    c["secret"] = (SSO / "client-secret").read_text().rstrip("\r\n")
    c["emails"] = emails((SSO / "allowed-emails").read_text())
    return c


def read_config():
    c = json.loads(CONFIG.read_text())
    if c.get("issuer"):
        load_auth(c)
    return c


def load():
    c = read_config()
    validate(c)
    return c


def legacy():
    service = text(unit(WEB))
    require("ExecStart=/opt/dsh-web/node/bin/node /opt/dsh-web/entry.mjs" in service
            and "DSH_BIN=/opt/dsh-web/app/node_modules/.bin/dsh" in service
            and "/opt/dsh-web/oauth2-proxy" in text(unit(AUTH))
            and (APP / "node/bin/node").is_file(), "发现其他安装，请先核对现有部署，不会自动覆盖。")
    user = read_env(unit(WEB), "User")
    require(user in ("root", WEB), "原服务使用了其他运行用户。")
    c = dict(release="app", sso=True, root=user == "root",
             domain=read_env(DOMAIN_ENV, "DSH_DOMAIN"),
             issuer=read_env(SSO / "provider.env", "OAUTH2_PROXY_OIDC_ISSUER_URL"),
             client_id=read_env(SSO / "client.env", "OAUTH2_PROXY_CLIENT_ID"))
    load_auth(c)
    package_version(c)
    return c


def protected_paths():
    return [CONFIG, DOMAIN_ENV, unit(WEB), unit(AUTH), unit(GATE), CLI, APP / "entry.mjs",
            site(), gateway() / "fullchain.pem", gateway() / "privkey.pem"] + [
        SSO / f for f in ("allowed-emails", "client-id", "client.env",
                          "client-secret", "cookie-secret", "provider.env")]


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


def gate_file(path, value):
    atomic(path, value, 0o640, (0, pwd.getpwnam(GATE).pw_gid))


def write_gateway(c, pending=False):
    gate_file(site(), render_site(c, pending))
    run("runuser", "-u", GATE, "--", "/usr/bin/env", "-i",
        *(f"{k}={v}" for k, v in gateway_env().items()), binary(),
        "validate", "--config", site(), "--adapter", "caddyfile")


class GatewayError(Problem):
    pass


def probe_gateway(c, pending=False):
    # Connect directly to this instance with real SNI and trust checks, even behind NAT.
    with socket.create_connection(("127.0.0.1", c["port"]), timeout=3) as tcp:
        conn = http.client.HTTPConnection(authority(c), timeout=3)
        try:
            conn.sock = (ssl.create_default_context().wrap_socket(tcp, server_hostname=c["domain"])
                         if c["ssl"] else tcp)
            conn.request("GET", "/", headers={"Host": authority(c)})
            response = conn.getresponse()
            if pending:
                return response.status == 503
            if c["sso"]:
                return response.status == 302 and response.getheader("Location", "").startswith("/oauth2/start")
            return response.status in (200, 401, 403)
        finally:
            conn.close()


def wait_gateway(c, pending=False):
    issuing = pending and c["cert"] != "manual"
    if issuing:
        print("正在等待 Caddy 申请证书并校验证书链和域名，最多等待 120 秒。", flush=True)
    deadline = time.monotonic() + (120 if issuing else 15)
    reason = "入口服务尚未启动"
    while time.monotonic() < deadline:
        if active(GATE):
            try:
                if probe_gateway(c, pending):
                    return
                reason = "入口返回了非预期的 HTTP 状态"
            except ssl.SSLCertVerificationError as exc:
                reason = str(exc)
                if not issuing:
                    break
            except (OSError, http.client.HTTPException) as exc:
                reason = str(exc)
        time.sleep(1)
    detail = "SSL 证书验证" if pending else "访问入口检查"
    raise GatewayError(f"{detail}失败，{reason}。请核对 DNS、端口转发和防火墙，查看 journalctl -u {GATE}。")


class EntryConnection(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(3)
        self.sock.connect(str(RUNTIME / "entry.sock"))


def ready(c):
    if c["sso"]:
        auth = http.client.HTTPConnection("127.0.0.1", 4180, timeout=2)
        try:
            auth.request("GET", "/oauth2/auth", headers={"Host": authority(c), "X-Forwarded-Proto": "https" if c["ssl"] else "http"})
            if auth.getresponse().status != 401:
                return False
        finally:
            auth.close()
        sock = (RUNTIME / "entry.sock").stat()
        if sock.st_gid != pwd.getpwnam(GATE).pw_gid or sock.st_mode & 0o777 != 0o660:
            return False
        conn = EntryConnection(authority(c))
    else:
        if not text(RUNTIME / "login-url").startswith(origin(c) + "/?token="):
            return False
        conn = http.client.HTTPConnection("127.0.0.1", 3080, timeout=2)
    try:
        conn.request("GET", "/", headers={"Host": authority(c)})
        return conn.getresponse().status in ((200,) if c["sso"] else (200, 401, 403))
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
    raise Problem("服务就绪检查超时，请检查 journalctl -u dsh-web -u dsh-sso。")


def write_settings(c, rotate):
    validate(c)
    atomic(CONFIG, json.dumps({k: v for k, v in c.items() if k not in ("secret", "emails")},
                              indent=2) + "\n")
    atomic(DOMAIN_ENV, f'DSH_ORIGIN={origin(c)}\nDSH_SSO={int(c["sso"])}\n')
    atomic(APP / "entry.mjs", ENTRY, 0o644)
    atomic(unit(WEB), render_web(c), 0o644)
    if c.get("issuer"):
        SSO.mkdir(mode=0o700, exist_ok=True)
        atomic(SSO / "allowed-emails", "\n".join(c["emails"]) + "\n")
        atomic(SSO / "client-id", c["client_id"])
        atomic(SSO / "client.env", "OAUTH2_PROXY_CLIENT_ID=" + c["client_id"] + "\n")
        atomic(SSO / "client-secret", c["secret"])
        atomic(SSO / "provider.env", "OAUTH2_PROXY_OIDC_ISSUER_URL=" + c["issuer"] + "\n")
        if rotate or not (SSO / "cookie-secret").exists():
            atomic(SSO / "cookie-secret", secrets.token_bytes(32))
    if c["sso"]:
        atomic(unit(AUTH), render_auth(c), 0o644)
    if c["remote"]:
        atomic(unit(GATE), render_gateway(c), 0o644)
    if not CLI.parent.exists():
        CLI.parent.mkdir(mode=0o755, parents=True)
    atomic(CLI, Path(__file__).read_bytes(), 0o755)


def check_unit_free(name):
    require(not run("systemctl", "show", name, "-p", "FragmentPath", "--value", capture=True,
                    check=False, stderr=subprocess.DEVNULL), f"检测到现有 {name} 服务，停止操作。")


def apply(old, new, adopt=False, pem=None):
    """Only touch project units. Keep an unauthenticated old route away from a new backend."""
    if new:
        validate(new)
    if old and not adopt:
        require(unit(WEB).exists(), "DSH 服务配置缺失，停止操作。")
        require(text(CLI).startswith("#!/usr/bin/python3 -I\n"), "管理命令被替换，停止操作。")
    units = [WEB, AUTH, GATE]
    remote = bool(new and new["remote"])
    was_remote = bool(old and old.get("remote"))
    enabled = [WEB] if new else []
    if new and new["sso"]:
        enabled.append(AUTH)
    if remote:
        enabled.append(GATE)
    for name in units:
        if not unit(name).exists() and name in enabled:
            check_unit_free(name)
        elif unit(name).exists() and not (adopt and name in (WEB, AUTH)):
            require(text(unit(name)).startswith(MANAGED + "\n"), f"{name} 服务配置已被替换，停止操作。")
    require(not gateway().is_symlink(), "Caddy 目录不能是符号链接。")
    paths = protected_paths()
    remove_gateway = not new and text(gateway() / ".oneclick") == MANAGED
    if not (remote or was_remote or remove_gateway):
        paths = [p for p in paths if p.parent != gateway()]
    backup = snapshot(paths)
    states = {n: (active(n), active(n, "is-enabled")) for n in units if unit(n).exists()}
    pending = remote and new["ssl"] and (
        pem is not None or not was_remote or not old["ssl"] or origin(old) != origin(new)
        or old["cert"] != new["cert"])
    rotate = not old or not new or adopt or any(old.get(k) != new.get(k) for k in
        ("issuer", "remote", "domain", "ip", "port", "ssl", "sso", "client_id", "secret", "emails", "root"))
    web_changed = (not old or not new or adopt or old["sso"] != new["sso"] or origin(old) != origin(new)
                   or old["root"] != new["root"] or old["release"] != new["release"])
    touched = set()
    try:
        if remote:
            try:
                if pem:
                    gate_file(gateway() / "fullchain.pem", pem[0])
                    gate_file(gateway() / "privkey.pem", pem[1])
                write_gateway(new, pending)
            except (OSError, subprocess.CalledProcessError) as exc:
                raise GatewayError(f"独立 Caddy 配置或证书校验失败，{exc}") from exc
        if new:
            write_settings(new, rotate)
            run("systemd-analyze", "verify", *(unit(n) for n in enabled))
        if GATE in states:
            touched.add(GATE)
            ctl("stop", GATE)
        for name in reversed(units):
            if name in states and name not in enabled:
                touched.add(name)
                ctl("disable", "--now", name)
                unit(name).unlink(missing_ok=True)
        if not new:
            for path in paths:
                path.unlink(missing_ok=True)
            ctl("daemon-reload")
            return
        if was_remote and not remote:
            site().unlink(missing_ok=True)
        ctl("daemon-reload")
        if pending:
            touched.add(GATE)
            try:
                ctl("start", GATE)
                wait_gateway(new, pending=True)
                write_gateway(new)
            except subprocess.CalledProcessError as exc:
                raise GatewayError("证书准备失败，请检查 dsh-caddy 日志。") from exc
        if new["sso"] and (rotate or states.get(AUTH) != (True, True)):
            touched.add(AUTH)
            ctl("enable", AUTH)
            ctl("restart", AUTH)
        if web_changed or states.get(WEB) != (True, True):
            touched.add(WEB)
            ctl("enable", WEB)
            ctl("restart", WEB)
        wait_ready(new)
        if remote:
            touched.add(GATE)
            try:
                ctl("enable", GATE)
                ctl("reload" if pending else "start", GATE)
                wait_gateway(new)
            except subprocess.CalledProcessError as exc:
                raise GatewayError("启动入口失败，请检查端口占用及 dsh-caddy 日志。") from exc
    except BaseException:
        print("操作失败，正在还原配置。", file=sys.stderr)
        for name in reversed(units):
            if name in touched and unit(name).exists():
                run("systemctl", "disable", "--now", name, check=False)
        restore(*backup)
        if not old and SSO.is_dir() and not any(SSO.iterdir()):
            SSO.rmdir()
        if touched:
            ctl("daemon-reload")
            for name, (running, enabled_before) in states.items():
                if name not in touched:
                    continue
                if enabled_before:
                    ctl("enable", name)
                if running:
                    ctl("start", name)
        raise


def describe(c):
    print("\n运行身份", "root" if c["root"] else WEB)
    if c["root"]:
        print("⚠ 所有获准进入 DSH 的人都能管理整台服务器。")
    if c["remote"]:
        print("远程访问", origin(c), "  独立服务", GATE)
        if c["ssl"]:
            print("SSL 已开启", {"http": "HTTP-01（使用 80 端口）", "alpn": "TLS-ALPN-01（公网 443）",
                                 "manual": "导入证书，需自行更新"}[c["cert"]])
        else:
            print("⚠ HTTP 明文传输会暴露登录凭据和会话，请仅在可信内网或 VPN 使用。")
    else:
        print("仅本机访问", origin(c))
    if c["sso"]:
        print("SSO", c["issuer"], "  允许登录", "、".join(c["emails"]))
        print("回调地址", callback(c))
    else:
        print("登录方式  DSH 官方启动令牌")


def login(c):
    require(not c["sso"], "SSO 模式不提供启动令牌。")
    if not c["remote"]:
        print("请通过 SSH 将本机 3080 转发到服务器 127.0.0.1:3080。")
    if confirm("在当前终端显示含私密令牌的登录链接？"):
        url = text(RUNTIME / "login-url").strip()
        require(url.startswith(origin(c) + "/?token="), "服务还未就绪，请稍后重试。")
        print(url)


def get_package():
    return fetch_json("https://registry.npmjs.org/@deepseek-ai%2fdsh/latest")


def check_number(port, secure):
    require(type(port) is int and 1 <= port <= 65535, "端口应为 1 到 65535 的整数。")
    require(port != (80 if secure else 443), "Caddy 不支持在 80 使用 HTTPS 或在 443 使用 HTTP。")
    require(port not in (3080, 4180), "3080 和 4180 是 DSH 内部端口，请换一个端口。")


def check_port(port, public=False):
    addresses = [(socket.AF_INET, "0.0.0.0" if public else "127.0.0.1")]
    if public and socket.has_ipv6:
        addresses.append((socket.AF_INET6, "::"))
    for family, host in addresses:
        try:
            with socket.socket(family) as sock:
                if family == socket.AF_INET6:
                    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.bind((host, port))
                sock.listen(1)
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                continue
            raise Problem(f"端口 {port} 已占用或无法监听，请更换端口。{exc}") from exc


def uses_http_challenge(c):
    return c["remote"] and c["ssl"] and c["cert"] == "http"


def check_ports(c, old):
    if not c["remote"]:
        return
    owned = set()
    if old and old.get("remote") and active(GATE):
        owned.add(old["port"])
    if c["port"] not in owned:
        check_port(c["port"], public=True)
    if uses_http_challenge(c) and 80 not in owned:
        check_port(80, public=True)
    if c["sso"] and not (old and old["sso"]):
        check_port(4180)


def local_addresses():
    result = []
    if shutil.which("hostname"):
        output = run("hostname", "-I", capture=True, check=False, stderr=subprocess.DEVNULL)
        for addr in output.split():
            try:
                parsed = ipaddress.ip_address(addr)
                if not (parsed.is_loopback or parsed.is_link_local):
                    result.append(str(parsed))
            except ValueError:
                continue
    return result


class Back(Problem):
    pass


def check_dns(c):
    name = c["domain"]
    try:
        records = {str(ipaddress.ip_address(info[4][0]))
                   for info in socket.getaddrinfo(name, None, type=socket.SOCK_STREAM)}
    except socket.gaierror as exc:
        raise Problem(f"域名 {name} 解析失败，{exc}。请检查 A、AAAA 记录并等待解析生效。") from exc
    require(records, "未查到 A 或 AAAA 记录。")
    print("当前解析", "、".join(sorted(records)))
    extra = records.difference(local_addresses())
    if extra:
        print("以下地址未出现在本机网卡上", "、".join(sorted(extra)))
        require(confirm("如使用 NAT 或端口转发，请核对所有 A/AAAA 记录。确认均可到达此主机？"),
                "解析地址尚未确认。")


def dns_prompt(c):
    addresses = local_addresses()
    print(f'请将 {c["domain"]} 的 A/AAAA 记录指向这台主机的访问地址。')
    if addresses:
        print("本机网卡地址（NAT 环境请使用对应的公网地址）", "、".join(addresses))
    print("请放行 TCP 访问端口", c["port"])
    if c["cert"] == "http":
        print("申请和续期还需公网 TCP 80 直达本机 80。")
    elif c["cert"] == "alpn":
        print("申请和续期需要公网 TCP 443 直达本机", c["port"], "端口，不能在上游终止 TLS。")
    while True:
        if not confirm("已配置好 DNS 和端口，开始检测？", True):
            raise Back("返回访问设置。")
        try:
            check_dns(c)
            return
        except Problem as exc:
            print(exc)
            if ask("1 重试解析    2 返回修改域名或端口", "1") == "1":
                continue
            raise Back("返回访问设置。")


def read_pem():
    chain = Path(ask("证书链文件路径（PEM）"))
    key = Path(ask("私钥文件路径（无密码 PEM）"))
    require(all(p.is_absolute() and p.is_file() and p.stat().st_size < 1024 * 1024
                for p in (chain, key)), "请填写已有 PEM 文件的绝对路径。")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(chain, key, password=b"")
    return chain.read_bytes(), key.read_bytes()


def choose_cert(c):
    if c["port"] == 443:
        print("将通过 443 自动签发，不占用 80 端口。")
        return "alpn"
    print("自定义 HTTPS 端口需要单独选择证书验证方式。")
    print(" 1  允许 Caddy 使用 80 端口申请和续期（HTTP-01）")
    print(" 2  已将公网 443 透明转发至所选端口（TLS-ALPN-01）")
    print(" 3  导入已有 PEM 证书，手动更新，不额外占用 80 或 443")
    mode = ask("选择证书方式，0 返回", "0")
    if mode == "0":
        raise Back("返回访问设置。")
    require(mode in ("1", "2", "3"), "选项无效。")
    return {"1": "http", "2": "alpn", "3": "manual"}[mode]


def access_settings(c, old):
    while True:
        try:
            previous = c["ssl"]
            c["ssl"] = confirm("启用 SSL（HTTPS）？", previous)
            default_port = c.get("port") if c["ssl"] == previous else None
            if c["ssl"]:
                c["domain"] = hostname(ask("DSH 访问域名（必填）", c.get("domain", "")))
            else:
                print("⚠ HTTP 会明文传输凭据与会话，请仅用于可信内网或 VPN。")
                name = input("访问域名（可选，留空使用 IP）  ").strip()
                c["domain"] = hostname(name) if name else ""
                if not name:
                    addresses = local_addresses()
                    default = c.get("ip") or (addresses[0] if addresses else "")
                    c["ip"] = ip_literal(ask("浏览器访问的服务器 IP", default))
            c["port"] = int(ask("HTTPS 端口" if c["ssl"] else "HTTP 端口",
                                str(default_port or (443 if c["ssl"] else 8080))))
            check_number(c["port"], c["ssl"])
            if c["ssl"]:
                c["cert"] = choose_cert(c)
            check_ports(c, old)
            if c["ssl"]:
                dns_prompt(c)
            return
        except (Problem, ValueError) as exc:
            print(exc)
            if not confirm("重新填写远程访问设置？", True):
                raise Back("已返回，配置未变更。") from None


def select_sso(c, old):
    while True:
        c["sso"] = confirm("启用 SSO 登录？（关闭时使用官方 Token）", c.get("resume_sso", True))
        if not c["sso"]:
            return
        try:
            check_ports(c, old)
            trial = copy.deepcopy(c)
            configure_sso(trial)
            c.update(trial)
            return
        except (Problem, ValueError, OSError) as exc:
            print("SSO 配置失败，", exc)
            if not confirm("返回登录方式设置？", True):
                raise Back("已取消配置。") from None


def access_wizard(c, old):
    c["remote"] = True
    c["sso"] = False
    access_settings(c, old)
    select_sso(c, old)


def apply_interactive(old, c, fresh=False, adopt=False, import_cert=False):
    """Retry just the failed stage. Never silently downgrade TLS or authentication."""
    package = get_package() if fresh else None
    if package:
        print("将安装官方 @deepseek-ai/dsh@" + package["version"])
    installed = False
    while True:
        validate(c)
        describe(c)
        if not confirm("确认安装？" if fresh and not installed else "确认应用以上配置？"):
            return False
        try:
            check_ports(c, old)
        except Problem as exc:
            print(exc)
            if not confirm("返回修改远程访问和登录设置？", True):
                return False
            access_wizard(c, old)
            continue
        prerequisites()
        if fresh and not installed:
            APP.mkdir(mode=0o755, parents=True, exist_ok=True)
            require(APP.stat().st_uid == os.geteuid() and not APP.stat().st_mode & 0o022,
                    "程序目录必须由 root 管理，且不能允许其他用户写入。")
            atomic(APP / ".oneclick", MANAGED)
        binaries(c)
        if fresh and not installed:
            install_dsh(c, package)
            installed = True
        pem = None
        try:
            if c["remote"] and c["ssl"] and c["cert"] == "manual" and (
                    import_cert or not old or c["domain"] != old.get("domain")
                    or old.get("cert") != "manual" or not (gateway() / "fullchain.pem").is_file()):
                pem = read_pem()
        except (Problem, OSError, ValueError) as exc:
            print("证书读取失败，", exc)
            if not confirm("重新填写证书路径？", True):
                return False
            continue
        try:
            apply(old, c, adopt=adopt, pem=pem)
            return True
        except GatewayError as exc:
            print(exc)
            choice = ask("1 重试    2 返回修改访问设置    0 取消", "0")
            if choice == "1" and c["ssl"]:
                try:
                    dns_prompt(c)
                except Back:
                    choice = "2"
            if choice == "2":
                access_settings(c, old)
                if c["sso"]:
                    show_callback(c)
                    if not confirm("已在身份服务中更新回调地址？"):
                        return False
            elif choice != "1":
                return False


def install():
    require(not any(p.exists() or p.is_symlink() for p in
                    (CLI, SSO, DOMAIN_ENV, unit(WEB), unit(AUTH), unit(GATE), site())),
            "目标路径已有配置，停止安装以避免覆盖。")
    require(not APP.is_symlink() and
            (not APP.exists() or not any(APP.iterdir()) or text(APP / ".oneclick") == MANAGED)
            and not (APP / "entry.mjs").exists(), "程序目录有其他内容，停止安装以避免覆盖。")
    require(not DATA.is_symlink() and not DATA.is_mount(), "请先核对工作目录及挂载点。")
    for name in (WEB, AUTH, GATE):
        check_unit_free(name)
    if not confirm("未检测到受管的 DSH Web，是否安装？", True):
        return
    if shutil.which("dsh"):
        require(confirm("已检测到独立 dsh 命令。另行安装 Web 实例并保留原命令？"), "已取消。")
    if DATA.exists() and any(DATA.iterdir()):
        require(confirm(f"发现 {DATA} 中有数据。确认复用并更新目录属主？"), "已取消。")
    check_port(3080)
    c = dict(root=confirm("以 root 身份运行 DSH？", True), release="app", domain="",
             remote=confirm("启用远程访问？", True), ssl=True, sso=False)
    if c["remote"]:
        access_wizard(c, None)
    if not apply_interactive(None, c, fresh=True):
        return
    print("安装成功。以后运行 sudo dshctl 即可管理。")
    if not c["sso"]:
        login(c)


def uninstall(c):
    print("将移除 DSH 服务、管理命令、登录配置及独立 Caddy（含证书），不操作系统 Caddy。")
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
    for path in (RUNTIME / "entry.sock", RUNTIME / "login-url"):
        path.unlink(missing_ok=True)
    for path in (SSO, RUNTIME):
        if path.is_dir() and not any(path.iterdir()):
            path.rmdir()
    # Preserve unrecognized files and pre-existing installation backups.
    releases = APP / "releases"
    if releases.is_dir() and not releases.is_symlink():
        for release in releases.iterdir():
            if (re.fullmatch(r"[0-9a-f]{16}", release.name) and not release.is_symlink()
                    and (release / ".dsh-release").is_file()):
                shutil.rmtree(release)
        if not any(releases.iterdir()):
            releases.rmdir()
    installed = ["node", "oauth2-proxy", ".oneclick"]
    if text(gateway() / ".oneclick") == MANAGED:
        # Only remove the private state trees and versioned binaries we installed.
        for path in gateway().iterdir():
            if path.is_dir() and not path.is_symlink() and path.name in ("state", "config", "data"):
                shutil.rmtree(path)
            elif path.name == ".oneclick" or re.fullmatch(r"caddy-[0-9]+\.[0-9]+\.[0-9]+", path.name):
                if path.is_file() or path.is_symlink():
                    path.unlink()
        if not any(gateway().iterdir()):
            gateway().rmdir()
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


def certificate_status(c):
    with socket.create_connection(("127.0.0.1", c["port"]), timeout=2) as tcp:
        with ssl.create_default_context().wrap_socket(tcp, server_hostname=c["domain"]) as tls:
            expiry = tls.getpeercert()["notAfter"]
    print("证书有效至", expiry, " 剩余天数", int((ssl.cert_time_to_seconds(expiry) - time.time()) / 86400))


def menu():
    while True:
        c = load()
        print(f"\n── DSH Web {package_version(c)} · {'运行中' if active(WEB) else '已停止'} ──")
        describe(c)
        if c["remote"]:
            print("独立 Caddy", "运行中" if active(GATE) else "已停止")
            if c["ssl"]:
                try:
                    certificate_status(c)
                except OSError as exc:
                    print("证书检查失败", exc)
        print("""
 1  重启服务           2  查看日志       3  更新 DSH
 4  SSL、域名和端口    5  切换运行权限   6  管理 SSO 用户
 7  修改 SSO 配置      8  启用/禁用 SSO  9  卸载
10  启用/禁用远程访问  11 导入证书      12 更新独立 Caddy 至脚本固定版本
 0  退出""")
        if not c["sso"]:
            print(" L  查看登录链接")
        op = ask("选择操作", "0").lower()
        if op == "0":
            return
        new = copy.deepcopy(c)
        try:
            if op == "1":
                if c["sso"]:
                    ctl("restart", AUTH)
                ctl("restart", WEB)
                wait_ready(c)
                if c["remote"]:
                    ctl("restart", GATE)
                    wait_gateway(c)
                print("服务已就绪。")
                continue
            if op == "2":
                run("journalctl", "--no-pager", "-n", "50", "-u", WEB, "-u", AUTH, "-u", GATE)
                continue
            if op == "l" and not c["sso"]:
                login(c)
                continue
            if op == "3":
                meta = get_package()
                if meta["version"] == package_version(c):
                    print("DSH 已是最新版本。")
                    if not os.access(APP / "node/bin/pnpm", os.X_OK) and confirm("缺少 pnpm，是否安装？", True):
                        install_pnpm()
                        print("pnpm 已安装。")
                    continue
                if not confirm(f"更新到 {meta['version']} 并重启 DSH？"):
                    continue
                binaries(c)
                install_dsh(new, meta)
                apply(c, new)
            elif op == "4":
                require(c["remote"], "请先选择 10 启用远程访问。")
                access_settings(new, c)
                if new["sso"] and origin(new) != origin(c):
                    show_callback(new)
                    if not confirm("已在身份服务中更新回调地址？"):
                        continue
            elif op == "5":
                new["root"] = not c["root"]
                print("切换身份将重启 DSH 并更新数据目录的属主。")
            elif op == "6":
                manage_users(new)
            elif op == "7":
                require(c["sso"], "请先选择 8 启用 SSO。")
                configure_sso(new)
            elif op == "8":
                require(c["remote"], "请先选择 10 启用远程访问。")
                if c["sso"]:
                    new["sso"] = False
                else:
                    check_port(4180)
                    configure_sso(new)
            elif op == "9":
                if uninstall(c):
                    return
                continue
            elif op == "10":
                if c["remote"]:
                    new.update(remote=False, sso=False, resume_sso=c["sso"])
                else:
                    access_wizard(new, c)
            elif op == "11":
                require(c["remote"] and c["ssl"], "请先启用远程 HTTPS。")
                new["cert"] = "manual"
            elif op == "12":
                require(c["remote"], "仅本机模式未使用 Caddy。")
                print("将使用脚本固定版本", CADDY_VERSION)
            else:
                print("选项无效。")
                continue
            if op != "3":
                if new == c and op not in ("11", "12"):
                    continue
                if not apply_interactive(c, new, import_cert=op == "11"):
                    continue
            print("已更新。")
            if not new["sso"]:
                login(new)
        except (Problem, ValueError, OSError, subprocess.CalledProcessError) as exc:
            print("操作未完成，", exc, file=sys.stderr)


def migrate(old):
    print("检测到旧版部署。迁移将保留 DSH、工作区和登录配置，不修改系统 Caddy。")
    require(not LEGACY_SITE.exists() and "/run/dsh-web/entry.sock" not in text(LEGACY_MAIN),
            "旧 Caddy 站点仍存在。请先用旧版 dshctl 选 8 关闭 SSO，或自行移除旧 DSH 站点并重载，再执行迁移。")
    require(not unit(GATE).exists(), "独立 Caddy 服务已存在，停止迁移。")
    require(not gateway().exists() or text(gateway() / ".oneclick") == MANAGED,
            "独立 Caddy 路径已占用，停止迁移。")
    if not confirm("确认迁移到独立部署？这会重启 DSH。"):
        return False
    c = dict(old, remote=False, sso=False, ssl=True)
    if confirm("启用远程访问？", old["sso"] or bool(old.get("issuer"))):
        access_wizard(c, old)
    return apply_interactive(old, c, adopt=True)


def main():
    if sys.argv[1:] in (["--help"], ["-h"]):
        print("dsh-oneclick " + VERSION + " · sudo bash dsh.sh 安装或接管，sudo dshctl 管理。")
        return
    require(not sys.argv[1:], "仅支持交互菜单，运行 dshctl 即可。")
    require(sys.platform == "linux" and Path("/run/systemd/system").is_dir()
            and Path("/etc/debian_version").exists() and platform.machine() in ASSETS,
            "需要使用 systemd 的 Debian / Ubuntu，架构为 amd64 或 arm64。")
    require(os.geteuid() == 0, "安装和管理服务需要 sudo 或 root。")
    require(sys.stdin.isatty(), "请在交互终端中运行。")
    os.environ["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    os.umask(0o022)
    with open("/run/dsh-oneclick.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if CONFIG.exists():
            old = read_config()
            if "remote" not in old and not migrate(old):
                return
        elif unit(WEB).exists():
            require(not CLI.exists(), "管理文件已存在，请先检查。")
            if not migrate(legacy()):
                return
        else:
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
    except (Problem, KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"操作未完成。{exc}")
DSH_MANAGER_PY

if [[ $# -eq 0 && ! -t 0 ]]; then
    python3 -I "$stage/manager.py" </dev/tty
else
    python3 -I "$stage/manager.py" "$@"
fi
