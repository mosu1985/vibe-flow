#!/usr/bin/env bash
# Tests plugins/vibe-flow/scripts/deploy-merge.sh against a fake gh: the merge after one "yes"
# to "Deploy <sha>?" happens only for the approved commit, into the production branch, after CI;
# every refusal merges nothing. Runs in a temp directory; talks to no real repository.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../plugins/vibe-flow/scripts/deploy-merge.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-deploy-merge.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fails=0; total=0; cases=0
ok()  { total=$((total + 1)); printf '  ok   %s\n' "$1"; }
bad() { total=$((total + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$1"; }
SHA=0123456789abcdef0123456789abcdef01234567
OTHER=fedcba9876543210fedcba9876543210fedcba98
TAB="$(printf '\t')"
unset DEPLOY_MERGE_REQUEST        # set only by the cases that test it

# The fake gh: answers from files in $FAKE (<name>.out on stdout, <name>.err on stderr,
# <name>.rc as the exit code, 0 by default) and logs every call. A sequence <name>.1.*,
# <name>.2.*, … is answered in order, the last one repeating. <name>.then is a script run
# with the answer: what happens on the machine while the caller waits.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/log"
reply() {
    local n="$1"
    if [ -f "$FAKE/$1.1.out" ]; then
        local k; k=$(( $(cat "$FAKE/$1.count" 2>/dev/null || echo 0) + 1 ))
        echo "$k" > "$FAKE/$1.count"
        while [ "$k" -gt 1 ] && [ ! -f "$FAKE/$1.$k.out" ]; do k=$((k - 1)); done
        n="$1.$k"
    fi
    [ -f "$FAKE/$n.then" ] && . "$FAKE/$n.then"
    [ -f "$FAKE/$n.err" ] && cat "$FAKE/$n.err" >&2
    [ -f "$FAKE/$n.out" ] && cat "$FAKE/$n.out"
    exit "$(cat "$FAKE/$n.rc" 2>/dev/null || echo 0)"
}
case "$*" in
    "pr list "*)                        reply list ;;
    "pr create "*)                      reply create ;;
    "api repos/{owner}/{repo}/rules/branches/"*) reply rules ;;
    "api repos/{owner}/{repo}/branches/"*"/protection/required_status_checks") reply classic ;;
    "pr checks "*" --json "*)           reply checks-json ;;
    "pr checks "*" --required")         reply checks-required ;;
    "pr checks "*)                      reply checks-all ;;
    "pr merge "*)                       reply merge ;;
    "pr view "*" --json mergeCommit "*) reply merged-commit ;;
    "run list "*)                       # answered per workflow file: runs-<file>
        wf=""; prev=""
        for a in "$@"; do
            case "$a" in --workflow=*) wf="${a#--workflow=}" ;; esac
            [ "$prev" = --workflow ] && wf="$a"; prev="$a"
        done
        reply "runs-$wf" ;;
    *) echo "fake gh: unexpected call: $*" >&2; exit 99 ;;
esac
SH
chmod +x "$TMP/bin/gh"
# A fake admin-only-merge.sh next to a copy of the script: logs its arguments, exit from $FAKE.
mkdir -p "$TMP/scripts"
cp "$SCRIPT" "$TMP/scripts/deploy-merge.sh" 2>/dev/null
cat > "$TMP/scripts/admin-only-merge.sh" <<'SH'
#!/usr/bin/env bash
printf 'admin-only-merge %s\n' "$*" >> "$FAKE/log"
[ -z "${DEPLOY_MERGE_REQUEST:-}" ] || printf 'admin request %s\n' "$DEPLOY_MERGE_REQUEST" >> "$FAKE/log"
[ -f "$FAKE/admin.out" ] && cat "$FAKE/admin.out"
exit "$(cat "$FAKE/admin.rc" 2>/dev/null || echo 0)"
SH

