// SPDX-License-Identifier: Apache-2.0
// HdcCtl's C ABI shim for the pinned Node 26.13.1 embedding API.
// Built with the same OHOS LLVM19/libc++/Node headers as libnode, separately
// from the DevEco/Ark NAPI module. No C++ objects cross this ABI boundary.
#include <node.h>
#include <node_version.h>
#include <cppgc/platform.h>
#include <v8.h>
#include "thread_signal_policy.h"

#include <algorithm>
#include <atomic>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

namespace {
std::atomic<bool> attempted{false};

void Error(char* output, size_t capacity, const char* message)
{
    if (!output || capacity == 0) return;
    const size_t count = std::min(capacity - 1, std::strlen(message));
    std::memcpy(output, message, count);
    output[count] = '\0';
}

int RunEnvironment(node::MultiIsolatePlatform* platform,
    const std::shared_ptr<node::InitializationResult>& initialized,
    char* error, size_t capacity)
{
    // Deliberately omit kDefaultFlags: the embedded environment must not own
    // the app's cwd, process title, uid, or process-level inspector signals.
    constexpr auto flags = static_cast<node::EnvironmentFlags::Flags>(
        node::EnvironmentFlags::kTrackUnmanagedFds |
        node::EnvironmentFlags::kNoGlobalSearchPaths |
        // Ark NAPI and Node NAPI share symbol names in one app process. Phone
        // capabilities use the authenticated bridge; desktop .node addons are
        // unsupported, including in child Workers.
        node::EnvironmentFlags::kNoNativeAddons |
        node::EnvironmentFlags::kNoStartDebugSignalHandler);
    std::vector<std::string> errors;
    auto setup = node::CommonEnvironmentSetup::Create(platform, &errors,
        initialized->args(), initialized->exec_args(), flags);
    if (!setup) {
        Error(error, capacity, "Node environment initialization failed");
        return 70;
    }
    auto* isolate = setup->isolate();
    auto* env = setup->env();
    int requestedExit = -1;
    node::SetProcessExitHandler(env, [&requestedExit](node::Environment* current, int code) {
        requestedExit = code;
        // process.exit() from any dependency terminates this Node environment,
        // never the containing ArkUI process. Worker exits remain local.
        node::Stop(current);
    });
    int code = 1;
    {
        v8::Locker locker(isolate);
        v8::Isolate::Scope isolateScope(isolate);
        v8::HandleScope handleScope(isolate);
        v8::Context::Scope contextScope(setup->context());
        // An empty callback runs Node's normal main-module loader, including
        // ESM and worker_threads. Do not eval or patch the application bootstrap.
        if (node::LoadEnvironment(env, node::StartExecutionCallback{}).IsEmpty()) {
            Error(error, capacity, "Node main module failed to load");
        } else {
            code = node::SpinEventLoop(env).FromMaybe(1);
        }
        node::Stop(env);
    }
    // CommonEnvironmentSetup frees Environment/IsolateData/Isolate and drains
    // the platform's isolate cleanup before its own private uv loop is closed.
    setup.reset();
    return requestedExit >= 0 ? requestedExit : code;
}
} // namespace

extern "C" __attribute__((visibility("default")))
const char* hdcctl_node_embed_version()
{
    return NODE_VERSION;
}

extern "C" __attribute__((visibility("default")))
int hdcctl_node_embed_start(int argc, const char* const* argv, char* error, size_t capacity)
{
    if (error && capacity) error[0] = '\0';
    if (!argv || argc < 2 || argc > 40) {
        Error(error, capacity, "Invalid embedded Node arguments");
        return 64;
    }
    if (attempted.exchange(true)) {
        Error(error, capacity, "Restart the app before restarting embedded Node");
        return 70;
    }
    // kNoDefaultSignalHandling also skips Node's global SIGPIPE ignore. libuv
    // writes can otherwise terminate the whole app on a disconnected pipe.
    // Keep the app's global disposition intact; only this dedicated thread and
    // its subsequently created Node/V8/libuv descendants inherit the block.
    if (hdcagent::embed::BlockNodeThreadSigpipe() != 0) {
        Error(error, capacity, "Cannot protect the dedicated Node thread from SIGPIPE");
        return 70;
    }
    std::vector<std::string> args;
    for (int i = 0; i < argc; ++i) {
        if (!argv[i]) { Error(error, capacity, "Invalid embedded Node argument"); return 64; }
        args.emplace_back(argv[i]);
    }
    // This path never calls node::Start, FixupMain, or uv_setup_args. Argument
    // storage need not be contiguous, and process.title cannot rewrite it.
    auto initialized = node::InitializeOncePerProcess(args, {
        node::ProcessInitializationFlags::kNoStdioInitialization,
        node::ProcessInitializationFlags::kNoDefaultSignalHandling,
        node::ProcessInitializationFlags::kDisableNodeOptionsEnv,
        node::ProcessInitializationFlags::kNoParseGlobalDebugVariables,
        node::ProcessInitializationFlags::kNoAdjustResourceLimits,
        node::ProcessInitializationFlags::kNoPrintHelpOrVersionOutput,
        node::ProcessInitializationFlags::kNoInitializeV8,
        node::ProcessInitializationFlags::kNoInitializeNodeV8Platform,
        node::ProcessInitializationFlags::kNoInitializeCppgc
    });
    if (initialized->early_return()) {
        Error(error, capacity, "Node process initialization rejected its configuration");
        node::TearDownOncePerProcess();
        return initialized->exit_code() == 0 ? 70 : initialized->exit_code();
    }
    // Two V8 background workers are enough for this phone host. Node Worker
    // isolates share this real MultiIsolatePlatform, not a stub platform.
    auto platform = node::MultiIsolatePlatform::Create(2);
    v8::V8::InitializePlatform(platform.get());
    cppgc::InitializeProcess(platform->GetPageAllocator());
    const bool started = v8::V8::Initialize();
    int code = 70;
    if (started) {
        code = RunEnvironment(platform.get(), initialized, error, capacity);
        v8::V8::Dispose();
    } else {
        Error(error, capacity, "V8 initialization failed");
    }
    cppgc::ShutdownProcess();
    v8::V8::DisposePlatform();
    node::TearDownOncePerProcess();
    platform.reset();
    return code;
}
