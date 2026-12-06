#!/usr/bin/env python3
"""PreToolUse hook for Agent/Task: refuses a call that launches an agent
without its own model (general-purpose, or no subagent_type at all) and does
not pass `model`. Such an agent silently inherits the main session's model,
usually the most expensive one: in a measurement over two weeks of real work
about 90% of coding agents ran on opus, most of them without a reason.

Agents with a model in their own frontmatter (release-gate, reviewers…) and
forks (which inherit by design) are not touched. Any parse problem lets the
call through: the guard saves money, it must never block work.
Opt-out for a session: VIBE_FLOW_AGENT_MODEL_GUARD=0.
"""
import json
import os
import sys

INHERITING = {"", "general-purpose", "claude"}

REASON = (
    "Pass `model` explicitly: a `{kind}` agent without it silently inherits the "
    "main session's model (usually opus). Pick by the task: "
    "haiku — search, reading, translations; "
    "sonnet — research, reviews, mockups and any code whose prompt names the files and a reference; "
    "opus — only access control/RLS, money, external integrations, migrations or production data "
    "writes, encryption, or an open design decision. "
    "Re-issue the same call with `model` set (and `effort`)."
)


def main():
    if os.environ.get("VIBE_FLOW_AGENT_MODEL_GUARD") == "0":
        return 0
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 0
    if not isinstance(data, dict) or data.get("tool_name") not in ("Agent", "Task"):
        return 0
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    kind = tool_input.get("subagent_type") or ""
    if not isinstance(kind, str) or kind not in INHERITING:
        return 0
    model = tool_input.get("model")
    if isinstance(model, str) and model.strip():
        return 0
    json.dump({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": REASON.format(kind=kind or "general-purpose"),
        }
    }, sys.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
