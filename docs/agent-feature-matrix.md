# Swai 手机 Agent 功能与 HdcCtl 迁移矩阵

> 历史对比：本文工具数量与 DSH 迁移目标对应当时阶段。当前源码审计为 46 项 MCP 工具；默认入口及后续统一方案见 [2026-12-12 重设计](product-redesign.md)。

审计日期：2026-12-08。上游源码：`shots/reference-swai`，固定提交 `cf77620bb6912bea1041b2d3b1082121ff2431d3`。本次依据源文件、调用点、界面路由、构建依赖和上游测试文件核对，未把 README 宣传或单元测试等同于 Mate70 实机验证。

目标是保留 HdcCtl 的 HDC、脚本库与独立 MCP 服务，同时引入真正运行在手机上的 DSH Web + Node 引擎，并逐步覆盖 Swai 的手机能力。下表记录迁移前的差异与设计依据；当前实现和实际验证结果见 [实现状态](agent-implementation-status.md)。迁移前 42 个 MCP 工具已新增 `screen_ocr`，当前为 43 个，不将设计提议自动计作已交付能力。

## 1. 最重要的结论

1. **Swai 当前主界面是 DSH Web + 内嵌 Node。** `Index.build()` 只有 `console`、`dsh`、`browser` 三个主分支。`DshAgentManager.runAutonomousTurn` 中的 ArkTS 15 轮 `LlmClient` 循环是另一套路径，不能用它替代完整 DSH。
2. **可以直接复用 HdcCtl 全部 42 个工具实现。** 通过 DSH 插件注册工具定义，再经 Native claim/finish 桥调用现有 `McpServer.callToolPublic`；不需要用户启动对外 MCP HTTP 服务，也不需要复制脚本存储逻辑。
3. **上游“有源码”不等于“当前界面可访问”。** 原生 `buildAgentTab()`、记忆面板、技能面板保留在源码，但主 `build()` 没有调用该 Builder；`WebTerminalView` / xterm 也没有被当前 `Index` 引入。它们是可复用实现，不应计作现成的主路径功能。
4. **DSH、CPython、SSH 有不同依赖。** Node 需要额外下载 arm64 `libnode.so` 和构建 DSH runtime ZIP；CPython/SSH 等静态库在引用仓库中主要只有 arm64。ArkTS 日历、公共文件、工作区和浏览器可独立实现，不必等待全部原生运行时迁移。
5. **迁移前必须修正桥接取消与载荷限制。** 上游 C ABI 输出缓冲区为 65,536 字节；截图和最大长度中文脚本不能直接放进去。上游取消只处理尚未 claim 的请求，已开始的执行不会被取消。

主要证据：[当前界面路由](../shots/reference-swai/entry/src/main/ets/pages/Index.ets)、[DSH 引擎启动与备用循环](../shots/reference-swai/entry/src/main/ets/agent/dsh/DshAgentManager.ets)、[桥接状态机](../shots/reference-swai/entry/src/main/cpp/dsh_state.h)、[本项目工具入口](../entry/src/main/ets/hdc/McpServer.ets)。

## 2. 状态和依赖标记

| 标记 | 含义 |
| --- | --- |
| 接通 | 找到实现、调用链和当前入口；仍需迁移后的编译/实机验收 |
| 有实现，入口缺失 | 有真实实现，但当前主界面或 DSH 插件没有暴露 |
| 运行时提供 | 主要由外部 DSH npm runtime 提供，需安装指定版本后核验，不能仅看 Swai ArkTS 源码确认完整行为 |
| 声明/边界 | 注释、描述、已有配置并不支持无条件承诺该能力 |
| A | 普通 ArkTS / 系统公开 Kit；可能需要用户授权 |
| H | 已授权无线调试 HDC shell，通常为 uid 2000；不是 root，也不能读任意应用私有数据 |
| N | 手机端 Node / DSH runtime |
| C | C++ / NAPI 和对应 ABI 原生库 |
| W | ArkWeb WebView / CDP |
| E | 外部服务、账号、SSH 主机或模型 API |

## 3. 功能总矩阵

