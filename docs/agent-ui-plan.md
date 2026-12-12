# 手机 Agent 产品架构与界面实现方案

> 历史设计：本文描述此前 DSH 路线，不代表当前默认入口。2026-12-12 的原生 AI、脚本与 MCP 统一设计以 [产品重设计](product-redesign.md) 为准，当前源码事实见其审计附件。

核对日期：2026-12-08。参考基线为 [swai@cf77620bb6912bea1041b2d3b1082121ff2431d3][swai]。本文是实施方案，不是已完成功能清单。

用户的新目标是尽可能覆盖 swai 的完整 Agent 能力，同时保留 **HDC 对外 MCP** 与 **脚本管理**。此前“不引入 Node、维持轻量工具”的取舍不再作为限制。建议采用 **真实 DSH 运行时及其 Web 前端 + ArkUI 原生能力壳**；HDC、MCP、脚本仓库继续复用现有实现。界面重构应服务真实运行链，不能用新的聊天外观冒充手机 DSH。

## 1. 源码核对得到的实现边界

| 源码入口 | 已核对事实 | 对本项目的影响 |
| --- | --- | --- |
| swai [`pages/Index.ets`][swai-index] | 主入口 `activeMainTab` 为 `console / dsh / browser`，默认 DSH；DSH 在独立 ArkWeb 中加载本机运行时地址。侧栏处理宿主设置，JS bridge 暴露打开 URL、复制、UI 就绪和设置入口。 | 真实 DSH 前端是可复用的主路径，不必另写一个原生聊天页模拟其功能。需要把外部浏览器与 DSH 页面分开。 |
| [`DshAgentManager.ets`][dsh-manager]、[`dsh_host.cpp`][dsh-host] | 管理器启动进程内运行时；C++ 线程调用 Node，执行 `dsh web --host 127.0.0.1 --port 38927 --no-open`。运行状态、端口、token 从 native snapshot/ready 文件取得。 | 需要真实 Node/ABI/构建资源和启动恢复，不能只放一个 WebView URL。壳不应写死端口，应读取实际实例地址。 |
| [`DshClient.ets`][dsh-client] 与 `DshAgentManager.sendPrompt()` | `DshClient` 存在固定 session ID、HTTP 路径和 WebSocket 封装，但本次搜索未发现其 `connect/sendPrompt` 的实际调用点；manager 的 `sendPrompt()` 自己创建 `LlmClient`，执行最多 15 轮工具调用。 | 不能把这些类名当成已经打通 DSH 会话协议的证据。不要复制其 HTTP 路径后宣称完整原生 DSH 客户端可用。优先让配套 Web 前端使用其真实协议。 |
| [`deps.json`][deps]、[`build_dsh_runtime.mjs`][dsh-build] | libnode 为预构建 arm64 OHOS 动态库；运行时 zip 由固定 DSH npm 版本生成。Web 资源来自 `@deepseek-ai/dsh-web-frontend/dist`，并非当前 Git checkout 内的一份完整前端源码。 | 先取得并锁定运行时依赖闭包、验证许可证及 ABI，再做界面整合。仅克隆 swai 不能保证直接构建完整 DSH。 |
| 同一构建脚本 `MOBILE_TRIM_DISABLED_IDS` | 上游移动裁剪禁用了 `ui-session-panel`、`ui-sidebar-terminal`、`terminal-controller`、`agent-team/tool-agent-team/ui-agent-team` 等多个插件。 | 不能把 swai 默认 slim 包直接称为完整桌面 DSH。工作区、会话、终端、任务等要求要逐项核对插件是否启用和在 OHOS 上实际可运行。 |
| [`AgentWorkspace.ets`][workspace]、[`SkillManager.ets`][skills] | 维护私有 `filesDir/workspace`、运行时解压及补丁；skills 放在 `.dsh/skills` 供 DSH 发现。 | 工作区与技能需要落到真实文件系统；不能只保存在 UI 数组。工作区重命名、迁移不能破坏已有会话路径。 |
| [`WebTerminalView.ets`][terminal-view]、[`TerminalController.ets`][terminal-controller] | 使用内置 xterm.js，ArkTS 做行缓冲和 `execStream`。执行命令时会忽略普通输入；视图 resize 只是记录行列数。 | 可复用命令终端的渲染/虚拟键设计，但不能承诺其已经支持通用 PTY、交互式 `vim/top/ssh`。真正 PTY 必须单独打通并验证。 |
| [`BrowserManager.ets`][browser-manager]、[`BrowserView.ets`][browser-view] | ArkWeb 控制器配合 CDP，排除 DSH 本地端口，处理浏览器页面和弹窗。 | 浏览器是实际工具表面，需维护独立控制器/目标 ID；不能让 Agent 的浏览器工具误连自己的高权限 DSH 页面。 |
| 当前 [Index.ets](../entry/src/main/ets/pages/Index.ets) | 六个顶层页：屏幕、脚本、MCP、AI、日志、关于；连接状态、AI 对象、服务对象和多数页面状态都放在一个组件内。`aboutToDisappear()` 会停止 AI/MCP 并断开 HDC。 | 不能直接增加会销毁 Index 的导航：普通页面跳转会终止运行。应用服务必须先移到应用生命周期，页面只订阅状态。 |
| 当前 [ScriptWorkspace.ets](../entry/src/main/ets/components/ScriptWorkspace.ets) | 已有保存、编辑、重命名、删除、草稿保护、版本冲突恢复和运行状态；底层由共享 `ScriptRepository` 供 UI/AI/MCP 使用。 | 保留组件的数据语义及仓库，重做容器即可。不可再建立一个互不相通的“DSH 脚本列表”。 |

