# dsh-oneclick

## 安装

在 Debian 12+ 或 Ubuntu 22.04+ 服务器上运行以下命令。

```bash
curl -fsSL https://raw.githubusercontent.com/dsh-awesome/dsh-oneclick/master/dsh.sh | sudo bash
```

选择运行账号，按提示配置远程访问、SSL 和 SSO，三项默认开启。

- **HTTPS**　填写域名和端口（默认 `443`），将域名解析到服务器，放行端口后确认检测。
- **HTTP**　关闭 SSL，填写端口（默认 `8080`）。域名留空即可使用 IP。
- **仅本机**　关闭远程访问。远程连接时，在自己的电脑上运行 `ssh -N -L 3080:127.0.0.1:3080 user@server`。

## 登录

- **SSO**　在 OIDC 应用中登记向导显示的回调地址，填写 Issuer、Client ID、Client Secret 和授权邮箱。安装后打开访问地址登录。
- **Token**　关闭 SSO 后，在服务器运行 `sudo dshctl`，选择 `L` 获取登录链接。

## 管理

在服务器上运行 `sudo dshctl` 打开菜单。选 `3` 更新 DSH，`4` 修改域名、端口或 SSL，`8` 开关 SSO，`10` 开关远程访问，`9` 卸载。
