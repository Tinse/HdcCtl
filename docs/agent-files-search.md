# 手机 Agent 文件搜索

已接入真实 DSH 插件的 `glob` / `grep`，执行时不依赖桌面 ripgrep、find、Bash 或无线调试。原有 `read` / `write` / `edit` 继续使用 DSH `dsh-fs-local` 的 Node 文件后端；该后端通过 `node:fs/promises` 读写，不需要子进程。

## 为什么需要适配

本次固定的 DSH `0.2.3-alpha.4` 在 `dsh-tool-fs-search` → `dsh-util-ripgrep` → `@vscode/ripgrep` 中解析平台可选包，然后经过 `ctx.subprocess` 执行二进制。没有 OHOS 平台包；仅替换 subprocess 也无法绕过之前的二进制解析失败。

Swai 的 `swai-fs-search.mjs` 提供了纯 Node 遍历思路，但还包含工作区外的 shell / HTTP 回退。HdcCtl 使用独立插件，保留 DSH 参数解析与 `glob` / `grep` 名称，不复制外部目录回退，不修改安装包源码字符串，不增加匿名接口。

宿主 profile overlay 禁用 `tool-fs-search`，插入 `hdcctl-fs-search`（`agent_bridge/fs-search-tools.mjs`）。插件通过真实 `ctx.tools.register(defineTool(...))` 注册。原有读写、编辑、文件观察与冲突保护仍由 DSH 负责。

## 能力与边界

- `glob` 支持 `**`、basename、brace（例如 `*.{ts,mjs}`）、隐藏文件，按修改时间返回文件。
- `grep` 支持逐行 JavaScript Unicode 正则和前置 `(?i)` / `(?m)` / `(?s)`，支持一个 `include` glob。它不是完整 ripgrep / PCRE 语法，工具说明中明确区分。
- 搜索范围限定为 `HDCCTL_WORKSPACE_ROOT`，相对路径基于会话工作目录；绝对路径必须仍在同一工作区内。逐级 canonical 检查、`O_NOFOLLOW` 和 OHOS `/proc/self/fd` 核验阻止通过符号链接读取外部内容。
- 搜索包含隐藏与 ignored 文件，排除 VCS 目录和符号链接。grep 跳过二进制、非 UTF-8 文件，并附注说明。
- 每次最多遍历 20,000 个目录项、10,000 个文件、32 层目录；grep 单文件最多 2 MiB、总读取 32 MiB；最多保留 2,000 个结果且结果数据最多 2 MiB。达到扫描、大小或结果预算时返回 `complete: false` 和 `INCOMPLETE`，不得把部分结果当作“没有匹配”。
- 匹配行预览最多 2,000 UTF-8 字节，保持字符完整并提示使用 `read` 读取正文。
- 正则和文件遍历在独立 Node Worker 中运行。最多两个并发 Worker，10 秒硬超时；取消会终止 Worker，并等待其退出后释放名额。病态正则不会卡住宿主聊天线程。

这些是搜索工具的路径与资源限制，不是整个 Node / Python Agent 的强沙箱。目录被其他程序同时改名时会拒绝可疑路径或报告不完整；不承诺文件系统快照一致性。

## 验证

`tools/test-agent-search.cjs` 的 11 场景覆盖：glob 语义、Unicode / CRLF grep、路径范围、symlink / junction、二进制与非法 UTF-8、扫描 / 返回 / 文件大小限制、UTF-8 预览、实际病态正则超时、运行中取消、两个并发 Worker 资源回收，以及实际 Cordis `ToolsService` + DSH native root registry 的插件注册和执行。测试无需 ripgrep 二进制。

宿主整包与 arm64 真机运行结果单独记录；桌面 Node 回归不等于 OHOS 真机验收。
