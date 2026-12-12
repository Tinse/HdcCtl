/* SPDX-License-Identifier: Apache-2.0. HdcCtl embedded CPython executor. */
#ifndef HDCCTL_PYTHON_ENGINE_H
#define HDCCTL_PYTHON_ENGINE_H
#include <string>
namespace hdcagent::python {
// Execute is blocking and must run in a NAPI async worker, never the ArkTS UI
// thread. A dedicated interpreter thread owns all Python state and the GIL.
// JSON options: requestId, code OR path, workspaceRoot, pythonRoot, inputJson,
// timeoutMs (100..120000). requestId is the existing claimed bridge parent.
std::string Execute(const std::string& optionsJson);
bool Cancel(const std::string& requestId);
bool Available();
}
#endif
