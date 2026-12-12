# 手机 Agent 的远程 SSH 命令

`phone_ssh` 已接入纯 Node SSH 协议执行器。设置入口为 **设置 → SSH**，不依赖手机安装 `ssh`、`ssh-keygen`、Bash、PTY 或额外 arm64 SSH 静态库。只连接用户在原生设置页配置的一个服务器；模型参数只有命令、远程目录和超时，不能传入新主机、密码或跳过验证。

## 配置与使用

1. 输入服务器地址、端口和用户名。从服务器管理员或其他可信渠道取得该服务器的 OpenSSH `SHA256:` 主机指纹；不能用未经核实的扫描结果直接替代核实。
2. 保存并启用服务器设置。主机指纹必填，接收的公钥指纹不一致会在认证前拒绝连接。不会自动接受首次连接或主机密钥变更。
3. 输入密码，或完整 PEM / OpenSSH 私钥及可选口令，点击“设置本次凭据”。服务器元数据持久保存；凭据只保存在本次应用进程内存，不写入 Preferences、工作区、AppStorage 或聊天记录。重启应用需重新输入。
4. 可让 Agent 使用 `phone_ssh` 执行例如 `pwd`、`uname -a` 等命令。远程目录使用 POSIX shell 引号；不会把手机私有工作区路径映射到服务器。

修改主机、端口、用户名或指纹，以及禁用 SSH，会清除旧凭据。另有“清除本次凭据”按钮。清除只影响后续连接，不能撤销已经发出的远程命令；JavaScript 字符串与已启动 Worker 的临时副本也不构成可证明的内存擦除。

损坏或不兼容的 SSH 元数据会禁用该可选功能并显示错误，原配置保留供用户重新保存，其余 Agent 仍可启动。系统设置存储不可用也不会阻断主引擎。

## 实现选择

- 固定 DSH 的 `environment-ssh` 是 OpenSSH 子进程传输，还依赖 `ssh-keygen`、远端 Node daemon 和可能的 ripgrep 安装，不能直接当作手机已有能力。
- Swai `remote_bash` 使用自研 C++ SSH，且允许空 `expectedFingerprint`；本项目没有复制该默认行为。
- 使用固定 [ssh2 1.17.0](https://github.com/mscdex/ssh2) 协议实现和 [TweetNaCl 1.0.3](https://github.com/dchest/tweetnacl-js) 的现成 `crypto_onetimeauth`。npm lock 固定依赖，生产包不依赖可选原生加速模块。
- `ssh2` 的默认 Poly1305 模块会加载 WebAssembly，手机 `--jitless` 没有 WebAssembly。`ssh-runtime.mjs` 通过 Node 26 的 `module.registerHooks`，只匹配固定 `ssh2` crypto 模块对 `./crypto/poly1305.js` 的解析，将其替换为 TweetNaCl 适配；初始化完成立即移除 hook。不修改第三方源码字符串，不自行实现密码算法，不降低主机认证或加密要求。
- 适配校验精确依赖版本、调用签名和包长度。RFC 7539 标准向量与强制 `chacha20-poly1305@openssh.com` 的真实 SSH 连接均在 `--jitless` 下通过。

## 执行与取消边界

每个命令在独立 Worker 中连接，最多两个并发连接。命令最多 16 KiB，总超时 1–120 秒，默认 30 秒，连接握手最多 15 秒。标准输出和错误合计最多 64 KiB，UTF-8 字符边界完整；已知凭据被从输出和错误中清除。

停止先尝试发送 SSH `TERM`、关闭通道和连接，再终止 Worker。超时或输出超限也会关闭连接。远端服务器可能忽略信号，已发生的副作用和脱离会话的进程可能继续，工具会明确说明。不能将其当作远程事务回滚。

原生内部路由 `hdcctl_ssh_profile` 只向经过随机令牌鉴权的 Node 宿主提供本次凭据，不作为模型工具注册，不写结果文件。该设计避免普通聊天与工具记录接触密码；整个可执行 Node/Python Agent 仍不是针对恶意代码的独立强沙箱。

## 验证

`tools/test-agent-ssh.cjs` 在本机 `127.0.0.1` 建立真实 SSH server，执行实际子进程命令，未连接用户远端。`--jitless` 下 16 项覆盖密码和加密 OpenSSH 私钥认证、认证前指纹拒绝、缺凭据、认证失败、RFC Poly1305 向量、强制 ChaCha20-Poly1305、非零退出码、凭据脱敏、输出限制、取消、超时、目录引号、原生配置保存/清除/损坏隔离，以及真实 DSH `phone_ssh` 经鉴权桥读取配置后执行命令。

这些结果证明本地协议与工具链路可用；OHOS arm64 库和真机网络环境仍需最终验收。当前没有交互 PTY、SSH agent 转发、跳板机配置或 SFTP 工具入口。
