---
name: wtf
description: wtf — re-explain Claude's LAST finding/answer in short, simple, plain language. Trigger whenever the user types just "wtf" (with or without a slash, any case), or similar short asks like "simplify", "tldr", "eli5 that", "too long". Uses only what is already in the conversation — no new tool calls.
argument-hint: "[optional focus, e.g. 'just the fix' or 'in Malay']"
---

The user found your previous answer too long or hard to follow. Re-explain
your MOST RECENT finding / answer / result in plain text.

Optional focus from the user: $ARGUMENTS
(If given, centre the summary on that — e.g. "just the fix", "why", "next steps",
or a language like "in Malay" / "in Chinese".)

Rules:
- Use ONLY what is already in this conversation. Do not run tools, re-search,
  re-read files, or re-investigate. If the last answer was itself unclear on a
  point, say so plainly instead of guessing.
- Plain language a non-developer could follow. No jargon unless unavoidable —
  if a technical term must stay (file name, error, ticket ID), keep it but
  explain it in a few words.
- No headings, no tables, no code blocks, no long bullet lists. Short
  paragraphs or at most ~5 short bullets.
- Keep it short: aim for under ~120 words.
- Structure it as:
  1. What it is / what happened (1–2 sentences)
  2. Why (1–2 sentences, only if relevant)
  3. What to do next / what it means for the user (1–2 sentences)
- Don't add new opinions or recommendations that weren't in the original answer.
- Don't preface with "Sure!" or "Here's a summary" — just give the summary.
