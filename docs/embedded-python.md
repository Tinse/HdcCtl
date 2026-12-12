# 嵌入式 Python

手机 Agent 的 `phone_python` 使用真实 CPython 3.13.5，执行源码或默认工作目录中的 `.py` 文件。它通过 `hdc.call(name, arguments)` 调用现有 HdcCtl 工具，继续使用同一连接、脚本库与版本校验。Python 父调用不持有设备 UI 队列，子操作按原有规则排队。

```python
import json
from pathlib import Path
import hdc

workspace = Path(__workspace__)
(workspace / 'result.json').write_text(json.dumps(__input__, ensure_ascii=False), encoding='utf-8')
print(hdc.call('list_scripts', {})['text'])
```

每次执行提供新的全局命名空间，`__input__` 来自 `input_json`，`__workspace__` 是明确的工作目录。为避免影响同进程的 Node，解释器不改变进程当前目录；相对路径请与 `Path(__workspace__)` 拼接。

当前包含 Python 标准库归档和 math、json、datetime、array、struct、random、bisect、heapq、pickle、csv、cmath、unicodedata、binascii、zlib 等模块。未集成 pip、任意二进制扩展、ctypes、socket/SSL。与当前应用相同的文件权限不构成安全沙箱；不要将未核验代码当作隔离内容执行。

执行使用专用解释器线程，GIL 只在该线程恢复和释放；手机工具等待期间释放 GIL。只允许一个活动 Python 父任务，避免多个 NAPI 等待占满共享线程池，使子工具无法被领取。

代码上限为 256 KiB；stdout/stderr 合计按 UTF-8 字节数限制为 32 KiB，超量时保留有效字符边界并明确标注截断。超时范围 100–120000 ms。纯 Python 循环、sleep 和手机工具等待支持协作取消；已发出的单步设备命令可能已经完成。无法强行终止不合作的 C 扩展，也没有内存隔离承诺；这种情况下返回“仍在原生调用中”，阻止新 Python 执行，必要时重启应用。

`SystemExit` 被格式化为执行错误，不使用可能退出整个 App 的 `PyErr_Print`；不调用 `Py_Finalize`。`os.chdir`、进程退出与新增 Python 线程等会影响整个 App 的常见入口被禁用。

依赖来源固定为 Swai commit `cf77620bb6912bea1041b2d3b1082121ff2431d3`。357 个依赖文件的源路径、大小和 SHA-256 见 [python-deps.json](../runtime/python-deps.json)。恢复或验证：

```text
python tools/prepare-agent-python.py
python tools/prepare-agent-python.py --from-checkout shots/reference-swai
python tools/prepare-agent-python.py --verify
```

PSF、Python 第三方和 zlib 许可已复制至 `licenses/`；HAP 的 `agent_python` 包含许可文本。`_locale` 重新编译以去掉 GNU libintl 依赖；未修改固定哈希的 CPython 静态归档。CPython/zlib 实现符号不向 Node 导出。

目前仅具备 arm64 原生 CPython 库。x86_64 编译保留明确的 unsupported 分支，不加载不匹配的库。arm64/x86_64 CMake 编译与链接通过；WSL 的真实系统 CPython 3.12 使用同一后端通过 9 个执行场景，包括无限循环 trace 超时、sleep 取消、SystemExit、GIL 复用、UTF-8 输出、手机子请求及取消、并发拒绝。宿主测试仅替换标准库路径和标准模块注册，不能代替手机 CPython 3.13 真机验收。

```text
wsl -d Ubuntu-24.04 -- /usr/bin/python3 /mnt/e/Harmony/HdcCtl/tools/test-agent-python-native.py
node tools/test-agent-bridge.cjs
```
