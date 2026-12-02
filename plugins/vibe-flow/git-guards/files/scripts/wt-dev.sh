#!/usr/bin/env bash
# wt-dev.sh — the worktree's own dev server: start, stop, status.
#
#   wt-dev.sh start  [dir]            start GG_DEV_CMD on a free port (wt-new.sh calls this)
#   wt-dev.sh stop   [dir] [--sweep]  stop it; --sweep also stops orphaned dev launches in the tree
#   wt-dev.sh status [dir]            running or not, pid, port
#
# [dir] defaults to the worktree of the current directory.
#
# Two files in the tree root describe the running server:
#   .wt-dev.pid    one pid (on Windows "<windows pid> msys:<msys pid>"). The format is a
#                  contract: agents and skills read it with `PID=$(cat .wt-dev.pid)`.
#   .wt-dev.start  "<pid> <start time>" — the identity of THAT launch. POSIX: the
#                  process start (`ps -o lstart`) in epoch seconds; Windows: the msys
#                  pid and the start time from /proc/<msys pid>/stat.
#
# 🔴 WHY A PID ALONE IS NOT ENOUGH. On a busy machine pids go full circle within a
# minute or two. The old stop killed whatever process held the recorded number:
# trees with long-dead servers kept their .wt-dev.pid, and removing such a tree sent
# SIGKILL to an unrelated process that had inherited the number. And it reached only
# the server's direct children: the grandchildren (the real Next worker) lived on and
# kept the port. Now a signal goes only to a process whose identity is confirmed, to
# its whole process group (or tree), and every single signal is preceded by a fresh
# check of start time, owner and name.
set -eu

usage() { sed -n '3,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GG_CONF_LIB="$ROOT/scripts/git-guards/conf.sh"
if [ ! -f "$GG_CONF_LIB" ]; then
    echo "🔴 scripts/git-guards/conf.sh missing — the kit in this tree is incomplete: reinstall it (/vibe-flow:init)" >&2
    exit 1
fi
. "$GG_CONF_LIB"           # also brings scripts/git-guards/paths.sh (gg_path, gg_is_msys)

# ── Arguments ────────────────────────────────────────────────────────────────
[ $# -ge 1 ] || usage
ACTION="$1"; shift
case "$ACTION" in start|stop|status) ;; *) usage ;; esac
DIR=""; SWEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --sweep) [ "$ACTION" = stop ] || usage; SWEEP=1 ;;
        -*)      usage ;;
        *)       [ -z "$DIR" ] || usage; DIR="$1" ;;
    esac
    shift
done
if [ -z "$DIR" ]; then
    DIR=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "🔴 not inside a git worktree — pass the tree directory" >&2; exit 1; }
fi
[ -d "$DIR" ] || { echo "🔴 no directory $DIR" >&2; exit 1; }
DIR=$(gg_path "$DIR") || { echo "🔴 cannot resolve $DIR" >&2; exit 1; }
git -C "$DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "🔴 $DIR is not a git worktree" >&2; exit 1; }

# ── Project configuration (read as TEXT from the protected branch, conf.sh) ──
gg_conf_init "$DIR" || { [ "$?" = 2 ] || echo "🔴 cannot read the repository at $DIR" >&2; exit 1; }
GG_DEV_CMD=$(gg_get GG_DEV_CMD "")
GG_DEV_PORT_BASE=$(gg_get GG_DEV_PORT_BASE 3000)
GG_DEV_PORT_ENV=$(gg_get GG_DEV_PORT_ENV PORT)
GG_DEV_PROC_MATCH=$(gg_get GG_DEV_PROC_MATCH "")

PIDFILE="$DIR/.wt-dev.pid"
STARTFILE="$DIR/.wt-dev.start"
# 🔴 The log lives in git's internal directory, NOT the tree: Turbopack watches the
# tree, every log line is a "file change" to it → Fast Refresh → the browser reloads →
# a new log line. An endless reload loop.
DEVLOG="$(git -C "$DIR" rev-parse --absolute-git-dir)/wt-dev.log"
STOP_GRACE_TICKS=20        # × 0.25 s: how long TERM gets before survivors get KILL
W_START_WINDOW=120         # s: Windows — how long after the record the launch chain may still exec
MY_UID=$(id -u)

