# PC Agent 使用 HdcCtl

方案二的入口为 `pc/hdcctl-pc.py`。支持 MCP stdio 的 PC Agent 都可以接入，例如 Codex 或 Claude Code。也可以直接使用本机网页协作台及兼容模型适配器。手机负责观察与执行，PC 保存会话、调度动作并处理断线恢复。

## 启动

需要 Python 3.11 或更新版本，无第三方 Python 依赖。手机启动 HdcCtl 的 MCP 服务后，配置当前地址和令牌。PC 与手机须互通。HTTP 用于可信本地网络，跨不可信网络应使用受保护的隧道或 HTTPS 入口。

在 PowerShell 中设置当前进程环境，避免把令牌放入命令参数和历史。

```powershell
$env:HDCCTL_ENDPOINT = 'http://手机当前IP:8899/mcp'
$secret = Read-Host 'HdcCtl token' -AsSecureString
$env:HDCCTL_TOKEN = [System.Net.NetworkCredential]::new('', $secret).Password
python E:/Harmony/HdcCtl/pc/hdcctl-pc.py doctor
```

MCP Agent 必须继承这两个环境变量。在同一个终端启动 Agent；已经启动的桌面程序不会自动获得该终端的新环境变量。也可通过 Agent 自己的私密凭证配置机制注入，具体语法以对应宿主为准。

支持 `mcpServers` 配置的宿主可使用以下条目。路径请改成实际克隆位置。

```json
{
  "mcpServers": {
    "hdcctl-pc": {
      "command": "python",
      "args": ["E:/Harmony/HdcCtl/pc/hdcctl-pc.py", "serve"]
    }
  }
}
```

Bridge 会继承上述环境变量，配置文件无需写入令牌。不依赖宿主对 `${VARIABLE}` 的插值支持。

可选技能在 [hdcctl-phone/SKILL.md](../pc/skills/hdcctl-phone/SKILL.md)，可以复制到宿主的技能目录，也可以作为 Agent 项目指令使用。该技能只依赖工具语义，不依赖某个模型供应商。

## 工具分工

| 工具 | 用途 |
| --- | --- |
| `pc_refresh` | 刷新手机工具和授权，之后重新 tools/list |
| `phone_*` | 透传当前手机开放的工具，包括脚本增删改查、UI 树、截图、OCR、设备操作 |
| `pc_start` | 保存目标与执行输入，幂等启动手机脚本 |
| `pc_get` / `pc_list` | 即使手机离线也可查看本地任务 |
| `pc_sync` | 同步真实手机状态、增量事件，恢复不确定的启动响应 |
| `pc_cancel` | 持久记录取消意图，后台监控发送取消 |
| `pc_events` | 按 sequence 读取本地事件，无共享读取游标 |
| `pc_note` | 添加后续指令或核验结果，供跨会话继续 |

截图返回 MCP 原生 image 块，不要求模型自己解码 Base64。UI 树和 OCR 保留手机返回的结构与坐标。传输失败会明确给出未知结果，不自动重试普通操作。

`pc_start` 示例如下，`request_key` 应由调用方为这次任务生成，并在重试时保持不变。

```json
{
  "request_key": "example-observe-001",
  "goal": "读取当前前台应用并记录结果",
  "execution": {
    "language": "javascript",
    "source": "console.log((await deviceCall('current_app', {})).text);",
    "timeout_ms": 0
  }
}
```

执行保存脚本可把 execution 改为 `{"script_id":"实际ID","parameters":{}}`。未指定 revision 时，Bridge 在首次提交前读取并固定版本。之后重试不会改用刚编辑的新版本。

查看 pc_start 返回的 `task_id`。使用 `pc_sync {"task_id":"..."}` 同步，再用 `pc_events` 查看输出。`state` 是最后确认的手机运行状态，`connection` 是最近同步结果，`updated` 是 PC 的 Unix 秒时间。`connection=unavailable` 时，不应将缓存的 `running` 解释为实时运行证明。

