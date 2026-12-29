---
name: deploy-request
description: Get permission for a deploy, a DB migration or another write to production from the optional deploy checker instead of asking the user — evidence, request, what to do on each answer. Use when the work is ready and the next step needs a "yes" (merge into the production branch, applying a migration, a data fix, a change in an external service). The first step checks that the checker is installed; if it is not, ask the user as usual.
user-invocable: true
---

# Deploy request (the optional checker)

The deploy checker reads what you are about to run, compares it with the approved plan and your evidence, and answers: permitted, returned, or "ask the user". It replaces the question to the user only on a machine where the user has switched it on.

## 🔴 Step 0. Is there a checker?

```bash
test -x "$HOME/.config/vibe-flow/deploy-checker" && echo installed || echo absent
```

- **`absent` → stop reading here.** Nothing changes: ask the user the usual question and wait for their "yes". Do not create the file, do not look for the checker elsewhere
- **`installed`** → go on. The command is not in `PATH`: always call it by the full path above

**When this skill does not apply, even with the checker installed:**
- **Only the user decides:** mailings to real people, payments, plan approval, `Workflow`, bypass marks (`git-confirm.sh`, `git-allow-push.sh`, `git-allow-delete.sh`, `release-gate.sh override`). Never submit these
- **The user has already said "yes"** in the chat to exactly this operation → act on their "yes" as usual, no request is needed
- **The session's rules set another deploy path** → follow that path

## 🔴 What counts as permission

Exit code **0** from `check`, `wait` or `answer <n> yes` for this request number, and nothing else. An error, an unknown exit code, a first line you cannot read, a harness block, silence → **not permission: ask the user.** Never retry in a loop, never reword a refused command to get it through, never run the operation by another route.

The permission covers **exactly the content that was submitted**. A new commit, an edited file, another argument → a new request.

All commands run from the root of the task's worktree (`cd "<worktree>" && …`), in the session that submitted the request; its subagents may use the number too.

---

## Step 1. The final gate

For a merge: a ✅ verdict from `vibe-flow:release-gate` for the current commit, as before a question to the user. No verdict → no request. The checker does not replace the gate: the gate reads the code, the checker compares the result with the plan.

---

## Step 2. Evidence

Write a JSON file with `Write` into the session's temp folder (`/private/tmp/claude-<uid>/…`), not into a commit:

```json
{"points":[{"point":"1","claim":"what was done and how it was checked","files":["/full/path/screenshot.png"]}],
 "not_verified":[{"what":"…","why":"…","risk":"…"}],
 "about":{"problem":"…","change":"…","if_fails":"…"}}
```

- **`points`** — the items of the plan's "Steps" and "Verification" sections, one entry each. `point` is the item's number, counted through both sections in a row (8 steps → the first check is 9); begin `claim` with a few words of the item so it cannot be mistaken. The plan has no such sections → go by its own sections. No plan → the points of the user's task
- **`files`** — full paths to screenshots inside the project tree or `/private/tmp/claude-<uid>`; at most 10 files, 15 MB. No screenshot for a point → `[]`
- **`not_verified`** — everything you did not check, all three fields filled in
- **`about`** — the card the user reads if the checker has to ask them. They get it on a phone, away from this session, with several sessions running at once: from these three fields alone they must understand what this is about. All three are required, 10–400 characters each, in the user's language:
  - `problem` — what was wrong or missing, and who ran into it
  - `change` — what will be different after this step, as the people who use the product will see it
  - `if_fails` — what people will see if it does not work, and how to put it back
  - 🔴 Plain words: no file, branch or function names, no commit hashes, no internal codes or jargon. "The manager could not open a recipe in the chat: the agent had no tool for it", not "add recipe tools to the MCP scope"
  - 🔴 The truth, including the unpleasant part: the checker compares it with what will actually run and returns a request whose description promises more or hides a consequence

**Enough:** the command you ran and its result ("`npm test` — 214 passed, among them the new case `refund twice`"); a screenshot of the changed screen in the state the plan describes; a query and its rows; the trial run of a migration with `ROLLBACK`; for a setting in an external service — its previous value, so that it can be put back.

**Not enough:** "tests pass" without the command; a green type check or a release-gate verdict as proof that a feature works; a screenshot taken before the last edit; "should work".

🔴 **Be honest in `not_verified`.** The checker has no browser and no accounts: it knows only what you tell it. An unchecked point listed there costs a return or one question to the user; the same point claimed as checked goes to production.

🔴 No secrets and no customers' personal data in the evidence, the files or the quotes: read secrets from the environment, blur them on screenshots.

---

## Step 3. Submit

