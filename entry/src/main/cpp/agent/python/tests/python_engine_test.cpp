/* Linux host CPython integration regression; no device/model/user data. */
#include "../python_engine.h"
#include "../../agent_host.h"
#include "../../agent_json.h"
#include <cassert>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <thread>
#include <unistd.h>
namespace hdcagent {
AgentHost& AgentHost::Instance() { static AgentHost host; return host; }
}
using namespace hdcagent;
namespace fs = std::filesystem;
std::string root, runtime;
int sequence = 0;
std::string Parent()
{
    auto& state = AgentHost::Instance().State();
    const auto id = "python-test-" + std::to_string(++sequence);
    std::string error;
    assert(state.Submit({id, "hdcctl_python", "{}", EpochMs() + 150000}, error));
    const auto claimed = state.Claim(0); assert(claimed && claimed->requestId == id);
    return id;
}
std::string Options(const std::string& id, const std::string& code, int timeout = 10000, const std::string& file = "")
{
    return "{\"requestId\":" + JsonQuote(id) + ",\"code\":" + JsonQuote(code) + ",\"path\":" + JsonQuote(file) +
        ",\"workspaceRoot\":" + JsonQuote(root) + ",\"pythonRoot\":" + JsonQuote(runtime) +
        ",\"inputJson\":\"{\\\"name\\\":\\\"phone\\\"}\",\"timeoutMs\":" + std::to_string(timeout) + '}';
}
void Finish(const std::string& id)
{
    auto& state = AgentHost::Instance().State();
    state.Finish({id, true, "test complete", "", 0}); state.Wait(id);
}
JsonObject Run(const std::string& code, int timeout = 10000, const std::string& file = "")
{
    const auto id = Parent();
    const auto result = python::Execute(Options(id, code, timeout, file));
    Finish(id);
    JsonObject parsed; assert(parsed.Parse(result)); return parsed;
}
void CheckUtf8(const std::string& text)
{
    size_t i = 0;
    while (i < text.size()) {
        unsigned char c = text[i++];
        int count = c < 0x80 ? 0 : c >= 0xc2 && c <= 0xdf ? 1 : c >= 0xe0 && c <= 0xef ? 2 : c >= 0xf0 && c <= 0xf4 ? 3 : -1;
        assert(count >= 0 && i + count <= text.size());
        while (count--) assert((static_cast<unsigned char>(text[i++]) & 0xc0) == 0x80);
    }
}
int main(int argc, char** argv)
{
    assert(argc == 2); runtime = fs::canonical(argv[1]).string();
    char temporary[] = "/tmp/hdcctl-python-test-XXXXXX";
    root = mkdtemp(temporary); assert(!root.empty());
    auto& state = AgentHost::Instance().State(); state.Start(); assert(state.Ready(1, "http://127.0.0.1:1", "test-token"));
    assert(python::Available());
    {
        auto r = Run("import json, math, datetime\nfrom pathlib import Path\np=Path(__workspace__)/'test.txt'\np.write_text('中文', encoding='utf-8')\nprint(p.read_text(encoding='utf-8'), math.sqrt(81), __input__['name'])\n");
        assert(r.Text("stderr").empty()); assert(r.Text("stdout") == "中文 9.0 phone\n");
        std::cout << "PASS real CPython standard library, JSON input and workspace file I/O\n";
    }
    {
        std::ofstream(root + "/script.py") << "print('from file')\n";
        assert(Run("", 10000, "script.py").Text("stdout") == "from file\n");
        assert(Run("", 10000, runtime + "/bootstrap.py").Text("stderr").find("escapes") != std::string::npos);
        std::cout << "PASS local script execution and canonical source path boundary\n";
    }
    {
        Run("private_value = 123");
        assert(Run("print('private_value' in globals())").Text("stdout") == "False\n");
        assert(Run("raise SystemExit(12)").Text("stderr").find("SystemExit") != std::string::npos);
        assert(Run("print('alive')").Text("stdout") == "alive\n");
        std::cout << "PASS fresh globals, GIL reuse and SystemExit never exits host\n";
    }
    {
        auto r = Run("print('中🙂' * 30000)");
        const auto out = r.Text("stdout"); assert(out.size() <= 32 * 1024); CheckUtf8(out);
        assert(out.size() > 32000);
        std::cout << "PASS output capture is byte-bounded without splitting UTF-8\n";
    }
    {
        auto began = EpochMs(); const auto r = Run("while True: pass", 100);
        assert(EpochMs() - began < 2000); assert(r.Text("stderr").find("deadline") != std::string::npos);
        assert(Run("print('after timeout')").Text("stdout") == "after timeout\n");
        std::cout << "PASS trace interrupts a real infinite Python loop and next run remains usable\n";
    }
    {
        const auto id = Parent();
        auto work = std::async(std::launch::async, [&] { return python::Execute(Options(id, "import time\ntime.sleep(30)")); });
        std::this_thread::sleep_for(std::chrono::milliseconds(60)); assert(python::Cancel(id));
        assert(work.wait_for(std::chrono::seconds(2)) == std::future_status::ready);
        JsonObject r; assert(r.Parse(work.get())); assert(r.Text("stderr").find("cancelled") != std::string::npos); Finish(id);
        std::cout << "PASS active cancellation interrupts cooperative sleep\n";
    }
    {
        const auto id = Parent();
        auto work = std::async(std::launch::async, [&] { return python::Execute(Options(id, "import hdc\nprint(hdc.call('list_scripts', {})['text'])")); });
        const auto child = state.Claim(1000); assert(child && child->tool == "hdcctl_mcp");
        JsonObject args; assert(args.Parse(child->argsJson)); assert(args.Text("name") == "list_scripts");
        assert(state.Finish({child->requestId, true, "{\"version\":1,\"isError\":false,\"text\":\"shared scripts\"}", "", 0}));
        JsonObject r; assert(r.Parse(work.get())); assert(r.Text("stdout") == "shared scripts\n"); Finish(id);
        std::cout << "PASS nested HDC tool uses shared claim/finish without a second device session\n";
    }
    {
        const auto id = Parent();
        auto work = std::async(std::launch::async, [&] { return python::Execute(Options(id, "import hdc\nhdc.call('tap', {'x':1,'y':2})")); });
        const auto child = state.Claim(1000); assert(child); assert(python::Cancel(id));
        assert(work.wait_for(std::chrono::seconds(2)) == std::future_status::ready);
        assert(state.IsCancelled(child->requestId));
        assert(!state.Finish({child->requestId, true, "late", "", 0}));
        JsonObject r; assert(r.Parse(work.get())); assert(r.Text("stderr").find("cancelled") != std::string::npos); Finish(id);
        std::cout << "PASS cancelling a Python parent cancels its claimed phone tool child\n";
    }
    {
        const auto id = Parent();
        auto work = std::async(std::launch::async, [&] { return python::Execute(Options(id, "import time\ntime.sleep(1)")); });
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        auto concurrent = Run("print('must not run')");
        assert(concurrent.Text("stderr").find("already executing") != std::string::npos);
        python::Cancel(id); work.get(); Finish(id);
        std::cout << "PASS concurrent parent rejected rather than starving native claim workers\n";
    }
    assert(root.rfind("/tmp/hdcctl-python-test-", 0) == 0); fs::remove_all(root);
    std::cout << "9 real host CPython scenarios passed; target arm64 execution remains a separate check.\n";
}