| 功能 | Swai 实际实现与当前入口 | 状态 / 依赖 | HdcCtl 差异与独立迁移单元 |
| --- | --- | --- | --- |
| 完整手机 DSH | `dsh_host.cpp` 加载 libnode；`AgentWorkspace.ensureDshRuntime` 解压/补丁；`Index` 主视图嵌入 DSH Web；设置入口注入 Web header | 接通，但依赖包未包含在本次干净引用目录；N+C+W | 新增 DSH 引擎页、引擎生命周期、Web 鉴权与移动端适配；保留现有 AI 页，不能仅改名称冒充 DSH |
| DSH 聊天/历史/模型/插件设置 | 真实 Web UI 来自 `@deepseek-ai/dsh@0.2.3-alpha.4`，Swai 载入该界面并提供原生设置/文件打开桥 | 运行时提供；N+W+E | 使用实际 runtime；验收聊天保存、切换、模型配置、工具展示，而非靠当前内存 AI 历史替代 |
| DSH 多 Agent/终端/会话面板 | 宿主 patch 显式禁用 `agent-team`、`tool-agent-team`、`ui-agent-team`、`terminal-controller`、`ui-sidebar-terminal`、`ui-session-panel` 等 | 声明/边界；当前 Swai 不能算完整开放 | 用户要求完整手机 Agent，应逐项恢复兼容功能；恢复插件并不自动获得 PTY / 子进程支持 |
| HDC 调试发现与连接 | `BridgeController`、`HdcDebugState`、`DeveloperDebugGuide`、C++ `device_session/discovery`；侧栏调试引导、console 手动连接/自动发现 | 接通；H+C | HdcCtl 已有纯 ArkTS HDC、连接/扫描、鉴权与状态；优先保留，补调试引导及细化错误，而非替换底座 |
| 手机 shell | `BashTool` → `BridgeController.exec/execStream`；console 文本输入、停止、流式日志、全屏显示 | 接通；H | 复用 HdcCtl `HdcClient.shell`；补流式输出/取消适配，不依赖新的 root 能力 |
| 42 工具对外 MCP | Swai 的 Native tool bridge 不是 HdcCtl Streamable HTTP MCP 服务 | HdcCtl 已具备 | 原样保留现有服务、配对码、客户端配置、health、脚本工具；与 DSH 内部工具桥并行 |
| 设备 UI 自动化 | `UiTool`：树、缓存 `@ref`、文本/id/type 匹配、点击、中文输入、滑动、返回/主页、启动应用/分身选择、本地等待、批量序列；DSH 插件 `ui` | 接通；H+A | HdcCtl 已有截图/树/坐标操作/文本点击/等待等；增量迁移 `UiLayoutParser`、树质量、引用缓存、sequence、动作后反馈，底层命令仍复用 HDC |
| 原生 OCR | `PhoneOcr` 使用 CoreVision `textRecognition.recognizeText`，截图从设备文件读取，支持 ROI/坐标映射；`ui(action="ocr")` | 接通；A+H；设备需支持 CoreVision | 独立 OCR 服务 + MCP/DSH 新工具；不能仅加入 schema 就声称文字识别已可用 |
| 屏幕视觉工具 | DSH `capture_screen` 经 shell 截图、Node 读文件、`attachments.saveImage`；按当前模型是否接受 image 决定附件 | 接通；H+N，视觉需相应模型 | HdcCtl `screenshot` 已返回 JPEG base64；复用截屏实现，补 DSH 附件转换和共享文件传输 |
| 工作区文件 | `AgentWorkspace` 管理 `context.filesDir/workspace`、`.tmp`、路径映射、原生读写/编辑/列举/删除；read/write/edit 工具支持沙箱原生路径和 shell 外部路径 | 接通；A，外部系统路径需 H | 新增稳定本机工作区；与已有脚本库分开，脚本执行与版本冲突仍由 ScriptRepository 负责 |
| 文件搜索 | Node `swai-fs-search.mjs` 替代缺失的 grep/glob 子进程工具，`AgentWorkspace` 对 DSH runtime 做对应替换 | 接通依赖补丁；N | 优先把搜索做明确插件/服务，避免无版本检查的字符串替换运行时 |
| 文件浏览与编辑 | 原生 `swai_open_file` → AppStorage → Index 文件查看/编辑 overlay；来自 DSH 设置“打开配置文件”/desktop opener | 接通的是指定文本文件查看/编辑；完整工作区树由 DSH runtime 决定 | 增加原生工作区列表/面包屑/编辑入口，或核验 DSH 原生资源面板；Swai 并无已确认独立原生通用文件浏览页 |
| 系统文件/图库互通 | `PublicFileTool`，DSH `hmos_service(service="files")`；DocumentViewPicker / photoAccessHelper | 接通；A，选择器/用户授权 | 可独立移植，不必 HDC；见文件服务动作清单 |
| 日历与日程 | `CalendarTool`，DSH `hmos_service(service="calendar")`，配套 `hmos-calendar` 技能 | 接通；A，READ/WRITE_CALENDAR 授权 | 高收益独立服务；已有日历测试后端可用于移植回归，真机需授权验收 |
| 技能文件系统 | `SkillManager` 将 8 个内置技能和自定义技能写入 `workspace/.dsh/skills/<name>/SKILL.md`；DSH 文件技能插件负责发现 | 接通到磁盘；A+N | 保留 DSH 原生技能格式；提供原生列表/查看/编辑/删除/导入导出入口，内置与用户技能分开 |
| 技能管理面板 | `buildSkillsPanel` 有新建、列表、查看/删除；但只被未挂载的 `buildAgentTab` 调用 | 有实现，入口缺失；A | 应独立挂到新 Agent 工作区/设置入口，不能拷贝 Builder 后宣称已接通 |
| 从操作轨迹生成技能 | DSH `ui_skill_save`：`inspect_trace` / `save`、60 条脱敏轨迹、5 段式技能验证、写入 DSH skills | 接通；N；轨迹来自 DSH `ui` | 可移植；将 HdcCtl 工具调用也接入统一轨迹，敏感输入不记录原文 |
| 长期记忆 CRUD | `MemoryStore` preferences、`RememberTool`；分类、置信度、触发模式、命中次数、增删/重置 | 实现真实；当前 DSH 15 工具插件不含 remember；A | 显式补 DSH memory 工具、读取/注入和用户管理 UI；不能只保存文件不让 Agent 读取 |
| 自动经验反思 | `LessonReflector` 按工具错误/命令匹配更新经验；`ContextTracker` 生成记忆/技能/目标预算文本 | 有实现；未找到当前 Web DSH 主循环接入这些 ArkTS 反思的调用链 | 先作为可关闭的结果后处理插件，验证实际触发；不是系统级持续自学习 |
| 目标/计划管理 | `GoalManager`、`GoalTool`、`goals/active_goal.json`，旧 Agent `/goal` 入口/计划卡片 | 有实现，当前 DSH 插件未注册 goal；A | 映射 DSH 原生计划/任务能力或补独立 goal 插件；不同时维护两套互相不可见状态 |
| Python 3.13 | `RunCodeTool` → `runPythonNative` → `py_sandbox.cpp`，CPython3.13 静态库、python313.zip、pip/PIL/hdc 兼容模块、swai_ui Python SDK | 接通源码；C，当前库主要 arm64；设备操作仍需 H | 可作为第二阶段原生模块；不要把名称中的“sandbox/offline”当强隔离或禁网保证 |
| JavaScript 执行 | `RunJsTool` / `offline_code(language="javascript")` → `js_sandbox.cpp` / JSVM | 接通源码；C+系统 libjsvm | 可独立与 CPython解耦；Node存在不代表JSVM实现自动可用 |
| UI Python SDK | `python_sdk/swai_ui`：定位、等待、断言、清弹窗、批量流程与技能执行；通过本地桥复用 ui；可选 Jev 语义/视觉辅助 | 接通源码；C+Python+H，Jev还需E | Python进程/执行需能回调 ArkTS桥；不能把全体工具串行，避免脚本等待自己的 UI 子调用死锁 |
| 远程 SSH / HiSH | `RemoteBashTool` → `sshExecNative` → `ssh_client/ssh_protocol.cpp`；侧栏 SSH sheet、测试连接、HiSH 127.0.0.1:2222 预填 | 接通；C+E；不代表安装了 HiSH/Linux | 可独立移植 SSH 模块和配置 UI；支持密码与特定 PEM 私钥，详见限制 |
| xterm增强终端 | `WebTerminalView` + `TerminalController` + rawfile/term xterm、虚拟键、行编辑/历史；执行仍是 execStream 命令 | 有实现，当前主界面未引用；H+W | 独立挂载后可增加体验；这不是已实现的通用交互 PTY / vim / ssh 会话支持 |
| 内置浏览器 | `BrowserHomeView` 收藏/最近访问/搜索；`BrowserFloatingPip` 可拖动浮层；`BrowserView` / `BrowserManager` / CDP；侧栏可达 | 接通；W，CDP发现/映射可能依赖H | 新增真正独立的浏览器 target；保留DSH WebView隔离，避免导航覆盖聊天界面 |
| 浏览器 Agent 工具 | `browser_navigate/snapshot/click/type/evaluate/extract_text`；Node `cdp-driver.mjs` | 接通；N+W | 可迁移六工具及 ArkWeb 宿主，必须修正 target 动态隔离 |
| Jev/System One | `swai-jev.mjs` 注册 `jev_decide`，配置默认 enabled=false；本地代理辅助 `browser_act`/Python UI微循环 | 有实现，需配置外部API Key/模型；N+E | 可选插件，缺配置时明确降级；不是离线模型或手机内置AI算力 |
| 微信公众号排版/草稿 | `wechat-formatter.mjs`、`wechat-poster.mjs`，DSH `wechat_render_article` / `wechat_post_draft`；8主题、标题作者摘要、浏览器草稿保存 | 接通源码；N+W+E+已登录账号 | 可作独立技能包；实际草稿/发布行为需要真实站点登录及确认，不能按描述把草稿保存当正式发布 |
| 网络请求 | ArkTS `FetchTool` 原生HTTP，Node本身fetch；支持headers/body/timeout | 接通原生工具；A或N | 新增服务调用或DSH插件；缺curl/wget可走此路。PATCH实现是POST+override，不等同所有服务接受原生PATCH |
| 第三方应用Shell桥 | `ShellBridgeService` AppServiceExtension、AIDL/RPC、Shizuku风格客户端、GrantStore/PermissionGate | 有实现；H+A；应用服务能力/签名需验证 | 独立可选，不能替代MCP。需重做调用者身份校验，不复制信任自报包名的兼容路径 |
| 调试/更新/关于 | DeveloperDebugGuide、AppUpdateManager、AboutPage、UpdateSheet；侧栏入口 | 接通；A+网络 | 调试引导优先；更新源必须换HdcCtl自己的Release、签名与包信息，不沿用Swai下载地址 |
| 后台与执行状态 | 原定位/数据传输/taskKeeping、短时任务、ThinkingCapsule/PiP/live view | 接通但受系统限制；A | 已迁移为 BackgroundGuard + ExecutionCapsule，多owner/真实取消状态；不迁移假98/99下载循环，也不承诺隐藏执行任意App界面 |

