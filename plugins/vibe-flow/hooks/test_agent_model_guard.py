#!/usr/bin/env python3
"""Cases for agent-model-guard.py."""
import json
import os
import subprocess
import sys
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agent-model-guard.py")


def run(payload, env_extra=None):
    env = dict(os.environ)
    env.pop("VIBE_FLOW_AGENT_MODEL_GUARD", None)
    env.update(env_extra or {})
    raw = payload if isinstance(payload, str) else json.dumps(payload)
    r = subprocess.run([sys.executable, SCRIPT], input=raw.encode(), capture_output=True, env=env)
    return r.returncode, r.stdout.decode()


def call(tool_input, tool="Agent"):
    return {"hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": tool_input}


class AgentModelGuardTest(unittest.TestCase):
    def denied(self, out):
        return bool(out) and json.loads(out)["hookSpecificOutput"]["permissionDecision"] == "deny"

    def test_general_purpose_without_model_denied(self):
        rc, out = run(call({"subagent_type": "general-purpose", "prompt": "x"}))
        self.assertEqual(rc, 0)
        self.assertTrue(self.denied(out))
        self.assertIn("general-purpose", out)

    def test_missing_subagent_type_denied(self):
        self.assertTrue(self.denied(run(call({"prompt": "x"}))[1]))

    def test_legacy_task_tool_denied(self):
        self.assertTrue(self.denied(run(call({"prompt": "x"}, tool="Task"))[1]))

    def test_blank_model_denied(self):
        self.assertTrue(self.denied(run(call({"subagent_type": "general-purpose", "model": "  "}))[1]))

    def test_model_given_allowed(self):
        self.assertEqual(run(call({"subagent_type": "general-purpose", "model": "sonnet"})), (0, ""))

    def test_agent_with_own_model_allowed(self):
        self.assertEqual(run(call({"subagent_type": "vibe-flow:release-gate"})), (0, ""))

    def test_fork_allowed(self):
        self.assertEqual(run(call({"subagent_type": "fork"})), (0, ""))

    def test_other_tool_allowed(self):
        self.assertEqual(run(call({"command": "ls"}, tool="Bash")), (0, ""))

    def test_opt_out(self):
        self.assertEqual(run(call({"prompt": "x"}), {"VIBE_FLOW_AGENT_MODEL_GUARD": "0"}), (0, ""))

    def test_garbage_input_allowed(self):
        self.assertEqual(run("not json"), (0, ""))
        self.assertEqual(run("[1,2]"), (0, ""))
        self.assertEqual(run(call("oops")), (0, ""))


if __name__ == "__main__":
    unittest.main()
