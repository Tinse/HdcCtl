/* SPDX-License-Identifier: Apache-2.0. Native queue/JSON regression tests. */
#include "agent_state.h"
#include "agent_json.h"
#include <cassert>
#include <future>
#include <iostream>
#include <thread>

using namespace hdcagent;
static ToolRequest Request(const std::string& id, int lifetime = 30000)
{
    return {id, "hdcctl_mcp", "{\"name\":\"wait\",\"arguments\":{\"ms\":3000}}", EpochMs() + lifetime};
}
static void Running(AgentState& state)
{
    state.Start();
    assert(state.Ready(39001, "http://127.0.0.1:39001", "test-auth"));
}

int main()
{
    int checks = 0;
    AgentState state;
    std::string error;
    assert(!state.Submit(Request("before-start"), error)); ++checks;
    Running(state);
    assert(state.Submit(Request("normal"), error));
    assert(!state.Submit(Request("normal"), error)); ++checks;
    auto claim = state.Claim(0);
    assert(claim && claim->requestId == "normal" && state.Snapshot().claimedTools == 1); ++checks;
    assert(!state.IsCancelled("normal"));
    assert(state.Finish({"normal", true, "done", "", 0}));
    assert(state.Wait("normal").output == "done");
    assert(!state.Finish({"normal", true, "late", "", 0})); ++checks;

    assert(state.Submit(Request("queued-cancel"), error));
    assert(state.Cancel("queued-cancel"));
    assert(!state.Claim(0));
    assert(!state.Wait("queued-cancel").success); ++checks;
    assert(state.Submit(Request("claimed-cancel"), error));
    assert(state.Claim(0));
    assert(state.Cancel("claimed-cancel") && state.IsCancelled("claimed-cancel"));
    assert(state.Wait("claimed-cancel").exitCode == -1);
    assert(state.IsCancelled("claimed-cancel"));
    assert(!state.Finish({"claimed-cancel", true, "must drop", "", 0})); ++checks;

    assert(state.Submit(Request("expires", 25), error));
    assert(state.Claim(0));
    std::this_thread::sleep_for(std::chrono::milliseconds(40));
    assert(state.IsCancelled("expires"));
    assert(!state.Finish({"expires", true, "must drop", "", 0}));
    assert(state.Wait("expires").error == "deadline exceeded"); ++checks;

    assert(state.Submit(Request("large"), error));
    assert(state.Claim(0));
    assert(state.Finish({"large", true, std::string(AgentState::MAX_RESULT_BYTES + 1, 'x'), "", 0}));
    auto oversized = state.Wait("large");
    assert(!oversized.success && oversized.output.empty()); ++checks;
    auto far = Request("far"); far.deadlineMs += AgentState::MAX_DEADLINE_MS;
    assert(!state.Submit(far, error)); ++checks;

    auto waiting = std::async(std::launch::async, [&] { return state.Claim(1000); });
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    assert(state.Submit(Request("async"), error));
    assert(waiting.get()->requestId == "async");
    auto resultWaiting = std::async(std::launch::async, [&] { return state.Wait("async"); });
    assert(state.Cancel("async"));
    assert(!resultWaiting.get().success);
    state.Finish({"async", false, "", "cancelled", -1}); ++checks;

    assert(state.Submit(Request("shutdown"), error));
    assert(state.Claim(0));
    state.RequestStop();
    assert(state.IsCancelled("shutdown") && !state.Wait("shutdown").success);
    assert(!state.Submit(Request("after-stop"), error));
    assert(state.Snapshot().phase == "stopping");
    state.Exited(0);
    assert(state.Snapshot().restartRequired); ++checks;

    AgentState bounded;
    Running(bounded);
    for (size_t i = 0; i < AgentState::MAX_REQUESTS; ++i) assert(bounded.Submit(Request(std::to_string(i)), error));
    assert(!bounded.Submit(Request("overflow"), error)); ++checks;
    bounded.RequestStop();
    for (size_t i = 0; i < AgentState::MAX_REQUESTS; ++i) assert(!bounded.Wait(std::to_string(i)).success);
    assert(bounded.Snapshot().pendingTools == 0); ++checks;

    AgentState failed;
    failed.Start();
    failed.RequestStop();
    failed.Fail("node_version_unsupported", "Requires the pinned Node release", true);
    failed.Exited(0);
    const auto failure = failed.Snapshot();
    assert(failure.phase == "error" && failure.restartRequired && failure.stopRequested);
    assert(failure.errorCode == "node_version_unsupported" && failure.token.empty()); ++checks;
    assert(!failed.Ready(1234, "http://127.0.0.1:1234", "must not authenticate a failed engine")); ++checks;

    AgentState booting;
    booting.Start();
    assert(!booting.Submit(Request("early-ui"), error));
    auto bootLock = Request("boot-lock");
    bootLock.tool = "hdcctl_flock";
    assert(booting.Submit(bootLock, error));
    assert(booting.Claim(0)->tool == "hdcctl_flock");
    assert(booting.Finish({"boot-lock", true, "0", "", 0}));
    assert(booting.Wait("boot-lock").output == "0"); ++checks;

    AgentState cancellable;
    Running(cancellable);
    assert(cancellable.Submit(Request("cancel-running"), error));
    assert(cancellable.Claim(0)->requestId == "cancel-running");
    assert(cancellable.Submit(Request("cancel-queued"), error));
    auto keepLock = Request("preserve-lock"); keepLock.tool = "hdcctl_flock";
    auto keepActivity = Request("preserve-activity"); keepActivity.tool = "hdcctl_activity";
    assert(cancellable.Submit(keepLock, error) && cancellable.Submit(keepActivity, error));
    const auto generation = cancellable.CancelTasks();
    assert(generation == 1 && cancellable.IsCancelled("cancel-running"));
    assert(!cancellable.Wait("cancel-running").success && !cancellable.Wait("cancel-queued").success);
    assert(!cancellable.Finish({"cancel-running", true, "late", "", 0}));
    assert(!cancellable.IsCancelled("preserve-lock") && !cancellable.IsCancelled("preserve-activity"));
    assert(cancellable.Snapshot().phase == "running" && !cancellable.Snapshot().stopRequested); ++checks;
    assert(!cancellable.Submit(Request("before-ack"), error));
    assert(!cancellable.AcknowledgeCancellation(generation - 1));
    assert(cancellable.Claim(0)->requestId == "preserve-lock");
    assert(cancellable.Finish({"preserve-lock", true, "0", "", 0}));
    assert(cancellable.Wait("preserve-lock").success);
    assert(cancellable.Claim(0)->requestId == "preserve-activity");
    assert(cancellable.Finish({"preserve-activity", true, "done", "", 0}));
    assert(cancellable.Wait("preserve-activity").success); ++checks;
    assert(cancellable.CancelTasks() == generation + 1);
    assert(!cancellable.AcknowledgeCancellation(generation));
    assert(!cancellable.Submit(Request("stale-ack"), error));
    assert(cancellable.AcknowledgeCancellation(generation + 1));
    assert(cancellable.Snapshot().cancelAcknowledgedGeneration == generation + 1);
    assert(cancellable.Submit(Request("next-round"), error));
    assert(cancellable.Claim(0)->requestId == "next-round");
    assert(cancellable.Finish({"next-round", true, "engine survived", "", 0}));
    assert(cancellable.Wait("next-round").output == "engine survived"); ++checks;
    cancellable.Start();
    assert(cancellable.Snapshot().cancelGeneration == generation + 1);
    assert(cancellable.Snapshot().cancelAcknowledgedGeneration == generation + 1); ++checks;

    JsonObject json;
    assert(json.Parse("{\"requestId\":\"a\",\"args\":{\"text\":\"中文\\\"text\",\"nested\":[true,null,-2.3e2]},\"deadlineMs\":123}"));
    assert(json.Text("requestId") == "a" && json.Number("deadlineMs") == 123);
    assert(json.ObjectRaw("args").find("nested") != std::string::npos); ++checks;
    assert(json.Parse("{\"text\":\"\\uD83D\\uDE00\"}"));
    assert(json.Text("text") == "\xf0\x9f\x98\x80"); ++checks;
    for (const auto* bad : {"{\"a\":1,}", "{\"a\":01}", "{\"a\":1,\"a\":2}", "{\"a\":NaN}",
                           "{\"a\":1e999}", "{\"a\":\"\\uD800\"}", "[]", "{}junk", "{\"a\":[1,]}"}) {
        assert(!json.Parse(bad));
    } ++checks;
    assert(JsonQuote("line\n\"slash\\") == "\"line\\n\\\"slash\\\\\""); ++checks;
    std::cout << "PASS " << checks << " native state/parser checks\n";
}
