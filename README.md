# HdcCtl — 纯 ArkTS 复刻“大圣自动点击器”核心能力（API 26 / HarmonyOS 7.0）

不依赖无障碍服务。App 自己作为 **hdc 客户端**，通过 TCP 连接本机 hdcd（无线调试端口），
完成会话握手 → RSA-3072 签名鉴权，然后用 `uitest` 指令实现截屏 / 点击 / 滑动 / 按键 / UI 树 / 启停应用。
已在 HUAWEI Mate 70 Pro 优享版（HarmonyOS 7.0.0.111 / API 26，hdcd Ver 3.2.0f）实机跑通全部功能。

## 功能
- 连接：填入「开发人员选项 → 无线调试」显示的端口（本机 12345），点“连接”（首次需在系统弹窗允许调试，可永久允许）
- 屏幕页：截屏预览；点图=点击、拖动=滑动（自动坐标映射，带注入防重入保护）；返回 / 主页 / UI 树 / 前台应用
- 坐标操作：点击、长按、双击、滑动（x1 y1 x2 y2 速度）
- 应用：启动 `aa start`（省略 ability 时自动查主 Ability）、停止 `aa force-stop`、`bm dump -a` 应用列表
- 脚本页：任意 `hdc shell` 命令；步骤脚本（tap/long/double/swipe/back/home/delay/text/start/kill/screen/shell）
- **MCP 页（复刻大圣自动点击器“我的电脑 / MCP”）：手机内置标准 MCP Server（Streamable HTTP）**，电脑端任意 MCP 客户端
  （DeepSeek Harness / Claude Code / Cursor / Cherry Studio / Claude Desktop …）填 `http://手机IP:8899/mcp` +
  `Authorization: Bearer <6位配对码>` 即可让 AI 操作这台手机；**37 个工具，尽可能全面覆盖 hdc 的功能面**：
  - 设备/系统（8）：device_info · shell（任意 hdc shell 命令，万能入口）· hilog（级别/标签/正则/pid 过滤，清空）·
    get_param（param get）· list_processes（ps -ef）· wake_up · lock_screen · screen_timeout（常亮/恢复）
  - UI/输入（14）：screenshot（JPEG image 块，scale 缩放，save_path 存设备）· get_ui_tree · tap · long_press · double_tap ·
    swipe · drag · fling（整屏甩动）· press_key · input_text · **tap_text**（按控件文本点击）· **wait_for_text**（轮询等文本出现）·
    clipboard_set · clipboard_get
  - 应用（8）：list_apps · app_info（bm dump -n 摘要）· launch_app · stop_app · current_app · clear_app_data（bm clean）·
    install_app（bm install -p）· uninstall_app
  - 文件（5）：list_dir（ls -la）· read_file · write_file（base64 落盘，≤48KB）· delete_file · file_stat
  - 脚本/流程（2）：run_script（tap/swipe/delay/text/start/kill/shell 多行脚本）· wait
  启动后申请长时任务（通知栏常驻“正在运行数据传输任务”），HdcCtl 退到后台时 AI 仍能操作其他应用。
  页内提供“复制 Claude Code 命令 / JSON 配置 / Harness YAML”与“本机自测”。
  实机已知限制（系统权限）：`param set` 对 shell 用户失败（errNum 1001，故不提供 set_param）；`hilog -x` 不能与 `-z` 组合
  （改为 `-x` + 过滤后本地取尾部）；剪贴板读取受系统隐私策略限制（`clipboard_get` 为尽力而为）；未提供 reboot（会杀掉 MCP 自身）。
- 日志页：状态、流量统计（同时输出到 hilog，tag `JSAPP`，可用 `hdc shell hilog | grep HdcCtl` 看）
- **AI 页（复刻“大圣自动点击器 / 大圣 DSH”的 AI 聊天）：手机内直连 DeepSeek 官方 API**（`https://api.deepseek.com/chat/completions`，
  SSE 流式，模型 `deepseek-flash`（可看图）/ `deepseek-v4-pro`），把上面 37 个 MCP 工具以 OpenAI `tools`（function calling）交给模型：
  模型决定调用 → 本机执行 → 结果回传 → 继续，直到给出最终回复（≤15 步）。不嵌 Node/DSH 运行时，纯 ArkTS。
  - 聊天流：思考过程（reasoning_content）灰字、回复正文、工具卡片（名称 / 参数 / 结果）
  - 截图直接作为 `image_url` 回传给 flash 模型（默认缩放 0.5 省 token；仅保留最近 2 张）
  - API Key / Base URL / 模型持久化在本机 Preferences；「新对话」清空上下文；「停止」中断请求
  - 操作规则内置 system prompt：先看屏再动手、优先 tap_text、操作后确认、破坏性操作先确认、中文回复
