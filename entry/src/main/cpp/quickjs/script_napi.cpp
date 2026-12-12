#include "script_napi.h"
#include "device_queue.h"
#include <cmath>
#include <cstdint>
#include <memory>
#include <mutex>

namespace {
using namespace hdcctl;
struct Run {
  DeviceQueue queue;
  ScriptEngine engine;
  std::string source;
  std::string token;
  int timeout = 0;
  bool compileOnly = false;
  ScriptResult result;
  napi_deferred deferred = nullptr;
  napi_async_work work = nullptr;
  Run() : engine([this](const std::string &method, const std::string &args,
      const std::atomic<bool> &cancelled, std::chrono::steady_clock::time_point deadline) {
    return queue.Call(method, args, cancelled, deadline);
  }) {}
};
std::mutex active_mutex;
std::shared_ptr<Run> active;

napi_value Bool(napi_env env, bool b) { napi_value v; napi_get_boolean(env, b, &v); return v; }
napi_value Null(napi_env env) { napi_value v; napi_get_null(env, &v); return v; }
void Put(napi_env env, napi_value o, const char *key, const std::string &s) {
  napi_value v; napi_create_string_utf8(env, s.data(), s.size(), &v); napi_set_named_property(env, o, key, v);
}
bool Read(napi_env env, napi_value v, std::string &s, size_t max) {
  size_t size = 0, read = 0;
  if (napi_get_value_string_utf8(env, v, nullptr, 0, &size) != napi_ok || size > max) return false;
  s.resize(size + 1);
  if (napi_get_value_string_utf8(env, v, s.data(), s.size(), &read) != napi_ok) return false;
  s.resize(read); return true;
}
std::shared_ptr<Run> Current() { std::lock_guard<std::mutex> lock(active_mutex); return active; }
void Execute(napi_env, void *data) {
  auto &run = *static_cast<std::shared_ptr<Run> *>(data);
  try { run->result = run->engine.Run(run->source, run->timeout, run->compileOnly); }
  catch (...) { run->result = {false, "", "原生脚本执行失败"}; }
}
void Finished(napi_env env, napi_status status, void *data) {
  std::unique_ptr<std::shared_ptr<Run>> owner(static_cast<std::shared_ptr<Run> *>(data));
  auto run = *owner;
  { std::lock_guard<std::mutex> lock(active_mutex); if (active == run) active.reset(); }
  napi_value result; napi_create_object(env, &result);
  napi_set_named_property(env, result, "ok", Bool(env, status == napi_ok && run->result.ok));
  Put(env, result, "value", run->result.value);
  Put(env, result, "error", status == napi_ok ? run->result.error : "原生脚本任务被取消");
  Put(env, result, "log", run->result.log);
  napi_set_named_property(env, result, "logTruncated", Bool(env, run->result.logTruncated));
  napi_resolve_deferred(env, run->deferred, result);
  napi_delete_async_work(env, run->work);
}
napi_value StartMode(napi_env env, napi_callback_info info, bool compileOnly) {
  size_t argc = 3; napi_value args[3]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string source, token; double timeout = 0;
  if (argc != (compileOnly ? 2 : 3) || !Read(env, args[0], source, 256 * 1024) ||
      (!compileOnly && (!Read(env, args[2], token, 128) || token.empty())) ||
      napi_get_value_double(env, args[1], &timeout) != napi_ok || !std::isfinite(timeout) ||
      std::trunc(timeout) != timeout || timeout > INT32_MAX || (timeout != 0 && timeout < 100)) {
    napi_throw_type_error(env, nullptr, "无效的脚本或超时时间"); return nullptr;
  }
  auto run = std::make_shared<Run>(); run->source = std::move(source); run->token = std::move(token);
  run->timeout = static_cast<int32_t>(timeout); run->compileOnly = compileOnly;
  { std::lock_guard<std::mutex> lock(active_mutex);
    if (active) { napi_throw_error(env, nullptr, "已有脚本正在运行"); return nullptr; }
    active = run;
  }
  napi_value promise, name;
  auto *owner = new std::shared_ptr<Run>(run);
  if (napi_create_promise(env, &run->deferred, &promise) != napi_ok ||
      napi_create_string_utf8(env, "QuickJS script", NAPI_AUTO_LENGTH, &name) != napi_ok ||
      napi_create_async_work(env, nullptr, name, Execute, Finished, owner, &run->work) != napi_ok ||
      napi_queue_async_work(env, run->work) != napi_ok) {
    if (run->work) napi_delete_async_work(env, run->work);
    { std::lock_guard<std::mutex> lock(active_mutex); if (active == run) active.reset(); }
    delete owner; napi_throw_error(env, nullptr, "无法启动脚本线程"); return nullptr;
  }
  return promise;
}
napi_value Start(napi_env env, napi_callback_info info) { return StartMode(env, info, false); }
napi_value Check(napi_env env, napi_callback_info info) { return StartMode(env, info, true); }
napi_value GetLog(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value args[1]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string token;
  if (argc != 1 || !Read(env, args[0], token, 128) || token.empty()) {
    napi_throw_type_error(env, nullptr, "无效的脚本运行标识"); return nullptr;
  }
  auto run = Current();
  if (!run || run->compileOnly || run->token != token) return Null(env);
  ScriptLog log = run->engine.LogSnapshot();
  napi_value result; napi_create_object(env, &result);
  Put(env, result, "text", log.text);
  napi_set_named_property(env, result, "truncated", Bool(env, log.truncated));
  return result;
}
napi_value Cancel(napi_env env, napi_callback_info) {
  auto run = Current(); if (run) run->engine.Cancel(); return Bool(env, !!run);
}
napi_value Claim(napi_env env, napi_callback_info) {
  auto run = Current(); if (!run) return Null(env);
  auto request = run->queue.Claim(); if (!request) return Null(env);
  napi_value result; napi_create_object(env, &result);
  Put(env, result, "id", std::to_string(request->id));
  Put(env, result, "method", request->method); Put(env, result, "args", request->args);
  return result;
}
napi_value Complete(napi_env env, napi_callback_info info) {
  size_t argc = 4; napi_value args[4]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string id, json, error; bool ok = false;
  if (argc != 4 || !Read(env, args[0], id, 20) || id.empty() ||
      napi_get_value_bool(env, args[1], &ok) != napi_ok || !Read(env, args[2], json, 256 * 1024) ||
      !Read(env, args[3], error, 4096)) { napi_throw_type_error(env, nullptr, "无效的设备结果"); return nullptr; }
  uint64_t number = 0;
  for (char c : id) {
    if (c < '0' || c > '9' || number > (UINT64_MAX - (c - '0')) / 10) return Bool(env, false);
    number = number * 10 + (c - '0');
  }
  auto run = Current(); return Bool(env, run && run->queue.Complete(number, {ok, std::move(json), std::move(error)}));
}
}
void RegisterScriptNapi(napi_env env, napi_value exports) {
  napi_property_descriptor props[] = {
    {"scriptStart", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scriptCheck", nullptr, Check, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scriptGetLog", nullptr, GetLog, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scriptCancel", nullptr, Cancel, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scriptClaim", nullptr, Claim, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scriptComplete", nullptr, Complete, nullptr, nullptr, nullptr, napi_default, nullptr}
  };
  napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
}