set_reply() { # $1 name, $2 stdout, $3 exit code (optional), $4 stderr (optional)
    printf '%s\n' "$2" > "$FAKE/$1.out"
    if [ -n "${3:-}" ]; then printf '%s\n' "$3" > "$FAKE/$1.rc"; else rm -f "$FAKE/$1.rc"; fi
    if [ -n "${4:-}" ]; then printf '%s\n' "$4" > "$FAKE/$1.err"; else rm -f "$FAKE/$1.err"; fi
}
pr_json() { # $1 base, $2 head ref, $3 head oid → one open PR #7
    printf '[{"number":7,"baseRefName":"%s","headRefName":"%s","headRefOid":"%s","url":"https://example.invalid/pull/7"}]' "$1" "$2" "$3"
}
# The default: an open PR #7 of wt/x into main at the approved commit, required checks green,
# a project with a pull_request workflow.
scenario() {
    cases=$((cases + 1)); FAKE="$TMP/case$cases"; rm -rf "$FAKE"; mkdir -p "$FAKE/work/.github/workflows"; : > "$FAKE/log"
    printf 'on:\n  pull_request:\n' > "$FAKE/work/.github/workflows/test.yml"
    set_reply list "$(pr_json main wt/x "$SHA")"
    set_reply create 'https://example.invalid/pull/7'
    set_reply checks-required "ci${TAB}pass${TAB}1m${TAB}https://example.invalid/1${TAB}"
    set_reply checks-all "ci${TAB}pass${TAB}1m${TAB}https://example.invalid/1${TAB}"
    set_reply merge ''
    set_reply merged-commit 'abcabcabcabcabcabcabcabcabcabcabcabcabca'
    set_reply rules '[]'
    set_reply classic '{"message":"Not Found","status":"404"}' 1 'gh: Not Found (HTTP 404)'
    set_reply checks-json '[{"name":"ci","bucket":"pass"}]'
}
REQ='[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"},{"context":"test"}]}}]'
# DL: a longer deadline for cases that must end on the CI_START refusal, not on exit 3;
# CS=0: refuse a missing run at the first look (keeps those cases fast).
run() { out="$(cd "$FAKE/work" && FAKE="$FAKE" PATH="$TMP/bin:$PATH" DEPLOY_MERGE_POLL=0 DEPLOY_MERGE_CI_START="${CS:-2}" DEPLOY_MERGE_DEADLINE="${DL:-3}" DEPLOY_MERGE_HEAD_WAIT=1 bash "$TMP/scripts/deploy-merge.sh" "$@" 2>&1)"; rc=$?; }
merged() { grep -q '^pr merge' "$FAKE/log" || grep -q '^admin-only-merge' "$FAKE/log"; }
refused() { # $1 test name, $2 substring the reason must contain
    if [ "$rc" = 1 ] && ! merged && printf '%s' "$out" | grep -qF -- "$2"; then
        ok "$1"
    else
        bad "$1 (rc=$rc, merge called: $(merged && echo yes || echo no)): $out"
    fi
}

# GitHub Free, private repository: the branch rules endpoint answers this 403 (verbatim from
# two student reports). The workflows are read from the approved commit, so a Free case is a
# real git repository: free_scenario → wf <file> <content>… → free_commit (sets FREE_SHA and
# the PR at it) → runs <file> <json>… → run wt/x "$FREE_SHA" main.
FREE_403='gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)'
GREEN='[{"status":"completed","conclusion":"success"}]'
free_scenario() {
    scenario; rm -f "$FAKE/work/.github/workflows/test.yml"
    set_reply rules '' 1 "$FREE_403"
    set_reply classic '' 1 "$FREE_403"
}
wf() { printf '%b' "$2" > "$FAKE/work/.github/workflows/$1"; }
free_commit() {
    git -C "$FAKE/work" init -q \
        && git -C "$FAKE/work" add -A \
        && git -C "$FAKE/work" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
               -c core.hooksPath=/dev/null commit -q --allow-empty -m t \
        || { echo "free_commit: git failed" >&2; exit 1; }
    FREE_SHA=$(git -C "$FAKE/work" rev-parse HEAD)
    set_reply list "$(pr_json main wt/x "$FREE_SHA")"
}
runs() { set_reply "runs-$1" "$2"; }
ran_for() { grep -q -- "^run list .*--workflow=$1 " "$FAKE/log"; }
free_merged() { [ "$rc" = 0 ] && grep -qx "pr merge 7 --merge --match-head-commit $FREE_SHA" "$FAKE/log"; }

