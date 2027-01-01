-- job-agent-coordinator baseline migration (2026-12-31, Step 3, Issue #16).
--
-- What this is
--   The whole production database of the availability-sharing pilot as it
--   stands at the start of the migration pipeline, written so that it can
--   be applied to an EMPTY Supabase database. It replaces the
--   hand-maintained supabase/legacy/schema.sql (kept unchanged there as
--   history). Every later schema change is a new file in
--   supabase/migrations/, never an edit to this one. (The one exception
--   was before it was recorded anywhere: on 2027-01-02 it was corrected to
--   match production after the first drift-check; see below.)
--
-- How it was built
--   From legacy/schema.sql, section by section, keeping the FINAL state
--   only: the policies that later sections replaced, the next_date column
--   and its backfill, the "exactly one seekers row" guard and the
--   one-time pilot backfills are left out, because an empty database has
--   nothing to upgrade. Production state included: everything up to and
--   including "Security fixes (Step 1)" parts S-A and S-B (applied to
--   production on 2026-12-13).
--   Not included (data, not schema): the pilot.settings row, seeker
--   display_name / availability_url values, seeker_agents links, the
--   Vault secret internal_notify_secret. Production keeps its own.
--   Not included on purpose: legacy section H ("revoke execute on
--   net.http_get / net.http_post from anon, authenticated"). On the hosted
--   project it was a verified no-op (EXECUTE comes from PUBLIC and postgres
--   holds no grant option), so leaving it out keeps the baseline equal to
--   what production really has.
--   Kept as in production: the Edge Function URLs written into the three
--   notify trigger functions (moving them to configuration is Issue #17,
--   a later migration).
--
-- How production treats it (repair marking)
--   Production already has all of this. It is NOT executed there: the
--   db-deploy workflow's repair-baseline action runs
--     supabase migration repair --status applied <this version>
--   which only writes the version into
--   supabase_migrations.schema_migrations (metadata; no DDL, no data
--   change). Until that is done, db-deploy's deploy action refuses to run
--   (baseline guard), so `supabase db push` can never execute this file
--   against production. Before repair-baseline, drift-check compares
--   production with this file (Issue #16, "本番への反映" 2).
--
-- Idempotency
--   Re-running this file is harmless (if not exists, create or replace,
--   drop ... if exists before create for policies and triggers). This is
--   a safety net, not the plan: production gets it by repair marking.
--   db-ci replays it a second time on purpose to keep this property.
--
-- Access model (see CLAUDE.md): the seeker's data is visible only to the
-- seeker and to connected agents; hold details only to the seeker and the
-- owning agent, other agents get anonymous busy blocks; deny by default.
--
-- Cross-check with production (2027-01-01, drift-check run 53083185954,
-- read-only, before repair-baseline): the schema matched except for the
-- points below, which this file was then corrected to match.
--   * Default privileges of role postgres in schema public: production
--     gives new tables only MAINTAIN, REFERENCES, TRIGGER, TRUNCATE to
--     anon / authenticated / service_role, and new functions and sequences
--     nothing (EXECUTE on functions then comes only from PUBLIC, the
--     Postgres default). A fresh local Supabase image grants ALL, so the
--     same defaults are set first, below; every object created after them
--     gets production's grants. Later migrations therefore get the same
--     grants in CI as in production.
--   * RLS is enabled on pilot.hold_response_notifications and
--     pilot.hold_release_notifications (not on pilot.settings or
--     pilot.hold_notifications); no policies, no API grants.
--   * Expected, not reproduced here: production also has Supabase's
--     platform function public.rls_auto_enable() and the event trigger
--     ensure_rls (the dashboard feature that enables RLS on new public
--     tables). Supabase manages them, so drift-check keeps showing them
--     (supabase/README.md).
-- Grants that are not explicit below: tables keep the defaults above for
-- service_role; functions are executable through PUBLIC unless revoked
-- (is_approved_agent() and touch_updated_at() are; holds_before_insert()
-- revokes PUBLIC, as in production).

-- ---------------------------------------------------------------------------
-- Default privileges (production's values; see above)
-- ---------------------------------------------------------------------------
alter default privileges for role postgres in schema public
  revoke all on tables from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke all on functions from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke all on sequences from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant maintain, references, trigger, truncate on tables
  to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Extensions
-- ---------------------------------------------------------------------------
-- pg_net (schema net) sends the hold notification requests after COMMIT.
create extension if not exists pg_net;

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------
do $$
begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid = t.typnamespace
    where n.nspname = 'public' and t.typname = 'progress_stage'
  ) then
    create type public.progress_stage as enum (
      '応募済み',
      '書類選考',
      '一次面接',
      '二次面接',
      '最終面接',
      '内定',
      '見送り',
      '辞退'
    );
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Tables (public)
-- ---------------------------------------------------------------------------
-- Identity: seekers.id and agents.id reference auth.users(id), so a row
-- exists only for users who have signed in at least once.

-- Job seekers (pilot: exactly one row in practice). availability_url is
-- PILOT ONLY (replaced by an availability edge function in the product).
create table if not exists public.seekers (
  id               uuid primary key references auth.users (id) on delete cascade,
  created_at       timestamptz not null default now(),
  display_name     text check (display_name is null or btrim(display_name) <> ''),
  availability_url text
);

-- Recruitment agents.
create table if not exists public.agents (
  id           uuid primary key references auth.users (id) on delete cascade,
  created_at   timestamptz not null default now(),
  display_name text check (display_name is null or btrim(display_name) <> '')
);

-- Connection link (historically "approval"; "approved" in names below
-- means "connected"). Pilot: created automatically for every new agent by
-- agents_pilot_auto_link.
create table if not exists public.seeker_agents (
  seeker_id   uuid not null references public.seekers (id) on delete cascade,
  agent_id    uuid not null references public.agents (id) on delete cascade,
  approved_at timestamptz not null default now(),
  primary key (seeker_id, agent_id)
);

-- One row per company the seeker is in process with. Column order follows
-- production (next_date was dropped there; status / next_at came last).
-- status: unscheduled = 日程調整中, scheduled = 予定あり, awaiting_result =
-- 結果待ち. next_at whose Asia/Tokyo time is exactly 00:00 means "date
-- known, time unknown". updated_by is server-internal (trigger below; no
-- API SELECT on it).
create table if not exists public.progress_records (
  id         uuid primary key default gen_random_uuid(),
  seeker_id  uuid not null references public.seekers (id) on delete cascade,
  company    text not null,
  role       text,
  stage      public.progress_stage not null default '応募済み',
  memo       text,
  updated_by uuid references auth.users (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  status     text,
  next_at    timestamptz,
  constraint progress_records_status_check
    check (status is null or status in ('unscheduled', 'scheduled', 'awaiting_result')),
  constraint progress_records_status_consistent check (
    case when stage in ('内定', '見送り', '辞退')
      then status is null and next_at is null
      else status is not null and (status = 'scheduled') = (next_at is not null)
    end)
);

create index if not exists progress_records_seeker_idx
  on public.progress_records (seeker_id, updated_at desc);

-- Tentative holds (仮押さえ) on the seeker's free slots. date / start_time /
-- end_time are Asia/Tokyo wall-clock values (same as availability.json).
-- Active while status = 'confirmed' or (status = 'held' and expires_at >
-- now()); expires_at is created_at + 48 hours (set by the trigger).
create table if not exists public.holds (
  id             uuid primary key default gen_random_uuid(),
  seeker_id      uuid not null references public.seekers (id) on delete cascade,
  agent_id       uuid not null references public.agents (id) on delete cascade,
  date           date not null,
  start_time     time not null,
  end_time       time not null,
  company        text not null check (btrim(company) <> ''),
  memo           text,
  created_at     timestamptz not null default now(),
  expires_at     timestamptz not null default now() + interval '48 hours',
  status         text not null default 'held',
  responded_at   timestamptz,
  decline_reason text,
  constraint holds_time_order check (end_time > start_time),
  constraint holds_status_check check (status in ('held', 'confirmed', 'declined')),
  constraint holds_decline_reason_len
    check (decline_reason is null or char_length(decline_reason) <= 200),
  constraint holds_response_consistent check (
    (status = 'held') = (responded_at is null)
    and (decline_reason is null or status = 'declined'))
);

create index if not exists holds_seeker_date_idx
  on public.holds (seeker_id, date, start_time);

-- ---------------------------------------------------------------------------
-- Pilot schema (not API-exposed, no grants)
-- ---------------------------------------------------------------------------
-- Product-phase removal: see legacy/schema.sql ("Pilot fix round",
-- "Hold notification (pilot)", "Hold responses (pilot)").
create schema if not exists pilot;
revoke all on schema pilot from public, anon, authenticated;

-- Single settings row (inserted by admin SQL, never by a migration).
-- Kill switches: auto_link_agents, notify_holds, notify_hold_responses.
create table if not exists pilot.settings (
  only_row              boolean primary key default true check (only_row),
  seeker_id             uuid not null references public.seekers (id) on delete cascade,
  auto_link_agents      boolean not null default true,
  notify_holds          boolean not null default true,
  notify_hold_responses boolean not null default true
);

-- Dedupe / audit log of hold-created mails.
create table if not exists pilot.hold_notifications (
  hold_id    uuid primary key references public.holds (id) on delete cascade,
  claimed_at timestamptz not null default now()
);

-- Dedupe log of confirm / decline mails.
create table if not exists pilot.hold_response_notifications (
  hold_id    uuid primary key references public.holds (id) on delete cascade,
  claimed_at timestamptz not null default now()
);

-- Snapshot of a released confirmed hold (the holds row is deleted).
-- No FK to holds on purpose.
create table if not exists pilot.hold_release_notifications (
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

revoke all on pilot.settings, pilot.hold_notifications,
  pilot.hold_response_notifications, pilot.hold_release_notifications
  from public, anon, authenticated;

-- As in production (no policies: only the owner and security-definer
-- functions reach these rows).
alter table pilot.hold_response_notifications enable row level security;
alter table pilot.hold_release_notifications  enable row level security;

-- ---------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------
-- Helper: is the current user a connected ("approved") agent of the seeker?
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

-- updated_at maintenance.
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

-- updated_by is set by the server (admin SQL without a JWT keeps its value).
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

-- BEFORE INSERT on holds: server-side timestamps, status starts as held,
-- and the status-aware no-overlap rule (only checked for connected agents,
-- serialised by a per-seeker advisory lock).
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
revoke all on function public.holds_before_insert() from public;

-- Anonymous busy blocks for connected agents (no id, company, memo,
-- agent_id, created_at, expires_at; the caller's own holds excluded).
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

-- The seeker answers a hold (confirmed / declined, optional reason).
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

-- Pilot auto-connection of new agents (kill switch:
-- pilot.settings.auto_link_agents). No settings row or flag off: the agent
-- row is created without a link. (The body has no comments, as in
-- production.)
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
  return new;
end;
$$;
revoke all on function public.pilot_link_new_agent() from public, anon, authenticated;

-- Request headers for the notify triggers (x-notify-secret from Vault).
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

-- Notify triggers: enqueue an async POST (pg_net) with ids only. Bodies
-- swallow every error, so they cannot abort the statement.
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

-- Claims called by the Edge Functions with the service role only.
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

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------
drop trigger if exists progress_records_touch on public.progress_records;
create trigger progress_records_touch
  before update on public.progress_records
  for each row execute function public.touch_updated_at();

drop trigger if exists progress_records_set_updated_by on public.progress_records;
create trigger progress_records_set_updated_by
  before insert or update on public.progress_records
  for each row execute function public.progress_records_set_updated_by();

drop trigger if exists holds_before_insert on public.holds;
create trigger holds_before_insert
  before insert on public.holds
  for each row execute function public.holds_before_insert();

drop trigger if exists holds_notify_after_insert on public.holds;
create trigger holds_notify_after_insert
  after insert on public.holds
  for each row execute function public.holds_notify_after_insert();

drop trigger if exists holds_notify_after_respond on public.holds;
create trigger holds_notify_after_respond
  after update of status on public.holds
  for each row
  when (old.status = 'held' and new.status in ('confirmed', 'declined'))
  execute function public.holds_notify_after_respond();

drop trigger if exists holds_notify_after_release on public.holds;
create trigger holds_notify_after_release
  after delete on public.holds
  for each row
  when (old.status = 'confirmed')
  execute function public.holds_notify_after_release();

drop trigger if exists agents_pilot_auto_link on public.agents;
create trigger agents_pilot_auto_link
  after insert on public.agents
  for each row execute function public.pilot_link_new_agent();

-- ---------------------------------------------------------------------------
-- Row Level Security (15 policies)
-- ---------------------------------------------------------------------------
alter table public.seekers          enable row level security;
alter table public.agents           enable row level security;
alter table public.seeker_agents    enable row level security;
alter table public.progress_records enable row level security;
alter table public.holds            enable row level security;

-- seekers: own row, or a seeker the caller is connected to.
drop policy if exists "seeker reads own row" on public.seekers;
create policy "seeker reads own row"
  on public.seekers for select
  using (id = auth.uid() or public.is_approved_agent(id));

-- Dormant: authenticated has no INSERT on seekers (no self sign-up as
-- seeker in the pilot).
drop policy if exists "seeker inserts own row" on public.seekers;
create policy "seeker inserts own row"
  on public.seekers for insert
  with check (id = auth.uid());

-- agents: own row, or agents linked to the calling seeker.
drop policy if exists "agent reads own row" on public.agents;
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

drop policy if exists "agent inserts own row" on public.agents;
create policy "agent inserts own row"
  on public.agents for insert
  with check (id = auth.uid());

drop policy if exists "agent updates own row" on public.agents;
create policy "agent updates own row"
  on public.agents for update
  using (id = auth.uid())
  with check (id = auth.uid());

-- seeker_agents: both parties read their links. The insert / delete
-- policies are dormant (no grant; links are made by admin SQL or the
-- pilot trigger).
drop policy if exists "parties read their approval links" on public.seeker_agents;
create policy "parties read their approval links"
  on public.seeker_agents for select
  using (seeker_id = auth.uid() or agent_id = auth.uid());

drop policy if exists "seeker creates approvals" on public.seeker_agents;
create policy "seeker creates approvals"
  on public.seeker_agents for insert
  with check (seeker_id = auth.uid());

drop policy if exists "seeker removes approvals" on public.seeker_agents;
create policy "seeker removes approvals"
  on public.seeker_agents for delete
  using (seeker_id = auth.uid());

-- progress_records: the seeker and every connected agent read; connected
-- agents write; the delete policy is dormant (no grant).
drop policy if exists "seeker or approved agent reads progress" on public.progress_records;
create policy "seeker or approved agent reads progress"
  on public.progress_records for select
  using (seeker_id = auth.uid() or public.is_approved_agent(seeker_id));

drop policy if exists "connected agent inserts progress" on public.progress_records;
create policy "connected agent inserts progress"
  on public.progress_records for insert
  with check (public.is_approved_agent(seeker_id) and updated_by = auth.uid());

drop policy if exists "connected agent updates progress" on public.progress_records;
create policy "connected agent updates progress"
  on public.progress_records for update
  using (public.is_approved_agent(seeker_id))
  with check (public.is_approved_agent(seeker_id) and updated_by = auth.uid());

drop policy if exists "seeker deletes own progress" on public.progress_records;
create policy "seeker deletes own progress"
  on public.progress_records for delete
  using (seeker_id = auth.uid());

-- holds: detail only for the seeker and the owning connected agent.
drop policy if exists "seeker or owning agent reads holds" on public.holds;
create policy "seeker or owning agent reads holds"
  on public.holds for select
  using (
    seeker_id = auth.uid()
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id))
  );

drop policy if exists "approved agent creates own holds" on public.holds;
create policy "approved agent creates own holds"
  on public.holds for insert
  with check (public.is_approved_agent(seeker_id) and agent_id = auth.uid());

-- The seeker deletes only a confirmed hold (解除); the owning connected
-- agent only its own held hold (取消). Nobody deletes a declined hold.
drop policy if exists "seeker deletes confirmed, owning agent deletes held" on public.holds;
create policy "seeker deletes confirmed, owning agent deletes held"
  on public.holds for delete
  using (
    (seeker_id = auth.uid() and status = 'confirmed')
    or (agent_id = auth.uid() and public.is_approved_agent(seeker_id) and status = 'held')
  );

-- ---------------------------------------------------------------------------
-- Data API grants (minimal set; RLS above still decides the rows)
-- ---------------------------------------------------------------------------
-- The default privileges above still hand TRUNCATE (which bypasses RLS),
-- REFERENCES, TRIGGER and MAINTAIN to anon and authenticated, so
-- everything is revoked first. anon ends with no grants at all.
revoke all on public.seekers, public.agents, public.seeker_agents,
  public.progress_records, public.holds
  from anon, authenticated;

grant select on public.seekers to authenticated;

grant select, insert on public.agents to authenticated;
grant update (display_name) on public.agents to authenticated;

grant select on public.seeker_agents to authenticated;

-- progress_records: every column but updated_by is readable; the client
-- cannot name updated_by, id, created_at or updated_at when writing.
grant select (id, seeker_id, company, role, stage, status, next_at, memo, created_at, updated_at)
  on public.progress_records to authenticated;
grant insert (seeker_id, company, role, stage, status, next_at, memo)
  on public.progress_records to authenticated;
grant update (company, role, stage, memo, status, next_at)
  on public.progress_records to authenticated;

grant select, insert, delete on public.holds to authenticated;
