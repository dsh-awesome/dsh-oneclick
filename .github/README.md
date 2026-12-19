# DSH 一键部署

在 Linux 服务器上安装 DSH Web，用 `dshctl` 管理服务、域名和版本，也可以单独安装 Caddy。

## 安装

在使用 systemd 的 Debian 12+ 或 Ubuntu 22.04+ 服务器（amd64 / arm64，需 Python 3、curl 和 CA 证书）上运行：

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash
```

安装过程中按提示选择运行账号和访问方式：

- **运行账号**：默认 `root`（插件和登录用户拥有服务器 root 权限）；需要隔离时选择专用账号 `dsh-web`。
- **域名访问**：先将域名解析到服务器。默认启用 HTTPS（放行 TCP 80、443），Caddy 自动申请和续签证书；关闭 HTTPS 仅放行 TCP 80（明文传输请仅在可信网络使用）。
- **仅本机**：监听 `127.0.0.1:3080`，远程可在本地运行 `ssh -N -L 3080:127.0.0.1:3080 user@server` 转发访问。

### 仅安装 Caddy

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash -s -- --silent --caddy-only
```

仅安装并启用系统 Caddy（默认监听 TCP 80，管理接口 `127.0.0.1:2019`），不安装 DSH 或 `dshctl`。若已有 `/etc/caddy/Caddyfile`，会先备份到 `/var/backups/dsh-oneclick` 并沿用原配置；请勿与 DSH 参数混用。

## 使用

### 交互管理

运行 `sudo dshctl` 打开管理菜单：

- `L`：获取登录链接
- `1` / `2` / `3`：重启服务 / 查看日志 / 更新 DSH
- `4` / `6`：修改域名或 HTTP/HTTPS / 开关域名访问
- `5`：在 `root` 和 `dsh-web` 间切换运行账号
- `7`：卸载服务和站点（默认保留 `/var/lib/dsh-web` 数据以及系统 Caddy 和其他站点）

每次修改前均会备份配置到 `/var/backups/dsh-oneclick`。如需单点登录，请在 DSH 的“插件 → 添加插件”中安装 [`@dsh-awesome/dsh-sso-login`](https://github.com/dsh-awesome/dsh-sso-login)。

### 静默安装与自动化

在 SSH 脚本中可使用 `--silent` 静默安装（省略 `--version` 安装最新版）：

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash -s -- --silent --user dsh-web --local
```

安装后可用 `dshctl` 读写配置（请将 `dsh.example.org` 换成实际域名）：

```sh
sudo dshctl --show-config
sudo dshctl --silent --configure --domain dsh.example.org
sudo dshctl --silent --configure --domain dsh.example.org --http
sudo dshctl --silent --configure --local --user dsh-web
sudo dshctl --silent --configure --version 0.3.0-rc.3
```

`--show-config` 返回包含 `user`、`domain`、`https`、`version`、`revision` 的 JSON；修改时可附带 `--if-match <revision>` 防并发覆盖（冲突时退出码为 `3`）。

## 开发

```sh
python3 -m unittest discover -s test
```

本机安装 Node.js 和 Caddy 时，测试会自动在回环端口验证登录链接和反向代理。