## 4. 可核验的工具清单

### 4.1 HdcCtl 当前 42 个工具：保留并接入 DSH

| 分组 | 工具 |
| --- | --- |
| 设备/系统（8） | `device_info`, `shell`, `hilog`, `get_param`, `list_processes`, `wake_up`, `lock_screen`, `screen_timeout` |
| UI/输入（14） | `screenshot`, `get_ui_tree`, `tap`, `long_press`, `double_tap`, `swipe`, `drag`, `fling`, `press_key`, `input_text`, `tap_text`, `wait_for_text`, `clipboard_set`, `clipboard_get` |
| 应用（8） | `list_apps`, `app_info`, `launch_app`, `stop_app`, `current_app`, `clear_app_data`, `install_app`, `uninstall_app` |
| 设备文件（5） | `list_dir`, `read_file`, `write_file`, `delete_file`, `file_stat` |
| 本地脚本库（5） | `list_scripts`, `get_script`, `create_script`, `update_script`, `delete_script` |
| 执行（2） | `run_script`, `wait` |

定义单一来源：[`McpServer.toolsJsonForLlm()`](../entry/src/main/ets/hdc/McpServer.ets)。执行入口：`callToolPublic(name, args: JsonVal | null, stopFlag)`。结果类型 `ToolOut` 为 `text`, `imageB64`, `isError`。脚本库分支在 `ensureHdc()` 之前执行，不需要无线调试连接；新增桥不能把所有工具统一卡在 HDC 连接检查后。

