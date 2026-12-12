/* SPDX-License-Identifier: Apache-2.0. HdcCtl DSH NAPI interface. */
#include "agent_host.h"
#include "agent_fs.h"
#include "python/python_engine.h"
#include "napi/native_api.h"
#include <climits>
#include <cmath>
#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <memory>
#include "../quickjs/script_napi.h"
#include "../quickjs/image_match_napi.h"
#include "../quickjs/schedule_store_napi.h"

namespace {
using namespace hdcagent;

napi_value Null(napi_env env) { napi_value value; napi_get_null(env, &value); return value; }
napi_value Boolean(napi_env env, bool input) { napi_value value; napi_get_boolean(env, input, &value); return value; }
napi_value String(napi_env env, const std::string& input)
{
    napi_value value;
    napi_create_string_utf8(env, input.c_str(), input.size(), &value);
    return value;
}
void PutString(napi_env env, napi_value object, const char* name, const std::string& input)
{
    napi_set_named_property(env, object, name, String(env, input));
}
void PutNumber(napi_env env, napi_value object, const char* name, int64_t input)
{
    napi_value value;
    napi_create_int64(env, input, &value);
    napi_set_named_property(env, object, name, value);
}
void PutBoolean(napi_env env, napi_value object, const char* name, bool input)
{
    napi_set_named_property(env, object, name, Boolean(env, input));
}
std::string ReadString(napi_env env, napi_value value)
{
    size_t size = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &size) != napi_ok) return "";
    if (size > 1024 * 1024) {
        napi_throw_range_error(env, nullptr, "Agent native string exceeds the input limit");
        return "";
    }
    std::string result(size + 1, '\0');
    size_t read = 0;
    if (napi_get_value_string_utf8(env, value, result.data(), result.size(), &read) != napi_ok) return "";
    result.resize(read);
    return result;
}
napi_value Property(napi_env env, napi_value object, const char* name)
{
    napi_value value;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return Null(env);
    return value;
}
std::string ReadString(napi_env env, napi_value object, const char* name)
{
    return ReadString(env, Property(env, object, name));
}
bool ReadBool(napi_env env, napi_value object, const char* name)
{
    bool result = false;
    napi_get_value_bool(env, Property(env, object, name), &result);
    return result;
}
int32_t ReadInt(napi_env env, napi_value value)
{
    int32_t result = 0;
    napi_get_value_int32(env, value, &result);
    return result;
}

napi_value Start(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    HostOptions options;
    if (argc) {
        options.runtimeRoot = ReadString(env, argv[0], "runtimeRoot");
        options.workspaceRoot = ReadString(env, argv[0], "workspaceRoot");
        options.customNodePath = ReadString(env, argv[0], "customNodePath");
        napi_value suppliedEnv = Property(env, argv[0], "env");
        napi_valuetype type;
        napi_typeof(env, suppliedEnv, &type);
        if (type == napi_object) {
            napi_value keys;
            uint32_t count = 0;
            if (napi_get_property_names(env, suppliedEnv, &keys) == napi_ok &&
                napi_get_array_length(env, keys, &count) == napi_ok) {
                if (count > 64) { napi_throw_range_error(env, nullptr, "too many environment options"); return nullptr; }
                for (uint32_t i = 0; i < count; ++i) {
                    napi_value key, value;
                    napi_get_element(env, keys, i, &key);
                    napi_get_property(env, suppliedEnv, key, &value);
                    options.env.emplace(ReadString(env, key), ReadString(env, value));
                }
            }
        }
        napi_value extra = Property(env, argv[0], "extraArgs");
        bool array = false;
        napi_is_array(env, extra, &array);
        if (array) {
            uint32_t count = 0;
            napi_get_array_length(env, extra, &count);
            if (count > 32) { napi_throw_range_error(env, nullptr, "too many runtime arguments"); return nullptr; }
            for (uint32_t i = 0; i < count; ++i) {
                napi_value value;
                napi_get_element(env, extra, i, &value);
                options.extraArgs.push_back(ReadString(env, value));
            }
        }
    }
    bool exceptionPending = false;
    napi_is_exception_pending(env, &exceptionPending);
    if (exceptionPending) return nullptr;
    std::string error;
    const bool ok = AgentHost::Instance().Start(options, error);
    napi_value result;
    napi_create_object(env, &result);
    PutBoolean(env, result, "ok", ok);
    if (!ok) PutString(env, result, "error", error);
    return result;
}

