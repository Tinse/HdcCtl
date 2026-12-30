# HdcCtl — 鸿蒙 AI、脚本与 MCP 自动化工作台

PC Agent 模式提供独立的 [PC Bridge 与手机协作台](docs/pc-agent.md)：支持任意 MCP Agent、本机聊天与历史、连续截图预览、手动接管、脚本库和可中断的模型循环。入口为 `pc/hdcctl-pc.py`，无需第三方 Python 依赖。配置手机连接后运行 `python pc/hdcctl-pc.py console --open`。[交互设计](docs/pc-interactive-design.md)与[验证记录](docs/pc-agent-verification.md)说明职责、恢复语义和当前验证范围。

主分支包含 Preview 3 之后的[代码审查与性能优化](docs/code-review-optimization.md)，支持 PC Agent 与手机协作。请先阅读[接入指南](START-HERE.md)。手机端支持 UI 树原始属性与分页、截图按哈希去重和 OCR 超时处理。Preview 3 已在 HarmonyOS 7 真机完成基本验证。后续优化通过了本机构建和自动化回归，真机长时间后台运行仍需进一步测试。早期版本的设计与验收范围见 [v2 实施审查](docs/v2-implementation-review.md)。

- [MCP v2 实际接口](docs/mcp-v2-api.md)：当前工具的参数、版本条件、运行和计划语义。
- [产品与软件设计](docs/product-redesign.md)：目标方案；[原型](docs/product-redesign-prototype.html)使用虚构数据，功能是否交付以实施审查为准。
- [原生自动化研究](docs/native-automation-research.md)与[后台界面操作边界](docs/background-ui-execution.md)：底层能力、平台限制及历史验证背景。

HdcCtl 不依赖无障碍服务。App 作为 HDC 客户端，通过本机无线调试端口连接 hdcd、完成鉴权，再使用 `uitest`、`aa`、`bm` 等能力读取和操作设备。跨 App 的 GUI 操作作用于主屏幕；后台任务保护不等于永久保活，也不提供小艺式的独立隐藏界面。

## 当前功能

底部为 **AI / 脚本 / MCP / 设备**，顶部提供**运行中心**与**设置**。服务由应用级 `AppServices` 持有，普通页面切换不负责停止正在执行的任务。

- **AI 会话**：自动保存消息、工具记录与草稿；新建、继续、标题/正文搜索、重命名、置顶、归档、回收站恢复、导出，以及编辑历史消息后创建分支。切换会话不改变正在运行的上下文，跨会话使用单个 AI 执行槽。同一会话忙碌时可保留下一步草稿，不能重复提交。达到本轮限制、中断和失败分别显示，不冒充完成。
- **模型配置**：支持多个 OpenAI 兼容服务配置，显式设置视觉、工具能力及预算；每轮冻结配置，更改影响后续回合。新密钥进入系统安全存储，不写入会话导出；安全存储不可用时明确提示仅在内存暂存。旧密钥只在安全迁移成功后移除。界面展示回复和行动记录，不展示或保存原始 `reasoning_content`。
- **脚本库**：新建、保存、搜索、重命名、复制、导入导出、回收站、版本历史与恢复；草稿和保存版本分开。脚本明确标记 `javascript` 或 `steps-v1`，主按钮按保存语言运行保存版本，运行草稿使用独立快照。旧脚本语言不明时须先确认。JavaScript 提供语法检查、日志、显式 `debugPause` 和定时器；编辑器尚不是完整 IDE。
- **运行与计划**：前台操作、AI、脚本及 MCP 复用运行服务和设备锁，记录稳定 `run_id`、请求快照、事件、结果与取消状态。停止会阻止后续动作并等待在途操作清算；未知效果需要在运行中心核对，不能直接自动重放。支持固定脚本版本和参数的一次性计划；重复计划、完整时区规则和持久等待重试尚未实现。
- **MCP**：内置 HTTP 服务；独立客户端令牌、权限范围、目标应用限制、有效期及撤销，保留六位码兼容入口。工具目录支持按名称/用途搜索、查看真实参数 Schema 和复制调用示例。脚本、状态、运行及计划均有管理接口，参数和权限以当前注册表为准。
- **设备**：连接本机无线调试、截屏、UI 树、OCR/图像匹配、点击/滑动/按键、应用管理、Shell 和日志。页面操作可录为脚本，但不是系统全局触摸录制，也没有自动生成完整的界面等待条件。