echo "== usage"
scenario; run wt/x
[ "$rc" = 2 ] && ! merged && ok "one argument → usage, nothing merged" || bad "usage: rc=$rc $out"
scenario; run wt/x 0123abc main
[ "$rc" = 2 ] && ! merged && ok "short sha → usage" || bad "short sha: rc=$rc $out"
scenario; run main "$SHA" main
refused "branch equals the production branch → refused" "production branch"

echo "== merged"
scenario; run wt/x "$SHA" main
[ "$rc" = 0 ] && grep -qx "pr merge 7 --merge --match-head-commit $SHA" "$FAKE/log" \
    && printf '%s' "$out" | grep -qF 'merged' \
    && ok "open PR into main at the approved commit, checks green → merged with --match-head-commit" \
    || bad "happy path: rc=$rc $out"
scenario
printf '[]\n' > "$FAKE/list.1.out"
printf '%s\n' "$(pr_json main wt/x "$SHA")" > "$FAKE/list.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && grep -qx "pr create --fill --base main --head wt/x" "$FAKE/log" && merged \
    && ok "no open PR → created with --base main --head wt/x, then merged" || bad "create: rc=$rc $out"

echo "== the PR is not the approved one"
scenario; set_reply list "$(pr_json staging wt/x "$SHA")"
run wt/x "$SHA" main
refused "open PR into another base → refused" "staging"
scenario; set_reply list "$(pr_json main wt/x "$OTHER")"
run wt/x "$SHA" main
refused "PR head differs from the approved commit → refused" "$OTHER"
scenario; set_reply list '[{"number":7,"baseRefName":"main","headRefName":"wt/x","headRefOid":"'"$SHA"'"},{"number":8,"baseRefName":"staging","headRefName":"wt/x","headRefOid":"'"$SHA"'"}]'
run wt/x "$SHA" main
refused "two open PRs of the branch → refused" "2 open"

echo "== CI"
scenario
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
printf '%s\n' "ci${TAB}pending${TAB}0${TAB}u${TAB}" > "$FAKE/checks-all.1.out"; echo 8 > "$FAKE/checks-all.1.rc"
printf '%s\n' "ci${TAB}pass${TAB}1m${TAB}u${TAB}" > "$FAKE/checks-all.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && [ "$(grep -c '^pr checks 7$' "$FAKE/log")" -ge 2 ] \
    && ok "no required checks, CI running → waits for all checks, merges after green" || bad "wait all: rc=$rc $out"
scenario
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
printf '%s\n' "ci${TAB}fail${TAB}1m${TAB}u${TAB}" > "$FAKE/checks-all.out"; echo 1 > "$FAKE/checks-all.rc"
run wt/x "$SHA" main
refused "no required checks, a check is red → refused with its name" "ci"
scenario
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
: > "$FAKE/checks-all.1.out"; echo 1 > "$FAKE/checks-all.1.rc"; echo "no checks reported on the 'wt/x' branch" > "$FAKE/checks-all.1.err"
printf '%s\n' "ci${TAB}pass${TAB}1m${TAB}u${TAB}" > "$FAKE/checks-all.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ok "checks not created yet → waits for them to appear, then merges" || bad "appear: rc=$rc $out"
scenario
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
set_reply checks-all '' 1 "no checks reported on the 'wt/x' branch"
run wt/x "$SHA" main
refused "pull_request workflow present, checks never appear → refused" "CI"
scenario
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
printf '%s\n' "build${TAB}skipping${TAB}0${TAB}u${TAB}" > "$FAKE/checks-all.1.out"
printf '%s\n' "build${TAB}skipping${TAB}0${TAB}u${TAB}" "ci${TAB}pass${TAB}1m${TAB}u${TAB}" > "$FAKE/checks-all.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && [ "$(grep -c '^pr checks 7$' "$FAKE/log")" -ge 2 ] \
    && ok "only skipped checks so far (pull_request CI) → waits for the real run, then merges" || bad "skipped only: rc=$rc $out"
