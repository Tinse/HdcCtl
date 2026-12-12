// Test-only C ABI fixture for exercising the real host's HTTP lifecycle.
// Deliberately not a Node/DSH runtime test.
#include <atomic>
#include <chrono>
#include <cstddef>
#include <thread>
static std::atomic<bool> entered{false};
static std::atomic<bool> released{false};
extern "C" const char* hdcctl_node_embed_version() { return "v26.13.1"; }
extern "C" int hdcctl_node_embed_start(int, const char* const*, char*, size_t)
{
    entered.store(true);
    while (!released.load()) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    return 0;
}
extern "C" bool hdcagent_test_embed_entered() { return entered.load(); }
extern "C" void hdcagent_test_embed_release() { released.store(true); }