napi_value Snapshot(napi_env env, napi_callback_info)
{
    const auto snapshot = AgentHost::Instance().State().Snapshot();
    napi_value result;
    napi_create_object(env, &result);
    PutString(env, result, "phase", snapshot.phase);
    PutNumber(env, result, "port", snapshot.port);
    PutNumber(env, result, "bridgePort", snapshot.bridgePort);
    PutString(env, result, "baseUrl", snapshot.baseUrl);
    PutString(env, result, "token", snapshot.token);
    PutNumber(env, result, "exitCode", snapshot.exitCode);
    PutString(env, result, "errorCode", snapshot.errorCode);
    PutString(env, result, "errorMessage", snapshot.errorMessage);
    PutNumber(env, result, "pendingTools", static_cast<int64_t>(snapshot.pendingTools));
    PutNumber(env, result, "claimedTools", static_cast<int64_t>(snapshot.claimedTools));
    PutBoolean(env, result, "stopRequested", snapshot.stopRequested);
    PutBoolean(env, result, "restartRequired", snapshot.restartRequired);
    PutNumber(env, result, "cancelGeneration", snapshot.cancelGeneration);
    PutNumber(env, result, "cancelAcknowledgedGeneration", snapshot.cancelAcknowledgedGeneration);
    return result;
}

struct AsyncTask {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    int waitMs = 0;
    bool stop = false;
    std::optional<ToolRequest> request;
};

void ExecuteAsync(napi_env, void* data)
{
    auto* task = static_cast<AsyncTask*>(data);
    if (task->stop) AgentHost::Instance().RequestStop();
    else task->request = AgentHost::Instance().State().Claim(task->waitMs);
}

void CompleteAsync(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<AsyncTask> task(static_cast<AsyncTask*>(data));
    napi_value result = Null(env);
    if (status != napi_ok) {
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Agent native operation cancelled"), &error);
        napi_reject_deferred(env, task->deferred, error);
    } else {
        if (task->stop) result = Boolean(env, true);
        else if (task->request) {
            napi_create_object(env, &result);
            PutString(env, result, "requestId", task->request->requestId);
            PutString(env, result, "tool", task->request->tool);
            PutString(env, result, "argsJson", task->request->argsJson);
            PutNumber(env, result, "deadlineMs", task->request->deadlineMs);
        }
        napi_resolve_deferred(env, task->deferred, result);
    }
    napi_delete_async_work(env, task->work);
}

napi_value QueueAsync(napi_env env, int waitMs, bool stop)
{
    auto task = std::make_unique<AsyncTask>();
    task->waitMs = waitMs;
    task->stop = stop;
    napi_value promise;
    napi_create_promise(env, &task->deferred, &promise);
    if (napi_create_async_work(env, nullptr, String(env, stop ? "agentStop" : "agentClaim"),
        ExecuteAsync, CompleteAsync, task.get(), &task->work) != napi_ok) {
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Cannot allocate Agent native work"), &error);
        napi_reject_deferred(env, task->deferred, error);
        return promise;
    }
    if (napi_queue_async_work(env, task->work) != napi_ok) {
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Cannot queue Agent native work"), &error);
        napi_reject_deferred(env, task->deferred, error);
        napi_delete_async_work(env, task->work);
        return promise;
    }
    task.release();
    return promise;
}

napi_value Stop(napi_env env, napi_callback_info) { return QueueAsync(env, 0, true); }
napi_value CancelTasks(napi_env env, napi_callback_info)
{
    napi_value value;
    napi_create_int64(env, AgentHost::Instance().State().CancelTasks(), &value);
    return value;
}

