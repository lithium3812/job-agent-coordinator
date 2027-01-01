-- DB smoke tests for the migrations (CI / local only; NEVER run against
-- production).
--
-- Run after supabase/migrations/ was applied to an empty local database:
--   psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/smoke.sql
-- Connect as the local "postgres" role. Read-only checks inside one
-- transaction that is rolled back at the end. Any failed check raises
-- 'FAIL: ...' and, with ON_ERROR_STOP, makes psql exit non-zero.
--
-- What it checks: the structure the access model rests on (tables, RLS,
-- the 15 policies, triggers, table / column grants, EXECUTE grants, pilot
-- schema closed, no data rows), and the grant setup that the 2027-01-01
-- drift-check found in production (section 9). Behaviour (who sees
-- which rows) is the job of supabase/tests/rls_multi_agent.sql (Issue
-- #15). When a migration
-- changes any of this on purpose, update the expected values here in the
-- same PR.

begin;

do $$
declare
  v_missing text;
  v_extra text;
  v_got text[];
  v_want text[];
  v_auth oid := 'authenticated'::regrole;
  v_anon oid := 'anon'::regrole;
begin
  -- 1. extension
  if not exists (select 1 from pg_extension where extname = 'pg_net') then
    raise exception 'FAIL: extension pg_net missing';
  end if;

  -- 2. tables, RLS on every public table
  select string_agg(t, ', ') into v_missing
  from unnest(array['public.seekers', 'public.agents', 'public.seeker_agents',
                    'public.progress_records', 'public.holds', 'pilot.settings',
                    'pilot.hold_notifications', 'pilot.hold_response_notifications',
                    'pilot.hold_release_notifications']) t
  where to_regclass(t) is null;
  if v_missing is not null then
    raise exception 'FAIL: tables missing: %', v_missing;
  end if;

  select string_agg(c.relname, ', ') into v_missing
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity;
  if v_missing is not null then
    raise exception 'FAIL: RLS not enabled on public tables: %', v_missing;
  end if;

  -- 3. exactly these 15 policies
  select array_agg(tablename || ': ' || policyname || ' (' || cmd || ')'
                 order by tablename || ': ' || policyname || ' (' || cmd || ')')
    into v_got
  from pg_policies where schemaname = 'public';
  v_want := array[
    'agents: agent inserts own row (INSERT)',
    'agents: agent reads own row (SELECT)',
    'agents: agent updates own row (UPDATE)',
    'holds: approved agent creates own holds (INSERT)',
    'holds: seeker deletes confirmed, owning agent deletes held (DELETE)',
    'holds: seeker or owning agent reads holds (SELECT)',
    'progress_records: connected agent inserts progress (INSERT)',
    'progress_records: connected agent updates progress (UPDATE)',
    'progress_records: seeker deletes own progress (DELETE)',
    'progress_records: seeker or approved agent reads progress (SELECT)',
    'seeker_agents: parties read their approval links (SELECT)',
    'seeker_agents: seeker creates approvals (INSERT)',
    'seeker_agents: seeker removes approvals (DELETE)',
    'seekers: seeker inserts own row (INSERT)',
    'seekers: seeker reads own row (SELECT)'];
  select array_agg(x order by x) into v_want from unnest(v_want) x;
  if v_got is distinct from v_want then
    raise exception 'FAIL: policies differ. got: %', array_to_string(v_got, '; ');
  end if;

  -- 4. triggers
  select array_agg(c.relname || '.' || t.tgname order by c.relname || '.' || t.tgname) into v_got
  from pg_trigger t join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and not t.tgisinternal;
  v_want := array[
    'agents.agents_pilot_auto_link',
    'holds.holds_before_insert',
    'holds.holds_notify_after_insert',
    'holds.holds_notify_after_release',
    'holds.holds_notify_after_respond',
    'progress_records.progress_records_set_updated_by',
    'progress_records.progress_records_touch'];
  if v_got is distinct from v_want then
    raise exception 'FAIL: triggers differ. got: %', array_to_string(v_got, '; ');
  end if;

  -- 5. anon and PUBLIC (grantee 0, inherited by every role): no table or
  --    column privilege in public / pilot, no schema pilot
  select string_agg(c.relname || ':' || a.privilege_type || ' to '
                    || case when a.grantee = 0 then 'PUBLIC' else 'anon' end, ', ') into v_extra
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a
  where n.nspname in ('public', 'pilot') and c.relkind = 'r' and a.grantee in (0, v_anon);
  if v_extra is not null then
    raise exception 'FAIL: anon / PUBLIC have table privileges: %', v_extra;
  end if;
  select string_agg(c.relname || '.' || at.attname || ':' || a.privilege_type || ' to '
                    || case when a.grantee = 0 then 'PUBLIC' else 'anon' end, ', ') into v_extra
  from pg_attribute at join pg_class c on c.oid = at.attrelid
  join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(at.attacl) a
  where n.nspname in ('public', 'pilot') and not at.attisdropped and a.grantee in (0, v_anon);
  if v_extra is not null then
    raise exception 'FAIL: anon / PUBLIC have column privileges: %', v_extra;
  end if;
  if has_schema_privilege('anon', 'pilot', 'usage')
     or has_schema_privilege('authenticated', 'pilot', 'usage') then
    raise exception 'FAIL: anon / authenticated can use schema pilot';
  end if;

  -- 6. authenticated: exactly these table-level and column-level grants
  select array_agg(c.relname || ':' || a.privilege_type order by c.relname || ':' || a.privilege_type) into v_got
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a
  where n.nspname in ('public', 'pilot') and c.relkind = 'r' and a.grantee = v_auth;
  v_want := array['agents:INSERT', 'agents:SELECT', 'holds:DELETE', 'holds:INSERT',
                  'holds:SELECT', 'seeker_agents:SELECT', 'seekers:SELECT'];
  if v_got is distinct from v_want then
    raise exception 'FAIL: authenticated table grants differ. got: %', array_to_string(v_got, ', ');
  end if;

  select array_agg(c.relname || '.' || at.attname || ':' || a.privilege_type
                 order by c.relname || '.' || at.attname || ':' || a.privilege_type) into v_got
  from pg_attribute at join pg_class c on c.oid = at.attrelid
  join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(at.attacl) a
  where n.nspname in ('public', 'pilot') and not at.attisdropped and a.grantee = v_auth;
  select array_agg(x order by x) into v_want from unnest(array[
    'agents.display_name:UPDATE',
    -- progress_records SELECT: every column but updated_by
    'progress_records.id:SELECT', 'progress_records.seeker_id:SELECT',
    'progress_records.company:SELECT', 'progress_records.role:SELECT',
    'progress_records.stage:SELECT', 'progress_records.status:SELECT',
    'progress_records.next_at:SELECT', 'progress_records.memo:SELECT',
    'progress_records.created_at:SELECT', 'progress_records.updated_at:SELECT',
    -- INSERT: no id, updated_by, created_at, updated_at
    'progress_records.seeker_id:INSERT', 'progress_records.company:INSERT',
    'progress_records.role:INSERT', 'progress_records.stage:INSERT',
    'progress_records.status:INSERT', 'progress_records.next_at:INSERT',
    'progress_records.memo:INSERT',
    -- UPDATE: the edit form's columns only
    'progress_records.company:UPDATE', 'progress_records.role:UPDATE',
    'progress_records.stage:UPDATE', 'progress_records.status:UPDATE',
    'progress_records.next_at:UPDATE', 'progress_records.memo:UPDATE']) x;
  if v_got is distinct from v_want then
    raise exception 'FAIL: authenticated column grants differ. got: %', array_to_string(v_got, ', ');
  end if;

  -- 7. EXECUTE on the functions that matter
  --    API RPCs: authenticated only.
  if not has_function_privilege('authenticated', 'public.seeker_busy_blocks(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public.respond_to_hold(uuid, text, text)', 'execute')
     or has_function_privilege('anon', 'public.seeker_busy_blocks(uuid)', 'execute')
     or has_function_privilege('anon', 'public.respond_to_hold(uuid, text, text)', 'execute') then
    raise exception 'FAIL: seeker_busy_blocks / respond_to_hold EXECUTE must be authenticated only';
  end if;
  --    Claims: service_role only.
  select string_agg(f, ', ') into v_extra
  from unnest(array['public.claim_hold_notification(uuid)',
                    'public.claim_hold_response_notification(uuid)',
                    'public.claim_hold_release_notification(uuid)']) f
  where not has_function_privilege('service_role', f, 'execute')
     or has_function_privilege('anon', f, 'execute')
     or has_function_privilege('authenticated', f, 'execute');
  if v_extra is not null then
    raise exception 'FAIL: claim EXECUTE must be service_role only: %', v_extra;
  end if;
  --    Internal trigger functions and helpers: no API role.
  select string_agg(f, ', ') into v_extra
  from unnest(array['public.holds_notify_after_insert()',
                    'public.holds_notify_after_respond()',
                    'public.holds_notify_after_release()',
                    'public.pilot_link_new_agent()',
                    'public.progress_records_set_updated_by()',
                    'pilot.notify_headers()']) f
  where has_function_privilege('anon', f, 'execute')
     or has_function_privilege('authenticated', f, 'execute');
  if v_extra is not null then
    raise exception 'FAIL: internal functions executable by anon / authenticated: %', v_extra;
  end if;

  -- 8. migrations hold no data rows (pilot.settings and links are admin data)
  if exists (select 1 from pilot.settings) or exists (select 1 from public.seekers)
     or exists (select 1 from public.agents) or exists (select 1 from public.seeker_agents) then
    raise exception 'FAIL: migrations must not insert data rows';
  end if;

  -- 9. production's grant setup (drift-check 2027-01-01)
  --    Default privileges of postgres in public: tables get only
  --    MAINTAIN / REFERENCES / TRIGGER / TRUNCATE; functions and
  --    sequences get nothing for the three API roles.
  select array_agg(d.defaclobjtype::text || ':' || a.grantee::regrole::text || ':' || a.privilege_type
                   order by d.defaclobjtype::text || ':' || a.grantee::regrole::text || ':' || a.privilege_type)
    into v_got
  from pg_default_acl d
  cross join lateral aclexplode(d.defaclacl) a
  where d.defaclrole = 'postgres'::regrole
    and d.defaclnamespace = 'public'::regnamespace
    and a.grantee in (v_anon, v_auth, 'service_role'::regrole);
  select array_agg(x order by x) into v_want from unnest(array[
    'r:anon:MAINTAIN', 'r:anon:REFERENCES', 'r:anon:TRIGGER', 'r:anon:TRUNCATE',
    'r:authenticated:MAINTAIN', 'r:authenticated:REFERENCES',
    'r:authenticated:TRIGGER', 'r:authenticated:TRUNCATE',
    'r:service_role:MAINTAIN', 'r:service_role:REFERENCES',
    'r:service_role:TRIGGER', 'r:service_role:TRUNCATE']) x;
  if v_got is distinct from v_want then
    raise exception 'FAIL: default privileges of postgres in public differ from production. got: %',
      array_to_string(v_got, ', ');
  end if;

  --    service_role on the public tables: the defaults above only.
  select string_agg(c.relname || ':' || a.privilege_type, ', ') into v_extra
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a
  where n.nspname = 'public' and c.relkind = 'r'
    and a.grantee = 'service_role'::regrole
    and a.privilege_type not in ('MAINTAIN', 'REFERENCES', 'TRIGGER', 'TRUNCATE');
  if v_extra is not null then
    raise exception 'FAIL: service_role has more than production on public tables: %', v_extra;
  end if;

  --    Direct EXECUTE grants to the API roles on public / pilot
  --    functions: exactly the explicit ones.
  select array_agg(p.oid::regprocedure::text || ':' || a.grantee::regrole::text
                   order by p.oid::regprocedure::text || ':' || a.grantee::regrole::text)
    into v_got
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join lateral aclexplode(p.proacl) a
  where n.nspname in ('public', 'pilot')
    and a.grantee in (v_anon, v_auth, 'service_role'::regrole);
  select array_agg(x order by x) into v_want from unnest(array[
    'claim_hold_notification(uuid):service_role',
    'claim_hold_release_notification(uuid):service_role',
    'claim_hold_response_notification(uuid):service_role',
    'respond_to_hold(uuid,text,text):authenticated',
    'seeker_busy_blocks(uuid):authenticated']) x;
  if v_got is distinct from v_want then
    raise exception 'FAIL: direct EXECUTE grants differ from production. got: %',
      array_to_string(v_got, ', ');
  end if;

  --    RLS in pilot: on for the two response / release logs only.
  select array_agg(c.relname order by c.relname) into v_got
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'pilot' and c.relkind = 'r' and c.relrowsecurity;
  if v_got is distinct from array['hold_release_notifications', 'hold_response_notifications']::text[] then
    raise exception 'FAIL: RLS in schema pilot differs from production. got: %',
      array_to_string(v_got, ', ');
  end if;

  raise notice 'smoke: all checks passed';
end;
$$;

rollback;
