---
name: plan-mode-review
description: Mandatory Plan Mode procedure — live verification of assumptions about external systems, a batch of plan reviewers (plan-reviewer, access-control-reviewer, security-reviewer, performance-reviewer when the plan touches load, project domain reviewers; after the batch, in a separate message, orchestration-router), scores against a single rubric, an external critic on a different model (codex-plan-critic, if Codex CLI is installed), and a defect-class gate (open critical/high findings block the plan; the score is a metric), a plan size check so the approval window can show the plan, up to 3 rounds of auto-fixing, mandatory user questions and the plan format. Load IMMEDIATELY after the plan is written to a file and BEFORE calling ExitPlanMode.
---

# Plan Mode procedure

Copy the prohibitions ("do NOT call `ExitPlanMode` until…") into the project's `CLAUDE.md` as well, so they stay in force even if the skill fails to load.

**Order:** write the plan to a file → **verify assumptions about external systems live** (LIVE FACTS RULE) → launch the reviewer batch (in one message, in parallel), **each reviewer gives a score and a count of blocking findings per the rubric** → when the batch is back, run `vibe-flow:orchestration-router` **in a separate message** → ask the user the mandatory questions (only those a reviewer marked: `🔴 USER QUESTION REQUIRED`, `❓ DECISION NEEDED`) → `vibe-flow:codex-plan-critic` (external review on a different model, if Codex is installed; full review in round 1, re-check in rounds 2–3) → **defect-class gate** → **size check** (`plan-size.py`, see PLAN SIZE RULE) → show the plain summary of the plan (the main session writes it) + reviewer sections + the breakdown of the critic's findings + the orchestration verdict → `ExitPlanMode` only after approval.

🔴 **Two-model gate:** if Codex CLI is installed, the plan goes to implementation only when **neither the Claude reviewers nor the external critic have any open `critical`/`high` findings**. One model cannot wave a plan through alone. If Codex is not installed, the Claude reviewers hold the gate (see CODEX CRITIC RULE). The score is computed and shown but is not the gate; for why, see PLAN GATE RULE.

**Language:** talk to the user in the user's language (questions, the gate table, summaries). The plan file and the reviewer sections may stay in English; the plain summary the main session writes for the user goes in the user's language.

---

## LIVE FACTS RULE

**Every plan must list its assumptions about external systems and verify them live — BEFORE the reviewers and BEFORE `ExitPlanMode`.**

**Where the rule comes from.** In one real plan, the predicate "the record belongs to the needed category" read the wrong field of an external API: one with a similar name but a different meaning, under which the needed record was indistinguishable from an unrelated one. This survived **nine review passes**: six Claude reviewers and three rounds of the external critic. Nobody could catch it, because checking required a live API request and reviewers read text. The plan honestly wrote "which field is right: check first thing during implementation", and everyone relaxed. The defect reached production and was caught by a browser smoke test. **Nine passes over the text did not replace one live request.**

**What counts as an assumption about an external system** is any claim about something that is not in our code and cannot be derived by reading the repository:

- the name, type or semantics of a field in an external API (payments, CRM, accounting system, telephony, mail, maps, LLM provider);
- what exactly an endpoint or report returns: the set of values, units, sign, time zone, whether taxes are included, whether there is pagination;
- what an entity is called in someone else's reference data (account, payment type, status, role);
- the actual state of production: whether a table has rows, how many users have a flag on, which values really occur.

**The `## 🔬 Verify live` section is mandatory in the plan** if such assumptions exist. The format is a table where every row is closed by a **fact**, not an intention:

```markdown
## 🔬 Verify live

| Assumption | How verified | Fact | What it affects |
|---|---|---|---|
| The "order paid" flag is the `status` field in the payments API response | `GET /orders/{id}` on a test order, key from the environment | ❌ wrong: `status` is the delivery status. Payment is carried by `payment.state = "captured"` | The "issue receipt" predicate: on the wrong field, an unpaid order would also get a receipt |
| The `beta_reports` flag is on for only two customers | DB query: select customers with the flag on | ✅ 2 rows | Feature reach, whether a data migration is needed |
```

- **"We'll check during implementation" does not fill a row.** That wording is exactly the defect: it moves the check to a place where nobody will demand it anymore
- **Checking is cheap:** an API request, a one-off script or a DB query. Minutes, versus a review round of tens of minutes. Examples:
  - API: `printf 'header = "Authorization: Bearer %s"\n' "$API_TOKEN" | curl -sS -K - https://api.example.com/v1/orders/123` — the token comes from the environment and lands neither in argv nor in shell history
  - DB: a one-off script that reads keys from the environment (`node --env-file=.env …`, `python` with `dotenv`, `psql` with `PG*` variables)
  - **Delete the temporary script** as soon as the fact is written into the plan