// Keep one blocking Python wait at a time: exhausting Ark's async pool with
// queued Python waits could starve the Claim worker needed by Python's HDC bridge.
std::atomic<bool> pythonBusy{false};
struct PythonTask {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string options;
    std::string result;
    bool failed = false;
};
void PythonExecuteAsync(napi_env, void* data)
{
    auto* task = static_cast<PythonTask*>(data);
    try { task->result = hdcagent::python::Execute(task->options); }
    catch (...) { task->failed = true; }
}
void PythonCompleteAsync(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<PythonTask> task(static_cast<PythonTask*>(data));
    pythonBusy.store(false);
    if (status != napi_ok || task->failed) {
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Python execution failed or was cancelled"), &error);
        napi_reject_deferred(env, task->deferred, error);
    } else {
        napi_resolve_deferred(env, task->deferred, String(env, task->result));
    }
    napi_delete_async_work(env, task->work);
}
napi_value PythonExecute(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    const auto options = argc ? ReadString(env, argv[0]) : std::string{};
    bool pending = false;
    napi_is_exception_pending(env, &pending);
    if (pending) return nullptr;
    auto task = std::make_unique<PythonTask>();
    task->options = options;
    napi_value promise;
    napi_create_promise(env, &task->deferred, &promise);
    bool expected = false;
    if (!pythonBusy.compare_exchange_strong(expected, true)) {
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Python is busy; retry after the active execution finishes"), &error);
        napi_reject_deferred(env, task->deferred, error);
        return promise;
    }
    if (napi_create_async_work(env, nullptr, String(env, "agentPython"), PythonExecuteAsync,
        PythonCompleteAsync, task.get(), &task->work) != napi_ok || napi_queue_async_work(env, task->work) != napi_ok) {
        pythonBusy.store(false);
        if (task->work) napi_delete_async_work(env, task->work);
        napi_value error;
        napi_create_error(env, nullptr, String(env, "Cannot queue Python execution"), &error);
        napi_reject_deferred(env, task->deferred, error);
        return promise;
    }
    task.release();
    return promise;
}
napi_value PythonCancel(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    return Boolean(env, argc && hdcagent::python::Cancel(ReadString(env, argv[0])));
}
napi_value PythonAvailable(napi_env env, napi_callback_info)
{
    return Boolean(env, hdcagent::python::Available());
}
napi_value Claim(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    return QueueAsync(env, argc ? ReadInt(env, argv[0]) : 0, false);
}
napi_value Finish(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (!argc) return Boolean(env, false);
    ToolResponse response;
    response.requestId = ReadString(env, argv[0], "requestId");
    response.success = ReadBool(env, argv[0], "success");
    response.output = ReadString(env, argv[0], "output");
    response.error = ReadString(env, argv[0], "error");
    response.exitCode = ReadInt(env, Property(env, argv[0], "exitCode"));
    bool exceptionPending = false;
    napi_is_exception_pending(env, &exceptionPending);
    if (exceptionPending) return nullptr;
    return Boolean(env, AgentHost::Instance().State().Finish(response));
}
napi_value IsCancelled(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    return Boolean(env, !argc || AgentHost::Instance().State().IsCancelled(ReadString(env, argv[0])));
}

napi_value RealPath(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    const auto path = argc ? ReadString(env, argv[0]) : std::string{};
    bool pending = false;
    napi_is_exception_pending(env, &pending);
    if (pending) return nullptr;
    if (path.empty() || path[0] != '/' || path.find('\0') != std::string::npos) {
        napi_throw_type_error(env, nullptr, "Expected an absolute filesystem path");
        return nullptr;
    }
    std::unique_ptr<char, decltype(&std::free)> resolved(realpath(path.c_str(), nullptr), std::free);
    if (!resolved) {
        napi_throw_error(env, nullptr, "Cannot resolve the filesystem path");
        return nullptr;
    }
    return String(env, resolved.get());
}

