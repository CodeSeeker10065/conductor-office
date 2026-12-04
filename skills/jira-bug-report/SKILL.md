---
name: jira-bug-report
description: Use whenever creating or updating a Jira Bug — applies the title format, the ordered description sections, Priority as a native field, the To Do status and native links for related tickets.
---

# Jira Bug template

## Title
`[<Screen or module>] <what goes wrong, in plain words>`, e.g. `[Checkout] Pay button stays disabled after a coupon is removed`.

## Description — these sections, in this order
1. **Summary** (required): one or two sentences on what is broken and who it affects.
2. **Steps to Reproduce** (required): numbered, starting from a known state (account type, data, screen).
3. **Expected Result** (required)
4. **Actual Result** (required): include the exact error text, and the stack trace or log line if there is one.
5. **Affected Screens/Flows**
6. **Environment**: platform and build/version, e.g. `iOS 1.9.1 (135), staging`.
7. **Remarks**: anything that changes triage: workaround, frequency, first-seen version, suspected cause.

## Severity → Priority
Highest: data loss, money, security, or the main flow blocked for everyone. High: a main flow broken for some users, with no workaround. Medium: broken with a workaround. Low: cosmetic.

## Rules for every ticket

- **Priority** goes in the native Priority field (Highest / High / Medium / Low), never in the title or body.
- **Status:** after creating it, move the ticket to **To Do** (not Backlog or any earlier state) if that transition exists.
- **Related tickets** are added as native Linked work items (`createIssueLink`: relates to / blocks / is blocked by / duplicates), never listed in the description. Confirm the link types with `getIssueLinkTypes` first.
- **Assignee:** the current user (`atlassianUserInfo`), unless the request names someone else.
- Write plain, specific sentences. No placeholder text: leave a section out rather than writing "N/A" or "TBD", unless it is marked required.
- If this team has its own template in the repo (for example `claude/jira-*.md` or a section in `CLAUDE.md`), that one wins.