scenario; rm -rf "$FAKE/work/.github"
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
set_reply checks-all "build${TAB}skipping${TAB}0${TAB}u${TAB}"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ok "only skipped checks and no pull_request CI in the project → merged" || bad "skipped no-ci: rc=$rc $out"
scenario; rm -rf "$FAKE/work/.github"
set_reply checks-required '' 1 "no required checks reported on the 'wt/x' branch"
set_reply checks-all '' 1 "no checks reported on the 'wt/x' branch"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ok "no CI in the project and none reported → merged" || bad "no CI: rc=$rc $out"
scenario
set_reply checks-required "ci${TAB}pending${TAB}0${TAB}u${TAB}" 8
run wt/x "$SHA" main
[ "$rc" = 3 ] && ! merged && ok "required checks still running at the deadline → exit 3, nothing merged" || bad "deadline: rc=$rc $out"
scenario
set_reply checks-required "ci${TAB}fail${TAB}1m${TAB}u${TAB}" 1
run wt/x "$SHA" main
refused "required check red → refused with its name" "ci"

echo "== required contexts from the branch rules"
scenario; set_reply rules "$REQ"
printf '%s\n' '[{"name":"ci","bucket":"pass"}]' > "$FAKE/checks-json.1.out"
printf '%s\n' '[{"name":"ci","bucket":"pass"},{"name":"test","bucket":"pass"}]' > "$FAKE/checks-json.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && [ "$(grep -c -- '--json name,bucket' "$FAKE/log")" -ge 2 ] \
    && ok "a required context not reported yet (--required already green) → waits for it, then merges" || bad "required wait: rc=$rc $out"
scenario; set_reply rules "$REQ"
run wt/x "$SHA" main
[ "$rc" = 3 ] && ! merged && printf '%s' "$out" | grep -qF 'test' \
    && ok "a required context never reports → exit 3 naming it, nothing merged" || bad "required never: rc=$rc $out"
scenario; set_reply rules "$REQ"; set_reply checks-json '[{"name":"ci","bucket":"pass"},{"name":"test","bucket":"fail"}]'
run wt/x "$SHA" main
refused "a required context red → refused with its name" "test"
scenario; set_reply classic '{"strict":false,"contexts":["legacy"],"checks":[{"context":"legacy","app_id":null}]}'
set_reply checks-json '[{"name":"ci","bucket":"pass"},{"name":"legacy","bucket":"skipping"}]'
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ok "classic protection context reported as skipping → counts as green, merged" || bad "classic: rc=$rc $out"
scenario; set_reply rules '' 1 'gh: Forbidden (HTTP 403)'
run wt/x "$SHA" main
refused "branch rules not readable → refused" "rules of branch main"

echo "== the head right after the push"
scenario
printf '%s\n' "$(pr_json main wt/x "$OTHER")" > "$FAKE/list.1.out"
printf '%s\n' "$(pr_json main wt/x "$SHA")" > "$FAKE/list.2.out"
run wt/x "$SHA" main
[ "$rc" = 0 ] && grep -qx "pr merge 7 --merge --match-head-commit $SHA" "$FAKE/log" \
    && ok "GitHub still shows the previous head right after the push → waits, then merges the approved commit" \
    || bad "head lag: rc=$rc $out"
scenario
run wt/x "" main
[ "$rc" = 2 ] && ! merged && ok "empty sha (a variable lost between shell calls) → usage, nothing merged" || bad "empty sha: rc=$rc $out"

echo "== the head moves while waiting"
scenario
printf '%s\n' "$(pr_json main wt/x "$SHA")" > "$FAKE/list.1.out"
printf '%s\n' "$(pr_json main wt/x "$OTHER")" > "$FAKE/list.2.out"
run wt/x "$SHA" main
refused "PR head moved after the checks → refused before the merge" "$OTHER"

