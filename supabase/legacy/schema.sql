-- ===========================================================================
-- FROZEN HISTORY. DO NOT EDIT, DO NOT APPLY ANYWHERE.
-- Since 2026-12-31 (Step 3, Issue #16) the database is defined by
-- supabase/migrations/ (baseline: 20261231000000_baseline.sql) and changed
-- only through new migration files (see supabase/README.md). This file is
-- the hand-maintained record of how production reached that baseline. It
-- cannot be applied to an empty database (the "Pilot fix round" section
-- expects exactly one existing seekers row).
-- ===========================================================================
--
-- job-agent-coordinator: progress board schema
--
-- Status: APPLIED on 2026-12-07 to the Supabase project
-- "job-agent-coordinator" (ref efpzfgrzimgtnuubzepb, region ap-northeast-1
-- Tokyo), together with the Data API grants at the bottom of this file.
-- Verified after application: all tables present, RLS enabled, 11 policies.
--
-- 2026-12-08: the "Tentative holds" section at the end of this file (table
-- holds, 3 policies, trigger holds_before_insert, grants) was APPLIED to the
-- same project. Verified: RLS enabled, 14 policies in total, authenticated
-- has SELECT/INSERT/DELETE only on holds, anon has nothing; RLS behaviour
-- checked with simulated PostgREST claims in a rolled-back transaction.
--
-- 2026-12-08: the "Data API grants" block below was tightened to the
-- minimal set the app uses and APPLIED to the same project. Verified:
-- anon has no grants on any public table; authenticated has seekers and
-- agents SELECT/INSERT, seeker_agents SELECT, progress_records
-- SELECT/INSERT plus UPDATE on (company, role, stage, next_date, memo,
-- updated_by) only; holds unchanged. A 39-check matrix with simulated
-- PostgREST claims (board and holds flows still work; delete, truncate,
-- non-editable columns, approval changes and all anon access fail with
-- 42501) passed in a rolled-back transaction; row counts unchanged.
--
-- 2026-12-10: the "Pilot fix round" section at the end of this file was
-- APPLIED to the same project (via the dashboard SQL editor), together with
-- the admin values (seeker display_name / availability_url, pilot.settings
-- row; values not recorded here). Verified from the catalog: 15 policies in
-- public, trigger agents_pilot_auto_link present, authenticated grants
-- exactly as asserted by supabase/tests/rls_multi_agent.sql (checks
-- 19b, 31a-31d, 32 all pass), anon has no table grants and no EXECUTE on
-- seeker_busy_blocks / pilot_link_new_agent. The behavioural part of that
-- script (checks 01-30) was run against the live project on 2026-12-10 via
-- the dashboard SQL editor: 40 passed, 0 failed; row counts unchanged
-- before/after (users 2, seekers 1, agents 1, links 1, records 1, holds 0,
-- settings 1), so the pilot fix round is fully verified.
--
-- 2026-12-10: the "Hold notification (pilot)" section at the end of this
-- file was APPLIED (catalog-verified; see that section). End-to-end mail
-- test passed on 2026-12-10.
--
-- 2026-12-10: the "Hold responses (pilot)" section at the end of this file
-- (seeker confirms / declines a hold, agent emailed; agent emailed when the
-- seeker releases a confirmed hold) was APPLIED (catalog checks pass, SQL
-- matrix 57 passed / 0 failed, web v8 deployed; see that section).
--
-- 2026-12-10: the "Progress status (pilot)" section at the end of this file
-- (progress_records.status + next_at; next_date dropped) was APPLIED via
-- the dashboard SQL editor (V1-V7 pass, SQL matrix 66 passed / 0 failed,
-- web v9 deployed; see that section). The progress_records definition and
-- the grants block above still show next_date as originally applied.
--
-- 2026-12-11: the "Security fixes (Step 1)" section at the end of this
-- file (updated_by server-only and not selectable, holds DELETE by status
-- tightened, notify shared secret + kill switches in the claim RPCs) was
-- added; parts S-A and S-B were APPLIED to production by 2026-12-13 (PR #1
-- merged after the apply). The grants for progress_records in the "Data
-- API grants" block are superseded by that section.
--
-- Not changed: the default privileges owned by supabase_admin still grant
-- broad rights on FUTURE public tables (and EXECUTE on functions) to anon
-- and authenticated. Every new table must revoke explicitly, as holds and
-- the grants block below do.
--
-- Model:
--   seekers            -- job seekers (pilot: exactly one row in practice)
--   agents             -- recruitment agents
--   seeker_agents      -- connection link (historically "approval"): only
--                         connected agents may read/write that seeker's
--                         progress records. Pilot: created automatically
--                         for every new agent (see "Pilot fix round").
--   progress_records   -- one row per company the seeker is in process with
--   holds              -- tentative holds (仮押さえ) on the seeker's free time,
--                         placed by approved agents, active for 48 hours;
--                         the seeker may confirm or decline them (status,
--                         see "Hold responses (pilot)")
--
-- Identity: seekers.id and agents.id reference auth.users(id), so a row
-- exists only for users who have signed in at least once.

create type progress_stage as enum (
  '応募済み',
  '書類選考',
  '一次面接',
  '二次面接',
  '最終面接',
  '内定',
  '見送り',
  '辞退'
);

create table public.seekers (
  id         uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

create table public.agents (
  id         uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

create table public.seeker_agents (
  seeker_id  uuid not null references public.seekers (id) on delete cascade,
  agent_id   uuid not null references public.agents (id) on delete cascade,
  approved_at timestamptz not null default now(),
  primary key (seeker_id, agent_id)
);

create table public.progress_records (
  id         uuid primary key default gen_random_uuid(),
  seeker_id  uuid not null references public.seekers (id) on delete cascade,
  company    text not null,
  role       text,
  stage      progress_stage not null default '応募済み',
  next_date  date,
  memo       text,
  updated_by uuid references auth.users (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index progress_records_seeker_idx
  on public.progress_records (seeker_id, updated_at desc);

-- ---------------------------------------------------------------------------
-- Helper: is the current user an approved agent of the given seeker?
-- ---------------------------------------------------------------------------
create or replace function public.is_approved_agent(target_seeker uuid)
returns boolean
language sql
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.seeker_agents
    where seeker_id = target_seeker
      and agent_id = auth.uid()
  );
$$;

-- ---------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------
alter table public.seekers       enable row level security;
alter table public.agents        enable row level security;
alter table public.seeker_agents enable row level security;
alter table public.progress_records enable row level security;

-- seekers: a seeker sees only their own row; an approved agent may see the
-- seeker rows they are approved for (needed to resolve names/context).
create policy "seeker reads own row"
  on public.seekers for select
  using (id = auth.uid() or public.is_approved_agent(id));

create policy "seeker inserts own row"
  on public.seekers for insert
  with check (id = auth.uid());

-- agents: an agent sees their own row; a seeker sees agents linked to them.
create policy "agent reads own row"
  on public.agents for select
  using (
    id = auth.uid()
    or exists (
      select 1 from public.seeker_agents
      where agent_id = public.agents.id
        and seeker_id = auth.uid()
    )
  );

create policy "agent inserts own row"
  on public.agents for insert
  with check (id = auth.uid());

-- seeker_agents: only the seeker creates/removes approvals for themselves.
-- Both parties can read the link rows they belong to.
create policy "parties read their approval links"
  on public.seeker_agents for select
  using (seeker_id = auth.uid() or agent_id = auth.uid());

create policy "seeker creates approvals"
  on public.seeker_agents for insert
  with check (seeker_id = auth.uid());

create policy "seeker removes approvals"
  on public.seeker_agents for delete
  using (seeker_id = auth.uid());

-- progress_records: the core rule.
--   read : the seeker themselves, or an agent they approved.
--   write: an approved agent (records are agent-maintained), or the seeker.
create policy "seeker or approved agent reads progress"
  on public.progress_records for select
  using (seeker_id = auth.uid() or public.is_approved_agent(seeker_id));

create policy "approved agent or seeker inserts progress"
  on public.progress_records for insert
  with check (
    (seeker_id = auth.uid() or public.is_approved_agent(seeker_id))
    and updated_by = auth.uid()
  );

create policy "approved agent or seeker updates progress"
  on public.progress_records for update
  using (seeker_id = auth.uid() or public.is_approved_agent(seeker_id))
  with check (
    (seeker_id = auth.uid() or public.is_approved_agent(seeker_id))
    and updated_by = auth.uid()
  );

create policy "seeker deletes own progress"
  on public.progress_records for delete
  using (seeker_id = auth.uid());

-- ---------------------------------------------------------------------------
-- updated_at maintenance
-- ---------------------------------------------------------------------------
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger progress_records_touch
  before update on public.progress_records
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------------
-- Data API grants (minimal set, applied 2026-12-08; replaces the broad
-- select/insert/update/delete grants of 2026-12-07)
-- Only what web/app.js actually does is granted. Row Level Security above
-- still decides which rows each user can touch.
--   * The project's default privileges also hand TRUNCATE / REFERENCES /
--     TRIGGER (and, for authenticated, full DML) to anon and authenticated
--     on new public tables, so everything is revoked first. TRUNCATE in
--     particular bypasses RLS. anon ends with no grants at all.
--   * seekers / agents: read (role detection, agents policy subquery) and
--     insert (first-sign-in role choice). No update / delete.
--   * seeker_agents: read only. The "seeker creates approvals" and
--     "seeker removes approvals" policies stay but are dormant: approvals
--     are made with admin SQL (postgres), not from the app. Grant
--     insert / delete again if an approval screen is added.
--   * progress_records: read, insert, and UPDATE limited to the columns the
--     edit form writes, so id / seeker_id / created_at / updated_at cannot
--     be rewritten through the API (updated_at is set by the trigger, which
--     needs no column grant). No delete: "seeker deletes own progress" is
--     dormant until a delete feature exists and DELETE is granted again.
-- ---------------------------------------------------------------------------
revoke all on public.seekers, public.agents, public.seeker_agents, public.progress_records
  from anon, authenticated;
grant select, insert on public.seekers to authenticated;
grant select, insert on public.agents to authenticated;
grant select on public.seeker_agents to authenticated;
grant select, insert on public.progress_records to authenticated;
grant update (company, role, stage, next_date, memo, updated_by)
  on public.progress_records to authenticated;

-- ===========================================================================
-- Tentative holds (仮押さえ) — added 2026-12-08
-- ===========================================================================
-- An approved agent places a tentative hold on part of one of the seeker's
-- free slots (slots come from the public availability.json; this table only
-- stores the holds). date / start_time / end_time are Asia/Tokyo wall-clock
-- values, the same convention as availability.json.
--
-- Lifetime: a hold is active while expires_at > now(). expires_at is set by
-- the trigger below to created_at + 48 hours; expiry is evaluated lazily at
-- read time (no cron, expired rows simply stop being shown). Released /
-- cancelled holds are deleted.
--
-- Access (mirrors progress_records):
--   read  : the seeker themselves, or an agent they approved.
--   insert: an approved agent only, and only as themselves (agent_id).
--   delete: the seeker (release, 解除) or the owning approved agent (cancel).
--   update: nobody (no policy, no grant).
create table public.holds (
  id         uuid primary key default gen_random_uuid(),
  seeker_id  uuid not null references public.seekers (id) on delete cascade,
  agent_id   uuid not null references public.agents (id) on delete cascade,
  date       date not null,
  start_time time not null,
  end_time   time not null,
  company    text not null check (btrim(company) <> ''),
  memo       text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '48 hours',
  constraint holds_time_order check (end_time > start_time)
);

create index holds_seeker_date_idx
  on public.holds (seeker_id, date, start_time);

alter table public.holds enable row level security;

create policy "seeker or approved agent reads holds"
  on public.holds for select
  using (seeker_id = auth.uid() or public.is_approved_agent(seeker_id));

create policy "approved agent creates own holds"
  on public.holds for insert
  with check (public.is_approved_agent(seeker_id) and agent_id = auth.uid());

create policy "seeker or owning approved agent deletes holds"
  on public.holds for delete
  using (
    seeker_id = auth.uid()
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id))
  );

-- BEFORE INSERT: server-side timestamps and the no-overlap rule.
--   * created_at / expires_at are always set here; client values are ignored.
--   * Overlap with another ACTIVE hold of the same seeker on the same date is
--     rejected. The check runs only for approved agents of that seeker: for
--     anyone else the insert falls through to RLS and fails with the plain
--     policy error, so an unapproved caller learns nothing about existing
--     holds. A per-seeker advisory lock serialises concurrent inserts so two
--     overlapping holds cannot both pass the check.
create or replace function public.holds_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.created_at := now();
  new.expires_at := now() + interval '48 hours';

  if not public.is_approved_agent(new.seeker_id) then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('holds:' || new.seeker_id::text, 0));

  if exists (
    select 1 from public.holds h
    where h.seeker_id = new.seeker_id
      and h.date = new.date
      and h.expires_at > now()
      and h.start_time < new.end_time
      and new.start_time < h.end_time
  ) then
    raise exception '既存の仮押さえと時間が重なっています'
      using errcode = 'exclusion_violation';
  end if;

  return new;
end;
$$;

revoke all on function public.holds_before_insert() from public;

create trigger holds_before_insert
  before insert on public.holds
  for each row execute function public.holds_before_insert();

-- Data API grants: select / insert / delete only (no update).
-- The project's default privileges also hand TRUNCATE / REFERENCES / TRIGGER
-- on new public tables to anon and authenticated; revoke them here so that
-- authenticated holds exactly select/insert/delete and anon holds nothing.
revoke all on public.holds from anon, authenticated;
grant select, insert, delete on public.holds to authenticated;

-- ===========================================================================
-- Pilot fix round: multiple agents, auto-connection, hold separation
-- — added 2026-12-09
-- ===========================================================================
-- Status: APPLIED 2026-12-10 (see the header of this file).
-- Policy count after apply: 15, verified live (holds: 1 replaced; progress_records:
-- 2 replaced; agents: +1).
--
-- What changes:
--   * seekers / agents get display_name (labels in the UI). seekers also
--     gets availability_url (PILOT ONLY: replaced by an availability edge
--     function in the product phase).
--   * Agents are connected to the pilot seeker automatically: an AFTER
--     INSERT trigger on agents creates the seeker_agents link from the
--     private pilot.settings row. Agents who signed up earlier are linked
--     by a one-time backfill. A link removed by admin SQL stays removed
--     (the trigger fires once per agent).
--   * "Approved" in the names below (is_approved_agent, approved_at) now
--     means "connected"; the names are kept to avoid touching verified
--     policies.
--   * progress_records: unchanged visibility. Every connected agent reads
--     and edits all of the seeker's records. The seeker only reads them
--     (seeker write policies replaced by agent-only ones). updated_by stays
--     an internal column and is not shown as attribution in the UI.
--   * holds: each agent reads only its own holds in detail; the seeker
--     reads all. Other agents' holds reach an agent only as anonymous busy
--     blocks (date, start_time, end_time) via seeker_busy_blocks().
--   * seekers INSERT is revoked: new sign-ins can only become agents. A
--     user who has both a seekers row and an agents row (the pilot owner
--     testing both sides) gets both views in the client.
--   * agents may update their own display_name.
--
-- Admin values (set at apply time with admin SQL, never committed):
--   update public.seekers set display_name = :name, availability_url = :url
--     where id = :pilot_seeker;

-- M1 people: names for labels; pilot-only availability source
alter table public.seekers
  add column display_name text check (display_name is null or btrim(display_name) <> ''),
  add column availability_url text;
alter table public.agents
  add column display_name text check (display_name is null or btrim(display_name) <> '');

-- M4 anonymous busy blocks for connected agents. Returns no id, company,
-- memo, agent_id, created_at or expires_at; expiry is filtered here.
-- The caller's own holds are excluded (they come from the table, with
-- details).
create or replace function public.seeker_busy_blocks(target_seeker uuid)
returns table (date date, start_time time, end_time time)
language sql
stable
security definer
set search_path = public
as $$
  select h.date, h.start_time, h.end_time
  from public.holds h
  where h.seeker_id = target_seeker
    and h.expires_at > now()
    and h.agent_id <> auth.uid()
    and (target_seeker = auth.uid() or public.is_approved_agent(target_seeker))
  order by h.date, h.start_time;
