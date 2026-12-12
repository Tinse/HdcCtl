# MCP、脚本与执行一致性审计辅助资料

审计日期：2026-12-12。范围：当前本地源码中的 HDC、MCP、QuickJS、步骤脚本及 WorkScheduler 路径。本文为重设计依据，**不表示建议已实现或经过真机验证**。未运行脚本、未操作设备、未改产品代码。旧 DSH/Node/Python 文件不作为当前默认产品能力依据。

## 1. 已有基础与需要保留的行为

- `ScriptRepository.ets:59` 将同进程写入串行化；`:85` 以 `updatedAt` 检查冲突；`:100` 磁盘提交成功后再更新内存并通知 UI。不能在重设计时退化成最后写入者直接覆盖。
- `ScriptStore.ets:34` 读取失败保留原文件，`:81` 使用临时文件、完整写入检查、fsync、rename。它解决同进程提交基础，但不是完整的跨进程事务或版本历史库。
- `JavaScriptRunner.ets:28` 提供与执行器同语法的仅编译检查；`:35` 运行有总时限、取消、日志增量和显式暂停点；`:96` 禁止递归执行脚本以避免单队列死锁。
- `script_engine.cpp:190` 有 32 MiB 内存和 512 KiB 栈限制；`:113` 限制 64 个定时器；`:184` 限制总运行时长至 120 秒。原生执行不是任意 Node 环境，未直接注入 require、fetch、localStorage。
- `ScriptScheduleRepository.ets:69` 使用持久存储 CAS；`ScheduledExecutor.ets:25` 将遗留 claimed 转 interrupted，不自动重放；`:35` 明确结果未能持久化时操作可能已完成。
- `ScheduledDeviceRunner.ets:16` 执行前和每次工具前检查锁屏；`:36` 不从后台建立新的调试授权；`SystemSchedule.ets:8` 明确系统延迟任务不是精确闹钟。
- `BackgroundGuard.ets:97` 管理共享后台任务所有者，包含系统暂停/撤销与短时保护状态。后台保护不等价于设备执行锁，也不等价于隐藏屏幕自动化。

## 2. 高优先级一致性缺口

| 编号 | 证据 | 当前行为与影响 | 设计裁定 |
| --- | --- | --- | --- |
| E01 | `pages/Index.ets:539`、`:550`；`hdc/Script.ets:93`、`:124` | 本地步骤循环捕获失败后继续；MCP 步骤首错停止。同一脚本因入口不同执行不同后续操作 | 所有入口统一执行器；默认首错停止，显式声明的非关键步骤才允许继续；最终状态不得把带失败的运行简单记为成功 |
| E02 | `hdc/Script.ets:20`、`:55`、`:60` | 非法数字退化为 0；delay 期间没有取消轮询；screen 在 MCP 传 null 时静默无操作 | 完整解析/类型/坐标验证在任何副作用前完成；等待可取消；screen 返回明确截图产物，各入口同语义 |
| E03 | `pages/Index.ets:523`、`:579`、`:619`；`quickjs/schedule_lease.cpp:13`；`hdc/ScheduledExecutor.ets:19` | JS 的 running、UI 的 busy/running、调度 flock 是不同约束。调度锁只有调度路径使用，HDC 命令队列也只能保证单条串行 | 单设备 RunCoordinator/执行租约跨 UI、AI、MCP、调度全部强制使用；保护整个相关 UI 操作序列而非单个点击 |
| E04 | `entryability/ScriptWorkAbility.ets:45`；`hdc/ScriptSchedulePolicy.ets:29` | 回调传 task.scriptVersion 自身作为“当前版本”，并未读取当前脚本，因而此路径不能检测编辑/删除；快照确实保留旧内容 | 不保留含混“运行最新脚本”。任务绑定不可变 revision；编辑不替换旧任务内容，界面展示旧版本；删除脚本默认先取消其未执行任务。若选择“编辑即失效”，必须事务落库并实际检查 |
| E05 | `hdc/McpServer.ets:909`、`:395`、`:788` | 所有 notification 直接丢弃，包括 cancelled；全服务只有一个 sessionId，DELETE 清全局变量 | 请求身份与会话独立；支持对具体运行取消；同一客户端断开不能取消其他客户端；或者采用明确无状态会话模式，不能混用假会话 |
| E06 | `hdc/McpServer.ets:238`、`:241`、`:941` | 执行源码同步等待最后结果，无持久 runId、进度拉取、重连后结果查询、按已保存版本运行 | 新增 execute_script/get_run/list_runs/cancel_run/read_run_events；保留旧接口为兼容适配层 |
| E07 | `hdc/ScriptStore.ets:11`；`components/ScriptWorkspace.ets:273`、`:513` | 已保存脚本没有 language 字段，用户需选择解释器；调度只运行 JS，却可从同一无类型编辑器建立 | JavaScript 为新建默认；历史步骤显式 steps-v1；单一运行按钮依据语言执行；迁移不能仅凭扩展名/弱正则自动确定后立即运行 |
| E08 | `hdc/McpServer.ets:307`、`:964`、`:1259`；`quickjs/script_engine.cpp:86` | 参数容错转换、文本结果嵌套 JSON、UI 树文本截断；MCP 8 MiB 请求/20k 文本与 JS 256 KiB 桥接结果限制不一 | 唯一 schema 校验器和输出模型；结构化数据、分页、产物引用；统一声明边界并逐层检查，避免截图成功却在 JS 桥接失败 |
| E09 | `hdc/McpServer.ets:1325` | wait_for_text 内 500ms 轮询无 stopFlag 检查；文本默认模糊匹配且取第一个匹配 | wait 贯穿 cancel/deadline；选择器默认要求唯一，重复返回 AMBIGUOUS_TARGET；显式 index 才按索引选择 |
| E10 | `hdc/JavaScriptRunner.ets:6`；`quickjs/script_engine.cpp:198` | JS 有局部变量，但没有专属持久状态 API、参数模式、结构化返回模式；文件工具不是稳定脚本状态契约 | 明确内存变量/运行参数/跨运行状态三种生命周期，新增脚本状态仓库与有版本读写 |

