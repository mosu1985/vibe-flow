#!/usr/bin/env python3
"""Cases for plan-browser-guard.py."""
import json
import os
import re
import subprocess
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "plan-browser-guard.py")
CHROME = "mcp__claude-in-chrome__"


def run(payload, env_extra=None):
    env = dict(os.environ)
    env.pop("VIBE_FLOW_PLAN_BROWSER_GUARD", None)
    env.update(env_extra or {})
    raw = payload if isinstance(payload, str) else json.dumps(payload)
    r = subprocess.run([sys.executable, SCRIPT], input=raw.encode(), capture_output=True, env=env)
    return r.returncode, r.stdout.decode()


def call(tool, tool_input, mode="plan"):
    return {"hook_event_name": "PreToolUse", "permission_mode": mode,
            "tool_name": CHROME + tool, "tool_input": tool_input}


class PlanBrowserGuardTest(unittest.TestCase):
    def assertDenied(self, payload):
        rc, out = run(payload)
        self.assertEqual(rc, 0)
        self.assertTrue(out, "expected a deny, the call was let through")
        answer = json.loads(out)["hookSpecificOutput"]
        self.assertEqual(answer["permissionDecision"], "deny")
        self.assertIn("navigate", answer["permissionDecisionReason"])

    def assertPassed(self, payload, env_extra=None):
        self.assertEqual(run(payload, env_extra), (0, ""))

    def test_create_if_empty_denied(self):
        self.assertDenied(call("tabs_context_mcp", {"createIfEmpty": True}))

    def test_new_tab_denied(self):
        self.assertDenied(call("tabs_create_mcp", {}))

    def test_batch_with_a_new_tab_denied(self):
        for name in ("tabs_create_mcp", CHROME + "tabs_create_mcp"):
            self.assertDenied(call("browser_batch", {"actions": [
                {"name": "navigate", "input": {"tabId": 1, "url": "https://example.com"}},
                {"name": name, "input": {}}]}))
        self.assertDenied(call("browser_batch", {"actions": [
            {"name": "tabs_context_mcp", "input": {"createIfEmpty": True}}]}))

    def test_calls_without_a_prompt_passed(self):
        self.assertPassed(call("tabs_context_mcp", {}))
        self.assertPassed(call("tabs_context_mcp", {"createIfEmpty": False}))
        self.assertPassed(call("navigate", {"url": "https://example.com"}))
        self.assertPassed(call("browser_batch", {"actions": [
            {"name": "computer", "input": {"action": "screenshot", "tabId": 1}}]}))

    def test_other_modes_passed(self):
        for mode in ("default", "auto", "acceptEdits", "bypassPermissions", "dontAsk", None):
            self.assertPassed(call("tabs_context_mcp", {"createIfEmpty": True}, mode))

    def test_other_server_passed(self):
        payload = call("tabs_create_mcp", {})
        payload["tool_name"] = "mcp__other__tabs_create_mcp"
        self.assertPassed(payload)

    def test_opt_out(self):
        self.assertPassed(call("tabs_create_mcp", {}), {"VIBE_FLOW_PLAN_BROWSER_GUARD": "0"})

    def test_garbage_input_passed(self):
        for payload in ("not json", "[1,2]", call("tabs_context_mcp", "oops"),
                        call("browser_batch", {"actions": "oops"}),
                        call("browser_batch", {"actions": [1, {"name": 5}, {"name": "tabs_context_mcp", "input": 7}]})):
            self.assertPassed(payload)

    def test_registered_for_every_tool_it_checks(self):
        with open(os.path.join(HERE, "hooks.json"), encoding="utf-8") as f:
            entries = json.load(f)["hooks"]["PreToolUse"]
        matchers = [e["matcher"] for e in entries
                    if any("plan-browser-guard.py" in h["command"] for h in e["hooks"])]
        self.assertEqual(len(matchers), 1)
        for tool in ("tabs_context_mcp", "tabs_create_mcp", "browser_batch"):
            self.assertTrue(re.fullmatch(matchers[0], CHROME + tool), tool)
        self.assertFalse(re.fullmatch(matchers[0], CHROME + "navigate"))


if __name__ == "__main__":
    unittest.main()