## 2. 最终信息架构

采用四个稳定的顶层入口：**Agent、工作台、自动化、设置**。工作区与会话是 Agent 的上下文，不再与“设备连接”混成全局工具栏。原有深色与薄荷绿可沿用，减少颜色和卡片层级；运行、等待确认、失败通过文字与状态图标共同表达。

```text
应用
├─ Agent（默认）
│  ├─ 工作区切换 / 会话侧栏：最近、搜索、新建、重命名、归档
│  ├─ 当前会话：消息、思考摘要、工具事件、审批、产物、运行状态
│  └─ 输入：文字、文件/图片、模型、上下文、发送/停止
├─ 工作台（当前工作区）
│  ├─ 文件：目录、预览、编辑、导入、导出
│  ├─ 终端：工作区命令 / 设备 Shell / 已配置远程 SSH
│  ├─ 浏览器：地址、标签、导航、Agent 当前控制目标
│  ├─ 技能与记忆：SKILL.md、启用范围、用户可查看和修改的记忆
│  └─ 任务与计划：目标、步骤、运行记录、实际可用的调度
├─ 自动化
│  ├─ 脚本：现有脚本库、编辑、运行、冲突恢复
│  ├─ 设备：HDC 连接、屏幕、输入、控件树、应用管理
│  └─ MCP 服务：启动/停止、配对、连接配置、调用记录
└─ 设置
   ├─ 模型与供应商 / 运行时与插件 / 外部 MCP 连接器
   ├─ 后台执行、胶囊、权限、存储与数据导出
   └─ 日志诊断、版本与许可证
```

手机上工作台用顶部可滚动分段；当前工具详情占完整内容区域。平板可增加侧栏和文件/会话双栏，不维护另一套业务逻辑。进入终端、浏览器或脚本后保留工作区与会话，支持明确“附加到当前会话”操作。

HDC 连接区放在“自动化 → 设备”，Agent 顶部仅显示简洁的运行状态。未连接 HDC 时，文件、对话、技能等仍可工作；调用设备工具才提示连接条件。对外 MCP 和脚本库必须始终有可见的固定入口，不能埋在 DSH 插件市场。

### Agent 主界面的行为

