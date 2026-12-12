# 后台保活与隐藏界面操作

核查时间：2026-12-08；目标设备：Mate 70 / HarmonyOS 7。

## 当前 HdcCtl 能做什么

| 场景 | 当前实现与边界 |
| --- | --- |
| 用户切到其他 App，AI 继续请求模型、等待和调用工具 | 已实现后台任务 owner 与可选执行胶囊；系统仍可能限制或撤销后台任务，需目标手机验证。 |
| AI 点击、输入和读取其他 App 页面 | 现有 HDC 截图与 UI 自动化针对可见主屏。HdcCtl 自身可以在后台，但目标页面仍占用主屏。 |
| 用户使用 App A，AI 在隐藏界面独立操作 App B | 尚未实现；不能通过 Worker、原生 Node、后台服务或保活权限直接获得。 |
| 文件处理、脚本管理、代码执行或服务 API | 不依赖跨 App 可见界面，适合后台执行；具体能力受权限、网络和后台调度约束。 |

## 小艺确实支持，但不能据此推导第三方权限

华为的小艺说明列出了 Mate 70 和 HarmonyOS 7，并明确提供任务隐藏后继续执行的交互。该文档说明的是产品行为，没有公开小艺内部采用的显示、截图和输入实现。不能把“虚拟屏”当作已经确认的小艺内部架构。[小艺帮帮忙服务说明](https://consumer.huawei.com/cn/support/content/zh-cn16073021/)

公开 SDK 有组成类似方案的部分接口，但有独立门槛：

1. `display.createVirtualScreen` 与 `makeUnique` 需要 `ohos.permission.ACCESS_VIRTUAL_SCREEN`。官方将其列为 `system_basic`、系统授权的受限权限，当前列明的申请场景为连接车机的视频或导航功能；普通手机 Agent 不应假定可以获批。[虚拟屏接口](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-display/) · [受限权限](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/restricted-permissions/)
2. `startAbility` 的 `StartOptions.displayId` 可以指定屏幕，但该参数不会替调用者创建屏幕、授予权限，也不能单独完成输入和截图路由。[启动参数](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-references/js-apis-app-ability-startoptions/)
3. API 26 的 `inputEventClient` 提供带 `displayId` 的触控输入，但需要 `CONTROL_DEVICE`；当前公开接口仅支持 PC/2in1，其他设备创建控制器会返回不支持。该权限虽已列出智能体应用场景，设备支持仍是 PC/2in1。[输入事件注入](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-inputeventclient/) · [受限权限](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/restricted-permissions/)

HDC 无线调试授权不是上述第三方 HAP 权限的自动授权。当前项目也没有验证 HDC shell 能在零售 Mate 70 上提供完整独立显示链路。因此既不承诺普通 HAP 已可实现，也不将“所有可能的系统合作或调试路径永远不可行”作为结论。

## 后续路线

- 优先让已授权的 Agent 在切换应用后继续工作；需要 GUI 的步骤明确显示目标页面并提供停止入口。
- 对可通过服务 API 完成的任务直接接入服务，减少抢占主屏；这与模拟点击是不同执行方式。
- 如需验证隐藏界面方案，先确认手机上可获得的权限和系统能力，再分别验证创建独立显示、启动目标应用、获取该显示图像、定向注入输入、输入法/弹窗隔离和结束后的清理。任一环节未通过都不能称为完整支持。

本次未给 HAP 声明上述受限权限，未增加虚假的“后台隐藏操作”开关。