$$;
revoke all on function public.seeker_busy_blocks(uuid) from public, anon, authenticated;
grant execute on function public.seeker_busy_blocks(uuid) to authenticated;

-- holds: detail only for the seeker and the owning connected agent.
drop policy "seeker or approved agent reads holds" on public.holds;
create policy "seeker or owning agent reads holds"
  on public.holds for select
  using (
    seeker_id = auth.uid()
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id))
  );

-- progress_records: same visibility; writes by connected agents only
-- (the seeker's board is read-only).
drop policy "approved agent or seeker inserts progress" on public.progress_records;
drop policy "approved agent or seeker updates progress" on public.progress_records;
create policy "connected agent inserts progress"
  on public.progress_records for insert
  with check (public.is_approved_agent(seeker_id) and updated_by = auth.uid());
create policy "connected agent updates progress"
  on public.progress_records for update
  using (public.is_approved_agent(seeker_id))
  with check (public.is_approved_agent(seeker_id) and updated_by = auth.uid());

-- seekers: no self sign-up as seeker in the pilot. The "seeker inserts own
-- row" policy stays but is dormant without the grant.
revoke insert on public.seekers from authenticated;

-- agents: edit own display name only.
grant update (display_name) on public.agents to authenticated;
create policy "agent updates own row"
  on public.agents for update
  using (id = auth.uid())
  with check (id = auth.uid());

-- M5 pilot auto-connection. pilot is not an API-exposed schema and has no
-- grants. Kill switch: update pilot.settings set auto_link_agents = false.
-- Product-phase removal: drop trigger agents_pilot_auto_link on
-- public.agents; drop function public.pilot_link_new_agent();
-- drop schema pilot cascade.
create schema pilot;
revoke all on schema pilot from public, anon, authenticated;
create table pilot.settings (
  only_row         boolean primary key default true check (only_row),
  seeker_id        uuid not null references public.seekers (id) on delete cascade,
  auto_link_agents boolean not null default true
);
revoke all on pilot.settings from public, anon, authenticated;

create or replace function public.pilot_link_new_agent()
returns trigger
language plpgsql
security definer
set search_path = public, pilot
as $$
begin
  insert into public.seeker_agents (seeker_id, agent_id)
  select s.seeker_id, new.id from pilot.settings s where s.auto_link_agents
  on conflict do nothing;
  return new; -- no settings row or flag off: agent row created, no link
end;
$$;
revoke all on function public.pilot_link_new_agent() from public, anon, authenticated;

create trigger agents_pilot_auto_link
  after insert on public.agents
  for each row execute function public.pilot_link_new_agent();

-- Point pilot.settings at the single pilot seeker (refuses to guess if
-- there is not exactly one seekers row), then connect agents who signed
-- up before this round.
do $$
begin
  if (select count(*) from public.seekers) <> 1 then
    raise exception 'expected exactly one seekers row';
  end if;
end;
$$;
insert into pilot.settings (seeker_id) select id from public.seekers;
insert into public.seeker_agents (seeker_id, agent_id)
select s.seeker_id, a.id from pilot.settings s cross join public.agents a
where s.auto_link_agents
on conflict do nothing;

-- ===========================================================================
-- Hold notification (pilot) — added 2026-12-10
-- ===========================================================================
-- Status: APPLIED 2026-12-10 via MCP apply_migration (migration
-- 20261210091019 hold_notification_pilot; the only entry in the migration
-- history, earlier applies bypassed it). Verified from the catalog: pg_net
-- 0.20.4 installed (objects in schema net), triggers on holds =
-- holds_before_insert + holds_notify_after_insert, notify_holds = true,
-- claim_hold_notification EXECUTE only for service_role (not anon /
-- authenticated), holds_notify_after_insert not executable by anon /
-- authenticated, no anon / authenticated privileges on
-- pilot.hold_notifications, policies still 15. End-to-end mail test
-- passed 2026-12-10 (GMAIL_* secrets set).
--
-- What it does: when a hold is inserted, the seeker gets an email
-- (【仮押さえ】subject; 【テスト】 prefix when agent_id = seeker_id).
--   * AFTER INSERT trigger on holds -> net.http_post (pg_net). pg_net only
--     enqueues; the HTTP request is sent by a background worker after
--     COMMIT, so a rolled-back insert sends nothing and the insert never
--     waits for the mail. The trigger body swallows every error (warning
--     only) and returns null, so it cannot abort an insert.
--   * The payload is the hold id only (no company / memo in pg_net's
--     request and response tables, which keep rows for 6 hours).
--   * Edge Function notify-hold-created (verify_jwt off; source in
--     supabase/functions/notify-hold-created/) calls
--     claim_hold_notification() with the service role and sends the mail
--     via Gmail SMTP (port 465). Sender, recipient and app password are
--     Edge Function secrets (GMAIL_USER, GMAIL_APP_PASSWORD), never in
--     this repository.
--   * The claim RPC is the gate for the public function URL: it returns
--     data only for an existing hold created in the last 10 minutes, and
--     only once per hold (pilot.hold_notifications). No retry on SMTP
--     failure (pilot decision).
--   * The mail goes only to the seeker. It names the agent, which the
--     seeker already sees on hold chips; never notify other agents.
--
-- Kill switch: update pilot.settings set notify_holds = false;
-- Product-phase removal: drop trigger holds_notify_after_insert on
-- public.holds; drop function public.holds_notify_after_insert();
-- drop function public.claim_hold_notification(uuid);
-- drop table pilot.hold_notifications; (pg_net may stay installed)

create extension if not exists pg_net;   -- creates schema net

alter table pilot.settings
  add column notify_holds boolean not null default true;

-- Dedupe / audit log. pilot schema: not API-exposed, no grants.
create table pilot.hold_notifications (
  hold_id    uuid primary key references public.holds (id) on delete cascade,
  claimed_at timestamptz not null default now()
);
revoke all on pilot.hold_notifications from public, anon, authenticated;

-- AFTER INSERT: enqueue an async POST with the hold id only.
create or replace function public.holds_notify_after_insert()
returns trigger language plpgsql security definer
set search_path = public, pilot, extensions
as $$
begin
  begin
    if exists (select 1 from pilot.settings where notify_holds) then
      perform net.http_post(
        url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-created',
        body := jsonb_build_object('hold_id', new.id),
        headers := '{"Content-Type":"application/json"}'::jsonb,
        timeout_milliseconds := 15000
      );
    end if;
  exception when others then
    raise warning 'hold notification not queued: %', sqlerrm;
  end;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_insert() from public, anon, authenticated;

create trigger holds_notify_after_insert
  after insert on public.holds
  for each row execute function public.holds_notify_after_insert();

-- Called by the Edge Function with the service role only. Claims the
-- notification once, only for a fresh hold, and returns display-ready text.
create or replace function public.claim_hold_notification(p_hold_id uuid)
returns table (company text, memo text, date_label text, time_label text,
               expires_label text, agent_name text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  insert into pilot.hold_notifications (hold_id)
  select h.id from public.holds h
  where h.id = p_hold_id and h.created_at > now() - interval '10 minutes'
  on conflict do nothing;
  if not found then return; end if;          -- unknown, stale, or already sent
  return query
  select h.company, h.memo,
         to_char(h.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from h.date)::int + 1] || ')',
         to_char(h.start_time, 'HH24:MI') || '–' || to_char(h.end_time, 'HH24:MI'),
         to_char(h.expires_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(a.display_name, '名前未設定のエージェント'),
         h.agent_id = h.seeker_id
  from public.holds h left join public.agents a on a.id = h.agent_id
  where h.id = p_hold_id;
end;
$$;
revoke all on function public.claim_hold_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_notification(uuid) to service_role;

-- ===========================================================================
-- Hold responses (pilot) — added 2026-12-10
-- ===========================================================================
-- Status: APPLIED 2026-12-10 via the dashboard SQL editor (MCP
-- apply_migration "hold_response_pilot" had been cancelled by the client, so
-- this apply is not in the migration history). Verified: catalog checks pass
-- (11/11: new holds columns, 4 triggers on holds, 15 policies,
-- respond_to_hold EXECUTE authenticated only, both claim RPCs service_role
-- only, no anon / authenticated privileges on the two new pilot tables,
-- notify_hold_responses = true); supabase/tests/rls_multi_agent.sql run live
-- in the SQL editor: 57 passed, 0 failed; web/ v8 (app.js v=8) deployed.
-- The net.http_* revoke (H below) was confirmed a no-op: anon /
-- authenticated still have EXECUTE via PUBLIC. Edge Function
-- notify-hold-response is deployed (v2, verify_jwt off); after the apply it
-- returns 200 {skipped:true} for random hold_id / release_id payloads. Live
-- confirm / decline / release mail test passed on 2026-12-10.
--
-- What it does:
--   * holds.status: held | confirmed | declined (text + CHECK). New holds
--     always start as held (forced by holds_before_insert). responded_at is
--     set by the server; decline_reason is optional, single line, <= 200
--     characters, only on declined holds.
--   * The seeker answers a hold through public.respond_to_hold(hold_id,
--     decision, reason): only the owning seeker, only while the hold is held
--     and unexpired, exactly once. holds still has no UPDATE grant or
--     policy; one opaque error (P0002) for "unknown / not yours / already
--     answered / expired".
--   * "Blocking" (overlap check, busy blocks, client): status = 'confirmed'
--     or (status = 'held' and expires_at > now()). Confirmed holds do not
--     expire; confirmed holds on past dates (JST) are no longer returned as
--     busy blocks. Declined holds free the slot at once; the seeker and the
--     owning agent still see them, with the reason, for 7 days after the
--     response (client-side filter; the row is kept, not deleted).
--   * Delete: the seeker may delete (解除) any hold except a declined one,
--     so the agent always gets to see the reason; the owning agent may
--     delete (取消) its own holds except a confirmed one (it must contact
--     the seeker instead).
--   * Visibility is unchanged: status and decline_reason live on the holds
--     row and follow its SELECT policy (seeker + owning agent). Other agents
--     only get anonymous busy blocks; a confirmed hold looks like a held one
--     and a declined hold does not reach them at all.
--
-- Agent notifications (same pipeline as "Hold notification (pilot)"):
--   * held -> confirmed / declined: AFTER UPDATE trigger
--     holds_notify_after_respond -> pg_net POST {"hold_id"} to the Edge
--     Function notify-hold-response, which claims once through
--     claim_hold_response_notification() (response within the last 10
--     minutes, once per hold, pilot.hold_response_notifications) and mails
--     the agent's sign-in address from GMAIL_USER.
--   * The seeker releases (deletes) a CONFIRMED hold: AFTER DELETE trigger
--     holds_notify_after_release. The hold row is gone after the delete, so
--     the trigger first copies what the mail needs (company, date, times,
--     confirmed_at, ids) into pilot.hold_release_notifications and POSTs
--     only that row's id {"release_id"}; the function claims it once through
--     claim_hold_release_notification() (released within 10 minutes, not
--     claimed before). Only deletes made by the seeker themselves
--     (auth.uid() = seeker_id) are notified; admin SQL deletes and cascades
--     send nothing. The agent's 取消 of a held hold sends no mail.
--   * Subjects: 【仮押さえ確定】 / 【仮押さえお断り】 / 【確定解除】, with the
--     【テスト】 prefix when agent_id = seeker_id. The decline reason appears
--     only in the mail body (（理由の記載なし） when empty).
--   * pg_net payloads carry ids only; no address, company or reason sits in
--     net.* tables. Rolled-back transactions send nothing (pg_net sends after
--     COMMIT). Trigger bodies swallow every error (warning only).
--
-- Kill switch (both mails): update pilot.settings set notify_hold_responses = false;
-- Product-phase removal of the notifications: drop trigger
-- holds_notify_after_respond on public.holds; drop trigger
-- holds_notify_after_release on public.holds; drop function
-- public.holds_notify_after_respond(); drop function
-- public.holds_notify_after_release(); drop function
-- public.claim_hold_response_notification(uuid); drop function
-- public.claim_hold_release_notification(uuid); drop table
-- pilot.hold_response_notifications; drop table
-- pilot.hold_release_notifications; alter table pilot.settings drop column
-- notify_hold_responses. (status / respond_to_hold are product features.)

-- R1 columns (existing rows become 'held')
alter table public.holds
  add column status text not null default 'held'
    constraint holds_status_check check (status in ('held', 'confirmed', 'declined')),
  add column responded_at timestamptz,
  add column decline_reason text
    constraint holds_decline_reason_len check (decline_reason is null or char_length(decline_reason) <= 200),
  add constraint holds_response_consistent check (
    (status = 'held') = (responded_at is null)
    and (decline_reason is null or status = 'declined'));

-- R2 inserts always start as 'held' (authenticated has table-level INSERT,
-- so a client could otherwise insert status = 'confirmed'); the overlap
-- check becomes status-aware. create or replace keeps the existing
-- revoke and trigger.
create or replace function public.holds_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.created_at := now();
  new.expires_at := now() + interval '48 hours';
  new.status := 'held';
  new.responded_at := null;
  new.decline_reason := null;

  if not public.is_approved_agent(new.seeker_id) then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('holds:' || new.seeker_id::text, 0));

  if exists (
    select 1 from public.holds h
    where h.seeker_id = new.seeker_id
      and h.date = new.date
      and (h.status = 'confirmed' or (h.status = 'held' and h.expires_at > now()))
      and h.start_time < new.end_time
      and new.start_time < h.end_time
  ) then
    raise exception '既存の仮押さえと時間が重なっています'
      using errcode = 'exclusion_violation';
  end if;

  return new;
end;
$$;

-- R3 busy blocks: same columns, status-aware; confirmed holds on past
-- dates (JST) dropped.
create or replace function public.seeker_busy_blocks(target_seeker uuid)
returns table (date date, start_time time, end_time time)
language sql
stable
security definer
set search_path = public
as $$
  select h.date, h.start_time, h.end_time
  from public.holds h
  where h.seeker_id = target_seeker
    and ( (h.status = 'held' and h.expires_at > now())
       or (h.status = 'confirmed' and h.date >= (now() at time zone 'Asia/Tokyo')::date) )
    and h.agent_id <> auth.uid()
    and (target_seeker = auth.uid() or public.is_approved_agent(target_seeker))
  order by h.date, h.start_time;
$$;
revoke all on function public.seeker_busy_blocks(uuid) from public, anon, authenticated;
grant execute on function public.seeker_busy_blocks(uuid) to authenticated;

-- R4 the response RPC (seeker only). The reason is optional on decline:
-- control characters (incl. CR/LF) collapse to a space, trimmed, empty ->
-- null, at most 200 characters. Ignored on confirm.
create or replace function public.respond_to_hold(
  p_hold_id uuid, p_decision text, p_reason text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reason text;
begin
  if p_decision is null or p_decision not in ('confirmed', 'declined') then
    raise exception 'invalid decision' using errcode = '22023';
  end if;
  v_reason := nullif(btrim(regexp_replace(coalesce(p_reason, ''), '[[:cntrl:]]+', ' ', 'g')), '');
  if p_decision = 'confirmed' then
    v_reason := null;
  elsif v_reason is not null and char_length(v_reason) > 200 then
    raise exception 'reason too long' using errcode = '22001';
  end if;

  -- Same per-seeker lock as holds_before_insert: a response and an
  -- overlapping insert at the expiry boundary are serialised.
  perform pg_advisory_xact_lock(hashtextextended('holds:' || auth.uid()::text, 0));

  update public.holds h
     set status = p_decision, responded_at = now(), decline_reason = v_reason
   where h.id = p_hold_id
     and h.seeker_id = auth.uid()
     and h.status = 'held'
     and h.expires_at > clock_timestamp();
  if not found then
    raise exception 'hold cannot be answered' using errcode = 'P0002';
  end if;
end;
$$;
revoke all on function public.respond_to_hold(uuid, text, text) from public, anon, authenticated;
grant execute on function public.respond_to_hold(uuid, text, text) to authenticated;

-- R5 delete: the seeker any hold but a declined one; the owning connected
-- agent its own holds but not a confirmed one. Replaces one policy (the
-- count stays 15). Superseded by S3 in "Security fixes (Step 1)".
drop policy "seeker or owning approved agent deletes holds" on public.holds;
create policy "seeker or owning agent deletes holds by status"
  on public.holds for delete
  using (
    (seeker_id = auth.uid() and status <> 'declined')
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id) and status <> 'confirmed')
  );