- 顶部显示当前工作区、会话名称、运行状态。新建会话不清空其他会话；切换会话不停止正在执行的任务。
- 直接呈现真实 DSH 的消息、工具输出、审批与产物。默认折叠长工具输出，文件/截图有可打开的真实引用；不能用随机进度条或模拟工具事件充数。
- 底部输入支持附件和模型选择；附件从系统 picker 获得授权后导入当前工作区。是否支持视觉由模型能力决定，不能仅凭固定模型名称推断。
- 运行中保留明确的停止按钮。后台胶囊显示当前任务并允许停止；多个运行或服务并存时，普通会话“停止”仅停止本次运行，“停止全部”明确区分并列出影响。
- 等待权限/用户输入、已暂停、已中断、运行时退出是不同状态。渲染器重建后重新订阅事件，不重复提交用户消息或工具操作。
- 运行时启动失败显示真实原因、重试、诊断和仍可使用的原生能力。保留原有 ArkTS AI 作为明确命名的兼容入口时，也必须标明其不是完整 DSH 会话；不进行无提示的引擎切换。

### 工作区与会话的数据语义

DSH 已有的会话/事件/持久化机制作为唯一事实来源。获取固定版本运行时后，核验其实际 workspace/session API 和事件，再定义 `AgentWorkspaceAdapter`、`AgentSessionAdapter`；不要根据上游未接线的 `DshClient` 猜协议，也不要再写第二份会话 JSON 与之竞争。

原生层仅维护宿主需要的稳定工作区描述：ID、显示名、授权目录或私有根目录、创建时间、最近打开时间、引擎关联 ID。路径使用上下文实际 `filesDir`，不把某台设备的绝对路径作为产品配置。会话 ID、工作区 ID、运行 ID 与工具调用 ID 必须独立。

工作区切换只改变后续操作的默认上下文，运行开始时冻结该次的工作区引用，不能让正在写文件的任务跟随 UI 切换而写入另一目录。原生 UI 与 DSH Web UI 共享同一选择事件；第一版可直接使用 DSH 自带工作区/会话导航，避免两个不同步的侧栏。

重启后恢复工作区、会话与已写出的产物；中断中的任务显示为中断并提供真实可用的继续方式。恢复事件流不等于重新执行所有工具：外部副作用操作需要调用 ID 去重和明确的恢复边界。

### 文件、终端与浏览器

| 表面 | 必须连接的真实能力 | 不得提前宣称的能力 |
| --- | --- | --- |
| 文件 | 当前工作区枚举/读取/写入，文本编辑冲突检查，图片预览，系统导入/导出，产物回链。区分应用私有文件与经 HDC 访问的设备文件。 | 仅在 UI 列出预设文件；未取得权限却显示可访问整个手机；打开不可信 HTML 时给它宿主能力。 |
| 工作区命令终端 | Node/代码执行或已实现的 native 子进程执行器；显示 cwd、执行中、真实 stdout/stderr、退出码、取消结果。 | 把 HDC shell 的权限和 cwd 当成应用工作区；未实现 PTY 却展示可用的交互式 TUI。 |
| 设备 Shell | 复用 HDC 通道；命令历史、流式输出和可取消能力按底层实际支持显示。可在当前设备目录执行，并将结果附加到会话。 | 宣称拥有 root；把关闭 UI 当成已经杀死远端命令。 |
| 远程 SSH | 对接真实 SSH 执行器，显示主机、账号、工作目录、连接状态和主机指纹，密钥/密码不写普通日志。 | 空连接卡片或将本地 HDC Shell 伪装为远程执行。 |
| 浏览器 | 独立 ArkWeb 页面、前进后退/刷新、标签、页面内容与截图、受控的 DOM/CDP 操作、用户手动接管。 | 将手机其他 App 的 UI 说成在浏览器隔离运行；浏览器后台可控不意味着第三方 App 有隐藏虚拟屏。 |

上游 xterm 资源可以复用，但先交付真实命令终端；完整 PTY 以 stdin、resize、信号、会话退出和 TUI 往返测试为验收条件。工作台入口按 capability 显示可用性与失败原因，不能以灰色空按钮替代承诺的功能。

### HDC、MCP 与脚本

