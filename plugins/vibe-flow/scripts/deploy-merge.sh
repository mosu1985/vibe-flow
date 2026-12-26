#!/usr/bin/env bash
# deploy-merge.sh — the merge half of one "yes" to "Deploy <sha>? (push <branch> + merge into
# <production branch>)". Run from the project tree AFTER the approved commit has been pushed to
# <branch>. Called by the vibe-flow:push-to-production agent; the checks live here, in code,
# because a list of steps in an agent's text is easy to skip.
#
#   cd <worktree> && bash deploy-merge.sh <branch> <approved full sha> [<production branch>]
#
# <production branch> defaults to origin/HEAD → main → master (the same base release-gate uses).
#   1. The PR: exactly one open PR of <branch> from this repository; it must target the production
#      branch and its head must be the approved commit. No open PR → one is created
#      (--base <production> --head <branch>).
#   2. CI on that commit: required checks first — and every context the branch rules require must
#      have reported green, not only those already reported; when none are required, every check,
#      none red.
#      When nothing is reported yet but the project has a pull_request workflow, wait up to
#      DEPLOY_MERGE_CI_START seconds for the checks to appear — then refuse ("CI did not start").
#      GitHub Free, private repository: the branch rules endpoint answers 403 "…make this
#      repository public…", so there are no rules to read. Then every workflow file of the
#      approved commit that mentions push or pull_request (outside comments) must have runs on
#      the commit from <branch>: all completed, only success/skipped, at least one success.
#      A file with no successful run within DEPLOY_MERGE_CI_START seconds (a paths filter, a
#      disabled workflow) is refused with the manual merge command.
#   3. The PR is read again (the head may have moved while waiting) and merged with
#      --match-head-commit <approved sha>. A refusal "base branch policy prohibits the merge"
#      (a main-admin-only ruleset) goes to admin-only-merge.sh <N> <approved sha>.
#
# Exit codes: 0 merged · 3 checks still running at the deadline, nothing merged: run again with
# the same arguments · 1 refused or failed (one line saying why) · 2 usage.
# Waits (seconds) can be tuned through the environment; a malformed value fails closed (deadline 0):
# DEPLOY_MERGE_DEADLINE (480: with the head wait and the merge it stays under the agent's 600 s Bash timeout), DEPLOY_MERGE_CI_START (60),
# DEPLOY_MERGE_HEAD_WAIT (30: GitHub updates a PR's head a few seconds after the push),
# DEPLOY_MERGE_POLL (15).
# Not awaited when nothing is required: CI that runs only on `push` (no pull_request trigger) and has
# reported nothing yet. Required contexts are always awaited (step 2).
#
# DEPLOY_MERGE_REQUEST=<N> (optional): this merge goes under permission <N> of a deploy checker, not
# under a quoted "yes". The checks above may take minutes, and the permission can be withdrawn
# meanwhile, so right before `gh pr merge` the script asks
#   "$HOME/.config/vibe-flow/deploy-checker" confirm <N> --branch <branch> --sha <sha>
# Any non-zero code, or no such executable file → refused, exit 1, nothing merged. Only that path
# is used, never PATH. admin-only-merge.sh inherits the variable and asks again before its own
# merge. Unset or empty: nothing is asked. The next line tells callers this version can do it:
# supports: DEPLOY_MERGE_REQUEST
set -u
ME="$(basename "$0")"
HERE="$(cd "$(dirname "$0")" && pwd)"
DEADLINE="${DEPLOY_MERGE_DEADLINE:-480}"
CI_START="${DEPLOY_MERGE_CI_START:-60}"
HEAD_WAIT="${DEPLOY_MERGE_HEAD_WAIT:-30}"
POLL="${DEPLOY_MERGE_POLL:-15}"
for v in "$DEADLINE" "$CI_START" "$HEAD_WAIT" "$POLL"; do case "$v" in ''|*[!0-9]*) DEADLINE=0 ;; esac; done

