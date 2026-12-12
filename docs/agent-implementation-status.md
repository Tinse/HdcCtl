# 手机端 Agent 实现与验证状态

> 历史阶段快照：下文描述此前 DSH 开发分支的接入状态，不能作为当前默认原生 AI 构建的可用性依据。当前入口审计及后续方案见 [2026-12-12 重设计](product-redesign.md)。

核对日期：2026-12-08。此文记录开发中状态，不是发布完成声明。保留 HDC 的独立 MCP 服务、共享脚本仓库，并接入真实 DeepSeek Harness。**当前设备验收仅覆盖 x86 模拟器上的部分界面和第一阶段后台任务；Mate 70 / HarmonyOS 7 尚未验收。Windows / WSL 上的真实运行时测试、ArkTS 编译通过，均不表示完整 Agent 已能在手机运行。**

## 已接入

- 四个入口：Agent、工作台、自动化、设置。设备连接、脚本库与 MCP 服务位于自动化；原生轻量 AI 位于设置。
- 固定 `@deepseek-ai/dsh@0.2.3-alpha.4` 和 npm lock。完整 Web profile 保留会话、工作区、模型配置、目标、子 Agent、技能、计划等组件；具体依赖平台的功能需各自验证。
- 原生 Node 宿主与认证工具桥：随机环回端口和每次启动密钥、有界队列、已领取请求取消、真实停止状态。引擎只有在收到有效启动报告后显示运行中。
- “停止任务”取消本轮执行并保留引擎；宿主以 `cancelGeneration` / 确认代次阻止取消期间继续接收业务工具。关闭引擎是独立操作，内嵌 Node 在同一应用进程中只初始化一次，关闭后再次启动需要重启应用。
- 43 个 MCP 工具映射为 DSH `hdc_*` 工具，复用同一份脚本库和版本冲突保护，大正文和截图通过私有文件完整传递。新增 CoreVision `screen_ocr` 支持区域和坐标映射；设备上的实际识别效果仍待验证。
- 独立 ArkWeb 浏览器提供导航、页面快照、点击、填写、滚动、返回、刷新。目标与 Agent 自身的高权限页面隔离。
- 本机工作区文件列表、创建、编辑、重命名、空目录删除、系统文档导入导出。保存检查版本与正文冲突，目录及文件描述符校验防止路径逃逸。
- JavaScript 在独立 Node worker 执行，支持输入、结果、Node 内置模块与 HDC 子调用；限制时间、堆与输出，取消向子工具传播。这是执行生命周期控制，不是独立系统安全沙箱。
- CPython 3.13.5 后端与 `phone_python` 工具已接入，使用单独线程/GIL、取消检查和输出限制，支持嵌套 HDC 调用，详见 [Python 说明](embedded-python.md)。没有把阻塞扩展称为可强制终止的沙箱。
- `phone_memory` 提供显式长期记忆，`phone_skill` 管理 DSH 标准 `SKILL.md`。记忆内容有界注入提示，技能由实际 DSH provider 发现和刷新，工作台可以编辑对应文件，详见 [记忆与技能](agent-memory-skills.md)。
- DSH `glob` / `grep` 替换为工作区内的 Node worker 搜索，不依赖手机不存在的 ripgrep 二进制。除根 profile 外，会话预设也在注册时递归适配，避免预设中的桌面搜索覆盖手机实现；`standard`、`cordis`、`ptc`、`minimal` 四种预设均已做真实回合回归。结果明确报告扫描上限与截断；`grep` 使用 JavaScript Unicode 正则，详见 [文件搜索](agent-files-search.md)。
- 手机没有独立 Node 可执行文件，预设内的 `workflow-ptc`、`tool-workflow`、`tool-registry-ptc` 已关闭，并提示使用 `phone_javascript`。PTC 预设使用原生工具注册；保留其他会话、多 Agent、目标和计划组件，是否能完成相应任务仍需分别验收。
- 同时关闭桌面 Bash、PowerShell、持久 PTY 工具和终端入口，以及依赖本机 Office 程序的技能与转换工具；保留文档预览。手机系统命令仍明确使用需要无线调试连接的 `hdc_shell`，没有把不同权限身份的 HDC shell 冒充应用内部 Bash。`minimal` 因移除持久 Shell，恢复其标准文件插件的 `read` / `write` / `edit`，并继续提供根手机工具与 `phone_javascript`；其他预设的文件配置不受此项修改影响。
- 模型提示明确说明：计划任务依赖引擎持续运行，应用退出或系统挂起时不能保证准时触发；恢复策略以实际 DSH 调度器为准，不承诺系统唤醒或应用进程被杀后仍会执行。
- 插件管理保留真实本地插件/套件/版本例外清单和详情读取。模型工具改为只读；Web 与进程内核心服务也明确拒绝安装、移除、升级、启停修改及依赖 pnpm 的包查询，不影响其他设置命名空间。兼容运行时插件通过应用更新提供。
- 图片附件使用真实 JPEG/PNG 编解码及原 DSH 持久化存储，不依赖 OHOS 缺失的 sharp/libvips。本地 worker 限制输入大小、像素、执行时间与队列；其他图片格式返回明确错误。
- `phone_calendar` 使用系统 CalendarKit，支持列出应用可访问的日历、时间区间查询、读取、新建、读合并修改和删除单事件。按操作申请 READ/WRITE_CALENDAR 权限；修改和删除需要读取所得版本，拒绝周期日程变更。取消已发出的系统写操作可能返回提交状态未知，不把它当作已撤回；普通读取权限不意味着可读所有账号日历。实现与范围见 [Swai 对比中的第二阶段记录](swai-comparison.md)。
- `phone_ssh` 与原生 SSH 设置页已接入，使用固定 `ssh2` 的真实 SSH 协议，密码或加密 OpenSSH 私钥认证、必填主机指纹和本次进程凭据；不依赖手机的 `ssh` / `ssh-keygen` 程序。纯 JS Poly1305 适配支持 `--jitless`，详见 [SSH 说明](agent-ssh.md)。
- 导入 DSH 前创建私有 `agentRoot/tmp`，设置宿主 `TMPDIR` / `TMP` / `TEMP`，供实际 spill、技能临时文件等使用，避免依赖手机可能不可写的系统 `/tmp`；该目录位于工作区之外。
- 后台任务由统一 owner 管理，实际任务结束后释放；可选画中画胶囊提供状态和停止入口。系统仍可撤销或限制后台执行。

