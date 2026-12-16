#!/usr/bin/env bash
# dsh-oneclick | https://github.com/tiltysola/dsh-oneclick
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
import copy
import fcntl
import getpass
import hashlib
import http.client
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

VERSION = "1.0.0"
APP = Path("/opt/dsh-web")
DATA = Path("/var/lib/dsh-web")
SSO = Path("/etc/dsh-sso")
CONFIG = Path("/etc/dsh-oneclick.json")
DOMAIN_ENV = Path("/etc/dsh-web.env")
UNITS = Path("/etc/systemd/system")
CADDY = Path("/etc/caddy/Caddyfile")
SITE = Path("/etc/caddy/dsh-oneclick.conf")
CLI = Path("/usr/local/bin/dshctl")
BACKUPS = Path("/var/backups/dsh-oneclick")
RUNTIME = Path("/run/dsh-web")
WEB = "dsh-web"
AUTH = "dsh-sso"
MANAGED = "# Managed by dsh-oneclick"
IMPORT = "import /etc/caddy/dsh-oneclick.conf"
NODE = "24.24.0"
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


def validate(c):
    require(type(c["root"]) is bool and type(c["sso"]) is bool, "配置格式错误。")
    require(re.fullmatch(r"app|releases/[a-z0-9.-]+", c["release"])
            and Path(c["release"]).name not in ("", ".", "..", "releases"), "安装路径无效。")
    if c.get("domain") or c["sso"]:
        c["domain"] = hostname(c["domain"])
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


def callback(domain):
    return f"https://{domain}/oauth2/callback"


def show_callback(domain):
    print("\n请在身份服务的 OIDC 应用里登记下列回调地址")
    print(callback(domain))
    print("授权码模式，需支持 S256、openid profile email 和已验证的邮箱。")


def configure_sso(c):
    if not c.get("domain"):
        c["domain"] = hostname(ask("DSH 访问域名"))
    show_callback(c["domain"])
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
        h = hashlib.sha256()
        for data in iter(lambda: src.read(1024 * 1024), b""):
            h.update(data)
    require(h.hexdigest() == digest, "下载文件的 SHA-256 校验失败。")


def apt(*args):
    run("apt-get", "-o", "DPkg::Lock::Timeout=300", *args,
        env=dict(os.environ, DEBIAN_FRONTEND="noninteractive"))


def prerequisites(sso):
    missing = [pkg for exe, pkg in (("curl", "curl"), ("xz", "xz-utils"),
               ("runuser", "util-linux"), ("tar", "tar")) if not shutil.which(exe)]
    if missing:
        apt("update")
        apt("install", "-y", "ca-certificates", *missing)
    if sso and not shutil.which("caddy"):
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
    if sso:
        require(CADDY.is_file() and not CADDY.is_symlink(), "需要使用标准路径的 Caddyfile。")
        require(run("systemctl", "show", "caddy", "-p", "User", "--value", capture=True)
                == "caddy", "需要由 systemd 管理且使用 caddy 用户的 Caddy 服务。")


def binaries(sso):
    node_arch, go_arch, node_sha, proxy_sha = ASSETS[platform.machine()]
    APP.mkdir(mode=0o755, parents=True, exist_ok=True)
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
    with tempfile.TemporaryDirectory(dir=APP) as tmp:
        archive = Path(tmp) / "package"
        if not (APP / "node/bin/node").exists():
            print("正在安装 Node.js", NODE, flush=True)
            stem = f"node-v{NODE}-linux-{node_arch}"
            download(f"https://nodejs.org/dist/v{NODE}/{stem}.tar.xz", archive, node_sha)
            run("tar", "--no-same-owner", "-xJf", archive, "-C", tmp)
            (Path(tmp) / stem).rename(APP / "node")
        if sso and not (APP / "oauth2-proxy").exists():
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