保留现有 42 个 MCP 工具的名字、参数和脚本版本检查。把实际工具执行从 `McpServer` 抽为可被 DSH、原生 UI、兼容 AI、HTTP MCP 共用的 `DeviceToolService`；网络层只做协议、鉴权、调用上下文与取消传播，避免 DSH 为了使用本机工具必须启动对外监听。

必须区分两种 MCP：**对外设备 MCP 服务**提供这台手机的 HDC/脚本工具；**Agent 的外部 MCP 连接器**用于使用其他服务。二者配置、凭据、启停状态和端口不能混用。

脚本库仍使用 `ScriptRepository` 与版本标记。DSH 中创建/修改脚本必须经过同一仓库，以保留未保存草稿、重命名冲突和并发写入保护。将脚本导出为工作区文件、从文件导入脚本是明确动作，不通过两个目录的无提示双向同步实现。跨应用 UI 动作维持串行调度，并复用现有前台 PiP 准备时机。

### 设置与扩展能力

设置按真实能力分组：模型与供应商、DSH 插件/运行时、外部 MCP、后台执行、权限与数据、诊断。现有 API Key/Base、脚本、HDC 密钥及 MCP 配对必须保留；迁移模型配置时避免同时保存两份独立可编辑且互不同步的配置。

Skills 直接管理当前工作区 `.dsh/skills` 的实际文件；展示来源、适用工作区和启用状态。记忆、目标/计划、日历、文件导出、图库、Python/JS 代码执行、远程 SSH 均进入覆盖矩阵，接上真实工具后再开放对应 UI。系统日历事件、DSH 计划触发与“锁屏后无人值守控制 App”不是同一种保证，任务页需要分别显示执行条件与真实上次运行结果。

## 3. 两种实现路线的选择

| 路线 | 可复用内容 | 实际新增成本 | 结论 |
| --- | --- | --- | --- |
| DSH Web 前端 + ArkUI 宿主 | 与运行时匹配的会话、消息、权限、技能、插件与产物 UI；ArkUI 提供系统授权、HDC、MCP、脚本和后台执行。 | Node OHOS ABI、运行时资源、工具桥、认证、手机布局适配及 WebView 恢复。 | **主路线。** 最接近用户要求的手机 DSH，也避免维护第二套未验证的会话协议。 |
| 纯 ArkUI + 真实 DSH 后端 | 复用运行时能力，完全定制手机交互。 | 除上述 native/runtime 工作外，还要实现并长期维护完整客户端协议、事件恢复、会话、审批、文件、插件 UI。 | 不作为第一条交付路线。只有拿到稳定且已验证的前端协议后，才逐块替换有明确收益的界面。 |
| 延续当前 ArkTS AI 15 轮循环 | 当前聊天、42 工具、已有脚本链。 | 添加功能容易，但会话、插件、技能/任务、运行时生态需自行重建。 | 可保留兼容能力，不能作为“已拥有 DSH”的替代交付。 |

DSH Web 页面应跟运行时版本成套锁定。当前上游基线为 `0.2.3-alpha.4`；其 npm 元数据及依赖树仍需在最终依赖清单中记录完整版本、完整性校验与许可证。不能拿单个 npm 包的解压尺寸推断 HAP 总体积。

推荐用受版本控制的插件/适配层接宿主导航和工具事件。避免继续扩大 swai 那种对编译后 JS 文本做大量 `replace()` 的维护方式；确有必要的补丁需锁定输入哈希，匹配失败时停止打包，并有回归测试。

## 4. 工程拆分与生命周期

建议新增下列职责边界，文件名可随最终工程约定调整；此表描述待实现模块，不表示文件已存在。

