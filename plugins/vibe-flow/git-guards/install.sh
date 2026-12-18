#!/usr/bin/env bash
# install.sh [path-to-project] — deploy git-guards into a project.
#
# Copies the canonical files, detects the stack, writes .gitguards.conf,
# installs the hooks outside the working tree and runs the acceptance tests.
# Idempotent: a rerun updates the files and does NOT touch an existing
# .gitguards.conf (a human edits it).
set -eu

# ── OS gate: stop before touching anything ──────────────────────────────────
# Native Windows through Git for Windows (Git Bash, uname MINGW*) is supported — it
# is also the shell Claude Code runs hooks with there. MSYS2 and Cygwin shells bring
# their own POSIX Python and path rules and are not tested: they stop. There is no
# switch to force them through (the old override variable is gone).
case "$(uname -s 2>/dev/null)" in
  MSYS*|CYGWIN*)
    cat >&2 <<'TXT'

🔴 This shell (MSYS2 / Cygwin) is not supported: use Git for Windows (Git Bash) or WSL 2.
   Git Bash: install Git for Windows and Python 3.9+ from python.org (not the
   Microsoft Store alias), open Claude Code from it and run /vibe-flow:init again.
   The plugin's agents and skills work without this step.
TXT
    exit 1 ;;
esac

GG="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Path and Python helpers of the kit: gg_path / gg_is_abs (Windows spells one
# directory C:/…, /c/… and C:\…) and gg_python (the first real Python 3.9+).
. "$GG/files/scripts/git-guards/paths.sh"
. "$GG/files/scripts/git-guards/pyenv.sh"
TARGET="${1:-$PWD}"
TARGET="$(cd "$TARGET" && pwd -P)"

