# 🚀 Server-deploy standard v1

A project that deploys to its own server (not to a platform like Vercel) can let the
owner turn on **deploy by button** in the agent monitor without terminal setup, if
its deploy script follows this standard. The deploy runner does not take commands as
text: it knows the modes, markers and files below and checks the project against
them. A project that does not follow them is set up by hand from the terminal, or
not at all.

Everything below is a **requirement**. `deploy-server.sh` next to this file is a base
that meets every point, with only the project-specific actions left to fill in.
**Start a new project from this base**, not from the reference implementation.

The reference implementation this standard was taken from (SAMGlobal's
`scripts/deploy-server.sh`) meets: the modes and their exact argv; the sha check;
the release id format; rollback only to `previous`; the `deployed:` and
`rolled back to` markers; the `releases:` line, and no `releases:` line while the
host key is not confirmed; the atomic `.deploying` reservation; `DEPLOY_LOG_DIR`.

🔴 These requirements are **new in the base, and the reference does not meet them
yet**:

- grammar v1 of `.env.prod.local` (a repeated key, `export`, a leading space, a CR,
  a key longer than 64 characters are errors);
- the checks inside the script that the file is not a link, is not tracked by git
  and is at most 64 KB;
- the fail-closed check of the log for prod values, with quarantine.

## 📍 Where things are

| What | Where | Rule |
|---|---|---|
| Deploy script | `scripts/deploy-server.sh` | committed with mode `100755`, on the prod branch |
| Marker | the script's first 30 lines | a line of its own, exactly `# monitorex-deploy-contract: 1` |
| Prod values | `.env.prod.local` in the repository root | see "Prod values" |
| Deploy files | `deploy/` | server-side script, `target.env`, `known_hosts`, … |

🔴 **The marker is read from the prod branch, not from a working folder.** Without it
the runner reports `no_contract_marker` and the toggle stays off. Do not edit,
indent or move the line; the number is the standard's version.

## ⌨️ Modes and exact argv

The runner calls the script with exactly these arguments, from the repository root,
and nothing else:

| Mode | argv | Writes? |
|---|---|---|
| CHECK | `scripts/deploy-server.sh --check --sha <sha>` | 🔴 never: reads the repository, the env file and the server |
| DEPLOY | `scripts/deploy-server.sh --sha <sha>` | deploys exactly that commit |
| ROLLBACK | `scripts/deploy-server.sh --rollback --release <id>` | switches back to `<id>` |

- `<sha>` is 40 lowercase hex characters, and the commit is an ancestor of
  `origin/<prod branch>` (`git merge-base --is-ancestor <sha> origin/<base>`).
  Anything else → refuse.
- `<id>` is a release id: `<sha>-<UTC time>`, the time as `YYYYMMDDTHHMMSSZ`
  (`date -u +%Y%m%dT%H%M%SZ`), for example
  `0123456789abcdef0123456789abcdef01234567-20261201T090000Z`. DEPLOY makes the id;
  ROLLBACK refuses an id of any other shape.
- 🔴 **ROLLBACK goes only to `previous`**: the script re-reads the server and refuses
  unless `<id>` is the release `previous` points to right now.
- Every deploy and every rollback starts from the owner's button in the chat. The
  project's own agent never runs DEPLOY or ROLLBACK by itself.

## 🚦 Exit codes and markers

| Mode | Success | Failure |
|---|---|---|
| CHECK | exit `0` | exit `≠ 0` |
| DEPLOY | exit `0` **and** a printed line starting with `deployed: <id>` | anything else |
| ROLLBACK | exit `0` **and** a printed line starting with `rolled back to <id>` | anything else |

The marker lines, exactly as the runner looks for them (stdout or stderr, as a
substring, text after the id is allowed):

```text
deployed: 0123456789abcdef0123456789abcdef01234567-20261202T100000Z
rolled back to fedcba9876543210fedcba9876543210fedcba98-20261201T090000Z
```

- Print the marker **last**, only after the server really runs the new release.
- 🔴 For DEPLOY and ROLLBACK, a non-zero exit or a missing marker is reported as
  "outcome unknown", not "failed": a failed script does not prove the server did not
  change. Do not print the marker anywhere else, not even inside an error message.
- `STOP: <reason>` on stderr and exit `1` is the convention for a refusal.

## 🔎 The `releases:` line (CHECK)

CHECK prints the server's release state as one line, after it has really read the
server:

```text
releases: current=0123456789abcdef0123456789abcdef01234567-20261202T100000Z previous=fedcba9876543210fedcba9876543210fedcba98-20261201T090000Z deploying=
```

- Starts with `releases:` (leading and trailing spaces are ignored; extra spaces
  between the fields are fine). Three fields `current=`, `previous=`, `deploying=`,
  separated by whitespace; each value is a release id or **empty**.
- An empty field means "there is no such release": no previous release, nothing
  being deployed. An empty `previous=` makes rollback unavailable.