-- N1 kill switch and dedupe tables (pilot schema: not API-exposed, no grants)
alter table pilot.settings
  add column notify_hold_responses boolean not null default true;

create table pilot.hold_response_notifications (
  hold_id    uuid primary key references public.holds (id) on delete cascade,
  claimed_at timestamptz not null default now()
);
revoke all on pilot.hold_response_notifications from public, anon, authenticated;

-- Snapshot of a released confirmed hold (the holds row is deleted).
-- No FK to holds on purpose.
create table pilot.hold_release_notifications (
  id           uuid primary key default gen_random_uuid(),
  hold_id      uuid not null unique,
  seeker_id    uuid not null,
  agent_id     uuid not null,
  company      text not null,
  date         date not null,
  start_time   time not null,
  end_time     time not null,
  confirmed_at timestamptz,
  released_at  timestamptz not null default now(),
  claimed_at   timestamptz
);
revoke all on pilot.hold_release_notifications from public, anon, authenticated;

-- N2 AFTER UPDATE (held -> confirmed / declined): enqueue {"hold_id"}.
create or replace function public.holds_notify_after_respond()
returns trigger language plpgsql security definer
set search_path = public, pilot, extensions
as $$
begin
  begin
    if exists (select 1 from pilot.settings where notify_hold_responses) then
      perform net.http_post(
        url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-response',
        body := jsonb_build_object('hold_id', new.id),
        headers := '{"Content-Type":"application/json"}'::jsonb,
        timeout_milliseconds := 15000
      );
    end if;
  exception when others then
    raise warning 'hold response notification not queued: %', sqlerrm;
  end;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_respond() from public, anon, authenticated;