const host = process.env.DSH_DOMAIN
if (!host || !/^[a-z0-9.-]+$/.test(host)) throw new Error('Set DSH_DOMAIN')
const local = host === 'localhost'
const origin = local ? 'http://127.0.0.1:3080' : 'https://' + host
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
      if (local) {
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
    const headers = {...page.headers, 'cache-control':'no-store', 'set-cookie':session + '; Secure'}
    for (const key of ['connection','keep-alive','transfer-encoding','upgrade']) delete headers[key]
    res.writeHead(200,headers)
    page.on('error', () => res.destroy())
    page.pipe(res)
  } catch { fail(502) }
})
if (lstatSync(socket,{throwIfNoEntry:false})?.isSocket()) unlinkSync(socket)
if (!local) server.listen(socket, () => chmodSync(socket,0o660))
'''

SITE_TEMPLATE = r'''@DOMAIN@ {
	header {
		>Cache-Control "private, no-store"
		Referrer-Policy no-referrer
		X-Content-Type-Options nosniff
		X-Frame-Options DENY
	}
	route {
		request_header -X-Auth-Request-Redirect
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
		@dshCookie header_regexp dshcookie Cookie "(?:^|;[ ]*)(dsh-auth-[a-zA-Z0-9_-]{43}=[a-zA-Z0-9_.-]+)(?:;|$)"
		vars @dshCookie dsh_session {re.dshcookie.1}
		request_header -Cookie
		request_header Cookie {vars.dsh_session}
		@entry {
			method GET
			path / /index.html
		}
		reverse_proxy @entry unix//run/dsh-web/entry.sock {
			header_up Host {host}
		}
		reverse_proxy 127.0.0.1:3080 {
			stream_timeout 1h
			header_down Cache-Control "private, no-store"
			header_down Set-Cookie "^(.*)$" "$1; Secure"
		}
	}
}
'''


def render_site(c):
    pattern = "|".join(re.escape(addr) for addr in c["emails"])
    return MANAGED + "\n" + SITE_TEMPLATE.replace("@DOMAIN@", c["domain"]).replace("@EMAILS@", pattern)


def render_web(c):
    user = "root" if c["root"] else WEB
    directory = "-g caddy -m 2750" if c["sso"] else f"-g {user} -m 0700"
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
  --redirect-url=https://@DOMAIN@/oauth2/callback \
  --http-address=127.0.0.1:4180 --upstream=static://404 \
  --skip-provider-button --reverse-proxy --trusted-proxy-ip=127.0.0.1/32 \
  --set-xauthrequest --pass-basic-auth=false --pass-user-headers=false \
  --cookie-name=__Host-dsh_sso --cookie-secure --cookie-httponly --cookie-samesite=lax \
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


def load():
    c = json.loads(CONFIG.read_text())
    if c.get("issuer"):
        load_auth(c)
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
    validate(c)
    package_version(c)
    return c


def caddyfile(source, domain, adopt=False):
    # Only remove the old, known DSH site, never other sites or global options.
    if adopt:
        matches = list(re.finditer(r"^" + re.escape(domain) + r"[ \t]*\{.*?^\}[ \t]*$",
                                   source, re.M | re.S))
        require(len(matches) == 1 and all(s in matches[0][0] for s in
                ("unix//run/dsh-web/entry.sock", "/oauth2/auth", "127.0.0.1:3080")),
                "未找到唯一可接管的旧站点，请检查 Caddyfile。")
        source = source[:matches[0].start()] + source[matches[0].end():]
    source = re.sub(r"^" + re.escape(IMPORT) + r"\n?", "", source, flags=re.M)
    if domain:
        require(not re.search(r"(?im)^[ \t]*(?:https?://)?" + re.escape(domain)
                              + r"(?=[:\s,{]|$)", source), "该域名已在其他 Caddy 站点中使用。")
        return source.rstrip() + "\n\n" + IMPORT + "\n"
    return source


def protected_paths():
    return [CONFIG, DOMAIN_ENV, unit(WEB), unit(AUTH), CLI, APP / "entry.mjs",
            CADDY, SITE] + [SSO / f for f in ("allowed-emails", "client-id", "client.env",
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


def write_caddy(c, adopt):
    domain = c["domain"] if c and c["sso"] else None
    source = CADDY.read_text()
    require(not SITE.exists() or text(SITE).startswith(MANAGED + "\n"), "站点片段不是脚本管理的文件。")
    new = caddyfile(source, domain, adopt)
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


class EntryConnection(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(3)
        self.sock.connect(str(RUNTIME / "entry.sock"))


def ready(c):
    if c["sso"]:
        auth = http.client.HTTPConnection("127.0.0.1", 4180, timeout=2)
        try:
            auth.request("GET", "/oauth2/auth", headers={"Host": c["domain"], "X-Forwarded-Proto": "https"})
            if auth.getresponse().status != 401:
                return False
        finally:
            auth.close()
        sock = (RUNTIME / "entry.sock").stat()
        if sock.st_gid != pwd.getpwnam("caddy").pw_gid or sock.st_mode & 0o777 != 0o660:
            return False
        conn = EntryConnection(c["domain"])
    else:
        if not text(RUNTIME / "login-url").startswith("http://127.0.0.1:3080/?token="):
            return False
        conn = http.client.HTTPConnection("127.0.0.1", 3080, timeout=2)
    try:
        conn.request("GET", "/")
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
    atomic(DOMAIN_ENV, "DSH_DOMAIN=" + (c["domain"] if c["sso"] else "localhost") + "\n")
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
        atomic(unit(AUTH), AUTH_UNIT.replace("@DOMAIN@", c["domain"]), 0o644)
    if not CLI.parent.exists():
        CLI.parent.mkdir(mode=0o755, parents=True)
    atomic(CLI, Path(__file__).read_bytes(), 0o755)


def apply(old, new, adopt=False):
    """Make changes only after all downloads. Roll back managed files and service states."""
    site = bool((old and old["sso"]) or (new and new["sso"]))
    if new:
        validate(new)
    if old and not adopt:
        require(text(CLI).startswith("#!/usr/bin/python3 -I\n"), "管理命令被替换，停止操作。")
        require(text(unit(WEB)).startswith(MANAGED + "\n"), "DSH 服务配置已被替换，停止操作。")
        if unit(AUTH).exists():
            require(text(unit(AUTH)).startswith(MANAGED + "\n"), "SSO 服务配置已被替换，停止操作。")
    paths = [p for p in protected_paths() if site or p not in (SITE, CADDY)]
    backup = snapshot(paths)
    units = [WEB, AUTH] + (["caddy"] if site else [])
    states = {n: (active(n), active(n, "is-enabled")) for n in units}
    auth_changed = not old or not new or adopt or any(
        old.get(k) != new.get(k) for k in ("issuer", "domain", "sso", "client_id", "secret", "emails", "root"))
    web_changed = not old or not new or adopt or any(
        old.get(k) != new.get(k) for k in ("sso", "domain", "release", "root"))
    started = False
    try:
        if site:
            write_caddy(new, adopt)
        if new:
            write_settings(new, auth_changed)
            run("systemd-analyze", "verify", unit(WEB), *([unit(AUTH)] if new["sso"] else []))
        started = True
        if old and old["sso"] and (not new or not new["sso"]):
            reload_caddy()
            ctl("disable", "--now", AUTH)
        if not new:
            ctl("disable", "--now", WEB)
            for path in paths:
                if path != CADDY:
                    path.unlink(missing_ok=True)
            ctl("daemon-reload")
            return
        ctl("daemon-reload")
        if new["sso"]:
            ctl("enable", AUTH)
            if auth_changed or not active(AUTH):
                ctl("restart", AUTH)
        ctl("enable", WEB)
        if web_changed or not active(WEB):
            ctl("restart", WEB)
        wait_ready(new)
        if new["sso"]:
            reload_caddy()
    except BaseException:
        print("操作失败，正在还原配置。", file=sys.stderr)
        if started:
            for name in (AUTH, WEB):
                if unit(name).exists():
                    run("systemctl", "disable", "--now", name, check=False)
        restore(*backup)
        if not old and SSO.is_dir() and not any(SSO.iterdir()):
            SSO.rmdir()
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
        print("⚠ 所有获准进入 DSH 的人都能管理整台服务器。")
    if c["sso"]:
        print("访问地址 https://" + c["domain"])
        print("SSO", c["issuer"], "  允许登录", "、".join(c["emails"]))
    else:
        print("仅本机访问，保留 DSH 启动令牌认证，关闭外部入口。")


def local_login():
    print("请通过 SSH 将本机 3080 转发到服务器 127.0.0.1:3080。")
    if confirm("在当前终端显示含私密令牌的本机登录链接？"):
        print((RUNTIME / "login-url").read_text().strip())


def get_package():
    return fetch_json("https://registry.npmjs.org/@deepseek-ai%2fdsh/latest")


def check_port(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            raise Problem(f"端口 {port} 已占用，请先确认已有服务。")
    except ConnectionRefusedError:
        pass


def install():
    require(not any(p.exists() or p.is_symlink() for p in
                    (CLI, SITE, SSO, DOMAIN_ENV, unit(WEB), unit(AUTH))),
            "目标路径已有配置，停止安装以避免覆盖。")
    require(not APP.is_symlink() and
            (not APP.exists() or not any(APP.iterdir()) or text(APP / ".oneclick") == MANAGED)
            and not (APP / "entry.mjs").exists(), "程序目录有其他内容，停止安装以避免覆盖。")
    require(not DATA.is_symlink() and not DATA.is_mount(), "请先核对工作目录及挂载点。")
    for name in (WEB, AUTH):
        require(not run("systemctl", "show", name, "-p", "FragmentPath", "--value", capture=True,
                        check=False, stderr=subprocess.DEVNULL), f"检测到现有 {name} 服务，停止安装。")
    if not confirm("未检测到受管的 DSH Web，是否安装？", True):
        return
    if shutil.which("dsh"):
        require(confirm("已检测到独立 dsh 命令。另行安装 Web 实例并保留原命令？"), "已取消。")
    if DATA.exists() and any(DATA.iterdir()):
        require(confirm(f"发现 {DATA} 中有数据。确认复用并更新目录属主？"), "已取消。")
    check_port(3080)
    c = dict(root=confirm("以 root 身份运行 DSH？", True), release="app",
             sso=confirm("启用 Caddy HTTPS 和 SSO 登录？", True), domain="")
    if c["sso"]:
        check_port(4180)
        configure_sso(c)
    meta = get_package()
    print("将安装官方 @deepseek-ai/dsh@" + meta["version"])
    describe(c)
    if not confirm("确认安装？"):
        return
    prerequisites(c["sso"])
    APP.mkdir(mode=0o755, parents=True, exist_ok=True)
    atomic(APP / ".oneclick", MANAGED)
    binaries(c["sso"])
    install_dsh(c, meta)
    apply(None, c)
    print("安装成功。以后运行 sudo dshctl 即可管理。")
    if not c["sso"]:
        local_login()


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
        print(f"\n── DSH Web {package_version(c)} · {'运行中' if active(WEB) else '已停止'} ──")
        describe(c)
        print("""
 1  重启服务       2  查看日志       3  更新 DSH
 4  修改域名       5  切换运行权限   6  管理 SSO 用户
 7  修改 SSO 配置  8  启用/禁用 SSO  9  卸载
 0  退出""")
        if not c["sso"]:
            print(" L  本机登录链接")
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
                print("服务已就绪。")
                continue
            if op == "2":
                run("journalctl", "--no-pager", "-n", "50", "-u", WEB, "-u", AUTH)
                continue
            if op == "l" and not c["sso"]:
                local_login()
                continue
            if op == "3":
                meta = get_package()
                if meta["version"] == package_version(c):
                    print("当前已是 npm latest 版本。")
                    continue
                if not confirm(f"更新到 {meta['version']} 并重启 DSH？"):
                    continue
                binaries(c["sso"])
                install_dsh(new, meta)
            elif op == "4":
                require(c["sso"], "仅本机模式没有公开域名，请选择 8。")
                new["domain"] = hostname(ask("新域名"))
                show_callback(new["domain"])
                if not confirm("DNS 和回调地址已准备好？"):
                    continue
            elif op == "5":
                new["root"] = not c["root"]
                print("切换身份将重启 DSH 并更新数据目录的属主。")
            elif op == "6":
                manage_users(new)
            elif op == "7":
                configure_sso(new)
            elif op == "8":
                if c["sso"]:
                    new["sso"] = False
                else:
                    check_port(4180)
                    configure_sso(new)
            elif op == "9":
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
            if new["sso"] and not c["sso"]:
                prerequisites(True)
                binaries(True)
            apply(c, new)
            print("已更新。")
            if not new["sso"]:
                local_login()
        except (Problem, ValueError, OSError, subprocess.CalledProcessError) as exc:
            print("操作未完成，", exc, file=sys.stderr)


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
        if not CONFIG.exists():
            if unit(WEB).exists():
                c = legacy()
                caddyfile(CADDY.read_text(), c["domain"], True)
                require(not CLI.exists() and not SITE.exists(), "管理文件已存在，请先检查。")
                print("发现兼容的 DSH Web 部署，将保留当前版本、工作区、登录凭据和邮箱。")
                describe(c)
                if not confirm("备份并接管现有服务？这会重启 DSH 和 SSO。"):
                    return
                prerequisites(True)
                binaries(True)
                apply(c, c, adopt=True)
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
