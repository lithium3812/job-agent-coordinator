# Review instructions

Review-only rules for this repository. Project context and the access model
live in `CLAUDE.md`; this file says what to flag, at what severity, and what
to skip.

## What severity means here

- High: breaks behavior for users, exposes the seeker's data beyond the access
  model in `CLAUDE.md`, weakens RLS policies or grants, leaks secrets or
  personal data, or loses data. Any change that lets an agent see another
  agent's hold details, hold status, or decline reasons is always High.
- Medium: a bug in an edge case, missing tests for changed behavior, or a
  change that makes a documented rule or ADR stale.
- Low: everything else worth mentioning. Report at most three Low findings per
  review; drop the rest rather than listing them.

## Always check

- Access model: holds are shown in detail only to the agent who placed them
  and to the seeker; other agents see anonymous busy blocks (date and time
  only), never hold status or decline reasons, and declined holds do not
  reach them at all. Schema or RLS changes must preserve this; when in
  doubt, deny by default.
- Secrets: no API keys, tokens, passwords, or connection strings in code,
  comments, fixtures, or commit messages. `web/config.js` is git-ignored and
  must never be committed; flag any change that adds it or removes it from
  `.gitignore`.
- Personal data: no real names, email addresses, company names from actual
  job searches, or calendar contents. Neutral placeholders only.
- Tests for changed behavior, especially around RLS and the access model.

## Skip

- Generated files and lockfiles: `package-lock.json`.
- Formatting and lint issues that CI already enforces.
- Style preferences that do not hide a bug.

## Evidence

- Every finding names `path:line` in the changed code and states what happens
  at runtime. Behavior claims need a citation in the source, not an inference
  from a name.
- Check findings against the full changed files, not only the diff. Do not
  report guesses about code you were not given; say what to check instead.
- Tag findings that pre-date this PR as pre-existing, so they are not charged
  to this change.
