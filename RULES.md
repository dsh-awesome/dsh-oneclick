# DSH 一键部署项目规则

遵循 [AGENTS.md](./AGENTS.md) 的通用规则（非 DSH 插件，不适用“DSH 插件”一节）。用于 Linux 服务器部署和管理 DSH Web。

## 基本信息

- 形态：单文件管理器 `dsh.sh`（外层 Bash 启动内嵌 Python 管理器，安装时自复制到 `/usr/local/bin/dshctl`），单测试文件 `test/test_oneclick.py`，不拆出新模块或辅助文件。
- 环境：使用 systemd 的 Debian 12+ 与 Ubuntu 22.04+（amd64/arm64）；仅用 Python 3.9+ 标准库，以 `python3 -I` 运行。
- 内嵌模板：`ENTRY` 为启动 DSH Web 的 Node.js ESM 脚本（仅用内置模块）；`SITE_TEMPLATE` 为 Caddy 站点片段（制表符缩进）。
- 边界：不安装、不配置任何 DSH 插件。

## 接口与协议

以下对外约定被用户脚本和 `dsh-multi-server` / `dsh-caddy-server` 依赖，任何不兼容改动须升主版本号并在提交信息加 `!`：

- 固定路径：`/opt/dsh-web`、`/var/lib/dsh-web`、`/etc/dsh-oneclick.json`、`/etc/dsh-web.env`、`/etc/systemd/system/dsh-web.service`（首行 `# Managed by dsh-oneclick`）、`/etc/caddy/dsh-oneclick.conf` 及主 Caddyfile 中的 `import /etc/caddy/dsh-oneclick.conf`、`/usr/local/bin/dshctl`、`/var/backups/dsh-oneclick`、`/run/dsh-web/login-url`、操作锁 `/run/dsh-oneclick.lock`。
- 命令行：`--silent`、`--caddy-only`、`--configure`、`--if-match`、`--user root|dsh-web`、`--local`、`--domain`、`--http`、`--version`、`--show-config`。`--show-config` 仅输出一行 JSON（`user`、`domain`、`https`、`version`、`revision`）；修订冲突退出码 `3`；静默模式不提问、不输出登录令牌与包管理器日志。
- 模式语义：`--silent --caddy-only` 不接受 DSH 参数并保留已有 Caddy；`--domain` 默认 HTTPS，仅同时传 `--http` 时明文 HTTP；`--local` 的 `https` 为 `false`。
- 服务文件：`dsh-multi-server` 的 `install.py` 读取 `User=` 与 `Environment=DSH_BIN=` 两行；外部工具按首行标记与数据目录识别部署，按操作锁互斥。

## 实现约束

- 文件与回滚：写文件统一走 `atomic()`（拒符号链接、临时文件 `fsync` 原子替换、显式权限与属主）；修改前持有 `/run/dsh-oneclick.lock` 并用 `snapshot()` 备份受管文件（新增受管文件加入 `protected_paths()`），失败时 `restore()` 还原文件及原服务运行/启用状态。只改带 `# Managed by dsh-oneclick` 标记的文件与主 Caddyfile 中的导入行；卸载保留系统 Caddy、其他站点、账号与备份。
- 切换顺序：重载 Caddy 前先 `caddy validate`；开启域名访问时先确认 DSH 就绪再重载 Caddy，关闭时先重载 Caddy 再改 DSH。
- 供应链与隔离：下载仅走 HTTPS 并校验哈希（`NODE`/`PNPM`/`ASSETS` 校验值随版本一起更新，取自 `SHASUMS256.txt` 与 npm `integrity`）；DSH 默认装 `latest` 或 `--version` 指定版本，以 `dsh-build` 安装并校验 `integrity` 后归属 root。`ENTRY` 吞掉 DSH 输出，登录链接只写入 `0600` 的 `/run/dsh-web/login-url`。`dsh-web` 账号保留 systemd 加固项（`ProtectSystem=strict`、`NoNewPrivileges=true` 等）。
- 风格：Python 4 空格缩进、行宽 ≤ 110 列（模板除外），用 `require(cond, msg)` 抛 `Problem` 不用 `assert`；流程按“准备 → 校验 → 备份 → 写入 → 重启 → 就绪检查”组织，下载放在 `apply()` 之前。终端提示用中文、全角标点、中英空格，不用 emoji、装饰线、感叹号或道歉；提问以“？”结尾配 `[Y/n]`/`[y/N]`，错误以句号结尾。

## 测试与发布

- 运行 `python3 -m unittest discover -s test`（`ManagerTests` 沙箱隔离不触及真实系统，`LiveTests` 在本机有 Node.js 和 Caddy 时自动跑回环验证，`test_syntax` 检查 `bash -n`、Python 3.9 语法与 `ENTRY` 的 `node --check`）。
- 禁止未经用户明确要求和二次确认目标主机而在真实服务器运行 `dsh.sh` / `dshctl`。
- `master` 即发布源，`dsh.sh` 中的 `VERSION` 随发布按 `origin/master` 升一级并打 `vX.Y.Z` 标签；涉及安装、回滚或 Caddy 的改动发布前在一次性测试机验证完整流程。
