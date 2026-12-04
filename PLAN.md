# Conductor — master plan

## Status (2026-11-26)
Built and installed (`scripts/build-app.sh`):
- **Hub daemon** (`cond daemon`, launchd `com.tohjingwei.conductor`): queue + dispatch (concurrency 2, +1 job slot),
  review-WIP limit, reaper (resumes a vanished worker once, then marks it stalled), usage-limit pause + auto-resume,
  BA-reply auto-resume (Jira comments), per-ticket caps (rounds / cost), optional auto pickup from Jira (**off**).
- **Workers**: headless `claude -p /dev`, slim MCP (Jira only), unattended overlay, stage inferred from tool calls.
- **Jobs**: `cond job review-pr|review-doc|check-prompt|investigate|logs` — read-only allowlists (`dontAsk`), reports to the inbox.
- **Notes**, **brief**, **ask** (forked read-only question to a stopped worker), **config**.
- **Conductor chat**: `conductor` launcher — only `cond` allowed, no MCP, no edits.
- **Office app**: live floor, wall calendar (EventKit), Jira easel, PR stack, express desk, inbox, notes, hub state.

- **PR reviews** (2026-11-27): `cond review <link>` / the reviewer in the office run the user's `/pr-review` skill as a job; it posts one comment, never approves or merges.
- **Technician** (2026-11-27): a Claude Code PostToolUse hook (`cond _maint-hook`, installed by build-app.sh) plus `cond config` and build-app.sh write `~/.conductor/maintenance.json`; the office shows a technician with a ladder fixing the part being changed until 3 min after the last change (`cond maint on|off` by hand).

- **Artifacts** (2026-11-27): the conductor reads claude.ai artifacts with Claude Code's Artifact tool, read/list only,
  enforced by a PreToolUse hook (`cond _artifact-guard`, loaded via `--settings ~/.conductor/conductor.settings.json`).
  Claude Code offers that tool only to interactive sessions, so the office panel hands artifact links to the Terminal chat.

- **Inbox management** (2026-12-04): Inbox / Unread / Archived tabs, search, multi-select, mark read/unread, archive/restore
  (archived column; reports stay on disk), j/k/e/u/x keys; `cond inbox read|unread|archive|restore`. Reading no longer bumps updated_at.
- **Releases** (2026-12-04): bookshelf in the conductor's room → searchable popup of app releases: GitHub/GitLab Releases of
  every repo-map clone, tags vX.Y.Z+N, -stag, -web, -web-stag only (others ignored); note = release body, tickets = Jira keys in it
  (titles from Jira). Filters repo / Production-Staging / App-Web. `cond releases [text|KEY|tag] [--prod|--stag] [--web|--app] [--repo N]`.
  Cache ~/.conductor/releases.json, 30 min, ~15 s fetch via gh/glab.

Not built yet: build lock for parallel Gradle/Flutter builds; GitLab MR state; posting review comments from a job;
the old launchd auto-dev job is still loaded (paused by its PAUSED file).

Goal: start one agent in the morning, talk only to it, and let Jira tickets
become PRs in the background. Your attention is the scarce resource; every
design choice below is judged by whether it saves it.

## 1. Principles

1. **Code decides, AI does the work.** Dispatch, limits, retries and state live
   in the hub, which is plain code. LLMs only do ticket work (workers) and
   conversation (conductor).
2. **Hard limits beat prompt rules.** Anything that must never happen is
   blocked by CLI flags, hooks or allow/deny lists, not by an instruction.
3. **One source of truth.** The hub's append-only SQLite log. Jira labels,
   PRs and `task-state.json` are inputs and outputs the hub syncs.
4. **Nobody waits alive.** Every worker round ends with a result block and
   the process exits. Waiting costs nothing; answers resume the same session.
5. **Ask less, flag more.** Small ambiguities are decided and written down
   in the PR; only real decisions reach you.

## 2. Components