### 4.2 Swai DSH 插件直接注册的 15 个工具

`ui`, `offline_code`, `remote_bash`, `capture_screen`, `browser_navigate`, `browser_snapshot`, `browser_click`, `browser_type`, `browser_evaluate`, `browser_extract_text`, `browser_act`, `wechat_render_article`, `wechat_post_draft`, `ui_skill_save`, `hmos_service`。

另外 `swai-jev.mjs` 注册 `jev_decide`。`bash/read/write/edit/glob/grep` 并不在上述 15 项注册里：由 DSH 自身插件和 Swai runtime适配提供。`hmos_service` 暴露 `calendar`、`files` 两个服务；`swai_capsule_event`、`swai_open_file`、`dsh_image_op` 是内部桥接操作。

### 4.3 ArkTS ToolRegistry 的 15 项定义

`bash`, `read`, `write`, `edit`, `ui`, `run_code`, `run_js`, `remote_bash`, `browser`, `fetch`, `inspect_image`, `remember`, `goal`, `calendar`, `files`。执行器额外接受 `offline_code` 作为 `run_code` 的别名。

这份注册表和 DSH plugin 注册表不相同。`DshToolBridge` 调用 `ToolRegistry.executeRaw`，而非普通 `execute`；因此普通 `ToolPipeline` 的包装/截断流程也不是当前 DSH 工具路径的保证。

### 4.4 日历和系统文件服务动作

| 服务 | 已找到 switch 分支的动作 |
| --- | --- |
| calendar（10） | `list_calendars`, `create_calendar`, `update_calendar_config`, `delete_calendar`, `query_events`, `add_event`, `add_events`, `update_event`, `delete_event`, `edit_event_ui` |
| files（11） | `get_public_dir`, `ensure_public_dir`, `write_text`, `read_text`, `write_binary`, `export_file`, `list_files`, `delete_file`, `save_to_gallery`, `save_as`, `pick_files` |

`CalendarTool` 还实现重复日程/例外、时间范围查询、批量写入及事件定位逻辑。`PublicFileTool` 使用真实系统选择器与媒体库授权；它不能无提示读写整个手机磁盘。

### 4.5 内置技能（8）

`openharmony-diag`, `hmos-app-control`, `hmos-network-helper`, `hmos-ui-automation`, `wechat-ui-automation`, `baoyu-post-to-wechat`, `hmos-calendar`, `hmos-files`。

正文由 `SkillManager.ensureDefaultSkills` 内嵌生成，并非 rawfile 下已有八个独立 SKILL.md。`ui_skill_save` 的标准正文为“入口 / 步骤 / 容易出错的地方 / 怎样算办成 / 什么时候停下交给用户”。移植内置技能时应改成当前工具名称，不保留不可用的 `ui` / `bash` 调用示例。

## 5. DSH 工具注入的真实契约

### 5.1 插件侧：Cordis apply 与 defineTool

参考 [`swai-tools.mjs`](../shots/reference-swai/entry/src/main/resources/rawfile/dsh_bridge/swai-tools.mjs) 的实际形状：

