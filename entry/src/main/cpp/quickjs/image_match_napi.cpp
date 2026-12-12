#include "image_match_napi.h"
#include "image_match.h"
#include <atomic>
#include <memory>
#include <new>
#include <vector>
namespace {
std::atomic<bool> busy{false};
struct Work {
  std::vector<uint8_t> screen, pattern;
  int32_t w, h, pw, ph, x, y, rw, rh;
  double threshold;
  hdcctl::MatchResult result;
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  ~Work() { busy.store(false); }
};
void Run(napi_env, void *data) {
  auto *w = static_cast<Work *>(data);
  try { w->result = hdcctl::MatchImage(w->screen.data(), w->screen.size(), w->w, w->h,
    w->pattern.data(), w->pattern.size(), w->pw, w->ph, w->x, w->y, w->rw, w->rh, w->threshold); }
  catch (...) { w->result.error = "图像匹配失败"; }
}
void Finish(napi_env env, napi_status status, void *data) {
  std::unique_ptr<Work> w(static_cast<Work *>(data));
  napi_value result, value;
  napi_create_object(env, &result);
  napi_get_boolean(env, status == napi_ok && w->result.valid, &value); napi_set_named_property(env, result, "valid", value);
  napi_get_boolean(env, w->result.found, &value); napi_set_named_property(env, result, "found", value);
  napi_create_int32(env, w->result.x, &value); napi_set_named_property(env, result, "x", value);
  napi_create_int32(env, w->result.y, &value); napi_set_named_property(env, result, "y", value);
  napi_create_double(env, w->result.score, &value); napi_set_named_property(env, result, "score", value);
  const std::string error = status == napi_ok ? w->result.error : "图像匹配任务取消";
  napi_create_string_utf8(env, error.c_str(), error.size(), &value); napi_set_named_property(env, result, "error", value);
  napi_resolve_deferred(env, w->deferred, result);
  napi_delete_async_work(env, w->work);
}
bool Bytes(napi_env env, napi_value value, std::vector<uint8_t> &out, size_t max) {
  void *data = nullptr; size_t length = 0;
  if (napi_get_arraybuffer_info(env, value, &data, &length) != napi_ok || !data || length == 0 || length > max) return false;
  auto *first = static_cast<uint8_t *>(data);
  out.assign(first, first + length); return true;
}
napi_value Match(napi_env env, napi_callback_info info) {
  size_t argc = 11; napi_value args[11]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  bool expected = false;
  if (!busy.compare_exchange_strong(expected, true)) { napi_throw_error(env, nullptr, "图像匹配正在进行"); return nullptr; }
  std::unique_ptr<Work> w(new (std::nothrow) Work());
  if (!w) { busy.store(false); napi_throw_error(env, nullptr, "图像匹配内存不足"); return nullptr; }
  try {
  if (argc != 11 || !Bytes(env, args[0], w->screen, 64000000) ||
      napi_get_value_int32(env, args[1], &w->w) != napi_ok || napi_get_value_int32(env, args[2], &w->h) != napi_ok ||
      !Bytes(env, args[3], w->pattern, 4000000) || napi_get_value_int32(env, args[4], &w->pw) != napi_ok ||
      napi_get_value_int32(env, args[5], &w->ph) != napi_ok || napi_get_value_int32(env, args[6], &w->x) != napi_ok ||
      napi_get_value_int32(env, args[7], &w->y) != napi_ok || napi_get_value_int32(env, args[8], &w->rw) != napi_ok ||
      napi_get_value_int32(env, args[9], &w->rh) != napi_ok || napi_get_value_double(env, args[10], &w->threshold) != napi_ok) {
    napi_throw_type_error(env, nullptr, "图像匹配参数无效"); return nullptr;
  }
  napi_value promise, name;
  if (napi_create_promise(env, &w->deferred, &promise) != napi_ok ||
      napi_create_string_utf8(env, "image match", NAPI_AUTO_LENGTH, &name) != napi_ok ||
      napi_create_async_work(env, nullptr, name, Run, Finish, w.get(), &w->work) != napi_ok ||
      napi_queue_async_work(env, w->work) != napi_ok) {
    if (w->work) napi_delete_async_work(env, w->work);
    napi_throw_error(env, nullptr, "无法启动图像匹配任务"); return nullptr;
  }
  w.release(); return promise;
  } catch (...) {
    napi_throw_error(env, nullptr, "图像匹配内存不足"); return nullptr;
  }
}
}
void RegisterImageMatchNapi(napi_env env, napi_value exports) {
  napi_property_descriptor prop = {"imageMatch", nullptr, Match, nullptr, nullptr, nullptr, napi_default, nullptr};
  napi_define_properties(env, exports, 1, &prop);
}
