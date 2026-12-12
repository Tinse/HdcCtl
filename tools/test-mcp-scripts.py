"""Exercise saved-script MCP tools against an installed HdcCtl test emulator.

    python tools/test-mcp-scripts.py --device 127.0.0.1:5555

Requires hdc on PATH (or --hdc). Restarts the app, so use a test emulator with no
unsaved editor draft. Does not connect HDC inside the app or execute any script.
Only records created by this run are deleted. Pairing codes are never printed.
Reports and screenshots are saved in shots/mcp-scripts/.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.request
import uuid
from pathlib import Path


class McpScriptTest:
    BUNDLE = "com.gtc.hdcctl"
    TOOLS = {"list_scripts", "get_script", "create_script", "update_script", "delete_script"}

    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.out = Path(__file__).resolve().parents[1] / "shots" / "mcp-scripts"
        self.out.mkdir(parents=True, exist_ok=True)
        self.prefix = "MCP-test-" + uuid.uuid4().hex[:10]
        self.token = ""
        self.session_id = ""
        self.forwarded = False
        self.created_ids: set[str] = set()
        self.passed: list[str] = []
        self.baseline: dict[str, tuple[str, int]] | None = None
        self.cleanup_errors: list[str] = []

    def hdc(self, *args: str) -> str:
        result = subprocess.run(
            [self.args.hdc, "-t", self.args.device, *args], capture_output=True,
            text=True, encoding="utf-8", errors="replace", timeout=30,
        )
        output = result.stdout + result.stderr
        if result.returncode or "[Fail]" in output:
            raise RuntimeError("hdc command failed: " + output.strip())
        return output

    def nodes(self) -> list[dict]:
        remote = "/data/local/tmp/hdcctl-mcp-script-test.json"
        local = self.out / "current-layout.json"
        self.hdc("shell", f"uitest dumpLayout -p {remote}")
        self.hdc("file", "recv", remote, str(local))

        def walk(node):
            yield node.get("attributes", {})
            for child in node.get("children", []):
                yield from walk(child)

        return list(walk(json.loads(local.read_text(encoding="utf-8"))))

    def find(self, value: str, key: str = "text") -> dict:
        for node in self.nodes():
            if node.get(key) == value and node.get("visible") == "true":
                return node
        raise AssertionError(f"Visible UI element missing: {key}={value}")

    def tap(self, value: str, key: str = "text") -> None:
        if key == "text" and value in ("MCP", "脚本"):
            self.tap("自动化")
        node = self.find(value, key)
        left, top, right, bottom = map(int, re.findall(r"-?\d+", node["bounds"]))
        self.hdc("shell", f"uitest uiInput click {(left + right) // 2} {(top + bottom) // 2}")
        time.sleep(0.3)

    def check(self, label: str, condition: bool) -> None:
        if not condition:
            raise AssertionError(label)
        self.passed.append(label)
        print("PASS " + label, flush=True)

    def wait_visible(self, text: str, *, absent: bool = False) -> None:
        for _ in range(5):
            found = any(n.get("text") == text and n.get("visible") == "true" for n in self.nodes())
            if found != absent:
                return
            time.sleep(0.2)
        raise AssertionError("UI did not refresh: " + text)

    def screenshot(self, name: str) -> None:
        remote = "/data/local/tmp/hdcctl-mcp-script-test.jpeg"
        self.hdc("shell", f"snapshot_display -f {remote}")
        self.hdc("file", "recv", remote, str(self.out / (name + ".jpeg")))

    def restart_app(self) -> None:
        self.hdc("shell", f"aa force-stop {self.BUNDLE}")
        self.hdc("shell", f"aa start -a EntryAbility -b {self.BUNDLE}")
        time.sleep(2)
        self.find("Agent")

    def start_mcp(self) -> None:
        self.token = ""
        self.tap("MCP")
        current = self.nodes()
        if any(n.get("text") == "启动服务" for n in current):
            self.tap("启动服务")
        for _ in range(5):
            matches = [n["text"] for n in self.nodes() if re.fullmatch(r"\d{6}", n.get("text", ""))]
            if matches:
                self.token = matches[0]
                break
            time.sleep(0.2)
        if not self.token:
            raise AssertionError("MCP pairing code was not shown")
        if not self.forwarded:
            current = self.hdc("fport", "ls")
            if f"tcp:{self.args.local_port} " in current:
                raise RuntimeError("Requested local forwarding port is already in use; use --local-port")
            self.hdc("fport", f"tcp:{self.args.local_port}", f"tcp:{self.args.mcp_port}")
            self.forwarded = True
        self.session_id = ""
        self.rpc("initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "hdcctl-script-regression", "version": "1.0"},
        })

    def rpc(self, method: str, params: dict) -> dict:
        body = {"jsonrpc": "2.0", "id": uuid.uuid4().hex, "method": method, "params": params}
        headers = {
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer " + self.token,
        }
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.args.local_port}/mcp",
            data=json.dumps(body, ensure_ascii=False).encode("utf-8"), headers=headers,
        )
        with urllib.request.urlopen(request, timeout=30) as response:
            data = json.loads(response.read())
            if method == "initialize":
                self.session_id = response.headers.get("Mcp-Session-Id", "")
        if "error" in data:
            raise AssertionError(f"RPC {method}: {data['error']}")
        return data["result"]

    def fragmented_rpc(self, method: str, params: dict) -> dict:
        """Send headers first, then split a UTF-8 code point across body packets.

        Delays force the server to wait for more bytes instead of recursively
        parsing an incomplete request. This reproduces the former stack overflow.
        """
        request_id = "fragmented-中文-" + uuid.uuid4().hex
        body = json.dumps({
            "jsonrpc": "2.0", "id": request_id, "method": method, "params": params,
        }, ensure_ascii=False).encode("utf-8")
        headers = [
            "POST /mcp HTTP/1.1",
            f"Host: 127.0.0.1:{self.args.local_port}",
            "Content-Type: application/json; charset=utf-8",
            "Accept: application/json, text/event-stream",
            "Authorization: Bearer " + self.token,
            f"Content-Length: {len(body)}",
            "Connection: close",
        ]
        if self.session_id:
            headers.append("Mcp-Session-Id: " + self.session_id)
        # The first body fragment ends inside the three-byte UTF-8 '中'.
        split = body.index("中".encode("utf-8")) + 1
        chunks = [body[:split], body[split:split + 1], body[split + 1:]]
        with socket.create_connection(("127.0.0.1", self.args.local_port), timeout=15) as conn:
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.sendall(("\r\n".join(headers) + "\r\n\r\n").encode("ascii"))
            time.sleep(0.2)
            for chunk in chunks:
                conn.sendall(chunk)
                time.sleep(0.2)
            received = bytearray()
            while b"\r\n\r\n" not in received:
                packet = conn.recv(65536)
                if not packet:
                    raise AssertionError("Fragmented request: connection closed before response headers")
                received.extend(packet)
                if len(received) > 2 * 1024 * 1024:
                    raise AssertionError("Fragmented request: oversized response")
            raw_headers, response_body = bytes(received).split(b"\r\n\r\n", 1)
            lines = raw_headers.decode("iso-8859-1").split("\r\n")
            if lines[0].split(" ")[1] != "200":
                raise AssertionError("Fragmented request: " + lines[0])
            fields = dict(line.split(":", 1) for line in lines[1:] if ":" in line)
            fields = {key.lower(): value.strip() for key, value in fields.items()}
            length = int(fields["content-length"])
            if length > 2 * 1024 * 1024:
                raise AssertionError("Fragmented request: oversized response body")
            while len(response_body) < length:
                packet = conn.recv(min(65536, length - len(response_body)))
                if not packet:
                    raise AssertionError("Fragmented request: incomplete response body")
                response_body += packet
        data = json.loads(response_body[:length])
        if data.get("id") != request_id or "error" in data:
            raise AssertionError("Fragmented request did not return the matching JSON-RPC result")
        return data["result"]

    def invoke(self, tool_name: str, arguments: dict) -> tuple[bool, dict | str]:
        result = self.rpc("tools/call", {"name": tool_name, "arguments": arguments})
        text = "\n".join(c["text"] for c in result.get("content", []) if c.get("type") == "text")
        if result.get("isError", False):
            return False, text
        value = json.loads(text)
        if not isinstance(value, dict):
            raise AssertionError(tool_name + " must return a JSON object")
        return True, value

    def call(self, tool_name: str, **arguments) -> dict:
        ok, value = self.invoke(tool_name, arguments)
        if not ok:
            raise AssertionError(f"{tool_name} unexpectedly failed: {value}")
        return value

    def reject(self, label: str, tool_name: str, **arguments) -> None:
        ok, _ = self.invoke(tool_name, arguments)
        self.check(label, not ok)

    def create(self, suffix: str, content: str) -> dict:
        result = self.call("create_script", name=self.prefix + suffix, content=content)
        self.created_ids.add(result["id"])
        return result

    @staticmethod
    def metadata(records: list[dict]) -> dict[str, tuple[str, int]]:
        return {row["id"]: (row["name"], row["updated_at"]) for row in records}

    def show_library(self) -> None:
        self.tap("脚本")
        # Swipe inside the left margin, not the draggable scrollbar on the right.
        self.hdc("shell", "uitest uiInput swipe 35 700 35 1450 1200")
        self.tap("script-library-tab", "id")

    def schemas(self) -> None:
        definitions = {t["name"]: t for t in self.rpc("tools/list", {}).get("tools", [])}
        self.check("all five saved-script tools are advertised", self.TOOLS <= definitions.keys())
        required = {
            "list_scripts": set(), "get_script": {"id"}, "create_script": {"name", "content"},
            "update_script": {"id", "expected_updated_at"},
            "delete_script": {"id", "expected_updated_at"},
        }
        for name, fields in required.items():
            schema = definitions[name]["inputSchema"]
            self.check(name + " schema required fields", schema["type"] == "object" and fields <= set(schema.get("required", [])))
            if "expected_updated_at" in fields:
                self.check(name + " version schema", schema["properties"]["expected_updated_at"]["type"] == "integer")
        self.check("create name/content are strings", all(
            definitions["create_script"]["inputSchema"]["properties"][field]["type"] == "string"
            for field in ("name", "content")
        ))

    def exercise(self) -> None:
        self.restart_app()
        self.start_mcp()
        self.schemas()
        initial = self.call("list_scripts")
        self.baseline = self.metadata(initial["scripts"])
        self.check("list count agrees with entries", initial["count"] == len(initial["scripts"]))
        self.show_library()  # Mount the UI before mutations to test its subscription.

        missing = "missing-" + uuid.uuid4().hex
        self.reject("get rejects missing record", "get_script", id=missing)
        self.reject("get rejects missing id", "get_script")
        self.reject("get rejects wrong id type", "get_script", id=42)
        self.reject("create rejects blank name", "create_script", name=" \t ", content="home")
        self.reject("create rejects empty content", "create_script", name=self.prefix + "-empty", content=" \n ")
        self.reject("create rejects name type", "create_script", name=42, content="home")
        self.reject("create rejects content type", "create_script", name=self.prefix + "-type", content=["home"])
        self.reject("create rejects name over limit", "create_script", name="n" * 41, content="home")
        self.reject("create rejects content over limit", "create_script", name=self.prefix + "-large", content="x" * 60001)

        content = '# 中文 "引号" 与反斜杠 \\tmp\ndelay 100\nhome\n'
        first = self.create("-first", content)
        version = first["updated_at"]
        self.check("create returns stable id and version", isinstance(first["id"], str) and bool(first["id"]) and isinstance(version, int) and version > 0)
        read = self.call("get_script", id=first["id"])
        self.check("get preserves exact Unicode/multiline content", read["content"] == content)
        fragmented = self.fragmented_rpc("tools/call", {"name": "get_script", "arguments": {"id": first["id"]}})
        self.check("fragmented HTTP request succeeds", fragmented.get("isError") is not True)
        fragmented_text = "\n".join(c["text"] for c in fragmented.get("content", []) if c.get("type") == "text")
        self.check("fragmented UTF-8 request preserves script JSON", json.loads(fragmented_text) == read)
        listed = self.call("list_scripts")
        self.check("create appears in list", listed["count"] == len(self.baseline) + 1 and first["id"] in self.metadata(listed["scripts"]))
        self.wait_visible(first["name"])
        self.check("mounted library receives MCP create", True)
        self.screenshot("01-created")
        self.reject("duplicate name is rejected", "create_script", name=first["name"], content="back")

        renamed = self.call("update_script", id=first["id"], expected_updated_at=version, name=self.prefix + "-renamed")
        self.check("rename advances version", renamed["updated_at"] > version)
        self.check("rename preserves content", self.call("get_script", id=first["id"])["content"] == content)
        self.wait_visible(renamed["name"])
        self.wait_visible(first["name"], absent=True)
        self.check("mounted library receives MCP rename", True)
        self.screenshot("02-renamed")

        self.reject("update requires version", "update_script", id=first["id"], content="back")
        self.reject("update rejects stale version", "update_script", id=first["id"], expected_updated_at=version, content="back")
        self.reject("update rejects empty patch", "update_script", id=first["id"], expected_updated_at=renamed["updated_at"])
        self.reject("update rejects content type", "update_script", id=first["id"], expected_updated_at=renamed["updated_at"], content=42)
        self.reject("update rejects fractional version", "update_script", id=first["id"], expected_updated_at=renamed["updated_at"] + 0.5, content="back")
        self.reject("update rejects missing record", "update_script", id=missing, expected_updated_at=1, content="back")
        self.reject("delete requires version", "delete_script", id=first["id"])
        self.reject("delete rejects stale version", "delete_script", id=first["id"], expected_updated_at=version)
        self.check("rejected writes preserve record", self.call("get_script", id=first["id"])["content"] == content)

        # Long content catches accidental MAX_OUT clipping in the MCP implementation.
        updated_content = ("# 编辑后的中文和引号 \"保留\"\n" * 600) + "delay 200\nback"
        updated = self.call("update_script", id=first["id"], expected_updated_at=renamed["updated_at"], content=updated_content)
        read = self.call("get_script", id=first["id"])
        self.check("content-only update preserves name", read["name"] == renamed["name"])
        self.check("long script is returned without truncation", read["content"] == updated_content)

        competing = ["# concurrent A\nhome", "# concurrent B\nback"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(self.invoke, "update_script", {
                "id": first["id"], "expected_updated_at": updated["updated_at"], "content": text,
            }) for text in competing]
            outcomes = [future.result() for future in futures]
        winners = [i for i, outcome in enumerate(outcomes) if outcome[0]]
        self.check("same-version concurrent updates have one winner", len(winners) == 1)
        final = self.call("get_script", id=first["id"])
        self.check("conflicting writer cannot overwrite winner", final["content"] == competing[winners[0]])

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(self.invoke, "create_script", {
                "name": self.prefix + f"-parallel-{i}", "content": f"delay {i + 1}",
            }) for i in range(2)]
            independent = [future.result() for future in futures]
        for ok, result in independent:
            if ok:
                self.created_ids.add(result["id"])
        self.check("independent concurrent creates both commit", all(ok for ok, _ in independent))
        listed = self.call("list_scripts")
        self.check("concurrent creates do not lose records", self.created_ids <= set(self.metadata(listed["scripts"])))
        for i, (_, result) in enumerate(independent):
            self.check(f"parallel create {i} content", self.call("get_script", id=result["id"])["content"] == f"delay {i + 1}")

        duplicate_name = self.prefix + "-race-name"
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            duplicates = list(pool.map(lambda _: self.invoke("create_script", {"name": duplicate_name, "content": "home"}), range(2)))
        for ok, result in duplicates:
            if ok:
                self.created_ids.add(result["id"])
        self.check("concurrent duplicate names have one winner", sum(ok for ok, _ in duplicates) == 1)

        # Restart is authoritative persistence evidence; metadata and content must survive.
        before_restart = self.metadata(self.call("list_scripts")["scripts"])
        self.restart_app()
        self.start_mcp()
        self.check("library metadata survives app restart", self.metadata(self.call("list_scripts")["scripts"]) == before_restart)
        persisted = self.call("get_script", id=first["id"])
        self.check("edited content/version survives app restart", persisted == final)
        self.show_library()
        self.screenshot("03-restored")

        # Make the target newest so that its disappearance is visibly testable.
        first = self.call("update_script", id=first["id"], expected_updated_at=persisted["updated_at"], name=self.prefix + "-delete-me")
        self.wait_visible(first["name"])
        result = self.call("delete_script", id=first["id"], expected_updated_at=first["updated_at"])
        self.check("delete returns explicit success", result.get("deleted") is True and result.get("id") == first["id"])
        self.wait_visible(first["name"], absent=True)
        self.check("mounted library receives MCP delete", True)
        self.reject("deleted script cannot be read", "get_script", id=first["id"])
        self.reject("repeat delete is rejected", "delete_script", id=first["id"], expected_updated_at=first["updated_at"])
        self.screenshot("04-deleted")
        self.cleanup_records()
        self.restart_app()
        self.start_mcp()
        self.check("deletions survive restart and original records remain", self.metadata(self.call("list_scripts")["scripts"]) == self.baseline)
        self.show_library()
        self.screenshot("05-cleaned")

    def cleanup_records(self) -> None:
        # A unique run prefix also recovers creations whose response/validation was interrupted.
        records = self.call("list_scripts")["scripts"]
        for record in records:
            if record["id"] in self.created_ids or record["name"].startswith(self.prefix):
                current = self.call("get_script", id=record["id"])
                self.call("delete_script", id=current["id"], expected_updated_at=current["updated_at"])
        remaining = self.metadata(self.call("list_scripts")["scripts"])
        if self.baseline is not None and remaining != self.baseline:
            raise AssertionError("Original records changed or test records remain after cleanup")

    def cleanup(self) -> None:
        if self.token and self.forwarded:
            try:
                self.cleanup_records()
            except Exception as error:
                self.cleanup_errors.append("Record cleanup: " + str(error))
            try:
                self.tap("MCP")
                if any(n.get("text") == "停止服务" for n in self.nodes()):
                    self.tap("停止服务")
            except Exception as error:
                self.cleanup_errors.append("MCP service cleanup: " + str(error))
        if self.forwarded:
            try:
                self.hdc("fport", "rm", f"tcp:{self.args.local_port}", f"tcp:{self.args.mcp_port}")
            except Exception as error:
                self.cleanup_errors.append("Port-forward cleanup: " + str(error))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--hdc", default=shutil.which("hdc"))
    parser.add_argument("--local-port", type=int, default=18900)
    parser.add_argument("--mcp-port", type=int, default=8899)
    args = parser.parse_args()
    if not args.hdc:
        parser.error("hdc must be on PATH or supplied using --hdc")
    test = McpScriptTest(args)
    failure = ""
    try:
        test.exercise()
    except Exception as error:
        failure = str(error)
        try:
            test.screenshot("failure")
        except Exception:
            pass
    finally:
        test.cleanup()
        report = {
            "device": args.device, "run_prefix": test.prefix, "passed": test.passed,
            "failure": failure or None, "cleanup_errors": test.cleanup_errors,
        }
        (test.out / "results.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    if failure or test.cleanup_errors:
        print("FAIL " + (failure or "; ".join(test.cleanup_errors)), file=sys.stderr)
        return 1
    print(f"ALL PASS: {len(test.passed)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
