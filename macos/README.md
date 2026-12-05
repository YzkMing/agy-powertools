# Agy Powertools macOS 原生版

当前原生版版本为 `2.19.16-macos.1`，已同步上游 `upstream/main` 至 `d41821a`（v2.19.16 及其 CI 更新）。

本版使用 Swift 辅助进程替换 Node Sidecar，只面向 macOS 13 及以上系统。原生进程通过 CDP 接入 Antigravity，界面复用现有 React 组件和脚本。本机运行时不需要 Node.js、npm、Python、JavaScriptCore 宿主或单独的 WebView；SSH 采集使用远端已有的 Node 运行环境。

Swift 负责本地文件、只读 SQLite、protobuf 解码、钥匙串、代理配置、安装和启动。统计展示的纯数据计算在 Antigravity 已有的 JavaScript 环境中执行，与原项目共享实现。

## 安装与启动

先安装并启动过一次 Antigravity，将其放在 `/Applications` 或 `~/Applications`。

从源码安装需要带有 Swift 5.9 或更新版本的 Xcode Command Line Tools。执行：

```sh
sh ./install.sh
```

安装器会编译 `powertools-host`，将可执行文件及资源安装到：

```text
~/.gemini/config/plugins/agy-powertools/
├── bin/powertools-host
├── bin/AgyPowertools_PowertoolsHost.bundle/
├── plugin.json
└── sidecars/inspector/sidecar.json
```

如果从原生发布包安装，包内已有 `bin/powertools-host` 及资源，安装时跳过编译，不需要 Swift 工具链。发布包与目标机器的 CPU 架构需要一致。

安装器注册插件，并创建 `~/Applications/Antigravity Powertools.app`。完成当前任务后，退出 Antigravity，再打开这个入口。它会带上调试参数启动原版应用，启动器随即退出；Antigravity 按插件声明启动 Swift Sidecar。

普通应用图标不会自动附加调试参数。本版默认不自动退出并重启客户端；需要使用直启入口。插件不会修改原版 `.app` 内的文件，也不安装 LaunchAgent。

## 功能范围

- 复用原生界面增强：13 种语言（含泰语及 Swarm 独立窗口/iframe 汉化）、渲染层掉线自愈、字体与紧凑排版、气泡样式、输入框指标、额度显示、进度、工具折叠、子智能体、未读提示和可选动效。
- 复用原生会话服务：分支、消息编辑重发、实时额度查询、登录、项目与输入框操作。
- 由 Swift 读取本地会话、CLI 用量和可选原生 Hook 事件，提供请求看板、全文搜索、文件菜单、参考费用、单位额度费用推算（含跨设备检查点校准）和 16 种费用显示币种及汇率广播。
- macOS 钥匙串账号保存、切换、排序、禁用、离线账号到期额度自动回满、按模型兼容性与周计时器优先级的自动切号候选排序，以及切号 `app_storage.json` 新手引导同步、`credential-user-scope` 清理与写后回读回滚。切换前若检测到独立 `Antigravity IDE` 或 `agy` CLI 仍在运行会直接阻断并提示先手动退出，不强杀外部进程；仅在桌面客户端及其附属进程完全退出后才恢复目标凭据。
- 独立代理配置、系统代理（`scutil --proxy`）/ 环境变量 / 常见本地端口分来源探测（保留 `407` 认证提示），以及带代理环境的原生启动入口和图标同步校验。
- 内置原生 Swift 本地 Aux Pane 辅助面板（支持令牌校验、状态诊断、复制启动命令与一键带参数重启）。
- SSH 远程窗口的会话、上下文、请求看板、全文搜索与子智能体统计，按窗口对应的主机读取远端数据。
- 通过共享目录或 SSH 汇总多设备用量，不交换聊天正文；可选脱敏会话标识和错误详情。SSH 可以独立使用，无需填写共享目录。

新增会话右键菜单的 Markdown 导出（可选包含工具调用和思考内容）、会话路径复制、自定义 CSS、权限自动允许（默认关闭）、3D 进度状态球开关、侧栏运行分组的已读/未读保留，以及自动切号触发额度分组。新安装的阶段汇报默认关闭，已有设置保持原值。会话统计、分轮计价、TTFT 和模型明细复用更新后的共享模块。

本版不提供家庭组共享额度池、Codex 本机额度、外部 AI 子智能体、实验性 AI 翻译、意图预测、自定义 AI 供应商，以及 Windows/Linux/WSL 的本地宿主适配。SSH 命令粘贴解析也继续保留。

## SSH 使用方式

远程窗口自动读取客户端的 `sshRemote` 状态，并以窗口标题中的 SSH 主机作为补充。窗口无法确定主机时会报错，不会读取本机会话作为替代。账号切换、代理重启和本地文件打开不会作用于远程窗口；远端文件支持复制路径和插入原生引用。