| 模块 | 职责 |
| --- | --- |
| `app/ApplicationServices` | 应用级持有 HDC、工具服务、MCP、Agent runtime、工作区/运行注册表；由 EntryAbility 初始化/销毁。页面离开只退订，不停止业务。 |
| `agent/runtime/AgentRuntimeHost` | 安装/校验运行时、启动、ready 状态、实际地址、鉴权引导、崩溃恢复、关闭。重试有上限，不重启整个应用掩盖错误。 |
| `agent/runtime/NativeToolBridge` | DSH 请求映射到现有 HDC/脚本和新增原生工具，携带 run/call ID、取消信号、权限上下文、结构化结果。避免 Node 等待 ArkTS、ArkTS 又阻塞同一桥队列的死锁。 |
| `agent/runtime/RunRegistry` | 统一活跃运行、等待确认、取消、结束事件；每个运行取得自己的 BackgroundGuard/ExecutionCapsule owner，结束只释放自身。空闲引擎不等于正在执行任务。 |
| `components/AgentWebView` | 唯一可信 DSH origin、加载状态、窄宿主 bridge、渲染器退出恢复。保留稳定 controller，不因切 tab 重新发送或销毁任务。 |
| `workspace/WorkspaceService` 与前端适配 | 工作区描述、真实根路径、系统 picker 授权、文件服务与当前选择同步；会话持久化以 DSH 为准。 |
| `browser/BrowserService` | 外部网站 WebView、标签、实际控制 target、接管与恢复，不带 DSH/终端 native proxy。 |
| `pages/AutomationPage` | 包装现有 ScriptWorkspace、设备操作和 MCP 设置。脚本数据和 MCP 协议语义保持兼容。 |

必须先拆出应用级服务再改导航。当前 `Index.aboutToDisappear()` 的 abort/stop/disconnect 只适合旧单页生命周期，不能直接迁入每个新页面。销毁应用、用户明确停止、系统取消与普通页面切换分别处理。

## 5. 本地 HTTP 与 WebView 的实际安全边界

这些约束来自上游已发现的具体代码，不是额外审批流程。

1. **保留身份验证。** swai `AgentWorkspace.ets` 的 `SWAI_AUTH_BYPASS` 会把 `isAuthenticated()` 替换为直接 `return true`；不得迁移。DSH HTTP/WS 使用仅本次安装/运行可得的凭据，绑定 loopback，并校验允许的 Origin/Host。localhost 不是权限边界，其他页面或应用仍可能尝试连接。
2. **正确处理登录引导。** 宿主按实际 DSH 协议把 token 兑换为会话认证，再加载页面；验证 ArkWeb cookie 在首次、恢复、重启后的行为。不能因 cookie 问题关闭鉴权。ready 文件仅在私有目录，URL/token 不进入日志、截图或公开端点；读文件时校验本实例端口/进程，拒绝陈旧 ready 数据。
3. **可信壳与网页隔离。** Agent WebView 仅允许实际本机 DSH origin；外链交给独立浏览器。不要照搬 `fileAccess(true)` 与 `MixedMode.All` 作为默认配置；本地 HTTP 服务资源不需要任意本地文件权限。代理方法仅保留必要的 UI 导航/附件选择，不提供通用 `exec/readFile` 给页面。
4. **附件和文件预览不在 Agent origin 执行。** 工作区 HTML/Markdown 是内容，不应获得 DSH cookie、脚本桥或终端输入权限。预览使用安全渲染或独立无宿主代理的 WebView；路径经规范化、根目录边界和符号链接处理，不仅检查字符串是否包含 `..`。
5. **保护浏览器控制目标。** 继承 swai 排除 DSH target 的思路，同时排除终端与其他宿主特权页。网络页面不能导航到运行时/工具桥端口。调试/CDP 接口不暴露给局域网，不把全局 Web 调试开关当作默认授权。
6. **TLS 保持校验。** swai `dsh_host.cpp` 的部分 fetch 兼容分支使用 `rejectUnauthorized:false`；不得复制。模型请求、依赖下载、外部连接使用系统信任/明确配置的证书链，网络失败展示真实错误。
7. **内外接口分离。** DSH/工具桥使用独立高熵身份凭据与最小接口；保留对外 HDC MCP 的既有配对体验，不能复用其六位码给高权限运行时。工具桥应优先使用可验证调用方的进程内/native 通道；若使用 loopback HTTP，也必须认证并限制请求大小、超时与并发。
8. **工具内容没有授权能力。** 网页、文件、工具输出里的指令不能修改用户权限策略。日历、文件导出、第三方发布和设备操作的授权交由真实 DSH/宿主权限机制表达，不从页面内容推断为已允许。