is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
say() { printf '  %s\n' "$*"; }
drop_record() { rm -f -- "${PIDFILE:?}" "${STARTFILE:?}"; }
# The path is inside the tree: compared with a trailing slash, so /x/tree-old is not /x/tree.
in_tree() { case "$1/" in "$DIR/"*) return 0 ;; esac; return 1; }
is_agent_name() {   # basename of a process image → 0 for claude / codex
    case "${1%.exe}" in claude|codex) return 0 ;; esac
    return 1
}

# ═════════════════════════════════════════════════════════════════════════════
# POSIX process model (macOS, Linux): ps, process groups, signals
# ═════════════════════════════════════════════════════════════════════════════
p_field() { ps -o "$2=" -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
p_lstart() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/  */ /g; s/^ //; s/ $//'; }
p_args() { ps -ww -o args= -p "$1" 2>/dev/null | sed 's/^ *//'; }
p_comm() { local c; c=$(ps -o comm= -p "$1" 2>/dev/null | sed 's/ *$//'); printf '%s\n' "${c##*/}"; }
p_alive() {   # a zombie is not alive: it holds a pid, not a port
    local s; s=$(p_field "$1" stat)
    case "$s" in ''|Z*) return 1 ;; esac
    return 0
}
# lstart text → epoch seconds. GNU date first (BSD date has no -d); unknown → empty.
to_epoch() {
    local e=""
    [ -n "${1:-}" ] || return 0
    e=$(date -d "$1" +%s 2>/dev/null) || e=$(LC_ALL=C date -j -f '%a %b %d %T %Y' "$1" +%s 2>/dev/null) || e=""
    if is_num "$e"; then printf '%s\n' "$e"; fi
}
# Two start times of the same process may differ by a second: Linux procps derives
# lstart from the boot time and rounds, so two `ps` calls can disagree. A reused pid
# starts long after the recorded launch, so a ±2 s window keeps the identity check.
same_start() {   # epoch epoch
    is_num "${1:-}" && is_num "${2:-}" || return 1
    [ $(( $1 - $2 )) -ge -2 ] && [ $(( $1 - $2 )) -le 2 ]
}
same_lstart() {   # lstart lstart (as ps prints them)
    [ "$1" = "$2" ] && return 0
    same_start "$(to_epoch "$1")" "$(to_epoch "$2")"
}
file_mtime() {   # GNU stat first: GNU `stat -f %m` prints filesystem info instead of failing
    local m=""
    m=$(stat -c %Y "$1" 2>/dev/null) || m=$(stat -f %m "$1" 2>/dev/null) || m=""
    if is_num "$m"; then printf '%s\n' "$m"; fi
}
p_cwd() {
    local c=""
    if [ -L "/proc/$1/cwd" ]; then
        c=$(readlink "/proc/$1/cwd" 2>/dev/null || true)
    elif command -v lsof >/dev/null 2>&1; then
        c=$(lsof -a -d cwd -p "$1" -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
    fi
    if [ -n "$c" ]; then printf '%s\n' "$c"; fi
}
ps_table() { ps -A -o pid=,ppid=,pgid= 2>/dev/null || true; }
# Members AND their start times from ONE ps call: a member that dies and whose number
# goes to another program between two separate calls would otherwise carry the new
# program's start time into the snapshot, and the checks before TERM / KILL would pass.
# Prints "pid lstart" lines (lstart = the 5 words of `ps -o lstart`).
member_snapshot() {   # group|tree root
    LC_ALL=C ps -A -o pid=,ppid=,pgid=,lstart= 2>/dev/null | awk -v mode="$1" -v r="$2" '
        NF >= 8 { ls[$1] = $4 " " $5 " " $6 " " $7 " " $8; pg[$1] = $3; k[$2] = k[$2] " " $1 }
        END {
            if (mode == "group") { for (p in pg) if (pg[p] == r) print p, ls[p]; exit }
            if (!(r in ls)) exit
            q[1] = r; h = 1; t = 1; seen[r] = 1
            while (h <= t) { p = q[h++]; print p, ls[p]
                n = split(k[p], c, " ")
                for (i = 1; i <= n; i++) if (!(c[i] in seen) && (c[i] in ls)) { seen[c[i]] = 1; q[++t] = c[i] } } }' || true
}
# This script and every process above it: never signalled, whatever a record says.
ancestors() {
    ps_table | awk -v s="$$" '{ par[$1] = $2 }
        END { p = s; for (i = 0; i < 256 && p != "" && !(p in seen); i++) {
                  seen[p] = 1; print p; if (p <= 1 || !(p in par)) break; p = par[p] } }'
}
ANCESTORS=""
is_ancestor() {
    if [ -z "$ANCESTORS" ]; then ANCESTORS=" $(ancestors | tr '\n' ' ')"; fi
    case "$ANCESTORS" in *" $1 "*) return 0 ;; esac
    return 1
}
# One line per member: "<pid> <lstart, 5 words>". Taken BEFORE the first signal; every
# later signal goes only to a pid whose start time is still this one (C7).
# Fresh check right before a signal: same start time, our uid, not claude / codex.
may_signal() {   # pid lstart [pgid it must still belong to]
    local u
    p_alive "$1" || return 1
    same_lstart "$(p_lstart "$1")" "$2" || return 1
    if [ -n "${3:-}" ] && [ "$(p_field "$1" pgid)" != "$3" ]; then return 1; fi
    u=$(p_field "$1" uid); [ "$u" = "$MY_UID" ] || return 1
    is_agent_name "$(p_comm "$1")" && return 1
    return 0
}
still_there() { p_alive "$1" && same_lstart "$(p_lstart "$1")" "$2"; }