- 关于页：公钥指纹、重置密钥

## MCP 接入示例
```bash
# Claude Code
claude mcp add --transport http hdcctl http://192.168.5.6:8899/mcp --header "Authorization: Bearer 319520"
```
```json
{ "mcpServers": { "hdcctl": { "type": "http", "url": "http://192.168.5.6:8899/mcp",
  "headers": { "Authorization": "Bearer 319520" } } } }
```
```yaml
# DeepSeek Harness（dsh-mcp-center / @deepseek-ai/dsh-mcp-client）
- insert:
    - id: mcp-hdcctl
      name: "@deepseek-ai/dsh-mcp-client"
      config:
        serverName: hdcctl
        transport: streamable-http
        url: http://192.168.5.6:8899/mcp
        headers:
          Authorization: Bearer 319520
```
也可用 `curl http://手机IP:8899/health?token=配对码` 自检。

## 工程结构
```
HdcCtl/
├─ AppScope/app.json5              bundleName=com.gtc.hdcctl
├─ build-profile.json5             compatibleSdk 5.0.0(12) → targetSdk 26.0.0
├─ entry/src/main/ets/
│  ├─ hdc/HdcProto.ets             字节缓冲 / protobuf / TLV / HW 帧（108 字节通道握手仅 PC 本机 hdc client↔server 使用）
│  ├─ hdc/HdcAuth.ets              RSA3072 密钥持久化、X.509 PEM 导出、PSS-SHA512 签名（算法串多候选自适应）
│  ├─ hdc/HdcClient.ets            TCP 连接、会话握手、鉴权状态机、命令队列
│  ├─ hdc/Device.ets               截屏(uiTest screenCap+base64)、uiInput、dumpLayout、aa/bm、前台应用解析
│  ├─ hdc/Script.ets               步骤脚本执行器（屏幕页/脚本页/MCP 共用）
│  ├─ hdc/McpServer.ets            内置 MCP Server：TCP 监听 + 最小 HTTP/1.1 + JSON-RPC 2.0 + 37 个工具（覆盖 hdc 全功能面）+ 长时任务保活
│  ├─ hdc/AiAgent.ets              AI 聊天智能体：DeepSeek SSE 流式客户端 + tool-call 循环 + 历史裁剪/截图保留策略（参考 swai LlmClient）
│  ├─ hdc/Json.ets                 轻量 JSON 解析（解析 dumpLayout / JSON-RPC）
│  └─ pages/Index.ets              UI（屏幕 / 脚本 / MCP / AI / 日志 / 关于）
├─ signing/                        hdcctl.p12(口令 HdcCtl123456) / hdcctl.csr / hdcctl_debug.cer / hdcctl_debug_profile.p7b
├─ build.ps1                       构建 / 签名 / 安装一键脚本
├─ phone.ps1                       实机辅助：截图、控件树、点击、输入、按键、hilog
├─ test-ondevice.ps1               实机自动化测试（按控件文本定位点击，读取 App 日志页判定 PASS/FAIL）
└─ test-mcp.ps1                    MCP 实机端到端测试（从电脑端按 MCP 协议鉴权、initialize、tools/list、逐个工具调用、hdc 全功能面、后台保活、停止；53 项断言）
```

## 构建 / 安装
```powershell
.\build.ps1                        # 仅构建
.\build.ps1 -Sign                  # 构建并签名（使用 signing\hdcctl_debug.cer + hdcctl_debug_profile.p7b）
.\build.ps1 -Install -Port 12345   # tconn 手机 → 构建 → 签名 → hdc install → 启动
.\test-ondevice.ps1                # 实机自动化回归（手机需已允许过本机调试）
.\test-mcp.ps1                     # MCP 实机端到端测试（29 项断言）
```