- 🔴 **Secrets only from the environment:** no literal tokens in `curl`, in `-e`/`-c` code or in arguments — they stay in shell history and in the session log
- 🔴 **A live check is read-only.** Writing to a live external system to verify an assumption requires the user's explicit "yes"
- 🔴 **A check in the browser (Claude in Chrome): `tabs_context_mcp` with no arguments, then, if the session has no tabs, `navigate` with `url` and without `tabId`.** With tabs already open, pass the `tabId` of your own free tab: without it the page loads over the first one. `tabs_context_mcp` with `createIfEmpty` and `tabs_create_mcp` stop a Plan Mode session with an Allow/Deny window, even with bypass permissions on, and the plan waits until the user is back at the keyboard
- 🔴 **The live check happens BEFORE the reviewer batch**, not after: reviewers must read the plan with the facts already filled in. Otherwise they will again just check the text for self-consistency
- **What cannot be verified** (no access, no test account, the effect is visible only after a write) — the row stays with an explicit `⚠️ not verified` and a **mandatory fallback** in the plan: what the code does if the assumption turns out to be wrong. An unverified assumption without a fallback is a blocking finding (`high` per the rubric)
- **Reviewers check completeness, not correctness:** their job is to notice an assumption that is missing from the table. Correctness has already been established by the fact
- **Self-exclusion:** a plan with no calls to external systems (pure refactoring, markup, translations) does not add the section

## REVIEW BATCH RULE

**AUTOMATICALLY** launch the reviewer batch after the plan is written to a file and the live facts are filled in, but **BEFORE `ExitPlanMode`** — **in one message, in parallel** (several Agent calls in one response), not sequentially. Give each one the path to the plan file and the rubric block (see PLAN SCORING RULE). `vibe-flow:orchestration-router` is **not part of** the batch — it runs **in a separate message after the whole batch has returned** (see below).

| Reviewer | What it checks | What it appends to the plan |
|---|---|---|
| `vibe-flow:plan-reviewer` | Completeness of the `## 🔬 Verify live` section; step and rollout order; compatibility with what is already released and running; consistency of the steps; which tests to update or add | `## 🧭 Plan review (plan-reviewer)` |
| `vibe-flow:access-control-reviewer` | Who will see the new feature/section/data: roles, permissions, isolation between users/customers, RLS, enablement flags | `## 🔒 Access control` + a user question if needed |
| `vibe-flow:security-reviewer` | Vulnerabilities, authorization/authentication, injections, XSS, unsafe endpoints and webhooks, secrets | `## 🛡️ Security` |
| `vibe-flow:performance-reviewer` — **only on its condition**, see below | Load: heavy queries, indexes, N+1, unfiltered subscriptions, background jobs with overlapping runs, caching, memory/CPU | `## ⚡ Performance` |
| Project domain reviewers | See below | Their own sections |
| `vibe-flow:orchestration-router` | **In a separate message after the batch** — what to implement the plan with | `## 🚀 Implementation orchestration` |

- 🔴 **Extension rule:** if the project's `.claude/agents/` has its own domain plan reviewers (their `description` says they review the plan in Plan Mode / before `ExitPlanMode`), launch them **in the same batch**, with the same rubric block — **but only when the plan touches their domain**: the paths, systems or topics their `description` names. Otherwise do not launch them and write the gate row `| <reviewer> | ⚪ not run: the plan does not touch <domain> |`. Why: a measured project reviewer ran on 20 of 27 plans and answered "not required" in 25 of 30 runs, at an Opus price and ~7 minutes each
- ⚡ **`performance-reviewer` runs only when the plan adds or changes at least one of:** database queries, tables or indexes; lists, reports or analytics over stored data; realtime subscriptions or polling; cron, queues or background jobs; middleware; data import or sync; calls to external APIs or LLMs; caching; processing of large files or many records in memory (export, PDF, images); time or memory limits of functions or the build; heavy client pages. Otherwise do not launch it and write the gate row `| performance | ⚪ not run: the plan does not touch load |`. In doubt — launch it. If a fix in a later round brings in something from this list, launch it in that round. A project's own condition in `CLAUDE.md` wins over this one. Why: in four days of December 2026 it took 49 runs on 38 plans and raised 2 blocking findings, both on one plan with an external API and a queue
- `security-reviewer` and `performance-reviewer` **do not duplicate** each other: security is safety and permissions, performance is load
- 🔴 **Reviewers change the plan file ONLY via `Edit`** — append or replace their own section. `Write` on the plan file is forbidden: batch agents write to one file at the same time, and a whole-file overwrite wipes out the sections neighbors appended after the read. For a project domain reviewer that has `Write` in its `tools`, add this rule to its prompt
- 🔴 **No temporary files in the plans directory.** The plans directory is the project's `plansDirectory` (the kit sets `.plans`, git-ignored) or, in older installs, the Claude config directory (`~/.claude/plans`, sometimes reached through a symlink), where Claude Code asks for manual confirmation on every write — even in bypass-permissions mode. Either way it is not a scratch space. Copies, slices (`sed -n … >`) and drafts go only to the session scratchpad (or `mktemp -d` if there is none); in the plans directory only the plan file itself changes, and only via `Edit` — plus its two permanent companions next to it: `<plan>-crew.md` (written by `team-planner`) and `<plan>-history.md` (written by `plan-size.py archive`, see PLAN SIZE RULE). If a reviewer wrote its section into its own agent plan file (`<plan>-agent-<id>.md`) instead of the main one, the main session moves the section with `Read` + `Edit` of the main plan — not with `cp`, `>` or `Write`. Give each reviewer the absolute path of the main plan file and tell it to edit that file, not its own
- A reviewer with nothing to check in the plan **self-excludes** ("✅ not required") — that is a normal outcome, not a failure
- **Report the results of all reviewers** to the user **BEFORE** `ExitPlanMode`, so the findings enter the plan before approval
- **Do NOT call `ExitPlanMode`** until every reviewer in the batch has finished