# Members of a confirmed launch: the process group when the leader owns one
# (wt-dev.sh start makes it so), otherwise the process tree. Sets MEMBERS, MODE, WHY.
collect_members() {   # pid [mode] → MODE, MEMBER_SNAP ("pid lstart" lines), MEMBERS
    MODE=${2:-}
    if [ -z "$MODE" ]; then
        if [ "$(p_field "$1" pgid)" = "$1" ]; then MODE=group; else MODE=tree; fi
    fi
    MEMBER_SNAP=$(member_snapshot "$MODE" "$1")
    MEMBERS=$(printf '%s\n' "$MEMBER_SNAP" | awk 'NF { print $1 }')
    members_safe
}
members_safe() {   # MEMBERS, MODE → no parent of ours, no claude / codex among them (sets WHY)
    local m c
    for m in $MEMBERS; do
        if is_ancestor "$m"; then WHY="it is this script or one of its parents"; return 1; fi
        c=$(p_comm "$m")
        if is_agent_name "$c"; then WHY="a $c session runs in its process $MODE"; return 1; fi
    done
    return 0
}
# A command that looks like a dev server, for an old record without .wt-dev.start.
dev_like() {   # args
    if [ -n "$GG_DEV_PROC_MATCH" ]; then case "$1" in *"$GG_DEV_PROC_MATCH"*) return 0 ;; esac; fi
    printf '%s\n' "$1" | awk '{ for (i = 1; i <= NF; i++) { n = split($i, a, "/")
            if (a[n] ~ /^(npm|npm-cli\.js|pnpm|pnpm\.c?js|yarn|yarn\.c?js|bun|next|vite)$/ || a[n] ~ /^next-server/) f = 1 } }
        END { exit !f }'
}

