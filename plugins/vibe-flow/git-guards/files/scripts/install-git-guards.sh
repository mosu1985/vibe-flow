#!/usr/bin/env bash
# install-git-guards.sh — installs the canonical hooks OUTSIDE the working tree.
#
# Why not .husky: husky resolves the hook relative to the current checkout.
# A worktree on an old base, or switching the main working tree to a revision
# from before the guard existed, would hand git the OLD version of the hook —
# without any of its checks. A directory in git-common-dir does not depend on checkouts.
#
# 🔴 SOURCE = the protected branch on origin, not this working tree (H4). Old
# copies of this script live in every old worktree and run without any intent:
# `npm install` → `prepare`, wt-new.sh, a hint in pre-push. Copying from the tree
# they sit in silently rolled the shared hooks back to a version without the newer
# barriers — for every tree at once. Now every copy installs what is on origin,
# and a hook edited in a branch reaches the installed set only after it is merged.
#   Protected branch: refs/remotes/origin/HEAD → origin/main → origin/master.
#   origin configured but none of those fetched (CI checkouts of a PR) → warn and
#     exit 0 WITHOUT touching anything — no fallback to the tree, no failure of
#     `npm ci` via `prepare`.
#   No origin remote, or origin has no githooks/pre-push yet (the project is just
#     adopting git-guards) → BOOTSTRAP from this working tree, said out loud.
#   githooks/pre-push exists on origin but cannot be read → error, not bootstrap.
# The source is recorded in monitorex-hooks/.source: origin@<sha> | bootstrap@<sha>.
#
# Idempotent: identical content is left alone, different content is overwritten.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# Path and blob helpers (scripts/git-guards/paths.sh): git prints C:/… on Windows,
# and the hooks are read from origin without a <rev>:<path> argument (MSYS rewrites it).
[ -f "$ROOT/scripts/git-guards/paths.sh" ] || {
    printf '\n🔴 install-git-guards: scripts/git-guards/paths.sh missing — reinstall the kit (/vibe-flow:init)\n\n' >&2; exit 1; }
. "$ROOT/scripts/git-guards/paths.sh"
COMMON=$(git -C "$ROOT" rev-parse --git-common-dir)
gg_is_abs "$COMMON" || COMMON=$(gg_path "$ROOT" "$COMMON")
DEST="$COMMON/monitorex-hooks"
HOOKS="pre-commit pre-push plan-gate.sh prepare-commit-msg"
die() { printf '\n🔴 install-git-guards: %s\n\n' "$*" >&2; exit 1; }

g() { git -C "$ROOT" "$@"; }

PROT_REF=""
if g remote get-url origin >/dev/null 2>&1; then
    h=$(g symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || h=""
    for b in "${h#refs/remotes/origin/}" main master; do
        [ -n "$b" ] || continue
        if g rev-parse -q --verify "refs/remotes/origin/$b^{commit}" >/dev/null 2>&1; then
            PROT_REF="refs/remotes/origin/$b"; break
        fi
    done
    if [ -z "$PROT_REF" ]; then
        # CI and build machines (actions/checkout fetches only refs/remotes/pull/N/merge,
        # depth 1) land here, and this script runs from `prepare` — failing would
        # break `npm ci` on every PR. Do NOT fall back to the tree either (H4):
        # leave the installed hooks and core.hooksPath alone. The PreToolUse guard
        # compares the installed hooks with origin before every push anyway.
        echo "⚠️  install-git-guards: origin/<protected branch> is not fetched — hooks left untouched (normal in CI/builds; the guard checks the hooks before push; locally: git fetch origin and run again)" >&2
        exit 0
    fi
fi

# gg_blob runs in the repository of the current directory: always from ROOT.
blob() { (cd "$ROOT" && gg_blob "$@"); }

MODE=bootstrap
if [ -n "$PROT_REF" ]; then
    brc=0; blob "$PROT_REF" githooks/pre-push >/dev/null || brc=$?
    case "$brc" in
        0) MODE=origin ;;
        1) ;;
        *) die "githooks/pre-push on ${PROT_REF#refs/remotes/} cannot be read (git fetch origin?) — hooks left untouched" ;;
    esac
fi

mkdir -p "$DEST"
if [ "$MODE" = origin ]; then
    SRC_SHA=$(g rev-parse "$PROT_REF^{commit}")
    echo "  source: ${PROT_REF#refs/remotes/} ($SRC_SHA)"
else
    SRC_SHA=$(g rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || echo none)
    echo "  ⚠️  first install: hooks come from this working tree ($ROOT)."
    echo "     After git-guards is merged into the protected branch, hooks will be installed from origin."
fi

for h in $HOOKS; do
    dst="$DEST/$h"; tmp="$dst.tmp.$$"
    if [ "$MODE" = origin ]; then
        brc=0; blob "$PROT_REF" "githooks/$h" > "$tmp" || brc=$?
        if [ "$brc" = 1 ]; then
            # An older kit on origin that has no such file: install what origin has.
            rm -f "$tmp"
            echo "  - $h not on ${PROT_REF#refs/remotes/} — skipped"
            continue
        fi
        [ "$brc" = 0 ] || { rm -f "$tmp"; die "githooks/$h exists on ${PROT_REF#refs/remotes/} but cannot be read"; }
    else
        src="$ROOT/githooks/$h"
        if [ ! -f "$src" ]; then
            echo "  - $h not in this tree — skipped"
            continue
        fi
        cp "$src" "$tmp"
    fi
    if [ -f "$dst" ] && [ -x "$dst" ] && cmp -s "$tmp" "$dst"; then
        rm -f "$tmp"
        echo "  = $h unchanged"
    else
        chmod +x "$tmp"; mv "$tmp" "$dst"   # atomic swap
        echo "  + $h installed"
    fi
    # sha256sum (GNU, macOS 15+), shasum (perl; minimal Linux images may lack it)
    # or openssl (macOS 14 and older have no sha256sum)
    { sha256sum "$dst" 2>/dev/null || shasum -a 256 "$dst" 2>/dev/null \
        || openssl dgst -sha256 -r "$dst"; } | cut -d' ' -f1 > "$DEST/$h.sha256"
done

printf '%s@%s\n' "$MODE" "$SRC_SHA" > "$DEST/.source.tmp.$$" && mv "$DEST/.source.tmp.$$" "$DEST/.source"

# Normalized (gg_path): on Windows the form git prints (C:/…), one spelling for every reader.
HOOKS_PATH=$(gg_path "$DEST") || HOOKS_PATH=$DEST
g config core.hooksPath "$HOOKS_PATH"
echo "  core.hooksPath = $HOOKS_PATH"
echo "Done. Check: scripts/git-lock.sh status"