echo "== Python on Windows (Git Bash) writes CRLF into a pipe"
mkdir -p "$TMP/crlf"
printf '#!/usr/bin/env bash\nset -o pipefail\n"%s" "$@" | sed "s/$/\\r/"\n' "$(command -v python3)" > "$TMP/crlf/python3"
chmod +x "$TMP/crlf/python3"
scenario; set_reply rules "$REQ"; set_reply checks-json '[{"name":"ci","bucket":"pass"},{"name":"test","bucket":"pass"}]'
out="$(cd "$FAKE/work" && FAKE="$FAKE" PATH="$TMP/crlf:$TMP/bin:$PATH" DEPLOY_MERGE_POLL=0 DEPLOY_MERGE_CI_START=2 DEPLOY_MERGE_DEADLINE=3 DEPLOY_MERGE_HEAD_WAIT=1 bash "$TMP/scripts/deploy-merge.sh" wt/x "$SHA" main 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -qx "pr merge 7 --merge --match-head-commit $SHA" "$FAKE/log" \
    && ok "CRLF from Python → PR fields and required contexts still match, merged" || bad "crlf: rc=$rc $out"

echo "== merge refused by policy"
scenario; set_reply merge '' 1 'GraphQL: base branch policy prohibits the merge'
run wt/x "$SHA" main
[ "$rc" = 0 ] && grep -qx "admin-only-merge 7 $SHA" "$FAKE/log" \
    && ok "policy refusal → admin-only-merge.sh <N> <approved sha>" || bad "admin path: rc=$rc $out"
scenario; set_reply merge '' 1 'GraphQL: base branch policy prohibits the merge'; echo 3 > "$FAKE/admin.rc"
run wt/x "$SHA" main
[ "$rc" = 1 ] && printf '%s' "$out" | grep -qF 'prohibits the merge' \
    && ok "admin-only-merge does not apply → refused with the original reason" || bad "admin rc 3: rc=$rc $out"
scenario; set_reply merge '' 1 'GraphQL: Pull request is not mergeable: conflicts'
run wt/x "$SHA" main
[ "$rc" = 1 ] && ! grep -q '^admin-only-merge' "$FAKE/log" && printf '%s' "$out" | grep -qF 'conflicts' \
    && ok "other merge refusal → refused verbatim, no --admin path" || bad "conflict: rc=$rc $out"

echo "== GitHub Free (private repository): no branch rules, proof by workflow runs"
free_scenario
wf test.yml 'on:\n  pull_request:\n  push:\n    branches: [main]\n'
wf lint.yml 'on: [push]\n'
free_commit; runs test.yml "$GREEN"; runs lint.yml '[{"status":"completed","conclusion":"success"},{"status":"completed","conclusion":"skipped"}]'
run wt/x "$FREE_SHA" main
free_merged && printf '%s' "$out" | grep -qF 'GitHub Free' \
    && grep -qx -- "run list --commit $FREE_SHA --workflow=test.yml --branch wt/x --json status,conclusion --limit 50" "$FAKE/log" \
    && ran_for lint.yml \
    && ok "403 'make this repository public' + every push/pull_request workflow green on the sha → merged with --match-head-commit" \
    || bad "free green: rc=$rc $out"
scenario
run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ! grep -q '^run list' "$FAKE/log" \
    && ok "branch rules readable (not Free) → no workflow-run proof, the old path" || bad "not free: rc=$rc $out"

echo "== other errors of the rules endpoint still refuse"
scenario; set_reply rules '' 1 'gh: Resource not accessible by integration (HTTP 403)'
run wt/x "$SHA" main
refused "403 'Resource not accessible' → refused" "Resource not accessible"
scenario; set_reply rules '' 1 'gh: Upgrade to GitHub Pro to enable this feature. (HTTP 403)'
run wt/x "$SHA" main
refused "403 without 'make this repository public' → refused" "rules of branch main"
scenario; set_reply rules '' 1 'gh: Server Error (HTTP 500)'
run wt/x "$SHA" main
refused "500 → refused" "HTTP 500"
scenario; set_reply rules '' 1 'gh: make this repository public (HTTP 500)'
run wt/x "$SHA" main
refused "the phrase without HTTP 403 → refused" "HTTP 500"