- 🔴 **Without this line the runner never offers a rollback**: it takes `previous`
  from the line of a fresh CHECK and puts the whole line into the owner's rollback
  question. So the line must be plain printable text, no control characters, at most
  1000 characters; the last `releases:` line of the output wins.
- 🔴 **Server not reached → no `releases:` line at all.** An empty field claims "no
  release", which is false when the server was not asked.

## 🔐 Prod values: `.env.prod.local`

- Mode `600`, a regular file (not a link), not tracked by git (listed in
  `.gitignore`), at most 64 KB, in the repository root.
- 🔴 **Written only by the owner.** The project's agent works in a sandbox that
  denies writes to this file; a new key is a question to the owner (the key's name
  and why), the owner types the value. The runner shows the owner only key names and
  what changed, never values.
- 🔴 **Data, not code.** The script parses it as `KEY=VALUE` lines. Never `source`,
  `.`, `eval`, `export $(…)`, `set -a`, or anything else that runs the file as shell.
  A value is everything after the first `=`; one pair of surrounding `'…'` or `"…"` is
  removed; nothing inside is expanded.
- 🔴 **Values are never printed**, passed as command arguments, put into a remote
  command line, or written to git. Key names may be printed.

### Grammar v1

The runner checks the same grammar before it turns the toggle on; the script refuses
the file the same way:

- line ends: **LF only**; a CR anywhere is an error;
- each line is one of: empty; a comment starting with `#` in the first column;
  `KEY=value` where `KEY` matches `^[A-Z_][A-Z0-9_]*$`, is at most 64 characters
  long and starts at the first column;
- an error: `export KEY=…`, a leading space or tab, a lowercase key, a key longer
  than 64 characters, a line without `=`, a key that repeats.

Errors name the line number and, for a repeat, the key, never the line's content.

## 📜 Log

- The script writes its raw log under **`$DEPLOY_LOG_DIR`** when the variable is set;
  without it, under a folder of the user's home.
- 🔴 **Under the runner the raw log does not outlive the job.** The runner sets
  `DEPLOY_LOG_DIR` inside the job's own temporary folder and deletes that folder,
  with the clone, when the script ends. What stays is the runner's own log of the
  job, with every prod value masked: `dev-deploy-logs/<job id>.log` in the runner's
  data folder.
- 🔴 No secrets in the log: after each run the script checks the log for every
  value from `.env.prod.local` (8+ characters) and prints only how many it found.
  🔴 **Found any, or the check itself failed → fail closed:** the log is renamed to
  `<log>.quarantine` (mode `600`), `STOP: … the log is quarantined: <path>` goes to
  stderr without any value, and the script exits `≠ 0`, even after a successful
  deploy. The runner then reports the outcome as unknown. The owner finds the output
  that leaked and fixes it: under the runner from its masked log of the job (the
  quarantined file is gone with the job folder), on a manual run from the
  quarantined file at the printed path.
- The runner starts the script with exactly these variables: `HOME`, `USER`,
  `LOGNAME`, `LANG`, `TMPDIR`, `PATH`, `DEPLOY_LOG_DIR`. No ssh-agent, no tokens:
  the script must not rely on anything else from the environment.

## 🖥️ Server access

- SSH with a key file dedicated to the deploy, `BatchMode=yes`.
- 🔴 **The host key is pinned:** `StrictHostKeyChecking=yes`, the project's own
  `deploy/known_hosts` with exactly one key, `GlobalKnownHostsFile=/dev/null`. The
  owner confirms the key's fingerprint with the server admin out of band before the
  first deploy; until then CHECK does not contact the server and DEPLOY/ROLLBACK
  refuse.
- Remote command lines are built with `printf %q`; text read from the server is
  validated before use (the server is trusted less than the deploy machine).
- One deploy or rollback at a time: an atomic reservation on the server
  (`mkdir .deploying`, the release id in `.deploying/id`), reported by CHECK as
  `deploying=`. The base also writes `.deploying/owner`, a random token of this run.
  It remembers the token before it tries the reservation, and on exit it removes
  `.deploying` only while `owner` holds that token. So a connection that drops right
  after `mkdir` does not leave the server busy, as long as the exit trap can still reach
  the server; if it cannot, `.deploying` stays, the script prints a WARNING and the owner
  removes it by hand. Another run's reservation is never touched (a rollback's id can
  repeat, the token cannot).

## 🗂️ The `deploy/` folder

Files the deploy itself runs or trusts (the server-side script, `target.env`,
`known_hosts`, compose files) live in `deploy/`. The runner shows the owner which of
them, and whether the script itself, changed since the last deploy, in the deploy
question.

## 🤖 The project's agent

The project's development agent works in a sandbox: it cannot write
`.env.prod.local` and does not run the script itself. It may ask the runner for a
CHECK (the first one, and one after the configuration or the tree changed, also waits
for the owner's button), and it may change the script and `deploy/` through the
normal review and merge; those changes are shown to the owner before the next
deploy.