# Decide what the record in the tree points to. Sets R_STATE: none | dead | foreign |
# confirmed, R_PID, R_WHY, and for confirmed MODE + MEMBERS.
resolve_posix() {
    local sp="" se="" e="" m="" l=""
    R_STATE=none; R_PID=""; R_WHY=""; R_LSTART=""
    [ -f "$PIDFILE" ] || return 0
    R_PID=$(awk 'NR == 1 { print $1 }' "$PIDFILE" 2>/dev/null || true)
    if ! is_num "$R_PID" || [ "$R_PID" -le 1 ]; then R_STATE=foreign; R_WHY="the record is unreadable"; return 0; fi
    if ! p_alive "$R_PID"; then R_STATE=dead; return 0; fi
    R_STATE=foreign
    if [ "$(p_field "$R_PID" uid)" != "$MY_UID" ]; then R_WHY="another user's process"; return 0; fi
    if is_ancestor "$R_PID"; then R_WHY="it is this script or one of its parents"; return 0; fi
    l=$(p_lstart "$R_PID"); e=$(to_epoch "$l")
    if [ -z "$e" ]; then R_WHY="its start time cannot be read"; return 0; fi
    if [ -f "$STARTFILE" ]; then read -r sp se _ < "$STARTFILE" 2>/dev/null || true; fi
    if [ "$sp" = "$R_PID" ] && is_num "$se"; then
        # (a) the launch recorded by wt-dev.sh start: the same pid AND the same start
        if ! same_start "$e" "$se"; then R_WHY="it started at another time: the number went to another process"; return 0; fi
    else
        # An older record (or one rewritten by a restart without .wt-dev.start): the
        # process must be older than the record, and look like a dev server.
        m=$(file_mtime "$PIDFILE")
        if [ -z "$m" ] || [ "$e" -gt $((m + 2)) ]; then R_WHY="it started after the record was written"; return 0; fi
        if ! dev_like "$(p_args "$R_PID")"; then R_WHY="its command is not a dev server"; return 0; fi
    fi
    # (d) its working directory is inside this tree
    m=$(p_cwd "$R_PID")
    if [ -z "$m" ] || ! in_tree "$m"; then R_WHY="its working directory is not in this tree"; return 0; fi
    # (b) group or tree, (c) no claude / codex and no parent of ours among its members
    collect_members "$R_PID" || { R_WHY=$WHY; return 0; }
    R_LSTART=$l
    R_STATE=confirmed
}

# TERM the members (the whole group at once when the leader owns it), give them the
# grace period, then KILL every survivor that still passes may_signal.
terminate_members() {   # leader mode [confirmed leader lstart] — members from MEMBER_SNAP → 0 when nothing is left
    local leader="$1" mode="$2" want="${3:-}" snap p l i left pg=""
    snap=$MEMBER_SNAP
    [ -n "$snap" ] || return 0
    l=$(printf '%s\n' "$snap" | awk -v p="$leader" '$1 == p { $1 = ""; sub(/^ /, ""); print }')
    # The snapshot must describe the leader that was confirmed, not a newcomer under its number.
    if [ -n "$want" ] && ! same_lstart "$l" "$want"; then
        say "⚠️  pid $leader changed while it was being stopped — left alone"; return 1
    fi
    [ "$mode" = group ] && pg=$leader
    if [ "$mode" = group ] && [ -n "$l" ] && may_signal "$leader" "$l" "$pg"; then
        # The group exists while any member lives, so its number cannot be reused
        # under us; members spawned after the snapshot get the TERM too.
        kill -TERM -- "-$leader" 2>/dev/null || true
    else
        while read -r p l; do
            [ -n "$p" ] || continue
            if may_signal "$p" "$l" "$pg"; then kill -TERM "$p" 2>/dev/null || true; fi
        done <<EOF
$snap
EOF
    fi
    i=0
    while [ "$i" -lt "$STOP_GRACE_TICKS" ]; do
        left=0
        while read -r p l; do
            [ -n "$p" ] || continue
            if still_there "$p" "$l"; then left=1; break; fi
        done <<EOF
$snap
EOF
        [ "$left" = 1 ] || return 0
        sleep 0.25; i=$((i + 1))
    done
    left=0
    while read -r p l; do
        [ -n "$p" ] || continue
        if may_signal "$p" "$l" "$pg"; then kill -KILL "$p" 2>/dev/null || true; fi
    done <<EOF
$snap
EOF
    sleep 0.5
    while read -r p l; do
        [ -n "$p" ] || continue
        if still_there "$p" "$l"; then left=1; say "⚠️  pid $p is still running after KILL"; fi
    done <<EOF
$snap
EOF
    [ "$left" = 0 ]
}

