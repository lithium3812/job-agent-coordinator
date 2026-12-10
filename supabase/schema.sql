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
-- test pending.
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
--                         placed by approved agents, active for 48 hours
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
-- (needs the GMAIL_* secrets) NOT yet run.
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
