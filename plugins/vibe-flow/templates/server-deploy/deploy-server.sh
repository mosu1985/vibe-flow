#!/usr/bin/env bash
# Deploy this project to its own server: the base of the server-deploy standard v1 (see CONTRACT.md next to
# this template). Copy it to scripts/deploy-server.sh, `chmod +x`, fill in the PROJECT PART below.
#
#   scripts/deploy-server.sh --check --sha <40-hex>         read-only: readiness and the `releases:` line
#   scripts/deploy-server.sh --sha <40-hex>                 deploy exactly that commit (the owner's button)
#   scripts/deploy-server.sh --rollback --release <id>      back to the release `previous` points to
#
# Prod values come ONLY from .env.prod.local: parsed as KEY=VALUE data, never `source`d or eval'd, never
# printed, passed as an argument or written to git. Remote commands are built with printf %q.
#
# The line below tells the deploy runner that this script follows standard v1. Do not edit or move it:
# it must stay a line of its own within the first 30 lines.
# monitorex-deploy-contract: 1
set -euo pipefail
umask 077

REPO="$(git rev-parse --show-toplevel)"
cd "$REPO"

# ══ PROJECT PART: settings ═════════════════════════════════════════════════════

# The prod branch: a deployed sha must be on origin/<BASE_BRANCH>.
BASE_BRANCH="main"
# Keys .env.prod.local must hold with a non-empty value, e.g. (DATABASE_URL API_TOKEN).
PROJECT_REQUIRED_KEYS=()

# ══ PROJECT PART: actions ══════════════════════════════════════════════════════
# Replace each body. Until all three are filled, every mode stops with `STOP: …` and exit code 1.
# Helpers you can use: ssh_remote "<command built with printf %q>", env_value <KEY> (never print it),
# say, die, and the settings read from deploy/target.env: SSH_TARGET, REMOTE_ROOT.
#
# Server layout the base reads (CHECK's `releases:` line, rollback's `previous`), all under REMOTE_ROOT:
#   releases/<id>/                   one directory per release
#   current  -> releases/<id>        symlink to the live release
#   previous -> releases/<id>        symlink to the release before it: the only rollback target
#   .deploying/id, .deploying/owner  set and cleared by the base while a deploy or rollback runs
# project_deploy and project_rollback must leave `current` and `previous` like this when they succeed.

project_check() { # <sha>: read-only readiness facts (env key names, thresholds). Never writes, never deploys.
  project_part_not_filled project_check
}

project_deploy() { # <sha> <release id>: build, upload, switch `current` to releases/<id>. Return 0 only on success.
  project_part_not_filled project_deploy
}

project_rollback() { # <release id>: make `current` point to releases/<id> again (the base checked it is `previous`).
  project_part_not_filled project_rollback
}

# ══ BASE: do not edit below unless the standard changes ═══════════════════════

ENV_SRC="$REPO/.env.prod.local"
ENV_MAX_BYTES=65536
TARGET_FILE="$REPO/deploy/target.env"
KNOWN_HOSTS="$REPO/deploy/known_hosts"
LOG_DIR="${DEPLOY_LOG_DIR:-$HOME/.local/state/server-deploy/$(basename "$REPO")}"
KEY_RE='^[A-Z_][A-Z0-9_]*$'
KEY_NAME_MAX=64
SHA_RE='^[0-9a-f]{40}$'
ID_RE='^[0-9a-f]{40}-[0-9]{8}T[0-9]{6}Z$'
NOT_FILLED_MARK="project_part_not_filled"

say() { printf '%s\n' "$*"; }
die() { printf 'STOP: %s\n' "$*" >&2; exit 1; }

project_part_not_filled() { # <function>: prints the STOP line and fails, so the caller (under set -e) stops with 1
  printf 'STOP: %s is not filled in: write the project part of scripts/deploy-server.sh\n' "$1" >&2
  return 1
}

assert_project_part_filled() { # fail fast: no mode runs while any project action is still the template stub
  local fn
  for fn in project_check project_deploy project_rollback; do
    declare -F "$fn" >/dev/null || die "$fn is missing: the standard needs all three project actions"
    # No pipe here: with pipefail an early `grep -q` exit could read as "filled" (fail-open).
    if [[ "$(declare -f "$fn")" == *"$NOT_FILLED_MARK"* ]]; then project_part_not_filled "$fn" || exit 1; fi
  done
}

# ── settings from deploy/target.env (in git, no secrets) ─────────────────────