## 3. 当前 MCP 注册表完整清单

以 `McpServer.ets:134` 起的实际 `TOOLS` 为准，共 **46** 项；README 中“45 个”已经与代码不一致。动态能力/工具数量应自动生成。

| 当前组 | 工具 | 数量 |
| --- | --- | --- |
| 设备 | device_info、shell、hilog、get_param、list_processes、wake_up、lock_screen、screen_timeout | 8 |
| UI | screenshot、screen_ocr、find_image、get_ui_tree、tap、long_press、double_tap、swipe、drag、fling、press_key、input_text、tap_text、wait_for_text、clipboard_set、clipboard_get | 16 |
| 应用 | list_apps、app_info、launch_app、stop_app、current_app、clear_app_data、install_app、uninstall_app | 8 |
| 文件 | list_dir、read_file、write_file、delete_file、file_stat | 5 |
| 脚本库 | list_scripts、get_script、create_script、update_script、delete_script | 5 |
| 脚本 | run_script、run_javascript、check_javascript、wait | 4 |

分类合计 **8 + 16 + 8 + 5 + 5 + 4 = 46**。设计文档与 UI 工具分组应取注册表生成，不手填数量。

## 4. 统一执行模型建议

`UI / AI / MCP / Schedule → ToolRegistry → RunService → DeviceCoordinator → DeviceAdapter / QuickJS / StepsAdapter`。

ToolRegistry 每条声明名称、版本、输入/输出 JSON Schema、能力前置条件、调用上下文可用性、影响范围、取消能力、幂等类别、允许等待时长。任何入口调用同一校验和授权路径。仅将工具“隐藏”于模型上下文，不应构成权限控制；执行端仍须校验。

每次运行保存：runId、origin、principalId、conversationId、scriptId/revision、sourceHash、参数快照（敏感值以安全引用替代）、deviceId、requestedAt、startedAt、deadline、state、lastEventSeq、effectStatus、error、artifacts。运行固定使用不可变版本；编辑生成新 revision，不改正在执行的内容。

状态建议：queued → preparing → running → waiting_user / waiting_condition → running → succeeded / failed / cancelled / timed_out / interrupted。正在停止时可显示 cancelling；它不能先对用户宣布 cancelled。`effectStatus` 独立为 none / partial / confirmed / unknown，避免把“请求已取消”误当“副作用已撤销”。