# ── --sweep: dev launches with their working directory in this tree, no record ──
# Narrow on purpose: the old net (`lsof +D` + a name match) also took `tail -f` of a
# log in the tree from a neighbor terminal.
is_dev_launch() {   # args → 0 for next dev, npm run dev*, vite (not preview), GG_DEV_CMD
    local a n
    a=$(printf '%s\n' "$1" | awk '{ $1 = $1; print }')
    if [ -n "$GG_DEV_CMD" ]; then
        n=$(printf '%s\n' "$GG_DEV_CMD" | awk '{ $1 = $1; print }')
        [ "$a" = "$n" ] && return 0
        case "$a" in "sh -c $n"|*"/sh -c $n"|"bash -c $n"|*"/bash -c $n"|"dash -c $n"|*"/dash -c $n") return 0 ;; esac
    fi
    printf '%s\n' "$a" | awk '{ for (i = 1; i <= NF; i++) { n = split($i, x, "/"); b[i] = x[n]; w[i] = $i }
        for (i = 1; i <= NF; i++) {
            if (b[i] == "next" && w[i + 1] == "dev") ok = 1
            if ((b[i] == "npm" || b[i] == "npm-cli.js") && w[i + 1] == "run" && w[i + 2] ~ /^dev/) ok = 1
            if (b[i] == "vite" || b[i] == "vite.js") v = 1
            if (w[i] == "preview") pv = 1 }
        if (v && !pv) ok = 1 }
        END { exit !ok }'
}
own_cwds() {   # "<pid> <cwd>" for our processes; rc 1 when this machine cannot list them
    local d
    if command -v lsof >/dev/null 2>&1; then
        lsof -a -d cwd -u "$MY_UID" -Fpn 2>/dev/null | awk '/^p/ { p = substr($0, 2) } /^n/ { print p, substr($0, 2) }' || true
        return 0
    fi
    [ -d /proc/self ] || return 1
    for d in /proc/[0-9]*; do
        [ -O "$d" ] && [ -L "$d/cwd" ] || continue
        printf '%s %s\n' "${d#/proc/}" "$(readlink "$d/cwd" 2>/dev/null || true)"
    done
}
sweep_posix() {
    local cwds pid cwd seen=" " m
    cwds=$(own_cwds) || { say "⚪️ orphaned dev processes: cannot list working directories here (no lsof, no /proc)"; return 0; }
    while read -r pid cwd; do
        [ -n "$pid" ] && [ -n "$cwd" ] || continue
        in_tree "$cwd" || continue
        case "$seen" in *" $pid "*) continue ;; esac
        is_dev_launch "$(p_args "$pid")" || continue
        if is_ancestor "$pid" || is_agent_name "$(p_comm "$pid")"; then continue; fi
        if ! collect_members "$pid" tree; then say "⚠️  orphaned dev (pid $pid) left alone: $WHY"; continue; fi
        for m in $MEMBERS; do seen="$seen$m "; done
        # The snapshot is taken: re-check that its leader is still that dev launch in this tree.
        cwd=$(p_cwd "$pid")
        if ! { is_dev_launch "$(p_args "$pid")" && [ -n "$cwd" ] && in_tree "$cwd"; }; then continue; fi
        if terminate_members "$pid" tree; then say "stopped an orphaned dev (pid $pid)"; fi
    done <<EOF
$cwds
EOF
}

