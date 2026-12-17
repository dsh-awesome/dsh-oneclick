# DSH 一键部署

在 Linux 服务器上安装 DSH Web，用 `dshctl` 管理服务、域名和版本，也可以单独安装 Caddy。

## 安装

在使用 systemd 的 Debian 12+ 或 Ubuntu 22.04+ 服务器上运行以下命令。支持 x64 和 ARM64，需要 Python 3、curl 和 CA 证书。

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash
```

按提示选择运行账号和访问方式。建议使用专用账号 `dsh-web`。选择默认的 `root` 时，插件和所有登录用户都拥有服务器的 root 权限。

- **域名访问** 将域名解析到服务器。默认启用 HTTPS，放行 TCP 80 和 443，Caddy 会自动申请和续签证书。关闭 HTTPS 后，Caddy 仅通过 HTTP 提供该站点，需要放行 TCP 80。HTTP 明文传输登录令牌和会话内容，请仅在可信网络使用。
- **仅本机** DSH 监听 `127.0.0.1:3080`。远程访问时，在自己的电脑上运行 `ssh -N -L 3080:127.0.0.1:3080 user@server`。

### 仅安装 Caddy

在服务器上运行以下命令，安装系统 Caddy，启动服务并设为开机自启。默认站点使用 TCP 80，管理接口使用 `127.0.0.1:2019`。

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash -s -- --silent --caddy-only
```

此模式不安装 DSH、Node.js、pnpm 或 `dshctl`，不改动已有 DSH 配置。检测到已安装的 Caddy 时直接退出。请勿与 DSH 安装或配置参数混用。

首次安装和卸载后重装使用相同的命令。若已有 `/etc/caddy/Caddyfile`，脚本会先备份到 `/var/backups/dsh-oneclick` 并保留原文件，校验通过后按原配置启动，原站点可能重新对外开放。没有配置时使用软件包的默认配置。遇到配置路径为符号链接、自定义同名服务或管理员手动屏蔽的服务时，脚本会停止。

## 使用

运行 `sudo dshctl` 打开管理菜单，选择 `L` 获取登录链接。

- **服务** 选择 `1` 重启，`2` 查看日志，`3` 更新 DSH。
- **域名** 选择 `4` 更换域名或切换 HTTP 和 HTTPS，`6` 开启或关闭域名访问。
- **运行账号** 选择 `5` 在 `root` 和 `dsh-web` 之间切换，同时更新数据目录的属主。
- **卸载** 选择 `7` 移除服务和站点，默认保留 `/var/lib/dsh-web` 下的数据。系统 Caddy 和其他站点不受影响。

修改前会将配置备份到 `/var/backups/dsh-oneclick`。新安装如需单点登录，可在“插件 → 添加插件”中输入 [`@dsh-awesome/dsh-sso-login`](https://github.com/dsh-awesome/dsh-sso-login)。

### 从旧版升级到 3.0

3.0 要求 `/etc/dsh-oneclick.json` 包含 `https` 字段，`/etc/dsh-web.env` 改用 `DSH_ORIGIN` 保存完整访问地址。读取 `--show-config` 的工具也需要接受新增的布尔字段 `https`。

旧版实例可继续使用原来的 `dshctl`。如需迁移，请先备份配置和数据，记录原有域名、运行账号和访问方式。用旧版管理菜单卸载时选择保留数据，再运行上面的交互式安装命令，确认复用原数据目录并重新设置访问方式。静默安装遇到非空数据目录会停止。

## 自动化

在 SSH 会话中使用 `--silent` 静默安装。指定运行账号和访问方式，省略 `--version` 时安装最新版。检测到已有安装或非空数据目录时会停止。

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash -s -- --silent --user dsh-web --local
```

安装后可用 `dshctl` 读取和修改配置。开启域名访问时，请将 `dsh.example.org` 换成实际域名。

```sh
sudo dshctl --show-config
sudo dshctl --silent --configure --domain dsh.example.org
sudo dshctl --silent --configure --domain dsh.example.org --http
sudo dshctl --silent --configure --local --user dsh-web
sudo dshctl --silent --configure --version 0.3.0-rc.3
```

静默安装和修改配置均可使用 `--domain <域名>` 启用 HTTPS，追加 `--http` 使用 HTTP。`--local` 关闭域名访问，保留系统 Caddy 和其他站点。

`--show-config` 返回 JSON，包含 `user`、`domain`、`https`、`version` 和 `revision`。仅本机模式的 `domain` 为空，`https` 为 `false`。修改时可加 `--if-match <revision>` 防止覆盖其他人的更改。退出码为 `3` 时需重新读取配置。未指定的设置保持不变，配置未变时不会重启。

## 开发

```sh
python3 -m unittest discover -s test
```

本机安装 Node.js 和 Caddy 后，测试还会在回环端口验证登录链接和反向代理。