AGC 侧材料（已创建）：应用 `HdcCtl`（com.gtc.hdcctl，APP ID 6917623123489376122）、调试证书 `hdcctl_debug`（2027-11-29 失效）、
调试 Profile `hdcctl_debug_profile`（绑定证书 + 设备 xiaobai-device-7F2FA8B426）。换新手机需在 AGC 设备页加 UDID 并重新生成 Profile。

## 协议要点（来自 openharmony/developtools_hdc 源码，已实机验证）
1. TCP 直连 hdcd **没有** 108 字节 ChannelHandShake（那只是 PC 本机 hdc client↔server 之间用的），连接后客户端**立刻先发**会话握手
2. 帧：`"HW"` + 2 字节 + `0x01`(协议版本) + headSize(u16 BE) + dataSize(u32 BE) + PayloadProtect(protobuf) + 数据
3. 会话握手 SessionHandShake(protobuf)：banner / authType / sessionId / connectKey / buf / version，`CMD_KERNEL_HANDSHAKE(1)`，channelId=0
4. 鉴权：AUTH_NONE(TLV authtype=1) → 守护进程 AUTH_PUBLICKEY → 发 `hostname\fPEM` → 守护进程 AUTH_SIGNATURE(buf=20 字节 token) → RSA-PSS-SHA512(salt 64, MGF1-SHA512) 签名 base64 回传 → AUTH_OK
5. 命令：`CMD_UNITY_EXECUTE(1001)` 直接发送命令串（无 `shell ` 前缀），输出经 `CMD_KERNEL_ECHO_RAW(10)` 回传，`CMD_KERNEL_CHANNEL_CLOSE(2)` 表示结束

## MCP 协议要点（Streamable HTTP，已在真机验证 53/53）
1. `POST /mcp`，JSON-RPC 2.0；`initialize` 回 `protocolVersion`（回显客户端请求的 2024-11-05 / 2025-03-26 / 2025-06-18）、`capabilities.tools`、`serverInfo`，响应头带 `Mcp-Session-Id`
2. notification（如 `notifications/initialized`，无 id）→ `202 Accepted` 无 body；`tools/list` → 37 个工具的 `inputSchema`；`tools/call` → `{content:[image?, text], isError}`
3. `screenshot` 返回 `{type:"image", data:<base64 jpeg>, mimeType:"image/jpeg"}`（`scale` 可缩小），`GET /mcp`（SSE 上行）→ 405，`DELETE /mcp` → 200
4. 鉴权：`Authorization: Bearer <6位配对码>`（或 `?token=`/`?code=`），错误 → 401；配对码持久化在 Preferences（`hdcctl/mcpCode`），首页 `GET /` 未鉴权不显示配对码
5. 后台保活：`backgroundTaskManager.startBackgroundRunning(DATA_TRANSFER)` + module.json5 中 **ability 级** `backgroundModes: ["dataTransfer"]` + `KEEP_BACKGROUND_RUNNING` 权限；实测 HdcCtl 退后台 12s 后工具仍可用
6. 用 `@ohos.net.socket` 的 `TCPSocketServer` 手写 HTTP/1.1（按 Content-Length 拼包、支持 keep-alive、CORS），不依赖任何第三方库

## 实机调试中踩过的坑（已修复）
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
- https://github.com/shuwei-ai/swai （HarmonyOS NEXT 个人智能体：ArkUI + 进程内 DSH 运行时 + NDK ShellBridge；其 `agent/LlmClient.ets` 的
  SSE 解析 / reasoning_content / tool_calls 增量拼接 / 消息消毒思路被 `hdc/AiAgent.ets` 借鉴，本工程改为纯 ArkTS 直连 DeepSeek，不嵌 Node）
- https://api-docs.deepseek.com/ （DeepSeek 官方 API：chat/completions、function calling、图片输入 image_url）
- 调研结论：鸿蒙生态暂无“App 内实现 hdc 客户端 / 内置 MCP Server”的开源项目，本工程均为自研；端侧跑 dsh 级 harness 的开源实现
  （deepseek-harness-desktop 的 dsh-desktop-ark、@ohos-ports/deepseek-ai-dsh、dsh-desktop-tauriapp 的 harmony 壳）均需嵌入 Node（HAP ≈88MB），
  本工程用纯 ArkTS 实现等价的“LLM + 工具调用”闭环
