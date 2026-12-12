#pragma once
#include "script_engine.h"
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <optional>

namespace hdcctl {
struct DeviceRequest { uint64_t id; std::string method; std::string args; };

// Single-script rendezvous. The owner must outlive all callers. A claimed
// request may already have affected the device when cancellation arrives.
class DeviceQueue {
public:
  HostResult Call(const std::string &method, const std::string &args,
                  const std::atomic<bool> &cancelled,
                  std::chrono::steady_clock::time_point deadline);
  std::optional<DeviceRequest> Claim();
  bool Complete(uint64_t id, HostResult result);
private:
  std::mutex mutex_;
  std::condition_variable changed_;
  std::optional<DeviceRequest> pending_;
  std::optional<HostResult> result_;
  bool claimed_ = false;
  const std::atomic<bool> *cancelled_ = nullptr;
  std::chrono::steady_clock::time_point deadline_;
};
}