# ═════════════════════════════════════════════════════════════════════════════
# Windows (Git Bash): the server is a native process (node.exe) out of reach of
# MSYS kill; its Windows process tree goes with taskkill. Every exec of the launch
# chain (env → nohup → sh) is a NEW Windows process under the SAME msys pid, so the
# current Windows pid is read from /proc/<msys pid>/winpid, never from the record.
# ═════════════════════════════════════════════════════════════════════════════
w_starttime() {   # msys pid → field 22 of /proc/<pid>/stat (the start time)
    local s
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    s=${s##*") "}             # the name in (…) may hold spaces: cut after it
    set -f; set -- $s; set +f
    [ $# -ge 20 ] || return 0
    shift 19
    if is_num "$1"; then printf '%s\n' "$1"; fi
}
w_ancestor() {   # msys pid → 0 when it is this script or one of its parents
    local p=$$ i=0
    while [ -n "$p" ] && [ "$i" -lt 256 ]; do
        [ "$p" = "$1" ] && return 0
        [ "$p" -gt 1 ] 2>/dev/null || break
        p=$(cat "/proc/$p/ppid" 2>/dev/null || true); i=$((i + 1))
    done
    return 1
}
# The launch form, not a shell someone opened in the tree (S9). The start time has
# already proved this is our launch; an interactive shell or an agent is refused anyway.
w_cmd_ok() {   # msys pid
    local a
    a=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null) || a=""
    [ -n "$a" ] || return 1
    # A shell counts as a launch only with a command (-c, /c) or a script operand;
    # a shell with no operand, -i / -s, or a login shell is someone's terminal.
    printf '%s\n' "$a" | awk '{
        n = split($1, x, /[\\\/]/); b = tolower(x[n]); sub(/\.exe$/, "", b)
        if (b == "claude" || b == "codex") exit 1
        if (b ~ /^-/) exit 1
        if (b !~ /^(sh|bash|dash|zsh|ksh|mksh|fish|cmd|powershell|pwsh)$/) exit 0
        for (i = 2; i <= NF; i++) {
            w = $i; lw = tolower(w)
            if (lw == "/c" || lw == "-command" || w ~ /^-[A-Za-z]*c[A-Za-z]*$/) exit 0
            if (w ~ /^-[A-Za-z]*[is][A-Za-z]*$/ || w == "--login" || w == "--interactive") exit 1
            if (w == "--rcfile" || w == "--init-file" || w == "-o" || w == "+o" || w == "-O" || w == "+O") { i++; continue }
            if (w !~ /^[-+]/) exit 0
        }
        exit 1 }'
}
# Sets R_STATE: none | dead | manual | foreign | confirmed, R_MSYS, R_WIN, R_WHY.
resolve_windows() {
    local tok rec sp="" st="" now="" cwd="" tps=""
    R_STATE=none; R_MSYS=""; R_WIN=""; R_WHY=""
    [ -f "$PIDFILE" ] || return 0
    rec=$(cat "$PIDFILE" 2>/dev/null || true)
    for tok in $rec; do
        case "$tok" in msys:*) R_MSYS=${tok#msys:} ;; *) R_WIN=$tok ;; esac
    done
    R_STATE=manual
    if ! is_num "$R_MSYS"; then
        R_WHY="an older record with only a Windows pid (${R_WIN:-?}) — no confirmed identity"; return 0
    fi
    if [ ! -e "/proc/$R_MSYS" ]; then R_STATE=dead; return 0; fi
    if [ -f "$STARTFILE" ]; then read -r sp st _ < "$STARTFILE" 2>/dev/null || true; fi
    if [ "$sp" != "$R_MSYS" ] || ! is_num "$st"; then
        R_WHY="pid $R_MSYS has no confirmed identity (.wt-dev.start missing or for another pid)"; return 0
    fi
    R_STATE=foreign
    # Each exec of the launch chain (env → nohup → sh → the server) is a new Windows
    # process under the same msys pid, and /proc/<pid>/stat may report the CURRENT
    # one's creation: the launch is "not before the record, and soon after it". A pid
    # reused later starts outside that window.
    now=$(w_starttime "$R_MSYS")
    tps=$(getconf CLK_TCK 2>/dev/null || true)
    if ! is_num "$tps" || [ "$tps" -eq 0 ]; then tps=100; fi
    if ! is_num "$now" || [ "$now" -lt "$st" ] || [ "$now" -gt $((st + W_START_WINDOW * tps)) ]; then
        R_WHY="pid $R_MSYS started at another time: the number went to another process"; return 0
    fi
    cwd=$(readlink "/proc/$R_MSYS/cwd" 2>/dev/null || true)
    [ -n "$cwd" ] && cwd=$(gg_path "$cwd" 2>/dev/null || true)
    if [ -z "$cwd" ] || ! in_tree "$cwd"; then R_WHY="pid $R_MSYS works outside this tree"; return 0; fi
    if ! w_cmd_ok "$R_MSYS"; then R_WHY="pid $R_MSYS is not a dev launch (a shell or an agent)"; return 0; fi
    if w_ancestor "$R_MSYS"; then R_WHY="pid $R_MSYS is this script or one of its parents"; return 0; fi
    R_WIN=$(cat "/proc/$R_MSYS/winpid" 2>/dev/null || true)
    if ! is_num "$R_WIN"; then R_STATE=manual; R_WHY="the Windows pid of msys pid $R_MSYS cannot be read"; return 0; fi
    R_STATE=confirmed
}
w_alive() { tasklist //FI "PID eq $1" //NH 2>/dev/null | grep -qw "$1"; }

# ═════════════════════════════════════════════════════════════════════════════
# Actions
# ═════════════════════════════════════════════════════════════════════════════
resolve() { if gg_is_msys; then resolve_windows; else resolve_posix; fi; }

listen_port() {   # members… → the first TCP port they listen on, or empty
    local list
    command -v lsof >/dev/null 2>&1 || return 0
    list=$(printf '%s\n' "$@" | awk 'NF { printf "%s%s", sep, $1; sep = "," }')
    [ -n "$list" ] || return 0
    lsof -nP -a -p "$list" -iTCP -sTCP:LISTEN 2>/dev/null \
        | awk 'NR > 1 { n = split($9, a, ":"); if (a[n] ~ /^[0-9]+$/) { print a[n]; exit } }' || true
}
print_running() {
    local port=""
    if gg_is_msys; then
        say "dev:        running, port unknown  (pid $(cat "$PIDFILE" 2>/dev/null))"
    else
        # shellcheck disable=SC2086
        port=$(listen_port $MEMBERS)
        if [ -n "$port" ]; then say "dev:        http://localhost:$port  (pid $R_PID)"
        else say "dev:        running, port unknown  (pid $R_PID)"; fi
    fi
    say "dev log:    $DEVLOG"
}

cmd_status() {
    resolve
    case "$R_STATE" in
        confirmed) print_running; return 0 ;;
        none)      say "dev:        not running (no .wt-dev.pid)" ;;
        dead)      say "dev:        not running (the recorded process has exited)" ;;
        *)         say "dev:        not running here — the record points elsewhere: $R_WHY" ;;
    esac
    return 1
}