### 📋 Plain summary — written by the main session

- **Goal:** the user understands the plan and can change it BEFORE approving
- 🔴 **The main session writes it itself**, in the user's language, and shows it in the chat right before `ExitPlanMode`, after the last round — from the plan as it stands now, not from an earlier version
- **What is in it:** what the problem is; what will be done, step by step, one simple sentence each; what changes for the user; what touches money, personal data or permissions; which steps will need a separate "yes" (a migration, a deploy, a write to a live system); the main risk, named directly. No jargon: "data protection in the database", not "RLS policy"
- **Do NOT call `ExitPlanMode`** until this summary has been shown
- **An older rules block in the project's `CLAUDE.md`** may still say "until the user has read the simplified plan from `vibe-flow:plan-reviewer`": this summary is what fulfils it. Do not relaunch the agent for a retelling
- **Why not a reviewer:** a subagent's reply is not visible to the user. Measured over a month (357 `plan-reviewer` runs followed by an approval request): the agent wrote a retelling, and no message of the main session repeated even half of its words — the main session wrote its own

### 🧭 plan-reviewer

- **Goal:** catch what no other reviewer owns — an unverified assumption, a rollout order that breaks between two steps, a change that a released app, a worker or saved state will not survive, steps that contradict each other — and name the tests to **update**, to **add**, or say that none are needed
- It does not retell the plan and does not compare options; its reply is as short as everyone else's
- **Add to the `plan-reviewer` prompt:**
  ```
  Check the "## 🔬 Verify live" section: did all of the plan's assumptions about
  external systems make it in, and is each closed by a fact rather than an
  intention? An assumption that stayed in the plan text and did not reach the
  table is a rubric deduction (−2.0 if access control or the data source depends
  on it, otherwise −1.0).
  ```
- **Tests: it only recommends**, it does not write or change them. 🔴 **Red first:** for a bug fix in logic or a new pure function its section must contain `### 🔴 Red first` (test file, case, why it fails now); without it — `high`. The plan's `## 📌 Steps` then contains the step "test → red run → code". This is not checked automatically — it holds on this review and on the `test-runner` report
- 🔴 **Apply the test recommendation, do not ask:** write it into the plan as the line `Tests: <what> — as recommended` and show it in the summary before `ExitPlanMode`. Ask via `AskUserQuestion` **only** if the reviewer's reply starts with the marker `❓ DECISION NEEDED` (the project has no test setup at all; the recommended test writes to a shared database; or the recommendation is to skip tests although covered logic changes) — then write the answer into the plan **before** `ExitPlanMode`. Why: over 52 such questions the user chose the recommended option 52 times
- **Why there is no separate tests reviewer:** there was one. Measured over a month and 199 plans, it took 405 runs and found 4 real defects that were then fixed, on 1 plan; its useful part was the list of tests, and that list does not need its own agent

### 🔒 access-control-reviewer

- **Goal:** a new feature must not silently become visible to everyone — and must not silently end up visible to no one. The decision "who gets it enabled" is made **explicitly**
- 🔴 **ASK THE USER:** if the subagent returned the line `🔴 USER QUESTION REQUIRED`, the main session **MUST** ask the question via `AskUserQuestion`, taking `header`, `question` and all answer options (`options`) **verbatim** from the `### ❓ Question for the user` block in the plan file, and write the answer into the plan — **BEFORE** `ExitPlanMode`, so the decision makes it into implementation
- **Why the main session asks, not the agent:** `AskUserQuestion` is unavailable in subagents — the subagent only prepares the question
- **Do NOT decide for the user:** "enable for everyone" / "only for me" / "we'll sort it out later" without an explicit answer is forbidden
- 🔴 **Rollout order:** if access to the feature is switched on by data (a flag or a setting in the DB), the data migration is applied **first**, the code deploy **after**. The reverse order opens a window in which the feature is visible to the wrong people or switched off for everyone
- **Do NOT call `ExitPlanMode`** until `access-control-reviewer` has finished **and** (if it raised the marker) the user's answer is written into the plan

