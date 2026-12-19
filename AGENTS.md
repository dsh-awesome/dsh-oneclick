# DSH 项目通用规则

开工前先读同目录的 [RULES.md](./RULES.md)，确认项目类型、接口、约束和额外测试。所有顶层项目共享本文件并保持逐字节一致（UTF-8、LF、结尾单换行）；单个项目的特例只写进各自的 `RULES.md`。“DSH 插件”一节仅适用于插件，归档项目保持原样。

## 工作纪律

- 每个项目是独立 Git 仓库。动手前先看 `git status`，保留已有改动与暂存区，只改用户要求的仓库和文件。
- 写代码、修问题、重构或审查前读 `.agents/skills/karpathy-guidelines/SKILL.md`。优先原地修改，不为项目自身的旧配置、路径或行为保留兼容层或升级说明，替换功能时一并清理失效代码与文档。
- 英文代码注释只说明约束、数值依据与不直观的取舍；文档与测试只描述当前行为。
- 提交、推送、发布、调用外部写接口、本机安装或变更真实环境都须用户明确授权。提交信息用英文 Conventional Commits（`feat:`、`fix:`、`docs:`、`test:`、`refactor:`、`chore:`，不兼容改动加 `!`）。
- 凭据只进安全存储，不写入日志、错误、测试样本和工具返回值。服务端独立校验来自边界外的输入、身份、权限与大小上限；禁止绕过确认、静默提权或由客户端决定执行代码。
- 改动对外接口（路由、事件、CLI、stdout、退出码、路径、环境变量、服务标记）前，核对所有提供方与调用方的 `RULES.md`，同步文档与测试。
- 请求与子进程须可取消且有超时；页面隐藏或组件卸载时停止轮询并释放资源；失败时保留上次可用结果并标明状态，不把失败当空数据或成功。

## 文档与发布

- `.github/README.md` 面向人类用户，保持精简，统一结构：一级标题（中文名）、一句话说明、`## 安装`、`## 使用`（按需用 `###` 分节）、`## 开发`（仅放常用命令）。不写内部实现细节、按钮显而易见的说明或维护脚本步骤。
- `RULES.md` 面向开发与智能体，只记本项目相对 `AGENTS.md` 的事实与特例，统一结构：一级标题、一句话定位、`## 基本信息`、`## 接口与协议`、`## 实现约束`、`## 测试与发布`（按需）。
- 版本号遵循 SemVer：以已发布版本为基准，未发布改动不递增，仅正式发布或用户指定时调整。
- 每次修复补能复现问题的断言；测试默认隔离文件、端口、进程与网络，不接触真实凭据与生产数据。
- 交付前运行适用检查并说明通过、跳过与未验证的范围。改动通用规则后，在工作区根目录运行 `node .agents/skills/dsh-plugin-review/scripts/check.mjs --rules-only`。

## DSH 插件

以当前安装的 DSH 源码为准（`/Applications/DeepSeek Harness.app/Contents/Resources/app.asar` 下 `dsh/node_modules/@deepseek-ai/`）。

### 插件介绍与设置

- 介绍下方只保留宿主的 Components 和 Source，组件名只显示纯文本（不可点击、无右箭头）。禁止注册 `plugins.bundle.config`、`plugins.row.config`、`plugins.detail.*`，也不用 CSS 遮挡宿主入口。
- 宿主会按模块归属自动关联 `settings.section`。仅对该 slot，在 `ctx.slots.inject` 回调中返回 `ctx[Symbol.for('cordis.root')].slots.register(…)` 的清理函数（保留 `id`、`registrant`、`order`、`label`）；图标与其他 slot 仍用插件上下文注册。
- 验收时核对介绍页组件名不可交互、设置可正常打开、停用后移除且再启用只注册一次。

### 工程与版本