| Part | What it is | Talks to |
|---|---|---|
| `conductord` hub | Swift daemon, launchd at login. Polls Jira, spawns/resumes workers, enforces limits, writes the log | Jira REST, gh/glab, `claude` CLI, SQLite |
| `cond` CLI | Read/command the hub: `status`, `why KEY`, `run KEY`, `answer KEY "…"`, `prioritize`, `pause`, `replay` | hub |
| Workers | `claude -p "/dev KEY" --output-format stream-json`, one per ticket, own worktree, inside a hidden tmux session | hub only (via result block) |
| Conductor | Disposable Claude session in `~/.claude/conductor/`, tools limited to `cond` + Jira read | `cond` |
| Office HUD | SwiftUI + SpriteKit app, read-only on the DB | SQLite, Terminal (AppleScript) |

## 2b. Ad-hoc jobs (work without a Jira ticket)

Anything you'd normally prompt yourself goes to the conductor in plain words.
The conductor sorts it into one of four lanes:

| Lane | Example | What happens |
|---|---|---|
| **Answer** | "what's the difference between X and Y?" | Conductor answers directly. No tools, no worker. |
| **Note** | "maybe refactor the voucher service later" | `cond note` stores it. Listed in the morning brief; can be turned into a Jira ticket later. |
| **Job** | review PR #88, review this doc, check this prompt, investigate why X | `cond job new <recipe> …` creates `JOB-n`; the hub runs a worker from that recipe |
| **Ticket** | "add a voucher expiry banner" | Becomes a Jira ticket (via the create-ticket flow) and enters the normal pipeline |

**Recipes** live in the rules file. Each one sets the skill or prompt, tools, model, and where the output goes:

| Recipe | Runs | Tools | Output |
|---|---|---|---|
| `review-pr` | `/pr-review` on the PR (`cond review <link>`) | read-only + one plain PR/MR comment; approve, merge, formal reviews, push denied | one review comment on the PR + report (`--dry-run` = nothing posted) |
| `review-doc` | doc review prompt | Confluence/Drive read | summary + suggested edits |
| `check-prompt` | prompt critique | none (input file only) | critique + improved version |
| `investigate` | `/investigate` | read-only | findings report |
| `logs` | `search-aws-logs` | log query only | findings; conductor confirms project/env/time first (hard rule) |
| `adhoc-dev` | `/dev` in no-ticket mode | normal worker set | PR |

Rules for jobs:
- **Read-only by default.** Anything that writes outside the hub (PR comments,
  doc edits, Jira) comes back as an `ask` first.
- **Express slot.** One slot is reserved for jobs on top of the ticket
  concurrency, because you're usually waiting for these.
- **Inputs go to a file.** Pasted text or links are saved to
  `~/.conductor/jobs/JOB-n/input.md`; the worker's prompt only carries the path.
- **Results are reports.** Saved to `~/.conductor/jobs/JOB-n/report.md`; the
  conductor gives you the short version; `cond show JOB-n` gives the full one.
- **Go interactive any time.** `cond open JOB-n` resumes the job's session in
  Terminal so you can keep talking to it directly.
- **Normal Claude sessions still work.** Exploratory or pairing work can stay
  in a regular tab; the hub doesn't need to know about it.

HUD: job workers sit at an express desk next to the glass, and drop a sheet in
the conductor's inbox tray when their report is ready.

## 3. Guardrails (risk → fix)

### Stalls and unclear "done"
- Workers are headless: process exit = round over, with session id, usage and
  final message in the JSON.
- **Result block is mandatory** (`ask` / `done` / `later` / `ba`). Missing or
  invalid → one "rewrite only your final message" retry in the same session
  → still bad → status `unclear`, conductor tells you.
- **Watchdog:** no output for 15 min (not counting time spent waiting for
  the build lock) → kill, status `stalled`, resume once, then flag.
- **No interactive prompts possible:** `--disallowedTools AskUserQuestion,EnterPlanMode`;
  in print mode a tool outside the allowlist is denied, never prompted.
- **Preflight at hub start:** claude auth, gh/glab auth, Jira token, disk
  space. Failure shows in the HUD before anything is dispatched.

