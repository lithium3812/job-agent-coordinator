-- job-agent-coordinator: progress board schema
--
-- Status: APPLIED on 2026-12-07 to the Supabase project
-- "job-agent-coordinator" (ref efpzfgrzimgtnuubzepb, region ap-northeast-1
-- Tokyo), together with the Data API grants at the bottom of this file.
-- Verified after application: all tables present, RLS enabled, 11 policies.
--
-- Model:
--   seekers            -- job seekers (pilot: exactly one row in practice)
--   agents             -- recruitment agents
--   seeker_agents      -- approval link (permission chain):
--                         a seeker approves an agent; only approved agents
--                         may read/write that seeker's progress records.
--   progress_records   -- one row per company the seeker is in process with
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
-- Data API grants (applied 2026-12-07)
-- The project was created with "Grant API access to new tables
-- automatically" OFF, so authenticated access is granted explicitly here.
-- Row Level Security above still decides which rows each user can touch;
-- the anon role receives no grants.
-- ---------------------------------------------------------------------------
grant select, insert, update, delete on public.seekers to authenticated;
grant select, insert, update, delete on public.agents to authenticated;
grant select, insert, update, delete on public.seeker_agents to authenticated;
grant select, insert, update, delete on public.progress_records to authenticated;
