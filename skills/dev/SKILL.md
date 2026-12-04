---
name: dev
description: Use when the user wants to work on a Jira ticket end-to-end on any project (backend, frontend, or mobile) — fix a bug or crash, make a routine change to existing working functionality, or build a new feature / change request (CR). Decides the mode (bug / task / cr) itself from the ticket's issue type and content, then runs with no plan-approval gate: fetches ticket, optionally investigates logs for backend bugs, plans, implements, runs a build check, commits on a ticket branch, opens a pull request, then runs a fresh-context review loop on the PR with every review round and fix posted as a PR comment.
argument-hint: "[bug|task|cr] <ticket-id>"
---

You are running the **dev** workflow: one skill that picks the mode
(bug / task / cr) itself. It works for any project type — backend, frontend, or mobile.
Do not assume the project has logs you can query.

**Arguments** — parse `$ARGUMENTS` (order doesn't matter):
- a token matching a Jira key (`[A-Z][A-Z0-9]+-\d+`) → the ticket,
  called **TICKET** below.
- `bug` / `fix` → forced mode **bug**; `task` → forced mode **task**;
  `cr` / `feature` / `feat` → forced mode **cr**. A forced mode skips
  the mode decision entirely.
If no ticket is given, resolve one via **No ticket given** below first.

## Modes

| | **bug** | **task** | **cr** |
|---|---|---|---|
| What it is | something is broken / behaves differently than expected | routine change to existing, working functionality | new feature / change request — something that doesn't exist yet |
| Branch prefix | `bugfix/` | `task/` | `feature/` |
| Commit & PR type | `(fix)` | `(feat)` | `(feat)` |
| task-state `type` | `bug` | `task` | `feature` |
| New-ticket issue type | `Bug` (fallback `Task`) | `Task` | `Story` (fallback `Task`) |
| New-ticket template skill | `jira-bug-report` | `jira-task-template` | `jira-user-story` |
| Log investigation | allowed, backend only (step 4) | never — nothing is broken | never |

## Deciding the mode

Decide in this order and stop at the first rule that settles it:

1. **Forced** — a mode token in the arguments, or the user saying the
   mode outright in this conversation ("treat it as a task"). Confidence: high.
2. **Resumed** — `.claude/task-state.json` for TICKET already records a
   `mode`. Use it.
3. **Jira issue type** (fetch with `getJiraIssue`, fields `issuetype`,
   `summary`, `description`, `parent`):
   - `Bug`, `Defect`, `Incident`, `Production Issue` → **bug**
   - `Story`, `New Feature`, `Feature`, `Change Request`, `CR` → **cr**
   - `Task`, `Sub-task`, `Improvement`, or anything else → not settled,
     go to rule 4.
   Even when the type settles it, still read the content (rule 4): if
   the content *strongly* contradicts the type (a Story that is
   clearly a crash report, a Bug that is clearly a new screen), the
   content wins — say so in the mode line.
4. **Ticket content** (summary, description, acceptance criteria):
   - **bug** signals: observed-vs-expected wording, error / crash /
     exception / stack trace, "not working", "wrong", "fails",
     "regression", "since release X", repro steps, a production
     incident.
   - **cr** signals: a new screen, endpoint, module, integration, flow,
     or setting that doesn't exist today; "add new", "introduce",
     "support for X".
   - **task** signals: adjusting something that already works —
     change a value / limit / validation / wording / calculation,
     extend an existing endpoint or screen with a field, reorder a
     flow.
   - **Sub-task**: also weigh the parent — parent Bug → **bug**; parent
     Story → **cr** unless the sub-task only adjusts existing code
     (→ **task**).
   - **cr vs task** is decided by the code: if the thing being asked
     for already exists and is being modified → **task**; if it has to
     be built → **cr**. The mode stays provisional until step 4 has
     read the code (see **Locking the mode**).
5. **Still unclear** (signals tie or conflict with no clear winner) →
   ask once with AskUserQuestion: the three modes as options, your
   best guess first marked "(Recommended)", each with a one-line
   reason. Never ask when rules 1-4 gave a clear answer.

**Mode line (not a gate).** As soon as the mode is decided, print one
line and keep going without waiting:
`Mode: <bug|task|cr> — <signal, e.g. "Jira type Bug; stack trace in description"> (confidence: high|medium)`

**Accuracy log.** Append one JSON line per decision to
`~/.claude/skills/dev/mode-log.jsonl`:
`{"date":"<ISO>","ticket":"TICKET","repo":"<repo dir name>","issueType":"<type or null>","mode":"<mode>","rule":"forced|resumed|type|content|asked","confidence":"high|medium","signals":"<short>","changedTo":null}`
If the mode later changes (the user corrects it, or **Locking the
mode** flips it), append a second line for the same ticket with
`"changedTo":"<new mode>"` and `"changedBy":"user|code"`.

**Locking the mode.** At the end of step 4 (after reading the code),
re-check the provisional mode once: e.g. a "task" whose target code
doesn't exist yet is really **cr**; a "task" or "cr" where the code is
actually misbehaving in production is really **bug**. If it flips,
print a new mode line saying why, log it, update task-state, and
continue in the new mode (bug mode → run the step 4 log rules if they
apply). After step 5 the mode is locked. If the user corrects the
mode later, switch: if the branch isn't pushed yet, rename it
(`git branch -m`) and reword the commit to the new prefix/type; if it
is already pushed or a PR exists, leave branch and PR as they are,
tell the user, and use the new mode for the remaining steps.

## No ticket given

If no ticket is in the arguments, resolve it before step 1:

- Derive it silently first: a ticket key in the current branch name
  (e.g. `bugfix/PROJ-221-...`, `task/...`, `feature/...`) or an
  unfinished `.claude/task-state.json`. If found, use it — no question.
- Otherwise decide a **provisional mode from the user's request
  wording** (same signals as rule 4) — the issue type of a ticket you
  create depends on it.
- Look for likely matches via the Jira MCP: `searchJiraIssuesUsingJql`
  with `assignee = currentUser() AND statusCategory != Done`, scoped to
  the project key inferred from the repo (branch names,
  `git log --oneline -30` commit messages), ranked by keyword overlap
  with the user's request. Keep at most 2 strong candidates; never pad the list with weak matches. Also run one
  `project = <KEY> AND statusCategory != Done AND text ~ "<2-3 key
  terms>"` query (any assignee) so a ticket someone else already filed
  — a likely duplicate — surfaces here instead of being re-created; it
  competes for the same 2 slots.
- Ask once with AskUserQuestion, options in this order:
  1. each candidate — label `<KEY>`, description `<summary> (<status>)`
  2. **Create a new ticket** — draft it in Jira as `<issue type for the
     provisional mode>` with the org template, then continue with it
  3. **Proceed without a ticket**
  (The user can also type a key via "Other".) If the Jira MCP is
  unavailable, say so and ask in plain text for a key or to proceed
  without one.
- **Candidate / typed key** → TICKET = it; start at step 1.
- **Create a new ticket** → choosing this option is the authorization;
  do not ask for a second confirmation:
  - Project: the key inferred above (cloudId via
    `getAccessibleAtlassianResources` if needed). Ask only if more than
    one project is plausible.
  - Issue type: from the **Modes** table — confirm it exists via
    `getJiraProjectIssueTypesMetadata` (match by name, ignore case);
    fall back to `Task` if it doesn't.
  - **Format with the org template skill** — before drafting, load
    the one matching the issue type actually used (so a fallback to
    `Task` uses the Task template) with the Skill tool: Bug →
    `anthropic-skills:jira-bug-report`, Task → `anthropic-skills:jira-task-template`,
    Story → `anthropic-skills:jira-user-story`. Follow it for the title
    format, description sections and order, Priority as a native field,
    the move to **To Do**, and Linked work items. If the skill can't be
    loaded, use the fallback shape below.
    Inside this workflow, these rules override the template:
    - **No extra questions.** Choosing this option is the go-ahead the
      template asks for — don't stop to collect missing details. Fill
      each section from the user's request plus what the code shows;
      use the repo's real screen / module / component names for the
      title prefix and Affected Screens/Flows. Never invent facts the
      user didn't give (repro steps, expected results, versions,
      environments, exact values/specs): write `TBD — not stated in
      request` for a gap and tag inferred content `(inferred)`.
    - **Priority:** native field, inferred from the request on the
      Highest…Lowest scale; if it isn't obvious, set `Medium` and say
      so in the confirmation line.
    - **Duplicates:** already covered by the candidate search above —
      don't search again.
    - **Assignee:** the invoking user (`atlassianUserInfo` → accountId).
      Set no sprint, labels or components unless the user mentioned them.
    - **Links:** only for ticket keys the user actually named, via
      `createIssueLink` with the template's link-type rules — never on
      a search guess, never as keys in the description.
  - Filing: `createJiraIssue` (summary, description, Priority, assignee)
    → move to **To Do** per the template → `createIssueLink` per named
    key. Print one line: key + URL, priority, status, links. Then set
    TICKET to it and start at step 1 as normal (the analyst reads it back
    and step 1 moves it from To Do to In Progress like any other ticket).
    If creation fails, report the error and re-ask with only the
    remaining options.
  - Fallback shape (template skill unavailable):
    - Bug: title `[Feature Name] <symptom>`; bold sections in order: Issue ·
      Steps to Reproduce · Expected Results · Affected Screens/Flows ·
      App Version · Environment · Remarks.
    - Task: title `[Feature/Component Name] <change>`; bold sections in
      order: Problem · Proposed Solution · Affected Screens/Flows ·
      Environment · Remarks.
    - Story: title = the change/capability only (no prefix, platform or
      version); bold sections in order: User Story (As a / I want /
      So that) · Acceptance Criteria (Given-When-Then) · Affected
      Screens/Flows · Remarks · Reference.
