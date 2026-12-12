#include "device_queue.h"
#include <algorithm>

namespace hdcctl {
namespace {
std::atomic<uint64_t> next_id{1};
uint64_t AllocateId() {
  uint64_t id = next_id.load();
  while (id != UINT64_MAX) {
    if (next_id.compare_exchange_weak(id, id + 1)) return id;
  }
  return 0;
}
}
HostResult DeviceQueue::Call(const std::string &method, const std::string &args,
    const std::atomic<bool> &cancelled, std::chrono::steady_clock::time_point deadline) {
  std::unique_lock<std::mutex> lock(mutex_);
  if (pending_) return {false, "", "已有设备请求正在执行"};
  if (cancelled.load() || std::chrono::steady_clock::now() >= deadline)
    return {false, "", "脚本已停止或超时"};
  const uint64_t id = AllocateId();
  if (id == 0) return {false, "", "设备请求编号已耗尽"};
  pending_ = DeviceRequest{id, method, args};
  cancelled_ = &cancelled;
  deadline_ = deadline;
  result_.reset();
  claimed_ = false;
  while (!result_ && !cancelled.load() && std::chrono::steady_clock::now() < deadline) {
    changed_.wait_until(lock, std::min(deadline, std::chrono::steady_clock::now() + std::chrono::milliseconds(25)));
  }
  HostResult result = result_ ? std::move(*result_) : HostResult{false, "", "脚本已停止或超时；已发出的设备操作可能已完成"};
  pending_.reset();
  cancelled_ = nullptr;
  result_.reset();
  claimed_ = false;
  return result;
}

std::optional<DeviceRequest> DeviceQueue::Claim() {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!pending_ || claimed_ || result_ || cancelled_->load() ||
      std::chrono::steady_clock::now() >= deadline_) return std::nullopt;
  claimed_ = true;
  return pending_;
}

bool DeviceQueue::Complete(uint64_t id, HostResult result) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!pending_ || !claimed_ || pending_->id != id || result_ || cancelled_->load() ||
      std::chrono::steady_clock::now() >= deadline_ ||
      result.json.size() > 256 * 1024 || result.error.size() > 4096) return false;
  result_ = std::move(result);
  changed_.notify_one();
  return true;
}
}