## 已验证

| 范围 | 证据与边界 |
| --- | --- |
| ArkTS / 原生整包 | 前阶段双 ABI 编译成功，未签名包已安装 x86 API 26 模拟器；Agent 与文件工作台入口已检查。日历、任务取消与 SSH 设置接入后的 ArkTS 构建通过，见 `shots/agent-ssh-ui-build.log`。这些不包含新版 Node 三库在设备上的运行验收；最终运行时归档与三库仍待整包验收。 |
| 真实 DSH 主链路 | `tools/test-agent-host.cjs` 用 Node 26.13.1 `--jitless` 启动完整 profile；匿名访问 401、令牌交换 HttpOnly cookie、会话新建/重命名/列表、两轮 SSE 模型请求和一次真实插件 HDC 桥调用、正常停机通过。模型和手机桥为本地测试后端，不冒充设备执行。 |
| 最终归档 / POSIX / 禁用原生插件 | `test-agent-host.cjs --archive --attachments` 在 WSL Linux Node 26.13.1 的 `--jitless --no-addons` 下直接解压生产 ZIP，通过真实认证、会话、模型工具回合、图片字节、重启历史恢复和正常停机，证据 `shots/agent-host-9XmiQM`。目录选择实际回退到浏览目录，凭据保留真实 POSIX 权限检查；运行目录位于 Linux 文件系统，报告导出到 `shots`。文件锁请求确实经过生产 HTTP 适配，但锁结果由本机夹具提供，真实 POSIX 竞争另由 C++ 测试覆盖；此项仍不是 OHOS 执行验收。 |
| 子 Agent 与计划的真实执行 | `test-agent-orchestration.cjs` 完成进程内子 Agent 实际文件写入并交回父会话；一次性计划落盘、正常停机、同 home 重启后由真实墙钟调度器自动触发，实际写入文件并回复，仅一次投递且最终 `ended`。证据 `shots/agent-orchestration-iOfwWT`。模型为本地 SSE 夹具，未替换子 Agent/存储/调度服务或时钟；不证明手机被系统挂起或退出后仍能准时执行。 |
| 图片与重启恢复 | 同一测试的 `--attachments` 模式通过实际保存/读取/缩放、第二轮模型请求图片字节、同 home 新进程会话与图片恢复，证据 `shots/agent-host-N4Vn6n`。未重放模型请求或手机动作；`sharp` 未加载。 |
| 四种真实会话预设与插件只读边界 | [test-agent-mobile-profile.cjs](../tools/test-agent-mobile-profile.cjs) 在 Windows Node 26.13.1 `--jitless` 下，对 `standard` / `cordis` / `ptc` / `minimal` 分别完成真实模型协议请求 → `glob` Worker → `grep` Worker → 实际插件套件查询 → 最终回答；模型与文件是本地测试夹具。最新证据 `shots/agent-mobile-profile-UNMzWl`，确认手机搜索、PTC 的原生工具调用以及只读插件查询生效。实际模型工具列表没有 Bash/PowerShell/PTY/PTC/Office 转换；九项 Web 插件管理 RPC 明确拒绝且 profile 未改。前三种预设的 `subagent`、四项 `schedule_*` 声明保留，`minimal` 上游本无这些工具；另确认 `minimal` 的 `read` / `write` / `edit` 实际模型声明已恢复，四种预设都实际收到计划任务依赖活引擎的系统提示（包括会覆盖普通提示段的 `minimal` 完整人格配置）。不把声明检查算作相应任务执行通过。 |
| 会话取消与宿主停止任务 | [test-agent-cancellation.cjs](../tools/test-agent-cancellation.cjs) 的普通模式通过真实 `session/cancel` 取消已领取的 HDC 工具 HTTP 请求，证据 `shots/agent-cancel-Ek76Eh`；`--host-control` 模式通过 generation 请求/确认、取消阶段业务工具准入限制、释放轮次状态并在同一引擎继续，证据 `shots/agent-cancel-LBTqjr`。两种模式都确认恢复不会重放手机动作；宿主、模型和手机操作使用本地测试后端，不能据此声称已撤销真实系统命令。 |
| 私有临时目录 | 完整 profile 测试故意传入不存在的外部 TEMP，仍启动真实 DSH spill 和技能临时目录，并在同 home 重启恢复会话及工具记录，证据 `shots/agent-host-g9SAkm/temp-evidence.json` 与 `restart-evidence.json`。这是 Windows 宿主测试，尚待验证 OHOS 沙箱路径。 |
| 网络适配 | `tools/test-agent-fetch.mjs` 覆盖 UTF-8、请求体、重定向、SSE 流、取消及拒绝不可信 TLS 证书。未复制上游的 TLS 校验关闭。 |
| 运行时安装 | `tools/test-agent-runtime.cjs` 覆盖分块短读写、非零资源偏移、SHA、解压计数、缓存、取消、空间不足、错误与启动竞态。使用本地文件与平台替身。 |
| 浏览器/文件 | `test-agent-browser.cjs`、`test-agent-files.cjs` 分别验证真实注入脚本行为以及文件路径、冲突和竞态；尚不等于全网站或真机兼容。 |
| Python / JavaScript | 真实 CPython 后端在 WSL 的 9 项测试及 Node worker 的 8 项测试通过，涵盖超时、取消、输出上限、状态隔离和嵌套 HDC 调用。HarmonyOS 真机执行仍待验证。 |
| 记忆 / 技能 | `test-agent-memory.cjs` 15 项通过，包含真实 DSH 技能发现及文件变化通知、路径边界、并发修改冲突与提示大小上限。 |
| 系统日历 | [test-phone-calendar.cjs](../tools/test-phone-calendar.cjs) 的 11 项通过，实际服务代码配合 CalendarKit 替身覆盖权限、区间查询、读合并更新、冲突、取消和失败；DSH 工具 schema/桥接亦有回归。没有在模拟器或 Mate 70 创建真实系统日程，授权、日历可见范围与提交行为仍待设备验证。 |
| SSH | [test-agent-ssh.cjs](../tools/test-agent-ssh.cjs) 的 16 项在本机真实 SSH server 与 Node `--jitless` 下通过，含密码/加密 OpenSSH 私钥、认证前指纹拒绝、强制 ChaCha20-Poly1305、超时/取消/输出限制和实际 DSH 工具桥，详见 [SSH 验证边界](agent-ssh.md#验证)。未连接用户远端，也未证明 OHOS 网络环境已可用。 |
| 后台保护 | 第一阶段在模拟器完成 MCP 关闭后的 AI 后台三次 3 秒等待，画中画胶囊截图确认可见。该测试针对原生 AI 路径，不是新版内嵌 DSH 后台验收；Mate 70 / HarmonyOS 7 尚需实机验证，详细证据见 [第一阶段对比文档](swai-comparison.md)。 |

## 尚需完成的验证

1. swai 的旧鸿蒙 Node 二进制为 24.2.0，低于 DSH 的 `^24.22.3 || >=26.13.1` 要求。正在用校验过的官方源码与匹配 LLVM 构建 26.13.1 的 `libnode.so`、`libc++_shared.so`、`libhdcnode_embed.so` 三库。嵌入 shim 与宿主已做编译检查，但新版完整库仍在构建/集成，不能视为设备运行通过。shim 改用 Node 嵌入 API、私有 V8/Worker 平台和局部退出处理，不再以 `node::Start` 接管应用进程；禁止 Node `.node` 原生插件，以避免 Ark/Node NAPI 同名符号混用。以上路径需在最终产物上验收启动、Worker、退出及禁用插件行为。
2. 真实手机引擎启动、网络请求、会话落盘/恢复、任务停止后继续、应用切换后的连续工具调用，以及浏览器、Python、OCR、日历权限和 SSH 等平台能力。当前 x86 模拟器上的界面或后台测试不能替代 Mate 70 的 arm64 验收。
3. 桌面 Shell、交互 PTY、Office 转换与插件安装当前关闭，需要以后提供真实兼容后端才能开放。`phone_ssh` 已有独立实现与本地集成测试，但不等于 DSH 的桌面 `environment-ssh`、远端 Node daemon、SFTP 或 PTY 已兼容。完整 profile 中可见的组件并不等于相关外部二进制已存在；被关闭的 PTC workflow 不作为手机已支持能力。
4. 小艺式不占用主屏的隐藏界面执行未实现。当前 HDC 界面操作仍针对可见主屏，后台保活不能替代独立 display 的启动、截图和输入路由。公开接口与手机权限限制见 [后台界面执行说明](background-ui-execution.md)。

## 构建与依赖

`runtime/dsh/package.json` 与 lock 固定 JavaScript 依赖。用符合版本要求的独立 Node 运行 npm，不能替换 DevEco 自带 Node。生产依赖安装禁止包脚本，`tools/build-agent-runtime.py` 按 lock 排除可选平台依赖，打包依赖与桥接，并生成 SHA/文件数/大小清单。开发机测试需要当前平台可选依赖（例如 Windows Koffi）；OHOS 的真实文件锁改由认证桥与原生 `flock` 提供，图片和 SSH 分别使用上述纯 JS 适配，不能把 Windows 可选插件加载成功当成手机兼容证据。

预设和插件服务适配通过 `mobile-profile.mjs` 的公开 `module.registerHooks` 接口，仅匹配固定 `@deepseek-ai/dsh-agent-preset` 与 `@deepseek-ai/dsh-plugin-manager` 的 `0.2.3-alpha.4` 实际 `lib/index.js`。包装器保留原预设注册器的作用域、修订和热重载，调整子插件组合；插件管理包装器保留真实读取方法并在核心调用入口拒绝不支持的操作。升级 DSH 必须重新核对适配并跑四种真实会话和 Web RPC 回归，不通过无版本检查的第三方源码字符串替换。

`tools/prepare-agent-python.py` 验证并准备固定来源的 Python 依赖；`tools/build-agent-node.py` 负责独立 OHOS Node 构建。运行时归档、静态库与预编译库属于可重建产物，不将私有签名材料或模型凭据写入仓库。

`build.ps1` 在构建前调用 `verify-agent-node.py` 与运行时归档的 `--verify`。缺失或版本不匹配的 Node/C++/嵌入 shim 三库、ELF ABI/动态依赖或 shim 源码摘要不一致，以及与 lock、桥源码或许可文件不一致的旧归档，都会阻止打包。归档验证还检查 ZIP 内实际桥源码、lock 和许可字节，避免打包期间变更留下旧内容。构建后 `verify-agent-hap.py` 核对 HAP 每个原生 ABI 的三库及运行时归档，防止 SDK 库优先级或缺失 x86 引擎造成不完整包。检查只证明产物与来源匹配，不替代设备执行验收。