echo "== GitHub Free: red, incomplete or missing runs refuse"
free_scenario
wf test.yml 'on: [push, pull_request]\n'; wf other.yml 'on: push\n'
free_commit; runs test.yml '[{"status":"completed","conclusion":"success"},{"status":"completed","conclusion":"failure"}]'; runs other.yml "$GREEN"
run wt/x "$FREE_SHA" main
refused "Free: another workflow green, a required one failed → refused naming it" "test.yml (failure)"
free_scenario
wf test.yml 'on: push\n'; free_commit
runs test.yml '[{"status":"completed","conclusion":"neutral"}]'
run wt/x "$FREE_SHA" main
refused "Free: a neutral run → refused" "test.yml (neutral)"
free_scenario
wf test.yml 'on: push\n'; free_commit
page=""; for _ in $(seq 50); do page="$page${page:+,}{\"status\":\"completed\",\"conclusion\":\"success\"}"; done
runs test.yml "[$page]"
run wt/x "$FREE_SHA" main
refused "Free: a full page of 50 runs → refused (completeness not proven)" "completeness not proven"
free_scenario
wf test.yml 'on: push\n'; free_commit; runs test.yml "$GREEN"
set_reply checks-required "ext${TAB}fail${TAB}1m${TAB}u${TAB}" 1
run wt/x "$FREE_SHA" main
refused "Free: an external PR check red → refused by the PR-check gate first" "ext"
! grep -q '^run list' "$FAKE/log" && ok "Free: the PR-check gate runs before the workflow-run proof" || bad "gate order: $(cat "$FAKE/log")"
free_scenario
wf test.yml 'on: push\n'; wf deploy.yml 'on:\n  push:\n    paths: [infra/**]\n'
free_commit; runs test.yml "$GREEN"
DL=8 run wt/x "$FREE_SHA" main
refused "Free: a required workflow never gets a run → refused naming it" "deploy.yml"
printf '%s' "$out" | grep -qF "gh pr merge 7 --merge --match-head-commit $FREE_SHA" \
    && [ "$(grep -c -- '--workflow=deploy.yml' "$FAKE/log")" -ge 2 ] \
    && ok "Free: … after waiting CI_START, with the ready manual merge command" || bad "manual command: $out"
free_scenario
wf test.yml 'on: push\n'; free_commit
runs test.yml '[{"status":"completed","conclusion":"skipped"},{"status":"completed","conclusion":"skipped"}]'
CS=0 DL=8 run wt/x "$FREE_SHA" main
refused "Free: only skipped runs → refused" "no successful run of test.yml"
free_scenario
wf test.yml 'on: push\n'; free_commit; set_reply runs-test.yml '' 1 'HTTP 502'
CS=0 DL=8 run wt/x "$FREE_SHA" main
refused "Free: gh run list fails → counts as no runs, refused" "no successful run of test.yml"
free_scenario
wf test.yml 'on: push\n'; free_commit
runs test.yml '[{"status":"in_progress","conclusion":""},{"status":"completed","conclusion":"success"}]'
run wt/x "$FREE_SHA" main
[ "$rc" = 3 ] && ! merged && printf '%s' "$out" | grep -qF 'test.yml' \
    && ok "Free: a run still in progress at the deadline → exit 3 naming it, nothing merged" || bad "free deadline: rc=$rc $out"
free_scenario
wf test.yml 'on: push\n'; free_commit
printf '%s\n' '[{"status":"queued","conclusion":""}]' > "$FAKE/runs-test.yml.1.out"
printf '%s\n' "$GREEN" > "$FAKE/runs-test.yml.2.out"
run wt/x "$FREE_SHA" main
free_merged && [ "$(grep -c -- '--workflow=test.yml' "$FAKE/log")" -ge 2 ] \
    && ok "Free: a queued run → waits, merges once it is green" || bad "free wait: rc=$rc $out"

