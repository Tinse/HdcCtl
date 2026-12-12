/* SPDX-License-Identifier: Apache-2.0
 * CPython embedding inspired by shuwei-ai/swai py_sandbox.cpp, commit
 * cf77620bb6912bea1041b2d3b1082121ff2431d3. HdcCtl rewrite: one interpreter
 * thread, bounded output at write-time, cooperative cancellation, no process
 * signal/exit/chdir and device calls through the existing MCP dispatcher.
 * CPython itself is PSF-2.0; see CPython-LICENSE.txt and NOTICE.md.
 */
#include "python_engine.h"
#include "../agent_json.h"
#ifndef HDCCTL_HAS_CPYTHON
#define HDCCTL_HAS_CPYTHON 0
#endif

namespace hdcagent::python {
static std::string Failure(const std::string& message, bool cancelled = false, bool timedOut = false, bool pending = false)
{
    return "{\"ok\":false,\"stdout\":\"\",\"stderr\":" + JsonQuote(message) +
        ",\"cancelled\":" + (cancelled ? "true" : "false") + ",\"timedOut\":" + (timedOut ? "true" : "false") +
        ",\"truncated\":false,\"pendingNativeCall\":" + (pending ? "true" : "false") + ",\"elapsedMs\":0}";
}
}

#if !HDCCTL_HAS_CPYTHON
namespace hdcagent::python {
bool Available() { return false; }
bool Cancel(const std::string&) { return false; }
std::string Execute(const std::string&) { return Failure("Embedded Python is unavailable for this ABI; an arm64 CPython 3.13 runtime is required."); }
}
#else

#include <Python.h>
#include "../agent_host.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <fcntl.h>
#include <fstream>
#include <future>
#include <limits.h>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <thread>
#include <unistd.h>
#include <sys/stat.h>

extern "C" {
PyObject* PyInit_math(); PyObject* PyInit__json(); PyObject* PyInit__datetime();
PyObject* PyInit_binascii(); PyObject* PyInit_zlib(); PyObject* PyInit_array();
PyObject* PyInit__struct(); PyObject* PyInit__random(); PyObject* PyInit__bisect();
PyObject* PyInit__heapq(); PyObject* PyInit__pickle(); PyObject* PyInit__csv();
PyObject* PyInit_cmath(); PyObject* PyInit_unicodedata(); PyObject* PyInit__asyncio();
}