```js
import { defineTool } from '@deepseek-ai/dsh-tools';
export const name = 'hdcctl-mobile-tools';
export const inject = ['tools', 'systemPrompt'];

export function apply(ctx) {
  ctx.tools.register(defineTool({
    name: 'hdc_get_script',
    description: '读取 HdcCtl 已保存脚本及 updated_at。',
    parameters: {
      id: { type: 'string', description: '脚本 id', required: true }
    },
    output: {
      schema: {
        type: 'object', additionalProperties: false,
        properties: { text: { type: 'string', required: true } }
      },
      render: (_args, value) => [{ type: 'text', text: value.text }]
    },
    async execute(args, exec) {
      // 通过宿主桥调用；exec.signal 必须贯穿取消路径。
      return callHdcCtl('get_script', args, exec?.signal);
    }
  }));
}
```

这段展示契约；落地插件见 [hdcctl-tools.mjs](../entry/src/main/resources/rawfile/agent_bridge/hdcctl-tools.mjs)。上游使用的 `parameters` 是字段映射，各字段用 `required: true`，不是直接放完整 OpenAI JSON Schema。适配器把 `toolsJsonForLlm()` 的对象级 `required: string[]` 映射为属性 required，保留 enum/type/description/array/items/嵌套限制。DSH 工具统一 `hdc_` 前缀，映射回原 MCP 名称，避免 DSH 自有 `read/write/edit/shell` 与语义混淆；MCP 对外名称不变。真实 DSH 0.2.3-alpha.4 的 defineTool 已在本地测试注册全部 42 项并核对原始参数定义。

插件通过 Cordis patch 的 `insert` 加载，真实上游宿主写入 `$DSH_HOME/cordis.patch.yml`。系统提示词可用 `ctx.systemPrompt.section({ name, order, text: () => ... })` 注入手机能力说明，说明只有检测到的可用能力。

**工具定义在引擎启动前输出到共享沙箱。** `AgentToolBridge.init(ctx, mcp)` 从现有 McpServer 实例生成 `filesDir/agent/bridge/mcp-tools.json`，插件通过 `HDCCTL_TOOL_MANIFEST`，或 `HDCCTL_AGENT_ROOT + /bridge/mcp-tools.json` 同步读取并注册。不要在 `apply()` 期间 await Native bridge 获取工具清单：上游状态机要求 phase=running 才接 dispatch，而 ArkTS claim 循环在引擎 ready 后才启动，启动中拉取会互等或失败。

### 5.2 运输层：Node → Native → ArkTS

上游 Node 客户端 [`bridge-client.mjs`](../shots/reference-swai/entry/src/main/resources/rawfile/dsh_bridge/bridge-client.mjs)：

```text
dispatchSwaiTool(tool, args, timeoutMs, { signal })
    -> process._linkedBinding('swai_bridge' / 'piha_bridge')
       dispatch(requestId, tool, JSON.stringify(args), deadlineMs)
       poll(requestId) / cancel(requestId)
    -> 无 linked binding 时 POST 127.0.0.1:38081/v1/tool/execute
       {requestId, tool, args, deadlineMs}
       取消 POST /v1/tool/cancel {requestId}
    <- {ok, output, error?, exitCode?}
```

ArkTS 当前契约：

```ts
interface DshToolClaimResult {
  requestId: string;
  tool: string;
  argsJson: string;
  deadlineMs: number;
}
interface DshToolFinishInput {
  requestId: string;
  success: boolean;
  output: string;
  error: string;
  exitCode: number;
}
// 上游已有：
dshHostClaimNative(waitMs): Promise<DshToolClaimResult | null>;
dshHostFinishNative(result): boolean;
```

已采用适配路由：`claim.tool = 'hdcctl_mcp'`，`argsJson = {"name":"get_script","arguments":{"id":"..."}}`。统一检查工具名白名单、arguments 必须对象、deadline、引擎 epoch，再转为现有 `JsonParser` 的 `JsonVal`，调用 `mcp.callToolPublic(...)`。保留现有配置/连接回调与 ScriptRepository 实例。新客户端仅使用 Native 分配的 loopback 随机端口及随机 Bearer token（`HDCCTL_TOOL_BRIDGE_PORT` / `HDCCTL_TOOL_BRIDGE_TOKEN`）；没有默认匿名端口或认证绕过。

### 5.3 必须补齐的图片、长结果与取消契约

| 问题 | 源码证据 | 迁移要求 |
| --- | --- | --- |
| C ABI 输出仅 64 KiB | `DshBridgeOutputV1.data[65536]` | 不能把图片 base64 / 长中文 get_script JSON 直接透传；超限结果写共享沙箱文件，桥输出小 envelope；Node完整读取后再交 DSH，不能截断脚本正文 |
| 图片需 DSH attachment | `capture_screen` 调用 `ctx.get('attachments').saveImage({data, mediaType, name})` 并 render image attachment | ArkTS把JPEG写任务专用 `.tmp` 文件；Node读取字节并saveImage；文本模型提供路径/树/OCR，不发送假 image 输入 |
| 用户停止后已 claim 调用继续 | `CancelToolFromNode` 只找 `pending_requests_`，claim后pop；无inflight/cancelled状态 | Native增加inflight状态、取消标记与查询/通知API；ArkTS stopFlag检查取消/deadline/引擎epoch。已发出的单个shell命令需现有取消能力，不能把“停止等待”报告为“已终止命令” |
| deadline未由claim自动执行 | Claim仅返回deadline字段 | 入队、出队及每轮UI/脚本步骤前检查；过期请求不得开始执行 |
| 旧任务回包污染新引擎 | 上游Finish直接写completed map | engine epoch + requestId生命周期；重启/取消后的回包拒绝并清理临时文件 |
| 批量UI和读写并发 | 上游只将 tool==='ui' 串行，其余并发 | HdcCtl 的UI变更工具/run_script统一串行；工作区只读可并行；offline_code父调用不能占住其UI子调用所需的锁 |
| 后台所有权 | DSH Web引擎常驻但不一定有任务 | 单轮/单任务独立 owner，绑定真实 DSH turn_start/finish/error/stop 事件；MCP服务停止不释放DSH任务owner |
| 脚本版本和身份 | 现有ScriptRepository冲突检测 | `get_script`完整返回正文及updated_at；修改/删除继续要求expected_updated_at，不另建第二套脚本库 |

