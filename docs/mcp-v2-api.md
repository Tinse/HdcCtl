# HdcCtl v2 MCP 脚本与运行接口

本页记录当前实现。工具名、描述、输入 schema 和输出 schema 以运行中服务的 `get_capabilities`、`get_tool_help`、`tools/list` 为准；列表按当前客户端授权过滤。

## 查询真实能力

`get_capabilities {}` 返回可用工具名称及数量、协议版本、脚本语言、运行特性、资源限制，以及明确不支持的能力。`javascript_runner_ready` 表示当前 JavaScript 执行器是否已接入。

`get_tool_help {"name":"apply_script_patch"}` 返回注册表中该工具的完整定义。不存在或未授权的工具返回 `TOOL_NOT_AVAILABLE`。当前不声明官方 Tasks 扩展、`subscriptions/listen`、SSE 进度流、嵌套 JavaScript 执行或外部脚本资源导入能力。

## 观察界面

- 首次请求 `screenshot {"scale":0.5,"if_hash":""}` 得到 JPEG 和文本中的 `image_hash`。下次使用相同缩放比例，把该值作为 `if_hash` 传入。手机仍会采集和编码，字节一致时返回 `unchanged=true` 并省略图片。没有本地副本时请重新请求完整图片。独立截图运行记录只保留文字与状态。
- `get_ui_tree {"raw":true,"mode":"extended","max_nodes":100}` 返回含原始 `attributes` 的 JSON。把 `next_offset` 作为下一次的 `offset`，直到它为 `null`。每次请求都会重新读取界面，界面变化后请从头获取。
- `mode` 默认为 `default`。`extended` 请求字体信息，`unfiltered` 包含隐藏控件且强制使用 JSON，适合诊断。执行动作前仍需确认节点可见、位置正确。

## 脚本生命周期

| 工具 | 主要参数 | 行为 |
| --- | --- | --- |
| `create_script` | `name, content, language?, input_schema?` | 保存新脚本，不执行。新客户端应明确传 `javascript` 或 `steps-v1`；省略语言保留旧 MCP 的步骤脚本语义 |
| `get_script` | `id, revision?` | 读取当前脚本或指定历史版本 |
| `update_script` | `id, expected_revision, name?, content?, language?, input_schema?` | 一次生成一个新版本；完整替换传入的正文 |
| `apply_script_patch` | `id, expected_revision, patches` | 原子应用精确文本修改，生成一个新版本 |
| `trash_script` | `id, expected_revision` | 移入回收站，保留版本和状态 |
| `restore_script` | `id, expected_revision` | 从回收站恢复 |
| `delete_script` | `id, expected_revision` 或 `id, expected_updated_at` | 永久删除，保留旧 API 的永久删除语义 |
| `purge_script` | `id, expected_revision` | 永久删除入口 |
| `list_script_versions` / `list_script_revisions` | `id` | 同一接口的两个名称，返回不可变历史版本 |
| `get_script_revision` | `id, revision` | 返回指定版本的完整源码及元数据 |
| `restore_script_revision` | `id, revision, expected_revision` | 把历史源码、语言、参数定义恢复为新版本，不改写历史 |
| `copy_script` / `export_script` / `import_script` | 见工具 schema | 复制或传输脚本，均不执行 |

`expected_revision` 和旧 `expected_updated_at` 不能同时传。旧 `update_script` 的时间戳 CAS 仍支持修改名称或正文；修改语言或输入定义须使用 `expected_revision`。

精确修改示例：

```json
{
  "id": "script-id",
  "expected_revision": 3,
  "patches": [
    {"old_text": "const delay = 1000;", "new_text": "const delay = 2000;"},
    {"old_text": "console.log('old');", "new_text": "console.log('new');"}
  ]
}
```

`patches` 最多 100 项，按数组顺序作用于内存中的完整正文。每个 `old_text` 必须非空且恰好出现一次；不做模糊匹配或批量替换。全部匹配成功后才通过脚本库 CAS 保存一次。任何一项缺失、多次匹配、超出长度限制、并发版本冲突或事务写入失败，都不会留下部分修改。空 `new_text` 表示删除匹配文本。

## 持久变量

`get_script_state {"script_id":"...","key":"amount"}` 返回：

```json
{"script_id":"...","key":"amount","value":"406.31","version":2,"updated_at":1234567890}
```

不存在的键返回 `value:null, version:0`。省略 `key` 列出全部；`list_script_state {"script_id":"..."}` 是这个列举操作的别名。