namespace hdcagent::python {
namespace {
constexpr size_t CODE_LIMIT = 256 * 1024;
// Even a string of JSON-escaped control bytes fits AgentState's 256 KiB wire
// limit at this budget (32 KiB * 6), without cutting a UTF-8 code point.
constexpr size_t OUTPUT_LIMIT = 32 * 1024;
struct Job {
    std::string id, code, filename, input, workspace, pythonRoot;
    int64_t deadline = 0;
    std::atomic<bool> cancelled{false};
    std::atomic<bool> timedOut{false};
    std::promise<std::string> completion;
    std::string output, error;
    bool truncated = false;
    uint64_t traceTicks = 0;
};
thread_local Job* currentJob = nullptr;
std::atomic<uint64_t> childCounter{0};

std::string Canonical(const std::string& path)
{
    if (path.empty() || path[0] != '/' || path.find('\0') != std::string::npos) throw std::runtime_error("Expected an absolute filesystem path");
    char buffer[PATH_MAX];
    if (!realpath(path.c_str(), buffer)) throw std::runtime_error("Required Python/workspace path is unavailable");
    return buffer;
}

std::string ReadFile(const std::string& path, const std::string& allowedRoot, size_t limit)
{
    const auto canonical = Canonical(path);
    if (canonical.rfind(allowedRoot + '/', 0) != 0) throw std::runtime_error("Python file path escapes its allowed directory");
    const int fd = open(canonical.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) throw std::runtime_error("Cannot open Python input file");
    try {
        char resolved[PATH_MAX];
        const auto link = "/proc/self/fd/" + std::to_string(fd);
        const ssize_t length = readlink(link.c_str(), resolved, sizeof(resolved) - 1);
        if (length <= 0) throw std::runtime_error("Cannot verify Python file descriptor");
        resolved[length] = 0;
        if (std::string(resolved) != canonical) throw std::runtime_error("Python input file changed while opening");
        struct stat metadata{};
        if (fstat(fd, &metadata) || !S_ISREG(metadata.st_mode) || metadata.st_size < 0 || static_cast<size_t>(metadata.st_size) > limit) {
            throw std::runtime_error("Python file is not a regular file or exceeds its size limit");
        }
        std::string content;
        char chunk[8192];
        for (;;) {
            const ssize_t n = read(fd, chunk, sizeof(chunk));
            if (n < 0) throw std::runtime_error("Python file read failed");
            if (n == 0) break;
            if (content.size() + static_cast<size_t>(n) > limit) throw std::runtime_error("Python file grew beyond its size limit");
            content.append(chunk, static_cast<size_t>(n));
        }
        close(fd);
        return content;
    } catch (...) { close(fd); throw; }
}

bool Interrupted(Job& job)
{
    if (EpochMs() >= job.deadline) { job.timedOut.store(true); job.cancelled.store(true); }
    if (!job.cancelled.load() && AgentHost::Instance().State().IsCancelled(job.id)) job.cancelled.store(true);
    return job.cancelled.load();
}

void Append(Job& job, const std::string& channel, const char* bytes, size_t count)
{
    const size_t used = job.output.size() + job.error.size();
    size_t keep = std::min(count, OUTPUT_LIMIT - std::min(used, OUTPUT_LIMIT));
    if (keep < count) {
        job.truncated = true;
        while (keep > 0 && (static_cast<unsigned char>(bytes[keep]) & 0xc0) == 0x80) --keep;
    }
    (channel == "stderr" ? job.error : job.output).append(bytes, keep);
}

int Trace(PyObject*, PyFrameObject* frame, int event, PyObject*)
{
    if (!currentJob) return 0;
    if (event == PyTrace_CALL) {
        if (PyObject_SetAttrString(reinterpret_cast<PyObject*>(frame), "f_trace_opcodes", Py_True) < 0) PyErr_Clear();
    }
    if ((++currentJob->traceTicks % 128) == 0 && Interrupted(*currentJob)) {
        PyErr_SetString(PyExc_KeyboardInterrupt, currentJob->timedOut.load() ? "Python deadline exceeded" : "Python execution cancelled");
        return -1;
    }
    return 0;
}

PyObject* Write(PyObject*, PyObject* args)
{
    const char* channel = nullptr;
    PyObject* text = nullptr;
    if (!PyArg_ParseTuple(args, "sU", &channel, &text)) return nullptr;
    if (!currentJob) { Py_RETURN_NONE; }
    Py_ssize_t length = 0;
    const char* utf8 = PyUnicode_AsUTF8AndSize(text, &length);
    if (!utf8) return nullptr;
    Append(*currentJob, channel, utf8, static_cast<size_t>(length));
    if (Interrupted(*currentJob)) {
        PyErr_SetString(PyExc_KeyboardInterrupt, "Python execution cancelled or timed out"); return nullptr;
    }
    Py_RETURN_NONE;
}

PyObject* Sleep(PyObject*, PyObject* args)
{
    double seconds = 0;
    if (!PyArg_ParseTuple(args, "d", &seconds)) return nullptr;
    if (!currentJob || !std::isfinite(seconds) || seconds < 0) { PyErr_SetString(PyExc_ValueError, "Invalid sleep duration"); return nullptr; }
    const int64_t until = EpochMs() + static_cast<int64_t>(std::min(seconds, 86400.0) * 1000);
    Job& job = *currentJob;
    Py_BEGIN_ALLOW_THREADS
    while (EpochMs() < until && !Interrupted(job)) std::this_thread::sleep_for(std::chrono::milliseconds(20));
    Py_END_ALLOW_THREADS
    if (Interrupted(job)) { PyErr_SetString(PyExc_KeyboardInterrupt, "Python sleep cancelled or timed out"); return nullptr; }
    Py_RETURN_NONE;
}

PyObject* CallTool(PyObject*, PyObject* args)
{
    const char* name = nullptr;
    const char* parameters = nullptr;
    if (!PyArg_ParseTuple(args, "ss", &name, &parameters)) return nullptr;
    if (!currentJob || Interrupted(*currentJob)) { PyErr_SetString(PyExc_KeyboardInterrupt, "Python execution cancelled"); return nullptr; }
    Job& job = *currentJob;
    const std::string arguments(parameters);
    JsonObject parsed;
    if (arguments.size() > 192 * 1024 || !parsed.Parse(arguments)) { PyErr_SetString(PyExc_ValueError, "Tool arguments must be a JSON object smaller than 192 KiB"); return nullptr; }
    const std::string id = "py-" + job.id + '-' + std::to_string(++childCounter);
    ToolRequest request{id, "hdcctl_mcp", "{\"name\":" + JsonQuote(name) + ",\"arguments\":" + arguments + '}', job.deadline};
    ToolResponse response;
    std::string error;
    Py_BEGIN_ALLOW_THREADS
    try {
        auto& state = AgentHost::Instance().State();
        if (!state.Submit(request, error)) throw std::runtime_error(error);
        // Wait uses its own native thread, not the NAPI/Node libuv thread pool.
        // Cancelling the parent also cancels an already claimed child request.
        auto waiting = std::async(std::launch::async, [&state, id] { return state.Wait(id); });
        while (waiting.wait_for(std::chrono::milliseconds(25)) != std::future_status::ready) {
            if (Interrupted(job)) state.Cancel(id);
        }
        response = waiting.get();
        if (!response.success) throw std::runtime_error(response.error);
        JsonObject payload;
        if (!payload.Parse(response.output)) throw std::runtime_error("Invalid MCP response");
        const auto payloadPath = payload.Text("payloadPath");
        if (!payloadPath.empty()) {
            const auto results = Canonical(job.pythonRoot + "/../bridge/results");
            response.output = ReadFile(payloadPath, results, 16 * 1024 * 1024);
            const auto canonicalPayload = Canonical(payloadPath);
            if (canonicalPayload.rfind(results + "/hdc-", 0) == 0) unlink(canonicalPayload.c_str());
        }
    } catch (const std::exception& e) { error = e.what(); }
    Py_END_ALLOW_THREADS
    if (Interrupted(job)) { PyErr_SetString(PyExc_KeyboardInterrupt, "Python phone operation cancelled; an issued single device command may already have completed"); return nullptr; }
    if (!error.empty()) { PyErr_SetString(PyExc_RuntimeError, error.c_str()); return nullptr; }
    return PyUnicode_DecodeUTF8(response.output.data(), static_cast<Py_ssize_t>(response.output.size()), "strict");
}

PyMethodDef methods[] = {{"write", Write, METH_VARARGS, nullptr}, {"sleep", Sleep, METH_VARARGS, nullptr},
    {"call", CallTool, METH_VARARGS, nullptr}, {nullptr, nullptr, 0, nullptr}};
PyModuleDef module = {PyModuleDef_HEAD_INIT, "_hdcctl_python", nullptr, -1, methods, nullptr, nullptr, nullptr, nullptr};
PyObject* InitHostModule() { return PyModule_Create(&module); }

class Engine {
public:
    Engine() { std::thread([this] { Work(); }).detach(); }
    std::string Run(const std::string& options)
    {
        auto job = std::make_shared<Job>();
        try {
            if (options.size() > 512 * 1024) throw std::runtime_error("Python request exceeds 512 KiB");
            JsonObject parsed;
            if (!parsed.Parse(options)) throw std::runtime_error("Invalid Python request JSON");
            job->id = parsed.Text("requestId");
            if (job->id.empty() || job->id.size() > 80) throw std::runtime_error("Missing Python bridge request identity");
            job->workspace = Canonical(parsed.Text("workspaceRoot"));
            job->pythonRoot = Canonical(parsed.Text("pythonRoot"));
            job->code = parsed.Text("code");
            job->filename = "<phone-python>";
            const auto file = parsed.Text("path");
            if (!job->code.empty() && !file.empty()) throw std::runtime_error("Provide code or path, not both");
            if (!file.empty()) {
                job->filename = file[0] == '/' ? file : job->workspace + '/' + file;
                job->code = ReadFile(job->filename, job->workspace, CODE_LIMIT);
            }
            if (job->code.empty() || job->code.size() > CODE_LIMIT || job->code.find('\0') != std::string::npos) {
                throw std::runtime_error("Python source must contain 1..256 KiB without NUL bytes");
            }
            job->input = parsed.Text("inputJson");
            if (job->input.empty()) job->input = "null";
            job->deadline = EpochMs() + static_cast<int64_t>(std::clamp(parsed.Number("timeoutMs", 10000), 100.0, 120000.0));
        } catch (const std::exception& error) { return Failure(error.what()); }
        auto result = job->completion.get_future();
        {
            std::lock_guard<std::mutex> lock(mutex_);
            // A single NAPI async worker may wait for Python. Never saturate the
            // libuv pool with queued Python parents and starve child tool claims.
            if (active_) return Failure("Python is already executing. Wait for the current run or stop it first.");
            active_ = job;
            pending_ = job;
        }
        changed_.notify_one();
        while (result.wait_for(std::chrono::milliseconds(25)) != std::future_status::ready) {
            if (Interrupted(*job)) {
                if (result.wait_for(std::chrono::milliseconds(250)) == std::future_status::ready) return result.get();
                return Failure("Cancellation requested; Python is still inside a non-cooperative native call. No new Python run can begin until it returns. Restart the app if it remains blocked.", true, job->timedOut.load(), true);
            }
        }
        return result.get();
    }
    bool CancelRun(const std::string& id)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!active_ || active_->id != id) return false;
        active_->cancelled.store(true);
        return true;
    }
private:
    std::mutex mutex_;
    std::condition_variable changed_;
    std::shared_ptr<Job> active_, pending_;
    PyThreadState* threadState_ = nullptr;
    PyObject* bootstrap_ = nullptr;
    PyObject* stdout_ = nullptr;
    PyObject* stderr_ = nullptr;
    std::string initializedRoot_, initError_;