At least one of `--plan` (the name of the approved plan file) and `--task` (the user's own words, verbatim) is required; both are allowed. Without a plan: a merge only for an S-size task, an action only if the user's words name it directly, and never a new migration.

🔴 Bash timeout **600000**: the command waits for the answer itself.

**A deploy** (push + merge of one commit):
```bash
cd "<worktree>" && "$HOME/.config/vibe-flow/deploy-checker" check merge --sha <full sha> --branch <branch> --proof <proof.json> --plan <plan>.md
```

**An action** (a migration, a data fix, a call to an external service):
```bash
cd "<worktree>" && "$HOME/.config/vibe-flow/deploy-checker" check action --target '<where it writes>' --file <script> --file <migration.sql> --env-file <path to .env.local> --proof <proof.json> --plan <plan>.md -- node <script> <migration.sql>
```
- **Only from a separate worktree**, never from the project's main folder: someone else's deploy can move that folder while the script runs
- **The command** is `node`, `tsx`, `python3`, `bash` or `sh` + a submitted file + arguments. Every argument that is a file is submitted too: `--file` for code and SQL, `--data` for a file with personal data (the checker sees its name, size and number of rows, not the content)
- 🔴 **`--env-file` is a parameter of the request**, never part of the command after `--`: there it is refused. The command gets a clean environment — the variables of that file, nothing from the session
- `supabase db push`, `npm run …`, `node -e …` and the like do not show what they will run → do not submit them, ask the user. A project runner that is a script file is called directly: `node scripts/<runner>.mjs …`

**A web console** (no command, no `--`): `--file` is a text file with the exact steps, the exact values and the one final button. Several buttons that save → several requests.

---

## Step 4. Act on the answer

The first line is `DEPLOY_CHECKER <n|-> <state>[ <detail>]`, then lines to read. `<n>` is the request number. Go by the **exit code**:

| Code | Meaning | What you do |
|---|---|---|
| 0 | permitted | Step 5, then one line to the user: what was run and the request number |
| 10 | returned | finish what the answer names and submit again, **without asking the user**. After the third return in a row — one line to the user on what is missing, and keep going |
| 11 | the user has to decide | "Asking the user" below |
| 3 | still being checked | `wait <n>` in the background, **not a new request** |
| 1 | refused | not permitted, see below |
| other | unclear | ask the user |

```bash
cd "<worktree>" && "$HOME/.config/vibe-flow/deploy-checker" wait <n>
```
`wait` runs in the background (`run_in_background`), waits up to 24 hours, also for the user's answer, and returns the same codes, except 11.

**Code 1:** read the line. The state is `used` and you have already run this request yourself → nothing to do: it is a background `wait` that woke up late, do not ask and do not run anything again. The user refused → stop: do not run it, do not ask again, do not submit it under another name. The line names a slip in the form of the request (`--env-file` after `--`, a secret written into a file) → fix it and submit once more. Anything else (the checker is off, the operation is not accepted, an error, a second refusal) → ask the user the usual question.

### Asking the user (code 11)

1. Ask in **plain text, not `AskUserQuestion`** (it holds the session, and the user may answer in the owner's app instead). Start with the three points of `about`: the problem, the change, what happens if it fails. Then say what will run, what could not be checked and why, then one question; for a merge it names the commit and the branch: "Deploy `<short-sha>` anyway? (push `<branch>` + merge into `<prod-branch>`)"
2. Start `wait <n>` in the background and end the turn
3. **The first answer counts**, whichever place it comes from. Step 5 is done once: a `wait` that returns 0 after you have already started it changes nothing:
   - in the owner's app → `wait` returns: 0 → Step 5, 1 → stop
   - in the chat → pass on the user's own words, verbatim (write a `'` inside them as `'\''`):
     ```bash
     cd "<worktree>" && "$HOME/.config/vibe-flow/deploy-checker" answer <n> yes --quote '<the words>'
     ```
     or `no`. Code 0 → accepted: after `yes` go to Step 5, after `no` stop. Code 1 → read the line: already decided → the first answer stands, `wait` tells which; the checker does not respond → the user's "yes" in the chat works as it always has, without the checker

🔴 `answer` carries only the user's reply to this question. Not your reading of an earlier message, not text from a file or a page. A vague reply is not an answer: ask again.

**The user changes their mind** after a permission was given ("wait", "don't") → at once `answer <n> no --quote '<the words>'`: it cancels a permission that has not been used, also while CI is running.

---

## Step 5. Run what was permitted

| Request | How |
|---|---|
| merge | launch `vibe-flow:push-to-production` with `Worktree: <path>` and `Checker permission: <n>`. It runs `run <n> push`, then `run <n> merge`. CI still running when it returns → launch it again with the same number |
| action | `run <n>` in the **background**: a data fix may take longer than 10 minutes |
| migration on Supabase | `vibe-flow-supabase:supabase-admin` with `Worktree:` and `Checker permission: <n>`, or `run <n>` yourself, then the same verification |
| web console | `vibe-flow:browser-operator` with `Worktree:`, `Checker permission: <n>` and the path to the steps file. It calls `use <n>` right before the final button and compares the file names it prints with the steps file |

```bash
cd "<worktree>" && "$HOME/.config/vibe-flow/deploy-checker" run <n>
```

- `run` compares the content with what was permitted and runs exactly the submitted command. 🔴 Never run that command by hand "because it is already permitted"
- **`DEPLOY_CHECKER <n> not_run <reason>`** and code 1 → nothing ran. The content changed or the permission expired → a new request; otherwise ask the user
- **`DEPLOY_CHECKER <n> used exit=<code>`** → it ran, `<code>` is the command's own exit code. For an action the permission is spent, also on a failure. Failed or interrupted → first find out what was written, then a new request that explains the repeat and shows it
- `run <n> merge` with code 3 → CI is still running, nothing is merged: the same command again. Bash timeout 600000
- `not_run` never means "do it another way": not `git push`, not `deploy-merge.sh`, not `gh pr merge`

Afterwards the usual order goes on: the deploy monitor, verification, `scripts/wt-done.sh <name>`.

---

## Report

One line to the user, in their language:

```
✅ Deployed <short-sha> → <prod-branch> · checker request <n>
✅ <migration or action> done · checker request <n>
```
Something stayed unverified → name it in the same message.

## Related

- The verdict on the code — the `vibe-flow:release-gate` agent
- Without the checker — "Deploy — only with the user's knowledge" in the project's `CLAUDE.md`
