#pragma once
#include <atomic>
#include <chrono>
#include <functional>
#include <mutex>
#include <string>
#include <utility>
struct JSRuntime;

namespace hdcctl {
struct ScriptResult {
  bool ok = false;
  std::string value;
  std::string error;
  std::string log;
  bool logTruncated = false;
};
struct HostResult { bool ok; std::string json; std::string error; };
struct ScriptLog { std::string text; bool truncated = false; };
// Runs on the script thread. Implementations must honor cancellation and
// deadline while waiting for the actual device operation.
using HostCall = std::function<HostResult(const std::string &, const std::string &,
    const std::atomic<bool> &, std::chrono::steady_clock::time_point)>;

// One engine per execution. Cancel may be called from another thread.
// No process, file, network or native modules are exposed by this core.
class ScriptEngine {
public:
  explicit ScriptEngine(HostCall host = {}) : host_(std::move(host)) {}
  ScriptResult Run(const std::string &source, int timeout_ms, bool compile_only = false);
  void Cancel() { cancelled_.store(true); }
  ScriptLog LogSnapshot();
private:
  friend struct ScriptBridge;
  static int Interrupt(JSRuntime *runtime, void *opaque);
  std::atomic<bool> cancelled_{false};
  std::chrono::steady_clock::time_point deadline_;
  HostCall host_;
  std::mutex log_mutex_;
  std::string log_;
  bool log_truncated_ = false;
};
}
