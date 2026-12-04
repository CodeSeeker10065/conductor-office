---
name: jira-user-story
description: Use whenever creating or updating a Jira Story — user-story title and wording, ordered sections with acceptance criteria, Priority as a native field, the To Do status and native links for related tickets.
---

# Jira User Story template

Use only for new user-facing capability. Changes to existing behaviour are Tasks (`jira-task-template`) and defects are Bugs (`jira-bug-report`).

## Title
`[<Module>] <capability, in the user's words>`, e.g. `[Wallet] Save a card for faster checkout`.

## Description — these sections, in this order
1. **User Story** (required): "As a <real persona>, I want <capability> so that <outcome>." Use the product's real personas (e.g. shopper, store admin), not "user", when you know them.
2. **Background**: the problem today and why it matters.
3. **Acceptance Criteria** (required): numbered, each one testable. Cover the happy path, empty and error states, and permissions.
4. **Design**: Figma or screenshot links, if any.
5. **Out of Scope**: what this story deliberately does not do.
6. **Notes**: API or data changes, analytics events, rollout or feature flag.

## Rules for every ticket

- **Priority** goes in the native Priority field (Highest / High / Medium / Low), never in the title or body.
- **Status:** after creating it, move the ticket to **To Do** (not Backlog or any earlier state) if that transition exists.
- **Related tickets** are added as native Linked work items (`createIssueLink`: relates to / blocks / is blocked by / duplicates), never listed in the description. Confirm the link types with `getIssueLinkTypes` first.
- **Assignee:** the current user (`atlassianUserInfo`), unless the request names someone else.
- Write plain, specific sentences. No placeholder text: leave a section out rather than writing "N/A" or "TBD", unless it is marked required.
- If this team has its own template in the repo (for example `claude/jira-*.md` or a section in `CLAUDE.md`), that one wins.