usage() { printf 'usage: %s <branch> <approved full sha> [<production branch>]\n' "$ME" >&2; exit 2; }
refuse() { printf '%s: refused — %s\n' "$ME" "$1"; exit 1; }
oneline() { tr '\n' ' ' | sed 's/  */ /g; s/ $//' | cut -c1-300; }
# The last look at the permission before a merge (DEPLOY_MERGE_REQUEST above); refuses unless the
# checker says yes. admin-only-merge.sh carries the same function: each script runs on its own.
confirm_request() { # $1 branch, $2 sha that are about to be merged
    local request="${DEPLOY_MERGE_REQUEST:-}" checker="${HOME:-}/.config/vibe-flow/deploy-checker" said code
    [ -n "$request" ] || return 0
    case "$request" in *[!0-9]*) refuse "DEPLOY_MERGE_REQUEST is not a request number" ;; esac
    [ -n "${HOME:-}" ] && [ -f "$checker" ] && [ -x "$checker" ] \
        || refuse "request $request not confirmed: no executable $checker"
    said=$("$checker" confirm "$request" --branch "$1" --sha "$2" < /dev/null 2>&1); code=$?
    [ "$code" = 0 ] || refuse "request $request not confirmed (exit $code): $(printf '%s' "$said" | oneline)"
}

[ $# -ge 2 ] && [ $# -le 3 ] || usage
branch="$1"; sha="$2"; base="${3:-}"
[ -n "$branch" ] || usage
case "$sha" in ''|*[!0-9a-f]*) usage ;; esac
[ "${#sha}" -eq 40 ] || usage

PY=""
for p in python3 python; do    # the Microsoft Store alias fails this and is skipped
    if command -v "$p" >/dev/null 2>&1 && "$p" -I -c 'import sys; sys.exit(sys.version_info < (3, 6))' >/dev/null 2>&1; then
        PY="$p"; break
    fi
done
[ -n "$PY" ] || refuse "python3 not found"
T="$(mktemp -d "${TMPDIR:-/tmp}/deploy-merge.XXXXXX")" || refuse "no temp directory"
trap 'rm -rf "$T"' EXIT

if [ -z "$base" ]; then
    base="$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null)"; base="${base#origin/}"
    if [ -z "$base" ] || [ "$base" = HEAD ] || [ "$base" = origin/HEAD ]; then
        base=""
        for b in main master; do
            git ls-remote --exit-code --heads origin "$b" > /dev/null 2>&1 && { base="$b"; break; }
        done
    fi
    [ -n "$base" ] || refuse "production branch not found (origin/HEAD, main, master)"
fi
[ "$branch" != "$base" ] || refuse "the branch is the production branch $base — a deploy goes through a PR"

# 1. The one open PR of the branch: number, url; refuses on anything but the approved one.
pr() {
    gh pr list --head "$branch" --state open --json number,baseRefName,headRefName,headRefOid,url,isCrossRepository \
        > "$T/list" 2> "$T/err" || refuse "PRs of $branch not readable: $(oneline < "$T/err")"
    "$PY" -I - "$T/list" > "$T/list.out" 2> /dev/null <<'PY' || refuse "PRs of $branch not readable: unexpected response"
import json, sys
d = json.load(open(sys.argv[1]))
if not isinstance(d, list):
    raise SystemExit(2)
print(len(d))
for p in d[:1]:
    for k in ("number", "baseRefName", "headRefName", "headRefOid", "url"):
        print(p.get(k, ""))
    print("cross" if p.get("isCrossRepository") else "same")
PY
    { read -r count; read -r n; read -r pbase; read -r phead; read -r poid; read -r url; read -r cross; } < <(tr -d '\r' < "$T/list.out")
    case "$count" in
        0) n=""; return 0 ;;
        1) ;;
        *) refuse "$count open PRs of $branch — a deploy needs exactly one" ;;
    esac
    case "$n" in ''|*[!0-9]*) refuse "PR of $branch: no number in the response" ;; esac
    [ "$cross" = same ] || refuse "PR #$n of $branch comes from a fork"
    [ "$phead" = "$branch" ] || refuse "PR #$n head branch is $phead, not $branch"
    [ "$pbase" = "$base" ] || refuse "open PR #$n of $branch targets $pbase, not $base — close it or retarget it first"
    [ "$poid" = "$sha" ] || head_moved=1
}
# The PR, waiting up to HEAD_WAIT seconds for its head to become the approved commit (right after a
# push GitHub may still show the previous head); anything else is refused at once by pr().
pr_at_sha() {
    local start=$SECONDS
    while :; do
        head_moved=0; pr
        [ -z "$n" ] || [ "$head_moved" = 0 ] && return 0
        [ $((SECONDS - start)) -lt "$HEAD_WAIT" ] \
            || refuse "PR #$n head is $poid, approved $sha — a new \"yes\" is needed for the new commit"
        sleep "$POLL"
    done
}

pr_at_sha
if [ -z "$n" ]; then
    gh pr create --fill --base "$base" --head "$branch" > "$T/create" 2> "$T/err" \
        || refuse "PR not created: $(oneline < "$T/err")"
    pr_at_sha
    [ -n "$n" ] || refuse "PR of $branch created but not found: $(oneline < "$T/create")"