`set_script_state` 接受任意 JSON `value`。新键可省略 `expected_version` 或传 0；更新已存在的键必须传读取到的版本。`delete_script_state` 也要求 `expected_version`。执行中的保存脚本只能访问自身 `script_id` 的状态；内联脚本没有持久状态命名空间。JavaScript 可用 `hdc.state.get/set/delete` 调用同一能力。

## 执行与查询

开发版的 `run_javascript` 和 `execute_script`（JavaScript）默认不设运行截止时间。省略 `timeout_ms` 或传 `0` 即可，主动设限时可传 100–2147483647 的整数毫秒值。旧客户端若仍传 `120000`，脚本仍会在两分钟后超时。独立运行可通过 `cancel_run` 或运行中心停止。长任务建议使用异步接口，避免同步请求受客户端网络超时影响。

AI 工具调用仍受当前回合的 30 分钟预算约束。后台系统计划仍保留 90 秒执行时限。`execute_script` 的 `steps-v1` 使用原有的 100–120000 毫秒范围，默认 120000。单次 `hdc.runtime.sleep`、`setTimeout`、`setInterval` 最多接受 2147483647 毫秒，脚本可多次等待。

`execute_script` 的两个互斥来源：

```json
{"script_id":"...","revision":3,"parameters":{"amount":"406.31"},"idempotency_key":"sync-001"}
```

```json
{"language":"javascript","source":"console.log(hdc.inputs.amount)","parameters":{"amount":"406.31"}}
```

独立请求立即返回持久 `run_id`；在已有 AI 根运行内调用时继承根运行和设备锁，直接执行并返回结果。旧 `run_script`、`run_javascript` 仍同步等待，不会因改为异步而提前报告完成。

| 工具 | 参数 | 返回 |
| --- | --- | --- |
| `get_run` | `run_id, include_source?` | 当前客户端拥有的单个运行 |
| `list_runs` | `limit?, before?, include_source?` | 当前客户端拥有的运行列表 |
| `read_run_events` | `run_id, after?, limit?` | `sequence` 大于 `after` 的事件 |
| `cancel_run` | `run_id` | 幂等请求取消该运行 |

`get_run`、`list_runs` 默认从 `request` 中省略 `source`，保留 `sourceLength` 和 `sourceOmitted:true`；`include_source:true` 返回不可变源码快照。其他字段及原有列表形状不变。查询不会修改持久记录中的源码。

所有工具结果保留文本兼容输出，并提供结构化的 `ok, run_id, code, message, retryable, effect_status, data`。`effect_status` 为 `none/confirmed/partial/unknown`；未知效果不会被后续成功覆盖。未知结果会阻止新的设备操作，仍允许只读观察；需要在 App 运行中心核对实际界面并确认后才能继续。MCP 不提供自动确认核对锁的工具。

## 一次性计划

计划工具包括 `create_schedule`、`get_schedule`、`list_schedules`、`update_schedule`、`delete_schedule`、`set_schedule_enabled` 和 `list_occurrences`，使用 `scripts` 授权。服务端传入真实客户端身份，参数不能指定或覆盖身份；读取、修改及执行记录均按所有者隔离。

创建需指定 `script_id, due_at, hdc_port`，可传 `script_revision, parameters, name, expires_at, enabled`。修改、删除、启停均要求 `expected_revision`。更新不能更换 `script_id`；更换脚本需新建计划。

时间为 UTC Unix 毫秒。启用的计划须位于未来 30 天内，执行窗口最长 24 小时。仅支持 `recurrence:"once"`，不支持重复计划。系统调度不是精确定时器；迟到或过期状态可由 `list_occurrences` 查询。`get_capabilities.scheduling` 返回当前系统支持状态及实际限制。

## 协议与验证

实现提供旧版初始化会话和 MCP `2026-07-28` 的无状态 JSON 响应模式。新版请求按固定规范校验 `_meta`、`MCP-Protocol-Version`、`Mcp-Method`、`Mcp-Name`；支持 `server/discover`、结果类型及私有缓存提示。仅声明实现的能力，未实现的 Tasks 和订阅不会出现在声明中。

本地回归位于 `tools/test-run-v2.cjs`：使用生产 MCP、运行服务及脚本库代码和真实 SQLite，覆盖原子修改/回滚/CAS、别名、永久与可恢复删除、授权隔离、运行取消、核对锁、审计失败及协议校验。`tools/test-mcp-lifecycle.cjs` 覆盖服务生命周期。这些测试不替代模拟器或真机的跨 App 验证。
