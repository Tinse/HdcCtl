# HdcCtl 与 swai：第一阶段后台迁移对比

本文记录已完成的第一阶段。用户随后将目标扩展为完整手机 Agent；DSH、Node/Python、浏览器与文件工作台已进入实现范围。完整差异见 [Agent 功能矩阵](agent-feature-matrix.md)，当前落地与验证边界见 [实现状态](agent-implementation-status.md)。下文的“本次”仅指第一阶段，不再代表最终产品范围。

核对日期：2026-12-08。参考项目固定为 [`shuwei-ai/swai@cf77620bb6912bea1041b2d3b1082121ff2431d3`](https://github.com/shuwei-ai/swai/tree/cf77620bb6912bea1041b2d3b1082121ff2431d3)，避免上游后续变化混入本次结论。HdcCtl 的“迁移前”指本次后台改造之前、已具备脚本库和 AI 聊天的工作区；相关发布快照为 [`v1.2.0-preview.1`](https://github.com/Tinse/HdcCtl/tree/6aef43fab011dd35cdacaf180680506fcaef8152)。

本文区分源码中存在的能力、这次实际接入的范围和尚未验证的效果。上游 README 的功能描述不等于在 Mate 70 / HarmonyOS 7 上已经测试通过。

## 结论与本次范围

优先吸收 swai 的**统一后台任务管理、前后台生命周期处理、短时任务兜底，以及切换应用前预先准备画中画**。保留 HdcCtl 现有的纯 ArkTS HDC 客户端、独立 MCP 服务、轻量 AI 工具循环与已保存脚本库。

本次不整体搬入 DSH、Node/Python、内置浏览器、日历与文件管理扩展，也不把 swai 的模拟下载通知、默认定位权限、设备特定的记忆规则当作通用方案。后台运行能力与被控制应用的窗口能力是两件事：此次改造帮助 HdcCtl 在其他应用显示时继续执行；**不提供独立虚拟屏幕，也不承诺在被控制应用完全不可见时操作其界面**。

华为[小艺帮帮忙说明](https://consumer.huawei.com/cn/support/content/zh-cn16073021/)描述了后台执行任务的用户体验，但这不能证明第三方普通应用拥有相同系统能力，也不能据此断言小艺内部一定使用虚拟屏。系统虽有创建虚拟屏的接口，但相关 `ACCESS_VIRTUAL_SCREEN` 属于[受限权限](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/restricted-permissions)，权限场景和开放条件需要单独核对。HdcCtl 目前的截图、控件树和输入命令没有按独立 display 路由的实现；本轮保活迁移不等于获得了隔离主屏的后台 GUI 操作能力。

## 按能力比较

| 能力 | HdcCtl 迁移前 | swai 固定版本的实际实现 | 本次选择与理由 |
| --- | --- | --- | --- |
| HDC 与界面操作 | ArkTS 实现 HDC TCP/认证；截图、控件树、文本定位、坐标手势、中文输入、启动应用、Shell；AI 与 MCP 复用工具实现。 | 原生桥接及 HDC 组件；`UiTool` 将树解析、`@ref`、OCR、批量操作与本地等待整合在统一工具中。[S1] [S2] | 保留现有协议和工具接口。迁移跨应用启动前准备胶囊的时机；OCR、树缓存及基于引用的定位列为后续候选，未在此次引入。应先用真实失败案例验证收益，避免增加一整套并行 UI 引擎。 |
| 截图与动作反馈 | 截图可回传视觉模型；`tap_text`、`wait_for_text` 能在本地找文本/等待；可保存并运行确定性脚本。 | `UiTool` 优先复用树状态，必要时 CoreVision OCR；`run_sequence` 最多 25 步；`wait_for_ui` 在本地轮询，减少模型往返。[S1] | 保留本地等待与脚本批量执行。后续可为现有工具增加动作后验证、动态屏幕尺寸与 OCR 兜底；未把这些写成已迁移功能。 |
| AI 模型与对话 | 直接调用 OpenAI 兼容的 DeepSeek 接口，SSE 思考/文字流、工具调用；配置 API 地址和 Key；当前模型选项为 `deepseek-flash`、`deepseek-v4-pro`。 | 配置存储支持地址、模型名、思考/自动工具开关和预设；`AgentSession` 接入 DSH 事件/工具桥，工程同时含原生 LLM 调用代码。[S3] [S4] | 保留现有 AI 引擎，给每次 AI 运行独立申请/释放后台任务，解除对“先启动 MCP 服务”的隐含依赖。多供应商模型配置可单独扩展；不导入未经核验可用性及数据去向的免费网关预设。 |
| 聊天历史与记忆 | 对话在内存中；上下文裁剪保留工具调用配对，最多保留最近两张截图；没有重启后自动恢复对话的已验证能力。 | README 宣传多工作区/会话，工程加载 DSH Web 前端；原生 `AgentSession.messages` 与 `DshAgentManager.conversationHistory` 是内存数组；另有 Preferences 持久化的 `MemoryStore`。[S4] [S5] [S6] | 本次不增加聊天归档或断点续跑。不能仅据 README 宣称 swai 的完整会话恢复已经验证，更不能宣称 HdcCtl 已迁移。后续优先考虑结构化会话保存、失败位置及用户确认点恢复。 |
| 脚本、技能与计划 | 已有脚本保存、重命名、删除、编辑；UI/AI/MCP 共享 `ScriptRepository`；版本冲突检查与原子落盘。 | `SkillManager` 在 `workspace/.dsh/skills` 管理 `SKILL.md`，含系统诊断、应用/UI 控制、微信、日历和文件等技能；有目标工具与日历工具。[S7] [S8] | 保留现有轻量脚本库和并发保护；脚本执行纳入共享后台任务。本次不引入 DSH 技能生态。日历重复事件/目标规划不等于“定时自动执行 UI 脚本”；当前核对范围没有验证 swai 存在可直接迁移的通用无人值守调度器。 |
| MCP 与外部接入 | 独立 HTTP MCP 服务，42 个工具；Bearer 配对码；支持外部客户端和内置 AI 共用脚本 CRUD、设备、文件及 UI 操作。 | 原生工具经 `ToolRegistry` / DSH bridge 调用；`AgentWorkspace` 会移除历史独立 MCP server 脚本。DSH 前端的连接器/MCP 与 HdcCtl 对外提供设备工具的服务角色不能直接等同。[S8] [S9] | 保留 HdcCtl 的对外 MCP 服务及 42 个工具。仅替换其后台任务生命周期，使 AI、MCP、脚本共用一个管理器，防止其中一个结束时误停另一个的保护。 |
| 后台持续任务 | 后台申请集中在 MCP 服务启动路径，主要依赖 `dataTransfer`；AI 直调工具并不等价于启动 MCP 服务；缺少统一取消/暂停状态管理。 | `BackgroundKeepAliveManager` 集中管理 `location`、`dataTransfer`、`taskKeeping` 和 `requestSuspendDelay`；默认定位模式，支持前后台处理。[S10] | 新增 `BackgroundGuard`，按 AI/MCP/脚本持有者管理生命周期；默认数据传输模式，申请失败时显示真实错误，短时任务有限兜底。定位仅作为用户明确选择的兼容模式；`taskKeeping` 按设备支持情况处理。持续任务可能被系统撤销，不能据一次 API 成功保证永久存活。 |
| 运行胶囊/画中画 | 没有任务级运行胶囊。 | `ThinkingCapsuleManager` 支持 PiP、显示模式与状态；`UiTool.handleLaunchApp` 在切到其他应用前等待胶囊准备，源码明确说明退后台后创建 PiP 可能太迟。[S1] [S11] | 新增独立 `ExecutionCapsule`，优先复用“前台预创建/启动、自动进入、显示状态、返回/停止”的思路；不搬入完整媒体/悬浮窗/通知体系。它是可见任务窗口，不是另一块隐藏屏幕；设备支持与实际显示待真机验证。 |
| 持久化与权限 | 脚本写在应用私有目录，临时文件 + 同步 + 重命名，损坏数据保留；API Key 存 Preferences，尚未使用专门的密钥安全存储。 | 配置、API Key 与 SSH 密码/私钥写 Preferences；skills/工作区落盘；申请定位、后台定位、公共目录、日历等权限，并声明一个导出的 ShellBridgeService。[S3] [S7] [S12] | 保留脚本版本检查/原子写入。本次只增加后台/胶囊必要声明及用户选择后才请求的定位兼容权限；不引入日历、公共目录、SSH 或导出 Shell 服务。两者的普通 Preferences 都不能描述为硬件加密保险箱；安全存储是独立待办。 |
| 体积、架构与构建 | 主要为 ArkTS；HDC、AI、MCP 和脚本同应用内运行，无内嵌 Node/DSH 依赖。 | `deps.json` 声明 `libnode.so` 和生成的 `dsh-runtime.zip`；原生 `dsh_host.cpp` 在线程中运行 Node；`fetch_deps.mjs` 下载并校验依赖。[S13] [S14] | 仅接入 ArkTS 后台管理与胶囊。不为保活问题嵌入 Node：原生线程仍在应用进程中，并非免冻结的保证。此处不拿仓库大小当 HAP 大小，也不声称两份正式包已有同条件体积对比。 |

## 后台迁移的具体边界

### 吸收的设计

1. **统一所有者与释放顺序。** AI 会话、MCP 服务、独立脚本分别取得后台保护；某一任务结束只释放自己的持有者。最后一个任务结束才停止保护，避免原先 MCP 服务启停对 AI 的隐式影响。
2. **前台申请，生命周期配合。** 初始化时绑定 Ability 上下文；在仍处前台时申请必要能力，切换应用前准备 PiP；回前台后核对运行状态。
3. **有限兜底和可观察状态。** `requestSuspendDelay` 只表示短时保护；显示申请中、运行中、暂停/撤销、失败或配额到期等状态，不能只维持一个曾经成功的布尔值。
4. **可控的兼容选项。** 默认 `dataTransfer`，可关闭。用户明确选择定位兼容模式后才请求定位权限，不在默认启动路径触发定位弹窗。手机不把平板/二合一设备的 `taskKeeping` 当作通用可用能力。

### 不照搬的行为

| swai 实现 | HdcCtl 的取舍 |
| --- | --- |
| 每 10 秒发布模拟下载通知，进度在 98/99 之间切换。[S10] | 不发布虚构下载进度，不用伪造进度证明后台任务正常。实际状态来自后台 API、生命周期和任务结果。 |
| 默认定位模式，启动时进入定位申请流程。[S10] | 默认数据传输；定位只在用户明确选择后使用，拒绝权限时提示真实失败/降级结果。定位兼容不代表系统保证或所有上架场景适用。 |
| 本地记忆中包含 Pura 70 的固定分辨率和环境经验。[S5] | 不复制设备特定结论。此类参数应来自当前设备；本次不整包迁移记忆库。 |
| Node/DSH、浏览器、Python、SSH、日历、文件扩展作为完整智能体平台。[S8] [S13] | 不为解决定时器暂停而整体引入。每项扩展都应先有明确场景，再验证体积、耗电、权限和错误恢复。 |

数据传输持续任务需要适合该类型的实际业务，长时间空闲的监听或本地 `delay` 并不自动变成持续下载。后台模式、短时任务与 PiP 都受系统策略约束；本次实现提高请求与恢复的完整性，不承诺熄屏、清后台、系统撤销后仍无限执行。平台边界应结合[华为持续任务指南](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/continuous-task/)和[后台任务 API](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-resourceschedule-backgroundtaskmanager)核对。

## 实现与验证状态

本节是交付检查记录，不能用“接口已接入”替代真机验证。

| 项目 | 状态 / 证据 |
| --- | --- |
| 固定上游版本、逐项核对源码 | 已完成；下列链接固定至同一 commit。 |
| 共享后台管理器、AI/MCP/脚本接入 | 已实现；最终 ArkTS 构建及 API 26 模拟器安装通过（`shots/build-background-final.log`）。 |
| PiP 运行胶囊及切应用前准备 | 已实现；9 项原生 API mock 生命周期测试通过；模拟器退到桌面后实际显示自定义胶囊。Mate 70 的显示与交互仍待真机验证。 |
| 默认模式不请求定位，显式选择才请求 | 源码及 mock 验证通过；定位授权/拒绝与数据传输回退均有覆盖。 |
| 不含虚构下载进度，不引入 Node/DSH 运行时 | 已核对源码；保留纯 ArkTS 架构。 |
| Mate 70 / HarmonyOS 7：AI 打开其他应用 → 等待 3 秒 → 继续工具调用 | **待真机验证**；用户报告的原始问题不能凭构建成功判定已解决。 |
| API 26 模拟器：MCP 关闭、宿主按 Home、AI 三轮 wait(3000) | 9 项检查通过；三轮工具至后续模型请求间隔为 3031 / 3031 / 3016 ms，最终回复在后台完成后才恢复主界面。报告：`shots/ai-background/20261208-144827-host-background/results.json`。 |
| 已有脚本工具回归 | MCP 54 项、AI 本地 SSE 工具循环 8 项通过；测试只使用临时记录及本地 mock，无真实模型请求。 |
| MCP 单独运行；AI 与 MCP 并行；结束任一任务后另一个继续 | 15 项后台管理 mock 与 10 项 MCP 生命周期 mock 通过，覆盖共享 owner、在途停止、迟到回收和独立 AI 不受影响；设备并行场景仍待真机验证。 |
| 用户关闭胶囊、撤销通知/定位、系统暂停/取消后台任务、短时额度耗尽 | **待设备验证**；应显示可解释状态，不自动无限弹出/重试。 |
| 熄屏、锁屏、长时间空闲与不同 HarmonyOS 版本 | **待设备验证**；未承诺支持无人值守界面操作。 |

推荐设备验证时记录：设备/系统版本、选定模式、实际激活模式、后台取消/暂停原因、胶囊状态、脚本进入及结束时间。至少分别测试“AI 单独运行”“MCP 开启”“两者并行”，否则无法证明之前的生命周期耦合已消除。

可复现测试：`node tools/test-background-guard.cjs`、`node tools/test-execution-capsule.cjs`、`node tools/test-mcp-lifecycle.cjs`。设备测试为 `python tools/test-ai-background.py --device <设备ID>`；默认由 AI 通过已连接的本机 HDC 按 Home。无本机 HDC TCP 通道的模拟器可加 `--host-background`，由宿主按 Home，只验证应用内 AI 在 MCP 停止后继续等待与请求模型，不覆盖 AI 操控 HDC 或打开目标 App。

此次生成的 `entry/build/default/outputs/default/entry-default-unsigned.hap` 为模拟器未签名调试包，已检查包含 swai 的许可证与第三方归属。手机安装仍需要适用该设备的签名；本轮未另发 GitHub Release。

## 完整 Agent 阶段的新增迁移记录

用户扩大范围后，原先列为后续候选的能力已分别进入实施；这不改变第一阶段的测试记录，也不表示 swai 所有功能都已迁移。完整平台/ABI/Node 进度见 [运行时方案](agent-runtime-plan.md) 与 [实现状态](agent-implementation-status.md)。

| 后续能力 | 实际接入与边界 | 已有证据与待验证项 |
| --- | --- | --- |
| OCR | `ScreenOcr.ets` 参考固定版 `agent/ocr/PhoneOcr.ets`，复用现有截图，按实际 ROI 裁剪和每轴尺寸映射返回坐标；限制输出，取消后保留在途原生图像直至调用结束 | 服务/桥接回归覆盖参数和取消；真实 CoreVision 识别效果、权限与设备行为仍需手机验证 |
| 系统日历 | `PhoneCalendar.ets` 参考 `agent/tools/CalendarTool.ets`，可 list/query/get/create/update/delete 单个非周期事件；仅普通 READ/WRITE_CALENDAR 权限允许本应用访问的默认/自建日历，不代表所有账户 | 11 项服务测试与 29 项工具桥/真实 DSH schema 测试通过；真实 CalendarKit、授权弹窗和事件读写仍待真机 |
| 真实图像存储与视觉输入 | 固定 `jpeg-js@0.4.4` / `pngjs@7.0.0` 纯 JS 编解码，保留 DSH 原有原子存储；无 sharp/native/WASM 依赖。限制 16 MiB、8 MP、边长 8192；支持 8-bit 非交错 PNG 与普通 JPEG；明确拒绝 GIF/WebP/APNG/自定义色彩配置 | Windows Node `--jitless` 全 profile 的保存/读取/缩放、视觉请求、重启复用通过（`shots/agent-host-N4Vn6n`）。1280×2800 → 320×700 首次处理记录 15.26 秒；这是 Windows 测量，不是手机性能承诺 |

手机 preset 适配只 hook 固定 `dsh-agent-preset` / `dsh-plugin-manager` 0.2.3-alpha.4 的实际 `lib/index.js` 并保留原类。standard/cordis/ptc/minimal 四个预设使用真实 JS worker 搜索，停用桌面 Bash/PowerShell、持久 PTY、独立进程 PTC/workflow 与 Office 转换；根 overlay 同步关闭其 terminal/Office 服务和 UI，保留文档预览、native registry 与多 Agent/计划声明。插件管理保留真实本地清单/详情，模型、Web RPC 和进程内调用都在 service 边界拒绝九项包写入、联网查询和启停修改操作，避免仅限制模型 schema 后被 Web 绕过。`tools/test-agent-mobile-profile.cjs` 四个真实 preset 的搜索、list_bundles、九项 RPC 拒绝和 profile 不变检查通过（`shots/agent-mobile-profile-2vPAmg`）；subagent/schedule 在此仅确认真实模型声明仍存在，未执行这些功能。

上述文件的来源和改写范围见 [第三方通知](../THIRD_PARTY_NOTICES.md)。新的纯 JS codec 属于独立 npm 依赖，不应标作从 swai 迁入的代码。

## 来源索引

所有 swai 链接均固定到 `cf77620bb6912bea1041b2d3b1082121ff2431d3`。本次参考/改写文件与许可见 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)。

HdcCtl 对照入口：

- [Device.ets](../entry/src/main/ets/hdc/Device.ets)：截图、控件、输入和应用操作；[HdcClient.ets](../entry/src/main/ets/hdc/HdcClient.ets)：HDC 传输。
- [AiAgent.ets](../entry/src/main/ets/hdc/AiAgent.ets)：模型请求、SSE、内存历史与工具循环；[McpServer.ets](../entry/src/main/ets/hdc/McpServer.ets)：HTTP MCP、工具定义和执行。
- [ScriptRepository.ets](../entry/src/main/ets/hdc/ScriptRepository.ets)、[ScriptStore.ets](../entry/src/main/ets/hdc/ScriptStore.ets)、[ScriptWorkspace.ets](../entry/src/main/ets/components/ScriptWorkspace.ets)：脚本共享仓库、落盘与编辑界面。
- [BackgroundGuard.ets](../entry/src/main/ets/runtime/BackgroundGuard.ets)、[ExecutionCapsule.ets](../entry/src/main/ets/runtime/ExecutionCapsule.ets)、[EntryAbility.ets](../entry/src/main/ets/entryability/EntryAbility.ets)：本次后台迁移与生命周期接入。
- [module.json5](../entry/src/main/module.json5)：能力与权限声明；[Index.ets](../entry/src/main/ets/pages/Index.ets)：设置、任务入口和状态显示。

[S1]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/UiTool.ets
[S2]: https://github.com/shuwei-ai/swai/tree/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/vendor/hdc
[S3]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/AgentConfigStore.ets
[S4]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/AgentSession.ets
[S5]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/memory/MemoryStore.ets
[S6]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/pages/Index.ets
[S7]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/skills/SkillManager.ets
[S8]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/ToolRegistry.ets
[S9]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/AgentWorkspace.ets#L427
[S10]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/service/BackgroundKeepAliveManager.ets
[S11]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/window/ThinkingCapsuleManager.ets#L1324
[S12]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/module.json5
[S13]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/deps.json
[S14]: https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_host.cpp#L1435
