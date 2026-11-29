# HdcCtl — 纯 ArkTS 复刻“大圣自动点击器”核心能力（API 26 / HarmonyOS 7.0）

不依赖无障碍服务。App 自己作为 **hdc 客户端**，通过 TCP 连接本机 hdcd（无线调试端口），
完成会话握手 → RSA-3072 签名鉴权，然后用 `uitest` 指令实现截屏 / 点击 / 滑动 / 按键 / UI 树 / 启停应用。
已在 HUAWEI Mate 70 Pro 优享版（HarmonyOS 7.0.0.111 / API 26，hdcd Ver 3.2.0f）实机跑通全部功能。

## 功能
- 连接：填入「开发人员选项 → 无线调试」显示的端口（本机 12345），点“连接”（首次需在系统弹窗允许调试，可永久允许）
- 屏幕页：截屏预览；点图=点击、拖动=滑动（自动坐标映射，带注入防重入保护）；返回 / 主页 / UI 树 / 前台应用
- 坐标操作：点击、长按、双击、滑动（x1 y1 x2 y2 速度）
- 应用：启动 `aa start`、停止 `aa force-stop`、`bm dump -a` 应用列表
- 脚本页：任意 `hdc shell` 命令；步骤脚本（tap/long/double/swipe/back/home/delay/text/start/kill/screen/shell）
- 日志页：状态、流量统计（同时输出到 hilog，tag `JSAPP`，可用 `hdc shell hilog | grep HdcCtl` 看）
- 关于页：公钥指纹、重置密钥

## 工程结构
```
HdcCtl/
├─ AppScope/app.json5              bundleName=com.gtc.hdcctl
├─ build-profile.json5             compatibleSdk 5.0.0(12) → targetSdk 26.0.0
├─ entry/src/main/ets/
│  ├─ hdc/HdcProto.ets             字节缓冲 / protobuf / TLV / HW 帧（108 字节通道握手仅 PC 本机 hdc client↔server 使用）
│  ├─ hdc/HdcAuth.ets              RSA3072 密钥持久化、X.509 PEM 导出、PSS-SHA512 签名（算法串多候选自适应）
│  ├─ hdc/HdcClient.ets            TCP 连接、会话握手、鉴权状态机、命令队列
│  ├─ hdc/Device.ets               截屏(uiTest screenCap+base64)、uiInput、dumpLayout、aa/bm
│  ├─ hdc/Json.ets                 轻量 JSON 解析（解析 dumpLayout）
│  └─ pages/Index.ets              UI（屏幕 / 脚本 / 日志 / 关于）
├─ signing/                        hdcctl.p12(口令 HdcCtl123456) / hdcctl.csr / hdcctl_debug.cer / hdcctl_debug_profile.p7b
├─ build.ps1                       构建 / 签名 / 安装一键脚本
├─ phone.ps1                       实机辅助：截图、控件树、点击、输入、按键、hilog
└─ test-ondevice.ps1               实机自动化测试（按控件文本定位点击，读取 App 日志页判定 PASS/FAIL）
```

## 构建 / 安装
```powershell
.\build.ps1                        # 仅构建
.\build.ps1 -Sign                  # 构建并签名（使用 signing\hdcctl_debug.cer + hdcctl_debug_profile.p7b）
.\build.ps1 -Install -Port 12345   # tconn 手机 → 构建 → 签名 → hdc install → 启动
.\test-ondevice.ps1                # 实机自动化回归（手机需已允许过本机调试）
```

AGC 侧材料（已创建）：应用 `HdcCtl`（com.gtc.hdcctl，APP ID 6917623123489376122）、调试证书 `hdcctl_debug`（2027-11-29 失效）、
调试 Profile `hdcctl_debug_profile`（绑定证书 + 设备 xiaobai-device-7F2FA8B426）。换新手机需在 AGC 设备页加 UDID 并重新生成 Profile。

## 协议要点（来自 openharmony/developtools_hdc 源码，已实机验证）
1. TCP 直连 hdcd **没有** 108 字节 ChannelHandShake（那只是 PC 本机 hdc client↔server 之间用的），连接后客户端**立刻先发**会话握手
2. 帧：`"HW"` + 2 字节 + `0x01`(协议版本) + headSize(u16 BE) + dataSize(u32 BE) + PayloadProtect(protobuf) + 数据
3. 会话握手 SessionHandShake(protobuf)：banner / authType / sessionId / connectKey / buf / version，`CMD_KERNEL_HANDSHAKE(1)`，channelId=0
4. 鉴权：AUTH_NONE(TLV authtype=1) → 守护进程 AUTH_PUBLICKEY → 发 `hostname\fPEM` → 守护进程 AUTH_SIGNATURE(buf=20 字节 token) → RSA-PSS-SHA512(salt 64, MGF1-SHA512) 签名 base64 回传 → AUTH_OK
5. 命令：`CMD_UNITY_EXECUTE(1001)` 直接发送命令串（无 `shell ` 前缀），输出经 `CMD_KERNEL_ECHO_RAW(10)` 回传，`CMD_KERNEL_CHANNEL_CLOSE(2)` 表示结束

## 实机调试中踩过的坑（已修复）
- ArkTS `TextEncoder.encodeInto('')` 返回 `undefined`，空 connectKey 直接崩（已兜底）
- HarmonyOS cryptoFramework 的 PSS 必须显式 MGF1 摘要，算法串为 `RSA3072|PSS|SHA512|MGF1|SHA512`（已做多候选自适应）
- 预览触摸映射：注入的点击会再次落在预览上形成死循环（已加注入保护窗口）
- `aa dump -l` 实机格式是 `bundle name [x] / main name [x] / state #FOREGROUND`，分屏/悬浮窗时可能多个 FOREGROUND（取 Mission ID 最大者）
- 示例脚本坐标按 1316×2832 实机计算器按键中心修正（先按 C 清屏）

## 开源参考
- https://gitee.com/openharmony/developtools_hdc （官方实现，协议依据）
- https://github.com/w1663/hdc-js （纯 JS 的线协议实现，帧解析思路）
