#include "schedule_store_napi.h"
#include "schedule_store.h"
#include "schedule_lease.h"
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <new>
namespace {
std::mutex lease_mutex;
std::map<uint64_t, int> leases;
uint64_t next_lease = 1;
struct Work {
  std::string directory, json;
  uint64_t expected = 0;
  bool write = false;
  hdcctl::StoreStatus status = hdcctl::StoreStatus::IoError;
  hdcctl::ScheduleSnapshot snapshot;
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
};
bool ReadString(napi_env env, napi_value value, std::string &out, size_t max) {
  size_t size = 0, read = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &size) != napi_ok || size > max) return false;
  out.resize(size + 1);
  if (napi_get_value_string_utf8(env, value, out.data(), out.size(), &read) != napi_ok) return false;
  out.resize(read); return true;
}
void Run(napi_env, void *data) {
  auto *w = static_cast<Work *>(data);
  try {
    w->status = w->write ? hdcctl::CompareSwapSchedule(w->directory, w->expected, w->json, w->snapshot)
                         : hdcctl::ReadSchedule(w->directory, w->snapshot);
  } catch (...) { w->status = hdcctl::StoreStatus::IoError; }
}
void Put(napi_env env, napi_value object, const char *key, const std::string &s) {
  napi_value value; napi_create_string_utf8(env, s.data(), s.size(), &value); napi_set_named_property(env, object, key, value);
}
void Finish(napi_env env, napi_status status, void *data) {
  std::unique_ptr<Work> w(static_cast<Work *>(data));
  const char *label = "io_error";
  if (status == napi_ok) {
    switch (w->status) {
      case hdcctl::StoreStatus::Ok: label = "ok"; break;
      case hdcctl::StoreStatus::Conflict: label = "conflict"; break;
      case hdcctl::StoreStatus::Invalid: label = "invalid"; break;
      case hdcctl::StoreStatus::CommitUnknown: label = "commit_unknown"; break;
      default: break;
    }
  }
  napi_value result; napi_create_object(env, &result);
  Put(env, result, "status", label); Put(env, result, "revision", std::to_string(w->snapshot.revision));
  Put(env, result, "json", w->snapshot.json);
  napi_resolve_deferred(env, w->deferred, result); napi_delete_async_work(env, w->work);
}
napi_value Start(napi_env env, napi_callback_info info) {
  size_t argc = 3; napi_value args[3]; void *opaque = nullptr;
  napi_get_cb_info(env, info, &argc, args, nullptr, &opaque);
  bool write = opaque != nullptr;
  std::unique_ptr<Work> w(new (std::nothrow) Work());
  if (!w) { napi_throw_error(env, nullptr, "定时任务存储内存不足"); return nullptr; }
  try {
    std::string revision;
    if (argc != (write ? 3u : 1u) || !ReadString(env, args[0], w->directory, 4096) ||
        (write && (!ReadString(env, args[1], revision, 20) || revision.empty() ||
                   !ReadString(env, args[2], w->json, 1024 * 1024)))) {
      napi_throw_type_error(env, nullptr, "定时任务存储参数无效"); return nullptr;
    }
    for (char c : revision) {
      if (c < '0' || c > '9' || w->expected > (std::numeric_limits<uint64_t>::max() - (c - '0')) / 10) {
        napi_throw_type_error(env, nullptr, "版本号无效"); return nullptr;
      }
      w->expected = w->expected * 10 + unsigned(c - '0');
    }
    w->write = write;
    napi_value promise, name;
    if (napi_create_promise(env, &w->deferred, &promise) != napi_ok ||
        napi_create_string_utf8(env, "schedule store", NAPI_AUTO_LENGTH, &name) != napi_ok ||
        napi_create_async_work(env, nullptr, name, Run, Finish, w.get(), &w->work) != napi_ok ||
        napi_queue_async_work(env, w->work) != napi_ok) {
      if (w->work) napi_delete_async_work(env, w->work);
      napi_throw_error(env, nullptr, "无法启动定时任务存储操作"); return nullptr;
    }
    w.release(); return promise;
  } catch (...) { napi_throw_error(env, nullptr, "定时任务存储内存不足"); return nullptr; }
}
napi_value Acquire(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value args[1]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  try {
    std::string directory;
    if (argc != 1 || !ReadString(env, args[0], directory, 4096)) {
      napi_throw_type_error(env, nullptr, "定时任务目录无效"); return nullptr;
    }
    int fd = -1;
    const auto status = hdcctl::AcquireScheduleLease(directory, fd);
    if (status == hdcctl::LeaseStatus::Busy) { napi_value value; napi_get_null(env, &value); return value; }
    if (status != hdcctl::LeaseStatus::Acquired) { napi_throw_error(env, nullptr, "无法获取定时任务运行锁"); return nullptr; }
    std::lock_guard<std::mutex> guard(lease_mutex);
    if (next_lease == std::numeric_limits<uint64_t>::max()) {
      hdcctl::ReleaseScheduleLease(fd); napi_throw_error(env, nullptr, "运行锁编号已耗尽"); return nullptr;
    }
    uint64_t handle = next_lease++;
    std::string text;
    try { text = std::to_string(handle); leases.emplace(handle, fd); }
    catch (...) { hdcctl::ReleaseScheduleLease(fd); throw; }
    napi_value value;
    if (napi_create_string_utf8(env, text.data(), text.size(), &value) != napi_ok) {
      leases.erase(handle); hdcctl::ReleaseScheduleLease(fd); return nullptr;
    }
    return value;
  } catch (...) { napi_throw_error(env, nullptr, "无法创建定时任务运行锁"); return nullptr; }
}
napi_value Release(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value args[1]; napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string handle; uint64_t id = 0;
  if (argc != 1 || !ReadString(env, args[0], handle, 20) || handle.empty()) {
    napi_throw_type_error(env, nullptr, "运行锁编号无效"); return nullptr;
  }
  for (char c : handle) {
    if (c < '0' || c > '9' || id > (std::numeric_limits<uint64_t>::max() - (c - '0')) / 10) {
      napi_throw_type_error(env, nullptr, "运行锁编号无效"); return nullptr;
    }
    id = id * 10 + unsigned(c - '0');
  }
  bool released = false;
  { std::lock_guard<std::mutex> guard(lease_mutex); auto it = leases.find(id);
    if (it != leases.end()) { hdcctl::ReleaseScheduleLease(it->second); leases.erase(it); released = true; } }
  napi_value value; napi_get_boolean(env, released, &value); return value;
}
}
void RegisterScheduleStoreNapi(napi_env env, napi_value exports) {
  static int write_marker;
  napi_property_descriptor properties[] = {
    {"scheduleRead", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scheduleCompareSwap", nullptr, Start, nullptr, nullptr, nullptr, napi_default, &write_marker},
    {"scheduleTryAcquire", nullptr, Acquire, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"scheduleRelease", nullptr, Release, nullptr, nullptr, nullptr, napi_default, nullptr}
  };
  napi_define_properties(env, exports, sizeof(properties) / sizeof(properties[0]), properties);
}