新数据使用应用私有的 `hdcctl-v2.db`。旧 `scripts-v1.json` 是保留的迁移来源，不再是主数据仓库。卸载或清除应用数据会删除本地数据；脚本导出不等于完整应用备份。附件去重、自动保留期清理、全量备份恢复、完整 Markdown 渲染和高级编辑器等缺口详见[实施审查](docs/v2-implementation-review.md)。

## 脚本语言与共享接口

JavaScript 由内置 **QuickJS** 执行，支持变量、数值、函数、条件、循环、异常、Promise/async 和受限定时器；运行环境不是 Node.js 或浏览器。`steps-v1` 保留逐行操作兼容格式，两种语言不自动互换。

自 Preview 1 之后的开发版起，脚本页和 MCP 运行 JavaScript 默认不限时。运行中的脚本可以在运行中心停止。MCP 的 `timeout_ms` 省略或填 `0` 均表示不限时，也可指定正整数毫秒数（100–2147483647）。长任务建议用 `execute_script` 获取运行编号，再用 `get_run` 查询。AI 回合和系统计划仍有各自的执行时限。

保存脚本可通过 SDK 访问输入与自己的持久变量。例如为下列脚本传入 `{"amount":"406.31"}`：

```javascript
const previous = await hdc.state.get("amount");
const saved = await hdc.state.set("amount", hdc.inputs.amount, previous.version);
console.log(saved.value, saved.version);
```

`hdc.inputs` 是本次运行的只读 JSON 参数；`hdc.runId`、`hdc.scriptId` 标识运行与保存脚本。`hdc.ui`、`hdc.apps`、`hdc.files`、`hdc.runtime` 代理同一工具注册表，原有 `await deviceCall(name, args)` 继续可用。临时代码没有持久状态命名空间。状态的 `value` 可为 JSON 数值、字符串或对象，更新/删除采用读取到的 `version`；金额可按识别到的十进制字符串保存，避免额外浮点计算。

AI、页面与外部 MCP 共用脚本仓库。新客户端创建脚本应明确传语言；修改使用 `expected_revision`，精确文本补丁使用 `apply_script_patch`。旧 `expected_updated_at` 只作为兼容条件，不能与 revision 条件同时传。`trash_script` 可恢复，**旧 `delete_script` 仍为永久删除**。完整参数和示例见 [MCP 接口文档](docs/mcp-v2-api.md)。

`execute_script` 可运行指定保存版本或显式语言的临时代码，独立请求返回持久 `run_id`，再用 `get_run`、`read_run_events` 查询或 `cancel_run` 停止。旧 `run_script`、`run_javascript` 保留同步等待语义。保存、导入和语法检查均不执行脚本。

## MCP 接入

先在 MCP 页启动服务，使用页面给出的地址和客户端凭据。下面的 IP 与令牌均为占位示例，请替换为实际值；独立客户端令牌可配置所需权限，六位码用于旧客户端兼容。

```json
{
  "mcpServers": {
    "hdcctl": {
      "type": "http",
      "url": "http://192.168.1.100:8899/mcp",
      "headers": { "Authorization": "Bearer <TOKEN>" }
    }
  }
}
```

健康检查也使用请求头鉴权：

```powershell
curl.exe -H "Authorization: Bearer <TOKEN>" "http://192.168.1.100:8899/health"
```

不接受 URL 查询参数中的令牌。当前 HTTP 服务没有内置 HTTPS，局域网传输范围应与授权范围一并考虑。设备连接状态、MCP 服务状态和后台保护状态是不同状态；健康检查成功不能证明设备可操作或后台任务不会被系统挂起。

`tools/list`、`get_capabilities`、`get_tool_help` 返回当前客户端被授权的真实能力，AI 工具定义来自同一注册表。支持已有版本初始化方式及明确的 `2026-07-28` JSON 响应适配；未知版本会被拒绝。当前不声明官方 Tasks、订阅或 SSE 进度流，持久任务由 HdcCtl 的运行接口提供。协议细节见 [MCP v2 接口](docs/mcp-v2-api.md)。

## 工程结构