```
.github/README.md      中文用户说明
cordis.patch.yml       插入宿主配置树
icon.png               插件页图标
locale/{zh,en}.json    仅放元信息 meta
scripts/build.mjs      共用 esbuild 打包与许可证汇总脚本
src/
  shared.ts            两端共用的 name、路由路径、类型、纯函数
  server/index.ts      导出 name、inject、apply
  client/index.tsx     导出 inject、apply，只做 slot 注册
  client/context.ts    用到的宿主上下文类型
  client/locale.ts     全部界面文案
  client/components/   组件（PascalCase.tsx，一文件一导出组件）
  client/hooks/        use-xxx.ts
  client/lib/          纯逻辑（kebab-case.ts）
  client/pages/        整页或设置分区
  client/styles/layout.css
  types/dsh-ui.d.ts    宿主组件类型声明（只声明用到的）
test/<主题>.test.mjs
```

- 按规模与职责建文件：单处使用且约 30 行以内的局部逻辑内联，超过或共用再拆分；超过约 200 行或职责混杂时按职责拆分。`client/index.tsx` 只做注册，`context.ts` 只声明用到的宿主接口，测试加载 `dist/`。
- 包名 `@dsh-awesome/<目录名>`；`cordis.patch.yml` 插入项 `id` 为目录名、`name` 为完整包名，改动宿主已有配置须写注释说明原因。
- `.prettierrc`、`.prettierignore`、`.gitignore`、`tsconfig.json`、`scripts/build.mjs` 及基线 `devDependencies`（`typescript 5.9.3`、`esbuild 0.28.1`、`prettier 3.7.4`、`@types/node 24.13.2`、`@types/react 19.2.17`）全项目一致，不单独改动。依赖全放 `devDependencies` 并锁精确版本，运行时不依赖 `node_modules`，捆绑依赖许可证汇总到 `dist/THIRD-PARTY-NOTICES.txt`（独立分发 `dist` 时须带上）。`dist/`、`artifacts/` 不提交。
- `package.json` 固定 `"private": true`、`"type": "module"`、`"main": "./dist/index.js"`、`exports`（`.`、`./client`、`./cordis.patch.yml`、`./locale/*.json`、`./package.json`）、`files`（至少含 `dist`、`icon.png`、`locale`、`cordis.patch.yml`）、脚本 `build`/`check`/`test`/`prepack`。`description` 与 `locale/en.json` 的 `meta.description` 相同。`dsh.client.inject` 列出实际用到的宿主包；`dsh.client.external` 列出 primitives 之外直接 `import` 的 `<包名>/client`（同时写进 `inject`）。额外脚本或文件在 `RULES.md` 说明。
- 构建只读 `src/client/styles/layout.css`（服务端可文本导入 `.css`/`.py`，客户端可导入 `.png`）。
- 版本以 `npm view <包名> versions` 为基准，工作区只能等于最新或高一级（修复升修订号，新功能/行为变化及 `0.x` 不兼容改动升次版本号）；同步改 `package.json` 和 `package-lock.json` 两处根版本，git 标签 `vX.Y.Z`。`engines.dsh` 用 `||` 列逐个验证过的精确版本（旧在前，不写范围符）；构建目标 `node24`，不写 `engines.node`。

### 代码与路由

- TypeScript 开启 `strict`、`noUnusedLocals`、`noUnusedParameters`，不用 `any`。用 Prettier 格式化（120 列、单引号、尾逗号）。
- `client/index.tsx` 只做注册，slot 的 `id`、`key` 复用 `shared.ts` 的 `name`。
- 服务端路由用绝对路径 `/api/<目录名>/…`（写在 `shared.ts`），仅接受 `GET`、`HEAD`、`POST`，精确匹配、参数放查询串、仅实例所有者可访问；改状态的 `POST` 校验自定义请求头（名称见 `RULES.md`）。
- 客户端请求相对 `document.baseURI` 解析（兼容带路径前缀的反代，WebSocket/SSE 同理）：

  ```ts
  fetch(new URL(apiPath.slice(1), document.baseURI), { cache: 'no-store', redirect: 'error', signal });
  ```

- 随插件分发的 Python 脚本只用标准库，以 `python3 -I -B` 运行，兼容 `RULES.md` 声明的最低版本。

### 宿主组件与样式

