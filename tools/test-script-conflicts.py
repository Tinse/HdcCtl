"""Verify UI draft protection when AI/MCP changes the same saved script.

    python tools/test-script-conflicts.py --device 127.0.0.1:5555

Run on the 1080 x 1920 test emulator after installing the current app. Restarts
HdcCtl, so do not use with an unsaved user draft. Uses the existing MCP clipboard
operation and the native Paste menu; no API key or script execution is involved.
Only records created with this run's unique prefix are modified or deleted.
Screenshots and the JSON result are written to shots/script-conflicts/.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import shutil
import sys
import time
import uuid
from pathlib import Path

_SOURCE = Path(__file__).with_name("test-mcp-scripts.py")
_SPEC = importlib.util.spec_from_file_location("hdcctl_mcp_script_helpers", _SOURCE)
assert _SPEC is not None and _SPEC.loader is not None
_HELPERS = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_HELPERS)


class ScriptConflictTest(_HELPERS.McpScriptTest):
    def __init__(self, args: argparse.Namespace):
        super().__init__(args)
        self.out = Path(__file__).resolve().parents[1] / "shots" / "script-conflicts"
        self.out.mkdir(parents=True, exist_ok=True)
        self.prefix = "Conflict-" + uuid.uuid4().hex[:10]

    @staticmethod
    def center(node: dict) -> tuple[int, int]:
        left, top, right, bottom = map(int, re.findall(r"-?\d+", node["bounds"]))
        return (left + right) // 2, (top + bottom) // 2

    @staticmethod
    def visible_match(nodes: list[dict], value: str, key: str) -> dict | None:
        for node in nodes:
            if node.get(key) != value or node.get("visible") != "true":
                continue
            bounds = list(map(int, re.findall(r"-?\d+", node.get("bounds", ""))))
            if len(bounds) == 4 and bounds[3] - bounds[1] >= 15:
                return node
        return None

    def scroll(self, to_top: bool) -> None:
        # Use content's left margin. Dragging x=1040 grabs the scrollbar and
        # moves the viewport in the opposite direction on this emulator.
        source, target = (700, 1450) if to_top else (1450, 850)
        self.hdc("shell", f"uitest uiInput swipe 35 {source} 35 {target} 1200")
        time.sleep(0.2)

    def top(self) -> None:
        for _ in range(3):
            self.scroll(True)
            if self.visible_match(self.nodes(), "自动化脚本", "text"):
                return

    def by_id(self, element_id: str) -> dict:
        match = self.visible_match(self.nodes(), element_id, "id")
        if match:
            return match
        self.top()
        for _ in range(6):
            match = self.visible_match(self.nodes(), element_id, "id")
            if match:
                return match
            self.scroll(False)
        raise AssertionError("Unable to reveal UI id=" + element_id)

    def click_id(self, element_id: str) -> None:
        x, y = self.center(self.by_id(element_id))
        self.hdc("shell", f"uitest uiInput click {x} {y}")
        time.sleep(0.3)

    def menu_click(self, text: str) -> None:
        # The selection menu / confirmation dialog is the last visible match.
        matches = [n for n in self.nodes() if n.get("text") == text and n.get("visible") == "true"]
        if not matches:
            raise AssertionError("Native menu item missing: " + text)
        x, y = self.center(matches[-1])
        self.hdc("shell", f"uitest uiInput click {x} {y}")
        time.sleep(0.3)

    def clipboard(self, text: str) -> None:
        # clipboard_set returns plain text rather than the saved-script JSON
        # schema, so use rpc directly instead of McpScriptTest.call().
        result = self.rpc("tools/call", {"name": "clipboard_set", "arguments": {"text": text}})
        if result.get("isError", False):
            raise AssertionError("MCP clipboard_set failed")

    def dismiss_keyboard(self) -> None:
        nodes = self.nodes()
        hide = self.visible_match(nodes, "hideButton", "id")
        if hide is not None:
            # The secure keyboard omits bundleName but exposes a hide button.
            x, y = self.center(hide)
            self.hdc("shell", f"uitest uiInput click {x} {y}")
            time.sleep(0.3)
            return
        ime_visible = any(n.get("visible") == "true" and (
            "inputmethod" in n.get("bundleName", "").lower() or
            (n.get("type") == "WindowScene" and n.get("id", "").startswith("keyboard"))
        ) for n in nodes)
        if ime_visible:
            # Back without an IME exits the app instead of dismissing input.
            self.hdc("shell", "uitest uiInput keyEvent Back")
            time.sleep(0.3)

    def fill(self, element_id: str, value: str) -> None:
        self.clipboard(value)
        field = self.by_id(element_id)
        old = field.get("text", "")
        x, y = self.center(field)
        self.hdc("shell", f"uitest uiInput longClick {x} {y}")
        time.sleep(0.3)
        if old and any(n.get("text") == "全选" and n.get("visible") == "true" for n in self.nodes()):
            self.menu_click("全选")
        self.menu_click("粘贴")
        self.dismiss_keyboard()
        self.check("native paste preserves " + element_id, self.by_id(element_id).get("text") == value)

    def expect_field(self, element_id: str, value: str, label: str) -> None:
        for _ in range(5):
            if self.by_id(element_id).get("text") == value:
                self.check(label, True)
                return
            time.sleep(0.2)
        raise AssertionError(label)

    def expect_conflict_actions(self) -> None:
        self.top()
        self.by_id("script-reload")
        self.by_id("script-save-as-new")
        self.check("conflict exposes reload and save-as actions", True)

    def expect_no_conflict_actions(self) -> None:
        self.top()
        current = self.nodes()
        self.check("conflict resolved after explicit recovery", not any(
            n.get("id") in {"script-reload", "script-save-as-new"} for n in current
        ))

    def expect_saved_version(self, expected: dict, content: str, label: str) -> None:
        actual = self.call("get_script", id=expected["id"])
        # update/create return metadata; get additionally returns the body.
        self.check(label + " metadata", all(actual[key] == expected[key] for key in (
            "id", "name", "updated_at", "char_count"
        )))
        self.check(label + " full content", actual["content"] == content)

    def exercise_rename_drafts(self, item: dict) -> None:
        self.click_id("script-library-tab")
        self.click_id("script-rename-" + item["id"])
        pending_name = self.prefix + "-pending"
        self.fill("script-rename-input", pending_name)
        remote_content = '# 重命名期间的远端修改\ndelay 707'
        remote = self.call("update_script", id=item["id"], expected_updated_at=item["updated_at"],
                           name=self.prefix + "-remote", content=remote_content)
        self.expect_field("script-rename-input", pending_name, "clean editor sync retains pending rename")
        self.check("pending rename reports remote update", "已被修改" in
                   self.by_id("script-rename-feedback").get("text", ""))
        self.click_id("script-rename-confirm")
        self.expect_saved_version(remote, remote_content, "stale rename cannot overwrite remote update")
        self.expect_field("script-rename-input", pending_name, "rejected rename retains pending name")
        self.click_id("script-editor-tab")
        self.expect_field("script-name", remote["name"], "clean editor still receives remote name")
        self.expect_field("script-content", remote_content, "clean editor still receives remote body")
        self.expect_no_conflict_actions()

        body_draft = '# 正文和重命名草稿同时保留\ndelay 808'
        self.fill("script-content", body_draft)
        self.click_id("script-library-tab")
        self.click_id("script-rename-cancel")
        self.click_id("script-rename-" + item["id"])
        pending_name = self.prefix + "-pending2"
        self.fill("script-rename-input", pending_name)
        remote_content = '# 不得被重命名或正文草稿覆盖\ndelay 909'
        remote = self.call("update_script", id=item["id"], expected_updated_at=remote["updated_at"],
                           content=remote_content)
        self.expect_field("script-rename-input", pending_name, "remote update retains concurrent rename draft")
        self.click_id("script-rename-confirm")
        self.expect_saved_version(remote, remote_content, "rename with body draft uses captured version")
        self.click_id("script-editor-tab")
        self.expect_field("script-content", body_draft, "rejected rename preserves concurrent body draft")
        self.expect_conflict_actions()

        self.click_id("script-library-tab")
        self.call("delete_script", id=item["id"], expected_updated_at=remote["updated_at"])
        self.expect_field("script-rename-input", pending_name, "deleted list row retains pending rename form")
        self.check("pending rename reports remote deletion", "已被删除" in
                   self.by_id("script-rename-feedback").get("text", ""))
        self.click_id("script-rename-confirm")
        self.reject("pending rename cannot resurrect deleted record", "get_script", id=item["id"])
        self.expect_field("script-rename-input", pending_name, "failed deleted-target rename retains pending name")
        self.top()
        self.screenshot("06-rename-deleted")
        self.click_id("script-editor-tab")
        self.expect_field("script-content", body_draft, "deleted-target rename preserves concurrent body draft")
        self.expect_conflict_actions()
        self.click_id("script-reload")
        self.wait_visible("有未保存的修改")
        self.menu_click("放弃修改")
        self.expect_field("script-content", "", "explicit reload clears deleted record draft")
        self.click_id("script-library-tab")
        self.expect_field("script-rename-input", pending_name, "editor recovery does not discard pending rename")
        self.click_id("script-rename-cancel")
        self.check("explicit cancel dismisses pending rename", not any(
            n.get("id") == "script-rename-input" for n in self.nodes()
        ))

    def exercise(self) -> None:
        self.restart_app()
        self.start_mcp()
        self.baseline = self.metadata(self.call("list_scripts")["scripts"])
        self.show_library()  # Mount the subscription before the first MCP write.

        initial_content = '# 初始内容 "中文"\ndelay 100'
        item = self.create("-original", initial_content)
        self.wait_visible(item["name"])
        self.click_id("script-open-" + item["id"])
        if any(n.get("text") == "放弃修改" and n.get("visible") == "true" for n in self.nodes()):
            self.menu_click("放弃修改")
        self.expect_field("script-name", item["name"], "UI opens MCP-created script")
        self.expect_field("script-content", initial_content, "UI loads full MCP-created content")

        clean_content = '# AI 更新的内容 "完整"\nhome'
        clean = self.call("update_script", id=item["id"], expected_updated_at=item["updated_at"],
                          name=self.prefix + "-clean", content=clean_content)
        self.expect_field("script-name", clean["name"], "clean editor receives MCP rename")
        self.expect_field("script-content", clean_content, "clean editor receives MCP content update")
        self.expect_no_conflict_actions()
        self.screenshot("01-clean-editor-sync")

        draft = '# 用户未保存草稿 "保留"\ndelay 321\nback'
        self.fill("script-content", draft)
        self.expect_field("script-save-status", "有未保存的修改", "draft marked unsaved")
        remote_content = '# 新的远端版本 "不要覆盖"\ndelay 999'
        remote = self.call("update_script", id=item["id"], expected_updated_at=clean["updated_at"],
                           content=remote_content)
        self.expect_field("script-content", draft, "MCP update preserves unsaved editor content")
        self.expect_conflict_actions()
        self.click_id("script-save")
        self.expect_saved_version(remote, remote_content, "conflicted Save cannot overwrite MCP version")
        self.expect_field("script-content", draft, "rejected Save retains draft")
        self.top()
        self.screenshot("02-update-conflict")

        self.click_id("script-reload")
        self.wait_visible("有未保存的修改")
        self.menu_click("取消")
        self.expect_field("script-content", draft, "cancel reload retains draft")
        self.click_id("script-reload")
        self.wait_visible("有未保存的修改")
        self.menu_click("放弃修改")
        self.expect_field("script-content", remote_content, "confirmed reload reads latest content")
        self.expect_field("script-name", remote["name"], "confirmed reload reads latest name")
        self.expect_no_conflict_actions()
        self.screenshot("03-reloaded")

        deleted_draft = '# 删除后仍需保留的草稿\ndelay 456\nhome'
        self.fill("script-content", deleted_draft)
        self.call("delete_script", id=item["id"], expected_updated_at=remote["updated_at"])
        self.expect_field("script-content", deleted_draft, "MCP delete preserves unsaved content")
        self.expect_conflict_actions()
        self.click_id("script-save")
        self.reject("conflicted Save cannot resurrect deleted record", "get_script", id=item["id"])
        self.check("deleted record remains absent from library", item["id"] not in self.metadata(
            self.call("list_scripts")["scripts"]
        ))
        self.top()
        self.screenshot("04-delete-conflict")

        self.click_id("script-save-as-new")
        copy_name = self.prefix + "-recovered"
        self.fill("script-name", copy_name)
        self.expect_field("script-content", deleted_draft, "save-as preserves deleted draft content")
        self.click_id("script-save")
        self.expect_field("script-feedback", "已保存到本机", "save-as writes new script")
        copies = [s for s in self.call("list_scripts")["scripts"] if s["name"] == copy_name]
        self.check("save-as creates exactly one new record", len(copies) == 1)
        copied = self.call("get_script", id=copies[0]["id"])
        self.created_ids.add(copied["id"])
        self.check("recovered record uses a distinct id", copied["id"] != item["id"])
        self.check("recovered record preserves complete draft", copied["content"] == deleted_draft)
        self.expect_no_conflict_actions()
        self.screenshot("05-saved-as-new")

        self.exercise_rename_drafts(copied)

        self.cleanup_records()
        self.check("original library unchanged after cleanup", self.metadata(
            self.call("list_scripts")["scripts"]
        ) == self.baseline)
        self.show_library()
        self.screenshot("07-cleaned")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--hdc", default=shutil.which("hdc"))
    parser.add_argument("--local-port", type=int, default=18902)
    parser.add_argument("--mcp-port", type=int, default=8899)
    args = parser.parse_args()
    if not args.hdc:
        parser.error("hdc must be on PATH or supplied using --hdc")
    test = ScriptConflictTest(args)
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