napi_value FdRealPath(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    double fd = -1;
    if (!argc || napi_get_value_double(env, argv[0], &fd) != napi_ok ||
        !std::isfinite(fd) || fd < 0 || fd > INT_MAX || std::floor(fd) != fd) {
        napi_throw_type_error(env, nullptr, "Expected an open file descriptor");
        return nullptr;
    }
    const auto procPath = "/proc/self/fd/" + std::to_string(static_cast<int>(fd));
    char target[PATH_MAX + 1];
    const auto count = readlink(procPath.c_str(), target, PATH_MAX);
    if (count <= 0 || count >= PATH_MAX || target[0] != '/') {
        napi_throw_error(env, nullptr, "Cannot resolve the open file descriptor");
        return nullptr;
    }
    const std::string path(target, static_cast<size_t>(count));
    constexpr const char* deleted = " (deleted)";
    if (path.size() >= 10 && path.compare(path.size() - 10, 10, deleted) == 0) {
        napi_throw_error(env, nullptr, "The open file has been deleted");
        return nullptr;
    }
    return String(env, path);
}

napi_value TryLockFile(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    double fd = -1;
    if (!argc || napi_get_value_double(env, argv[0], &fd) != napi_ok ||
        !std::isfinite(fd) || fd < 0 || fd > INT_MAX || std::floor(fd) != fd) {
        napi_throw_type_error(env, nullptr, "Expected a nonnegative integer file descriptor");
        return nullptr;
    }
    const int error = TryLockFileDescriptor(static_cast<int>(fd));
    napi_value value;
    napi_create_int32(env, error, &value);
    return value;
}

napi_value RemoveEmptyDirectory(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    const auto path = argc ? ReadString(env, argv[0]) : std::string{};
    bool pending = false;
    napi_is_exception_pending(env, &pending);
    if (pending) return nullptr;
    if (path.empty() || path[0] != '/' || path.find('\0') != std::string::npos) {
        napi_throw_type_error(env, nullptr, "Expected an absolute directory path");
        return nullptr;
    }
    if (RemoveEmptyDirectoryPath(path.c_str()) != 0) {
        napi_throw_error(env, nullptr, "Cannot remove directory; it must exist and be empty");
        return nullptr;
    }
    return Null(env);
}

napi_value RenameNoReplace(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    const auto source = argc >= 1 ? ReadString(env, argv[0]) : std::string{};
    const auto destination = argc >= 2 ? ReadString(env, argv[1]) : std::string{};
    bool pending = false;
    napi_is_exception_pending(env, &pending);
    if (pending) return nullptr;
    if (source.empty() || destination.empty() || source[0] != '/' || destination[0] != '/' ||
        source.find('\0') != std::string::npos || destination.find('\0') != std::string::npos) {
        napi_throw_type_error(env, nullptr, "Expected absolute source and destination paths");
        return nullptr;
    }
    if (RenameNoReplacePath(source.c_str(), destination.c_str()) == 0) {
        return Null(env);
    }
    napi_throw_error(env, nullptr, "Cannot rename without replacement; destination exists or operation unsupported");
    return nullptr;
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor properties[] = {
        {"dshHostStart", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostStop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostCancelTasks", nullptr, CancelTasks, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostGetSnapshot", nullptr, Snapshot, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostClaim", nullptr, Claim, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostFinish", nullptr, Finish, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostIsCancelled", nullptr, IsCancelled, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentRealPath", nullptr, RealPath, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentFdRealPath", nullptr, FdRealPath, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dshHostTryLockFile", nullptr, TryLockFile, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentRemoveEmptyDirectory", nullptr, RemoveEmptyDirectory, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentRenameNoReplace", nullptr, RenameNoReplace, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentPythonExecute", nullptr, PythonExecute, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentPythonCancel", nullptr, PythonCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"agentPythonAvailable", nullptr, PythonAvailable, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(properties) / sizeof(properties[0]), properties);
    RegisterScriptNapi(env, exports);
    RegisterImageMatchNapi(env, exports);
    RegisterScheduleStoreNapi(env, exports);
    return exports;
}
napi_module module = {1, 0, nullptr, Init, "hdcagent", nullptr, {0}};
__attribute__((constructor)) void RegisterModule() { napi_module_register(&module); }
} // namespace
