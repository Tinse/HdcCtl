#ifdef NDEBUG
#undef NDEBUG
#endif
#include "agent_host.h"
#include <arpa/inet.h>
#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cassert>
#include <csignal>
#include <cstdlib>
#include <fstream>
#include <future>
#include <iostream>
#include <thread>

using namespace hdcagent;
using namespace std::chrono_literals;
static int port;
static std::string credential;

template<class Predicate> static void Until(Predicate predicate)
{
    const auto end = std::chrono::steady_clock::now() + 5s;
    while (!predicate()) {
        assert(std::chrono::steady_clock::now() < end);
        std::this_thread::sleep_for(5ms);
    }
}

static int Connect()
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);
    timeval timeout{5, 0};
    assert(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(port);
    assert(connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0);
    return fd;
}

static void Send(int fd, const std::string& wire)
{
    size_t count = 0;
    while (count < wire.size()) {
        const auto sent = send(fd, wire.data() + count, wire.size() - count, MSG_NOSIGNAL);
        assert(sent > 0);
        count += static_cast<size_t>(sent);
    }
}

static std::string Exchange(const std::string& wire)
{
    const int fd = Connect();
    Send(fd, wire);
    std::string result;
    char data[4096];
    for (;;) {
        const auto count = recv(fd, data, sizeof(data), 0);
        assert(count >= 0);
        if (!count) break;
        result.append(data, static_cast<size_t>(count));
    }
    close(fd);
    return result;
}

static std::string Wire(const std::string& method, const std::string& route,
    const std::string& body = "", const std::string& extra = "", bool auth = true)
{
    return method + " " + route + " HTTP/1.1\r\nHost: 127.0.0.1\r\n" +
        (auth ? "Authorization: Bearer " + credential + "\r\n" : "") + extra +
        "Content-Length: " + std::to_string(body.size()) + "\r\n\r\n" + body;
}

static bool Status(const std::string& reply, int code)
{
    return reply.rfind("HTTP/1.1 " + std::to_string(code) + " ", 0) == 0;
}

static std::string Tool(const std::string& id, const std::string& tool = "hdcctl_mcp", int delay = 5000)
{
    return Wire("POST", "/v1/tool/execute", "{\"requestId\":\"" + id +
        "\",\"tool\":\"" + tool + "\",\"args\":{},\"deadlineMs\":" +
        std::to_string(EpochMs() + delay) + "}");
}