echo "== GitHub Free: which workflow files must prove themselves"
form=0
for content in 'on: push\n' 'on: [push]\n' 'on:\n  push:\n    branches: [main]\n' '"on": {push: {branches: [main]}}\n' \
               'on:\n  pull_request:\n    types: [opened]\n'; do
    form=$((form + 1))
    free_scenario; wf ci.yml "$content"; free_commit
    CS=0 DL=8 run wt/x "$FREE_SHA" main
    refused "Free: trigger form $form (${content%\\n}) → required" "ci.yml"
done
free_scenario
wf manual.yml '# runs by hand, never on push or pull_request\non:\n  workflow_dispatch:\njobs:\n  a:\n    runs-on: ubuntu-latest  # pull_request\n'
wf test.yml 'on: push\n'
free_commit; runs test.yml "$GREEN"
run wt/x "$FREE_SHA" main
free_merged && ! ran_for manual.yml \
    && ok "Free: a workflow_dispatch-only file (push only in comments) → exempt, merged" || bad "free exempt: rc=$rc $out"
free_scenario; free_commit
run wt/x "$FREE_SHA" main
free_merged && ! grep -q '^run list' "$FAKE/log" \
    && ok "Free: no .github/workflows in the approved commit → merged as a project without CI" || bad "free no ci: rc=$rc $out"
free_scenario
wf test.yml 'on: push\n'; free_commit
wf test.yml 'on:\n  workflow_dispatch:\n'
CS=0 DL=8 run wt/x "$FREE_SHA" main
refused "Free: files are read from the approved commit, not the working tree" "test.yml"
free_scenario
wf test.yml 'on: push\n'; free_commit; runs test.yml "$GREEN"
wf late.yml 'on: push\n'
run wt/x "$FREE_SHA" main
free_merged && ! ran_for late.yml \
    && ok "Free: a workflow only in the working tree (not in the commit) → not required" || bad "free worktree-only: rc=$rc $out"
free_scenario
wf test.yml 'on: push\n'; free_commit; runs test.yml "$GREEN"
out="$(cd "$FAKE/work" && FAKE="$FAKE" PATH="$TMP/crlf:$TMP/bin:$PATH" DEPLOY_MERGE_POLL=0 DEPLOY_MERGE_CI_START=2 DEPLOY_MERGE_DEADLINE=3 DEPLOY_MERGE_HEAD_WAIT=1 bash "$TMP/scripts/deploy-merge.sh" wt/x "$FREE_SHA" main 2>&1)"; rc=$?
free_merged && grep -q -- '--workflow=test.yml --branch' "$FAKE/log" \
    && ok "Free: CRLF from Python → workflow names still match, merged" || bad "free crlf: rc=$rc $out"

echo "== DEPLOY_MERGE_REQUEST: the permission is confirmed right before the merge"
grep -qx '# supports: DEPLOY_MERGE_REQUEST' "$SCRIPT" \
    && ok "the script declares '# supports: DEPLOY_MERGE_REQUEST'" || bad "no '# supports:' line"
# A deploy-checker on PATH must never be called: the scripts take only the one in $HOME.
printf '#!/usr/bin/env bash\necho "deploy-checker from PATH" >> "$FAKE/log"\n' > "$TMP/bin/deploy-checker"
chmod +x "$TMP/bin/deploy-checker"
# The scenario plus a deploy-checker in a temporary HOME: logs its arguments one by one, prints
# confirm.out, exits with confirm.rc.
checker_scenario() {
    scenario; CHECKER="$FAKE/home/.config/vibe-flow/deploy-checker"; mkdir -p "$(dirname "$CHECKER")"
    printf '#!/usr/bin/env bash\nprintf "deploy-checker" >> "$FAKE/log"; printf " [%%s]" "$@" >> "$FAKE/log"; echo >> "$FAKE/log"\n[ -f "$FAKE/confirm.out" ] && cat "$FAKE/confirm.out"\nexit "$(cat "$FAKE/confirm.rc" 2>/dev/null || echo 0)"\n' > "$CHECKER"
    chmod +x "$CHECKER"
}
# The required checks are pending at the first look; the script $1 runs while they are.
while_checks_run() {
    printf '%s\n' "ci${TAB}pending${TAB}0${TAB}u${TAB}" > "$FAKE/checks-required.1.out"; echo 8 > "$FAKE/checks-required.1.rc"
    printf '%s\n' "$1" > "$FAKE/checks-required.1.then"
    printf '%s\n' "ci${TAB}pass${TAB}1m${TAB}u${TAB}" > "$FAKE/checks-required.2.out"
}
request_run() { DEPLOY_MERGE_REQUEST="${REQUEST-41}" HOME="$FAKE/home" run wt/x "$SHA" main; }
path_unused() { ! grep -q 'from PATH' "$FAKE/log"; }
CONFIRM="deploy-checker [confirm] [41] [--branch] [wt/x] [--sha] [$SHA]"