### 🚀 orchestration-router

- 🔴 Launch **IN A SEPARATE MESSAGE, after the whole reviewer batch has returned** — not in the same batch. Two reasons: it must see the sections the other reviewers have already appended (their edits change the scale of the work), and its write to the plan file must not coincide in time with theirs
- **Goal:** consciously choose the implementation mechanism — **Workflow** (a deterministic JS script), an **agent crew** (parallel groups of `Agent` calls) or **direct execution**
- It launches nothing and writes no scripts — it only recommends
- **GOTCHA:** Workflow **requires the user's explicit "yes"** — the router only advises

## PLAN SCORING RULE

**Every plan reviewer must give a score of 0–10 against a single rubric** — `${CLAUDE_SKILL_DIR}/rubric.md`.

- The package's reviewers know the rubric themselves, but **the main session appends the block below to the prompt of EVERY reviewer** — including the project's domain reviewers, who know nothing about the rubric:
  ```
  Read the rubric ${CLAUDE_SKILL_DIR}/rubric.md and finish your section with the
  line "**Score: X.X / 10** · blocking (critical/high): N" plus a "Deductions:"
  line listing every deduction and its weight. The score is derived from the
  deductions, not assigned.

  The gate goes NOT by score but by blocking findings: only critical
  (weight −4.0/−3.0) and high (weight −2.5/−2.0) findings hold the plan. Each
  such finding must name a failure scenario: under which inputs or state what
  breaks. A finding without a scenario is downgraded to medium and does not
  hold the gate. Do not inflate severity "just in case" and do not deflate it
  to make the plan pass.

  Keep every line of your section under 800 characters: a table cell that
  needs a paragraph gets a short cell and a note in a list under the table.
  Long lines can stop the approval window from showing the plan.

  Your reply in chat: at most 3 lines and 400 characters — verdict, score,
  blocking findings by ID. The details live only in your plan section. If you
  have a marker for the main session (🔴 USER QUESTION REQUIRED, ❓ DECISION
  NEEDED), the FIRST line of the reply is exactly that marker; it does not
  count toward the limit.
  ```
- **The chat-reply limit applies to every reviewer**, `plan-reviewer` included. Why: reviewer replies averaged 3.5–4.8 thousand characters, all of it staying in the main session's context for the rest of the session, while the same text is in the plan file
- **Claude score = MINIMUM across all reviewers that ran.** Averaging is forbidden: one hole in data isolation must not be compensated by high scores for orchestration and tests
- **Self-excluded reviewers** ("✅ not required") are **not included** in the minimum — they have nothing to score
- 🔴 **A score without a list of deductions is invalid.** A reviewer that returns "9.5" with no breakdown or without the "blocking: N" line counts as not having run — ask them again for the deductions

## CODEX CRITIC RULE

