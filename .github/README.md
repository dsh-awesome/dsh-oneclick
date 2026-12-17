# DSH 一键部署

在 Linux 服务器上安装 DSH Web，用 `dshctl` 管理服务、域名和版本。

## 安装

在使用 systemd 的 Debian 12+ 或 Ubuntu 22.04+ 服务器上运行以下命令。支持 x64 和 ARM64，需要 Python 3、curl 和 CA 证书。

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash
```

按提示选择运行账号和访问方式。建议使用专用账号 `dsh-web`。选择默认的 `root` 时，插件和所有登录用户都拥有服务器的 root 权限。

- **域名访问** 将域名解析到服务器，放行 TCP 80 和 443。脚本配置系统 Caddy，自动申请和续签 HTTPS 证书。
- **仅本机** DSH 监听 `127.0.0.1:3080`。远程访问时，在自己的电脑上运行 `ssh -N -L 3080:127.0.0.1:3080 user@server`。

## 使用

运行 `sudo dshctl` 打开管理菜单，选择 `L` 获取登录链接。

- **服务** 选择 `1` 重启，`2` 查看日志，`3` 更新 DSH。
- **域名** 选择 `4` 更换域名，`6` 开启或关闭域名访问。
- **运行账号** 选择 `5` 在 `root` 和 `dsh-web` 之间切换，同时更新数据目录的属主。
- **卸载** 选择 `7` 移除服务和站点，默认保留 `/var/lib/dsh-web` 下的数据。系统 Caddy 和其他站点不受影响。

修改前会将配置备份到 `/var/backups/dsh-oneclick`。使用内置 SSO 或自定义端口的旧版实例，请继续用原有的 `dshctl` 管理。新安装如需单点登录，可在「插件 → 添加插件」中输入 [`@dsh-awesome/dsh-sso-login`](https://github.com/dsh-awesome/dsh-sso-login)。

## 自动化

在 SSH 会话中使用 `--silent` 静默安装。指定运行账号和访问方式，省略 `--version` 时安装最新版。检测到已有安装或非空数据目录时会停止。

```sh
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash -s -- --silent --user dsh-web --local
```

安装后可用 `dshctl` 读取和修改配置。开启域名访问时，请将 `dsh.example.org` 换成实际域名。

```sh
sudo dshctl --show-config
sudo dshctl --silent --configure --domain dsh.example.org
sudo dshctl --silent --configure --local --user dsh-web
sudo dshctl --silent --configure --version 0.3.0-rc.3
```

`--show-config` 返回 JSON，包含 `user`、`domain`、`version` 和 `revision`。域名为空表示仅本机访问。修改时可加 `--if-match <revision>` 防止覆盖其他人的更改。退出码为 `3` 时需重新读取配置。未指定的设置保持不变，配置未变时不会重启。

## 开发

```sh
python3 -m unittest discover -s test
```

本机安装 Node.js 和 Caddy 后，测试还会在回环端口验证登录链接和反向代理。