checker_scenario; request_run
[ "$rc" = 0 ] && [ "$(grep -c '^deploy-checker' "$FAKE/log")" = 1 ] && path_unused \
    && [ "$(grep -B1 '^pr merge' "$FAKE/log")" = "$(printf '%s\npr merge 7 --merge --match-head-commit %s' "$CONFIRM" "$SHA")" ] \
    && ok "confirmed → merged; confirm <N> --branch <branch> --sha <sha> is the call right before gh pr merge" \
    || bad "request confirmed: rc=$rc $out $(cat "$FAKE/log")"
checker_scenario; REQUEST='' request_run
[ "$rc" = 0 ] && merged && ! grep -q 'deploy-checker' "$FAKE/log" \
    && ok "empty DEPLOY_MERGE_REQUEST → merged as before, deploy-checker not called" || bad "empty request: rc=$rc $out"
checker_scenario; HOME="$FAKE/home" run wt/x "$SHA" main
[ "$rc" = 0 ] && merged && ! grep -q 'deploy-checker' "$FAKE/log" \
    && ok "no DEPLOY_MERGE_REQUEST, deploy-checker present → merged as before, not called" || bad "no request: rc=$rc $out"
checker_scenario
while_checks_run 'echo 1 > "$FAKE/confirm.rc"; echo "DEPLOY_CHECKER 41 refused the owner said no" > "$FAKE/confirm.out"'
request_run
refused "the permission is revoked while the checks run → refused with the reason, no gh pr merge" "the owner said no"
path_unused && ok "… and the deploy-checker on PATH is not called" || bad "PATH deploy-checker called"
checker_scenario; while_checks_run 'rm -f "$HOME/.config/vibe-flow/deploy-checker"'; request_run
refused "deploy-checker switched off (removed) while the checks run → refused, no gh pr merge" "deploy-checker"
path_unused && ok "… and the deploy-checker on PATH is not called instead" || bad "PATH deploy-checker called"
if [ -x "$TMP/bin/gh" ] && : > "$TMP/noexec" && [ ! -x "$TMP/noexec" ]; then   # Git Bash has no exec bit
    checker_scenario; chmod -x "$CHECKER"; request_run
    refused "deploy-checker not executable → refused" "deploy-checker"
fi
checker_scenario; echo 3 > "$FAKE/confirm.rc"; request_run
refused "confirm exits 3 → refused with exit 1, not 'checks still running'" "not confirmed"
checker_scenario; REQUEST='41 --help' request_run
refused "a malformed request number → refused" "DEPLOY_MERGE_REQUEST"
! grep -q 'deploy-checker' "$FAKE/log" && ok "… without calling deploy-checker" || bad "malformed request reached deploy-checker"
checker_scenario; DEPLOY_MERGE_REQUEST=41 HOME='' run wt/x "$SHA" main
refused "HOME empty → refused" "deploy-checker"
checker_scenario; set_reply merge '' 1 'GraphQL: base branch policy prohibits the merge'; request_run
[ "$rc" = 0 ] && grep -qx "admin-only-merge 7 $SHA" "$FAKE/log" && grep -qx 'admin request 41' "$FAKE/log" \
    && ok "policy refusal → admin-only-merge.sh gets DEPLOY_MERGE_REQUEST through the environment" || bad "request to admin: rc=$rc $out"

echo
echo "deploy-merge: $((total - fails)) of $total passed"
[ "$fails" = 0 ]
