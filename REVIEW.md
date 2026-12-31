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

The facts behind these checks (the access model, where secrets live, what
counts as personal data) live in `CLAUDE.md`; read them there. Here is only
how review treats them.

- Access model: flag any schema, RLS, or query change that shows the seeker's
  data, holds, hold status, or decline reasons to anyone `CLAUDE.md` does not
  allow. When in doubt, treat it as a finding (deny by default).
- Secrets: flag any secret in code, comments, fixtures, or commit messages,
  and any change that adds `web/config.js` or removes it from `.gitignore`.
- Personal data: flag real personal data in code, fixtures, or commit
  messages; only neutral placeholders are allowed.
- Tests for changed behavior, especially around RLS and the access model.
- Test deletion, weakening, or changed expected values (removed or skipped
  tests, loosened assertions, lowered counts or thresholds). Flag each one and
  ask the PR to say why; a change that makes a failing check pass without
  fixing the cause is High.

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