设备 UI 是独占资源。一个逻辑运行持有排他租约，子工具继承租约，不二次排队造成死锁。只读脚本库查询可并发；屏幕观察虽不改变 UI，也依赖当前拥有者状态，应归入同一序列或明确只读旁观。未知 shell 命令按可能改变设备处理。纯计算脚本可不取设备租约，但第一次使用设备前必须取得，不能绕过仲裁。

租约须覆盖所有进程，使用原生 flock/系统等效排他机制持有进程存活期。数据库另存 owner token、runId、heartbeat 与 generation 做诊断/防迟到提交；不要仅凭 heartbeat 超时就强抢仍持有 OS 锁的设备。锁释放不证明最后一条设备命令未生效；新运行前需核对前台状态。进程死亡由 OS 释放锁，遗留 running/claimed 运行记 interrupted/effect unknown，不自动重放。

等待用户手动登录/验证时不让另一自动化悄悄抢占目标页。可保留逻辑占用并允许显式停止/接管；若释放物理执行槽，恢复必须重新申请、重新定位并验证前置条件，不沿用旧坐标。

服务监听、HDC 连接、后台保护、设备执行租约是四个不同状态；界面分别展示。MCP 正在监听时关闭主页面，不应等于停止运行；监听被显式关闭后是否继续已接受运行需有一条明确策略，建议关闭新接入、让已接受运行在运行中心可取消，避免静默终止未知副作用。

## 5. 接口与脚本完整性

- `execute_script({script_id, revision, inputs, request_key, queue_policy})` 接受后立即返回 runId。首次接受前校验脚本、参数、权限与版本，再原子记录请求 key → runId。重发同 key 同内容返回原 runId，不重复运行；同 key 不同内容拒绝。客户端用 get_run/read_run_events 查询，重连不会丢结果。
- `run_script` 与 `run_javascript` 保持旧参数和结果适配，对旧客户端保留同步等待；内部也创建 runId。超时后返回 runId 和已知状态，明确结果可能未完成，不能简单建议重试。避免未经协商改变旧接口 envelope。
- `get_run/list_runs/cancel_run/read_run_events` 均限定调用者访问权限；事件按 seq 游标分页。MCP 请求取消映射到所属运行，但若协议定义“断开不取消”，必须与普通网络断开区分。
- 工具成功响应提供 `structuredContent` 及简短可读 text，旧 JS deviceCall 可继续 `{text,imageB64}`；新脚本 SDK 直接返回类型化 data，不再要求 JSON.parse(JSON.parse(...))。
- 错误具有稳定 code、message、stage、retryable、effectStatus、runId、fieldErrors 或恢复动作。重试策略基于动作语义：读取可有界重试；追加、发送、点击确认等操作遇未知结果先检查状态，不能通用“失败再点击一次”。
- UI SDK 应支持结构化 `query/waitFor/act/setText/assert`，选择器含 bundle、窗口、文本/ID、类型、区域和关系；结果含 snapshotId/时间/坐标/匹配数。act 检查快照新鲜度、前台应用和唯一性；stale 重新观察，不能默用旧坐标。
- setText 表示替换整个值并回读；appendText 才表示追加。金融记录、金额等保留 decimal 字符串或 integer minor units，不强迫二进制浮点加减。
- 录制生成草稿及来源信息，优先稳定节点，再文本，再截图匹配/坐标；把点击间隔转为条件等待并允许人工编辑；录制并不能推断用户意图、幂等性和通用正确性。
- JavaScript 常规变量仅本次运行有效；inputs 是不可变运行参数；`state.get/set/delete/update` 是脚本命名空间跨运行 JSON 状态，原子提交且有版本 CAS。显式允许共享 namespace 才跨脚本访问；敏感值走安全存储引用，不能把工具日志当状态库。
- 脚本包包括 manifest、不可变 revisions、README/参数说明与附件。依赖采用显式固定版本，限制循环导入和权限升级；第一版可不支持外部 npm 依赖，但必须在能力页明确。脚本间复用采用版本固定库函数/模块，不能简单开启嵌套 run_javascript 绕过单执行器约束。
- 删除脚本默认进入回收站，原子取消未执行调度；正在运行的脚本仍持有快照，选择“停止并删除”必须等待真实停止结果。恢复旧脚本不自动恢复已取消调度。历史运行保留 revision 标识或必要来源快照，数据清理策略另外定义。
- 导入先做大小/版本/schema/重复名检查，展示来源与差异，生成草稿；不自动执行。备份/导出可选脚本、参数定义、非敏感状态、历史元数据；密钥默认排除并在导入后标记“需重新配置”。

