# dsh-oneclick

用一条命令安装 [DeepSeek Harness Web](https://www.deepseek.com/zh/harness/)，以后用 `sudo dshctl` 管理。脚本使用 DeepSeek 官方 npm 包 `@deepseek-ai/dsh`，由 systemd 管理服务。此仓库是社区维护的安装工具。

> **权限提醒**　向导默认选择 root。获准登录的每个人都能使用同一个实例的终端、文件、会话和模型配置。只给可信任的管理员授权。想限制宿主机权限，请在首次安装时选择 `n`，使用专用账号 `dsh-web`。

## 一键安装

在使用 systemd 的 Debian 12+ 或 Ubuntu 22.04+ 服务器上运行。需要 Bash、Python 3.10+、curl、CA 证书和 sudo 或 root。支持 amd64、arm64，具体取决于官方 DSH 当前版本对平台的支持。

```bash
curl -fsSL https://raw.githubusercontent.com/tiltysola/dsh-oneclick/master/dsh.sh | sudo bash
```

也可以先查看脚本，再从仓库目录运行。

```bash
sudo bash dsh.sh
```

首次运行会询问是否安装、是否以 root 运行、是否开启 SSO。最终确认前会显示所选配置。安装后运行以下命令打开中文菜单。

```bash
sudo dshctl
```

### 使用域名和 SSO

1. 把要使用的域名指向服务器，确保 Caddy 可接收 80 和 443 端口的流量。脚本不修改 DNS。服务器上已有其他反向代理占用这些端口时，请先处理冲突。
2. 输入完整域名，例如 `dsh.example.com`。按向导提示在身份服务注册 Web 应用，回调地址为 `https://dsh.example.com/oauth2/callback`。
3. 选择 OIDC 授权码流程，启用 S256 PKCE 和 `openid profile email`。身份服务需返回已验证的邮箱。输入 HTTPS Issuer，例如 `https://id.example.com`，再输入 Client ID、Client Secret 和允许登录的邮箱。密钥输入时不回显。
4. 用逗号分隔邮箱，例如 `alice@example.com,bob@example.com`。安装完成后访问站点，完成首次授权，再到 DSH 设置中配置模型。

Caddy 只在 OAuth2 Proxy 和邮箱白名单都验证通过后转发请求。安装脚本内置一个本机登录助手，通过限制文件权限的 Unix 套接字交换 DSH 官方会话，避免把 DSH 启动令牌放入公网地址。DSH 和 OAuth2 Proxy 分别监听 `127.0.0.1:3080` 与 `127.0.0.1:4180`。不要另行公开这些端口或套接字。

### 不启用 SSO

只开放本机回环地址，使用 DSH 官方启动令牌。远程使用时在自己的电脑上建立隧道并保持连接。

```bash
ssh -N -L 3080:127.0.0.1:3080 user@server
```

在服务器上运行 `sudo dshctl`，选择 `L` 查看本机登录链接，并在自己的浏览器打开。链接包含私密令牌，重启 DSH 后请重新获取。

## 管理

| 选项 | 用途 |
| --- | --- |
| 1 / 2 | 重启服务或查看最近 50 条服务日志 |
| 3 | 从 npm 安装新的 `latest` 版本，保留之前的程序目录 |
| 4 | 切换域名，提示新的回调地址。请先修改 DNS 和身份服务配置 |
| 5 | 在 root 和专用账号之间切换。服务重启时 systemd 会调整数据目录属主 |
| 6 | 查看、批量添加或按序号移除邮箱。不能删除最后一个用户 |
| 7 | 更改 Issuer、客户端凭据和邮箱。留空可保留已有密钥 |
| 8 | 开关 SSO。关闭时移除受管站点，保留登录配置供重新启用 |
| 9 | 卸载程序。默认保留工作区和会话，彻底删除数据需要输入 `DELETE` |

邮箱只需在菜单里改一次。脚本同步更新两层规则。修改账号或登录配置后会轮换会话密钥，已登录用户需要重新认证。切换权限前请确认工作区和已安装插件可信。

## 接管和备份

已检测到受管安装时，重新执行 `dsh.sh` 会直接进入菜单。对使用 `dsh-web.service`、`dsh-sso.service`、`/opt/dsh-web/entry.mjs` 和独立 Caddy 站点的兼容旧部署，脚本先展示当前配置，确认后保留原版本、数据和登录凭据并接管服务。无法识别的同名服务或已有域名会阻止自动接管。

| 路径 | 内容 |
| --- | --- |
| `/opt/dsh-web/` | Node.js、DSH 程序版本、OAuth2 Proxy 和登录助手 |
| `/var/lib/dsh-web/` | 数据、模型配置、插件和工作区 |
| `/etc/dsh-oneclick.json` | 当前运行模式、站点、版本目录等 |
| `/etc/dsh-sso/` | 仅 root 可读的凭据文件与 `allowed-emails` |
| `/etc/caddy/dsh-oneclick.conf` | 自动生成的站点片段 |
| `/var/backups/dsh-oneclick/` | 每次变更前的配置快照，可能包含旧密钥 |

安装器固定并校验 Node.js 24.24.0、OAuth2 Proxy 7.15.6 的 SHA-256，安装 Caddy 时使用官方稳定软件源。已有 Caddy 需要使用系统服务、`caddy` 用户和 `/etc/caddy/Caddyfile`。脚本会在主文件中引入受管片段，保留其他独立站点。

配置校验、重载或本机服务就绪检查失败时，脚本会尝试恢复上次配置和服务状态。配置快照不包含项目数据，也不会回滚系统软件包、已下载的程序、DNS 或第三方登录设置。请另行备份工作区。卸载保留共享 Caddy、系统账号、历史配置备份和旧部署中不归脚本管理的文件。

## 检查和测试

```bash
bash -n dsh.sh
python3 -B -m unittest discover -s tests -v
# 本机已安装 Node.js 和 Caddy 时，可额外运行临时回环测试
DSH_TEST_LOCAL=1 python3 -B -m unittest discover -s tests -v
```

测试会使用临时目录和模拟的系统服务。回环测试运行实际的 Caddy 和 Node.js 登录助手，身份服务与 DSH 后端使用模拟响应。测试不安装系统软件包，也不需要真实登录凭据。
