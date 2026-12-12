# Third-party notices

The default native HAP includes QuickJS 2026-06-04 under the MIT license; its original license is included as `resources/rawfile/licenses/quickjs-MIT.txt`. The DSH, Node.js, CPython, image codec and SSH notices below document legacy work and do not mean those runtimes are packaged in the default native HAP.

## swai / 枢维智能

- Project: [shuwei-ai/swai](https://github.com/shuwei-ai/swai)
- Reference revision: [`cf77620bb6912bea1041b2d3b1082121ff2431d3`](https://github.com/shuwei-ai/swai/tree/cf77620bb6912bea1041b2d3b1082121ff2431d3)
- Upstream copyright notice: **Copyright 2026 枢维智能科技 (Shuwei Intelligence Technology)**
- License: Apache License, Version 2.0. The upstream license, including its copyright/application notice, is reproduced in [licenses/swai-Apache-2.0.txt](licenses/swai-Apache-2.0.txt).
- No separate upstream `NOTICE` file was found in the referenced checkout.

HdcCtl references and adapts the following implementations. The complete Agent expansion also introduces separately licensed DSH/Node components; their runtime provenance and pending verification are recorded in `docs/agent-runtime-plan.md`.

| Upstream source | HdcCtl location | Reference/adaptation and changes |
| --- | --- | --- |
| [`BackgroundKeepAliveManager.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/service/BackgroundKeepAliveManager.ets) | `entry/src/main/ets/runtime/BackgroundGuard.ets` | Adapted background-mode/lifecycle/short-task design. HdcCtl uses task owners, a data-transfer default, explicit opt-in location compatibility and actual state/error reporting; it omits simulated 98/99-percent download notifications. The upstream header states that its background strategies were migrated from ClashBox; that provenance is retained here. |
| [`ThinkingCapsuleManager.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/window/ThinkingCapsuleManager.ets) and [`UiTool.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/UiTool.ets) | `entry/src/main/ets/runtime/ExecutionCapsule.ets`; integration in device/AI execution | Adapted the custom PiP capsule and prepare-before-switching-app lifecycle. HdcCtl provides its own task status and stop/return handling rather than copying swai's full window, media and live-view subsystem. |
| [`LlmClient.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/LlmClient.ets) and [`AgentSession.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/AgentSession.ets) | `entry/src/main/ets/hdc/AiAgent.ets` | Existing HdcCtl source attributes its SSE parsing, incremental tool-call assembly, message sanitization and event-flow design to these swai files. The pinned revision above is the version inspected for this comparison, not a claim that every earlier adaptation was made from exactly this revision. HdcCtl retains its own direct LLM/MCP loop. |
| [`dsh_host.cpp`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_host.cpp), [`dsh_state.h`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/cpp/dsh_state.h), and native bridge interfaces | `entry/src/main/cpp/agent/`; `entry/src/main/ets/agent/native/AgentNative.ets` | Independent host rewrite with random authenticated loopback bridge, bounded requests, inflight cancellation/deadlines, nonblocking stop, explicit unsupported ABI and restart states. It does not copy upstream authentication/TLS bypasses or global FDSAN/signal modifications. |
| [`PhoneOcr.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/ocr/PhoneOcr.ets) | `entry/src/main/ets/hdc/ScreenOcr.ets` | Adapted CoreVision text-line geometry; reuses HdcCtl screenshots, crops actual regions before recognition, scales each axis by measured PixelMap dimensions, bounds output and retains native images until recognition settles after cancellation. |
| [`CalendarTool.ets`](https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/agent/tools/CalendarTool.ets) | `entry/src/main/ets/agent/PhoneCalendar.ets` | Adapted CalendarKit integration with lazy ordinary read/write permission requests, bounded queries, optimistic versions and cancellation. It supports single non-recurring events in the calendars the system grants this app access to; it does not claim access to every account's events. |

HdcCtl changes to these adaptations are documented in [docs/swai-comparison.md](docs/swai-comparison.md). The presence of this notice does not imply endorsement by the upstream authors.

The Apache notice applies only to the referenced/adapted material. This file does not relicense unrelated HdcCtl code or any DSH, Node, Python, font or vendor dependency. Binary distribution requires notices matching the actual runtime artifacts; the swai Apache license does not cover those dependencies.

## DeepSeek Harness and JavaScript dependencies

The mobile Agent packages `@deepseek-ai/dsh@0.2.3-alpha.4` and the exact dependency tree recorded in `runtime/dsh/package-lock.json`. DeepSeek Harness is MIT licensed; its original notice is reproduced in `licenses/deepseek-harness-MIT.txt`. Dependency package LICENSE/COPYING/NOTICE files remain in the runtime archive, including licenses for transitive packages; the DSH MIT license does not replace them.

HdcCtl supplies its own embedded launcher and mobile tools. Two explicitly documented runtime replacements adapt `node-addon-require-builtin/lib/index.js` to the host's `--expose-internals` capability and `@deepseek-ai/node-addon-system/lib/flock.js` to actual POSIX locks in the same process. Fetch compatibility uses `node-fetch@3.3.2` with TLS verification. Authentication checks and upstream permissions remain enabled.

HdcCtl's `mobile-profile.mjs` loader hooks match only the exact `lib/index.js` files of `@deepseek-ai/dsh-agent-preset@0.2.3-alpha.4` and `@deepseek-ai/dsh-plugin-manager@0.2.3-alpha.4`, retaining their upstream classes. The four mobile presets use the actual JavaScript filesystem-search worker backend and omit desktop Bash/PowerShell, persistent PTY, standalone-process PTC/workflow and Office conversion capabilities. The root overlay disables their desktop terminal/Office controllers and UI while retaining document preview, native tool registry and multi-agent/scheduling declarations. The plugin-manager adapter keeps real local inventory/details but rejects nine package/network-query/enablement mutation operations at the service boundary for Web RPC and in-process callers as well as model tools; compatible packages are delivered through app updates. These explicit mobile limitations are not claims that all remaining declared functions have passed device execution tests.

## Node.js and CPython

Node.js licenses, including bundled third-party notices, are in `licenses/node-v26.13.1.txt`. `licenses/node-v24.2.0.txt` covers the separately identified legacy swai diagnostic binary; that binary does not meet the current DSH engine requirement. Runtime build manifests identify the actual library packaged, and must be checked before distribution.

CPython 3.13.5 and its bundled standard library retain the PSF and incorporated notices in `licenses/cpython-3.13.5.txt` and `licenses/cpython-third-party-3.13.5.rst`; zlib notices are in `licenses/zlib-1.3.1.txt`. Fixed dependency origins and hashes are recorded in `runtime/python-deps.json`. HdcCtl's adapted Python integration is separately described in its source headers; the swai license does not relicense CPython.

## Node.js runtime notices

- The downloaded legacy arm64 diagnostic library is Node.js 24.2.0. Its upstream full license bundle is preserved at [licenses/node-v24.2.0.txt](licenses/node-v24.2.0.txt), from `nodejs/node@v24.2.0/LICENSE`. This older binary does not satisfy the selected DSH engine requirement and is not proof of a working current runtime.
- The new source build targets Node.js 26.13.1. Its exact source-archive LICENSE, including bundled-component notices, is preserved at [licenses/node-v26.13.1.txt](licenses/node-v26.13.1.txt). Build status, archive hashes and device-validation limits are recorded in [docs/agent-runtime-plan.md](docs/agent-runtime-plan.md). Any separate libc++ runtime must retain the notices accompanying that actual library.
- The matching OHOS LLVM19.1.7 C++ runtime comes from the official `clang_linux-x86_64-410fca-20250325.tar.gz` distribution (archive SHA256 `f26d97fb52375109a54ca9622c6e96670a2b98d5f2ca5408de5d9c489070255c`). Its unmodified distribution NOTICE, including LLVM/libc++ and bundled-component terms, is preserved at [licenses/ohos-llvm19-NOTICE.txt](licenses/ohos-llvm19-NOTICE.txt).

## JavaScript image codecs

The complete Agent runtime locks `jpeg-js` 0.4.4 (BSD-3-Clause) and `pngjs` 7.0.0 (MIT). Their original `node_modules/jpeg-js/LICENSE` and `node_modules/pngjs/LICENSE` files, source headers and package metadata remain in the packaged runtime. HdcCtl's worker/metadata adapter uses these real codecs and DSH's existing atomic storage; it is an independent compatibility implementation, not a claim that these packages were authored by swai or HdcCtl.

## JavaScript SSH protocol and Poly1305 compatibility

The runtime pins `ssh2` 1.17.0 (MIT; Brian White) and `tweetnacl` 1.0.3 (Unlicense/public-domain dedication). Their notices are copied to `licenses/ssh2-1.17.0.txt` and `licenses/tweetnacl-1.0.3.txt`; all transitive package notices, including `asn1`, `bcrypt-pbkdf` and its own TweetNaCl dependency, remain in the runtime archive. HdcCtl's narrow loader hook replaces only ssh2's fixed-version Emscripten Poly1305 module interface with calls to TweetNaCl's existing implementation for `--jitless` compatibility. HdcCtl does not claim authorship of either cryptographic implementation.