新增 Native API 为 `dshHostIsCancelled(requestId): boolean`，返回“请求已取消、超时、引擎已换代或不存在”，并对已 claim 请求有效。ArkTS 的 `stopFlag` 透传至现有 `callToolPublic`；脚本可在步骤间取消。已发出的单步系统命令仍可能完成，停止不能撤回其副作用。

已采用结果 envelope：

```json
{
  "version": 1,
  "isError": false,
  "text": "短文本结果，可选",
  "payloadPath": "共享任务目录/result.json，可选，完整ToolOut文本",
  "imagePath": "共享任务目录/screen.jpg，可选",
  "imageMimeType": "image/jpeg"
}
```

路径由宿主生成并限定在 `filesDir/agent/bridge/results`，文件名含时间戳及 UUID。Node 对 realpath、直接父目录、文件类型和大小作检查，不接受任意路径作为清理目标；JSON 读完即删，图片保存为 DSH attachment 后删，文本模型和附件失败时保留原始截图并返回可用路径；宿主初始化只清理超过 24 小时的自身生成文件。输出超过 40 KiB UTF-8 时写完整 JSON 并返回小 envelope；不截断脚本正文。

### 5.4 已实现桥的集成顺序和验证边界

1. 复用现有 `McpServer` / `ScriptRepository` 实例，调用 `AgentToolBridge.getInstance().init(ctx, mcp)`。它只导出清单，不开启外部 MCP 监听，也不要求 HDC 已连接。
2. 将 `agent_bridge/bridge-client.mjs` 和 `hdcctl-tools.mjs` 安装到 Node 可解析真实 DSH dependencies 的目录，并由 Cordis profile 加载插件；设置上述清单、随机端口和 token 环境变量。
3. 启动真实 Native DSH 宿主和 bridge claim 循环。bootstrap 负责通过 `/v1/host/ready` 上报实际 Web 地址和 token，插件不生成、绕过或复写 DSH Web 鉴权。
4. 插件监听真实 `agent/status`（running / idle）及 `agent/error`，通过 `hdcctl_activity` 顺序上报同一 runId。ArkTS 桥为活动轮次和各工具管理独立后台保护及实况胶囊 owner；runtime 的 `onActivity` 可更新 UI，无需重复 acquire。
5. Native 停止请求由插件每秒读取已鉴权 `/v1/control`，随后 `ctx[Context.root].fiber.dispose()`。不使用 `process.exit()`，不阻塞 join 嵌入 Node 线程。runtime 停止时同时调用 `bridge.stop()` 释放轮次 owner，正在执行的工具在 finally 释放自己的 owner。

[test-agent-bridge.cjs](../tools/test-agent-bridge.cjs) 的 20 个场景通过：包括 ArkTS 适配器 mock、真实 DSH defineTool/参数校验、认证 loopback、完整长中文返回、图片附件与降级、已 claim 取消、UI 串行和非 UI 并发、生命周期竞争、根 fiber 停机。测试不接触手机、模型账号或实际用户脚本库；HAP 编译、设备 ABI / Node 实际启动、真机对话和系统后台策略仍需要集成验收。

## 6. 可独立迁移的依赖图和交付顺序

```mermaid
flowchart TD
  H[现有 HdcClient / Device] --> M[现有 McpServer 42工具]
  S[现有 ScriptRepository] --> M
  N[arm64 libnode + dsh_host NAPI] --> D[真实 DSH runtime + Web]
  W[共享沙箱工作区] --> D
  M --> B[ArkTS DSH工具桥]
  D --> P[DSH hdcctl插件 / schema转换]
  P --> B
  B --> N
  W --> F[原生文件浏览编辑 / 系统文件导入导出]
  W --> K[SKILL.md 管理 / 技能轨迹保存]
  K --> D
  D --> R[记忆与计划插件及可见入口]
  A[Calendar Kit / CoreFileKit] --> B
  H --> U[树缓存 / OCR / UI序列]
  U --> B
  V[独立ArkWeb target + 动态CDP隔离] --> D
  V --> J[公众号排版与草稿]
  C[CPython3.13 / JSVM / NAPI] --> B
  C --> Q[swai_ui Python SDK]
  Q --> U
  T[SSH C++ + Crypto / 用户主机] --> B
  G[BackgroundGuard / ExecutionCapsule] --> B
  G --> D
```