target_value() { # <key> <allowed value regex>
  local value
  value="$(sed -n "s/^$1=//p" "$TARGET_FILE")"
  [[ "$value" =~ $2 ]] || die "deploy/target.env: $1 is missing or malformed"
  printf '%s' "$value"
}

load_target() {
  [[ -f "$TARGET_FILE" ]] || die "deploy/target.env is missing: PROJECT_ID, SSH_TARGET, REMOTE_ROOT"
  local -x LC_ALL=C
  PROJECT_ID="$(target_value PROJECT_ID '^[a-z0-9][a-z0-9-]{0,63}$')"
  # No leading `-`: ssh and cd would take the value for an option.
  SSH_TARGET="$(target_value SSH_TARGET '^[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9.-]*$')"
  REMOTE_ROOT="$(target_value REMOTE_ROOT '^[A-Za-z0-9._/][A-Za-z0-9._/-]*$')"
  SSH_KEY="$HOME/.ssh/${PROJECT_ID}_deploy"
  HOSTKEY_CONFIRMED="$HOME/.config/$PROJECT_ID/hostkey-confirmed"
}

# ── SSH with a pinned host key ───────────────────────────────────────────────

ssh_remote() { # <command string built with printf %q>
  ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" -o GlobalKnownHostsFile=/dev/null \
    "$SSH_TARGET" "$1"
}

hostkey_confirmed() { # deploy/known_hosts holds one key, and the owner confirmed its fingerprint out of band
  local fingerprint
  [[ -f "$KNOWN_HOSTS" ]] || return 1
  (($(grep -cvE '^[[:space:]]*(#|$)' "$KNOWN_HOSTS") == 1)) || return 1
  fingerprint="$(ssh-keygen -lf "$KNOWN_HOSTS" | awk '{print $2}')" || return 1
  [[ -n "$fingerprint" && -f "$HOSTKEY_CONFIRMED" ]] && grep -qxF -- "$fingerprint" "$HOSTKEY_CONFIRMED"
}

require_hostkey_confirmed() {
  hostkey_confirmed || die "the server host key is not confirmed: deploy/known_hosts must hold exactly one key, and its fingerprint (ssh-keygen -lf deploy/known_hosts), checked with the server admin, must be one line of $HOSTKEY_CONFIRMED"
}

# ── commit checks ────────────────────────────────────────────────────────────

validate_sha() { # <sha>
  [[ "$1" =~ $SHA_RE ]] || die "--sha must be 40 lowercase hex characters"
  git rev-parse --quiet --verify "$1^{commit}" >/dev/null || die "$1 is not a commit here: fetch first"
  git merge-base --is-ancestor "$1" "origin/$BASE_BRANCH" || die "$1 is not on origin/$BASE_BRANCH"
}

check_tracked_clean() {
  if ! git diff --quiet HEAD -- || ! git diff --cached --quiet --; then die "tracked files have uncommitted changes"; fi
}

# ── .env.prod.local: data, not code ──────────────────────────────────────────

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; } # GNU first: GNU `stat -f` prints fs info