    bool Initialize(Job& job)
    {
        if (threadState_) return initializedRoot_ == job.pythonRoot;
        if (!initError_.empty()) return false;
        try {
            const auto bootstrap = ReadFile(job.pythonRoot + "/bootstrap.py", job.pythonRoot, CODE_LIMIT);
#ifndef HDCCTL_PYTHON_HOST_TEST
            Canonical(job.pythonRoot + "/python313.zip");
#endif
            PyImport_AppendInittab("_hdcctl_python", InitHostModule);
#ifndef HDCCTL_PYTHON_HOST_TEST
            PyImport_AppendInittab("math", PyInit_math); PyImport_AppendInittab("_json", PyInit__json);
            PyImport_AppendInittab("_datetime", PyInit__datetime); PyImport_AppendInittab("binascii", PyInit_binascii);
            PyImport_AppendInittab("zlib", PyInit_zlib); PyImport_AppendInittab("array", PyInit_array);
            PyImport_AppendInittab("_struct", PyInit__struct); PyImport_AppendInittab("_random", PyInit__random);
            PyImport_AppendInittab("_bisect", PyInit__bisect); PyImport_AppendInittab("_heapq", PyInit__heapq);
            PyImport_AppendInittab("_pickle", PyInit__pickle); PyImport_AppendInittab("_csv", PyInit__csv);
            PyImport_AppendInittab("cmath", PyInit_cmath); PyImport_AppendInittab("unicodedata", PyInit_unicodedata);
            PyImport_AppendInittab("_asyncio", PyInit__asyncio);
#endif
            PyConfig config;
            PyConfig_InitIsolatedConfig(&config);
            config.install_signal_handlers = 0;
            config.site_import = 0;
            config.write_bytecode = 0;
#ifdef HDCCTL_PYTHON_HOST_TEST
            // Linux regression harness uses its installed CPython standard
            // library. Production always uses the bundled 3.13 archive below.
            config.module_search_paths_set = 0;
            PyStatus status = PyConfig_SetBytesString(&config, &config.program_name, "/usr/bin/python3");
#else
            config.module_search_paths_set = 1;
            PyStatus status = PyConfig_SetBytesString(&config, &config.program_name, "hdcctl_python");
            if (!PyStatus_Exception(status)) {
                for (const auto& p : {job.pythonRoot + "/python313.zip", job.workspace}) {
                    wchar_t* wide = Py_DecodeLocale(p.c_str(), nullptr);
                    if (!wide) { PyConfig_Clear(&config); throw std::runtime_error("Cannot decode Python runtime path"); }
                    status = PyWideStringList_Append(&config.module_search_paths, wide);
                    PyMem_RawFree(wide);
                    if (PyStatus_Exception(status)) break;
                }
            }
#endif
            if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
            const std::string error = PyStatus_Exception(status) ? (status.err_msg ? status.err_msg : "Python initialization failed") : "";
            PyConfig_Clear(&config);
            if (!error.empty()) throw std::runtime_error(error);
            bootstrap_ = PyDict_New();
            PyDict_SetItemString(bootstrap_, "__builtins__", PyEval_GetBuiltins());
            PyObject* value = PyRun_StringFlags(bootstrap.c_str(), Py_file_input, bootstrap_, bootstrap_, nullptr);
            if (!value) {
                PyErr_Clear();
                initError_ = "Python host bootstrap failed";
                threadState_ = PyEval_SaveThread();
                return false;
            }
            Py_DECREF(value);
            stdout_ = PySys_GetObject("stdout"); Py_XINCREF(stdout_);
            stderr_ = PySys_GetObject("stderr"); Py_XINCREF(stderr_);
            initializedRoot_ = job.pythonRoot;
            threadState_ = PyEval_SaveThread();
            return true;
        } catch (const std::exception& error) { initError_ = error.what(); return false; }
    }