| 单元 | 依赖 | 可验收的交付 |
| --- | --- | --- |
| A. DSH骨架 | NAPI宿主、libnode、版本固定runtime、Web鉴权 | 手机上启动真实DSH，完成一次无设备操作对话，重启后聊天/配置仍可见；错误页明确缺库/启动失败 |
| B. 42工具桥 | A + 现有MCP实例 + 工作区结果目录 | DSH查看42定义；离线创建/读取/修改/删除同一脚本库；大中文正文无损；HDC连接后截图/等待/操作；停止/重启无迟到执行 |
| C. 工作区与技能 | 原生fs、DSH skills插件 | 文件列表/新建/编辑/重命名/删除，技能查看/新增/修改/删除；手机本地改动被DSH识别 |
| D. 日历和公共文件 | 系统Kit、用户授权；桥可同时面向现有AI | 拒绝授权可解释；允许后查询/增删测试日程、导入/导出测试文件/图库；全部清理测试数据 |
| E. 浏览器 | 独立ArkWeb/CDP、DSH插件 | 查看网页、定位点击输入、正文提取；聊天WebView永不成为目标；关闭浏览器不会结束DSH聊天 |
| F. UI增强与OCR | HDC + CoreVision | 缓存ref失效检测、树稀疏时OCR、批量动作等待、停止生效；保留原42工具兼容性 |
| G. 记忆与目标 | 统一工作区/DSH插件/原生管理UI | 用户可查看、编辑、删除；真实对话可读取/更新；清空后不被旧默认值复活；设备事实动态生成 |
| H. Python/JS和SSH | 对应ABI原生库及NAPI | 明确语言/包/权限边界，timeout/取消/输出；Python调用UI无桥接死锁；SSH密码/PEM与指纹验证 |
| I. 高阶技能 | E/F/H + 外部账号/API | 微信草稿、Jev微循环、轨迹生成技能；未配置时不显示为可用；以真实成功结果验收 |
| J. 终端与额外DSH能力 | HDC流式/取消，或真实PTY实现；DSH插件兼容 | 流式命令、历史、Ctrl+C先交付；PTY另验；session/team插件按实际设备能力恢复，不仅撤掉disabled标志 |

以上是依赖顺序，不是缩减范围。独立单元可以并行，DSH真实引擎和42工具桥应优先形成闭环。

## 7. 不照搬的实现与需要明确的限制

- **不移植本地鉴权绕过、TLS关闭校验。** `AgentWorkspace` 改写DSH authentication的 `isAuthenticated`；宿主其他补丁含兼容性hack。保留DSH token/cookie机制，修复移动Web的正确会话建立，不把认证改成恒真。
- **不照搬假下载保活。** 已实现的 HdcCtl BackgroundGuard 继续作为共享服务，DSH新增owner接入它。
- **不照搬硬编码设备记忆。** `MemoryStore.DEFAULT_LESSONS`含Pura70 1256×2760、uid能力及固定环境结论；当前用户Mate70不可沿用。分辨率、设备名、工具存在性应运行时读取。
- **不把“本地Linux/HiSH”当内置Linux。** UI只是SSH预填 `127.0.0.1:2222`，需要用户已有服务。SSH实现明确拒绝OpenSSH新格式私钥，主要尝试RSA PEM签名；应在配置页说明并验证指纹。
- **不把“offline sandbox”当强隔离。** CPython实现显式暴露 `hdc.shell`、subprocess兼容和pip，能涉及网络与设备操作。需要权限/取消边界，而非依赖命名。
- **修正Node CDP固定端口过滤。** `cdp-driver.mjs`只排除URL含`:38927`与`term.html`；DSH使用动态端口时仍可能选错。优先绑定独立browser target ID，同时排除实际DSH地址和本地内部页面。
- **不复制未经认证的第三方shell客户端信任。** `PermissionGate`注释说“双层同时满足”，实际check先接受GrantStore自报包名，再接受系统权限，逻辑是OR。若迁移AppService桥，需重新核验系统调用身份，不能沿用注释当保证。
- **不默认恢复所有桌面插件。** Swai禁用了Office、PowerShell、desktop opener、Agent Team、terminal等；用户要尽可能完整，应分类恢复移动可用部分，桌面专属部分用对应手机服务替代并显示边界。
- **不把源仓库测试当真机通过。** Calendar/PublicFile/RunCode/Terminal测试包含可注入后端或mock；本次未运行Swai完整HAP，未验证外部账号/SSH/日历权限。

## 8. 依赖实物盘点

本次审计时引用目录没有 `entry/libs/arm64-v8a/libnode.so`，也没有 `resources/rawfile/dsh-runtime.zip`。`deps.json` 指向 `prebuilt-deps-v1/libnode-ohos-arm64.tar.gz` 并提供归档与目标SHA256；runtime生成脚本为 `tools/build_dsh_runtime.mjs 0.2.3-alpha.4`。这不应在功能页显示为已安装可运行。

