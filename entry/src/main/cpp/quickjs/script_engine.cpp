#include "script_engine.h"
#include "quickjs.h"
#include <algorithm>
#include <cmath>
#include <thread>
#include <vector>

namespace hdcctl {
struct Timer {
  uint32_t id;
  std::chrono::steady_clock::time_point due;
  int64_t interval_ms;
  JSValue callback;
  std::vector<JSValue> args;
};
struct ScriptEnvironment {
  ScriptEngine *engine;
  std::vector<Timer> timers;
  uint32_t next_id = 1;
  uint32_t active_interval = 0;
  bool active_cancelled = false;
};
static void FreeTimer(JSContext *ctx, Timer &timer) {
  JS_FreeValue(ctx, timer.callback);
  for (JSValue arg : timer.args) JS_FreeValue(ctx, arg);
}
struct ScriptBridge {
  static JSValue Log(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    auto *env = static_cast<ScriptEnvironment *>(JS_GetContextOpaque(ctx));
    auto *engine = env ? env->engine : nullptr;
    constexpr size_t limit = 16384;
    if (!engine) return JS_UNDEFINED;
    { std::lock_guard<std::mutex> lock(engine->log_mutex_); if (engine->log_truncated_) return JS_UNDEFINED; }
    for (int i = 0; i < argc; ++i) {
      size_t size = 0;
      const char *text = JS_ToCStringLen(ctx, &size, argv[i]);
      if (!text) return JS_EXCEPTION;
      bool truncated = false;
      {
        std::lock_guard<std::mutex> lock(engine->log_mutex_);
        if (engine->log_truncated_) { JS_FreeCString(ctx, text); return JS_UNDEFINED; }
        if (i && engine->log_.size() < limit) engine->log_ += ' ';
        size_t room = limit - engine->log_.size();
        size_t take = std::min(size, room);
        if (take < size) {
          while (take > 0 && (static_cast<unsigned char>(text[take]) & 0xc0) == 0x80) --take;
          engine->log_truncated_ = true;
        }
        engine->log_.append(text, take);
        truncated = engine->log_truncated_;
      }
      JS_FreeCString(ctx, text);
      if (truncated) break;
    }
    {
      std::lock_guard<std::mutex> lock(engine->log_mutex_);
      if (!engine->log_truncated_ && engine->log_.size() < limit) engine->log_ += '\n';
      else if (engine->log_.size() >= limit) engine->log_truncated_ = true;
    }
    return JS_UNDEFINED;
  }
  static JSValue Call(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    auto *env = static_cast<ScriptEnvironment *>(JS_GetContextOpaque(ctx));
    auto *engine = env ? env->engine : nullptr;
    if (!engine || !engine->host_) return JS_ThrowTypeError(ctx, "设备桥不可用");
    if (argc != 2 || !JS_IsString(argv[0])) return JS_ThrowTypeError(ctx, "deviceCall 需要方法名和参数对象");
    size_t method_size = 0, args_size = 0;
    const char *method = JS_ToCStringLen(ctx, &method_size, argv[0]);
    JSValue encoded = JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED);
    if (!method || JS_IsException(encoded)) { if (method) JS_FreeCString(ctx, method); JS_FreeValue(ctx, encoded); return JS_EXCEPTION; }
    const char *args = JS_ToCStringLen(ctx, &args_size, encoded);
    if (!args || method_size == 0 || method_size > 128 || args_size > 256 * 1024 || !JS_IsString(encoded)) {
      if (args) JS_FreeCString(ctx, args); JS_FreeCString(ctx, method); JS_FreeValue(ctx, encoded);
      return JS_ThrowTypeError(ctx, "设备调用参数无效或过大");
    }
    std::string method_copy(method, method_size), args_copy(args, args_size);
    JS_FreeCString(ctx, args); JS_FreeCString(ctx, method); JS_FreeValue(ctx, encoded);
    if (engine->cancelled_.load() || std::chrono::steady_clock::now() >= engine->deadline_)
      return JS_ThrowInternalError(ctx, "脚本已停止或超时");
    HostResult result;
    try { result = engine->host_(method_copy, args_copy, engine->cancelled_, engine->deadline_); }
    catch (...) { return JS_ThrowInternalError(ctx, "设备桥异常"); }
    if (engine->cancelled_.load() || std::chrono::steady_clock::now() >= engine->deadline_)
      return JS_ThrowInternalError(ctx, "脚本已停止或超时");
    if (!result.ok) return JS_ThrowInternalError(ctx, "%s", result.error.substr(0, 4096).c_str());
    if (result.json.size() > 256 * 1024) return JS_ThrowRangeError(ctx, "设备结果过大");
    return JS_ParseJSON(ctx, result.json.data(), result.json.size(), "device-result.json");
  }
  static JSValue DebugPause(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    if (argc > 2 || (argc > 0 && !JS_IsString(argv[0])))
      return JS_ThrowTypeError(ctx, "debugPause 需要文字标签和可选变量快照");
    JSValue params = JS_NewObject(ctx);
    if (JS_IsException(params)) return JS_EXCEPTION;
    JSValue label = argc > 0 ? JS_DupValue(ctx, argv[0]) : JS_NewString(ctx, "暂停点");
    JSValue vars = argc > 1 ? JS_DupValue(ctx, argv[1]) : JS_NULL;
    if (JS_SetPropertyStr(ctx, params, "label", label) < 0) { JS_FreeValue(ctx, vars); JS_FreeValue(ctx, params); return JS_EXCEPTION; }
    if (JS_SetPropertyStr(ctx, params, "variables", vars) < 0) { JS_FreeValue(ctx, params); return JS_EXCEPTION; }
    JSValue method = JS_NewString(ctx, "__debug_pause__");
    if (JS_IsException(method)) { JS_FreeValue(ctx, params); return JS_EXCEPTION; }
    JSValueConst args[] = {method, params};
    JSValue result = Call(ctx, JS_UNDEFINED, 2, args);
    JS_FreeValue(ctx, method); JS_FreeValue(ctx, params);
    return result;
  }
  static JSValue SetTimer(JSContext *ctx, int argc, JSValueConst *argv, bool repeat) {
    auto *env = static_cast<ScriptEnvironment *>(JS_GetContextOpaque(ctx));
    if (!env || argc < 1 || !JS_IsFunction(ctx, argv[0])) return JS_ThrowTypeError(ctx, "定时器需要函数回调");
    if (argc > 18) return JS_ThrowRangeError(ctx, "定时器参数过多");
    double delay = 0;
    if (argc > 1 && JS_ToFloat64(ctx, &delay, argv[1]) < 0) return JS_EXCEPTION;
    if (!std::isfinite(delay) || delay < 0) delay = 0;
    if (delay > INT32_MAX) return JS_ThrowRangeError(ctx, "定时器延迟超出范围");
    if (env->timers.size() + (env->active_interval ? 1 : 0) >= 64 || env->next_id > 2147483647U)
      return JS_ThrowRangeError(ctx, "定时器数量或编号超出限制");
    int64_t ms = static_cast<int64_t>(delay);
    if (repeat && ms < 1) ms = 1;
    Timer timer{env->next_id++, std::chrono::steady_clock::now() + std::chrono::milliseconds(ms), repeat ? ms : -1,
                JS_DupValue(ctx, argv[0]), {}};
    for (int i = 2; i < argc; ++i) timer.args.push_back(JS_DupValue(ctx, argv[i]));
    const uint32_t id = timer.id;
    env->timers.push_back(std::move(timer));
    return JS_NewUint32(ctx, id);
  }
  static JSValue SetTimeout(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    return SetTimer(ctx, argc, argv, false);
  }
  static JSValue SetInterval(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    return SetTimer(ctx, argc, argv, true);
  }
  static JSValue ClearTimeout(JSContext *ctx, JSValueConst, int argc, JSValueConst *argv) {
    auto *env = static_cast<ScriptEnvironment *>(JS_GetContextOpaque(ctx));
    if (!env || argc == 0) return JS_UNDEFINED;
    int64_t id = 0;
    if (JS_ToInt64(ctx, &id, argv[0]) < 0) return JS_EXCEPTION;
    if (env->active_interval && id == env->active_interval) env->active_cancelled = true;
    auto it = std::find_if(env->timers.begin(), env->timers.end(), [id](const Timer &timer) { return timer.id == id; });
    if (it != env->timers.end()) { FreeTimer(ctx, *it); env->timers.erase(it); }
    return JS_UNDEFINED;
  }
};
static std::string StringValue(JSContext *ctx, JSValueConst value) {
  size_t size = 0;
  const char *text = JS_ToCStringLen(ctx, &size, value);
  if (!text) return "无法转换脚本结果";
  std::string out(text, std::min(size, size_t(32768)));
  JS_FreeCString(ctx, text);
  return out;
}

