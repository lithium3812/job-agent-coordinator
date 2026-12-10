# CLAUDE.md

This repository is private, but keep the same discipline as a public repo:
treat every file as if it could be published one day.

- No secrets in code, comments, or commit messages: no API keys, tokens,
  passwords, or connection strings. Supabase keys live in `web/config.js`,
  which is git-ignored and must never be committed.
- No personal data in code, fixtures, or commit messages: no real names,
  email addresses, company names from actual job searches, or calendar
  contents. Use neutral placeholders (e.g. `会社A`, `agent@example.com`).
- Access model reminder: the seeker's data is visible only to the seeker
  and to agents connected to the seeker (pilot: anyone who signed in
  through the seeker's pilot link; product: invite links). Connected
  agents see the seeker's availability and all of the seeker's progress
  records, without agent attribution. Holds are shown in detail only to
  the agent who placed them and to the seeker; other agents see anonymous
  busy blocks (date and time only). Hold status (held / confirmed /
  declined) and decline reasons follow the same rule; other agents never
  see whether a hold is confirmed, and declined holds do not reach them
  at all. Any change to the schema or RLS
  policies must preserve that property; when in doubt, deny by default.
- Do not commit or push unless asked. When asked, show what will be
  committed first.