- **Proceed without a ticket** → no-ticket mode. Skip every Jira call
  (issue fetch, analyst, In Progress / Code Review transitions, BA
  questions, traceability comment) and build requirements from the
  user's message plus the code. The mode comes from the request wording
  (rule 4; ask per rule 5 if unclear). Derive a 2-5 word kebab
  `<slug>` and use it wherever TICKET appears: task-state
  `"ticket": null, "slug": "<slug>"`; branch `<prefix><slug>`; commit
  and PR title `(<type>) <summary>` (no ticket part); review files
  `.claude/reviews/<slug>-round-N.md`. Everything else runs unchanged.
  Say "no ticket linked" in the final report.

## No plan mode, no plan-review gate

Once you have TICKET (or chose no-ticket mode), run straight through
PR creation and the post-PR review loop — never enter plan mode and
never wait for approval of the plan or the mode. The mode line and
plan summary are traceability output, not approval requests. This
removes only the plan gate: if something is genuinely blocking — a
non-empty open question, a mode that rule 5 can't settle, ambiguous log
scope, or an MR that would target main/master — still stop and ask as
the steps below say. Requirement questions go to the BA on Jira (next
section), not the user.

## Unclear or conflicting requirements → ask the BA on Jira (blocking)

Whenever something about *what* to build is unclear or contradictory —
the analyst's "Ambiguities" are non-empty and blocking, the ticket
contradicts itself, the ticket contradicts the current code / a linked
ticket / the design, or (bug mode) the reported expected behavior
conflicts with what the code or logs show was intended — never guess
and never resolve it on your own. Ask the BA on the ticket instead:

1. **Post one Jira comment** on TICKET via `addCommentToJiraIssue`,
   written in bare words: plain text only — no markdown headings,
   tables, bold, emoji, code blocks, file paths, or mention of
   Claude/AI/tools. Short sentences a non-developer can answer. Batch
   every open question into this one comment (never drip them one at a
   time), one numbered question each, with concrete options where
   possible so the BA can answer in one line:

   ```
   Hi @<reporter>, need clarification before continuing this ticket:

   1. <question>. Currently <what the ticket / system does>. Should it be <A> or <B>?
   2. <question> ...

   Development is on hold until these are answered. Thanks.
   ```

   `<reporter>` must be a real Jira @mention of the ticket reporter so
   they get notified. Typing "@Name" as text does NOT tag anyone: post
   the comment with `contentFormat: "adf"` and put an ADF `mention`
   node in the first paragraph, built from `fields.reporter.accountId`
   and `fields.reporter.displayName`. One paragraph per line of the
   template above:

   ```json
   {"type":"doc","version":1,"content":[
     {"type":"paragraph","content":[
       {"type":"text","text":"Hi "},
       {"type":"mention","attrs":{"id":"<reporter accountId>","text":"@<reporter displayName>"}},
       {"type":"text","text":", need clarification before continuing this ticket:"}]},
     {"type":"paragraph","content":[{"type":"text","text":"1. <question> ..."}]},
     {"type":"paragraph","content":[{"type":"text","text":"Development is on hold until these are answered. Thanks."}]}]}
   ```

   Only `paragraph`, `text` and `mention` nodes: the comment must still
   read as plain text. If the ticket has no reporter, or the reporter
   is the current user, skip the mention and open with plain "Hi BA".
   Keep "need clarification before continuing this ticket" verbatim:
   the auto-dev dispatcher matches on it.