`pc_cancel` 的返回只确认取消意图已保存，后台发送取消并持续核对。若尚未发送，则本地结束；若第一次启动尚未拿到 run_id 且已取消或暂停，`pc_sync` 只读搜索手机历史中的原幂等键，找到后取消，不重新提交。不确定且未找到时保留待处理状态。确实决定恢复原始提交时，可显式调用 `pc_sync` 并设 `retry_submission:true`；该操作可能首次创建原任务并随后取消，期间可能发生动作。普通同步不会自动做此选择。

## 命令行与独立监控

把完整工具参数保存为 UTF-8 JSON 文件，复杂源码优先使用文件。

```powershell
python E:/Harmony/HdcCtl/pc/hdcctl-pc.py call pc_start --file task.json
python E:/Harmony/HdcCtl/pc/hdcctl-pc.py call pc_list
python E:/Harmony/HdcCtl/pc/hdcctl-pc.py call pc_sync --file task-id.json
python E:/Harmony/HdcCtl/pc/hdcctl-pc.py monitor
```

`task-id.json` 内容为 `{"task_id":"实际PC任务ID"}`。命令行 pc_cancel 会随后同步一次，MCP pc_cancel 则及时返回，让 Agent 自行等待确认。一次性 call 结束后不继续轮询；保持 serve 或 monitor 运行即可后台同步已知 run_id。

普通 `serve`/`monitor` 退出不会自动停止手机脚本。带协作台的 `console`/`serve --dashboard` 正常退出会阻止新动作并请求取消；进程被强制杀死不保证送达取消。再次启动后继续监控已知运行，但不会自动重启会话 Agent。没有 run_id 的不确定启动由显式 pc_sync 核对。相同数据库可被多个本机进程使用，任务同步与内置 Agent 会话通过操作系统文件锁串行，进程退出会释放锁。

## 数据与边界

数据库默认位于用户目录 `.hdcctl/pc.sqlite3`，可通过 `HDCCTL_PC_DB` 或 `--db` 指定。端点与令牌摘要用于隔离历史。模型密钥仅从进程环境读取。数据库包含任务源码、输入、日志、会话和消息，应按个人数据保护。截图内存缓存同时限制最近 6 帧及 24 MiB Base64 字符数据，不写入 PC 任务快照；手机在文字日志中主动输出的内容仍可能进入事件记录。网页通过鉴权的二进制接口取图，支持复用最近两秒采集；完整检查见 [图片性能报告](image-performance-audit.md)。

改变令牌或端点会进入不同的本地历史范围。首版不自动迁移历史身份，不绕过手机的客户端隔离或设备核对锁。重新安装手机、清除手机数据或连接另一台同地址手机后，不能把旧任务当作仍存在的运行。

性能由手机采集、局域网、模型和工具往返共同决定，PC Bridge 无法解除 HarmonyOS 对后台 App 的调度限制。连续预览是截图轮询，不是视频流；没有集成本地离线大模型。

## 手机协作台

设置手机环境变量后运行：

```powershell
python pc/hdcctl-pc.py console --open
# 外部 MCP Agent 与协作台共用观察缓存、会话和动作：
python pc/hdcctl-pc.py serve --dashboard
```

网页只监听 `127.0.0.1:18900`，可通过 `--port` 改端口。使用启动日志中的完整随机链接进入；令牌只在 URL fragment 和当前标签页 sessionStorage 中，不进入服务访问日志。外部 MCP Agent 配置中的 args 使用 `serve --dashboard` 即可，其 stderr 含协作台链接。不要另起两个独立控制进程来竞争同一手机；共享控制台应和 MCP 运行于同一进程。

