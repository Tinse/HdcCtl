/*
 * SPDX-License-Identifier: Apache-2.0
 * Inspired by shuwei-ai/swai dsh_state.h at
 * cf77620bb6912bea1041b2d3b1082121ff2431d3.
 * Copyright 2026 枢维智能科技 (Shuwei Intelligence Technology)
 * HdcCtl rewrite: bounded queue, deadlines, claimed-request cancellation,
 * late-result rejection and nonblocking engine shutdown states.
 * See THIRD_PARTY_NOTICES.md and licenses/swai-Apache-2.0.txt.
 */
#ifndef HDCCTL_AGENT_STATE_H
#define HDCCTL_AGENT_STATE_H

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <optional>
#include <string>

namespace hdcagent {

inline int64_t EpochMs()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}

struct ToolRequest {
    std::string requestId;
    std::string tool;
    std::string argsJson;
    int64_t deadlineMs = 0;
};

struct ToolResponse {
    std::string requestId;
    bool success = false;
    std::string output;
    std::string error;
    int exitCode = 0;
};

struct HostSnapshot {
    std::string phase = "idle";
    int port = 0;
    int bridgePort = 0;
    std::string baseUrl;
    std::string token; // Internal ArkWeb authentication only; never log.
    int exitCode = 0;
    std::string errorCode;
    std::string errorMessage;
    size_t pendingTools = 0;
    size_t claimedTools = 0;
    bool stopRequested = false;
    bool restartRequired = false;
    int64_t cancelGeneration = 0;
    int64_t cancelAcknowledgedGeneration = 0;
};

class AgentState {
public:
    static constexpr size_t MAX_REQUESTS = 64;
    static constexpr size_t MAX_ARGS_BYTES = 256 * 1024;
    static constexpr size_t MAX_RESULT_BYTES = 256 * 1024;
    static constexpr int64_t MAX_DEADLINE_MS = 300000;