create trigger holds_notify_after_respond
  after update of status on public.holds
  for each row
  when (old.status = 'held' and new.status in ('confirmed', 'declined'))
  execute function public.holds_notify_after_respond();

-- N3 AFTER DELETE of a confirmed hold by the seeker: snapshot, then
-- enqueue {"release_id"}. The inner block is a subtransaction: on any
-- error the snapshot is undone and the delete still succeeds.
create or replace function public.holds_notify_after_release()
returns trigger language plpgsql security definer
set search_path = public, pilot, extensions
as $$
declare
  v_id uuid;
begin
  if coalesce(auth.uid() = old.seeker_id, false) then
    begin
      if exists (select 1 from pilot.settings where notify_hold_responses) then
        insert into pilot.hold_release_notifications
          (hold_id, seeker_id, agent_id, company, date, start_time, end_time, confirmed_at)
        values
          (old.id, old.seeker_id, old.agent_id, old.company, old.date,
           old.start_time, old.end_time, old.responded_at)
        on conflict (hold_id) do nothing
        returning id into v_id;
        if v_id is not null then
          perform net.http_post(
            url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-response',
            body := jsonb_build_object('release_id', v_id),
            headers := '{"Content-Type":"application/json"}'::jsonb,
            timeout_milliseconds := 15000
          );
        end if;
      end if;
    exception when others then
      raise warning 'hold release notification not queued: %', sqlerrm;
    end;
  end if;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_release() from public, anon, authenticated;