本机通过系统 `/usr/bin/ssh` 连接，沿用客户端记录的 SSH 配置文件或用户的 `~/.ssh/config`。请先建立可免交互使用的 SSH 登录，并完成主机密钥确认。可用 `ANTIGRAVITY_SSH_BIN` 指定其他 SSH 可执行文件的绝对路径。

远端需要 POSIX Shell 和支持 `node:sqlite` 的 Node.js（22.5+）。优先使用已有的 `~/.gemini/antigravity/bin/agy-node` 或远端服务自带运行环境，也会探测系统和常见版本管理器目录。不需要在服务器安装插件、Swift 或常驻服务。采集代码通过 SSH 标准输入发送，在远端 Node 进程中执行，连接断开后退出。

在本地窗口的「系统与维护」启用多设备用量同步后，可以填写逗号分隔的 SSH 主机或选择检测到的别名。普通看板使用本地缓存并在后台刷新 SSH 统计；「立即同步」等待本轮采集，主机错误会显示在同步设置和看板中。已有缓存可以继续展示，但不会把失败显示为同步成功。

上游自动更新包包含 Node 后端，不能覆盖本版。原生版通过新的原生发布包或重新运行 `install.sh` 更新。模型参考单价来自仓库中的定价快照；不提供上游网页价格解析器。额度百分比、重置时间和单位额度参考费用均已在 Swift 宿主中原生实现。

## 数据与内存边界

原生版使用 `settings-macos.json` 和 `accounts-macos.json`，位于 `~/.gemini/antigravity/plugin_data/agy-powertools/`，不自动覆盖旧版设置和账号清单。可通过设置页导入旧版导出的通用配置；账号需要在原生版中重新添加。凭据保存在系统钥匙串中。

- 当前会话缓存采用按最近使用淘汰的策略，按序列化体积乘系数估算，预算为 8 MiB。该预算不是进程 RSS 的硬上限。
- 历史统计使用逐数据库的磁盘事件缓存；设置与额度页不主动扫描全部历史。
- 看板与同步最多保留最近 20,000 条请求，超过时显示提示，原始数据库不变。
- 单个会话日志超过 64 MiB、任务文件超过 1 MiB 时明确报错；不会悄悄截断会话统计。
- 同步最多读取 64 个设备快照，每个不超过 32 MiB。
- SSH 按需建立连接，最多保留 8 条，同时最多采集 4 个同步主机，空闲 5 分钟后关闭。SSH 请求与输出有超时和大小限制，失败明确返回错误。

这些限制用于约束工作集，不能替代实际内存测量。本版的编译结果、客户端兼容性和运行时内存仍需在目标环境中验证。

## 开发与打包

```sh
swift build --configuration release --product powertools-host
sh scripts/build-macos.sh
```

打包产物为 `dist/agy-powertools-macos-<架构>.zip`。代码和发布脚本不会自动签名或公证。

[origin 的 macOS Native CI](https://github.com/YzkMing/agy-powertools/actions/workflows/ci.yml) 在推送到 `main`、向 `main` 提交 PR 或手动触发时运行。CI 分别在 Apple Silicon 和 Intel macOS Runner 上执行 `swift test`，再构建原生发布包。可在成功运行的 Artifacts 中下载 `agy-powertools-macos-arm64` 或 `agy-powertools-macos-x86_64`，产物保留 14 天。

CI 使用 Node.js 24 执行原生注入脚本的回归测试；原生发布包的本机运行仍不依赖 Node.js。CI 仅上传 macOS 原生 ZIP，不生成上游 Node 发布包，也不自动创建 GitHub Release。

Swift 源码在 `macos/Sources/`，资源清单在根目录 `Package.swift`。`lib/session-core.mjs`、`session-pricing.mjs`、`session-markdown.mjs`、`progress-core.mjs`、`request-events.mjs` 和 `pricing-core.mjs` 为共享纯数据模块。

原生资源包含 SSH 采集所需的 Node 数据读取模块及 `remote-worker-runtime.js`，作为远端 Worker 载荷。本机 Swift 只读取并发送这些源码，不执行 Node。原生包仍不包含 AI 后端或 Windows/Linux/WSL 的本地宿主；旧 Node 宿主代码继续保留在仓库中供原版使用。

## 卸载

```sh
sh ./uninstall.sh
# 保留原生设置和账号元数据
sh ./uninstall.sh --keep-settings
```

卸载会移除插件程序、注册、原生启动入口和原生数据文件。聊天记录、旧版配置和钥匙串凭据不会被批量删除。卸载前后都不强制退出客户端，当前进程需要正常退出后结束其 Sidecar 生命周期。
