/*
 * SPDX-License-Identifier: Apache-2.0
 * Referenced swai dsh_host.cpp, cf77620bb6912bea1041b2d3b1082121ff2431d3.
 * Copyright 2026 枢维智能科技 (Shuwei Intelligence Technology)
 * HdcCtl rewrite: authenticated random loopback bridge, bounded HTTP/queue,
 * no TLS/auth bypass; isolated embedding shim avoids Node CLI process setup;
 * cooperative shutdown without joining Node on the ArkUI thread.
 */
#include "agent_host.h"
#include "agent_json.h"

#include <arpa/inet.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <cerrno>
#include <cctype>
#include <cstring>
#include <limits>
#include <sstream>
#include <thread>

namespace hdcagent {
namespace {
constexpr size_t MAX_HEADER = 16384;
constexpr size_t MAX_BODY = 512 * 1024;
constexpr size_t MAX_CLIENTS = 16;
constexpr size_t MAX_TOOL_CLIENTS = 12; // Keep connections for cancel/control/ready/error.

bool Directory(const std::string& path)
{
    struct stat status{};
    return !path.empty() && path[0] == '/' && path.find('\0') == std::string::npos &&
        stat(path.c_str(), &status) == 0 && S_ISDIR(status.st_mode);
}

bool RandomToken(std::string& token)
{
    unsigned char bytes[32];
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    size_t offset = 0;
    while (offset < sizeof(bytes)) {
        const auto count = read(fd, bytes + offset, sizeof(bytes) - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { close(fd); return false; }
        offset += static_cast<size_t>(count);
    }
    close(fd);
    static const char* hex = "0123456789abcdef";
    token.clear();
    for (auto byte : bytes) { token += hex[byte >> 4]; token += hex[byte & 15]; }
    return true;
}

bool SecureEqual(const std::string& left, const std::string& right)
{
    if (left.size() != right.size()) return false;
    unsigned difference = 0;
    for (size_t i = 0; i < left.size(); ++i) difference |= static_cast<unsigned char>(left[i] ^ right[i]);
    return difference == 0;
}

std::string Trim(const std::string& text)
{
    const auto first = text.find_first_not_of(" \t");
    if (first == std::string::npos) return "";
    return text.substr(first, text.find_last_not_of(" \t") - first + 1);
}

std::string RedactSecret(std::string text, const std::string& secret)
{
    if (secret.empty()) return text;
    size_t at = 0;
    while ((at = text.find(secret, at)) != std::string::npos) {
        text.replace(at, secret.size(), "[redacted]");
        at += 10;
    }
    return text;
}

void Reply(int fd, int status, const std::string& body)
{
    const std::string wire = "HTTP/1.1 " + std::to_string(status) + " " + (status == 200 ? "OK" : "Error") +
        "\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: " +
        std::to_string(body.size()) + "\r\n\r\n" + body;
    size_t sent = 0;
    while (sent < wire.size()) {
#ifdef MSG_NOSIGNAL
        const auto count = send(fd, wire.data() + sent, wire.size() - sent, MSG_NOSIGNAL);
#else
        const auto count = send(fd, wire.data() + sent, wire.size() - sent, 0);
#endif
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return;
        sent += static_cast<size_t>(count);
    }
}

void ErrorReply(int fd, int status, const std::string& error)
{
    Reply(fd, status, "{\"ok\":false,\"error\":" + JsonQuote(error) + "}");
}

bool Identifier(const std::string& value)
{
    if (value.empty() || value.size() > 128) return false;
    for (unsigned char c : value) {
        if (!std::isalnum(c) && c != '_' && c != '-' && c != '.' && c != ':') return false;
    }
    return true;
}

bool ValidEnv(const std::string& key, const std::string& value)
{
    if (key.empty() || key.size() > 128 || value.size() > 65536 || value.find('\0') != std::string::npos) return false;
    if (key == "HOME" || key == "PATH" || key == "TMPDIR" || key == "NODE_OPTIONS" ||
        key == "NODE_TLS_REJECT_UNAUTHORIZED" || key.rfind("LD_", 0) == 0) return false;
    for (unsigned char c : key) if (!std::isalnum(c) && c != '_') return false;
    return true;
}
} // namespace

AgentHost& AgentHost::Instance()
{
    // Process-owned lifetime: a Node event loop may outlive Ability destruction.
    // Never run a blocking std::thread destructor on ArkUI/application teardown.
    static AgentHost* instance = new AgentHost();
    return *instance;
}

bool AgentHost::Start(const HostOptions& options, std::string& error)
{
    std::lock_guard<std::mutex> lock(startMutex_);
#if !defined(__aarch64__) && !defined(HDCAGENT_TEST_HOST_ABI)
    error = "Embedded Node is not supplied for this ABI; arm64 device required";
    state_.Fail("unsupported_runtime_abi", error);
    return false;
#endif
    if (attempted_.load()) {
        error = active_.load() ? "Agent runtime already started or stopping" : "Restart the app before starting a new embedded Node instance";
        return false;
    }
    if (!Directory(options.runtimeRoot) || !Directory(options.workspaceRoot)) {
        error = "runtimeRoot and workspaceRoot must be existing absolute directories";
        state_.Fail("invalid_runtime_paths", error);
        return false;
    }
    const auto entry = options.runtimeRoot + "/bridge/hdcctl-host.mjs";
    if (access(entry.c_str(), R_OK) != 0) {
        error = "Agent runtime bootstrap is missing";
        state_.Fail("runtime_not_installed", error);
        return false;
    }
    if (options.extraArgs.size() > 32 || options.env.size() > 64) { error = "too many runtime options"; return false; }
    for (const auto& item : options.env) {
        if (!ValidEnv(item.first, item.second)) { error = "unsupported environment override"; return false; }
    }
    for (const auto& arg : options.extraArgs) {
        if (arg.size() > 4096 || arg.find('\0') != std::string::npos || arg == "--host" || arg == "--port" ||
            arg.rfind("--host=", 0) == 0 || arg.rfind("--port=", 0) == 0) {
            error = "invalid runtime argument or network binding override";
            return false;
        }
    }
    if (!options.customNodePath.empty() && (options.customNodePath[0] != '/' || options.customNodePath.find('\0') != std::string::npos)) {
        error = "customNodePath must be absolute";
        return false;
    }
    state_.Start();
    startedAt_ = EpochMs();
    stopAt_.store(0);
    active_.store(true);
    attempted_.store(true);
    try {
        std::thread([this, options] {
            try { Run(options); }
            catch (...) {
                state_.RequestStop();
                state_.Fail("runtime_host_exception", "Runtime host initialization failed", true);
                CloseBridge();
                active_.store(false);
            }
        }).detach();
        std::thread([this] { Watch(); }).detach();
    } catch (...) {
        state_.RequestStop();
        state_.Fail("runtime_thread_failed", "Unable to create runtime thread", true);
        active_.store(false);
        error = "Unable to create runtime thread";
        return false;
    }
    return true;
}

void AgentHost::RequestStop()
{
    state_.RequestStop();
    int64_t expected = 0;
    stopAt_.compare_exchange_strong(expected, EpochMs());
    // Node's bootstrap polls /v1/control and disposes the real Cordis application.
    // Never process.exit()/kill()/join() here: Node shares the application's process.
}

void AgentHost::Watch()
{
    while (active_.load()) {
        const auto snapshot = state_.Snapshot();
        const int64_t now = EpochMs();
        if (snapshot.phase == "starting" && now - startedAt_ > 60000) {
            state_.RequestStop();
            state_.Fail("runtime_start_timeout", "Runtime did not become ready; restart the app", true);
        }
        const int64_t stopped = stopAt_.load();
        if (snapshot.phase == "stopping" && stopped > 0 && now - stopped > 15000) {
            state_.Fail("runtime_stop_timeout", "Runtime shutdown is incomplete; restart the app", true);
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
}

void AgentHost::Run(HostOptions options)
{
    auto fail = [this](const std::string& code, const std::string& message) {
        state_.Fail(code, message, true);
        CloseBridge();
        active_.store(false);
    };
    void* node = dlopen("libnode.so", RTLD_LAZY | RTLD_LOCAL);
    if (!node && !options.customNodePath.empty()) node = dlopen(options.customNodePath.c_str(), RTLD_LAZY | RTLD_LOCAL);
    if (!node) {
        const char* detail = dlerror();
        fail("node_library_unavailable", detail ? detail : "Cannot load libnode.so");
        return;
    }
    // Node and this shim use matching LLVM19 headers/libc++. Ark NAPI only
    // crosses a C ABI, never Node/V8 C++ types compiled by the DevEco toolchain.
    void* embedding = dlopen("libhdcnode_embed.so", RTLD_NOW | RTLD_LOCAL);
    if (!embedding) { fail("node_embed_unavailable", "Matching Node embedding shim is missing or cannot link"); return; }
    using NodeEmbedStart = int (*)(int, const char* const*, char*, size_t);
    using NodeEmbedVersion = const char* (*)();
    auto start = reinterpret_cast<NodeEmbedStart>(dlsym(embedding, "hdcctl_node_embed_start"));
    auto version = reinterpret_cast<NodeEmbedVersion>(dlsym(embedding, "hdcctl_node_embed_version"));
    if (!start || !version || std::strcmp(version(), "v26.13.1") != 0) {
        fail("node_embed_mismatch", "Node embedding shim version or ABI does not match"); return;
    }

    std::string error;
    if (!RandomToken(bridgeToken_) || !OpenBridge(error)) {
        fail("bridge_start_failed", error.empty() ? "Secure random source unavailable" : error);
        return;
    }
    for (const auto& item : options.env) {
        if (setenv(item.first.c_str(), item.second.c_str(), 1) != 0) { fail("runtime_env_failed", "Cannot configure runtime environment"); return; }
    }
    const std::string port = std::to_string(bridgePort_);
    const std::string parent = options.workspaceRoot.substr(0, options.workspaceRoot.find_last_of('/'));
    const auto agentRoot = options.env.find("HDCCTL_AGENT_ROOT");
    const std::map<std::string, std::string> runtimeEnv{
        {"HDCCTL_TOOL_BRIDGE_PORT", port}, {"HDCCTL_TOOL_BRIDGE_TOKEN", bridgeToken_},
        {"HDCCTL_RUNTIME_ROOT", options.runtimeRoot}, {"HDCCTL_WORKSPACE_ROOT", options.workspaceRoot},
        {"HDCCTL_AGENT_ROOT", agentRoot == options.env.end() ? parent : agentRoot->second}
    };
    for (const auto& item : runtimeEnv) {
        if (setenv(item.first.c_str(), item.second.c_str(), 1) != 0) { fail("runtime_env_failed", "Cannot configure private runtime environment"); return; }
    }
    if (state_.Snapshot().stopRequested) { fail("runtime_start_cancelled", "Runtime start was cancelled"); return; }
    std::vector<std::string> args{"node", "--jitless", "--expose-internals", options.runtimeRoot + "/bridge/hdcctl-host.mjs"};
    args.insert(args.end(), options.extraArgs.begin(), options.extraArgs.end());
    std::vector<const char*> argv;
    for (const auto& arg : args) argv.push_back(arg.c_str());
    argv.push_back(nullptr);
    char embedError[512]{};
    nodeInvoked_.store(true);
    const int code = start(static_cast<int>(args.size()), argv.data(), embedError, sizeof(embedError));
    if (embedError[0] != '\0') state_.Fail("node_embed_failed", embedError, true);
    state_.Exited(code);
    CloseBridge();
    active_.store(false);
    // Deliberately do not dlclose Node or invoke it twice in this application process.
}

bool AgentHost::OpenBridge(std::string& error)
{
    const int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) { error = "Cannot create loopback bridge socket"; return false; }
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    if (bind(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0 || listen(fd, 16) != 0) {
        close(fd); error = "Cannot bind loopback bridge"; return false;
    }
    socklen_t length = sizeof(address);
    if (getsockname(fd, reinterpret_cast<sockaddr*>(&address), &length) != 0) {
        close(fd); error = "Cannot inspect loopback bridge port"; return false;
    }
    // The accept thread owns its duplicate until it exits. Closing the control
    // descriptor cannot make poll/accept accidentally use a recycled app FD.
    const int server = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (server < 0) { close(fd); error = "Cannot retain bridge listener"; return false; }
    bridgePort_ = ntohs(address.sin_port);
    bridgeFd_.store(fd);
    bridgeRunning_.store(true);
    state_.SetBridgePort(bridgePort_);
    try { std::thread([this, server] { AcceptLoop(server); }).detach(); }
    catch (...) { close(server); CloseBridge(); throw; }
    return true;
}

void AgentHost::CloseBridge()
{
    bridgeRunning_.store(false);
    const int fd = bridgeFd_.exchange(-1);
    if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); }
    std::lock_guard<std::mutex> lock(socketsMutex_);
    for (int client : clients_) shutdown(client, SHUT_RDWR);
}

void AgentHost::AcceptLoop(int server)
{
    while (bridgeRunning_.load()) {
        pollfd descriptor{server, POLLIN, 0};
        if (poll(&descriptor, 1, 200) <= 0 || !(descriptor.revents & POLLIN)) continue;
        const int client = accept(server, nullptr, nullptr);
        if (client < 0) continue;
        fcntl(client, F_SETFD, FD_CLOEXEC);
        timeval timeout{5, 0};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        {
            std::lock_guard<std::mutex> lock(socketsMutex_);
            if (!bridgeRunning_.load() || clients_.size() >= MAX_CLIENTS) { close(client); continue; }
            clients_.insert(client);
        }
        try {
            std::thread([this, client] {
                try { HandleClient(client); } catch (...) { ErrorReply(client, 500, "bridge request failed"); }
                { std::lock_guard<std::mutex> lock(socketsMutex_); clients_.erase(client); }
                close(client);
            }).detach();
        } catch (...) {
            std::lock_guard<std::mutex> lock(socketsMutex_);
            clients_.erase(client);
            close(client);
        }
    }
    close(server);
}

void AgentHost::HandleClient(int fd)
{
    std::string incoming;
    char buffer[4096];
    size_t end = std::string::npos;
    while ((end = incoming.find("\r\n\r\n")) == std::string::npos) {
        const auto count = recv(fd, buffer, sizeof(buffer), 0);
        if (count <= 0) return;
        incoming.append(buffer, static_cast<size_t>(count));
        if (incoming.size() > MAX_HEADER && incoming.find("\r\n\r\n") == std::string::npos) {
            ErrorReply(fd, 413, "headers too large"); return;
        }
    }
    if (end > MAX_HEADER) { ErrorReply(fd, 413, "headers too large"); return; }
    std::istringstream head(incoming.substr(0, end));
    std::string method, path, version, line;
    if (!std::getline(head, line)) return;
    std::istringstream first(line);
    first >> method >> path >> version;
    if (version != "HTTP/1.1" && version != "HTTP/1.0") { ErrorReply(fd, 400, "invalid HTTP version"); return; }
    std::map<std::string, std::string> headers;
    while (std::getline(head, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const auto colon = line.find(':');
        if (colon == std::string::npos) { ErrorReply(fd, 400, "invalid header"); return; }
        std::string key = line.substr(0, colon);
        for (auto& c : key) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (!headers.emplace(key, Trim(line.substr(colon + 1))).second) { ErrorReply(fd, 400, "duplicate header"); return; }
    }
    const auto authorization = headers.find("authorization");
    if (authorization == headers.end() || !SecureEqual(authorization->second, "Bearer " + bridgeToken_)) {
        ErrorReply(fd, 401, "unauthorized"); return;
    }
    if (headers.count("transfer-encoding")) { ErrorReply(fd, 400, "chunked requests are unsupported"); return; }
    if (method == "GET" && path == "/v1/control") {
        const auto snapshot = state_.Snapshot();
        Reply(fd, 200, std::string("{\"ok\":true,\"stopRequested\":") + (snapshot.stopRequested ? "true" : "false") +
            ",\"phase\":" + JsonQuote(snapshot.phase) +
            ",\"cancelGeneration\":" + std::to_string(snapshot.cancelGeneration) +
            ",\"cancelAcknowledgedGeneration\":" + std::to_string(snapshot.cancelAcknowledgedGeneration) + "}");
        return;
    }
    if (method != "POST") { ErrorReply(fd, 405, "method not allowed"); return; }
    if (path != "/v1/tool/execute" && path != "/v1/tool/cancel" && path != "/v1/host/ready" &&
        path != "/v1/host/error" && path != "/v1/control/cancel-ack") {
        ErrorReply(fd, 404, "unknown bridge route"); return;
    }
    const auto length = headers.find("content-length");
    if (length == headers.end() || length->second.empty() || length->second.size() > 9 ||
        length->second.find_first_not_of("0123456789") != std::string::npos) {
        ErrorReply(fd, 400, "invalid content length"); return;
    }
    const size_t bodyLength = static_cast<size_t>(std::strtoul(length->second.c_str(), nullptr, 10));
    if (bodyLength > MAX_BODY) { ErrorReply(fd, 413, "request body too large"); return; }
    const size_t start = end + 4;
    while (incoming.size() - start < bodyLength) {
        const auto count = recv(fd, buffer, std::min(sizeof(buffer), bodyLength - (incoming.size() - start)), 0);
        if (count <= 0) return;
        incoming.append(buffer, static_cast<size_t>(count));
    }
    JsonObject json;
    const auto body = incoming.substr(start, bodyLength);
    if (!json.Parse(body)) { ErrorReply(fd, 400, "invalid JSON object"); return; }
    if (path == "/v1/control/cancel-ack") {
        const double generation = json.Number("cancelGeneration", -1);
        if (!std::isfinite(generation) || generation < 0 || generation > 9007199254740991.0 ||
            std::floor(generation) != generation) {
            ErrorReply(fd, 400, "invalid cancellation generation"); return;
        }
        const bool acknowledged = state_.AcknowledgeCancellation(static_cast<int64_t>(generation));
        Reply(fd, acknowledged ? 200 : 409, acknowledged ? "{\"ok\":true}" : "{\"ok\":false,\"error\":\"stale cancellation generation\"}");
        return;
    }
    if (path == "/v1/host/error") {
        const auto code = json.Text("code");
        auto message = json.Text("message");
        if (!Identifier(code) || message.empty()) { ErrorReply(fd, 400, "invalid runtime error payload"); return; }
        message = RedactSecret(RedactSecret(message, bridgeToken_), state_.Snapshot().token);
        for (size_t offset = 0; (offset = message.find("token=", offset)) != std::string::npos;) {
            const auto endToken = message.find_first_of("& \r\n\"'", offset + 6);
            message.replace(offset + 6, (endToken == std::string::npos ? message.size() : endToken) - offset - 6, "[redacted]");
            offset += 16;
        }
        state_.RequestStop();
        state_.Fail(code, message.substr(0, 2048), true);
        Reply(fd, 200, "{\"ok\":true}");
        return;
    }
    if (path == "/v1/host/ready") {
        const double value = json.Number("port");
        const auto url = json.Text("baseUrl");
        const auto token = json.Text("token");
        if (value < 1 || value > 65535 || std::floor(value) != value || token.empty() || token.size() > 4096 ||
            token.find_first_of("\r\n\0", 0, 3) != std::string::npos ||
            (url != "http://127.0.0.1:" + std::to_string(static_cast<int>(value)))) {
            ErrorReply(fd, 400, "invalid runtime ready payload"); return;
        }
        const bool ready = state_.Ready(static_cast<int>(value), url, token);
        Reply(fd, ready ? 200 : 409, ready ? "{\"ok\":true}" : "{\"ok\":false,\"error\":\"runtime is not starting\"}");
        return;
    }
    const auto id = json.Text("requestId");
    if (!Identifier(id)) { ErrorReply(fd, 400, "invalid request id"); return; }
    if (path == "/v1/tool/cancel") {
        const bool cancelled = state_.Cancel(id);
        Reply(fd, 200, std::string("{\"ok\":true,\"cancelled\":") + (cancelled ? "true}" : "false}"));
        return;
    }
    const double deadline = json.Number("deadlineMs");
    const auto tool = json.Text("tool");
    const auto arguments = json.ObjectRaw("args");
    if (!Identifier(tool) || arguments.empty() || deadline < 1 || deadline > 9007199254740991.0 || std::floor(deadline) != deadline) {
        ErrorReply(fd, 400, "invalid tool, arguments or deadline"); return;
    }
    ToolRequest request{id, tool, arguments, static_cast<int64_t>(deadline)};
    if (toolClients_.fetch_add(1) >= MAX_TOOL_CLIENTS) {
        toolClients_.fetch_sub(1);
        ErrorReply(fd, 429, "too many concurrent tools; retry after an active tool finishes");
        return;
    }
    struct ToolSlot {
        std::atomic<size_t>& count;
        ~ToolSlot() { count.fetch_sub(1); }
    } slot{toolClients_};
    std::string error;
    if (!state_.Submit(request, error)) { ErrorReply(fd, 429, error); return; }
    const auto response = state_.Wait(id);
    Reply(fd, 200, std::string("{\"ok\":") + (response.success ? "true" : "false") +
        ",\"output\":" + JsonQuote(response.output) + ",\"error\":" + JsonQuote(response.error) +
        ",\"exitCode\":" + std::to_string(response.exitCode) + "}");
}
} // namespace hdcagent