```text
entry/src/main/ets/
├─ storage/AppDatabase.ets       共享 RDB 队列与事务
├─ runtime/AppServices.ets       应用级生命周期与服务装配
├─ runtime/RunService.ets        持久运行、事件、取消、恢复与核对门禁
├─ chat/                        会话、消息、草稿、模型与安全密钥存储
├─ script/                      输入 Schema 与脚本 SDK
├─ hdc/HdcClient.ets             HDC 握手、鉴权、命令队列与发送审计
├─ hdc/Device.ets                设备操作及执行结果检查
├─ hdc/ScriptRepository.ets      脚本、不可变版本、草稿及持久状态
├─ hdc/McpServer.ets             共享工具注册表与 HTTP/MCP 服务
├─ hdc/McpAccess.ets             客户端凭据与权限
├─ hdc/AiAgent.ets               流式模型请求与工具循环、持久化检查点
├─ components/                  AI、脚本、运行中心与 MCP 管理界面
└─ pages/Index.ets               四个主页及全局入口
entry/src/main/cpp/quickjs/       原生 JavaScript 引擎桥
```

本轮新增回归覆盖会话/模型快照、脚本版本与状态、MCP 权限、运行取消/审计、真实 SQLite 事务及平台适配。测试清单与实际通过范围统一记录在[实施审查](docs/v2-implementation-review.md)，不以单个模拟器或桌面适配器测试推断实机兼容性。

## 构建 / 安装

默认构建使用 DevEco SDK、QuickJS 源码和构建工具；不需要准备 DSH、Node 引擎或 CPython 运行库。`build.ps1` 检查最终 HAP 不包含旧运行时资源，并核对原生库与 QuickJS 许可。历史 DSH 材料见 `legacy/dsh` 与本地 `shots/legacy-dsh-artifacts`，不属于当前默认发布包。本节保留构建方法与历史验证资料；当前 v2 的验收范围以[实施审查](docs/v2-implementation-review.md)为准。

```powershell
.\build.ps1                        # 仅构建
.\build.ps1 -Sign                  # 构建并签名（使用 signing\hdcctl_debug.cer + hdcctl_debug_profile.p7b）
.\build.ps1 -Install -Port 12345   # tconn 手机 → 构建 → 签名 → hdc install → 启动
.\test-ondevice.ps1                # 历史实机 UI 回归（旧页面选择器，使用前需核对）
.\test-mcp.ps1                     # 历史 MCP 实机回归（使用前需核对当前协议/参数）
```

AGC 侧材料（已创建）：应用 `HdcCtl`（com.gtc.hdcctl，APP ID 6917623123489376122）、调试证书 `hdcctl_debug`（2027-11-29 失效）、
调试 Profile `hdcctl_debug_profile`（绑定证书 + 设备 xiaobai-device-7F2FA8B426）。换新手机需在 AGC 设备页加 UDID 并重新生成 Profile。

### 构建与模拟器安装

在 DevEco Studio 中启动 API 26 模拟器，用 `hdc list targets` 确认设备 ID，再构建、安装并截图：

```powershell
.\build.ps1 -Install -Unsigned -Device '127.0.0.1:5555'
.\phone.ps1 -Shot -Device '127.0.0.1:5555'       # 截图保存到 shots/
.\phone.ps1 -Layout -Device '127.0.0.1:5555'     # 查看控件文本和坐标
.\phone.ps1 -Tap '200 400' -Device '127.0.0.1:5555'
```

`-Unsigned` 适用于支持安装未签名 HAP 的模拟器，不需要 `signing/` 材料，不能与 `-Sign` 同用。脚本优先使用传入路径、环境变量及 PATH 中的工具；必要时传入 `-DevEcoHome 'D:\Program Files\Huawei\DevEco Studio'`。每次修改界面后重新构建安装并截图检查。

### 历史 UI 回归脚本

以下脚本保留旧版页面与接口的测试流程，不是本轮 v2 的通过记录；页面选择器、单模型配置和协议参数可能需要迁移。不要把运行这些命令视为已完成新版本验收。

这些脚本使用 Python 3.10+ 和 PATH 中的 `hdc`。在没有未保存草稿的测试模拟器上依次运行；测试会重启应用，并使用临时记录验证保存和管理。AI 回归会执行不涉及设备操作的临时 JavaScript。