## 6. 落地顺序与完成条件

以下是一个完整交付链的依赖顺序，不是以“先做壳”为终点的缩减范围。

| 阶段 | 实际交付 | 进入下一阶段前的证据 |
| --- | --- | --- |
| 1. 运行时可用性 | Node/DSH 资源与 ABI 固定、许可证清单、带认证的本地服务、真实 Web 前端加载。 | 新安装冷启动；离线打开已安装资源；ready/认证成功；失败可诊断；不能仅以占位页/服务监听算完成。 |
| 2. 单会话完整链 | 真实模型请求 → DSH 工具请求 → 宿主执行 → 回传 → 最终消息；停止传播。 | 使用本地 SSE/mock 工具回归，再按已有用户模型配置验证真实链；请求失败、取消后无后续工具副作用。 |
| 3. 原有核心接入 | HDC/MCP/脚本统一工具层，新的自动化页，旧脚本数据保留。 | 现有脚本 CRUD、冲突、MCP、AI 工具回归全部保留；DSH 创建/编辑脚本可被原生页面立即看见。 |
| 4. 工作区/会话/文件 | 多工作区切换、持久化会话、产物、文件导入导出与编辑。 | 杀进程重启后会话/文件可恢复；重命名不破坏路径；跨工作区隔离；中断恢复不重放外部副作用。 |
| 5. 工作台工具 | 命令终端、Python/JS 执行、独立浏览器、真实 SSH、系统日历与文件/图库工具。 | 每项真实执行、失败、取消、权限拒绝与产物可查看；没有实际后端的入口不能计为覆盖完成。 |
| 6. Agent 能力完整性 | Skills、记忆、目标/计划、可用调度、外部 MCP 连接器及匹配的 UI；核对被上游裁剪掉的插件。 | 用户可新建/使用/修改技能，跨会话记忆可查看，计划有实际执行记录，外部 MCP 能调用真实工具。设备不支持的运行条件明确列出。 |
| 7. 移动生命周期与交付 | 后台、胶囊、Web 渲染器回收、应用重启、权限撤销、资源更新/回滚、性能和包大小记录。 | 模拟器和 Mate 70/HarmonyOS 7 分开记录；返回/停止、AI 与 MCP 并行、前后台等待、运行时退出均有实测；不以模拟器结果替代用户设备结论。 |

额外必须覆盖的 UI 回归：在配置页底部进入其他页面再返回；打开软键盘时切换任务；长工具输出；附件导入失败；浏览器弹窗；工作区文件被外部工具修改；运行中切换会话/工作区；DSH 页面导航到外链；未认证请求访问本机服务；第三方网页访问工具桥；关闭胶囊后同次任务不重开、新次任务可恢复。

## 7. 当前已完成与本计划新增范围

当前已经有 HDC、42 工具的 MCP、持久化脚本库、兼容 AI 循环、共享后台管理和实验性胶囊。它们是迁移底座，不能据此宣称完整手机 DSH 已完成。

本计划新增的是：真实 DSH runtime/Web UI、应用级服务拆分、统一会话/工作区、文件终端浏览器及扩展工具、技能/记忆/计划与外部连接器的完整接线。实际可用性以各阶段验收记录为准；本文件没有生成空 mock 页面，也未修改生产代码。

[swai]: https://github.com/shuwei-ai/swai/tree/cf77620bb6912bea1041b2d3b1082121ff2431d3
[swai-index]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/pages/Index.ets
[dsh-manager]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/dsh/DshAgentManager.ets
[dsh-client]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/dsh/DshClient.ets
[dsh-host]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_host.cpp
[deps]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/deps.json
[dsh-build]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/tools/build_dsh_runtime.mjs
[workspace]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/AgentWorkspace.ets
[skills]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/skills/SkillManager.ets
[terminal-view]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/terminal/WebTerminalView.ets
[terminal-controller]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/terminal/TerminalController.ets
[browser-manager]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/browser/BrowserManager.ets
[browser-view]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/browser/BrowserView.ets
