# PC Agent 与手机执行架构

## 1. 产品边界

本文记录第一阶段 Bridge 架构。第二阶段已增加本机协作台、会话历史和可选模型循环，见 [交互设计](pc-interactive-design.md)；运行与恢复语义以 [使用说明](pc-agent.md) 为准。

PC 上任意支持 MCP stdio 的 Agent 可以提供模型、对话、历史和人工接管。HdcCtl PC Bridge 提供手机工具发现、任务执行、持久记录和断线恢复。手机提供现有的界面感知、设备控制、JavaScript 执行和运行审计。

首版交付可运行的 Python 标准库程序、命令行、MCP 接口、可选 Agent skill 和验证。需要 Python 3.11 或更新版本。无需把模型密钥交给手机。保留手机已有 AI 功能。

实时视频和实时语音不属于首版。截图通过 MCP 原生 image 内容传递，UI 树和 OCR 按需调用。既有后台限制依然适用。桥接器发现失联后保留任务，不能唤醒被冻结的手机应用。

## 2. 职责与协议

```mermaid
flowchart TD
    A[PC Agent / 对话历史 / 用户指令] -->|MCP stdio| B[PC Bridge]
    C[PC 命令行] --> B
    B --> D[(本地 SQLite 任务与事件)]
    B -->|Streamable HTTP / Bearer| E[手机 HdcCtl MCP]
    E --> F[截图 / UI 树 / OCR]
    E --> G[脚本 / 运行中心 / 设备操作]
```

PC 工具名称使用 `pc_` 前缀，手机工具使用 `phone_` 前缀，手机的实际 schema 和权限以实时 tools/list 为准。用户可以继续使用原始工具，但需要可靠恢复的长任务应使用 pc_start。手机 execute_script 的稳定 idempotency_key 与每次 HTTP 请求的新 JSON-RPC id 分开管理。

## 3. 任务状态与恢复

调用 pc_start 时，Agent 提供稳定 request_key、目标和脚本来源。桥接器在发请求之前，把原始输入、固定脚本版本及幂等键写入 SQLite。同一 request_key 与同一输入返回原任务，不同输入拒绝。

收到手机 run_id 后，持续读取 get_run 和 read_run_events。事件及游标在同一个事务提交，重连重复事件通过主键去重。手机运行状态、PC 连接状态和业务目标结果各自保留。脚本成功返回不自动代表业务目标完成。

如果启动响应丢失，pc_sync 使用原始请求和原幂等键查回运行。已知 run_id 时只查询，不重新执行。普通工具调用不自动重试。取消意图先落盘，随后发送 cancel_run，未确认时保持待取消，后续同步继续处理。

PC 退出不默认取消手机脚本。重新启动相同端点与凭证的 Bridge 后可以恢复查询。端点和凭证摘要隔离本地记录，明文令牌不入库。跨端点迁移和更换手机后恢复历史运行需要重新核对，不自动迁移身份。

## 4. 并发与感知

stdio 请求并发处理，慢截图不得占住 ping 和本地任务查询。监控使用独立线程，每次有界网络等待，失败后退避。手机设备锁继续保证操作串行。每个任务同步串行，其他任务及取消意图可独立处理。

短流程用手机本地脚本或 act_and_wait，避免每次条件判断经过模型。截图保留 image 块，默认不把图像写入 PC 历史。PC 历史保留目标、摘要、手机状态、事件及最后错误。原始工具读取的网页、界面、脚本和 OCR 内容均为不可信任务数据。

## 5. 分层验证

1. 持久层验证重复请求、冲突、事务游标、进程重启和身份隔离。
2. HTTP 假设备验证启动响应丢失、取消响应丢失、断线恢复、SSE 和凭证不外泄。
3. stdio 子进程验证真实握手、工具 schema、图片透传、并发和关闭。
4. 可用模拟器验证真实 HdcCtl 的脚本执行、查询、取消和截图。
5. 真机后台冻结、持续 OCR 性能和汽水业务流程留待设备可用时验证。

协议依据为 [MCP transports](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports) 与 [MCP lifecycle](https://modelcontextprotocol.io/specification/2025-06-18/basic/lifecycle)。手机契约见 [mcp-v2-api.md](mcp-v2-api.md)。