fi

# 2. CI on the approved commit. gh pr checks: 0 green, 8 pending, 1 red or nothing reported
# (the message is on stderr, the table of check names on stdout).
not_green() {
    local names
    names=$(awk -F'\t' '$2=="fail"||$2=="cancel"||$2=="pending"{print $1}' "$T/c.out" | sort -u | paste -s -d, - | sed 's/,/, /g')
    refuse "checks not green on PR #$n: ${names:-$(oneline < "$T/c.err")}"
}
wait_checks() { # $@ extra flags → 0 green · 4 none required · 5 none reported; red → refuse; deadline → exit 3
    while :; do
        gh pr checks "$n" "$@" > "$T/c.out" 2> "$T/c.err"; crc=$?
        case "$crc" in
            0) # only skipped checks while the project has pull_request CI: the real runs may not
               # exist yet (a pull_request run of skipped jobs lands before the push run)
               if [ $# = 0 ] && has_pr_ci && [ -s "$T/c.out" ] \
                   && awk -F'\t' '$2!="skipping"{f=1} END{exit f}' "$T/c.out"; then   # all skipped
                   return 5
               fi
               return 0 ;;
            8) if [ "$SECONDS" -ge "$DEADLINE" ]; then
                   printf '%s: checks still running on PR #%s (%s) after %ss — nothing merged; run again with the same arguments\n' "$ME" "$n" "$sha" "$SECONDS"
                   exit 3
               fi
               sleep "$POLL" ;;
            *) grep -qi 'no required checks reported' "$T/c.err" && return 4
               grep -qi 'no checks reported' "$T/c.err" && return 5
               not_green ;;
        esac
    done
}
has_pr_ci() {
    local root; root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    grep -qs 'pull_request' "$root"/.github/workflows/*.yml "$root"/.github/workflows/*.yaml
}

wait_checks --required; r=$?
if [ "$r" != 0 ]; then
    start=$SECONDS
    while :; do
        wait_checks; r=$?
        [ "$r" = 0 ] && break
        has_pr_ci || break   # no CI in the project and nothing reported: nothing to wait for
        [ $((SECONDS - start)) -lt "$CI_START" ] \
            || refuse "CI did not start on PR #$n within ${CI_START}s, though .github/workflows has a pull_request trigger"
        sleep "$POLL"
    done
fi

# Every context the branch rules require must report green: `--required` above sees only the ones
# that have already reported, and right after a push a required check may not exist yet.
free_plan=0
if ! gh api "repos/{owner}/{repo}/rules/branches/$base" --paginate > "$T/rules" 2> "$T/err"; then
    # Only this exact refusal means "no rules on this plan"; any other error stays a refusal.
    grep -qF 'HTTP 403' "$T/err" && grep -qF 'make this repository public' "$T/err" \
        || refuse "rules of branch $base not read: $(oneline < "$T/err")"
    free_plan=1; echo '[]' > "$T/rules"
    printf '%s: branch rules are not available (GitHub Free, private repository) — checking the workflow runs on %s instead\n' "$ME" "$sha"
fi
gh api "repos/{owner}/{repo}/branches/$base/protection/required_status_checks" > "$T/classic" 2> /dev/null || echo '{}' > "$T/classic"
"$PY" -I - "$T/rules" "$T/classic" > "$T/need" 2> /dev/null <<'PY' || refuse "rules of branch $base not readable: unexpected response"
import json, sys
need = set()
raw = open(sys.argv[1]).read().strip() or "[]"
dec, i, rules = json.JSONDecoder(), 0, []
while i < len(raw):                      # --paginate may print several JSON arrays back to back
    part, i = dec.raw_decode(raw, i)
    rules += part if isinstance(part, list) else []
    while i < len(raw) and raw[i].isspace():
        i += 1
for r in rules:
    if isinstance(r, dict) and r.get("type") == "required_status_checks":
        for c in (r.get("parameters") or {}).get("required_status_checks") or []:
            if c.get("context"):
                need.add(c["context"])
try:
    classic = json.load(open(sys.argv[2]))
    need.update(classic.get("contexts") or [])
    need.update(c.get("context") for c in classic.get("checks") or [] if c.get("context"))
except Exception:
    pass
print("\n".join(sorted(need)))
PY
tr -d '\r' < "$T/need" > "$T/need.u" && mv "$T/need.u" "$T/need"   # CRLF from Python on Windows
if [ -s "$T/need" ]; then
    while :; do
        gh pr checks "$n" --json name,bucket > "$T/cj" 2> "$T/err" || [ -s "$T/cj" ] || : > "$T/cj"
        state=$("$PY" -I - "$T/cj" "$T/need" 2> /dev/null <<'PY'
import json, sys
try:
    got = {}
    for c in json.load(open(sys.argv[1])):
        got.setdefault(c.get("name"), set()).add(c.get("bucket"))
except Exception:
    got = {}
need = [l for l in open(sys.argv[2]).read().split("\n") if l]
red = [c for c in need if got.get(c, set()) & {"fail", "cancel"}]
wait = [c for c in need if c not in red and not (got.get(c) and got.get(c) <= {"pass", "skipping"})]
print("red " + ", ".join(red) if red else ("wait " + ", ".join(wait) if wait else "green"))
PY
)
        state=${state//$'\r'/}
        case "$state" in
            green) break ;;
            red\ *) refuse "required check(s) not green on PR #$n: ${state#red }" ;;
            *) if [ "$SECONDS" -ge "$DEADLINE" ]; then
                   printf '%s: required check(s) %s not green yet on PR #%s (%s) after %ss — nothing merged; run again with the same arguments\n' "$ME" "${state#wait }" "$n" "$sha" "$SECONDS"
                   exit 3
               fi
               sleep "$POLL" ;;
        esac
    done
fi

# GitHub Free: no branch rules name the required checks, and the PR checks above may be only the
# ones that have registered so far. So each workflow file the approved commit runs on push or
# pull_request must prove itself by its runs on that commit.
RUN_LIMIT=50   # a full page means more runs may exist unseen: completeness not proven → refuse

# The workflow files of $sha that mention push or pull_request outside comments → $T/wf.need, one
# name per line. Read from the approved commit, not the working tree, blob by id (never <rev>:<path>,
# which Git Bash rewrites). A false match only costs a refusal with the manual command.
free_required_workflows() {
    local mode obj name i=0
    git ls-tree --full-tree -z "$sha" -- .github/workflows/ > "$T/wf.ls" 2> "$T/err" \
        || refuse "workflow files of $sha not readable: $(oneline < "$T/err")"
    "$PY" -I - "$T/wf.ls" > "$T/wf.list" 2> /dev/null <<'PY' || refuse "workflow files of $sha not readable: unexpected entry"
import sys
for entry in open(sys.argv[1], "rb").read().split(b"\0"):
    if not entry:
        continue
    meta, tab, path = entry.partition(b"\t")
    mode, kind, obj = meta.decode("ascii").split(" ")
    name = path.decode("utf-8").rsplit("/", 1)[-1]
    if kind != "blob" or not name.lower().endswith((".yml", ".yaml")):
        continue
    if not tab or any(c in name for c in "\t\r\n"):
        raise SystemExit(2)
    print(mode + "\t" + obj + "\t" + name)
PY
    : > "$T/wf.idx"
    while IFS=$'\t' read -r mode obj name; do
        i=$((i + 1))
        git cat-file blob "$obj" > "$T/wf.$i" 2> "$T/err" \
            || refuse "workflow $name of $sha not readable: $(oneline < "$T/err")"
        printf '%s\t%s\t%s\n' "$i" "$mode" "$name" >> "$T/wf.idx"
    done < <(tr -d '\r' < "$T/wf.list")
    "$PY" -I - "$T" > "$T/wf.need" 2> /dev/null <<'PY' || refuse "workflow files of $sha not readable: unexpected content"
import os, re, sys
d = sys.argv[1]
trigger = re.compile(r"(?<![A-Za-z0-9_])(push|pull_request)(?![A-Za-z0-9_])")
comment = re.compile(r"(^|\s)#.*")
for line in open(os.path.join(d, "wf.idx")).read().split("\n"):
    if not line:
        continue
    i, mode, name = line.split("\t", 2)
    text = open(os.path.join(d, "wf." + i), "rb").read().decode("utf-8", "replace")
    code = "\n".join(comment.sub(r"\1", l) for l in text.splitlines())
    if mode == "120000" or trigger.search(code):   # a symlink cannot be read here: required
        print(name)
PY
    tr -d '\r' < "$T/wf.need" > "$T/wf.need.u" && mv "$T/wf.need.u" "$T/wf.need"   # CRLF from Python on Windows
}

# Runs of every required workflow on $sha from $branch: all completed, only success/skipped, at
# least one success. Red or a full page → refuse; still running → wait up to DEADLINE (exit 3); no
# successful run yet → wait up to CI_START from here, then refuse with the manual merge command.
free_ci_proof() {
    local start=$SECONDS name i red full none wait cmd
    free_required_workflows
    [ -s "$T/wf.need" ] || return 0   # nothing runs on push/pull_request: a project without CI
    cmd="gh pr merge $n --merge --match-head-commit $sha"
    while :; do
        i=0; : > "$T/runs.idx"
        while IFS= read -r name; do
            i=$((i + 1))
            # a gh error counts as no runs: fail-closed through the CI_START refusal;
            # --workflow=<file>: a file name starting with "-" must not read as a flag
            gh run list --commit "$sha" --workflow="$name" --branch "$branch" --json status,conclusion \
                --limit "$RUN_LIMIT" < /dev/null > "$T/runs.$i" 2> /dev/null || : > "$T/runs.$i"
            printf '%s\t%s\n' "$i" "$name" >> "$T/runs.idx"
        done < "$T/wf.need"
        "$PY" -I - "$T" "$RUN_LIMIT" > "$T/runs.out" 2> /dev/null <<'PY' || refuse "workflow runs on $sha not readable: unexpected response"
import json, os, sys
d, limit = sys.argv[1], int(sys.argv[2])
red, full, none, wait = [], [], [], []
for line in open(os.path.join(d, "runs.idx")).read().split("\n"):
    if not line:
        continue
    i, name = line.split("\t", 1)
    try:
        runs = json.load(open(os.path.join(d, "runs." + i)))
    except Exception:
        runs = []
    if not isinstance(runs, list) or not all(isinstance(r, dict) for r in runs):
        runs = []
    if len(runs) >= limit:
        full.append(name)
        continue
    done = [str(r.get("conclusion") or "") for r in runs if r.get("status") == "completed"]
    bad = sorted(set(c for c in done if c not in ("success", "skipped")))
    if bad:
        red.append("%s (%s)" % (name, ", ".join(c or "no conclusion" for c in bad)))
    elif len(done) < len(runs):
        wait.append(name)
    elif "success" not in done:
        none.append(name)
for group in (red, full, none, wait):
    print(", ".join(group))
PY
        { read -r red; read -r full; read -r none; read -r wait; } < <(tr -d '\r' < "$T/runs.out")
        [ -z "$red" ] || refuse "workflow run(s) not green on $sha: $red"
        [ -z "$full" ] || refuse "completeness not proven: $full has $RUN_LIMIT or more runs on $sha — check them, then merge by hand: $cmd"
        if [ -n "$none" ] && [ $((SECONDS - start)) -ge "$CI_START" ]; then
            refuse "no successful run of $none on $sha from $branch within ${CI_START}s (a paths filter, a disabled workflow?) — if that is expected, merge by hand: $cmd"
        fi
        [ -n "$none$wait" ] || return 0
        if [ "$SECONDS" -ge "$DEADLINE" ]; then
            printf '%s: workflow run(s) %s not finished on %s after %ss — nothing merged; run again with the same arguments\n' \
                "$ME" "$wait${wait:+${none:+, }}$none" "$sha" "$SECONDS"
            exit 3
        fi
        sleep "$POLL"
    done
}

[ "$free_plan" = 0 ] || free_ci_proof

# 3. Read the PR again (the head may have moved while waiting) and the permission, if the merge
# goes under one, then merge pinned to the commit.
pr_at_sha
[ -n "$n" ] || refuse "the PR of $branch is no longer open"
confirm_request "$branch" "$sha"
if gh pr merge "$n" --merge --match-head-commit "$sha" > "$T/m.out" 2> "$T/m.err"; then
    how=""
elif grep -q 'base branch policy prohibits the merge' "$T/m.err"; then
    out=$(bash "$HERE/admin-only-merge.sh" "$n" "$sha" 2>&1); arc=$?
    case "$arc" in
        0) how=" ($(printf '%s' "$out" | tail -1))" ;;
        3) refuse "merge of PR #$n refused: $(oneline < "$T/m.err")" ;;
        *) refuse "$(printf '%s' "$out" | tail -1)" ;;
    esac
else
    refuse "merge of PR #$n refused: $(oneline < "$T/m.err")"
fi
mc=$(gh pr view "$n" --json mergeCommit --jq .mergeCommit.oid 2>/dev/null)
printf '%s: merged — PR #%s %s → %s, commit %s, merge commit %s%s\n' "$ME" "$n" "$url" "$base" "$sha" "${mc:-?}" "$how"
