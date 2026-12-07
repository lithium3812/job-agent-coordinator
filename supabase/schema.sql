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
-- Not changed: the default privileges owned by supabase_admin still grant
-- broad rights on FUTURE public tables (and EXECUTE on functions) to anon
-- and authenticated. Every new table must revoke explicitly, as holds and
-- the grants block below do.
--
-- Model:
--   seekers            -- job seekers (pilot: exactly one row in practice)
--   agents             -- recruitment agents
--   seeker_agents      -- approval link (permission chain):
--                         a seeker approves an agent; only approved agents
--                         may read/write that seeker's progress records.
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