    void RecordException(Job& job)
    {
        PyObject *type = nullptr, *value = nullptr, *traceback = nullptr;
        PyErr_Fetch(&type, &value, &traceback);
        PyErr_NormalizeException(&type, &value, &traceback);
        // PyErr_Print handles SystemExit by terminating the embedding process.
        // Format the exception ourselves instead, including SystemExit.
        PyObject* text = value ? PyObject_Str(value) : nullptr;
        const char* message = text ? PyUnicode_AsUTF8(text) : nullptr;
        std::string description = type && PyType_Check(type) ? reinterpret_cast<PyTypeObject*>(type)->tp_name : "PythonError";
        description += ": "; description += message ? message : "execution failed"; description += '\n';
        Append(job, "stderr", description.data(), description.size());
        Py_XDECREF(text); Py_XDECREF(type); Py_XDECREF(value); Py_XDECREF(traceback); PyErr_Clear();
    }

    std::string Evaluate(Job& job)
    {
        const auto began = EpochMs();
        if (Interrupted(job)) return Failure("Python request cancelled before execution", true, job.timedOut.load());
        if (!Initialize(job)) return Failure("Python initialization failed: " + initError_);
        PyEval_RestoreThread(threadState_);
        currentJob = &job;
        PySys_SetObject("stdout", stdout_); PySys_SetObject("stderr", stderr_);
        PyObject* globals = PyDict_New();
        PyObject* workspace = PyUnicode_FromString(job.workspace.c_str());
        PyObject* filename = PyUnicode_FromString(job.filename.c_str());
        PyObject* name = PyUnicode_FromString("__main__");
        PyDict_SetItemString(globals, "__builtins__", PyEval_GetBuiltins());
        PyDict_SetItemString(globals, "__workspace__", workspace);
        PyDict_SetItemString(globals, "__file__", filename);
        PyDict_SetItemString(globals, "__name__", name);
        Py_DECREF(workspace); Py_DECREF(filename); Py_DECREF(name);
        PyEval_SetTrace(Trace, nullptr);
        PyObject* json = PyImport_ImportModule("json");
        PyObject* input = json ? PyObject_CallMethod(json, "loads", "s", job.input.c_str()) : nullptr;
        bool ok = input != nullptr;
        if (input) { PyDict_SetItemString(globals, "__input__", input); Py_DECREF(input); }
        Py_XDECREF(json);
        if (ok) {
            PyObject* compiled = Py_CompileString(job.code.c_str(), job.filename.c_str(), Py_file_input);
            PyObject* result = compiled ? PyEval_EvalCode(compiled, globals, globals) : nullptr;
            ok = result != nullptr;
            Py_XDECREF(result); Py_XDECREF(compiled);
        }
        PyEval_SetTrace(nullptr, nullptr);
        if (!ok) RecordException(job);
        Py_DECREF(globals);
        PySys_SetObject("stdout", stdout_); PySys_SetObject("stderr", stderr_);
        currentJob = nullptr;
        threadState_ = PyEval_SaveThread();
        const bool cancelled = Interrupted(job);
        return "{\"ok\":" + std::string(ok && !cancelled ? "true" : "false") + ",\"stdout\":" + JsonQuote(job.output) +
            ",\"stderr\":" + JsonQuote(job.error) + ",\"cancelled\":" + (cancelled ? "true" : "false") +
            ",\"timedOut\":" + (job.timedOut.load() ? "true" : "false") + ",\"truncated\":" + (job.truncated ? "true" : "false") +
            ",\"pendingNativeCall\":false,\"elapsedMs\":" + std::to_string(EpochMs() - began) + '}';
    }

    void Work()
    {
        for (;;) {
            std::shared_ptr<Job> job;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                changed_.wait(lock, [this] { return pending_ != nullptr; });
                job = pending_; pending_.reset();
            }
            std::string result;
            try { result = Evaluate(*job); }
            catch (const std::exception& error) { result = Failure(error.what()); }
            catch (...) { result = Failure("Unexpected Python native execution error"); }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                active_.reset();
            }
            job->completion.set_value(std::move(result));
        }
    }
};
Engine& Instance() { static Engine* engine = new Engine(); return *engine; }
}
bool Available() { return true; }
bool Cancel(const std::string& id) { return Instance().CancelRun(id); }
std::string Execute(const std::string& options) { return Instance().Run(options); }
}
#endif
