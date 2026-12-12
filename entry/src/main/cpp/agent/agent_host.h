/* SPDX-License-Identifier: Apache-2.0. HdcCtl independent embedded DSH host. */
#ifndef HDCCTL_AGENT_HOST_H
#define HDCCTL_AGENT_HOST_H
#include "agent_state.h"
#include <atomic>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <vector>

namespace hdcagent {
struct HostOptions {
    std::string runtimeRoot;
    std::string workspaceRoot;
    std::string customNodePath;
    std::map<std::string, std::string> env;
    std::vector<std::string> extraArgs;
};

class AgentHost {
public:
    static AgentHost& Instance();
    bool Start(const HostOptions& options, std::string& error);
    void RequestStop();
    AgentState& State() { return state_; }
private:
    AgentHost() = default;
    void Run(HostOptions options);
    void Watch();
    bool OpenBridge(std::string& error);
    void CloseBridge();
    void AcceptLoop(int server);
    void HandleClient(int fd);

    AgentState state_;
    std::mutex startMutex_;
    std::mutex socketsMutex_;
    std::set<int> clients_;
    std::atomic<bool> active_{false};
    std::atomic<bool> nodeInvoked_{false};
    std::atomic<bool> attempted_{false};
    std::atomic<bool> bridgeRunning_{false};
    std::atomic<int> bridgeFd_{-1};
    std::atomic<size_t> toolClients_{0};
    std::atomic<int64_t> stopAt_{0};
    int bridgePort_ = 0;
    std::string bridgeToken_;
    int64_t startedAt_ = 0;
};
} // namespace hdcagent
#endif