**Why:** Claude reviewers are a single model checking itself. An external critic on a different model (Codex CLI; the model comes from the user's `~/.codex/config.toml`; reasoning effort `high` in every round) catches what Claude has a blind spot for: its own architectural habits and whatever already "looks right".

**The critic is optional to install but mandatory if installed.** `vibe-flow:codex-plan-critic` checks for its presence itself as the first step and returns one of three outcomes:

| Agent outcome | What it means | What the main session does |
|---|---|---|
| `⚪️ Critic not installed` | `codex` is not in `PATH` | The Claude reviewers hold the gate. **Once per session**, tell the user: "The external critic is not installed — the gate goes by the Claude reviewers. To install: `npm i -g @openai/codex` (or `brew install codex`), then `codex login`". Do not repeat in later rounds |
| `❌ Critic unavailable` | Codex is installed but not authorized, crashed, returned no JSON or hit the timeout | 🔴 **Gate NOT passed.** Show the user the exact error and ask: fix it and wait, or proceed without the external review at their own responsibility. Write the answer into the plan. Continuing silently is forbidden |
| A short report followed by Codex's JSON | The critic ran | Go through each finding of that JSON (below). Keep the JSON in the conversation: round 2 needs it |

- **No files between you and the critic.** The wrapper pipes the package into Codex and returns Codex's JSON verbatim in its report; nothing is written to disk. From round 2, pass that JSON back as `Previous answer:` inline in the prompt. Handle the wrapper's explicit outcome first (`⚪️ not installed`, `❌ unavailable`); a report with no parseable JSON after a run that was actually launched means `❌ Critic unavailable`
- **Effort:** `high` in every round, round 1 included (see PLAN GATE RULE). The wrapper reports the effort that actually ran
- **Codex runner:** in a session with `TGA_CODEX_RUNNER` in the process environment (the tg-assistant Dev tab), the critic switches to runner mode by itself and calls that runner instead of `codex exec`; do not name a runner in its prompt, it takes it only from the environment. The plan file and the answer file (`Answer file:` — needed only in this mode) come from the session rules (for the Dev tab: the chat folder)
- 🔴 **The main session writes the critic's section into the plan itself:** `## 🧑‍⚖️ External Codex review` — per round: verdict, score, blocking IDs, statuses of the previous findings; the decisions go into `## 🧾 Review decisions`. The wrapper's report is short now, and the `plan-approved` hook gives the approval mark only to a plan with a `## … Codex` section (or the `| Codex` row with its marker)
- 🔴 **Critic unavailable ≠ critic satisfied.** A Codex that is installed but crashed is neither "passed" nor "not installed". It is a stop with a question to the user
- **Order:** run **after** the whole Claude reviewer batch, when their sections and scores are already in the plan file — the critic is given the plan **together with** them. Otherwise it will deduct points for what has already been handled
- 🔴 **Codex writes NOTHING** — neither to the plan nor to the repository. The sandbox is `-s read-only`, the wrapper agent has no `Edit`/`Write`. The plan's owner is the main Claude session
- 🔴 **The decision on each finding is made by Claude, not by Codex and not by the user one by one.** Claude goes through each finding, accepts or rejects it **with a justification** and shows the user the final "accepted / rejected + why" table before `ExitPlanMode`
- **Rejecting is allowed** — the critic is not the boss. But rejecting without a justification is forbidden: the table must say why the finding is wrong or inapplicable
- **Data leaves the machine:** on the first critic run in a session, tell the user in one line that the plan and code fragments are sent to an external provider (OpenAI) — the agent returns this line in the round 1 report. Codex does not open secrets (`.env*`, keys, access files) per the prompt header
- **Codex picks up the project rules itself:** it is launched from the project root and reads `AGENTS.md`; if the rules live only in `CLAUDE.md`, the wrapper agent tells it to read that too
- 🔴 **The critic runs inside Plan Mode, before the first `ExitPlanMode`.** It writes nothing (package on stdin, answer on stdout, Codex in a read-only sandbox), so Plan Mode does not stop it. Do not defer it with a `⏳ after ExitPlanMode` row. **Why:** the old wrapper kept the prompt and the answer in temp files, Plan Mode refused them, and the critic was moved past `ExitPlanMode`. Then the plan reached approval without the `Gate:` line, the approval hook wrote no mark and printed an error, and the user approved every plan twice. A wrapper that still refuses "because of Plan Mode" is an outdated plugin: that is `❌ Critic unavailable` — tell the user to update vibe-flow
- **Do NOT call `ExitPlanMode`** until `codex-plan-critic` has finished (or returned "not installed") and its findings are processed

## PLAN GATE RULE

**The gate is by defect class, not by score.**

The plan goes to implementation when **no open `critical` and `high` findings remain** — neither from the Claude reviewers nor from the external critic (if installed). The score is always computed and shown, but on its own does not block the plan.

- **Open finding** — one that has been neither accepted nor rejected with a justification. An accepted finding that has been folded into the plan is closed; one rejected **with a fact** (`file:line` or a reference to an explicit user decision) is closed too
- **The "weight ↔ severity" mapping** is hard, in `${CLAUDE_SKILL_DIR}/rubric.md`: −4.0/−3.0 = `critical`, −2.5/−2.0 = `high`, −1.5/−1.0 = `medium`, −0.5/−0.3 = `low`
- **How an accepted finding goes into the plan:** a short edit of the step it concerns (do not rewrite the step or duplicate it elsewhere) plus one row in `## 🧾 Review decisions` (ID — gist — decision — where it went). Prefer the simplest fix: when a finding targets a mechanism the plan added to fix an earlier finding, consider dropping the mechanism before adding another. Why: plans grew 7.8× from first draft to approval, and 18% of blocking findings targeted mechanisms added by earlier fixes
- 🔴 **`critical`/`high` without a failure scenario does not block.** A blocking-class finding must name under which inputs or state what breaks. Without a scenario it is downgraded to `medium` — a guard against severity inflation, which the numeric gate lacked
- 🔴 **…and a rare coincidence with recoverable harm does not block either**, unless the harm is of a dangerous class (the list is in the rubric: other tenants' data or actions, auth/signature/permission bypass incl. fail-open, secrets, money, irreversible data loss, deploy or external write without a "yes"). A dangerous class is never downgraded
- 🔴 **Rejection is a legitimate way to close a finding, not a defeat.** With a numeric gate, arguing was unprofitable: over four rounds of one plan, out of eighteen critic findings **not one** was rejected — the critic de facto got a veto. Now a rejection with a fact closes the item on a par with a fix

**Why not "≥ 9.0 on both sides".** With a weight of −2.0 for an ordinary logic defect, a 9.0 threshold meant "no more than one finding of weight 1.0" and for a plan of non-trivial size it was impassable in principle. On a real plan the critic gave 0.0 → 2.0 → 1.5, even though the plan got better from round to round and every finding was being closed. It went to implementation by the user's decision around the gate — a mechanism meant to decide turned out to be decorative. The threshold was not "lowered": it was replaced by one that measures danger, not quantity.

**If the gate is not passed — auto-fix, up to 3 rounds:**

0. **Before each round, fingerprint the plan's parts** and keep the output in the conversation: no snapshot copy, since Plan Mode lets you write only the plan file. After the fixes, compute the changed parts mechanically, not from memory — the author of the plan is the one who wants it to pass:
   ```
   python3 "${CLAUDE_PLUGIN_ROOT}/scripts/plan-sections.py" "<plan>"            # before: "<hash>\t<part>" lines
   python3 "${CLAUDE_PLUGIN_ROOT}/scripts/plan-sections.py" "<plan>" --since - <<'BEFORE'
   <the lines printed before, as is>
   BEFORE
   ```
   The second call prints the changed `## ` sections and numbered steps (new and removed ones included). It writes nothing
1. Claude fixes the plan per the **accepted** findings
2. Re-runs the reviewers whose area the fix touched — for a new score **and a new count of blocking findings** — in **re-check mode**, adding to the prompt (with the round number and the list of plan sections/steps changed since the previous round):
   ```
   Re-check round N. Your section from round N−1 is in the plan file.
   1. For each of your previous findings: closed / not closed / rejected with a
      fact (the justification is in the plan) — one line each.
   2. The parts changed since round N−1: <list> — review them in full.
   3. The rest of the plan: look only for critical/high. Do not raise new
      medium/low there — they do not block the gate and were the job of round 1.
   Replace your section whole: the closure list, new findings, the new score.
   ```
3. Re-runs `vibe-flow:codex-plan-critic` (if installed) in the same **re-check mode**: the round number, `Previous answer:` (the previous round's JSON, inline), `Changed sections:` (the list from step 0) and the decisions — accepted, rejected **with justification**. The critic runs at `high`, reports the status of every previous finding, reviews the changed parts in full and, elsewhere, raises only new `critical` or `high` of a dangerous class; a previous finding still open stays in its `findings` and keeps blocking. 🔴 Count the gate from `findings` **plus** `previous_findings`: a previous finding with status `open` or `rejection_disputed` whose previous severity was `critical`/`high` blocks even if the critic forgot to repeat it in `findings`
4. The gate is recomputed

**Why re-check mode, not a fresh review and not "only the changes".** A measurement over 68 real plans: almost half of the security reviewer's runs were rounds 2–4, each re-reading the whole plan at full price and adding about three hundred new medium/low findings, which block nothing but feed the next round. Cutting a round down to "only the changed parts" is not safe either: almost half of that reviewer's unique blocking findings came from rounds 2–4. So a re-check keeps hunting blockers across the whole plan and drops only the low-severity noise.

**Why the critic re-checks too, at `high`.** The same measurement idea on 26 plans (November 2026), after the critic moved to `xhigh` in every round: 6.2 blocking findings per run instead of 1.8, a passing round on 1 plan in 31 instead of 28 in 45, and rounds 2–3 of the critic yielded 3% real defects — the rest were rare edge cases, procedure, and mechanisms the plan had added to fix the critic's own earlier findings. Round 1 found 45 of the 53 real defects. Round 1 itself runs at `high` as well: an `xhigh` run cost almost twice the Codex tokens of a `high` one and used up the weekly Codex limit before the week ended.

🔴 **The limit is 3 rounds, hard.** A fourth round is forbidden — it burns tokens on a non-converging argument. After the third round:
- **Every blocking finding accepted and folded, or rejected with a fact** → the gate passes **without a question**, with the note "round-3 fixes not re-checked by the critic" on the `Gate:` line. Users chose "accept the fixes and go" 21 times out of 26 when asked
- **A round-3 fix touches a dangerous class** (rubric) → first a narrow re-check by `vibe-flow:security-reviewer` of that fix only; a new blocking finding there → ask the user
- **A blocking finding cannot be folded without the user's decision** (it changes the scope, the UX or an agreed decision), or the only way to close it is a rejection without a fact → **stop** and ask the user: show the round history, what was accepted and rejected, and exactly where the disagreement lies. The user decides: edit by hand, push the plan through as is, or abandon it

🔴 **Do not soften severity to make it pass.** If a plan stubbornly keeps `critical`/`high` findings, that is a signal about the plan, not about an overly strict gate. Reassigning a defect class against the weight table is forbidden; only the user changes the rule, by explicit instruction. A downgrade is permissible on exactly two grounds, both in the rubric: the finding has no failure scenario; or its scenario needs a rare coincidence, the harm is recoverable and it is not a dangerous class.

**Show the user before `ExitPlanMode`:**

```
## 🚦 Plan gate

| Side | Score (metric) | Open critical/high |
|---|---|---|
| Claude (min across reviewers) | 8.5 | 0 ✅ |
| Codex (external critic) | 6.5 | 0 ✅ |

Gate: ✅ passed — no blocking findings left
Rounds used: 2 of 3

**Critic findings:**
| ID | Severity | Gist | Decision | Why |
|---|---|---|---|---|
| C1 | critical | ... | ✅ accepted | folded into step 3 |
| C2 | high | ... | ❌ rejected | the check is already there, `src/api/orders.ts:42` |
| C3 | medium | ... | ✅ accepted | folded into "Risks" |
```

If Codex is not installed — the critic row is `⚪️ not installed`, and the gate goes by the Claude reviewers. If it is unavailable and the user decided to proceed without it — the row is `❌ unavailable — user's decision`, and that decision is recorded in the plan:

```
| Codex (external critic) | — | ⚪️ not installed |
| Codex (external critic) | — | ❌ unavailable — user's decision |
```

🔴 **Write these markers literally, as the WHOLE content of the status cell of the `| Codex …` row** — no bold, no explanation after them (an explanation goes into the text below the table). The `plan-approved` hook reads them there (and only there — a marker quoted in prose does not count) to write the plan approval mark without a `## … Codex` section. Writing `⚪️ not installed` while Codex IS installed gets no mark: the hook checks — run the critic instead.

The score stays in the table: it shows how good the plan is, and a low number with a passed gate is a legitimate reason to tell the user "it passed, but here are the points where the plan is weak".

## PLAN SIZE RULE

**Where the rule comes from.** A plan was approved, then the user asked for a change, and the second iteration was written into the same file on top of the first. The reviewers and the critic appended fresh sections, the old ones stayed, and so did the crew section with its ready prompts from the first approval. The plan grew to 185,000 characters with 14 lines longer than 1,000 characters (wide table rows, one-line prompts), and the approval window refused to offer approval at all: the only choice left was "tell Claude what to change". The window does not say which limit was hit, so the session could not tell why.

**The approval window's limits** (`plan-size.py` knows the numbers): at most 200,000 characters, no line over 4,096 characters, and a budget on long lines, the sum of the squared line lengths. The last one is what usually trips: one 2,000-character line costs as much as 400 lines of 100 characters, so a dozen wide table rows use the budget up at half the character limit.

- 🔴 **Before EVERY `ExitPlanMode`**, after the gate table is written, run (`python` or `py -3` where `python3` is missing):
  ```
  python3 "${CLAUDE_PLUGIN_ROOT}/scripts/plan-size.py" check "<absolute path of the plan file>"
  ```
  Exit 0: go on; a `⚠️ close to the limit` verdict means the next round may not fit, so trim now. Exit 1: do NOT call `ExitPlanMode`, the user would get a window with nothing to approve; trim (below) and check again. Exit 2: show the output
- **Keep lines short from the start:** no line over ~800 characters. A table cell that needs a paragraph gets a short cell and a note in a list under the table; a long prompt or quote goes into a fenced block with line breaks. The reviewers get the same rule in the PLAN SCORING RULE block
- **Trim by moving, not deleting.** Superseded material goes to the companion file `<plan>-history.md` next to the plan:
  ```
  python3 "${CLAUDE_PLUGIN_ROOT}/scripts/plan-size.py" archive "<plan>" --section "<heading without ##>" [--section …] [--line N] --note "<why>"
  ```
  It moves whole `## ` sections, leaves a `## 📚 Plan history` link in the plan, and refuses a heading that heads two sections (pick one with `--line N`, the heading's line number; the refusal lists them). What to move, in order: a previous iteration and everything that belonged to it; reviewer sections and critic rounds that a later round replaced; the long finding tables of earlier critic rounds (the current round's decisions stay). Then shorten the longest lines `check` names
- 🔴 **What stays in the plan itself:** the current iteration (why, verify live, steps, files, risks, verification), the user's decisions, the current reviewer sections, the current `## 🚦 Plan gate` table with its `Gate:` line, and the current `## … Codex` section (or the `| Codex` row with its marker). The approval hook reads only the text the window approved: a gate line or a critic section in the history file does not count. `archive` warns when the plan is left without one
- 🔴 **`archive` only while nobody else writes the plan:** not while the reviewer batch, the critic or `team-planner` is running. It is the one change to the plan made other than through `Edit` (it replaces the file whole); it refuses if the plan changed during the move, but it cannot see an agent that has already read the plan and will write later. Where the plans directory is inside the Claude config directory, Claude Code asks to confirm this write: confirm it
- 🔴 **A new iteration of an approved plan** (the user asked for changes after approval, and the work goes back to Plan Mode in the same file): FIRST `archive` the previous iteration with its reviewer sections, critic rounds, gate table and `## 👥 Agent crew`; THEN write the new iteration and run the reviewers on it. An old section left in the plan reads as current, and every round doubles it

## TEAM CREATE RULE

**After `ExitPlanMode`, act on the `orchestration-router` verdict** (the `## 🚀 Implementation orchestration` section in the plan):

- **🔀 Agent crew** → automatically, without questions:
  1. launch `vibe-flow:team-planner` with the path to the plan file → it determines the parallel groups, agent types, models and effort, appends a compact `## 👥 Agent crew` section to the plan and writes the ready-made prompts to `<plan>-crew.md` next to it (the prompts are for the agents, not for the person approving; inside the plan they took up a third of it)
  2. 🔴 **Main path — parallel `Agent` calls:** each group from the section goes **in one message** (one `Agent` call per agent): `subagent_type`, `model`, `effort` — from the agent's row; the prompt — from `<plan>-crew.md` verbatim (do not invent it anew) + the line `Worktree: <absolute path>`
  3. The next group — **only after the results of the previous one**: check that each agent did its part (files are in place, the "done" criterion is met); if one did not, refine the prompt and relaunch it
  4. Crew agents return their result as a **final reply**. There is no `SendMessage` chat — the prompts are self-contained
  5. Post-steps from the section, in order: `vibe-flow:test-runner` → [`vibe-flow:security-reviewer`, if the section requires it] → commit via `scripts/git-safe-commit.sh` → `vibe-flow:release-gate` → `vibe-flow:dev-server-restart` (each gets `Worktree: <path>`)
  - **`TeamCreate` only if available.** In Claude Code `TeamCreate`/`TaskCreate` are experimental and many people do not have them; the `team_name` parameter of `Agent` is **ignored** without them. If the tool exists, you may create a team (`TeamCreate` → `TaskCreate` with the same prompts → `Agent` with `team_name` → `TaskUpdate`); `SendMessage` is appropriate only for agents that are actually in such a team
  - **do not use a crew** when all steps are sequential or the task is trivial (1 file) — then direct execution
- **⚙️ Workflow** → 🔴 **only on the user's explicit "yes"** in the current message: propose Workflow and wait for consent; only after it, write the JS script and run `Workflow`. Do **not** launch `team-planner`. **No `Workflow` tool** → tell the user and offer a crew (`team-planner` + parallel `Agent`) or direct execution
- **▶️ Direct execution** → the main session implements it itself, without `team-planner`/a crew/`Workflow`

## PLAN FORMAT RULE

**Mandatory format for all plans in Plan Mode.**

**🔍 Stage 1 — choosing the approach (before the plan):**
Before the detailed plan, offer the user the **TOP-3 solution options** via `AskUserQuestion`:
```
Option 1: [Name]
✅ Pros: ...
❌ Cons: ...

Option 2: [Name]
✅ Pros: ...
❌ Cons: ...

Option 3: [Name]
✅ Pros: ...
❌ Cons: ...
```
- The user chooses → only then is the detailed plan written
- Record the choice in the plan with the line `**Chosen approach:** <option> — user's choice from TOP-3` in the "💡 Why" section, so the reviewers and the critic see that the choice is already made
- **Exception:** for trivial tasks (1 file, obvious solution) the selection stage may be skipped

**📋 Stage 2 — the detailed plan (template):**

```markdown
# 🎯 [Short task title]

Repository: ~/dev/<repo>   ← only if the work is in a repository other than the session's; one line per repository, above the first `## ` (the approval mark goes there too)

## 💡 Why
[1-2 sentences: what the problem is, why this is needed]
**Chosen approach:** [option — user's choice from TOP-3; remove the line if the selection stage was skipped]

## 🛠️ What we're doing
[In plain language: what exactly will be done]

## 🔬 Verify live
[MANDATORY if the plan relies on external systems. An "Assumption —
How verified — Fact — What it affects" table, every row closed by a fact.
See LIVE FACTS RULE. A plan without external systems does not need the section.]

## 📌 Steps
1. **Step description** — `path/to/file`
   - What exactly we change
2. **Step description** — `path/to/file`
   - What exactly we change
3. **(for a bug fix in logic or a new pure function) Test → red run → code** — `path/to/test`
   - Write the test, run it, see it red (the output goes into the report), only then the implementation. Not for integration tests that write to a shared database

## 📂 Files
- ✏️ Modify: `file1`, `file2`
- ➕ Create: `new-file`
- 🗑️ Delete: —

## ⚠️ Risks
- Risk 1 description → How to prevent it
- Risk 2 description → How to prevent it

## ✅ Verification
- [ ] What we check — description of the action
- [ ] What we check — description of the action
```

Below the template, the reviewers append their sections, and the main session appends the user's answers to the mandatory questions and the gate table.