stop_record() {
    resolve
    case "$R_STATE" in
        none)
            [ "$SWEEP" = 1 ] || say "dev is not running (no .wt-dev.pid)"
            [ ! -f "$STARTFILE" ] || drop_record
            return 0 ;;
        dead)
            say "dev is no longer running"; drop_record; return 0 ;;
        manual)
            say "⚠️  stop the dev server manually: $R_WHY"; drop_record; return 0 ;;
        foreign)
            say "⚠️  .wt-dev.pid is not this tree's dev server ($R_WHY) — left alone, record removed"
            drop_record; return 0 ;;
    esac
    if gg_is_msys; then
        if command -v tasklist >/dev/null 2>&1 && ! w_alive "$R_WIN"; then
            say "dev is no longer running"; drop_record; return 0
        fi
        taskkill //T //F //PID "$R_WIN" >/dev/null 2>&1 || true
        sleep 1
        if command -v tasklist >/dev/null 2>&1 && w_alive "$R_WIN"; then
            say "⚠️  stop the dev server manually: Windows pid $R_WIN is still running"; return 1
        fi
        say "dev stopped (Windows pid $R_WIN)"; drop_record; return 0
    fi
    if terminate_members "$R_PID" "$MODE" "$R_LSTART"; then
        say "dev stopped (pid $R_PID)"; drop_record; return 0
    fi
    say "⚠️  dev (pid $R_PID) did not stop completely — record kept"
    return 1
}

cmd_stop() {
    local rc=0
    stop_record || rc=1
    if [ "$SWEEP" = 1 ]; then
        if gg_is_msys; then
            if [ -n "$GG_DEV_PROC_MATCH" ]; then say "⚪️ orphaned dev processes — not checked on Windows; see Task Manager"; fi
        else
            sweep_posix
        fi
    fi
    return "$rc"
}

# Listening ports: lsof per candidate when present (macOS, most Linux); otherwise
# ONE snapshot per run — netstat on Windows (Git Bash has no lsof), ss on Linux —
# and the candidates are checked against it in memory. Nothing to ask: base port.
LISTEN_TOOL=""; LISTEN_PORTS=" "
init_port_probe() {
    local raw=""
    if command -v lsof >/dev/null 2>&1; then LISTEN_TOOL=lsof; return 0; fi
    if gg_is_msys && command -v netstat >/dev/null 2>&1; then
        # A listening TCP socket has the foreign address *:0 — a locale-independent
        # test (the state column is translated on non-English Windows).
        raw=$(netstat -ano -p TCP 2>/dev/null | awk '$1 == "TCP" && $3 ~ /:0$/ {print $2}') || raw=""
    elif command -v ss >/dev/null 2>&1; then
        raw=$(ss -ltn 2>/dev/null | awk 'NR > 1 {print $4}') || raw=""
    else
        return 0
    fi
    LISTEN_TOOL=snapshot
    LISTEN_PORTS=" $(printf '%s\n' "$raw" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' | tr '\n' ' ')"
}
port_busy() {   # $1 = port
    case "$LISTEN_TOOL" in
        lsof) lsof -i:"$1" -sTCP:LISTEN >/dev/null 2>&1 ;;
        snapshot) case "$LISTEN_PORTS" in *" $1 "*) return 0 ;; esac; return 1 ;;
        *) return 1 ;;
    esac
}
exclude_record_files() {   # both files stay out of `git status` (wt-done counts it)
    local ex f
    ex=$(git -C "$DIR" rev-parse --git-path info/exclude)
    gg_is_abs "$ex" || ex="$DIR/$ex"
    mkdir -p "$(dirname "$ex")"
    for f in .wt-dev.pid .wt-dev.start; do
        grep -qxF "$f" "$ex" 2>/dev/null || printf '%s\n' "$f" >> "$ex"
    done
}