static std::string ThrownText(JSContext *ctx, JSValueConst thrown) {
  std::string text = StringValue(ctx, thrown);
  if (JS_IsObject(thrown)) {
    JSValue stack = JS_GetPropertyStr(ctx, thrown, "stack");
    if (JS_IsString(stack)) {
      std::string details = StringValue(ctx, stack);
      if (!details.empty()) text += "\n" + details;
    } else if (JS_IsException(stack)) {
      JSValue ignored = JS_GetException(ctx);
      JS_FreeValue(ctx, ignored);
    }
    JS_FreeValue(ctx, stack);
  }
  return text;
}
static std::string ExceptionText(JSContext *ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = ThrownText(ctx, exception);
  JS_FreeValue(ctx, exception);
  return text;
}

int ScriptEngine::Interrupt(JSRuntime *, void *opaque) {
  auto *self = static_cast<ScriptEngine *>(opaque);
  return self->cancelled_.load() || std::chrono::steady_clock::now() >= self->deadline_;
}

ScriptLog ScriptEngine::LogSnapshot() {
  std::lock_guard<std::mutex> lock(log_mutex_);
  return {log_, log_truncated_};
}

ScriptResult ScriptEngine::Run(const std::string &source, int timeout_ms, bool compile_only) {
  ScriptResult out;
  if (source.size() > 256 * 1024 || (timeout_ms != 0 && timeout_ms < 100)) {
    out.error = "脚本大小或超时时间超出限制"; return out;
  }
  deadline_ = timeout_ms == 0 ? std::chrono::steady_clock::time_point::max()
                              : std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
  JSRuntime *rt = JS_NewRuntime();
  if (!rt) { out.error = "无法创建脚本运行时"; return out; }
  JS_SetMemoryLimit(rt, 32 * 1024 * 1024);
  JS_SetMaxStackSize(rt, 512 * 1024);
  JS_SetInterruptHandler(rt, Interrupt, this);
  JSContext *ctx = JS_NewContext(rt);
  if (!ctx) { JS_FreeRuntime(rt); out.error = "无法创建脚本上下文"; return out; }
  ScriptEnvironment env{this, {}, 1, 0, false};
  JS_SetContextOpaque(ctx, &env);
  JSValue global = JS_GetGlobalObject(ctx);
  JS_SetPropertyStr(ctx, global, "deviceCall", JS_NewCFunction(ctx, ScriptBridge::Call, "deviceCall", 2));
  JS_SetPropertyStr(ctx, global, "debugPause", JS_NewCFunction(ctx, ScriptBridge::DebugPause, "debugPause", 2));
  JS_SetPropertyStr(ctx, global, "setTimeout", JS_NewCFunction(ctx, ScriptBridge::SetTimeout, "setTimeout", 2));
  JS_SetPropertyStr(ctx, global, "clearTimeout", JS_NewCFunction(ctx, ScriptBridge::ClearTimeout, "clearTimeout", 1));
  JS_SetPropertyStr(ctx, global, "setInterval", JS_NewCFunction(ctx, ScriptBridge::SetInterval, "setInterval", 2));
  JS_SetPropertyStr(ctx, global, "clearInterval", JS_NewCFunction(ctx, ScriptBridge::ClearTimeout, "clearInterval", 1));
  JSValue console = JS_NewObject(ctx);
  JS_SetPropertyStr(ctx, console, "log", JS_NewCFunction(ctx, ScriptBridge::Log, "log", 1));
  JS_SetPropertyStr(ctx, global, "console", console);
  JS_FreeValue(ctx, global);
  int flags = JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_ASYNC | (compile_only ? JS_EVAL_FLAG_COMPILE_ONLY : 0);
  JSValue value = JS_Eval(ctx, source.data(), source.size(), "script.js", flags);
  if (JS_IsException(value)) {
    out.error = ExceptionText(ctx);
  } else if (compile_only) {
    out.ok = true;
  } else {
    JSContext *job_ctx = nullptr;
    bool failed = false;
    std::vector<JSValue> callback_promises;
    while (!cancelled_.load() && std::chrono::steady_clock::now() < deadline_) {
      int job = JS_ExecutePendingJob(rt, &job_ctx);
      if (job < 0) { out.error = ExceptionText(job_ctx); failed = true; break; }
      if (job > 0) continue;
      for (auto it = callback_promises.begin(); it != callback_promises.end();) {
        const auto state = JS_PromiseState(ctx, *it);
        if (state == JS_PROMISE_REJECTED) {
          JSValue reason = JS_PromiseResult(ctx, *it);
          out.error = ThrownText(ctx, reason); JS_FreeValue(ctx, reason); failed = true; break;
        }
        if (state == JS_PROMISE_FULFILLED) { JS_FreeValue(ctx, *it); it = callback_promises.erase(it); }
        else ++it;
      }
      if (failed) break;
      if (JS_PromiseState(ctx, value) == JS_PROMISE_REJECTED || env.timers.empty()) break;
      auto earliest = std::min_element(env.timers.begin(), env.timers.end(),
        [](const Timer &a, const Timer &b) { return a.due < b.due; });
      auto now = std::chrono::steady_clock::now();
      if (earliest->due > now) {
        std::this_thread::sleep_for(std::min(earliest->due - now, std::chrono::steady_clock::duration(std::chrono::milliseconds(20))));
        continue;
      }
      Timer timer = std::move(*earliest);
      env.timers.erase(earliest);
      if (timer.interval_ms >= 0) { env.active_interval = timer.id; env.active_cancelled = false; }
      JSValue result = JS_Call(ctx, timer.callback, JS_UNDEFINED, static_cast<int>(timer.args.size()), timer.args.data());
      bool repeat = timer.interval_ms >= 0 && !env.active_cancelled && !JS_IsException(result);
      env.active_interval = 0; env.active_cancelled = false;
      if (repeat) {
        timer.due = std::chrono::steady_clock::now() + std::chrono::milliseconds(timer.interval_ms);
        env.timers.push_back(std::move(timer));
      } else FreeTimer(ctx, timer);
      if (JS_IsException(result)) { out.error = ExceptionText(ctx); failed = true; JS_FreeValue(ctx, result); break; }
      if (static_cast<int>(JS_PromiseState(ctx, result)) >= 0) {
        if (callback_promises.size() >= 64) {
          out.error = "未完成的定时器回调过多"; failed = true; JS_FreeValue(ctx, result); break;
        }
        callback_promises.push_back(result);
      } else JS_FreeValue(ctx, result);
    }
    if (!failed && JS_PromiseState(ctx, value) != JS_PROMISE_REJECTED &&
        (!callback_promises.empty() || JS_PromiseState(ctx, value) == JS_PROMISE_PENDING))
      out.error = "脚本仍在等待未完成的异步操作";
    else if (!failed) {
      JSValue settled = JS_PromiseResult(ctx, value);
      if (JS_PromiseState(ctx, value) == JS_PROMISE_REJECTED) out.error = ThrownText(ctx, settled);
      else {
        JSValue completion = JS_GetPropertyStr(ctx, settled, "value");
        if (JS_IsException(completion)) out.error = ExceptionText(ctx);
        else { out.ok = true; out.value = StringValue(ctx, completion); }
        JS_FreeValue(ctx, completion);
      }
      JS_FreeValue(ctx, settled);
    }
    for (JSValue promise : callback_promises) JS_FreeValue(ctx, promise);
  }
  if (cancelled_.load()) { out.ok = false; out.error = "脚本已停止"; }
  else if (std::chrono::steady_clock::now() >= deadline_) { out.ok = false; out.error = "脚本执行超时"; }
  ScriptLog snapshot = LogSnapshot();
  out.log = std::move(snapshot.text);
  out.logTruncated = snapshot.truncated;
  JS_FreeValue(ctx, value);
  for (Timer &timer : env.timers) FreeTimer(ctx, timer);
  env.timers.clear();
  JS_FreeContext(ctx);
  JS_FreeRuntime(rt);
  return out;
}
}