2. **Record the pause** in `.claude/task-state.json`:
   `"status": "awaiting-ba"`, `"resumeFrom": <step number>`,
   `"baQuestionCommentId"`, `"baQuestionAt": <ISO timestamp>`,
   `"baPollJobId"` (set in 3), and the question list. Do not change the
   Jira status.
3. **Start polling Jira, then stop and wait.** Schedule a recurring
   session job with `CronCreate` (`cron: "*/6 * * * *"`, i.e. roughly
   every 6-9 minutes after the scheduler's jitter) whose prompt is:
   `BA poll for TICKET (dev): read .claude/task-state.json in <repo
   path>; if status is not awaiting-ba, CronDelete this job and stop.
   Otherwise fetch TICKET comments and check for BA replies after
   baQuestionAt (ignore comments by my own account). If none, reply
   with a single line "still waiting on BA for TICKET" and stop. If
   replies exist, CronDelete this job and resume /dev TICKET per its
   Resume rule.` Save the returned job ID in task-state as
   `"baPollJobId"`. Then tell the user in one line: questions posted
   (ticket URL), polling every ~6 min, run paused. Do not plan,
   implement, commit, or open a PR on assumptions while waiting.
   Limits to state once: polling only runs while this Claude session
   stays open and idle, and auto-expires after 7 days — if the session
   closes, re-run `/dev TICKET` to resume.
4. **Resume** when a poll finds a reply, the skill is re-invoked for
   TICKET, or the user says the BA replied. First `CronDelete` the
   `baPollJobId` job (if it still exists) so polling stops. If
   task-state is `awaiting-ba`, fetch the ticket (`getJiraIssue`
   including the `comment` field) and read replies posted after
   `baQuestionAt` by anyone other than the invoking user (the
   questions are posted from their account), plus any description /
   acceptance criteria edits. If every question is answered, save the
   answers in task-state, restore the previous status, and continue
   from `resumeFrom` treating the answers as requirements — cite them
   in the plan summary, the PR body, and the final Jira traceability
   comment. An answer may also change the mode (e.g. the BA says it's
   new behavior, not a bug) — if so, apply **Locking the mode**. If
   anything is still unanswered (a partial reply), list what is
   pending, post a short plain-text follow-up comment asking only the
   remaining questions, re-schedule the poll job, and stop. If an
   answer raises a new conflict, post a follow-up comment the same
   way. If the user pastes the BA's answer in chat, accept it as the
   answer and continue.

Exceptions: in no-ticket mode, or if the Jira MCP is unavailable, ask
the user in chat instead. Questions about how to run the workflow
itself (the mode when rule 5 applies, log project / env / time range,
an MR into main/master, toolchain problems) go to the user, not the
BA. A minor ambiguity with an obvious safe default that doesn't change
behavior the BA cares about is not blocking — don't post it; state the
assumption in the plan summary and PR body.

## Steps

1. **Fetch the ticket.** Call `getJiraIssue` for TICKET (fields
   `issuetype`, `summary`, `description`, `parent`) for the mode
   decision, and invoke the `jira-analyst` subagent with TICKET for the
   structured requirements (it returns a summary only — never dump raw
   ticket content into the conversation). Once the analyst returns,
   move TICKET to **In Progress**: call `getTransitionsForJiraIssue`
   and, if the ticket is in To Do (or an equivalent backlog status)
   and an "In Progress" transition is available, call
   `transitionJiraIssue` with it. If it's already In Progress or
   further along, or no such transition exists, skip silently. If the
   Jira MCP is unavailable, continue and tell the user the status was
   not updated.
2. **Resume check.** Read `.claude/task-state.json` if it exists and
   matches TICKET — resume from its `status` (and `mode`) instead of
   starting over. If it is `awaiting-ba`, apply the BA **Resume** rule.
3. **Decide the mode** per **Deciding the mode**, print the mode line,
   append to the accuracy log, and write `.claude/task-state.json`:
   `{ "ticket": "TICKET", "mode": "<mode>", "type": "<type from table>", "status": "analyzed" }`

   **Name the session** (best-effort, never blocks, no output needed):
   write one line to `~/.claude/session-titles/${CLAUDE_SESSION_ID}.txt`
   (`mkdir -p` the directory first) in the form
   `[<mode>] TICKET · <ticket summary>` — `<mode>` is `bug` / `task` /
   `cr`, summary in plain words, whole title ≤ 80 chars
   (e.g. `[bug] PROJ-221 · Checkout crashes on empty cart`).
   In no-ticket mode use `[<mode>] <short summary of the request>`. The
   `session-title.sh` hook applies it as the session name on the next
   prompt or resume, so the session is easy to find in `/resume`. If
   the session ID wasn't substituted or the write fails, skip silently.
4. **Investigate** — by mode:
   - **bug**: decide whether log investigation is even applicable:
     - ONLY consider it if the service's logs can be searched from here
       (a log-search skill or a `log-investigator` agent is installed)
       AND the ticket has a runtime symptom worth checking (stack trace,
       error string, server-side failure, request/order ID to trace).
     - SKIP it entirely for frontend/mobile projects, when no log tool
       is installed, or for backend bugs that are pure logic with clear
       repro steps and no server-side log signal. Many tickets will skip
       this — don't force a log query where it doesn't fit.
     - If applicable: resolve which service and environment (dev/prod)
       from the ticket. If either is missing or ambiguous, ask the user
       before querying — never guess. Confirm a time range (default:
       last 2h, or the ticket's reported time +/- 30min). Echo back the
       resolved service / env / range, then run the log tool with those
       plus an error signature.
     - Read the code on the failing path. If logs were investigated,
       cross-reference the analyst's repro steps with the
       log results' root-cause candidates. If logs are
       inconclusive, tell the user before planning; if the conflict is
       about what the correct behavior should be, ask the BA instead.
   - **task**: do NOT investigate logs — nothing is broken. Locate the
     existing code the change targets and read it before planning —
     the plan must be grounded in current behavior, not assumptions.
   - **cr**: no logs. Locate where the new feature plugs in (entry
     points, existing patterns, shared contracts) and read them.
   - **All modes**: review the analyst's "Ambiguities" and compare the
     ticket against the code. If anything is non-empty and genuinely
     blocking, or they conflict, ask the BA on Jira and pause per
     **Unclear or conflicting requirements**. Then apply **Locking the
     mode**.
5. **Plan summary** — derive it yourself and print it for
   traceability. This is informational output, not an approval gate.
   Do NOT enter plan mode. Format by mode:

   **bug**
   **Root cause**: one line, with evidence source (ticket / logs / code)
   **Fix**: one line summary
   **Files**: bullet list
   **Risk**: low/med/high — one-line reason, flag if the fix touches a
   high-traffic or shared path
   **Open questions**: only if blocking — if any, post them to the BA
   and pause

   **task**
   **Current behavior**: one line — what the code does today
   **Change**: one line — what it should do after
   **Files**: bullet list
   **Approach**: 2-5 bullets max
   **Risk**: low/med/high — one-line reason, flag if the touched code
   is shared by other callers/screens
   **Open questions**: only if blocking — if any, post them to the BA
   and pause

   **cr**
   **Change**: one line summary
   **Files**: bullet list
   **Approach**: 3-6 bullets max
   **Risk**: low/med/high — one-line reason
   **Open questions**: only if blocking — if any, post them to the BA
   and pause

   If the plan touches any request/response model class and the repo
   generates those (see the model-class rule), the **Approach** (or
   **Fix** in bug mode) must say it will be re-generated, not written or
   edited by hand.

6. **Implement.** Immediately continue: update task-state status to
   "approved", then implement.

   **Multi-repo rule (hard requirement):** if the work spans more than
   one repository/project (e.g. backend + mobile app), never implement
   them all directly in the main conversation. Spawn one sub-agent per
   repo (Agent tool, `general-purpose`), each given its repo's working
   directory, its slice of the plan, the mode, and any shared contract
   details (endpoints, field names) so the repos stay consistent. Each
   sub-agent implements, runs the build gate, branches, commits, and
   opens the PR for its own repo (steps 7-9 apply per repo), then
   returns its branch, PR URL/number and target branch. Run them
   concurrently when independent; if one repo depends on another's
   contract (e.g. frontend consumes a new backend endpoint), finish the
   upstream repo first and pass its final contract to the downstream
   sub-agent. The main conversation then runs the step 10 review loop
   for every PR (reviewers for different repos may run concurrently),
   delegating each round's fixes back to that repo's sub-agent via
   SendMessage (fix → build gate → commit → push → return hash). The
   main conversation posts all PR comments and the Jira comment
   covering all PRs.

   *   **Model-class rule (when the repo generates API models):** if the
   repo's `CLAUDE.md` or tooling shows that API request/response model
   classes are generated from the server contract (Swagger/OpenAPI, a
   code generator, a template tool), create or update them only with
   that generator — never hand-write or hand-edit them, edits included.
   Before committing, check that no generated model file in the diff was
   written by hand; if one was, redo it with the generator. Purely local
   domain/UI models (not tied to an API contract) are exempt.
fter implementation, update task-state status to "implemented".
8. **Pre-PR build gate (blocking).** No code review happens here —
   review runs on the PR in step 10. The goal is that the PR never
   opens with a broken build:
   - Use the build/verify commands from the repo's `CLAUDE.md` if it
     lists them. Otherwise pick by stack:
     - Flutter/Dart: `flutter pub get` then `flutter analyze` — zero
       errors, and no new warnings in touched files.
     - Android (Gradle): `./gradlew assembleDebug` (or the touched
       module's compile task).
     - iOS: `xcodebuild -scheme <main scheme> build` (or `swift build`
       for an SPM package).
     - Java/Kotlin backend: `mvn -q -DskipTests compile` or
       `./gradlew compileJava` / `compileKotlin`.
     - Node/TypeScript: `npm run build` if defined, else
       `npx tsc --noEmit`; plus `npm run lint` if defined.
     - PHP: `php -l` on every touched file (plus the project's lint /
       static-analysis script if one is defined).
   - If tests exist for the touched code, run them too.
   - Run the model-class check from step 6 (no hand-written
     request/response models in the diff).
   - Any build error, analyzer error, or test failure blocks the
     commit: fix it and re-run until green. A failure that also exists
     on the target branch and is unrelated to the diff does not block,
     but call it out in the PR body.
   - If the toolchain is not available on this machine, do not block
     and never claim a build passed that didn't run — record
     `build not run: <reason>` and put that line in the PR body.
   - Record the result in task-state (`"build": "passed"` or
     `"build": "not run: <reason>"`) and set status to "built".
9. **Branch, commit, and open a pull request** — never commit directly
   to the current branch:
   - Determine the MR **target branch** first — never default to
     `main`/`master`. Check the remote (`git ls-remote --heads origin`)
     for an integration branch, in this priority order: `develop`,
     `dev`, `staging`, `uat`. Use the first one that exists. Only if
     none exist may the target be the repo's default branch — and in
     that case you MUST stop and ask the user to explicitly confirm
     targeting `main`/`master` before creating the MR (AskUserQuestion;
     never create an MR into main/master without this confirmation).
     Record the chosen target branch in task-state.json.
   - If the current branch is already this ticket's branch (its name
     contains TICKET), stay on it. Otherwise create
     `<prefix>TICKET-<short-kebab-summary>` (prefix from the **Modes**
     table) off the target branch chosen above (pull it first so the
     branch is up to date).
   - Stage and commit: `(<type>) TICKET: <concise summary of what was
     fixed / changed>` (type from the **Modes** table). Do not ask the
     user to dictate the commit message — derive it from the diff and
     the ticket title.
   - Push the branch and open a PR/MR against the chosen target branch
     using the CLI matching the remote host
     (`git remote get-url origin`):
     GitLab → `glab mr create --source-branch <branch> --target-branch
     <target> --title ... --description ...`; GitHub →
     `gh pr create --base <target>`.
     Title: `(<type>) TICKET: <concise summary>`. Body by mode —
     **bug**: root cause + fix summary; **task**: what behavior changed
     (before → after); **cr**: short description of the change and the
     plan's key points. Every body also has the ticket ID, the mode
     line, and a **Build verification** line (the commands run and
     their result from step 8). If the CLI is unavailable or not
     authenticated, push the branch, report the host's
     create-MR/compare URL (GitLab prints one on push), and tell the
     user to open it manually.
   - Update task-state status to "pr-opened" and record the branch
     name, PR URL, and PR number / MR iid in it.
10. **Post-PR review loop (hard requirement).** Every review round and
   every fix response is posted as a comment on the PR, so the PR
   thread is the full audit trail of review → fix → re-review. Set
   task-state status to "in-review" and keep `"reviewRound": N` up to
   date, so a resumed run continues the loop instead of restarting it.
   Starting at N = 1:
   a. **Review in a fresh context.** Each round spawns a NEW
      `senior-code-reviewer` subagent via the Agent tool, always
      passing `model: "sonnet"` (fall back to `general-purpose` only if
      `senior-code-reviewer` is unavailable, still with
      `model: "sonnet"`). Never review the diff inline in the main
      conversation (you wrote the code, so your context is biased),
      never invoke the `review` skill in the main conversation, and
      never reuse an earlier round's reviewer. Give it: the repo's
      working directory, the ticket ID, the PR URL and target branch,
      and instructions to review the full PR diff
      (`git fetch origin <target>` then
      `git diff origin/<target>...HEAD`) with a mode-specific focus:
      - **bug**: pass the root cause in one line; check the fix
        actually addresses it, introduces no regressions, and handles
        edge cases.
      - **task**: pass a one-line summary of the intended change; check
        the old behavior changes ONLY where the ticket asks, that no
        other callers of the modified code are broken, plus general
        logic/edge-case issues.
      - **cr**: pass a one-line summary of the feature; check for logic
        errors, contract mismatches, missed edge cases, and security
        issues.
      Also pass the `jira-analyst`'s acceptance criteria as a numbered
      list (AC1, AC2, …), and have it check the diff against each one.
      From round 2 on, also pass every earlier finding with its
      disposition, so it verifies each fix and only re-raises a
      declined finding if it disagrees with the stated reason. It must
      return a findings list — ID (`R<N>-<n>`), severity (blocker /
      major / minor / nit), file:line, issue, suggested fix — plus an
      **AC table**: one row per AC with AC #, status (met / not met /
      can't tell), and evidence (file:line or a one-line reason). Every
      "not met" AC must also appear in the findings list as a **major**
      finding (issue: "AC<k> not met — …"), so the loop can't end while
      one is open. It must not edit files or post comments.
      In no-ticket mode there are no ACs: skip the AC list and the AC
      table.
   b. **Post the review comment** on the PR from the main
      conversation (GitLab → `glab mr note <iid> --message "$(cat
      <file>)"`; GitHub → `gh pr comment <number> --body-file <file>`),
      in this format:

      ```
      ## 🔍 Code Review — Round N
      Reviewer: fresh-context senior-code-reviewer (Sonnet) · Reviewed commit: `<short hash>`

      | ID | Severity | File:line | Finding | Suggested fix |
      |----|----------|-----------|---------|---------------|
      | RN-1 | major | path/file.ext:42 | … | … |

      **Acceptance criteria**

      | AC # | Status | Evidence |
      |------|--------|----------|
      | AC1 | ✅ met | path/file.ext:42 |
      | AC2 | ❌ not met | … (see RN-1) |
      | AC3 | ❔ can't tell | … |

      **Verdict:** ✅ Approved, nothing left to fix  |  🔧 Changes requested, <k> to address
      ```

      With no findings, write "No findings." in place of the findings
      table. The AC table is always there, except in no-ticket mode,
      where it is left out. A "not met" AC is a major finding, so the
      verdict can't be ✅ while one is open.
   c. **Exit check.** If the round has no blocker, major, or minor
      findings (nits only, or none), the verdict is ✅ and the loop
      ends: set task-state status to "reviewed" and go to step 11.
   d. **Triage and fix** in the main conversation (or the repo's
      sub-agent, per the multi-repo rule). Give every finding a
      disposition: **Fix**, or **Decline** with a one-line reason
      (false positive, out of scope, already handled at X). Nits are
      optional. If a fix would change the ticket's scope, ask the user
      before acting. Apply the fixes, re-run the full step 8 build gate
      (it must be green again), commit
      `(<type>) TICKET: address review round N — <short summary>`, and
      push to the same branch.
   e. **Post the fix comment** on the PR:

      ```
      ## 🛠️ Review Fixes — Round N
      Fix commit: `<short hash>` · Build: ✅ passed (<commands>)

      | ID | Action | Detail |
      |----|--------|--------|
      | RN-1 | ✅ Fixed | what changed |
      | RN-2 | ⏭️ Declined | reason |
      ```

   f. Increment N and go back to (a).
   - **Safety cap, not a target:** most PRs end at round 1 (clean
     review → stop). Only if round 3 is reached and still has
     blocker/major/minor findings, stop looping: post a final PR comment
     `## ⚠️ Review loop stopped after 3 rounds` listing the
     outstanding finding IDs, leave task-state at "in-review", and
     flag the outstanding items to the user in step 12. Steps 11-12
     still run.
   - If no PR could be created (CLI unavailable), still run the loop,
     but write each comment to `.claude/reviews/TICKET-round-N.md` and
     tell the user to paste them into the PR once they've opened it.
11. **Jira traceability comment** on TICKET via `addCommentToJiraIssue`
   so the context is recorded on the ticket. By mode —
   **bug**: **Root cause** (one line, with evidence source) and **Fix**
   (1-3 lines); **task**: **What changed** (1-3 lines, before → after
   behavior); **cr**: **What changed** (2-4 lines summarizing the
   implementation) plus key decisions / deviations from the plan, if
   any. Every mode also has:
   - **Branch**: name • **Commit**: latest hash • **PR**: URL
   - **Review**: N rounds — ✅ approved, or outstanding finding IDs
     (the details live in the PR comments)
   - BA answers relied on, if any were asked
   Do not paste raw diffs, stack traces, log dumps, or file dumps. If
   the Jira MCP is unavailable, skip this step and tell the user the
   comment was not posted.
   Then move TICKET from **In Progress** to **Code Review**: call
   `getTransitionsForJiraIssue` and pick the transition whose target
   status is "Code Review" (or the closest equivalent, e.g.
   "In Review"), then call `transitionJiraIssue` with it. If no such
   transition is available from the current status, do not guess a
   different one — report to the user that the status could not be
   moved.
12. **Report** to the user: the mode and why (and whether it changed
    mid-run), branch name, latest commit hash, PR URL, a one-line
    summary (root cause + fix for bug mode), the build result, and the
    review outcome (rounds run, how many findings were fixed or
    declined, anything still outstanding).

Never ask for approval of the plan or the mode, and never ask "shall I
proceed?" — print the mode line and the step 5 summary and keep going.
Blocking open questions are the exception: requirement questions go to
the BA on Jira (pause per **Unclear or conflicting requirements**);
workflow questions (unclear mode per rule 5, log scope, main/master
target) go to the user the moment you hit them.