引用目录现有：`cpp/libs/arm64-v8a/libpython3.13.a`、`libssl.a`、`libcrypto.a`、`libffi.a`、`libz.a`、`libintl.a`，以及 `python313.zip`。`libmicropython.a`仍存在，但CMake当前链接CPython3.13；不要照旧NativeBridge注释把它称为MicroPython主实现。`host/libmicropython.a`不能替代HarmonyOS x86_64所需库。

因此 Mate70 的 arm64目标有现成基础；当前x86_64模拟器不能因为HdcCtl ArkTS能编译就视为DSH/CPython/SSH全套也可运行。功能模块应在不支持ABI上明确不可用，仍保留HDC/MCP/脚本功能。

## 9. 核查文件索引

| 范围 | 证据 |
| --- | --- |
| 当前UI与入口 | [Index](../shots/reference-swai/entry/src/main/ets/pages/Index.ets)、[SideDrawer](../shots/reference-swai/entry/src/main/ets/components/SideDrawer.ets) |
| DSH工具注入 | [swai-tools](../shots/reference-swai/entry/src/main/resources/rawfile/dsh_bridge/swai-tools.mjs)、[bridge-client](../shots/reference-swai/entry/src/main/resources/rawfile/dsh_bridge/bridge-client.mjs)、[DshToolBridge](../shots/reference-swai/entry/src/main/ets/agent/dsh/DshToolBridge.ets)、[NativeBridge](../shots/reference-swai/entry/src/main/ets/common/NativeBridge.ets) |
| DSH运行时 | [dsh_host](../shots/reference-swai/entry/src/main/cpp/dsh_host.cpp)、[dsh_state](../shots/reference-swai/entry/src/main/cpp/dsh_state.h)、[AgentWorkspace](../shots/reference-swai/entry/src/main/ets/agent/tools/AgentWorkspace.ets)、[依赖清单](../shots/reference-swai/deps.json)、[构建脚本](../shots/reference-swai/tools/build_dsh_runtime.mjs) |
| 工具注册 | [ToolRegistry](../shots/reference-swai/entry/src/main/ets/agent/tools/ToolRegistry.ets)、[HdcCtl McpServer](../entry/src/main/ets/hdc/McpServer.ets) |
| 技能与记忆 | [SkillManager](../shots/reference-swai/entry/src/main/ets/agent/skills/SkillManager.ets)、[MemoryStore](../shots/reference-swai/entry/src/main/ets/agent/memory/MemoryStore.ets)、[LessonReflector](../shots/reference-swai/entry/src/main/ets/agent/memory/LessonReflector.ets)、[GoalManager](../shots/reference-swai/entry/src/main/ets/agent/goal/GoalManager.ets) |
| 系统服务 | [CalendarTool](../shots/reference-swai/entry/src/main/ets/agent/tools/CalendarTool.ets)、[PublicFileTool](../shots/reference-swai/entry/src/main/ets/agent/tools/PublicFileTool.ets) |
| UI自动化与视觉 | [UiTool](../shots/reference-swai/entry/src/main/ets/agent/tools/UiTool.ets)、[UiLayoutParser](../shots/reference-swai/entry/src/main/ets/agent/tools/UiLayoutParser.ets)、[PhoneOcr](../shots/reference-swai/entry/src/main/ets/agent/ocr/PhoneOcr.ets) |
| 浏览器 | [BrowserManager](../shots/reference-swai/entry/src/main/ets/browser/BrowserManager.ets)、[BrowserHomeView](../shots/reference-swai/entry/src/main/ets/browser/BrowserHomeView.ets)、[CDP driver](../shots/reference-swai/entry/src/main/resources/rawfile/dsh_bridge/cdp-driver.mjs) |
| 原生计算/SSH | [CMakeLists](../shots/reference-swai/entry/src/main/cpp/CMakeLists.txt)、[RunCodeTool](../shots/reference-swai/entry/src/main/ets/agent/tools/RunCodeTool.ets)、[RemoteBashTool](../shots/reference-swai/entry/src/main/ets/agent/tools/RemoteBashTool.ets)、[ssh_client](../shots/reference-swai/entry/src/main/cpp/ssh_client.cpp) |
| 终端 | [WebTerminalView](../shots/reference-swai/entry/src/main/ets/terminal/WebTerminalView.ets)、[TerminalController](../shots/reference-swai/entry/src/main/ets/terminal/TerminalController.ets) |
| 平台声明 | [module.json5](../shots/reference-swai/entry/src/main/module.json5)、[ShellBridgeService](../shots/reference-swai/entry/src/main/ets/service/ShellBridgeService.ets)、[PermissionGate](../shots/reference-swai/entry/src/main/ets/service/PermissionGate.ets) |

移植源码继续保留Apache-2.0来源与修改说明，引用许可证见本仓库 `THIRD_PARTY_NOTICES.md` / `licenses`；新增运行时、CPython、OpenSSL、xterm及其依赖需要分别核对相应许可，不能由Swai仓库根许可证替代所有第三方许可。
