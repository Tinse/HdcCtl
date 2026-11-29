# signing/

签名材料目录，**不要提交任何密钥文件**（已被 .gitignore 排除）。

放入以下文件后即可 `.\build.ps1 -Sign` / `-Install`：

| 文件 | 来源 |
|---|---|
| `hdcctl.p12` | DevEco / keytool 生成的调试密钥库（alias `hdcctl`，口令 `HdcCtl123456`） |
| `hdcctl.csr` | 由 p12 导出的证书请求 |
| `hdcctl_debug.cer` | AGC「证书管理」用上面的 CSR 申请的**调试证书**（下载后放到这里） |
| `hdcctl_debug_profile.p7b` | AGC「Profile 管理」创建的调试 Profile（绑定证书 + 设备 UDID） |

新手机需在 AGC 设备页添加 UDID，并重新生成 Profile。