say()  { printf '  %s\n' "$*"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die()  { printf '\n🔴 %s\n' "$*" >&2; exit 1; }

gg_python || die "Python 3.9+ is required (see above) — install it and run again"

# ── 0. Target checks ─────────────────────────────────────────────────────────
git -C "$TARGET" rev-parse --git-dir >/dev/null 2>&1 || die "$TARGET is not a git repository"
# Both paths are physical and resolved from TARGET: --git-common-dir can be relative
# (".git"), and a `cd` from the caller's directory used to land in a different repository.
GITDIR=$(cd "$(git -C "$TARGET" rev-parse --absolute-git-dir)" && pwd -P)
COMMON=$(cd "$TARGET" && cd "$(git rev-parse --git-common-dir)" && pwd -P)
[ "$GITDIR" = "$COMMON" ] || die "this is a linked worktree. Install into the main working tree: $COMMON/.."
TOP=$(git -C "$TARGET" rev-parse --show-toplevel)
# Normalized: git prints C:/… on Windows while `pwd -P` says /c/… — one directory.
[ "$(gg_path "$TOP")" = "$(gg_path "$TARGET")" ] || die "run from the repository root ($TOP)"

head_ "Target: $TARGET"

# ── Acceptance — FIRST, before anything in the project changes ──────────────
# The suite runs only in temporary repositories. On native Windows it takes up to ~45
# minutes: a failure there used to come AFTER the hooks were switched on and left a
# half-installed project whose guard got in the way of removing it. Now a failed or
# interrupted acceptance leaves the project untouched.
# It runs from a temporary copy laid out like a project (scripts/, githooks/,
# .claude/hooks/) — the same scope as the old in-project run. NOT from the kit
# directory: there the suite also runs the kit-repository sections, and the plugin
# cache is not a git checkout (`git check-attr` there fails every install).
ACC_LOG="/tmp/gg-accept.log"
head_ "Acceptance (temporary repositories — nothing in the project changes yet)"
say "full log: $ACC_LOG — native Windows: up to ~45 minutes; sections and failures below"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/gg-accept.XXXXXX")
mkdir -p "$STAGE/scripts/git-guards" "$STAGE/githooks" "$STAGE/.claude/hooks"
for f in "$GG"/files/scripts/*; do [ -f "$f" ] && cp "$f" "$STAGE/scripts/"; done
for f in "$GG"/files/scripts/git-guards/*; do [ -f "$f" ] && cp "$f" "$STAGE/scripts/git-guards/"; done
for f in "$GG"/files/githooks/*; do [ -f "$f" ] && cp "$f" "$STAGE/githooks/"; done
for f in "$GG"/files/claude/hooks/*; do [ -f "$f" ] && cp "$f" "$STAGE/.claude/hooks/"; done
chmod +x "$STAGE"/scripts/* "$STAGE"/scripts/git-guards/*.sh "$STAGE"/scripts/git-guards/verify_staged.py \
    "$STAGE"/githooks/* "$STAGE"/.claude/hooks/*.sh 2>/dev/null || :     # the same modes as step 1
unset GG_SUITE_ONLY            # a caller's value must not shorten the acceptance
bash "$STAGE/scripts/test-git-guards.sh" 2>&1 | tee "$ACC_LOG" \
    | awk '/^== /{n++; printf "  [%d] %s\n", n, substr($0, 4); fflush()} /^  FAIL - /{print "  " $0; fflush()}'
ACC_RC=${PIPESTATUS[0]}
rm -rf "${STAGE:?}"
if [ "$ACC_RC" = 0 ]; then
    tail -3 "$ACC_LOG" | sed 's/^/  /'
    say "✅ acceptance passed"
else
    tail -25 "$ACC_LOG" | sed 's/^/  /'
    die "acceptance FAILED — nothing in the project was changed. Log: $ACC_LOG"
fi

# ── 1. Copy files ────────────────────────────────────────────────────────────
head_ "1. Files"
mkdir -p "$TARGET/scripts" "$TARGET/githooks" "$TARGET/.claude/hooks"
for f in "$GG"/files/scripts/*; do
    [ -f "$f" ] || continue                      # the git-guards subdirectory is handled separately
    n=$(basename "$f")
    if [ -f "$TARGET/scripts/$n" ] && cmp -s "$f" "$TARGET/scripts/$n"; then
        say "= scripts/$n"
    else
        cp "$f" "$TARGET/scripts/$n"; chmod +x "$TARGET/scripts/$n"; say "+ scripts/$n"
    fi
done

# 🔴 scripts/git-guards/ is not "extra utilities", it is a dependency:
# git-safe-commit.sh calls verify_staged.py and consumer-warn.sh, and the harness hook
# imports shell_segments.py. Copying only the *.sh files would produce a kit
# that installs without errors and fails on the very first commit.
mkdir -p "$TARGET/scripts/git-guards"
for f in "$GG"/files/scripts/git-guards/*; do
    [ -f "$f" ] || continue     # e.g. __pycache__ left by a direct test run in a checkout
    n=$(basename "$f"); cp "$f" "$TARGET/scripts/git-guards/$n"
    case "$n" in *.sh|verify_staged.py) chmod +x "$TARGET/scripts/git-guards/$n";; esac
    say "+ scripts/git-guards/$n"
done
for f in "$GG"/files/githooks/*; do
    n=$(basename "$f"); cp "$f" "$TARGET/githooks/$n"; chmod +x "$TARGET/githooks/$n"; say "+ githooks/$n"
done
for f in "$GG"/files/claude/hooks/*; do
    n=$(basename "$f"); cp "$f" "$TARGET/.claude/hooks/$n"
    case "$n" in *.sh) chmod +x "$TARGET/.claude/hooks/$n";; esac
    say "+ .claude/hooks/$n"
done

# ── 2. Configuration ─────────────────────────────────────────────────────────
head_ "2. Configuration"
if [ -f "$TARGET/.gitguards.conf" ]; then
    say "= .gitguards.conf already exists — leaving it alone"
else
    # Through a temp file: a failed detect must not leave an empty or partial
    # config that the "already exists" check above would keep on every rerun.
    "$GG_PY" "$GG/detect.py" "$TARGET" > "$TARGET/.gitguards.conf.tmp" \
        || { rm -f "$TARGET/.gitguards.conf.tmp"; die "stack detection failed (detect.py) — nothing written"; }
    mv "$TARGET/.gitguards.conf.tmp" "$TARGET/.gitguards.conf"
    say "+ .gitguards.conf created from stack auto-detection:"
    grep -E '^GG_' "$TARGET/.gitguards.conf" | sed 's/^/      /'
fi

# ── Activation window (steps 3–5): undone if it does not finish ─────────────
# Steps 3–5 switch the protection on: Claude hook registration, .gitattributes, git
# hooks, self-test. If they do not all finish (an error, Ctrl-C, a closed session),
# the trap below puts back exactly what THIS run switched on — and nothing else: a
# monitorex-hooks directory or a core.hooksPath that existed before this run stays,
# so a failed update never turns off a working protection. The copied files (step 1)
# and .gitguards.conf stay; without the registration they are inactive.
SNAP=$(mktemp -d "${TMPDIR:-/tmp}/gg-install.XXXXXX")
snap() {   # $1 = key, $2 = path → a copy, or a marker that it was absent
    if [ -f "$2" ]; then cp -p "$2" "$SNAP/$1"; else : > "$SNAP/$1.absent"; fi
}
after() { [ -f "$2" ] && cp -p "$2" "$SNAP/$1.after"; return 0; }   # what this run wrote
snap settings "$TARGET/.claude/settings.json"
snap attrs "$TARGET/.gitattributes"
snap ignore "$TARGET/.gitignore"
snap exclude "$COMMON/info/exclude"
HOOKS_EXISTED=0; [ -e "$COMMON/monitorex-hooks" ] && HOOKS_EXISTED=1
HP_SET=0; HP_OLD=""
if HP_OLD=$(git -C "$TARGET" config --local --get core.hooksPath 2>/dev/null); then HP_SET=1; fi
ls -A "$TARGET" > "$SNAP/top" 2>/dev/null || :

ACTIVATING=0; INSTALL_OK=0; ROLLED_BACK=0
restore() {   # $1 = key, $2 = path
    if [ -f "$SNAP/$1.after" ] && ! cmp -s "$2" "$SNAP/$1.after"; then
        say "! $2 changed after this run wrote it — left as is"; return 0
    fi
    if [ -f "$SNAP/$1.absent" ]; then rm -f "$2"; else cp -p "$SNAP/$1" "$2"; fi
}
rollback() {
    [ "$ACTIVATING" = 1 ] && [ "$INSTALL_OK" != 1 ] && [ "$ROLLED_BACK" != 1 ] || return 0
    ROLLED_BACK=1
    set +e
    printf '\n🔙 The install did not finish — undoing what this run switched on:\n' >&2
    restore settings "$TARGET/.claude/settings.json"
    restore attrs "$TARGET/.gitattributes"
    restore ignore "$TARGET/.gitignore"
    restore exclude "$COMMON/info/exclude"
    if [ "$HP_SET" = 1 ]; then
        git -C "$TARGET" config --local core.hooksPath "$HP_OLD"
    elif git -C "$TARGET" config --local --get core.hooksPath >/dev/null 2>&1; then
        git -C "$TARGET" config --local --unset core.hooksPath
    fi
    if [ "$HOOKS_EXISTED" = 0 ]; then
        rm -rf "${COMMON:?}/monitorex-hooks"
    fi
    ls -A "$TARGET" 2>/dev/null | while IFS= read -r d; do   # empty folders this run created (.plans)
        grep -qxF "$d" "$SNAP/top" 2>/dev/null || { [ -d "$TARGET/$d" ] && rmdir "$TARGET/$d" 2>/dev/null; }
    done
    say "settings.json, .gitattributes, .gitignore, info/exclude and core.hooksPath are as before this run" >&2
    if [ "$HOOKS_EXISTED" = 1 ]; then
        say "the git hooks directory existed before this run — left in place (protection stays on)" >&2
        say "to remove a half-finished older install by hand: git config --local --unset core.hooksPath," >&2
        say "  delete .git/monitorex-hooks and the vibe-flow hooks in .claude/settings.json" >&2
    fi
    say "the copied scripts/, githooks/, .claude/hooks/ and .gitguards.conf stay; they are inactive" >&2
}
trap 'rollback; rm -rf "${SNAP:?}"' EXIT
trap 'rollback; exit 130' INT
trap 'rollback; exit 143' TERM
trap 'rollback; exit 129' HUP
ACTIVATING=1

# ── 3. Claude Code harness hook ──────────────────────────────────────────────
head_ "3. Claude Code hook (blocks git add)"
"$GG_PY" "$GG/settings-merge.py" "$TARGET" | sed 's/^/  /'
[ "${PIPESTATUS[0]}" = 0 ] || die "settings-merge.py failed (see above) — the Claude hooks are not registered"
after settings "$TARGET/.claude/settings.json"; after ignore "$TARGET/.gitignore"; after exclude "$COMMON/info/exclude"

# ── 3b. Line endings of the kit (.gitattributes) ─────────────────────────────
# A marked eol=lf block for the kit's paths: a clone on Windows (core.autocrlf=true)
# would otherwise check the scripts out with CRLF, and bash fails on $'\r'.
head_ "3b. .gitattributes (kit scripts stay LF on every OS)"
"$GG_PY" "$GG/attributes.py" "$TARGET" || die "could not write the kit's block into .gitattributes (see above)"
after attrs "$TARGET/.gitattributes"
say "= .gitattributes: vibe-flow block up to date"

# ── 4. Install git hooks outside the working tree ────────────────────────────
head_ "4. git hooks"
bash "$TARGET/scripts/install-git-guards.sh" | sed 's/^/  /'
[ "${PIPESTATUS[0]}" = 0 ] || die "install-git-guards.sh failed (see above) — the git hooks are not installed"

# ── 5. The guard really blocks (self-test) ───────────────────────────────────
# Fail-open stays (the owner's decision), silence goes: an install whose guard cannot
# deny on this machine (no / too old / fake Python, a missing registration) fails here
# instead of claiming success. No switch to skip it.
head_ "5. Guard self-test"
# Not through a pipe: `| sed` would report sed's exit code, and a failed test would pass.
if ! ST_OUT=$(bash "$GG/selftest.sh" "$TARGET"); then
    die "the install FAILED: the PreToolUse guard does not block on this machine (reason above). Fix it and run again"
fi
say "$ST_OUT"
INSTALL_OK=1

# An embedded run (vibe-flow init) writes CLAUDE.md and handles the commit
# message itself — our own "manual steps" here would only confuse.
if [ "${GG_EMBEDDED:-0}" != 1 ]; then
head_ "Done"
cat <<'TXT'
  Two manual steps remain:
    1. Add the commit section to the project's CLAUDE.md — template in
       git-guards/CLAUDE-snippet.md
    2. Commit the new files — from the main working tree, with an isolated index
       (a worktree from HEAD will not see them: they are not in history yet):
       scripts/git-safe-commit.sh --message-file <file> -- <paths>
TXT
fi
