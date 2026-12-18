#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""detect.py <root> — detects the stack and prints .gitguards.conf.

An empty value always means "this project has no such thing". That is safer than
a guess: a nonexistent command in GG_TYPECHECK_CMD would make push impossible,
and the cause would look like a broken hook.

The config goes out as UTF-8 bytes with LF line ends on every OS (install.sh
redirects stdout into .gitguards.conf): a Windows text stdout is cp1252, where the
🔴 in the comments raised, and it turns \\n into \\r\\n — a value would then end in
\\r for every reader.
"""
import json, os, subprocess, sys

root = sys.argv[1]
pkg = {}
p = os.path.join(root, "package.json")
if os.path.isfile(p):
    try:
        with open(p, encoding="utf-8") as fh:
            pkg = json.load(fh)
    except Exception:
        pkg = {}

deps = dict(pkg.get("dependencies") or {}, **(pkg.get("devDependencies") or {}))
scripts = pkg.get("scripts") or {}

# ── protected branch: ask the repository itself ─────────────────────────────
# origin/HEAD → origin/main → origin/master → local main → local master → the current
# branch (a fresh `git init` sits on an unborn master) → main. A repository without a
# remote used to get "main" even when its only branch was master, which left master
# unprotected. Every name must fit the shape the config readers accept (conf.sh,
# pre-push: [A-Za-z0-9._/-], no leading '-', no '..'): a name they would reject is not
# written — pre-push would silently protect "main" instead.
import re

_PROTECTED_SHAPE = re.compile(r"[A-Za-z0-9._/-]+")


def _git(*args):
    try:
        r = subprocess.run(["git", "-C", root] + list(args), capture_output=True, encoding="utf-8",
                           errors="surrogateescape", timeout=5, stdin=subprocess.DEVNULL)
        return r.returncode, r.stdout.strip()
    except Exception:
        return 1, ""


def _has_ref(ref):
    return _git("rev-parse", "--verify", "--quiet", ref)[0] == 0


def _usable(name):
    return bool(name) and _PROTECTED_SHAPE.fullmatch(name) is not None \
        and not name.startswith("-") and ".." not in name


def _protected_branch():
    rc, ref = _git("symbolic-ref", "--short", "refs/remotes/origin/HEAD")
    candidates = [ref.split("/", 1)[1]] if rc == 0 and ref.startswith("origin/") else []
    candidates += [b for b in ("main", "master") if _has_ref("refs/remotes/origin/" + b)]
    candidates += [b for b in ("main", "master") if _has_ref("refs/heads/" + b)]
    rc, head = _git("symbolic-ref", "--quiet", "--short", "HEAD")     # unborn branches too
    if rc == 0 and head:
        candidates.append(head)
    for name in candidates:
        if _usable(name):
            return name
        sys.stderr.write("! branch %r cannot be GG_PROTECTED (allowed: letters, digits, . _ / -; "
                         "no leading '-', no '..') — skipped\n" % name)
    return "main"


protected = _protected_branch()

# ── test runner ─────────────────────────────────────────────────────────────
if "vitest" in deps:
    test_cmd = "npx vitest related --run"
elif "jest" in deps:
    test_cmd = "npx jest --passWithNoTests --findRelatedTests"
else:
    test_cmd = ""

# ── type checking ───────────────────────────────────────────────────────────
if "typecheck" in scripts:
    type_cmd = "npm run typecheck"
elif "typescript" in deps:
    type_cmd = "npx tsc --noEmit"
else:
    type_cmd = ""

# ── plan gate: a new migration needs a plan too (if the project has them) ──
plan_new = "supabase/migrations/*.sql" if os.path.isdir(os.path.join(root, "supabase", "migrations")) else ""

# ── dev server and readiness marker ─────────────────────────────────────────
dev_cmd = "npm run dev" if "dev" in scripts else ""
if "next" in deps:
    ready, require_ready, proc = ".next/types .next/dev/types", "1", "next"
elif "vite" in deps:
    ready, require_ready, proc = "", "0", "vite"
else:
    ready, require_ready, proc = "", "0", ("node" if dev_cmd else "")

out = u"""# .gitguards.conf — the project-specific parts of the guards.
# Generated automatically when git-guards was deployed. Edit by hand.
# Empty value = "this project has no such thing", and the matching check stays silent.

# Where session worktrees go. Empty → <repo parent>/<repo name>-wt
GG_WT_DIR=""
GG_BRANCH_PREFIX="wt/"

# Branch that pre-push refuses to delete or rewind
GG_PROTECTED="%(protected)s"

# Test runner on commit. Paths are passed positionally; do not append $@.
GG_TEST_CMD=%(test_cmd)s

# Type check on push. 🔴 Empty means NOBODY checks types.
GG_TYPECHECK_CMD=%(type_cmd)s

# Dev server for a new worktree. Empty → no dev server is started.
GG_DEV_CMD=%(dev_cmd)s
GG_DEV_PORT_BASE=3000
GG_DEV_PORT_ENV="PORT"

# Dev readiness marker: paths whose appearance means "the build has warmed up".
# For Next these are the generated App Router types — without them tsc silently
# checks less and still says "ok".
GG_DEV_READY_GLOBS=%(ready)s
GG_DEV_READY_WAIT=80
# 1 = pre-push refuses while the marker is missing. Set it only if the marker
# really appears on its own; otherwise push becomes impossible.
GG_REQUIRE_DEV_READY=%(require_ready)s

# Part of the dev process name — lets wt-dev.sh recognise an old .wt-dev.pid record (one without .wt-dev.start)
GG_DEV_PROC_MATCH=%(proc)s

# Plan gate (pre-push, policy read from origin): commits of these types — and
# commits adding a file matching GG_PLAN_REQUIRED_NEW — need "Plan: <name>.md"
# with an approved plan. Space-separated.
GG_PLAN_REQUIRED_TYPES="feat"
GG_PLAN_GATE="githooks/plan-gate.sh"
%(plan_new)s
# Tests right after an edit (PostToolUse hook post-edit-tests.sh). Policy read from
# origin. Optional: GG_POST_EDIT_CMD (default GG_TEST_CMD), GG_POST_EDIT_GLOBS,
# GG_POST_EDIT_DEBOUNCE=20, GG_POST_EDIT_REPO_GAP=10, GG_POST_EDIT_MAX=90 (seconds).
%(post_edit)s""" % {
    "protected": protected,
    "test_cmd": json.dumps(test_cmd, ensure_ascii=False),
    "type_cmd": json.dumps(type_cmd, ensure_ascii=False),
    "dev_cmd": json.dumps(dev_cmd, ensure_ascii=False),
    "ready": json.dumps(ready, ensure_ascii=False),
    "require_ready": require_ready,
    "proc": json.dumps(proc, ensure_ascii=False),
    "plan_new": ("GG_PLAN_REQUIRED_NEW=%s\n" % json.dumps(plan_new)) if plan_new else "",
    "post_edit": "GG_POST_EDIT_TESTS=1\n" if test_cmd else "",
}
sys.stdout.buffer.write(out.encode("utf-8"))
sys.stdout.buffer.flush()
