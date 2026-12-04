---
name: jira-task-template
description: Use when creating or updating a Jira Task (a non-bug, non-story work item) — formats the title and description consistently and sets the default To Do status.
---

# Jira Task template

## Title
`[<Screen, module or service>] <verb-first change>`, e.g. `[Orders API] Add paging to the order history endpoint`.

## Description — these sections, in this order
1. **Background** (required): why this change is needed now, in one to three sentences.
2. **Scope** (required): bullet list of what changes. Add an **Out of scope** line when something nearby is deliberately left alone.
3. **Acceptance Criteria** (required): checkable bullets ("Given … when … then …" or plain statements a tester can verify).
4. **Environment**: the platform(s) this applies to, e.g. `Backend`, `Android, iOS`, `Web admin`.
5. **Notes**: dependencies, config or migration steps, rollout notes.

## Rules for every ticket

- **Priority** goes in the native Priority field (Highest / High / Medium / Low), never in the title or body.
- **Status:** after creating it, move the ticket to **To Do** (not Backlog or any earlier state) if that transition exists.
- **Related tickets** are added as native Linked work items (`createIssueLink`: relates to / blocks / is blocked by / duplicates), never listed in the description. Confirm the link types with `getIssueLinkTypes` first.
- **Assignee:** the current user (`atlassianUserInfo`), unless the request names someone else.
- Write plain, specific sentences. No placeholder text: leave a section out rather than writing "N/A" or "TBD", unless it is marked required.
- If this team has its own template in the repo (for example `claude/jira-*.md` or a section in `CLAUDE.md`), that one wins.
