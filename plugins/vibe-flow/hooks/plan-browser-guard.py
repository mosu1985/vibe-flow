#!/usr/bin/env python3
"""PreToolUse hook for Claude in Chrome: in Plan Mode refuses the calls that open
a new tab (`tabs_context_mcp` with `createIfEmpty`, `tabs_create_mcp`, a
`browser_batch` with either) and names the call that works without a question.

In Plan Mode Claude Code itself shows "Claude in Chrome wants to create a browser
window…" for these calls, even in a session started with bypass permissions, and an
`allow` rule does not remove the window. It can be answered only from the terminal,
so the session stands still until the user is back at the keyboard. `navigate`
without `tabId` opens the session's first tab with no window; if the session already
has tabs, it loads over the first one, so the refusal says to look at them first.

The guard only refuses, it never grants a permission. Any parse problem lets the
call through: the worst case is the window the user would have seen anyway.
Opt-out for a session: VIBE_FLOW_PLAN_BROWSER_GUARD=0.
"""
import json
import os
import sys

PREFIX = "mcp__claude-in-chrome__"

REASON = (
    "In Plan Mode this call stops the session with an Allow/Deny window for the user. "
    "Do this instead. 1) Call `mcp__claude-in-chrome__tabs_context_mcp` with no arguments: it asks "
    "nothing and lists the session's tabs. 2) No tabs: call `mcp__claude-in-chrome__navigate` with "
    "`url` and WITHOUT `tabId`, on its own, not inside `browser_batch`: it opens a tab and returns "
    "its `tabId`. 3) There are tabs: `navigate` without `tabId` would load over the first of them, "
    "so pass the `tabId` of a tab that you opened and no longer need. Every tab is in use (another "
    "agent of this session, the user): do not take one, leave this part until the plan is approved. "
    "Several browsers connected: `select_browser` first. `navigate` did not respond: repeat it once."
)


def opens_tab(name, tool_input):
    if not isinstance(name, str):
        return False
    if name.startswith(PREFIX):
        name = name[len(PREFIX):]
    if name == "tabs_create_mcp":
        return True
    if not isinstance(tool_input, dict):
        return False
    if name == "tabs_context_mcp":
        return bool(tool_input.get("createIfEmpty"))
    if name == "browser_batch":
        actions = tool_input.get("actions")
        return isinstance(actions, list) and any(
            isinstance(a, dict) and a.get("name") != "browser_batch"
            and opens_tab(a.get("name"), a.get("input")) for a in actions)
    return False


def main():
    if os.environ.get("VIBE_FLOW_PLAN_BROWSER_GUARD") == "0":
        return 0
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 0
    if not isinstance(data, dict) or data.get("permission_mode") != "plan":
        return 0
    name = data.get("tool_name")
    if not isinstance(name, str) or not name.startswith(PREFIX):
        return 0
    if not opens_tab(name, data.get("tool_input")):
        return 0
    json.dump({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": REASON,
        }
    }, sys.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
