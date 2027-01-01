# job-agent-coordinator database (Supabase)

The schema lives in `supabase/migrations/` as Supabase CLI migrations
(since 2026-12-31, Step 3, plan in Issue #16). That directory is the only
source of truth for the database; production is changed only by applying
these files (pipeline, see below). The mechanism is the same as Yukiai's
(lithium3812/yukiai, `supabase/README.md`, `db-ci.yml`, `db-deploy.yml`,
`tool/db_deploy_plan.py`, `tool/check_destructive_sql.py`).

```
supabase/
  config.toml          Supabase CLI config (local stack + CI; no secrets)
  migrations/          <UTC timestamp>_<snake_name>.sql, applied in order
  functions/           Edge Functions (deployed by hand; not part of this pipeline)
  seed.sql             local/CI only; production never runs it (comments only)
  tests/smoke.sql      SQL structure checks run by CI after a from-zero build
  tests/rls_multi_agent.sql  RLS / grants matrix (71 checks; CI in Issue #15)
  legacy/schema.sql    pre-pipeline hand-applied SQL (history only)
```

`legacy/` is frozen. Do not edit it and do not apply it anywhere; it is kept
only to show how production got to the baseline.

## Making a schema change

1. Add a new file `supabase/migrations/<YYYYMMDDHHMMSS>_<snake_name>.sql`,
   using the current UTC time, e.g. `20270105093000_add_group_color.sql`
   (or `supabase migration new add_group_color`). Never edit a migration
   that has already been merged; fix forward with a new file.
2. Follow the existing rules: the access model in `CLAUDE.md` (deny by
   default); RLS on every public table; every new table revokes all from
   anon / authenticated first and grants back only what `web/app.js` uses
   (production's default privileges, which the baseline sets, still hand
   TRUNCATE, REFERENCES, TRIGGER and MAINTAIN to anon / authenticated /
   service_role on new public tables, and new functions are executable
   through PUBLIC); an RPC gets an explicit `grant execute ... to
   authenticated` (or `service_role`); functions that are not API get
   `revoke all on function ... from public, anon, authenticated`; one
   signature per RPC; and expand -> migrate -> contract across PRs while
   an older `app.js` may still be open in browsers. When RLS,
   `seeker_busy_blocks` or hold visibility changes, also update
   `splitForPreview` in `web/app.js` and the fake in
   `tests/e2e/support/fake-supabase.js` (README).
3. Open a PR. `db-ci` builds an empty local database from the baseline,
   replays the baseline once more (idempotency, checked before any later
   migration is applied), applies the remaining migrations with
   `supabase migration up`, runs `tests/smoke.sql`, checks that no pg_net
   request was queued, and runs the destructive gate and the same
   file-name check as db-deploy (`<14-digit version>_<name>.sql`, unique
   versions). It also fails if
   `seed.sql` contains any SQL statement. `tests/smoke.sql` asserts the
   exact policies, triggers and grants; update its expected values in the
   same PR when a migration changes them on purpose. db-ci is not a
   required check (2026-12-19); its result is reported before merge.
4. Merging to `master` deploys it: a push touching `supabase/migrations/**`
   runs `.github/workflows/db-deploy.yml` (`supabase db push`, see
   [Deploy pipeline](#deploy-pipeline)). Destructive migrations are the
   exception; they need a manual run. Check that the deploy run is green
   before shipping any `web/` version that depends on the change.

## Deploy pipeline

`db-deploy.yml` is the only workflow that holds the production secret
(`SUPABASE_DB_URL`, the session-pooler URI); it never runs on pull
requests. Every run first prints production's migration history (drift
evidence) and fails if it cannot be read. All runs share one lock
(`concurrency: db-deploy`) and a running deploy is never cancelled.
GitHub keeps only one *queued* run per group: if a third run arrives while
one runs and one waits, the waiting run is cancelled, so if a manual run
disappears, dispatch it again.
Every action, `drift-check` included, runs only on `master` (each one gets
the production secret). That check lives in the workflow file, so it is
defence in depth only: anyone with write access could edit it away on a
branch. The real protection is a GitHub Environment holding the secret
with a master-only branch rule (follow-up, needs owner setup).
History parsing and the gates live in `tool/db_deploy_plan.py`
(tests: `python3 -m unittest discover -s tool/tests -p 'test_db_deploy_plan.py'`).
It fails closed on the migrations directory: every `.sql` file there must
be named `<14-digit version>_<name>.sql` and versions must be unique,
otherwise deploy and drift-check stop (the CLI itself would push any
`<digits>_<name>.sql`, bypassing the destructive gate).

Actions (`workflow_dispatch` input `action`; a push always means `deploy`):

- **`deploy`**: baseline guard (refuses unless the baseline version is in
  production's history), destructive gate over the *pending* migrations,
  encrypted backup if a confirmed destructive migration is pending,
  `db push --dry-run` (without `--yes`), `db push --yes` (migrations
  only: `seed.sql` is never pushed, as no `--include-seed` is passed), then verifies that every local version
  is in production's history. Master only.
- **`repair-baseline`**: records the baseline as applied (see below).
  Idempotent; a no-op if it is already recorded. Master only.
- **`drift-check`**: read-only. Runs `supabase db diff` (production vs. a
  shadow database built from `migrations/`) and lists pending versions
  and stray history rows in the run summary. A non-empty diff or a
  failing diff tool is a warning, not a failure. Master only.
- **`repair-stray`**: marks ONE stray history row (a remote version with no
  local file, input `stray_version`) as reverted with `supabase migration
  repair --status reverted`, which only removes that row from
  `supabase_migrations.schema_migrations` (no DDL, no data change).
  Refuses unless the version is a stray row at that moment, then verifies
  it is gone. Master only.

```sh
gh workflow run db-deploy.yml --ref master -f action=drift-check
gh workflow run db-deploy.yml --ref master -f action=repair-baseline
gh workflow run db-deploy.yml --ref master -f action=deploy
gh workflow run db-deploy.yml --ref master -f action=deploy -f confirm_destructive=<version>
gh workflow run db-deploy.yml --ref master -f action=repair-stray -f stray_version=<version>
```

### Destructive migrations

1. The PR adds the `-- destructive-approved: <reason>` header; db-ci's
   gate passes it.
2. Merging does **not** apply it: the push-triggered deploy stops at the
   destructive gate (push runs have no confirmation input). Nothing in
   that run is applied, including non-destructive migrations merged with it.
3. Run `deploy` manually with `confirm_destructive=<its 14-digit version>`.
   Only one destructive migration may be pending per run; merge and deploy
   them one at a time.
4. Before applying, the run dumps production (`supabase db dump`: schema,
   plus `--data-only`), tars the dumps, encrypts them with `age` to the
   repository variable `BACKUP_AGE_PUBLIC_KEY`, and uploads only the
   `.age` file as an artifact (`db-backup-<UTC stamp>-run<id>-before-<version>`,
   30-day retention). Any backup failure fails the run before `db push`.
5. Then it applies and verifies as usual.

The recipient is post-quantum (`age1pq1...`, ML-KEM-768+X25519), which
needs age >= 1.3.0; the workflow installs a pinned age release
(`AGE_VERSION`, checked against `AGE_SHA256`), not the distro package.
Decrypting a backup needs the matching private key, which the owner keeps
offline: `age -d -i <identity file> -o backup.tar.gz <artifact>.age`.

## Destructive gate

`tool/check_destructive_sql.py` (run in `db-ci`) fails if a migration
contains

- `drop table`, `drop schema`, `alter table ... drop [column]`,
- `truncate` (not the `truncate` privilege or trigger event),
- `delete from` without its own `where` (a `where` elsewhere in the
  statement, e.g. after a data-modifying CTE, does not count),
- `alter [column] ... type` / `set data type`,

unless the file's header (the comment lines before the first statement)
contains

```sql
-- destructive-approved: <reason>
```

Replacing code objects (`drop function/policy/trigger/index/view` then
create) is not flagged. Dynamic SQL (`execute '...'` in a DO block or
function) is not inspected; review it by hand. Approved files are printed as `APPROVED <file>`;
the deploy workflow never auto-applies them and needs a manual run with a
typed confirmation instead (see [Destructive migrations](#destructive-migrations)). Self-tests:
`python3 -m unittest discover -s tool/tests -p 'test_check_destructive_sql.py'`.

## Baseline and repair marking

`migrations/20261231000000_baseline.sql` recreates the whole production
database (pg_net, the progress_stage type, the 5 public tables and the
pilot schema, functions, triggers, the 15 RLS policies and the minimal
grants, up to and including "Security fixes (Step 1)") on an empty
database. It was written from `legacy/schema.sql`, final state only, and
holds no data rows (the pilot.settings row, the seeker's display values
and the agent links are production data). Production already has all of
it, so it is **not executed there**. Instead its version is recorded as
applied, once, by the `repair-baseline` action:

```sh
gh workflow run db-deploy.yml --ref master -f action=repair-baseline
# runs: supabase migration repair 20261231000000 --status applied --yes --remote="$SUPABASE_DB_URL"
```

`migration repair` writes only to `supabase_migrations.schema_migrations`
(no DDL, no data change). The action skips the repair if the baseline is
already recorded, and fails unless the history shows it afterwards.
Until it has run, `deploy` refuses to start (otherwise `db push` would
run the baseline against production), so the first push-triggered deploy
after this workflow lands fails at the baseline guard by design. Stray
history rows (remote versions with no local file, e.g. from earlier MCP
`apply_migration` calls) are listed by `drift-check`; mark them
reverted with the `repair-stray` action (one version per run). Production is known
to have one: `20261210091019` (hold_notification_pilot, applied through
MCP on 2026-12-10, see `legacy/schema.sql`). `supabase db push` refuses
to run while remote history has versions with no local file, so it has
to be marked reverted (metadata only) before the first deploy.

Before `repair-baseline`, run `drift-check` once and read its summary:
it is the cross-check of this baseline against production (Issue #16).
If it shows a diff, fix it in the migrations (a PR) before marking the
baseline. The baseline was checked locally against a replay of
`legacy/schema.sql` (identical `pg_dump --schema-only` of public, pilot
and net; RLS matrix 71 passed on both). The first drift-check against
production (2027-01-01, run 53083185954) found three differences, and the
baseline was corrected to match before anything was recorded in
production (the one edit to a merged migration, allowed only because the
baseline had not been applied or recorded anywhere):

- default privileges of `postgres` in `public` (production: new tables
  get only MAINTAIN, REFERENCES, TRIGGER, TRUNCATE for anon /
  authenticated / service_role; new functions and sequences nothing), and
  the grants that follow from them (service_role on the public tables, no
  direct EXECUTE on functions beyond the explicit grants);
- RLS enabled on `pilot.hold_response_notifications` and
  `pilot.hold_release_notifications`;
- a comment inside `pilot_link_new_agent()` that production does not have.

`tests/smoke.sql` (section 9) asserts the first two, so CI keeps
matching production.

Expected drift (not in the migrations): production has Supabase's
platform function `public.rls_auto_enable()` and the event trigger
`ensure_rls` (the dashboard feature that turns on RLS for new public
tables). Supabase manages them, so every drift-check shows them as a
difference; anything else in the diff is real drift.

## Rebuild from scratch

For a new or replacement Supabase project:

1. Create the project (region Tokyo). Check `SHOW server_version;` and keep
   `[db] major_version` in `config.toml` equal to it.
2. Dashboard -> Connect -> Session pooler (port 5432; not the transaction
   pooler 6543): copy the URI, and store it as the GitHub Actions secret
   `SUPABASE_DB_URL`.
3. Apply every migration from zero, locally with the CLI:
   `supabase db push --yes --remote="$SUPABASE_DB_URL"`. Do **not**
   repair-mark the baseline on a fresh project; it must actually run.
   (The `deploy` action cannot do this step: its baseline guard requires
   the baseline to be in the history already. After this step it works.)
4. Insert the admin data by hand (pilot.settings row, seeker display
   values, Vault secret `internal_notify_secret`; see `legacy/schema.sql`
   and README), deploy the Edge Functions, and point `web/config.js` at
   the new project (URL + publishable key). The notify trigger functions
   still hold the old project's function URLs until Issue #17 is done.

Locally (needs Docker): `supabase start` builds the stack from
`migrations/` + `seed.sql`; `supabase db reset` rebuilds it; then
`psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -v ON_ERROR_STOP=1 -f supabase/tests/smoke.sql`.
The CLI version is pinned (`SUPABASE_CLI_VERSION`, same value as Yukiai)
in `.github/workflows/db-ci.yml` and `db-deploy.yml`; bump them together.

## Never

- DDL through the Supabase SQL editor or MCP (`apply_migration`,
  `execute_sql`) against production. Admin data (the pilot.settings row,
  display values) is still set by hand, never by a migration.
- Smoke or fixture tests against production.
- Secrets (DB URL, service_role key, access tokens) in this repo.