宿主组件一律从 `@deepseek-ai/dsh-client-ui-primitives/client` 引入并在 `src/types/dsh-ui.d.ts` 按需声明（须为宿主真实导出）。优先复用 `Button`、`Input`、`Tag`、`Modal`、`Tooltip`、`Menu`、`Toast`、`StateDot`、`SegmentedControl`、`SegmentedTabs`、`Switch`、`Checkbox`、`ConnectionIndicator`、`SettingsForm`、`useClipboardCopy`、`relativeTime`、`isMobileDevice`。

- `Button`：`variant` 为 `primary`/`ghost`/`outline`/`toolbar`，`size` 为 `md`（36）/`sm`（28）；行内和页头用 `sm`，次要操作 `outline`，主操作 `primary`。加载用 `<StateDot state="ongoing" />`，`Tag` 只表状态，纯图标按钮用 `Tooltip` 与可访问名称。
- 图标：`Icon<图形><Outline|Fill><Regular|Medium>`，默认 Regular，导航位置用 Medium。尺寸：行内/菜单 14、`sm` 按钮 13、独立图标按钮 16、页头/弹窗/Toast 18、空状态 24。

样式只写 `client/styles/layout.css`；用新变量前在宿主 `dsh-client-ui-theme/src/styles/*.css` 确认存在：

| 类别     | 变量                                                                                                                                                                                                                                                           |
| -------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 字体     | `--dsw-font-xl-24`（24/32/600）、`-l-20`（20/28/500）、`-m-18`（16/28/500）、`-base-16`、`-base-strong-16`、`-s-14`（14/22）、`-s-strong-14`、`-xs-13`（13/20）、`-xs-strong-13`、`-xxs-12`（12/18）、`-xxs-strong-12`、`-xxxs-11`（11/14）、`-xxxs-strong-11` |
| 圆角     | `--dsw-radius-xs` 4、`-sm` 8、`-md` 12、`-lg` 16、`-xl` 20、`-panel` 28                                                                                                                                                                                        |
| 文字色   | `--dsw-alias-label-primary`、`-secondary`、`-tertiary`、`-caption`                                                                                                                                                                                             |
| 状态色   | `--dsw-alias-state-business-primary`、`-state-error-primary`、`-state-warn-primary`、`-state-warn-tertiary`                                                                                                                                                    |
| 边框     | `--dsw-alias-border-l2`（分隔线、卡片）、`-l3`（输入框、图标框）                                                                                                                                                                                               |
| 交互底色 | `--dsw-alias-interactive-bg-hover`、`-active`、`-hover-danger`                                                                                                                                                                                                 |
| 提示浮层 | `--dsw-alias-tooltip-bg`、`--dsw-alias-tooltip-label`                                                                                                                                                                                                          |
| 焦点     | `--dsw-focus-ring-width`、`--dsw-focus-ring-color`（必须带回退值）                                                                                                                                                                                             |
| 动效     | `--ds-transition-duration` 0.2s、`-fast` 0.1s、`-slow` 0.3s                                                                                                                                                                                                    |
| 侧边栏   | `--dsh-sidebar-inline-padding` 8px、`--dsh-sidebar-row-padding` 12px、`--dsh-sidebar-label-gap` 6px、`--dsh-sidebar-paint-inset` 3px                                                                                                                           |
| 窗口     | `--dsh-frame-top-clearance`（macOS 红绿灯高度）                                                                                                                                                                                                                |