int main()
{
    std::signal(SIGPIPE, SIG_DFL); // Actual bridge must protect its own writes.
    char temporary[] = "/tmp/hdcagent-http-XXXXXX";
    const char* directory = mkdtemp(temporary);
    assert(directory);
    const std::string root(directory);
    assert(mkdir((root + "/bridge").c_str(), 0700) == 0);
    std::ofstream(root + "/bridge/hdcctl-host.mjs") << "// never executed by test fixture\n";
    auto& host = AgentHost::Instance();
    HostOptions options;
    options.runtimeRoot = root;
    options.workspaceRoot = root;
    std::string error;
    assert(host.Start(options, error));
    void* embedding = nullptr;
    Until([&] { embedding = dlopen("libhdcnode_embed.so", RTLD_NOW | RTLD_NOLOAD); return embedding != nullptr; });
    auto entered = reinterpret_cast<bool (*)()>(dlsym(embedding, "hdcagent_test_embed_entered"));
    auto release = reinterpret_cast<void (*)()>(dlsym(embedding, "hdcagent_test_embed_release"));
    assert(entered && release);
    Until([&] { return entered(); });
    port = host.State().Snapshot().bridgePort;
    const char* token = std::getenv("HDCCTL_TOOL_BRIDGE_TOKEN");
    assert(port > 0 && token);
    credential = token;
    assert(credential.size() == 64);

    assert(Status(Exchange(Wire("GET", "/v1/control", "", "", false)), 401));
    assert(Status(Exchange(Wire("GET", "/v1/control", "", "Authorization: Bearer wrong\r\n", false)), 401));
    assert(Status(Exchange(Wire("GET", "/v1/control", "", "Authorization: duplicate\r\n")), 400));
    assert(Status(Exchange(Wire("POST", "/v1/tool/execute", "{}", "Transfer-Encoding: chunked\r\n")), 400));
    assert(Status(Exchange(Wire("POST", "/missing", "{}")), 404));
    assert(Status(Exchange(Wire("POST", "/v1/host/ready", "{\"port\":1,\"baseUrl\":\"http://0.0.0.0:1\",\"token\":\"fixture\"}")), 400));
    assert(Status(Exchange(Tool("before-ready")), 429));
    assert(Status(Exchange(Wire("POST", "/v1/host/ready", "{\"port\":12345,\"baseUrl\":\"http://127.0.0.1:12345\",\"token\":\"fixture-web-credential\"}")), 200));

    auto request = std::async(std::launch::async, [] { return Exchange(Tool("success")); });
    auto claimed = host.State().Claim(1000);
    assert(claimed && claimed->requestId == "success");
    assert(host.State().Finish({"success", true, "actual host response", "", 0}));
    auto reply = request.get();
    assert(Status(reply, 200) && reply.find("actual host response") != std::string::npos);

    request = std::async(std::launch::async, [] { return Exchange(Tool("cancel-claimed")); });
    claimed = host.State().Claim(1000);
    assert(claimed && claimed->requestId == "cancel-claimed");
    assert(Status(Exchange(Wire("POST", "/v1/tool/cancel", "{\"requestId\":\"cancel-claimed\"}")), 200));
    reply = request.get();
    assert(Status(reply, 200) && reply.find("\"ok\":false") != std::string::npos);
    assert(!host.State().Finish({"cancel-claimed", true, "late", "", 0}));

    std::vector<std::future<std::string>> waiting;
    for (int i = 0; i < 12; ++i) waiting.push_back(std::async(std::launch::async, [i] {
        return Exchange(Tool("saturation-" + std::to_string(i)));
    }));
    Until([&] { return host.State().Snapshot().pendingTools == 12; });
    assert(Status(Exchange(Tool("overflow")), 429));
    assert(Status(Exchange(Wire("GET", "/v1/control")), 200));
    const auto generation = host.State().CancelTasks();
    for (auto& pending : waiting) {
        reply = pending.get();
        assert(Status(reply, 200) && reply.find("\"ok\":false") != std::string::npos);
    }
    assert(Status(Exchange(Tool("gated")), 429));
    assert(Status(Exchange(Wire("POST", "/v1/control/cancel-ack", "{\"cancelGeneration\":0}")), 409));
    assert(Status(Exchange(Wire("POST", "/v1/control/cancel-ack", "{\"cancelGeneration\":" + std::to_string(generation) + "}")), 200));

    // Close the real socket while the tool is in flight. A late response must
    // not terminate the process under its default SIGPIPE disposition.
    const int disconnected = Connect();
    Send(disconnected, Tool("disconnected"));
    claimed = host.State().Claim(1000);
    assert(claimed && claimed->requestId == "disconnected");
    linger reset{1, 0};
    assert(setsockopt(disconnected, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) == 0);
    close(disconnected);
    assert(host.State().Finish({"disconnected", true, std::string(64000, 'x'), "", 0}));
    assert(Status(Exchange(Wire("GET", "/v1/control")), 200));
    reply = Exchange(Tool("deadline", "hdcctl_mcp", 30));
    assert(Status(reply, 200) && reply.find("\"ok\":false") != std::string::npos);

    request = std::async(std::launch::async, [] { return Exchange(Tool("during-stop")); });
    claimed = host.State().Claim(1000);
    assert(claimed && claimed->requestId == "during-stop");
    const auto before = std::chrono::steady_clock::now();
    host.RequestStop();
    assert(std::chrono::steady_clock::now() - before < 100ms);
    assert(Status(request.get(), 200));
    reply = Exchange(Wire("GET", "/v1/control"));
    assert(Status(reply, 200) && reply.find("\"stopRequested\":true") != std::string::npos);
    release();
    Until([&] { return host.State().Snapshot().phase == "exited"; });
    assert(!host.Start(options, error));
    std::this_thread::sleep_for(120ms); // Allow detached accept/watch threads to finish.
    unlink((root + "/bridge/hdcctl-host.mjs").c_str());
    rmdir((root + "/bridge").c_str());
    rmdir(root.c_str());
    std::cout << "Real native HTTP authentication/queue/cancel/reserved-control/disconnect/stop passed; Node execution is a fixture\n";
}
