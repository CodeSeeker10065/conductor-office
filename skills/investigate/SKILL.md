---
name: investigate
description: Use for open-ended "why is this happening" or "find where X is handled" questions that need reasoning across code, logs, and/or Jira history — on any project. Read-only, no plan mode, no commits.
argument-hint: <question or symptom>
---

You are investigating: $ARGUMENTS

This is a read-only research task. Do not enter plan mode, do not edit
files, do not commit. The goal is an answer, not a change. This works on
any project type — do not assume logs exist.

1. Decide which sources are relevant and use only what's needed:
   - Code: Grep/Glob the repo directly (main agent, no subagent needed
     for straightforward code search). For frontend/mobile issues this
     is usually the primary or only source.
   - Logs: ONLY relevant if a log-search skill or `log-investigator`
     agent is installed AND the question is about a backend runtime /
     production symptom. If so, resolve the service, env (dev | prod)
     and a time range — asking the user for any that aren't clear
     before querying. Do NOT reach for logs on frontend/mobile projects
     or when the question is answerable from code alone.
   - Jira history: invoke `jira-analyst` if the question references a
     past ticket or you need to check whether something was already
     reported/fixed before.
2. If sources disagree (e.g. code looks correct but logs show errors),
   say so explicitly — do not paper over the conflict with a guess.
3. Return a direct answer first, then supporting evidence:

   **Answer**: 1-3 sentences
   **Evidence**: bullet list, each tagged [code] / [logs] / [jira]
   **Confidence**: low/med/high
   **Suggested next step**: e.g. "worth a bug-fix ticket" — only if
   applicable, and don't auto-chain into another skill

Keep total output tight. This skill is for fast reasoning, not a report.