    void Start()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        snapshot_ = HostSnapshot{};
        snapshot_.phase = "starting";
        requests_.clear();
        pending_.clear();
        changed_.notify_all();
    }

    void SetBridgePort(int port)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        snapshot_.bridgePort = port;
    }

    bool Ready(int port, const std::string& url, const std::string& token)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (snapshot_.phase != "starting" || snapshot_.stopRequested) return false;
        snapshot_.phase = "running";
        snapshot_.port = port;
        snapshot_.baseUrl = url;
        snapshot_.token = token;
        changed_.notify_all();
        return true;
    }

    void Fail(const std::string& code, const std::string& message, bool restart = false)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        snapshot_.phase = restart ? "restart_required" : "error";
        snapshot_.errorCode = code;
        snapshot_.errorMessage = message;
        snapshot_.restartRequired = restart;
        CancelAllLocked("engine unavailable");
        changed_.notify_all();
    }

    void RequestStop()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        snapshot_.stopRequested = true;
        if (snapshot_.phase == "running" || snapshot_.phase == "starting") snapshot_.phase = "stopping";
        CancelAllLocked("engine stopping");
        changed_.notify_all();
    }

    int64_t CancelTasks()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ++cancelGeneration_;
        for (auto& item : requests_) {
            if (!item.second.done && !Administrative(item.second.request.tool)) {
                CancelLocked(item.second, "task cancelled by user");
            }
        }
        changed_.notify_all();
        return cancelGeneration_;
    }

    bool AcknowledgeCancellation(int64_t generation)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (generation != cancelGeneration_) return false;
        cancelAcknowledgedGeneration_ = generation;
        changed_.notify_all();
        return true;
    }

    void Exited(int code)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        snapshot_.phase = snapshot_.errorCode.empty() ? "exited" : "error";
        snapshot_.exitCode = code;
        snapshot_.restartRequired = true; // node::Start is not re-entered in the same app process.
        snapshot_.token.clear();
        CancelAllLocked("engine exited");
        changed_.notify_all();
    }

    HostSnapshot Snapshot()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        PurgeLocked();
        auto result = snapshot_;
        result.cancelGeneration = cancelGeneration_;
        result.cancelAcknowledgedGeneration = cancelAcknowledgedGeneration_;
        for (const auto& item : requests_) {
            if (!item.second.done) {
                if (item.second.claimed) ++result.claimedTools;
                else ++result.pendingTools;
            }
        }
        return result;
    }

    bool Submit(const ToolRequest& request, std::string& error)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        PurgeLocked();
        // DSH needs locks/lifecycle while booting. Business tools require ready
        // and acknowledgement that Node cancelled its active agents/inboxes.
        const bool administrative = Administrative(request.tool);
        const bool startupAdmin = snapshot_.phase == "starting" && administrative;
        if ((snapshot_.phase != "running" && !startupAdmin) || snapshot_.stopRequested) {
            error = "engine is not running";
            return false;
        }
        if (!administrative && cancelGeneration_ != cancelAcknowledgedGeneration_) {
            error = "task cancellation is awaiting acknowledgement";
            return false;
        }
        const int64_t now = EpochMs();
        if (request.requestId.empty() || request.requestId.size() > 128 || request.tool.empty() ||
            request.tool.size() > 128 || request.argsJson.size() > MAX_ARGS_BYTES ||
            request.deadlineMs <= now || request.deadlineMs - now > MAX_DEADLINE_MS) {
            error = "invalid request id, tool, payload size or deadline";
            return false;
        }
        if (requests_.count(request.requestId)) {
            error = "duplicate request id";
            return false;
        }
        if (requests_.size() >= MAX_REQUESTS) {
            error = "tool queue is full";
            return false;
        }
        Entry entry;
        entry.request = request;
        requests_.emplace(request.requestId, std::move(entry));
        pending_.push_back(request.requestId);
        changed_.notify_all();
        return true;
    }

    std::optional<ToolRequest> Claim(int waitMs)
    {
        std::unique_lock<std::mutex> lock(mutex_);
        if (pending_.empty() && (snapshot_.phase == "running" || snapshot_.phase == "starting")) {
            changed_.wait_for(lock, std::chrono::milliseconds(std::clamp(waitMs, 0, 1000)), [&] {
                return !pending_.empty() || (snapshot_.phase != "running" && snapshot_.phase != "starting");
            });
        }
        while (!pending_.empty()) {
            const auto id = pending_.front();
            pending_.pop_front();
            auto found = requests_.find(id);
            if (found == requests_.end()) continue;
            ExpireLocked(found->second);
            if (found->second.done || (snapshot_.phase != "running" && snapshot_.phase != "starting")) continue;
            found->second.claimed = true;
            return found->second.request;
        }
        return std::nullopt;
    }

    bool Cancel(const std::string& id)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto found = requests_.find(id);
        if (found == requests_.end()) return false;
        if (!found->second.done) CancelLocked(found->second, "cancelled");
        return found->second.cancelled;
    }

    bool IsCancelled(const std::string& id)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto found = requests_.find(id);
        if (found == requests_.end()) return true; // Unknown/stale work must not continue.
        ExpireLocked(found->second);
        return found->second.cancelled || snapshot_.stopRequested;
    }

    bool Finish(const ToolResponse& response)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto found = requests_.find(response.requestId);
        if (found == requests_.end() || !found->second.claimed) return false;
        Entry& entry = found->second;
        ExpireLocked(entry);
        entry.claimed = false;
        if (entry.done) {
            if (entry.delivered) requests_.erase(found);
            return false; // A cancelled/expired request can never accept a late success.
        }
        entry.response = response;
        if (response.output.size() + response.error.size() > MAX_RESULT_BYTES) {
            entry.response.success = false;
            entry.response.output.clear();
            entry.response.error = "result exceeds inline limit; use a result file envelope";
            entry.response.exitCode = 1;
        }
        entry.done = true;
        entry.finishedAt = EpochMs();
        changed_.notify_all();
        return true;
    }

    ToolResponse Wait(const std::string& id)
    {
        std::unique_lock<std::mutex> lock(mutex_);
        for (;;) {
            auto found = requests_.find(id);
            if (found == requests_.end()) return {id, false, "", "unknown request", 1};
            Entry& entry = found->second;
            ExpireLocked(entry);
            if (entry.done) {
                auto result = entry.response;
                entry.delivered = true;
                if (!entry.claimed) requests_.erase(found);
                return result;
            }
            const auto remaining = std::max<int64_t>(1, entry.request.deadlineMs - EpochMs());
            changed_.wait_for(lock, std::chrono::milliseconds(std::min<int64_t>(remaining, 500)));
        }
    }

private:
    static bool Administrative(const std::string& tool)
    {
        return tool == "hdcctl_flock" || tool == "hdcctl_activity";
    }
    struct Entry {
        ToolRequest request;
        ToolResponse response;
        bool claimed = false;
        bool cancelled = false;
        bool done = false;
        bool delivered = false;
        int64_t finishedAt = 0;
    };

    void CancelLocked(Entry& entry, const std::string& reason)
    {
        pending_.erase(std::remove(pending_.begin(), pending_.end(), entry.request.requestId), pending_.end());
        entry.cancelled = true;
        entry.done = true;
        entry.finishedAt = EpochMs();
        entry.response = {entry.request.requestId, false, "", reason, -1};
        changed_.notify_all();
    }

    void ExpireLocked(Entry& entry)
    {
        if (!entry.done && entry.request.deadlineMs <= EpochMs()) CancelLocked(entry, "deadline exceeded");
    }

    void CancelAllLocked(const std::string& reason)
    {
        for (auto& item : requests_) if (!item.second.done) CancelLocked(item.second, reason);
        pending_.clear();
    }

    void PurgeLocked()
    {
        const int64_t now = EpochMs();
        for (auto it = requests_.begin(); it != requests_.end();) {
            ExpireLocked(it->second);
            // Keep cancellation visible to claimed tools; cap even abandoned tombstones.
            if (it->second.done && now - it->second.finishedAt > MAX_DEADLINE_MS) it = requests_.erase(it);
            else ++it;
        }
    }

    std::mutex mutex_;
    std::condition_variable changed_;
    HostSnapshot snapshot_;
    int64_t cancelGeneration_ = 0;
    int64_t cancelAcknowledgedGeneration_ = 0;
    std::map<std::string, Entry> requests_;
    std::deque<std::string> pending_;
};

} // namespace hdcagent
#endif