- 会话：新建、发送补充指令、暂停、继续、停止、重命名、归档、恢复、导出和删除归档会话。删除会话保留独立手机运行审计。界面最近 200 条消息，导出含完整消息。
- 观察：手动刷新或连续预览；变化后约 1.8 秒、未变化约 4 秒再采集，实际周期另含采集时间。可见标签页才轮询，无重叠采集。显示尺寸、应用、耗时；失败保留旧图并标为可能过期。
- 接管：点击“接管”后可点击画面、返回、主页、向上滑动。Agent 运行中首次点画面只请求接管。旧动作未结束时禁止新动作。
- 脚本：手机脚本库的查看、新建、编辑、重命名、版本检查保存、回收站/恢复、语法检查；支持运行编辑内容或固定保存版本，支持 JSON 参数。停止后仍可编辑脚本，执行需明确继续。直接修改失败不自动重试，重新读取核对。
- 运行：查看状态、增量日志，取消与同步所选运行。脚本成功不等于业务目标完成，仍需核对界面。
- 停止：网页按钮、双击 Esc，以及 Windows 注册成功时的 `Ctrl+Alt+F10`。停止派发立即落盘，手机确认终止单独显示。已经发送的动作不能撤回。
- 语音：浏览器支持时可识别语音为可编辑文字，并朗读 Agent 回复。识别到“停止/停下/停止任务/stop”会请求停止。浏览器识别服务可能处理音频，需要浏览器权限；不是实时双向语音模型。关闭朗读和语音不影响文字操作。

## 可选内置 Agent

外部 MCP Agent 不需要下列配置。内置循环读取 OpenAI 兼容的 Chat Completions 服务：

```powershell
$env:HDCCTL_MODEL_URL = 'https://你的服务/chat/completions'
$env:HDCCTL_MODEL = '你的模型标识'
# 用与手机 token 相同的安全输入方式设置 HDCCTL_MODEL_KEY
$modelSecret = Read-Host 'Model key' -AsSecureString
$env:HDCCTL_MODEL_KEY = [System.Net.NetworkCredential]::new('', $modelSecret).Password
$env:HDCCTL_MODEL_VISION = '1' # 仅支持 image_url 的视觉模型设置为 1
python pc/hdcctl-pc.py console --open
```

URL、模型和密钥须一起配置。若未配置三者但存在 `DEEPSEEK_API_KEY`，使用 DeepSeek `deepseek-flash`，只发送 UI 树/OCR 等文字。内置模型必须支持 JSON object 输出；45 秒模型请求超时后转为待处理，不盲目重试。服务配置见 [DeepSeek 文档](https://api-docs.deepseek.com/)。

发送指令只保存消息；点击“启动 Agent”才调用模型。每次决策可观察、按需 OCR、列出应用、操作、等待、标注、结束或请求补充信息。一次最多 100 次模型决策，到达上限保留进度并待处理。新增用户指令会使旧回复失效，重新观察后继续；点击继续只解除暂停，启动内置模型还需点击“启动 Agent”。

动作绑定会话代次、最近观察及唯一动作编号。超过 30 秒或已被更新画面替代的观察不能用于点击；执行前再次检查前台包名。模拟器桌面包名可能为空，此时允许预览与导航，禁止坐标输入。图像变化检查不能证明真实手机始终没动，尤其不能识别用户直接触摸手机；物理触摸抢占仍待设备端实现。

## 外部 Agent 的交互工具

`pc_session_create/get/edit/delete`、`pc_sessions` 管理持久会话。`pc_session_message` 保存用户补充指令并更新代次；`pc_session_reply` 用当前 epoch 写入 Agent 回复，提供 completion_evidence 时完成会话；`pc_session_control` 控制暂停、停止、接管和继续；`pc_stop` 全局停止。`pc_observe` 返回截图和观察编号，`pc_action` 用观察编号、当前 epoch、唯一 action_id 执行单个动作，`pc_annotate` 在协作台显示临时标记。坐标均为全屏归一化的 0～1。

交互 Agent 应通过这组工具保留中断语义。旧 `phone_*` 控制工具仍可用，但直接操作不会自动成为会话动作，亦不提供代次与截图绑定保证；停止状态仍会阻止新的直接设备操作。

架构与分层验证见 [设计文档](pc-agent-design.md)，实际测试结果见 [验证记录](pc-agent-verification.md)。