create trigger holds_notify_after_release
  after delete on public.holds
  for each row
  when (old.status = 'confirmed')
  execute function public.holds_notify_after_release();

-- N4 claims (service role only). Display-ready text plus the agent's
-- sign-in email (null if missing).
create or replace function public.claim_hold_response_notification(p_hold_id uuid)
returns table (decision text, company text, memo text, date_label text,
               time_label text, decline_reason text, responded_label text,
               seeker_name text, agent_name text, agent_email text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  insert into pilot.hold_response_notifications (hold_id)
  select h.id from public.holds h
  where h.id = p_hold_id
    and h.status in ('confirmed', 'declined')
    and h.responded_at > now() - interval '10 minutes'
  on conflict do nothing;
  if not found then return; end if;          -- unknown, stale, or already sent
  return query
  select h.status, h.company, h.memo,
         to_char(h.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from h.date)::int + 1] || ')',
         to_char(h.start_time, 'HH24:MI') || '–' || to_char(h.end_time, 'HH24:MI'),
         h.decline_reason,
         to_char(h.responded_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(s.display_name, '求職者'),
         coalesce(a.display_name, 'エージェント'),
         nullif(btrim(u.email), '')::text,
         h.agent_id = h.seeker_id
  from public.holds h
  join public.seekers s on s.id = h.seeker_id
  left join public.agents a on a.id = h.agent_id
  left join auth.users u on u.id = h.agent_id
  where h.id = p_hold_id;
end;
$$;
revoke all on function public.claim_hold_response_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_response_notification(uuid) to service_role;

create or replace function public.claim_hold_release_notification(p_release_id uuid)
returns table (company text, date_label text, time_label text,
               confirmed_label text, released_label text,
               seeker_name text, agent_name text, agent_email text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  return query
  with c as (
    update pilot.hold_release_notifications r
       set claimed_at = now()
     where r.id = p_release_id
       and r.claimed_at is null
       and r.released_at > now() - interval '10 minutes'
    returning r.*
  )
  select c.company,
         to_char(c.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from c.date)::int + 1] || ')',
         to_char(c.start_time, 'HH24:MI') || '–' || to_char(c.end_time, 'HH24:MI'),
         coalesce(to_char(c.confirmed_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'), '不明'),
         to_char(c.released_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(s.display_name, '求職者'),
         coalesce(a.display_name, 'エージェント'),
         nullif(btrim(u.email), '')::text,
         c.agent_id = c.seeker_id
  from c
  left join public.seekers s on s.id = c.seeker_id
  left join public.agents a on a.id = c.agent_id
  left join auth.users u on u.id = c.agent_id;
end;
$$;
revoke all on function public.claim_hold_release_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_release_notification(uuid) to service_role;

-- H hardening carried over from the notification round: take EXECUTE on
-- pg_net's HTTP functions away from the API roles. The trigger functions
-- run as their owner (postgres) and are not affected. NOTE: on the hosted
-- project these functions are owned by supabase_admin with a default
-- (NULL) ACL, i.e. EXECUTE comes from PUBLIC, and postgres holds no grant
-- option, so this revoke may be a no-op (Postgres only warns). See the
-- status line above for the verified outcome.
revoke execute on function net.http_get(text, jsonb, jsonb, integer),
  net.http_post(text, jsonb, jsonb, jsonb, integer) from anon, authenticated;

-- ===========================================================================
-- Progress status (pilot) — added 2026-12-10
-- ===========================================================================
-- Status: APPLIED 2026-12-10 via the dashboard SQL editor (pasted by the
-- user, so this apply is not in list_migrations). Verified: read-only
-- checks V1-V7 all pass; supabase/tests/rls_multi_agent.sql run live in
-- the SQL editor: 66 passed, 0 failed. web/ v9 (app.js v=9, styles.css
-- v=4) deployed after the verification.
--
-- What changes:
--   * progress_records gets status text (unscheduled = 日程調整中,
--     scheduled = 予定あり, awaiting_result = 結果待ち; ASCII codes, the
--     client maps them to labels) and next_at timestamptz (the 予定あり
--     datetime). next_date is dropped in the same transaction.
--   * One consistency CHECK ties them to stage:
--       - terminal stages (内定 / 見送り / 辞退): status and next_at both null;
--       - every other stage: status required, and next_at set if and only
--         if status = 'scheduled'.
--     Violations raise 23514; the client validates first.
--   * Backfill of existing rows:
--       terminal stage                      -> null / null (next_date discarded)
--       non-terminal with next_date         -> scheduled / next_date 00:00 JST
--       応募済み / 書類選考 without next_date -> awaiting_result / null
--       一次 / 二次 / 最終面接 without next_date -> unscheduled / null
--     The backfill runs with progress_records_touch disabled, so
--     updated_at (board order, 「最新の進捗」) is not bumped.
--   * 00:00 JST convention: a next_at whose Asia/Tokyo time is exactly
--     00:00 means "date known, time unknown" (only produced by the
--     backfill of a bare date). The client shows it date-only and rejects
--     00:00 as a typed time, so the marker stays unambiguous.
--   * Grants: column UPDATE on (status, next_at) for authenticated;
--     next_date's grant goes away with the column. Policies are unchanged
--     (still 15): the new columns follow progress_records' row visibility
--     (the seeker plus every connected agent, no attribution). A 予定あり
--     datetime is therefore visible to every connected agent.
--
-- Rollback (by hand): add next_date date back, set it from
-- (next_at at time zone 'Asia/Tokyo')::date, drop the two constraints and
-- the two columns, re-grant update (next_date).

-- P1 columns
alter table public.progress_records
  add column status text,
  add column next_at timestamptz;

-- P2 backfill without bumping updated_at
alter table public.progress_records disable trigger progress_records_touch;
update public.progress_records set
  status = case
    when stage in ('内定', '見送り', '辞退') then null
    when next_date is not null then 'scheduled'
    when stage in ('応募済み', '書類選考') then 'awaiting_result'
    else 'unscheduled' end,
  next_at = case
    when stage not in ('内定', '見送り', '辞退') and next_date is not null
    then (next_date + time '00:00') at time zone 'Asia/Tokyo' end;
alter table public.progress_records enable trigger progress_records_touch;

do $$
declare
  v_uns int; v_sch int; v_awt int; v_term int; v_conv int; v_disc int;
begin
  select count(*) filter (where status = 'unscheduled'),
         count(*) filter (where status = 'scheduled'),
         count(*) filter (where status = 'awaiting_result'),
         count(*) filter (where status is null),
         count(*) filter (where next_date is not null and next_at is not null),
         count(*) filter (where next_date is not null and next_at is null)
    into v_uns, v_sch, v_awt, v_term, v_conv, v_disc
    from public.progress_records;
  raise notice 'progress status backfill: unscheduled=%, scheduled=%, awaiting_result=%, terminal (null)=%; next_date converted to 00:00 JST=%, discarded=%',
    v_uns, v_sch, v_awt, v_term, v_conv, v_disc;
end;
$$;

-- P3 constraints (validated against the backfilled rows)
alter table public.progress_records
  add constraint progress_records_status_check
    check (status is null or status in ('unscheduled', 'scheduled', 'awaiting_result')),
  add constraint progress_records_status_consistent check (
    case when stage in ('内定', '見送り', '辞退')
      then status is null and next_at is null
      else status is not null and (status = 'scheduled') = (next_at is not null)
    end);

-- P4 drop the old column (its column grant goes with it), then grants
alter table public.progress_records drop column next_date;
grant update (status, next_at) on public.progress_records to authenticated;

-- ===========================================================================
-- Security fixes (Step 1) — added 2026-12-11
-- ===========================================================================
-- Status: APPLIED to production in two parts (S-A, then S-B after web v10
-- was live) following the deploy sequence in README「状況（2026-12-11：
-- セキュリティ修正）」, by 2026-12-13 (PR #1 merged after the apply).
-- Policies stay at 15 (holds: 1 replaced).
--
-- What changes:
--   S1 progress_records.updated_by is server-internal. A BEFORE INSERT OR
--      UPDATE trigger sets it to auth.uid() (admin SQL without a JWT keeps
--      whatever it wrote / the old value). authenticated loses table-level
--      SELECT and gets column SELECT on every column except updated_by, so
--      no agent can group the shared board by updated_by through the API.
--      The existing policies still require updated_by = auth.uid(); WITH
--      CHECK runs after BEFORE triggers, so the trigger value satisfies it.
--      progress_records_touch (updated_at) is unchanged; the new trigger
--      only touches updated_by.
--   S2 (part S-B, after web v10 stops sending updated_by) INSERT becomes
--      column-level (seeker_id, company, role, stage, status, next_at,
--      memo) and UPDATE (updated_by) is revoked: a client that names
--      updated_by, id, created_at or updated_at gets 42501.
--   S3 holds DELETE: the seeker only a confirmed hold (解除, agent emailed);
--      the owning connected agent only its own held hold (取消). Nobody
--      deletes a declined hold through the API (the reason stays visible
--      for 7 days), and a seeker cannot bypass respond_to_hold() by
--      deleting a held hold. A user who is both seeker and agent gets the
--      union, which still excludes declined holds.
--   S4 Notification auth. The three notify triggers send the header
--      x-notify-secret, read from Supabase Vault (secret name
--      internal_notify_secret) by pilot.notify_headers(). Both Edge
--      Functions compare it in constant time with their INTERNAL_NOTIFY_SECRET
--      secret before touching Supabase and fail closed (401 wrong / missing
--      header, 500 if their own secret is unset). If the Vault secret is
--      missing the trigger still posts, without the header, and warns:
--      that keeps the OLD (pre-Step-1) functions working while the steps
--      are applied, and is rejected by the new functions.
--      The secret value never appears in this repository.
--      notify_headers() is volatile and, if Vault cannot be read, logs
--      sqlstate / sqlerrm (never the value) before falling back. Gate
--      before deploying the new functions (README step 2 -> 3):
--      select pilot.notify_headers() ? 'x-notify-secret' as has_secret;
--      must return true. The trigger functions of this section
--      (set_updated_by and the three notify triggers) run with
--      search_path = ''; every reference in them is schema-qualified
--      (pg_catalog is always searched). holds_notify_after_release keeps
--      relying on its trigger's WHEN (old.status = 'confirmed').
--   S5 Kill switches inside the claim RPCs (defence in depth against a
--      direct POST to the public function URL): claim_hold_notification
--      returns nothing unless pilot.settings.notify_holds; the response and
--      release claims return nothing unless notify_hold_responses. No
--      settings row = off. Nothing is claimed while off.
--
-- Residual (not fixed here): pg_net keeps the queued request, including
-- the x-notify-secret header, in net.http_request_queue until the worker
-- sends it (normally well under a second). That table is owned by
-- supabase_admin with ALL granted to PUBLIC, which postgres cannot revoke.
-- It is reachable only by SQL, or by the Data API if the net schema is
-- ever added to the exposed schemas; keep net unexposed.
--
-- Rollback (by hand): S1 drop trigger progress_records_set_updated_by and
-- its function, grant select on public.progress_records to authenticated;
-- S2 grant insert on public.progress_records, grant update (updated_by);
-- S3 restore "seeker or owning agent deletes holds by status" from the
-- "Hold responses (pilot)" section; S4/S5 re-run the N2/N3/N4 functions
-- and claim_hold_notification from the earlier sections, drop function
-- pilot.notify_headers(), and redeploy the previous Edge Functions.

-- ---------------------------------------------------------------- part S-A

-- S1 updated_by set by the server
create or replace function public.progress_records_set_updated_by()
returns trigger
language plpgsql
set search_path = ''          -- every reference below is schema-qualified
as $$
begin
  -- Every API caller has a JWT (anon has no grants), so this always wins
  -- for clients. Admin SQL (no JWT) keeps the value it wrote or, on
  -- UPDATE, the old one.
  if auth.uid() is not null then
    new.updated_by := auth.uid();
  end if;
  return new;
end;
$$;
revoke all on function public.progress_records_set_updated_by() from public, anon, authenticated;

drop trigger if exists progress_records_set_updated_by on public.progress_records;
create trigger progress_records_set_updated_by
  before insert or update on public.progress_records
  for each row execute function public.progress_records_set_updated_by();

revoke select on public.progress_records from authenticated;
grant select (id, seeker_id, company, role, stage, status, next_at, memo, created_at, updated_at)
  on public.progress_records to authenticated;

-- S3 holds delete by status
drop policy if exists "seeker or owning agent deletes holds by status" on public.holds;
drop policy if exists "seeker deletes confirmed, owning agent deletes held" on public.holds;
create policy "seeker deletes confirmed, owning agent deletes held"
  on public.holds for delete
  using (
    (seeker_id = auth.uid() and status = 'confirmed')
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id) and status = 'held')
  );

-- S4 request headers for the notify triggers. pilot is not API-exposed;
-- EXECUTE is revoked anyway because the result contains the secret.
create or replace function pilot.notify_headers()
returns jsonb
language plpgsql
volatile                      -- reads a mutable secret store and warns
set search_path = ''
as $$
declare
  v_secret text;
begin
  begin
    select ds.decrypted_secret into v_secret
      from vault.decrypted_secrets ds
     where ds.name = 'internal_notify_secret';
  exception when others then
    -- Logged (never the value) so that a Vault problem is visible in the
    -- Postgres logs instead of silently sending requests without the
    -- header; README step 2 -> 3 gate checks has_secret before the
    -- fail-closed functions are deployed.
    raise warning 'failed to read internal_notify_secret from vault (%): %', sqlstate, sqlerrm;
    v_secret := null;
  end;
  if v_secret is null or v_secret = '' then
    raise warning 'internal_notify_secret not found in vault; notify request sent without x-notify-secret';
    return '{"Content-Type":"application/json"}'::jsonb;
  end if;
  return jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret);
end;
$$;
revoke all on function pilot.notify_headers() from public, anon, authenticated;

create or replace function public.holds_notify_after_insert()
returns trigger language plpgsql security definer
set search_path = ''          -- every reference below is schema-qualified
as $$
begin
  begin
    if exists (select 1 from pilot.settings where notify_holds) then
      perform net.http_post(
        url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-created',
        body := jsonb_build_object('hold_id', new.id),
        headers := pilot.notify_headers(),
        timeout_milliseconds := 15000
      );
    end if;
  exception when others then
    raise warning 'hold notification not queued: %', sqlerrm;
  end;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_insert() from public, anon, authenticated;

create or replace function public.holds_notify_after_respond()
returns trigger language plpgsql security definer
set search_path = ''          -- every reference below is schema-qualified
as $$
begin
  begin
    if exists (select 1 from pilot.settings where notify_hold_responses) then
      perform net.http_post(
        url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-response',
        body := jsonb_build_object('hold_id', new.id),
        headers := pilot.notify_headers(),
        timeout_milliseconds := 15000
      );
    end if;
  exception when others then
    raise warning 'hold response notification not queued: %', sqlerrm;
  end;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_respond() from public, anon, authenticated;

create or replace function public.holds_notify_after_release()
returns trigger language plpgsql security definer
set search_path = ''          -- every reference below is schema-qualified
as $$
declare
  v_id uuid;
begin
  -- Fires only for confirmed holds: the trigger holds_notify_after_release
  -- has WHEN (old.status = 'confirmed') (section "Hold responses (pilot)";
  -- check C17 / matrix 36c verify it). A dual-role user deleting their own
  -- held hold therefore queues nothing.
  if coalesce(auth.uid() = old.seeker_id, false) then
    begin
      if exists (select 1 from pilot.settings where notify_hold_responses) then
        insert into pilot.hold_release_notifications
          (hold_id, seeker_id, agent_id, company, date, start_time, end_time, confirmed_at)
        values
          (old.id, old.seeker_id, old.agent_id, old.company, old.date,
           old.start_time, old.end_time, old.responded_at)
        on conflict (hold_id) do nothing
        returning id into v_id;
        if v_id is not null then
          perform net.http_post(
            url := 'https://efpzfgrzimgtnuubzepb.supabase.co/functions/v1/notify-hold-response',
            body := jsonb_build_object('release_id', v_id),
            headers := pilot.notify_headers(),
            timeout_milliseconds := 15000
          );
        end if;
      end if;
    exception when others then
      raise warning 'hold release notification not queued: %', sqlerrm;
    end;
  end if;
  return null;
end;
$$;
revoke all on function public.holds_notify_after_release() from public, anon, authenticated;

-- S5 kill switches inside the claims (bodies otherwise unchanged)
create or replace function public.claim_hold_notification(p_hold_id uuid)
returns table (company text, memo text, date_label text, time_label text,
               expires_label text, agent_name text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  if not exists (select 1 from pilot.settings where notify_holds) then
    return;                                  -- kill switch off (or no settings row)
  end if;
  insert into pilot.hold_notifications (hold_id)
  select h.id from public.holds h
  where h.id = p_hold_id and h.created_at > now() - interval '10 minutes'
  on conflict do nothing;
  if not found then return; end if;          -- unknown, stale, or already sent
  return query
  select h.company, h.memo,
         to_char(h.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from h.date)::int + 1] || ')',
         to_char(h.start_time, 'HH24:MI') || '–' || to_char(h.end_time, 'HH24:MI'),
         to_char(h.expires_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(a.display_name, '名前未設定のエージェント'),
         h.agent_id = h.seeker_id
  from public.holds h left join public.agents a on a.id = h.agent_id
  where h.id = p_hold_id;
end;
$$;
revoke all on function public.claim_hold_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_notification(uuid) to service_role;

create or replace function public.claim_hold_response_notification(p_hold_id uuid)
returns table (decision text, company text, memo text, date_label text,
               time_label text, decline_reason text, responded_label text,
               seeker_name text, agent_name text, agent_email text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  if not exists (select 1 from pilot.settings where notify_hold_responses) then
    return;                                  -- kill switch off (or no settings row)
  end if;
  insert into pilot.hold_response_notifications (hold_id)
  select h.id from public.holds h
  where h.id = p_hold_id
    and h.status in ('confirmed', 'declined')
    and h.responded_at > now() - interval '10 minutes'
  on conflict do nothing;
  if not found then return; end if;          -- unknown, stale, or already sent
  return query
  select h.status, h.company, h.memo,
         to_char(h.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from h.date)::int + 1] || ')',
         to_char(h.start_time, 'HH24:MI') || '–' || to_char(h.end_time, 'HH24:MI'),
         h.decline_reason,
         to_char(h.responded_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(s.display_name, '求職者'),
         coalesce(a.display_name, 'エージェント'),
         nullif(btrim(u.email), '')::text,
         h.agent_id = h.seeker_id
  from public.holds h
  join public.seekers s on s.id = h.seeker_id
  left join public.agents a on a.id = h.agent_id
  left join auth.users u on u.id = h.agent_id
  where h.id = p_hold_id;
end;
$$;
revoke all on function public.claim_hold_response_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_response_notification(uuid) to service_role;

create or replace function public.claim_hold_release_notification(p_release_id uuid)
returns table (company text, date_label text, time_label text,
               confirmed_label text, released_label text,
               seeker_name text, agent_name text, agent_email text, self_test boolean)
language plpgsql security definer set search_path = public, pilot
as $$
begin
  if not exists (select 1 from pilot.settings where notify_hold_responses) then
    return;                                  -- kill switch off (or no settings row)
  end if;
  return query
  with c as (
    update pilot.hold_release_notifications r
       set claimed_at = now()
     where r.id = p_release_id
       and r.claimed_at is null
       and r.released_at > now() - interval '10 minutes'
    returning r.*
  )
  select c.company,
         to_char(c.date, 'YYYY/MM/DD') || '(' ||
           (array['日','月','火','水','木','金','土'])[extract(dow from c.date)::int + 1] || ')',
         to_char(c.start_time, 'HH24:MI') || '–' || to_char(c.end_time, 'HH24:MI'),
         coalesce(to_char(c.confirmed_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'), '不明'),
         to_char(c.released_at at time zone 'Asia/Tokyo', 'YYYY/MM/DD HH24:MI'),
         coalesce(s.display_name, '求職者'),
         coalesce(a.display_name, 'エージェント'),
         nullif(btrim(u.email), '')::text,
         c.agent_id = c.seeker_id
  from c
  left join public.seekers s on s.id = c.seeker_id
  left join public.agents a on a.id = c.agent_id
  left join auth.users u on u.id = c.agent_id;
end;
$$;
revoke all on function public.claim_hold_release_notification(uuid) from public, anon, authenticated;
grant execute on function public.claim_hold_release_notification(uuid) to service_role;

-- ---------------------------------------------------------------- part S-B
-- Only after web v10 (app.js?v=10, no updated_by in the payload) is live:
-- v9 still sends updated_by and would get 42501 on every record save.

-- S2 the client can no longer name updated_by (or id / created_at /
-- updated_at) on insert, nor updated_by on update.
revoke insert on public.progress_records from authenticated;
grant insert (seeker_id, company, role, stage, status, next_at, memo)
  on public.progress_records to authenticated;
revoke update (updated_by) on public.progress_records from authenticated;