check_env_grammar() { # LF only; empty lines, `#` comments and KEY=value from the line start; a key once
  local -x LC_ALL=C
  local line key seen=" " n=0
  # -a: a NUL byte must not turn the file into "binary" and hide the CR.
  if LC_ALL=C grep -a -q $'\r' "$ENV_SRC"; then die ".env.prod.local: CR found, only LF line ends are allowed"; fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    [[ -z "$line" || "$line" == "#"* ]] && continue
    key="${line%%=*}"
    # The line itself is never printed: it may hold a value.
    [[ "$line" == *=* && "$key" =~ $KEY_RE ]] || die ".env.prod.local line $n: not KEY=value (no export, no leading space, key [A-Z_][A-Z0-9_]*)"
    ((${#key} <= KEY_NAME_MAX)) || die ".env.prod.local line $n: the key is longer than $KEY_NAME_MAX characters"
    [[ "$seen" != *" $key "* ]] || die ".env.prod.local line $n: key $key repeats"
    seen="$seen$key "
  done <"$ENV_SRC"
}

env_value() { # <KEY> → its value; one pair of surrounding '…' or "…" is removed, nothing is expanded
  local -x LC_ALL=C
  [[ "$1" =~ $KEY_RE ]] || die "bad key name: $1"
  sed -n "s/^$1=//p" "$ENV_SRC" | sed -e "s/^'\\(.*\\)'\$/\\1/" -e 's/^"\(.*\)"$/\1/'
}

check_env() {
  [[ -f "$ENV_SRC" && ! -L "$ENV_SRC" ]] || die ".env.prod.local is missing (or is a link) in $REPO"
  [[ "$(file_mode "$ENV_SRC")" == 600 ]] || die ".env.prod.local must have mode 600"
  if git ls-files --error-unmatch -- .env.prod.local >/dev/null 2>&1; then die ".env.prod.local is tracked by git"; fi
  (($(wc -c <"$ENV_SRC") <= ENV_MAX_BYTES)) || die ".env.prod.local is larger than $ENV_MAX_BYTES bytes"
  check_env_grammar
  local key missing=()
  for key in ${PROJECT_REQUIRED_KEYS[@]+"${PROJECT_REQUIRED_KEYS[@]}"}; do
    [[ -n "$(env_value "$key")" ]] || missing+=("$key")
  done
  ((${#missing[@]} == 0)) || die "missing in .env.prod.local: ${missing[*]}"
}

env_scan_values() { # every value of 8+ characters (bytes: a superset), one per line, for the log check only
  local -x LC_ALL=C # bytes, not characters: a non-UTF-8 value must not make sed fail and drop the patterns
  sed -n 's/^[A-Z_][A-Z0-9_]*=//p' "$ENV_SRC" | sed -e "s/^'\\(.*\\)'\$/\\1/" -e 's/^"\(.*\)"$/\1/' | awk 'length($0) >= 8'
}

secret_scan() { # <log file> → how many prod values appear in it; the values stay inside the pipes
  local count status=0
  [[ -f "$ENV_SRC" ]] || { say 0; return 0; } # no prod values on this machine, nothing to leak
  # LC_ALL=C and -a: GNU grep 3.5+ stops printing -o matches after a NUL byte, or on bytes that are not
  # UTF-8 under a UTF-8 locale; the leak would go uncounted and the log would not be quarantined.
  count="$(LC_ALL=C grep -a -o -F -f <(env_scan_values) -- "$1" | LC_ALL=C sort -u | wc -l)" || status=$?
  ((status <= 1)) || return 1 # grep: 1 = no match, 2 = error
  printf '%s\n' "$((count))"
}

# ── release state on the server (read-only) ──────────────────────────────────

state_field() { sed -n "s/^$2=//p" <<<"$1"; }

# shellcheck disable=SC2016 # the single-quoted `$(…)` runs on the server, not here
remote_releases() { # current/previous/deploying, each validated: the server is less trusted than this machine
  local facts field value
  facts="$(ssh_remote "$(printf 'cd %q 2>/dev/null || exit 0; echo current=$( [ -L current ] && basename "$(readlink current)" ); echo previous=$( [ -L previous ] && basename "$(readlink previous)" ); echo deploying=$( [ -d .deploying ] && cat .deploying/id 2>/dev/null )' \
    "$REMOTE_ROOT")")" || die "could not read the release state from the server"
  for field in current previous deploying; do
    value="$(state_field "$facts" "$field")"
    [[ -z "$value" || "$value" =~ $ID_RE ]] || die "the server returned a malformed $field"
  done
  printf '%s\n' "$facts"
}

releases_line() { # <facts> → the exact line the deploy runner parses; an empty field means no such release
  printf 'releases: current=%s previous=%s deploying=%s\n' \
    "$(state_field "$1" current)" "$(state_field "$1" previous)" "$(state_field "$1" deploying)"
}

OWNER_TOKEN_RE='^[0-9a-f]{32}$'
RESERVATION_TOKEN="" # set BEFORE the reservation is tried: the EXIT trap must free it even if SSH breaks after mkdir

new_owner_token() { # 32 hex characters, unique to this run (a rollback's id repeats, so the id cannot be the owner)
  local token
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$token" =~ $OWNER_TOKEN_RE ]] || die "could not make a reservation token"
  printf '%s' "$token"
}

reserve() { # <id>: atomic on the server; a second deploy or rollback stops here
  local out token
  token="$(new_owner_token)" || exit 1
  RESERVATION_TOKEN="$token"
  # On the server: HUP and PIPE are ignored so a dropped connection cannot stop between mkdir and the owner
  # file; if a file cannot be written, the directory this command just made is removed again.
  out="$(ssh_remote "$(printf 'trap "" HUP PIPE; mkdir -p %q && cd %q || exit 3; if ! mkdir .deploying 2>/dev/null; then echo busy; elif printf %%s %q > .deploying/owner && printf %%s %q > .deploying/id; then echo ok; else rm -rf .deploying; echo failed; fi' \
    "$REMOTE_ROOT" "$REMOTE_ROOT" "$token" "$1")")" || die "could not reserve the server"
  [[ "$out" != busy ]] || die "another deploy or rollback is running on the server (.deploying exists)"
  [[ "$out" == ok ]] || die "could not reserve the server"
}

# shellcheck disable=SC2016 # the single-quoted `$(…)` runs on the server, not here
release_reservation() { # EXIT trap: free the server only if .deploying holds this run's owner token
  [[ -n "$RESERVATION_TOKEN" ]] || return 0
  ssh_remote "$(printf 'cd %q && if [ "$(cat .deploying/owner 2>/dev/null)" = %q ]; then rm -rf .deploying; fi' \
    "$REMOTE_ROOT" "$RESERVATION_TOKEN")" || say "WARNING: could not clear .deploying on the server: if it is this run's (.deploying/owner), remove it there by hand"
}

# ── modes ────────────────────────────────────────────────────────────────────

check() { # <sha>: reads only, here and on the server
  validate_sha "$1"
  check_tracked_clean
  check_env
  say "commit:      $1"
  project_check "$1"
  if ! hostkey_confirmed; then
    # No `releases:` line: an empty field would claim "no release", and rollback must stay unavailable.
    say "server:      not contacted — the host key is not confirmed"
    return 0
  fi
  local facts
  facts="$(remote_releases)" # its own assignment: a failure inside `releases_line "$(…)"` would be swallowed
  releases_line "$facts"
}

deploy() { # <sha>
  local sha="$1" id facts
  validate_sha "$sha"
  check_tracked_clean
  check_env
  require_hostkey_confirmed
  facts="$(remote_releases)"
  [[ -z "$(state_field "$facts" deploying)" ]] || die "another deploy is running on the server"
  id="$sha-$(date -u +%Y%m%dT%H%M%SZ)"
  say "release: $id"
  trap release_reservation EXIT
  reserve "$id"
  project_deploy "$sha" "$id"
  say "deployed: $id"
}

rollback() { # <release id>
  [[ "$1" =~ $ID_RE ]] || die "--release must be <40-hex sha>-<UTC time YYYYMMDDTHHMMSSZ>"
  require_hostkey_confirmed
  local facts
  facts="$(remote_releases)"
  [[ "$(state_field "$facts" previous)" == "$1" ]] || die "$1 is not the previous release on the server"
  [[ -z "$(state_field "$facts" deploying)" ]] || die "another deploy is running on the server"
  trap release_reservation EXIT
  reserve "$1"
  project_rollback "$1"
  say "rolled back to $1"
}

run_logged() { # <mode function> <arg>: output to the terminal and to a log; then the log is checked for values
  mkdir -p "$LOG_DIR"
  local log code scan
  log="$LOG_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$1.log"
  # The mode runs in its own subshell WITH errexit (a bare `set +e` would switch it off inside the mode).
  set +e
  (
    set -e
    "$@"
  ) 2>&1 | tee "$log"
  code="${PIPESTATUS[0]}"
  set -e
  # Fail closed: a log that holds prod values, or could not be checked, is quarantined and the run fails,
  # even after a successful deploy (the runner then reports the outcome as unknown, not done).
  if ! scan="$(secret_scan "$log")"; then quarantine_log "$log" "the deploy log could not be checked for prod values"; fi
  say "secret values found in the deploy log: $scan"
  ((scan == 0)) || quarantine_log "$log" "prod values found in the deploy log"
  return "$code"
}

quarantine_log() { # <log> <reason>: rename to <log>.quarantine (mode 600), print STOP without values, exit 1
  local kept="$1.quarantine"
  # No `--` for chmod: BSD chmod rejects it. The path comes from LOG_DIR, never from the command line.
  if ! mv -f -- "$1" "$kept" || ! chmod 600 "$kept"; then die "$2; could not quarantine the log $1: delete it by hand"; fi
  die "$2; the log is quarantined: $kept"
}

main() {
  assert_project_part_filled
  local mode="deploy" sha="" release=""
  while (($#)); do
    case "$1" in
      --check) mode=check ;;
      --rollback) mode=rollback ;;
      --sha) sha="${2:-}"; shift ;;
      --release) release="${2:-}"; shift ;;
      *) die "unknown argument: $1" ;;
    esac
    shift
  done
  load_target
  case "$mode" in
    check) [[ -n "$sha" ]] || die "--check needs --sha"; run_logged check "$sha" ;;
    rollback) [[ -n "$release" ]] || die "--rollback needs --release"; run_logged rollback "$release" ;;
    deploy) [[ -n "$sha" ]] || die "deploy needs --sha"; run_logged deploy "$sha" ;;
  esac
}

main "$@"
