# DSH 一键部署开发约束

本文件约束在本仓库工作的人和智能体。dsh-oneclick 不是 DSH 插件，而是在服务器上安装和管理 DSH Web 的脚本。

## 项目

- 全部代码在 `dsh.sh` 一个文件里：外层是 bash，负责检查 Python 并启动；主体是 heredoc 内嵌的 Python 管理器。安装时脚本把自身复制为 `/usr/local/bin/dshctl`。
- 管理器只用 Python 3 标准库，以 `python3 -I` 运行，语法兼容 Python 3.9。支持使用 systemd 的 Debian 12+ 和 Ubuntu 22.04+，架构为 amd64 和 arm64。
- 管理器内嵌两段模板：`ENTRY` 是启动 DSH Web 的 Node.js 脚本，`SITE_TEMPLATE` 是 Caddy 站点片段（用制表符缩进）。
- oneclick 不安装、不配置任何 DSH 插件，单点登录等功能由用户在 DSH Web 中自行安装插件实现。不要在脚本里加入插件的配置流程。

## 工作方式

- 动手前先看 `git status`：有不是你做的未提交改动，说明有人正在改，只做精确的小改动，不改写别人的代码，不碰暂存区，并在报告里说明。
- 不要在真实服务器上运行 `dsh.sh` 或 `dshctl`，除非用户明确要求并再次确认目标主机。它会安装软件包、创建系统账号、改写 systemd 和 Caddy 配置。
- `master` 分支上的 `dsh.sh` 就是 README 安装命令下载的版本，推送到 `master` 等于发布。提交和推送都要用户明确要求，推送前再确认一次。
- 提交信息用英文 Conventional Commits：`feat:`、`fix:`、`docs:`、`test:`、`refactor:`、`chore:`，不兼容的改动加 `!`。
- 交付前 `python3 -m unittest discover -s test` 必须通过。没有验证到的部分在报告里明说。

## 改动范围

写代码、修问题或重构前先读 `.agents/skills/karpathy-guidelines/SKILL.md`。最要紧的几条：

- 先列出要改的函数和你的假设，需求有歧义就问。
- 管理器只有 `dsh.sh` 一个文件，测试只有 `test/test_oneclick.py` 一个文件，不拆出新的模块、辅助脚本或第二个测试文件。
- 原地修改优先：改现有函数，不新建 `_v2` 函数、兼容分支或包装函数绕开原逻辑。加函数前先搜一遍 `dsh.sh` 里有没有可复用的，例如 `atomic()`、`run()`、`require()`。
- 函数拆分：只有一个调用方、几行就能写完、内联后不加深嵌套的逻辑，直接写在调用处，不单独包成函数；超过这个规模、内联后会加深嵌套，或者有多个调用方的，保留独立函数。
- 只改与需求直接相关的代码，不顺手重构，不改无关的格式和提示文字。
- 不兼容 oneclick 自己的旧版本：不保留旧配置格式、路径或部署方式的兼容代码，README 不写升级说明。“对外约定”是给其他工具的接口，照常遵守。被替代的旧代码在同一次改动里删掉。
- 不在仓库里留临时脚本、调试文件、副本和没人要的总结文档。交付前看一眼 `git status`，意料之外的新文件删掉。

## 版本号

- `dsh.sh` 中的 `VERSION` 遵循 SemVer，只代表已发布的版本。同一批未发布的改动沿用同一个版本号，修改代码、测试或推送源码时都不改，仅在发布或用户明确指定时调整。
- `VERSION` 只增不减。以 `master` 上已推送的版本为基准，本次发布只升一级，不能低于它，也不能重复使用。发布后打 `vX.Y.Z` 标签。
- 发布时：只修复问题升修订号；新增兼容的功能升次版本号；改变下文“对外约定”中的任何一项升主版本号，并在提交信息中标注 `!`。
- `NODE`、`PNPM` 及其校验值、`ASSETS` 中的 Node.js 校验值要一起更新，校验值取自官方的 `SHASUMS256.txt` 和 npm 的 `integrity`，不得去掉校验。
- DSH 本身不钉版本：默认安装 npm 上的 `latest`，也可以用 `--version` 指定确切版本，安装时校验 npm 返回的 `integrity`。

## 发布前审查

推送到 `master` 就是发布。推送前逐项检查，任何一项不通过都不推送：

1. **版本号**：`git log origin/master -p -- dsh.sh` 查出已发布的 `VERSION`，本次只升一级；改动了“对外约定”就升主版本号。
2. **测试**：`python3 -m unittest discover -s test` 通过，`LiveTests` 是否运行在报告里说明；涉及安装、回滚或 Caddy 的改动，在一次性的测试机上跑过一遍完整流程。
3. **文案**：终端输出不含 emoji、装饰线和“·”拼接；提示、错误与 README 一致；README 的命令行、菜单编号和路径与脚本相同。
4. **文件**：没有临时文件、调试输出和一次性脚本。

## 对外约定

以下内容是对外接口，可能被用户脚本和其他工具依赖，改动属于不兼容改动。