- 颜色只用 `--dsw-alias-*`（混色用 `color-mix()`）；匹配字体变量时用 `font: var(--dsw-font-…)`，字重仅 400/500；选择器以 `.<目录名>` 开头（慎用 `:has()`，用了须写注释）；显式写 `box-sizing: border-box`；自定义变量用去 `dsh-` 的插件名前缀，不占用 `--dsh-`/`--dsw-`/`--ds-`。
- 边框/分隔线 `0.5px solid`；圆形/胶囊配 `corner-shape: round`；焦点环写 `outline: var(--dsw-focus-ring-width, 2px) solid var(--dsw-focus-ring-color, var(--dsw-alias-state-business-primary))`；悬停放 `@media (hover: hover)`；动效配 `@media (prefers-reduced-motion: reduce)`；`@media (pointer: coarse)` 下输入框字号 `>= 16px`；弹窗焦点用 `data-modal-autofocus`，页面输入框用 `autoFocus={!isMobileDevice()}`。
- 全局面板根节点保持透明；破坏性操作用 `Modal` 确认（取消带 `data-modal-autofocus`，执行中不可关）；加载用骨架或 `<StateDot />`（后台刷新不闪），错误块为警告图标 + `<p role="alert">` + outline “重试”。
- `sidebar.footer.action`：展开态对齐“设置”行（`padding-inline: var(--dsh-sidebar-row-padding, 12px)`、`gap: var(--dsh-sidebar-label-gap, 6px)`、14/22、Medium 图标 16、圆角 `--dsw-radius-md`）；收起态 36×36 居中、图标 18 + `Tooltip`。
- `main`：内容列最宽 960px 居中，左右 `clamp(24px, 4vw, 48px)`（`<768px` 为 20px），底 48px；页头顶 28px（macOS 加 `var(--dsh-frame-top-clearance, 0px)`）带 `data-window-drag`；`<h1>` 用 `--dsw-font-l-20`，无边框列表行悬停底色外扩 8px（`margin: 0 -8px; padding-inline: 8px`）。
- `settings.section`：插件自绘 `<h2>`（18/28/500），带 `order`（默认 > 25）和 `settings.section.icon`（Medium 16），行 `padding: 16px 0` 加 0.5px 分隔线，行内操作 `Button variant="outline" size="sm"`。`sidebar.panellist` 只注册图标和 `label`，`order` > 10，已有其他入口时不重复注册。

### 文案与多语言

- 界面字符串全部放在 `client/locale.ts`（`zh` 为基准，`const en: typeof zh`，`meta` 从 `locale/*.json` 导入，按 `title`、`common`、界面区域、`errors` 分组，最多两层，错误映射用 `satisfies Record<…, string>`）。`inject` 声明 `'locale'`，`apply` 开头 `bindLocale(ctx.locale)`，视图用 `localized(View)` 包裹，不在模块顶层用 `text` 生成常量；`toLocaleString()`/`Intl.*` 传 `document.documentElement.lang || undefined`。
- 中英文成对修改；中文全角标点、中英/数字间留空格、用“你”、引用界面名用“”、导航路径写“设置 → <分区名>”；英文句首大写；不用感叹号、道歉、emoji、三点省略号（用 `…`）和开发者术语；并列元信息用“ · ”，数值范围写“X 到 Y 之间”。
- 错误提示先说原因再说下一步（英文用 `Could not …`）；确认弹窗标题为问句，正文说后果，确认按钮用具体动词（不写“确认/是”）。
- 沿用宿主词表：取消/保存/重试/复制/删除/移除、启用/停用（不说“禁用”）、登录/退出登录、重启、设置/插件/会话/工作区、本机（this computer）/远程设备（device，不说“远端”）、登录令牌（token）、密钥/API 密钥（key / API key）、桌面端（the desktop app）、产品名写 `DSH`。
- `locale/*.json` 的 `meta.title` 为无标点名词短语，`meta.description` 为以句号结尾的一句话（中文以动词或状语开头）。

### 测试、打包与发布

- 交付前运行 `npm run check`（类型检查、构建、Prettier、测试）。测试用 `node:test`（`test/<主题>.test.mjs`），加载 `dist/` 产物，英文陈述句命名；客户端沙箱 `document.baseURI` 设带前缀地址。界面改动须在真实 DSH 或宿主主题预览中验证渲染。
- 本地打包用 `npm pack --pack-destination artifacts`。本机同版本重装须先 `remove` 再 `add`，安装后重启 DSH 验证。
- 发布前确认：版本号与 `npm view` / `git tag` 一致、`engines.dsh` 各版本已验证、`npm run check` 与专项测试通过、`npm pack --dry-run` 文件清单与第三方许可证正确、中英文文案及深浅色/窄宽/侧栏状态与介绍页均已核对。
