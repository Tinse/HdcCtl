#include "script_engine.h"
#include "device_queue.h"
#include <cassert>
#include <chrono>
#include <thread>
#include <iostream>
int main() {
  hdcctl::ScriptEngine basic;
  auto r = basic.Run("await Promise.resolve(40); 2 + 3", 1000);
  assert(r.ok && r.value == "5");
  hdcctl::ScriptEngine debug([](const std::string &method, const std::string &args,
      const std::atomic<bool> &, std::chrono::steady_clock::time_point) {
    assert(method == "__debug_pause__" && args == "{\"label\":\"checkpoint\",\"variables\":{\"count\":42}}");
    return hdcctl::HostResult{true, "{}", ""};
  });
  r = debug.Run("debugPause('checkpoint', {count:42}); 7", 1000);
  assert(r.ok && r.value == "7");
  hdcctl::ScriptEngine timers;
  auto started = std::chrono::steady_clock::now();
  r = timers.Run("let order=[]; let gone=setTimeout(()=>order.push('bad'), 1); clearTimeout(gone); "
                 "await new Promise(resolve=>setTimeout(resolve, 70, 42)).then(x=>order.push(x)); order.join(',')", 2000);
  assert(r.ok && r.value == "42");
  assert(std::chrono::steady_clock::now() - started >= std::chrono::milliseconds(50));
  hdcctl::ScriptEngine interval;
  r = interval.Run("let n=0; let id=setInterval((x)=>{n+=x; if(n===6) clearInterval(id)},10,2); "
                   "await new Promise(r=>setTimeout(r,80)); n", 1000);
  assert(r.ok && r.value == "6");
  hdcctl::ScriptEngine cross_clear;
  r = cross_clear.Run("let n=0; let id=setInterval(()=>n++,5); setTimeout(()=>clearTimeout(id),25); "
                      "await new Promise(r=>setTimeout(r,60)); n > 0", 1000);
  assert(r.ok && r.value == "true");
  hdcctl::ScriptEngine interval_async;
  r = interval_async.Run("let n=0; let id=setInterval(async()=>{await Promise.resolve(); if(++n===3) clearInterval(id)},5); "
                         "await new Promise(r=>setTimeout(r,60)); n", 1000);
  assert(r.ok && r.value == "3");
  hdcctl::ScriptEngine interval_error;
  r = interval_error.Run("setInterval(()=>{throw Error('interval failed')}, 5)", 1000);
  assert(!r.ok && r.error.find("interval failed") != std::string::npos);
  hdcctl::ScriptEngine interval_limit;
  r = interval_limit.Run("setInterval(()=>{for(let i=0;i<64;i++) setTimeout(()=>{},10000)},1)", 1000);
  assert(!r.ok && r.error.find("定时器数量") != std::string::npos);
  hdcctl::ScriptEngine interval_timeout;
  r = interval_timeout.Run("setInterval(()=>{}, 5)", 100);
  assert(!r.ok && r.error.find("超时") != std::string::npos);
  hdcctl::ScriptEngine interval_cancel;
  std::thread interval_stopper([&] { std::this_thread::sleep_for(std::chrono::milliseconds(50)); interval_cancel.Cancel(); });
  r = interval_cancel.Run("setInterval(()=>{}, 5000)", 10000);
  interval_stopper.join();
  assert(!r.ok && r.error.find("停止") != std::string::npos);
  hdcctl::ScriptEngine unawaited;
  r = unawaited.Run("setTimeout(()=>console.log('later'), 20); 7", 1000);
  assert(r.ok && r.value == "7" && r.log == "later\n");
  hdcctl::ScriptEngine timer_error;
  r = timer_error.Run("setTimeout(()=>{throw new Error('timer failed')}, 10)", 1000);
  assert(!r.ok && r.error.find("timer failed") != std::string::npos);
  hdcctl::ScriptEngine async_timer;
  r = async_timer.Run("setTimeout(async ()=>{await new Promise(r=>setTimeout(r,10)); throw Error('async timer failed')}, 10)", 1000);
  assert(!r.ok && r.error.find("async timer failed") != std::string::npos);
  hdcctl::ScriptEngine timer_limit;
  r = timer_limit.Run("for(let i=0;i<65;i++) setTimeout(()=>{},10000)", 1000);
  assert(!r.ok && r.error.find("定时器数量") != std::string::npos);
  hdcctl::ScriptEngine timer_timeout;
  r = timer_timeout.Run("await new Promise(r=>setTimeout(r, 5000))", 100);
  assert(!r.ok && r.error.find("超时") != std::string::npos);
  hdcctl::ScriptEngine timer_cancel;
  std::thread timer_stopper([&] { std::this_thread::sleep_for(std::chrono::milliseconds(50)); timer_cancel.Cancel(); });
  r = timer_cancel.Run("await new Promise(r=>setTimeout(r, 180000))", 0);
  timer_stopper.join();
  assert(!r.ok && r.error.find("停止") != std::string::npos);
  hdcctl::ScriptEngine logging;
  r = logging.Run("console.log('hello', 42); console.log('鸿蒙'); 7", 1000);
  assert(r.ok && r.value == "7" && r.log == "hello 42\n鸿蒙\n" && !r.logTruncated);
  hdcctl::ScriptEngine reentrant;
  r = reentrant.Run("console.log({toString(){console.log('nested'); return 'outer'}})", 1000);
  assert(r.ok && r.log == "nested\nouter\n");
  std::atomic<bool> waiting{false}, release{false};
  hdcctl::ScriptEngine live([&](const std::string &, const std::string &,
      const std::atomic<bool> &stop, std::chrono::steady_clock::time_point deadline) {
    waiting = true;
    while (!release && !stop && std::chrono::steady_clock::now() < deadline)
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    return hdcctl::HostResult{true, "{}", ""};
  });
  hdcctl::ScriptResult live_result;
  std::thread running([&] { live_result = live.Run("console.log('before'); await deviceCall('wait', {}); console.log('after')", 3000); });
  for (int i = 0; i < 3000 && !waiting; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  assert(waiting);
  auto snapshot = live.LogSnapshot();
  assert(snapshot.text == "before\n" && !snapshot.truncated);
  release = true; running.join();
  assert(live_result.ok && live_result.log == "before\nafter\n");
  hdcctl::ScriptEngine large_log;
  r = large_log.Run("console.log('鸿'.repeat(10000)); 1", 1000);
  assert(r.ok && r.logTruncated && r.log.size() <= 16384);
  hdcctl::ScriptEngine bridge([](const std::string &method, const std::string &args,
      const std::atomic<bool> &, std::chrono::steady_clock::time_point) {
    assert(method == "tap" && args == "{\"x\":10}");
    return hdcctl::HostResult{true, "{\"ok\":true}", ""};
  });
  r = bridge.Run("(await deviceCall('tap', {x:10})).ok", 1000);
  assert(r.ok && r.value == "true");
  hdcctl::ScriptEngine missing;
  r = missing.Run("deviceCall('tap', {})", 1000);
  assert(!r.ok && r.error.find("设备桥不可用") != std::string::npos);
  hdcctl::ScriptEngine rejected([](const std::string &, const std::string &,
      const std::atomic<bool> &, std::chrono::steady_clock::time_point) {
    return hdcctl::HostResult{false, "", "设备离线"};
  });
  r = rejected.Run("deviceCall('tap', {})", 1000);
  assert(!r.ok && r.error.find("设备离线") != std::string::npos);
  hdcctl::ScriptEngine jobs;
  r = jobs.Run("function f(){Promise.resolve().then(f)}; f(); await new Promise(()=>{})", 100);
  assert(!r.ok && r.error.find("超时") != std::string::npos);
  hdcctl::ScriptEngine failure;
  r = failure.Run("throw new Error('bad script')", 1000);
  assert(!r.ok && r.error.find("bad script") != std::string::npos);
  assert(r.error.find("script.js:1") != std::string::npos);
  hdcctl::ScriptEngine syntax;
  r = syntax.Run("await deviceCall('tap', {}); while (true) {}", 1000, true);
  assert(r.ok && r.log.empty()); // Compilation must not execute device calls or loops.
  hdcctl::ScriptEngine bad_syntax;
  r = bad_syntax.Run("const a = 1;\nconst = 2;", 1000, true);
  assert(!r.ok && r.error.find("script.js:2") != std::string::npos);
  hdcctl::ScriptEngine pending;
  r = pending.Run("await new Promise(() => {})", 1000);
  assert(!r.ok && r.error.find("异步") != std::string::npos);
  hdcctl::ScriptEngine timeout;
  r = timeout.Run("while(true) {}", 100);
  assert(!r.ok && r.error.find("超时") != std::string::npos);
  hdcctl::ScriptEngine cancel;
  std::thread stopper([&] { std::this_thread::sleep_for(std::chrono::milliseconds(50)); cancel.Cancel(); });
  r = cancel.Run("while(true) {}", 0);
  stopper.join();
  assert(!r.ok && r.error.find("停止") != std::string::npos);
  hdcctl::DeviceQueue queue;
  hdcctl::ScriptEngine long_limit;
  r = long_limit.Run("6 * 7", 3600001);
  assert(r.ok && r.value == "42");
  hdcctl::ScriptEngine queued([&](const std::string &method, const std::string &args,
      const std::atomic<bool> &stop, std::chrono::steady_clock::time_point deadline) {
    assert(deadline == std::chrono::steady_clock::time_point::max());
    return queue.Call(method, args, stop, deadline);
  });
  std::thread device([&] {
    std::optional<hdcctl::DeviceRequest> request;
    while (!(request = queue.Claim())) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    assert(request->method == "tap" && request->args == "{\"x\":10}");
    assert(!queue.Claim());
    assert(!queue.Complete(request->id + 1, {true, "{}", ""}));
    assert(queue.Complete(request->id, {true, "{\"ok\":true}", ""}));
    assert(!queue.Complete(request->id, {true, "{}", ""}));
  });
  r = queued.Run("(await deviceCall('tap', {x:10})).ok", 0);
  device.join();
  assert(r.ok && r.value == "true");
  hdcctl::DeviceQueue cancelled_queue;
  hdcctl::ScriptEngine cancelled_bridge([&](const std::string &method, const std::string &args,
      const std::atomic<bool> &stop, std::chrono::steady_clock::time_point deadline) {
    return cancelled_queue.Call(method, args, stop, deadline);
  });
  std::thread cancelling_device([&] {
    std::optional<hdcctl::DeviceRequest> request;
    while (!(request = cancelled_queue.Claim())) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    cancelled_bridge.Cancel();
    assert(!cancelled_queue.Complete(request->id, {true, "{}", ""}));
  });
  r = cancelled_bridge.Run("deviceCall('tap', {})", 10000);
  cancelling_device.join();
  assert(!r.ok && r.error.find("停止") != std::string::npos);
  hdcctl::DeviceQueue timed_queue;
  hdcctl::ScriptEngine timed_bridge([&](const std::string &method, const std::string &args,
      const std::atomic<bool> &stop, std::chrono::steady_clock::time_point deadline) {
    return timed_queue.Call(method, args, stop, deadline);
  });
  uint64_t expired_id = 0;
  std::thread slow_device([&] {
    std::optional<hdcctl::DeviceRequest> request;
    while (!(request = timed_queue.Claim())) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    expired_id = request->id;
    std::this_thread::sleep_for(std::chrono::milliseconds(180));
    assert(!timed_queue.Complete(expired_id, {true, "{}", ""}));
  });
  r = timed_bridge.Run("deviceCall('tap', {})", 100);
  slow_device.join();
  assert(!r.ok && r.error.find("超时") != std::string::npos);
  hdcctl::ScriptEngine after_timeout([&](const std::string &method, const std::string &args,
      const std::atomic<bool> &stop, std::chrono::steady_clock::time_point deadline) {
    return timed_queue.Call(method, args, stop, deadline);
  });
  std::thread next_device([&] {
    std::optional<hdcctl::DeviceRequest> request;
    while (!(request = timed_queue.Claim())) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    assert(request->id != expired_id);
    assert(!timed_queue.Complete(expired_id, {true, "{}", ""}));
    assert(timed_queue.Complete(request->id, {true, "7", ""}));
  });
  r = after_timeout.Run("deviceCall('tap', {})", 1000);
  next_device.join();
  assert(r.ok && r.value == "7");
  std::cout << "QuickJS script engine: PASS\n";
}