## 6. 调度裁定

最小完整调度面应具备新建、列表、查看、暂停/恢复、修改、删除、触发历史，UI/AI/MCP 共用数据与权限。一次性和重复规则都转成具体 occurrence（计划实例），每个实例有独立 claim/runId；否则重复任务的“已完成”与下次运行混为一谈。

任务固定 script revision、时区、规则、deadline/lateness window、设备条件、冲突策略、误点/失败恢复策略。UI 必须写“预计执行、允许延迟”，不得暗示 WorkScheduler 保证秒级或锁屏执行。重复规则、重启恢复、时区改变、夏令时同一时刻出现两次/不存在，均以 occurrence key 去重，并显示下一次当地时间。

新脚本 revision 不自动升级已授权调度；提供批量“更新到该版本”，展示 diff 并重新验证。删除源脚本默认取消待执行实例，跨进程事务下记录 tombstone。若以后允许脱离脚本保留独立快照任务，应在 UI 明示“独立任务”，不能由删除产生隐藏残留。

## 7. 分层验收与优先级

P0：所有入口语义一致、跨入口独占、真实取消/未知结果、不丢脚本和冲突草稿、明确脚本语言、runId 持久运行中心、单次请求幂等、多客户端 MCP 隔离。未闭合前不扩大自动化能力。

P1：参数与返回 schema、结构化 UI 选择器和替换输入、持久脚本状态、版本历史/回收站/导入导出、MCP 能力与条件自检、调度 CRUD 与历史。P2：模块复用、高级调试器、性能增量树等，须由测量证明收益。

| 验收场景 | 通过标准 |
| --- | --- |
| UI、MCP、AI 分别执行相同含失败步骤脚本 | 三处均在同一步停止，日志与最终状态一致，失败后的计数器没有变化 |
| UI 长脚本期间 AI/MCP/调度同时要求点击 | 只有一个设备拥有者；其余显示排队或明确 busy，不能交错点击 |
| 请求 execute_script 响应丢失后用同 key 重发 | 返回同 runId，设备动作次数不增加；参数不同返回冲突 |
| 延迟、条件等待、计算循环时取消 | 有界停止后续动作；已发送命令状态为已完成/部分/未知；不谎报回滚 |
| 设备命令超时但实际成功 | 运行不自动再提交；可以通过读状态核验并标记结果 |
| 进程在提交前、动作后、结果持久化前死亡 | 重启后状态可解释，动作后场景标 unknown，不自动重演 |
| 两客户端初始化、断开或取消其中一方 | 对另一方会话/运行无影响；run 查询访问受限 |
| 同步编辑、重命名、删除和执行 | 执行绑定 revision；过期编辑拒绝；草稿可恢复；删除取消未来调度 |
| 历史脚本迁移、损坏存储、导入重复名 | 原数据保留；语言待确认则不可直接执行；恢复/另存路径可达 |
| 旧步骤 screen 与非法坐标 | screen 有可见产物或明确 unsupported，非法坐标在任何动作前拒绝 |
| 控件重复、WebView 树空、页面变动 | 不点任意第一个；支持有证据的 OCR/视觉退路；无证据则报告需人工处理 |
| 脚本 state 更新并发/中途失败/重启 | 单 key CAS 不覆盖他人；提交粒度清楚；重启能读到已提交值 |

性能验收须先记录代表性设备基线：观测/动作端到端耗时、UI 树与图片字节量、模型输入 token、客户端往返次数、队列等待、后台中断次数。优化优先减少重复全树、避免 base64 在多层 JSON 中复制、按需传图、条件等待替代固定延迟；不要以削减校验或盲目并行点击换取表面速度。性能指标标为目标/待测，不能凭设计声称提升百分比。