- **路径**：`/opt/dsh-web`、`/var/lib/dsh-web`、`/etc/dsh-oneclick.json`、`/etc/dsh-web.env`、`/etc/systemd/system/dsh-web.service`（首行为 `# Managed by dsh-oneclick`）、`/etc/caddy/dsh-oneclick.conf` 及主 Caddyfile 中的 `import /etc/caddy/dsh-oneclick.conf`、`/usr/local/bin/dshctl`、`/var/backups/dsh-oneclick`、`/run/dsh-web/login-url`、操作锁 `/run/dsh-oneclick.lock`。
- **命令行**：`--silent`、`--caddy-only`、`--configure`、`--if-match`、`--user root|dsh-web`、`--local`、`--domain`、`--http`、`--version`、`--show-config`。`--show-config` 只向标准输出写一行 JSON，字段为 `user`、`domain`、`https`、`version`、`revision`。配置修订不匹配时退出码为 `3`。静默模式下不提问、不显示登录令牌，标准输出不夹杂软件包管理器的日志。
- **安装模式**：`--silent --caddy-only` 不接受 DSH 参数，保留已有 Caddy 安装和配置。`--domain` 默认启用 HTTPS，只有同时指定 `--http` 才使用明文 HTTP。本机模式的 `https` 为 `false`。
- **服务文件内容**：dsh-multi-server 的 `install.py` 从服务文件读取 `User=` 和 `Environment=DSH_BIN=` 两行，确定运行账号和 `dsh` 命令的路径。
- **识别与互斥**：外部工具按服务文件首行标记和数据目录识别 oneclick 部署，按操作锁与管理器互斥，并保留主 Caddyfile 中的导入行和站点片段。

## 系统改动的安全规则

- 所有文件写入都经过 `atomic()`：拒绝符号链接，先写临时文件，`fsync` 后再替换，显式设置权限和属主。
- 修改配置前用 `snapshot()` 备份受管文件到 `/var/backups/dsh-oneclick`，失败时 `restore()` 还原文件，并恢复 systemd 服务原来的运行和启用状态。新增受管文件时加进 `protected_paths()`。
- 只改带 `# Managed by dsh-oneclick` 标记的文件，以及主 Caddyfile 中自己的那一行导入。发现标记被替换、路径是符号链接或已有同名服务时停止，不覆盖。卸载时保留系统 Caddy、其他站点、系统账号和备份。
- 重载 Caddy 前先 `caddy validate`。开启域名访问时，先确认 DSH 就绪再重载 Caddy；关闭时先重载 Caddy 关掉公网入口，再改动 DSH。
- 下载只走 HTTPS，并校验哈希。npm 包以 `dsh-build` 账号安装，校验 `integrity` 后改为 root 所有。
- 登录令牌不进 journald：`ENTRY` 吞掉 DSH 的全部输出，只把登录链接写入权限为 `0600` 的 `/run/dsh-web/login-url`。令牌只在用户确认后显示在当前终端。
- 以 `dsh-web` 账号运行时保留 systemd 加固项（`ProtectSystem=strict`、`NoNewPrivileges=true` 等）。需要放宽时说明原因。
- 只有管理器持有 `/run/dsh-oneclick.lock` 时才允许修改，并发运行直接退出。

## 代码风格

- 与现有代码保持一致：4 空格缩进，Python 行宽不超过 110 列，内嵌模板除外。用 `require(条件, 消息)` 抛出 `Problem` 表达前置条件，不用断言。
- 函数短小，按“准备 → 校验 → 备份 → 写入 → 重启 → 就绪检查”的顺序组织。下载 Node.js、pnpm 和 DSH 放在 `apply()` 之前。`apply()` 里除了开启域名访问时按需安装 Caddy，只做可还原的改动。
- 注释用英文，只写代码本身看不出来的原因，不写修改记录。
- 内嵌的 `ENTRY` 用 ES 模块语法，只依赖 Node.js 内置模块。

## 文案

- 终端提示和错误信息用中文，不用 emoji、装饰线和“·”拼接，全角标点，中文与英文、数字之间加空格，不用感叹号，不道歉。
- 提问以“？”结尾，默认选项放在 `[Y/n]` / `[y/N]` 里。错误先说发生了什么，再说怎么办，以句号结尾：“端口 3080 已占用，请先确认已有服务。”
- 产品名写 “DSH”、“DSH Web”、“Caddy”。路径、命令、参数用代码格式写在 README 里。
- README 在 `.github/README.md`，结构为一级标题、一句话说明、`## 安装`、`## 使用`、需要时的专题小节、`## 开发`。命令行、菜单编号或路径变化时同步更新 README。

## 测试

- 测试在 `test/test_oneclick.py`，运行 `python3 -m unittest discover -s test`。
- `ManagerTests` 把所有受管路径重定向到临时目录，并替换 `run`、`active`、`pwd`。测试不调用真实的 `systemctl`、`apt-get`、`caddy reload` 或网络。
- `LiveTests` 在本机有 Caddy 和 Node.js 时自动运行，在回环端口上验证 `ENTRY` 写出的登录链接和 Caddy 站点的响应头。
- `test_syntax` 检查 `bash -n`、Python 3.9 语法和 `ENTRY` 的 `node --check`，改动这三部分后都要通过。
- 改动 `apply()`、回滚、命令行参数或 `--show-config` 的输出时，补上会因改动失败的断言。