```powershell
python tools/test-script-library.py --device '127.0.0.1:5555'
python tools/test-mcp-scripts.py --device '127.0.0.1:5555'
python tools/test-ai-scripts.py --device '127.0.0.1:5555'
python tools/test-script-conflicts.py --device '127.0.0.1:5555'
```

| 测试 | 覆盖范围 | 默认本地端口 | 截图与 `results.json` |
| --- | --- | --- | --- |
| `test-script-library.py` | 编辑器保存、重命名、取消、重启恢复、删除 | `18899` → MCP | `shots/script-library/` |
| `test-mcp-scripts.py` | 工具声明、CRUD、参数校验、并发写入、分包 HTTP、UI 同步、持久化 | `18900` → MCP | `shots/mcp-scripts/` |
| `test-ai-scripts.py` | 应用内 AI 的脚本工具调用、长正文回传、JavaScript 报错后修改及重测、聊天结果 | `18901` → MCP；`18081` 为本地 SSE mock | `shots/ai-scripts/` |
| `test-script-conflicts.py` | AI/MCP 更新或删除时保留正文及重命名草稿、拒绝过期保存、重新读取、另存为新脚本 | `18902` → MCP | `shots/script-conflicts/` |

这些历史 MCP、AI 和冲突测试使用各次运行的唯一名称或前缀，只修改、清理自己的测试记录，结束时停止临时服务和端口转发。UI 输入通过 MCP 剪贴板工具与原生粘贴菜单完成，以兼容模拟器输入法。

旧版 AI 回归仅在 **API Key 为空且服务地址为默认 DeepSeek 地址** 时运行，否则跳过并保留配置。它临时接入电脑上的 SSE mock（模拟器通过 `10.0.2.2:18081` 访问），不发起真实 AI 请求；mock 的工具决策是预设的，不能证明真实模型具备修错能力。测试结束后恢复空 Key 和默认地址，并重启核对。MCP 与冲突测试可用 `--local-port` 调整转发端口；AI 测试可用 `--mcp-port`、`--mock-port` 调整本地端口。

## 后台执行与 swai 迁移

完整功能对比、取舍及验证记录见 [docs/swai-comparison.md](docs/swai-comparison.md)，许可归属见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

在 **设置 → 后台** 中选择模式：默认数据传输，失败时使用系统实际授予的有限短时保护；定位兼容模式只有主动选择后才申请定位权限，位置不保存、不上传；手机上的计算任务模式若不支持会回退。实验性执行胶囊可关闭，任务结束自动释放，也可返回应用或停止任务。手动暂停点出现时，胶囊提供继续按钮，不在胶囊展示变量。模拟器未显示胶囊，真实浮窗继续功能仍待设备验证。停止后不再执行后续脚本行，已经提交的单条设备命令仍可能完成。

这些机制帮助 HdcCtl 在目标 App 显示时继续运行；当前 UI 操作仍作用于主屏幕，无法像小艺一样在独立隐藏界面中操作其他 App。不要同时手动操作 AI 正在控制的界面。数据传输模式不伪造下载进度，长任务、锁屏、系统撤销和不同机型仍可能中断；可复制诊断定位实际原因。

保留的后台验证命令（`test-ai-background.py` 使用旧版 AI 页面；适配 v2 配置和选择器后再运行。测试会操作 Home、等待并恢复配置）：

```powershell
node tools/test-background-guard.cjs
node tools/test-execution-capsule.cjs
node tools/test-mcp-lifecycle.cjs
python tools/test-ai-background.py --device '127.0.0.1:5555'
```

旧版后台 AI 测试只在空 Key、默认服务地址时运行，连接本地 SSE mock，并在 AI 运行前关闭 MCP，防止将 MCP 的后台任务误当作 AI 独立保护。默认需要应用内 HDC 已连接；无本机 TCP 调试通道的模拟器可加 `--host-background`，由宿主按 Home，仅验证后台 AI 循环。Mate 70 / HarmonyOS 7 的实际保活效果仍需该设备验证。

## HDC 原生协议与历史实机记录