### Skill triggering
- Workers always start with an explicit `/dev KEY` (optionally `bug|task|cr`).
- **Unattended overlay** (`--append-system-prompt` from `unattended.md`)
  turns every interactive gate in the skills into a result-block ask or a
  decide-and-flag. Gates to audit: no-ticket ask, main/master target
  confirmation, log-query scope, BA questions (Jira comment → `ba` status).
- **Not eligible for automation:** tickets that need `/ui-design` or
  `/groom` (both require plan mode). The hub routes them to "needs you to start".
- **Conductor can't do work:** `--allowedTools "Bash(cond:*)"` plus Jira read
  tools; Edit, Write, Skill and Agent disallowed.
- **Golden run:** replay 3 already-finished tickets headless before go-live.

### Tokens
- **Minimal MCP per worker:** `--strict-mcp-config --mcp-config workers.mcp.json`
  with only Jira + GitHub (GitLab via `glab`). Biggest single saving.
- **Model per mode in rules:** e.g. Sonnet for bug/task, Opus for cr.
- **Per-ticket caps:** max rounds (resumes + review rounds, default 6),
  max tokens per ticket from reported usage, `--max-turns` per round.
  Hitting a cap stops the ticket and flags it.
- **Usage-limit pause:** detect the limit message, stop dispatching until the
  reported reset, resume automatically. Default concurrency 2.
- **Polling, HUD and waiting cost zero tokens** (scripts and SQLite).
- Answering within ~1 hour keeps the prompt cache warm on resume; the
  digest shows how long each question has been waiting.

### State and process clarity
- `cond why KEY` prints the full timeline from the log; PR comments hold the
  review rounds; the worker's session holds the reasoning (ask it via resume).
- **Single claimant:** hub sets `claude-auto` on Jira when it claims a ticket;
  the off-hours cloud routines respect it. The launchd half of
  `~/.claude/auto-dev` is retired in Phase 2.
- **Resource locks:** `build` (one Gradle/Flutter build at a time),
  `ssm-15432`, and per-repo concurrency 1 by default. Workers get their own
  port range via env.
- **Deny list:** force-push, pushing to main/master/production, prod AWS
  writes, deletes outside the worktree. PRs open exactly as the skills open them (not drafts).

### Your attention
- **Decide-and-flag policy:** ask only for data deletion/migration,
  money/pricing, conflicting requirements, target branch, anything that
  messages people. Everything else: pick a default, list it under
  "Assumptions" in the PR body.
- **Batch questions:** the conductor gives a digest (morning, after lunch,
  end of day). Only a blocking question knocks on the glass in real time.
- **WIP limit on reviews:** the hub stops picking new tickets while 4 or more
  PRs wait for your review, so the PR queue can't pile up.
- **Weekly numbers:** asks per ticket, PRs merged without changes, tokens per
  ticket, stalls. Tune the policy from these.

## 4. Phases

| Phase | Build | Done when |
|---|---|---|
| 0. Prep | Audit skill gates, write unattended overlay, `workers.mcp.json`, allow/deny lists, result-block spec | `/dev` on a past ticket runs headless to a PR with no hang |
| 1. Hub core | SQLite log, `cond`, spawn/resume, result-block parsing, watchdog, locks, caps. Manual trigger only (`cond run KEY`) | 5 real tickets reach PR without you opening a terminal |
| 2. Auto dispatch | Jira poller, rules (eligibility, model, concurrency, WIP limit), claim labels, usage-limit pause; retire launchd auto-dev | One full working day hands-off |
| 3. Conductor | Prompt + tool limits; brief, digest, prioritize, ask-the-worker; ad-hoc lanes, recipes, express slot, notes | A day where you only use the conductor, including PR and doc reviews |
| 4. Office HUD | Native app from `mockup/office.html`; click monitor → live read-only feed; exited worker → `claude --resume` in Terminal | You notice blocked work from the HUD alone |
| 5. Tune | Metrics review, thresholds, model choices | Asks per ticket trending down |

The HUD comes last on purpose: the value is in phases 1–3, and the HUD is a
view on top of data that must already be right.

## 5. Open items
- Exact result-block schema (start from agent-autoloop's `ask/notice/later/events`).
- Pretty-printer for the live stream-json feed.
- Check provider terms for automated use on a personal subscription vs API key.
