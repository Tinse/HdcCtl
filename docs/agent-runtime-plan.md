# 完整手机端 Agent：DSH 运行时接入方案

> 历史设计：本文保留此前 DSH 运行时选型与开发过程，不是当前默认构建的功能清单。后续产品方案见 [2026-12-12 重设计](product-redesign.md)。

审计日期：2026-12-08。源码基线：[`shuwei-ai/swai@cf77620bb6912bea1041b2d3b1082121ff2431d3`](https://github.com/shuwei-ai/swai/tree/cf77620bb6912bea1041b2d3b1082121ff2431d3)。第 1—8 节是实施前审计，最初仅只读检查；用户确认完整 Agent 方向后已开始下载与实施，实际进展见第 9 节。建议、静态编译和宿主测试均不能替代手机验收。

用户已将目标扩大为完整手机端 Agent，允许重构框架和 UI，但必须保留 HDC MCP 与脚本管理，提供类似手机 DSH 的体验。本方案取代此前“本轮不引入 Node/DSH”的长期取舍；[swai-comparison.md](swai-comparison.md)仍可作为第一阶段保活迁移记录，不能用它限制新目标。

## 推荐决策

**以真实 DSH Web 前端 + 手机内嵌 Node 运行时作为主路线，抽出小型原生宿主，通过同一工具服务复用 HdcCtl 的 HDC、MCP 和脚本仓库。** 原 ArkTS AI 可以保留为清晰标注的轻量模式/故障回退，不把其自建工具循环命名为 DSH。

理由是完整会话、工作区、模型配置、技能、MCP 客户端、计划、子代理、历史与插件生态的大量逻辑已经在 DSH 包中。继续自建 ArkTS 可以得到轻量、可控的应用，但要覆盖这些能力，实际是在重写一个 Agent 平台；仅复制 swai 的三个 `Dsh*.ets` 类也不会自动获得完整 DSH。

| 路线 | 能获得什么 | 代价和边界 | 建议 |
| --- | --- | --- | --- |
| 真实 DSH + ArkWeb + 原生宿主 | 使用真实引擎和前端，保留其会话/插件协议；原生工具作为 DSH 插件接入 | 包体、冷启动、Node/HarmonyOS 兼容、版本锁定、安全补丁和原生 ABI 适配 | 主路线；先做可证实的 arm64 最小闭环，再分模块补齐能力 |
| 完全自建 ArkTS Agent | 不依赖内嵌 Node，现有代码可渐进扩展 | 会话恢复、权限、工作区、子代理、插件、调度等需要独立设计/实现；与 DSH 行为不会自然一致 | 保留轻量模式，不作为“已实现完整 DSH”的替代交付 |
| 手机 ArkWeb + 电脑上的 DSH | 可较快验证前端和工具协议；便于 x86 模拟器开发 | 引擎不在手机，离线/断开电脑后不可用，文件语义也不同 | 仅显式的开发模式，界面显示“外部开发运行时”；不能计入手机内嵌运行验收 |

## 1. swai 的真实执行链

```mermaid
flowchart LR
  Web[ArkWeb 中的 DSH Web 前端] --> DSH[手机进程内 Node / DSH web]
  DSH --> Plugin[swai-tools DSH 插件]
  Plugin --> Bridge[原生工具桥 / 请求队列]
  Bridge --> Ark[DshToolBridge / ArkTS 工具]
  Ark --> HDC[HDC / 系统 API / Python / JSVM]
  HDC --> Ark
  Ark --> Bridge
  Bridge --> DSH
  Legacy[原生 AgentSession] --> Loop[DshAgentManager.sendPrompt 的 ArkTS LLM 循环]
```

### 完整 Web 主路径

1. `AgentWorkspace.ensureDshRuntime()` 把 rawfile 中的 `dsh-runtime.zip` 解压到应用私有目录，按版本/归档/补丁标记检查，并同步桥脚本、修改部分 DSH 包。[R1]
2. `DshAgentManager.startEngine()` 调 NAPI `dshHostStart`，轮询 `dshHostGetSnapshot()` 最多 60 秒，成功后启动 `DshToolBridge`。[R2]
3. `dsh_host.cpp` 在 `std::thread` 中 `dlopen("libnode.so")`，解析 `node::Start`，运行 `@deepseek-ai/dsh/lib/bin.js web --host 127.0.0.1 --port 38927 --no-open`，附带 `--jitless --expose-internals` 和较大的兼容 preload。[R3]
4. `Index.ets` 的 DSH 页实际创建 ArkWeb，加载宿主 URL，提供少量原生代理、导航限制、文件/剪贴板桥和静态资源拦截。这个 Web 客户端直接使用真实 DSH 服务，而不是通过原生聊天列表模拟 DSH。[R4]
5. `swai-tools.mjs` 用 `@deepseek-ai/dsh-tools.defineTool` 和 `ctx.tools.register()` 注册工具；`bridge-client.mjs` 优先尝试 linked binding，否则访问本机 `127.0.0.1:38081` 的 HTTP 工具桥。[R5] [R6]
6. 原生队列向 ArkTS 暴露 `claim/finish`。`DshToolBridge` 异步领取请求，执行原生工具、图像处理、文件打开和运行状态事件，再把结果交回 DSH。[R7]

### 容易误判的另一条路径

`DshClient` 声明 `/$events?token=...`、`/api/v1/sessions/swai-default-session/messages` 与 `/cancel`，但本次全仓核对未找到其 `connect()` / `sendPrompt()` 被生产代码调用的入口。`AgentSession.runPrompt()` 调的 `DshAgentManager.sendPrompt()` 实际创建 `LlmClient`，维护内存 `conversationHistory`，最多执行 15 轮原生工具调用，并通过 `DshClient.emit()` 本地广播。[R2] [R8] [R9]

因此，不能把这两个 HTTP 路径作为已验证的 DSH 原生客户端协议，也不能直接移植 `DshAgentManager.sendPrompt()` 后宣称真实 DSH 已接通。优先沿 Web 主路径集成；如以后需要全原生聊天 UI，应针对固定 DSH 包的真实 API/事件定义做协议适配和契约测试。

## 2. 最小接入单元与桥接口

不建议复制整个 `libswshell.so`。上游 CMake 把 HDC、SSH、CPython、JSVM 和 DSH 混编，HdcCtl 已有 HDC 与脚本实现，整包引入会形成两套连接状态与两套脚本入口。[R10]

| 最小单元 | 上游参考 | HdcCtl 中的职责与改造 |
| --- | --- | --- |
| 原生 DSH host | `dsh_host.cpp/.h`、`dsh_state.h` | 新建独立原生库；只负责启动、状态、受控停止、工具队列。先移除不必要的全局兼容副作用；不要连带引入 vendor HDC、SSH 和 CPython |
| 小型 NAPI 包装与类型声明 | `napi_init.cpp` 中 5 个 DSH 导出；`NativeBridge.ets` 的 DSH 类型 | 提供异步启动/停止和 `snapshot/claim/finish`；声明对应 `.so` 的 ArkTS 类型，防止整个 `NativeBridge` 带入无关导出 |
| 运行时安装器 | `AgentWorkspace.ensureDshRuntime` 及必要补丁 | 按哈希/版本解压到临时目录，校验成功后切换，保留可回退旧版；运行时更新不能破坏用户工作区与会话库；不要复制该类的默认公共目录授权逻辑 |
| DSH 工具插件 | `swai-tools.mjs`、`bridge-client.mjs` | 新建 HdcCtl 插件，先提供现有设备/UI/脚本库工具；图片通过专用资源结果回传，不把全部图片塞进固定 64 KiB C ABI 字符数组 |
| ArkTS 工具分发 | `DshToolBridge.ets` | 调统一 `ToolService`，复用 `Device`、`ScriptRepository`、脚本执行器。可先适配现有 `McpServer.callToolPublic`，随后抽出分发层；DSH 内部调用不应要求对外 MCP 服务已启动 |
| Agent 页面 | `Index.ets` 的 DSH Web 部分 | 独立 `AgentWorkspace` 页面/组件；保留 MCP、设备连接、脚本管理的原生入口；具体 UI 见 [agent-ui-plan.md](agent-ui-plan.md) |
| 生命周期 | `swai_capsule_event` 与已有 HdcCtl runtime | 把真实 DSH turn/tool 事件接入 `BackgroundGuard`、`ExecutionCapsule`；空闲引擎不等于有执行中任务；取消/结束及时释放自己的 owner |
| 构建资源 | `deps.json`、`fetch_deps.mjs`、`build_dsh_runtime.mjs` | 固定 DSH 版本、完整依赖锁文件、Node 哈希、补丁集和运行时 manifest；Windows 构建修正见下文 |

建议保留的桥契约：

| 接口 | 输入 | 输出 / 必需约束 |
| --- | --- | --- |
| `start` | 经过验证的 `runtimeRoot`、`workspaceRoot`、运行时版本 | ready/error；初始化失败可清理重试，异步操作不能阻塞 UI |
| `snapshot` | 无 | phase、非敏感端点信息、运行时版本、能力状态、队列数量；token 只交给持有该会话的内部调用者，不写日志 |
| `claim` | 有上限的等待时间 | `requestId/tool/argsJson/deadlineMs`；版本化消息、有界队列 |
| `finish` | requestId、success、output/error、exitCode | 丢弃过期/重复结果；明确错误和取消，不把超时工具结果写入另一轮会话 |
| `cancel` | requestId/turnId | 同时取消等待者和实际工具执行；单纯从队列移除请求不足以停止已启动的 Shell/脚本 |

上游 C ABI 为 `dsh_host_piha_v1`，输入包含版本、操作、64 字节 request/tool 字段与 JSON 指针；输出数组固定为 65,536 字节。源码提供此入口，但没有看到把 `swai_bridge` 注册为 Node linked binding 的实现，因此**HTTP fallback 应视为当前需要支持的实际路径**，不能仅因 C ABI 存在就假定无需端口。[R3] [R6] [R11]

HdcCtl 对外 MCP 继续保留独立鉴权/端点和脚本工具，不与 DSH 内部桥混用。脚本必须继续通过 `ScriptRepository` 完成保存、版本检查、修改与删除；DSH 自己的工作区文件/技能不能未经迁移规则直接覆盖 `scripts-v1.json`。

## 3. 依赖、体积和 ABI：已核验事实

### Node / DSH

| 项目 | 已确认 | 尚未确认 |
| --- | --- | --- |
| Node arm64 下载 | 上游 [prebuilt-deps-v1](https://github.com/shuwei-ai/swai/releases/tag/prebuilt-deps-v1) 元数据仍列出 `libnode-ohos-arm64.tar.gz`，**40,944,871 字节，约 39.05 MiB**；归档 SHA-256 `ea620b832425a2705d454f829535a378bec3d26c600a65413a35c79f2139724b` 与 `deps.json` 一致 | 未下载/解压，未核验 ELF 所需系统库、实际 Node 版本、完整 LICENSE/构建来源；不能把压缩归档大小当内存占用或最终 HAP 增量 |
| 解压后的 Node | `deps.json` 要求 `entry/libs/arm64-v8a/libnode.so`，SHA-256 `3019bf5f9a279d98a87606fc13c53b0e797b6a50cf174f8a1243d880c71151a1` | 本次本地不存在该文件；源码中“126MB”的注释不是实测，故不沿用旧的“88MB”等数值 |
| 固定 DSH 包 | [npm 元数据](https://registry.npmjs.org/@deepseek-ai%2fdsh/0.2.3-alpha.4) 可获取；版本 `0.2.3-alpha.4`、MIT；要求 Node `^24.22.3 || >=26.13.1`；本包 unpackedSize=7,354,541 字节 | 这是主包大小，不包括依赖闭包；内嵌预编译 Node 是否满足版本/内建 SQLite 等需求须实测 |
| DSH Web 前端 | [同版 npm 元数据](https://registry.npmjs.org/@deepseek-ai%2fdsh-web-frontend/0.2.3-alpha.4)：MIT，unpackedSize=2,531,591 字节 | 本次未下载前端资源，不宣称已验证页面或资源协议 |
| DSH 能力依赖 | 主包 dependencies 明确包含 session-persistence-sqlite、session-auto-resume、schedule、mcp-client、skill-filesystem、tool-subagent、plan-mode 等同版本包 | 包名存在不等于 HarmonyOS 上全部可用；SQLite、计划触发、插件动态加载和恢复都需要真实引擎测试 |
| 本地运行时 ZIP | 上游提供生成流程 | 当前 reference checkout 没有 `dsh-runtime.zip`；完整闭包压缩/展开大小、冷启动时间、峰值内存均待构建测量 |

### Python / JS

上游当前真正链接的是 **CPython 3.13**，头文件版本为 **3.13.5**；部分 `RunCodeTool` 注释仍写 MicroPython，不能据注释误选实现。`libmicropython.a` 虽存在，但当前 CMake 没有链接它。[R10] [R12]

| 已在 checkout 中的 arm64 文件 | 文件大小（字节） | 用途 |
| --- | ---: | --- |
| `cpp/libs/arm64-v8a/libpython3.13.a` | 36,694,138 | CPython 静态库 |
| `libcrypto.a` / `libssl.a` | 5,568,296 / 1,145,570 | Python TLS/散列依赖；头文件标明 OpenSSL 1.1.1w |
| `libffi.a` / `libz.a` / `libintl.a` | 129,912 / 180,662 / 217,974 | FFI、压缩、国际化依赖 |
| `rawfile/python313.zip` | 3,641,535 | Python 标准库资源 |

这些是静态归档/资源输入大小，**不能直接相加当作最终 `.so` 或 HAP 增量**。现成 arm64 归档使第一阶段不必先跨编 Python，但仍需确认构建来源、许可、目标 ABI 与链接兼容。

`py_sandbox.cpp` 内置 `_hdc` 模块，直接依赖上游 `DeviceSession`；迁入 HdcCtl 时要把 `_hdc.exec` 改接统一工具总线，不能为这一个接口再启动第二套原生 HDC。当前 CPython 使用全局解释器/`__main__`、互斥执行、watchdog 调 `PyErr_SetInterrupt()`，不构成独立进程级安全沙箱，也不能保证中断所有阻塞 C 扩展。[R12]

JavaScript 离线工具由 HarmonyOS JSVM 实现，Node 则用于 DSH 平台；二者角色不同。可以先用 DSH/Node 完成平台接入，再单独接入 `js_sandbox` 与 CPython；UI 应按真实可用能力显示 Python/JS 状态。

### arm64 真机与 x86_64 模拟器

当前测试模拟器 ABI 为 **x86_64**，用户 Mate 70 为 **arm64**。上游现有 Node 下载与 CPython/support archives 仅覆盖 arm64；`cpp/libs/host/libmicropython.a` 不能冒充 x86_64 HarmonyOS CPython/Node。

- **arm64 产品构建：** 增加明确的 arm64 ABI 配置，使用经过验证的 Node 预编译库；最小宿主不依赖 CPython。运行成功后再启用 Python 模块和对应归档。
- **x86_64 开发构建：** 最小 NAPI host/队列可以尝试用该 ABI 的 NDK 编译，但缺 Node 时应返回明确的 `unsupported_runtime_abi`，界面显示内嵌引擎未提供；不能用普通 Linux x86_64 或 Windows Node 二进制替代。
- **模拟器可验：** UI、能力状态、队列契约、HDC MCP、脚本管理、mock 模型/后台等待；若接外部开发 DSH，可验真实前端/插件协议。**不能因此宣称 arm64 内嵌 Node/Python、冷启动、耗电和设备保活已通过。**

## 4. Windows 构建障碍与处理

本机只读检查结果：PATH 的 Node 是 **v20.20.1**；`npm`/`npx` 为 `.cmd`，`tar.exe` 存在，未发现 `zip` 命令；`wsl.exe` 存在不代表已安装可用 Linux 发行版。

| 上游流程 | 具体障碍 | 改造建议 |
| --- | --- | --- |
| `build_dsh_runtime.mjs` 用当前 `process.execPath` 启动 DSH 插件发现 probe | 本机 Node 20 不满足固定 DSH 包的 engines；仅修改 esbuild target 不会修好 probe | 构建工具链单独固定满足 engines 的 Node，记录版本；不要改坏 DevEco 自带 Node |
| `execFileSync('npm', ...)`、`execFileSync('npx', ...)` | Windows `.cmd` 启动方式与 POSIX 不同，不能照搬无 shell 的文件执行 | 显式调用 npm/npx 的 JS CLI 入口，或使用经过审计的跨平台 runner；参数数组传递，避免拼 shell 字符串 |
| `execFileSync('zip', ['-qry', ...])` | 当前没有 Info-ZIP；不同压缩工具的符号链接/路径/时间戳语义可能不同 | 使用固定的跨平台 ZIP 实现或受控 Linux 构建作业，并验证 rawfile 解压后的权限与路径 |
| `npm install --ignore-scripts --omit=optional` 后执行 probe | `--ignore-scripts` 只跳过安装生命周期；脚本随后**确实执行下载来的 DSH**并探测插件 | 分离“获取/校验”和“执行构建”；记录完整 lockfile、包 integrity、补丁 diff；构建执行放隔离临时工作区 |
| 生成后删除 `package-lock.json`，`npx --yes esbuild` 无固定版本 | 根包版本固定，依赖闭包和构建器仍可漂移 | 保留/提交 lockfile，固定 esbuild 和 patch manifest；重复构建检查闭包和 ZIP hash |
| 源码字符串替换大量 DSH 内部文件 | 部分找不到替换目标只警告，仍可能输出表面成功的 ZIP | 每个补丁验证目标版本/hash/命中数；必要兼容补丁未应用就失败，不能吞错 |
| `fetch_deps` 对生成 ZIP 只检查存在 | 旧 ZIP 可以被当作“已准备好” | manifest 包含 DSH 版本、Node ABI/version、依赖锁哈希、补丁版本和产物 SHA；所有条件匹配才复用 |

推荐先把 Windows 原生构建链做成可复现流程；Linux/WSL 可用于运行时 ZIP 构建，但不能替代 Windows DevEco/NDK 的 HAP 构建验收。原始下载脚本可参考其归档与解压产物双 SHA 校验，不直接运行整条流程。[R13] [R14]

## 5. 必须重做的原生边界

这些结论来自实际源码，不是对未来风险的泛泛警告。涉及已有鉴权与 TLS 的补丁**不迁移**。

| 已发现实现 | 迁入前必须改什么 |
| --- | --- |
| `AgentWorkspace.ets:460` 起把 DSH `isAuthenticated()` 注入 `return true`；`getAuthenticatedUrl()` 也返回不含 token 的 URL | 保留 DSH 认证。正确建立 ArkWeb cookie/token 会话并测试 reload、重连、多窗口，不能以“本机”代替鉴权。[R1] |
| `dsh_host.cpp:1108/1275` 的 HTTPS/Fetch shim 含 `rejectUnauthorized:false` | 保留证书/主机名校验；用正确证书信任链解决兼容，不能全局关闭验证。[R3] |
| 工具 HTTP 服务虽绑定 loopback，但固定 38081，无可见认证检查；`/ready` 也可修改宿主状态 | 使用每次启动随机高强度凭证、严格方法/路径、长度/超时/并发限制；仅可信宿主可更新 ready；优先考虑能实际构建验证的进程内桥，仍保留明确认证边界。[R3] [R6] |
| HTTP handler 把完整请求 body 以 `%{public}s` 写日志；ready body 含 token | 只记 requestId/工具名/耗时/错误码；模型密钥、桥 token、输入正文和截图不进入日志。[R3] |
| constructor 全局关闭 FDSAN、忽略 SIGPIPE；安装 SIGSYS handler；更改 `chdir/umask/env/stdin` | 同进程会影响 ArkTS/ArkWeb。移除宽泛关闭；逐项以可复现崩溃确认最小必要适配并加 ABI/版本门控。进程全局资源变化需要专门设计，不能藏在库加载 constructor。[R3] |
| 目录统一 chmod 0777、umask(0)，并把文件锁 `tryLockExclusive` 替成成功空实现 | 使用应用私有目录最小权限；实现真实锁或强制单实例持有，不假装互斥成功；会话 SQLite/文件一致性必须测试。[R1] [R3] [R14] |
| `Stop()` 设置标记后同步 join Node 线程，未看到能保证 `node::Start` 退出的对应调用 | 停止 API 必须异步且有明确状态/超时，不能在 NAPI UI 调用里无限 join；使用可验证的 Node 停止机制，区分“停止当前任务”和“关闭引擎”。[R3] |
| 每连接创建 detached 线程，HTTP header/body 没有明确大小上限；原生 pending 队列没有容量上限 | 限定连接/队列/消息大小，验证截止时间，回收未领取/过期请求，关闭时等待受控工作线程退出。[R3] [R11] |
| `DshToolBridge` 仅按工具名 `ui` 串行，其余并发 | UI、操作屏幕的 shell、脚本执行需共享同一设备操作队列；文件与纯计算可并发，避免多个 Agent 同时点击屏幕。[R7] |

同时保留已有后台管理：Node 在应用进程内运行，不天然获得后台豁免；工具桥仍需 ArkTS 分发，冻结 ArkTS 也可能卡住 Node 正在等待的工具。真实 turn 状态要驱动 owner，不能只靠 Node 线程存在判断“运行中”。

## 6. 完整能力的恢复顺序

上游 `build_dsh_runtime.mjs` 的 `MOBILE_TRIM_DISABLED_IDS` 和宿主写出的 patch 会禁用 `ui-session-panel`、`ui-sidebar-terminal`、`terminal-controller`、`agent-team/tool-agent-team/ui-agent-team` 等；同时裁掉 LibreOffice、ripgrep、sharp、node-pty 部分预编译包。**不能直接沿用 slim 配置后承诺完整覆盖。**[R3] [R14]

1. **真实平台先通：** 内嵌引擎启动、可信 ArkWeb 登录、配置模型、创建/切换会话、流式文字、一次无副作用工具调用、取消、重启恢复。此阶段仍可保留清楚标记的轻量 AI。
2. **HdcCtl 核心保持可用：** 全部现有 MCP 工具与脚本 CRUD/冲突保护接 DSH；外部 MCP 服务照常独立启停；截图/文本/UI 控制和后台 owner 接真实 turn。
3. **优先恢复完整 Agent 管理：** 会话面板、工作区、历史/搜索、技能、MCP 客户端、计划/目标、子代理/团队。逐项验证依赖与移动端 UI；不能仅把“disabled”删除当作完成。调度器能持久化计划不代表系统允许熄屏唤醒执行 UI。
4. **扩展手机工具：** 浏览器/资源预览、OCR、结构化 UI 引用、批量动作、日历/公共文件、Python/JSVM、SSH/终端。每类通过统一工具服务接权限和取消，不建立独立的无限制执行通道。
5. **处理桌面专属缺口：** PowerShell、PTY、Office 本地依赖等要有真实替代或明确不可用状态。终端先可做 HDC 命令会话；完整交互 PTY 要有可用 HarmonyOS 后端，不能把删掉 node-pty 二进制后的页面叫完整终端。

## 7. 许可与分发准备

- **swai 代码：** Apache-2.0；保留作者、改写说明及现有 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) / [许可证副本](../licenses/swai-Apache-2.0.txt)。新增迁入文件要继续标注来源和改动。
- **DSH 主包/前端：** npm 固定版本 metadata 为 MIT；上游 [DeepSeek Harness LICENSE](https://github.com/deepseek-ai/deepseek-harness/blob/main/LICENSE) 为 MIT、Copyright (c) 2026 DeepSeek。获取产物时须保留固定版本包中的实际 LICENSE，不把 mutable main 的文件当作该归档已逐字核验。
- **Node 预编译库：** 初始审计仅查发布元数据；随后下载并校验了旧 Node 24.2.0（详见第 9 节）。Node 本体及其 V8/OpenSSL/其他组件的通知需要随实际产物收集；不能用 swai 的 Apache 文件覆盖它们。
- **CPython 与静态支持库：** 需要 CPython 对应版本许可及 libssl/libcrypto/libffi/zlib/libintl 的准确版本、来源和许可。当前参考 checkout 的 `cpp` 下只发现 vendor HDC LICENSE 与 expat COPYING，未发现覆盖这些全部二进制的完整通知清单。尤其 `libintl.a` 的来源/许可与静态分发条件待核对，不能默认所有 `.a` 都是 Apache/MIT。
- **DSH 依赖闭包与资源：** 保存完整许可证清单/SBOM。上游 prune 保留以 license/notice 开头的 Markdown，但这不保证所有特殊命名许可文件完整；字体、图标、浏览器插件与将来接入的各包仍按各自许可处理。

## 8. 下一步可直接分工的交付

| 工作包 | 可并行任务 | 完成证据 |
| --- | --- | --- |
| A：最小原生宿主 | 新建独立库/NAPI/请求队列；arm64 与 x86 能力门控；删除认证/TLS/全局 FDSAN 等不合适补丁；设计停止状态机 | 两 ABI 编译，队列/超时/取消测试，x86 缺运行时错误明确；arm64 Node 实际启动结果单列 |
| B：可复现运行时构建 | Windows Node 工具链、npm CLI/ZIP 修正、lockfile、patch manifest、依赖/许可清单；完整能力 profile | 干净环境可生成相同依赖闭包，产物 hash/大小清单；实际执行 probe 有明确日志 |
| C：HdcCtl 工具桥 | 抽出/适配统一 ToolService；DSH schema 与 MCP schema 复用；脚本仓库保持单一来源；图片/取消/后台 owner | mock DSH 插件→桥→实际工具回传；MCP 关闭时内部工具仍可执行；并发版本冲突仍正确 |
| D：Agent Web 外壳 | 可信 DSH origin/token 会话；路由、返回、资源预览、引擎/ABI状态；保留 MCP/脚本页面 | 本地运行时页面可交互；断线/重载/认证失败有明确 UI；轻量模式和外部开发模式标识清晰 |

第一里程碑必须使用“**设备 ABI 匹配的真实内嵌 DSH 引擎 + 前端 + HdcCtl 工具闭环**”验收；不能用界面截图、静态编译、x86 mock、宿主电脑 DSH 或 ArkTS 自建循环替代。当前用户只能连接 x86_64 API26 模拟器，因此先完成该环境的真实嵌入式验收；arm64 手机启动、Python、后台调度和 Mate70 系统行为仍须单列待验证，不能由模拟器结果推导。完整终端、计划与团队功能各自有后续明确验收项。

## 9. 实施进展及 Node 升级门槛

### 原生宿主

已新增独立 `entry/src/main/cpp/agent/` 与 `AgentNative.ets`，模块为 `libhdcagent.so`。它使用随机 loopback 端口、32 字节随机 secret、Bearer 校验、请求/连接/队列上限、真实 claimed/inflight 取消与截止时间。`/v1/host/ready` 和 `/v1/host/error` 都要求鉴权；启动失败理由会保留到 Node 退出之后，错误消息限制长度并隐藏已知认证凭据。

停止当前任务与关闭引擎分开。取消任务递增 generation，立即取消现有业务工具并暂时拒绝新业务；Node 取消活动 Agent 后通过鉴权 ack 确认当前代，才恢复接收下一轮业务，文件锁和生命周期请求不受影响。关闭引擎不在 ArkUI 线程 join Node，不调用 `process.exit()`；由 Node bootstrap 处置真实 Cordis 根应用。每个 App 进程仅尝试一次内嵌 Node 启动，退出或超时需重启 App。没有迁入 TLS/auth bypass、假文件锁、FDSAN 全局关闭或假进度。工作台另提供独立于 Node 的 realpath/FD 目标解析、非递归 rmdir、原子 RENAME_NOREPLACE；不支持的系统调用直接失败。DSH 文件锁使用真实 `flock(LOCK_EX|LOCK_NB)`，不复制或关闭 Node 持有的 FD。

已通过：DevEco OHOS NDK 的 arm64-v8a 与 x86_64 独立 CMake 编译链接（含 Python ABI 分支）；24 项 C++ 状态机/JSON 检查（队列、取消、截止时间、晚到结果、限额、启动错误保留、ready 前仅允许管理请求、取消确认门及引擎继续复用等）；WSL Linux 上实际文件锁竞争/关闭释放、rename 不覆盖、rmdir 拒绝非空目录。另用生产 `agent_host.cpp` 的实际 socket 层通过 HTTP fixture：认证/协议拒绝、ready、正常回传、已领取取消、12 个业务请求饱和时保留 control 通道、取消确认门、客户端断开后的 SIGPIPE 防护、截止时间与非阻塞停止。该测试仅替换 Node 的 C ABI 入口，不执行 Node/DSH，测试库只生成于独立 test-runtime 目录。尚未通过：arm64 手机上内嵌引擎运行、完整原生 Node HTTP 链路及进程停机、HarmonyOS 真机文件系统调用和应用后台的系统调度。x86 当前明确报告 `unsupported_runtime_abi`，直至匹配的 OHOS Node 二进制与设备运行验证完成。

宿主后来改为同 LLVM19/Node26 头文件构建的 `libhdcnode_embed.so`，只向 DevEco 编译的 NAPI 模块暴露 C ABI。直接调用 `node::Start` 会执行 CLI 的 stdio/signal 初始化，并使 `uv_setup_args` 假定 argv 位于连续进程参数区，因此不再使用。shim 使用 `InitializeOncePerProcess` 的 `kNoStdioInitialization`、`kNoDefaultSignalHandling`、`kNoAdjustResourceLimits`、禁用环境 NODE_OPTIONS 等标志，独立创建/销毁 MultiIsolatePlatform、cppgc、V8 和 CommonEnvironmentSetup；Environment 不拥有进程 title/cwd/uid 或 inspector signal。`SetProcessExitHandler` 将依赖的 `process.exit()` 转为停止该 Node Environment；正常 ESM 主模块加载和 Worker 平台保留。TLS/OpenSSL 初始化与校验仍启用。已验证 arm64 shim 编译及双 ABI 宿主增量链接，最终 shim 链接和设备生命周期测试等待新 Node 库，不能提前声称进程级副作用已在设备验证清除。

shim 还设置 `kNoNativeAddons`，并让 Worker 继承该限制：Ark NAPI 与 Node NAPI 在同一进程具有同名符号，普通桌面 `.node` 扩展不能安全视为手机可用；手机能力经鉴权桥接，纯 JS 插件与真实 Worker 不受此项限制。配对 LLVM19 libc++ 加 API26 libc 的实际导出已覆盖 DevEco LLVM15 宿主模块全部相关 C++/CRT 导入（arm64 101 项、x86_64 78 项），但这仍是链接兼容检查，不代替运行验收。

另补充两项独立的嵌入边界：禁用 Node 默认信号初始化也会跳过其 SIGPIPE 忽略，因此 shim 在创建任何 Node/V8/libuv 线程前，仅为专用 Node 线程屏蔽 SIGPIPE，后代继承该 mask，退出时不恢复可能仍有 pending SIGPIPE 的 mask；不改应用全局信号处理。真实 Linux 线程测试验证默认全局处理仍保留、主线程不受影响、断管写返回 EPIPE。原生 HTTP 桥独立线程已使用 MSG_NOSIGNAL。其次，RTLD_LOCAL 本身不能防止 Node 的内部 uv/NAPI/OpenSSL 函数被 Ark 全局同名符号抢先解析：libnode 最终链接单独加入 `-Bsymbolic-functions`，保留普通数据/RTTI 的绑定语义。Linux 实际 dlopen 对照和两个 OHOS ABI 的 ELF fixture 均通过；完整 Node 产物还必须通过内部函数重定位检查，最后再做模拟器实际运行。这些是源码和链接机制审计发现的风险，不能写成已经复现的手机崩溃。

取消链另在 Windows 真 DSH + 原生状态机 fixture 端到端通过：取消已 claim 工具并关闭新业务入口，Node 取消 Agent 后 ack，随后下一轮可继续；记录 `shots/agent-cancel-LBTqjr`，观察到 117ms 且无重复设备动作。这是实际 DSH 协议证据，不等同于手机原生 HTTP/系统调度验收。

### 已下载旧库不是合格的新运行时

swai `prebuilt-deps-v1/libnode-ohos-arm64.tar.gz` 已按清单验证：归档 SHA256 `ea620b832425a2705d454f829535a378bec3d26c600a65413a35c79f2139724b`；提取 `libnode.so` 为 126,809,264 字节，SHA256 `3019bf5f9a279d98a87606fc13c53b0e797b6a50cf174f8a1243d880c71151a1`。该二进制与 [electerm 的 Node 24.2.0 发布](https://github.com/electerm/electerm-harmony/releases/tag/ohos-node-shared-v24.2.0) 对应；ELF 为 AArch64，SONAME `libnode.so.137`，依赖 `libc++_shared.so` 和 `libc.so`。

**Node 24.2.0 不满足固定 DSH 0.2.3-alpha.4 的 engines `^24.22.3 || >=26.13.1`。** 不能修改版本字符串、跳过功能检测或把能 dlopen 当作兼容证明。此库仅供构建/兼容诊断；实际分发的运行时必须通过版本、能力和手机闭环验收。

### 新版共享库与可复现构建路线

| 可核验来源 | 已发布能力 | 本项目处理 |
| --- | --- | --- |
| [fellow99/ohos-node-runtime](https://github.com/fellow99/ohos-node-runtime/tree/25ab2d1e1d96cd85e15b9d4945ea2a1047f3138f) | 26.13.0 / 24.22.1 arm64；`scripts/build-node-ohos.sh` 与 workflow 支持 arm64/x64、Ubuntu 24.04、OHOS LLVM19、`--shared`；Node26 禁用 Temporal | 已发布版本仍低于 DSH 要求，参考其配方构建真实 26.13.1；不直接替换为近似版本 |
| [lakutata/libnode](https://github.com/lakutata/libnode/tree/0cffd6ae23d5fa860a4cbae45d9db8718c99c88d) | 24.20.0 Harmony arm64/x64；Docker Linux/amd64 配方校验源码/工具链 hash，输出头文件/许可/manifest；x64 未声称模拟器运行通过 | 借鉴固定输入、ELF/SONAME 检查；不照搬低版本或把 build-only 当设备认证 |

两套配方为 MIT，若复制其实现需保留各自许可。Node、V8 和捆绑库另有 Node LICENSE 中的通知。Node26 的 Temporal 禁用必须写入能力清单；DSH 未测试的插件不能因主服务启动成功就宣称全部支持。

本机已验证 WSL2 Ubuntu 24.04.3、gcc13、Python3.12、make、curl 可用；分配约 7.6 GiB 内存和 2 GiB swap，按宿主内存余量保持 `-j1`。host 工具和 OHOS 目标都使用固定 LLVM19，host 链接本机 libstdc++/libatomic，目标链接配对的 OHOS libc++。工作目录固定 `shots/agent-node-build` 及其独立 ext4 工作盘，不替换系统 Node 或 DevEco SDK。Node26.13.1 官方源码已下载并验证 SHA256 `a7f6204ff63b6a2cd274d48903285abb86ed53a99070e532d4c2fd787457d9e6`。

为减少构建时间和宿主内存压力，ARM 已完成的 793 个 V8 host 对象保留 O3 编译命令与哈希；冻结计划仅对当时尚未产出的 1061 个 host 对象路径用 private 目标变量追加 O1，避免传播到依赖。后续因单线程工期，目标 V8 也采用独立冻结计划：已完成的 148 个 target O3 对象保留命令哈希，其余 1690 个 graph 路径仅追加 O1；源码、宏、ABI 与非 V8 目标不变。实际只构建共享库所需对象，部分 graph 路径并非当前依赖；最终清单记录实际完成数。不伪造或修改 `.d`/`.cmd`。x64 使用独立源码输出，V8 host 的 27 个生成 Makefile 使用 O1，V8 target 也从零使用记录在清单中的 O1；479 个已核验编译命令、源码/头文件和 ELF 的 host ICU 对象可复用，ARM snapshot/V8 target 对象不可混用。全部规则、对象计划及哈希进入 manifest，以便重建相同混合优化策略。目标 O1 可能降低解释器/原生 V8 运行速度；这一取舍用于先完成真实运行验收，不承诺与 O3 相同性能。

没有采用 `--v8-lite-mode` 或手动关闭 TurboFan：固定 Node26 的 GYP lite 配置不会像 GN 一样完整关闭优化编译器，只能减少约每端 96 个 Wasm 相关对象，同时改变部分默认设置；手动关闭 TurboFan 会影响 mksnapshot 生成 builtins 的必要路径。当前冻结 DSH 已在无服务端 WebAssembly 的 `--jitless` 环境通过主要宿主测试，fetch/SSH 已有保留 TLS 的非 Wasm 实现，但这并不能证明未经构建验证的新 GYP 配置可用，因此本轮维持双 ABI 相同功能配置。

2026-11-01 的 LLVM19 daily 包由官方 API 返回，但归档下载 403，文档 GitHub 镜像 404。已改用 [华为官方长期 LLVM19.1.7 镜像](https://mirrors.huaweicloud.com/harmonyos/compiler/clang/19.1.7-410fca/linux/)，归档 1,763,843,007 字节，官方 SHA256 `f26d97fb52375109a54ca9622c6e96670a2b98d5f2ca5408de5d9c489070255c`，校验和解压完成。工具链含双 ABI OHOS libc++19；配合现有只读 sysroot，`tools/build-agent-node.py` 的 Node26.13.1 arm64 configure 已通过并进入 `make -j1`。源码、工具链、SONAME patch、配置选项和产物 ELF 校验都记录在构建脚本/manifest 中。**新版库尚未构建成功，真机 Node26 与 x86 模拟器完整 DSH 都仍待验证。**

生产打包必须运行 `python tools/verify-agent-node.py --abi arm64-v8a`（模拟器使用 `--abi x86_64`），验证对应 `entry/libs/<abi>/agent-node-manifest.json`、配对 Node/libc++/embedding shim SHA、shim 源码 SHA、实际 ELF 架构/SONAME/共享依赖、shim C ABI 导出和二进制版本串。检查仍确认标准 Node 库保留其公共入口，但宿主不再调用 CLI `node::Start`。已实测旧 24.2.0 库被拒绝；缺清单也失败。该检查证明构建产物与记录一致，**不代替设备执行测试，也不是对手工伪造清单的签名证明**。新增库先在 dist 通过检查，再复制到 entry/libs 并最后写入清单，最后对实际打包路径重验。

## 源码索引

[R1]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/AgentWorkspace.ets
[R2]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/dsh/DshAgentManager.ets
[R3]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_host.cpp
[R4]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/pages/Index.ets#L4615
[R5]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/resources/rawfile/dsh_bridge/swai-tools.mjs
[R6]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/resources/rawfile/dsh_bridge/bridge-client.mjs
[R7]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/dsh/DshToolBridge.ets
[R8]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/dsh/DshClient.ets
[R9]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/AgentSession.ets
[R10]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/CMakeLists.txt
[R11]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_state.h
[R12]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/py_sandbox.cpp
[R13]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/tools/fetch_deps.mjs
[R14]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/tools/build_dsh_runtime.mjs