以下协议实现曾在 HUAWEI Mate 70 Pro 优享版（HarmonyOS 7.0.0.111 / API 26，hdcd Ver 3.2.0f）的旧版本验证。这不是本轮 v2、用户 Mate 70 或当前所有系统版本的验收结论。
1. TCP 直连 hdcd **没有** 108 字节 ChannelHandShake（那只是 PC 本机 hdc client↔server 之间用的），连接后客户端**立刻先发**会话握手
2. 帧：`"HW"` + 2 字节 + `0x01`(协议版本) + headSize(u16 BE) + dataSize(u32 BE) + PayloadProtect(protobuf) + 数据
3. 会话握手 SessionHandShake(protobuf)：banner / authType / sessionId / connectKey / buf / version，`CMD_KERNEL_HANDSHAKE(1)`，channelId=0
4. 鉴权：AUTH_NONE(TLV authtype=1) → 守护进程 AUTH_PUBLICKEY → 发 `hostname\fPEM` → 守护进程 AUTH_SIGNATURE(buf=20 字节 token) → RSA-PSS-SHA512(salt 64, MGF1-SHA512) 签名 base64 回传 → AUTH_OK
5. 命令：`CMD_UNITY_EXECUTE(1001)` 直接发送命令串（无 `shell ` 前缀），输出经 `CMD_KERNEL_ECHO_RAW(10)` 回传，`CMD_KERNEL_CHANNEL_CLOSE(2)` 表示结束

## MCP 旧版验证与当前协议

旧版本曾做 MCP 真机端到端回归，记录涉及当时的工具清单、会话初始化和传输实现。该记录不代表本轮工具数量、参数、权限或协议实现已在实机逐项验证。

当前 `POST /mcp`、版本适配、鉴权、工具 Schema 和结构化结果以 [MCP v2 接口](docs/mcp-v2-api.md)及运行中注册表为准；`GET /health` 需要 Bearer 请求头，查询串凭据不受支持。不能复用旧文档中“回显任意协议版本”、查询串配对码或固定工具数量的描述。

## 历史实机调试经验（对应问题已修复）
- ArkTS `TextEncoder.encodeInto('')` 返回 `undefined`，空 connectKey 直接崩（已兜底）
- HarmonyOS cryptoFramework 的 PSS 必须显式 MGF1 摘要，算法串为 `RSA3072|PSS|SHA512|MGF1|SHA512`（已做多候选自适应）
- 预览触摸映射：注入的点击会再次落在预览上形成死循环（已加注入保护窗口）
- `aa dump -l` 实机每段是 `main name` 在前、`bundle name` 在后、`state #FOREGROUND`；原正则会跨段取 state 导致前台应用错判（已改按 Mission 分段解析，取 FOREGROUND 中 Mission ID 最大者）
- `wifiManager.getIpInfo().ipAddress` 是网络字节序整数，第一段在高位字节（`ip>>>24`），顺序写反会得到 `6.5.168.192`
- `backgroundModes` 必须写在 `abilities[].EntryAbility` 下，写在 module 级会 Schema 校验失败
- ArkUI `@Builder` 按值传参不随状态刷新（`Btn(this.mcpRunning ? '停止' : '启动')` 标签不会变），需在 build 中直接读取状态
- `CopyOptions.Local` 在 API 26 已改名为 `LocalDevice`
- PowerShell 函数参数不能叫 `$args`（自动变量），否则 arguments 变成空数组
- 示例脚本坐标按 1316×2832 实机计算器按键中心修正（先按 C 清屏）

## 开源参考
- https://gitee.com/openharmony/developtools_hdc （官方实现，协议依据）
- https://github.com/w1663/hdc-js （纯 JS 的线协议实现，帧解析思路）
- https://modelcontextprotocol.io/specification/2025-06-18/basic/transports （MCP Streamable HTTP 传输规范）
- https://github.com/shuwei-ai/swai （HarmonyOS NEXT 个人智能体。原轻量 AI 借鉴其 SSE 解析思路；后台执行研究曾参考其设计；DSH 扩展保留为历史材料，当前默认包使用原生 AI 与 QuickJS。）
- https://api-docs.deepseek.com/ （DeepSeek 官方 API：chat/completions、function calling、图片输入 image_url）
- 旧路线的功能差异和迁移背景见[历史迁移矩阵](docs/agent-feature-matrix.md)、[第一阶段后台对比](docs/swai-comparison.md)及[历史 DSH 实现状态](docs/agent-implementation-status.md)。当前开发与验证状态以 [v2 实施审查](docs/v2-implementation-review.md)为准。