# 🔴 THE LAUNCH FORM MATTERS, AND THE OBVIOUS ONE IS WRONG. `cd && nohup … &` is
# backgrounded as a whole, the subshell does not exec and WAITS for the server,
# holding the calling command's stdout; the pid file gets the wrapper's pid. Here
# the redirects apply to the whole subshell, and exec replaces it with the server.
launch() {   # port → DEV_PID
    ( cd "$DIR" && exec env "$GG_DEV_PORT_ENV=$1" nohup sh -c "$GG_DEV_CMD" ) \
        < /dev/null > "$DEVLOG" 2>&1 &
    DEV_PID=$!
}

cmd_start() {
    local port dev_pid winpid i st e
    if [ -z "$GG_DEV_CMD" ]; then
        echo "🔴 GG_DEV_CMD is not set in .gitguards.conf — nothing to start" >&2; return 1
    fi
    # 🔴 A second start must not launch a second server or overwrite the record of
    # the live one (C18): a confirmed running server → its status, exit 0.
    if [ -f "$PIDFILE" ] || [ -f "$STARTFILE" ]; then
        resolve
        if [ "$R_STATE" = confirmed ]; then say "dev is already running"; print_running; return 0; fi
        case "$R_STATE" in
            foreign) echo "  ⚠️  stale dev record removed ($R_WHY)" >&2 ;;
            manual)  echo "  ⚠️  old dev record removed ($R_WHY) — if that server still runs, stop it manually" >&2 ;;
        esac
        drop_record
    fi
    exclude_record_files
    port="$GG_DEV_PORT_BASE"
    init_port_probe
    while port_busy "$port"; do port=$((port + 1)); done

    if gg_is_msys; then
        launch "$port"; dev_pid=$DEV_PID
        # The launch-time Windows pid goes stale with every exec of the chain: stop reads
        # the current one from /proc. Unknown here → "msys:<pid>" alone.
        winpid=""; i=0
        while [ "$i" -lt 20 ]; do
            winpid=$(cat "/proc/$dev_pid/winpid" 2>/dev/null || true)
            if is_num "$winpid"; then break; fi
            winpid=""; sleep 0.1; i=$((i + 1))
        done
        if [ -n "$winpid" ]; then echo "$winpid msys:$dev_pid" > "$PIDFILE"; else echo "msys:$dev_pid" > "$PIDFILE"; fi
        st=$(w_starttime "$dev_pid")
        if [ -n "$st" ]; then echo "$dev_pid $st" > "$STARTFILE"
        else echo "  ⚠️  start time of msys pid $dev_pid unreadable — wt-dev.sh stop will ask to stop it manually" >&2; fi
    else
        # Its own process group (job control on, no tty needed): pgid == pid, so stop
        # reaches the grandchildren too — the old pkill -P reached only the children.
        set -m
        launch "$port"; dev_pid=$DEV_PID
        set +m
        e=$(to_epoch "$(p_lstart "$dev_pid")")
        if [ -n "$e" ]; then echo "$dev_pid $e" > "$STARTFILE"
        else echo "  ⚠️  start time of pid $dev_pid unreadable — wt-dev.sh stop will treat the record as an older one" >&2; fi
        echo "$dev_pid" > "$PIDFILE"
    fi
    say "dev:        http://localhost:$port  (pid $(cat "$PIDFILE" 2>/dev/null))"
    say "dev log:    $DEVLOG"
}

case "$ACTION" in
    start)  cmd_start ;;
    stop)   cmd_stop ;;
    status) cmd_status ;;
esac
