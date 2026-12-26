# 用电脑端 Agent 操作 HdcCtl

如果已经接入了名为 `hdcctl-pc` 的 MCP 服务，先读 [操作 Skill](pc/skills/hdcctl-phone/SKILL.md)，然后调用 `pc_refresh` 并查看实际工具列表。支持读取文件的 Agent 可以直接读这个 Skill，无需安装到固定目录。

## 第一次接入

1. 手机和电脑接入可互通的可信网络。手机打开无线调试，在 HdcCtl 的「设备」页填入无线调试端口，点「连接设备」。确认已连接后，在「MCP」页点「启动服务」。
2. 电脑准备 Python 3.11 或更高版本。按 [连接与启动说明](docs/pc-agent.md) 配置 `HDCCTL_ENDPOINT` 和 `HDCCTL_TOKEN`。使用手机 MCP 页的完整地址和客户端令牌，或兼容配对码。令牌变量只放令牌本身，程序会添加 Bearer 前缀。文档中的盘符和路径按实际解压位置替换。
3. 在本目录运行 `python pc/hdcctl-pc.py doctor`。看到 `online` 为 true 后，按文档把 `pc/hdcctl-pc.py` 的绝对路径和 `serve` 参数配置到 Agent 的 stdio MCP 服务，确保该进程能读取上述两个环境变量。如需共享网页协作台，在 `serve` 后追加 `--dashboard`。使用外部 Agent 无需为协作台另配模型密钥。
4. 在 Agent 内调用 `pc_refresh`，刷新工具列表，再用 `pc_observe` 确认能读取当前手机画面。遇到权限不足，核对手机端给该客户端授予的权限。

## 操作前先分清连接方式

- 使用 PC Bridge 时，`pc_*` 管理会话和任务，`phone_*` 调用手机工具。交互操作需要同一个常驻服务持有观察画面。不要用多个一次性 CLI 进程串联 `pc_observe` 与 `pc_action`。
- 如果 Agent 已经通过 HTTP 直连手机 MCP，查看 [手机接口文档](docs/mcp-v2-api.md) 和当前 `tools/list`。工具直接叫 `observe`、`screenshot`、`get_script_docs` 等，没有 Bridge 提供的 `pc_*` 会话工具。
- 编写脚本时先查 `phone_get_script_docs` 或直连时的 `get_script_docs`。长任务保留原任务编号。断线后先查原运行，避免重复操作。根据新的画面验证用户目标是否完成。

本包只含 PC 端程序和文档。新电脑默认有独立的本地历史，不能从本包恢复旧电脑的会话。手机端已有脚本可用 `phone_list_scripts` 或直连时的 `list_scripts` 查询。
