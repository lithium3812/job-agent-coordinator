-- RLS / grants matrix for the pilot fix round (1 seeker x several agents).
--
-- Run against a project that has the "Pilot fix round" section of
-- ../schema.sql applied, as postgres (SQL editor or MCP execute_sql).
-- Everything happens inside one DO block that ENDS WITH AN EXCEPTION, so
-- all fixtures and changes are rolled back; the exception message carries
-- the results ("N passed, M failed" plus one line per check). Compare the
-- table and auth.users counts before and after the run.
--
-- Checks 33a-33c need the "Hold notification (pilot)" section applied too.
-- The holds inserted by checks 17 and 25 fire its AFTER INSERT trigger, but
-- pg_net only sends queued requests after COMMIT, so the rolled-back run
-- sends no HTTP request and no email.
--
-- Personas use PostgREST's method: set role authenticated (or anon) plus
-- request.jwt.claims, so auth.uid() returns the persona's id.
--   S  seeker with display_name and availability_url (pilot.settings points here)
--   S2 second seeker, no links
--   A, B connected agents (auto-linked by the trigger)
--   C  agent whose link is deleted by admin
--   D  agent created while auto_link_agents = false
--   E  agent created while pilot.settings has no row
--   N  signed-in user without any row
-- Ids are placeholders, not real users.
--
-- Access model checked (pilot, corrections C1/C2):
--   * progress_records: the seeker and every connected agent read all of
--     the seeker's records; connected agents insert/update; the seeker only
--     reads; nobody deletes or truncates.
--   * holds: detail only to the seeker and the owning agent; other agents
--     get anonymous busy blocks (date, start_time, end_time).
--   * seekers INSERT revoked; agents may update their own display_name.

do $$
declare
  s   uuid := '00000000-0000-4000-8000-0000000000a1';
  s2  uuid := '00000000-0000-4000-8000-0000000000a2';
  a   uuid := '00000000-0000-4000-8000-0000000000b1';
  b   uuid := '00000000-0000-4000-8000-0000000000b2';
  c   uuid := '00000000-0000-4000-8000-0000000000b3';
  d   uuid := '00000000-0000-4000-8000-0000000000b4';
  e   uuid := '00000000-0000-4000-8000-0000000000b5';
  nu  uuid := '00000000-0000-4000-8000-0000000000c1';
  day date := current_date + 30;
  res text[] := '{}';
  n   int;
  n2  int;
  st  text;
  msg text;
  txt text;
  rec_a uuid;
  hold_a uuid;
  hold_b uuid;
  n3  int;
begin
  -- ---------------------------------------------------------- fixtures
  insert into auth.users (id, email, aud, role) values
    (s,  'seeker-s@example.com',  'authenticated', 'authenticated'),
    (s2, 'seeker-s2@example.com', 'authenticated', 'authenticated'),
    (a,  'agent-a@example.com',   'authenticated', 'authenticated'),
    (b,  'agent-b@example.com',   'authenticated', 'authenticated'),
    (c,  'agent-c@example.com',   'authenticated', 'authenticated'),
    (d,  'agent-d@example.com',   'authenticated', 'authenticated'),
    (e,  'agent-e@example.com',   'authenticated', 'authenticated'),
    (nu, 'new-user@example.com',  'authenticated', 'authenticated');
  insert into public.seekers (id, display_name, availability_url) values
    (s,  '求職者A', 'https://example.com/availability.json'),
    (s2, '求職者B', null);
  delete from pilot.settings;
  insert into pilot.settings (seeker_id, auto_link_agents) values (s, true);

  -- 1 A joins: agents row, trigger links to S
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.agents (id, display_name) values (a, 'エージェントA');
  reset role;
  select count(*) into n from public.seeker_agents where seeker_id = s and agent_id = a;
  res := res || format('%s 01 A joins -> linked to S (links=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);

  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.agents (id, display_name) values (b, 'エージェントB');
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.agents (id, display_name) values (c, 'エージェントC');
  reset role;

  -- 2 flag off: no link
  update pilot.settings set auto_link_agents = false;
  perform set_config('request.jwt.claims', json_build_object('sub', d, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.agents (id, display_name) values (d, 'エージェントD');
  reset role;
  select count(*) into n from public.seeker_agents where agent_id = d;
  res := res || format('%s 02 flag off -> agent created, no link (links=%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  update pilot.settings set auto_link_agents = true;

  -- 3 no settings row: no link
  delete from pilot.settings;
  perform set_config('request.jwt.claims', json_build_object('sub', e, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.agents (id, display_name) values (e, 'エージェントE');
  reset role;
  select count(*) into n from public.seeker_agents where agent_id = e;
  res := res || format('%s 03 no settings row -> no link (links=%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  insert into pilot.settings (seeker_id, auto_link_agents) values (s, true);

  -- 4 A cannot create links; 5 cannot read pilot.settings
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin insert into public.seeker_agents (seeker_id, agent_id) values (s2, a); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 04 A inserts seeker_agents -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  begin perform 1 from pilot.settings; st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 05 A reads pilot.settings -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  reset role;

  -- 6 new user cannot become a seeker
  perform set_config('request.jwt.claims', json_build_object('sub', nu, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin insert into public.seekers (id) values (nu); st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  res := res || format('%s 06 new user inserts seekers -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);

  -- 7 C's link removed by admin; C renames itself; link stays removed
  delete from public.seeker_agents where agent_id = c;
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  set local role authenticated;
  update public.agents set display_name = 'エージェントC2' where id = c;
  get diagnostics n = row_count;
  reset role;
  select count(*) into n2 from public.seeker_agents where agent_id = c;
  res := res || format('%s 07 C renames (rows=%s), still unlinked (links=%s)', case when n = 1 and n2 = 0 then 'PASS' else 'FAIL' end, n, n2);

  -- 8 A inserts a record for S; 9 not for S2
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin
    insert into public.progress_records (seeker_id, company, stage, updated_by)
      values (s, '会社X', '応募済み', a) returning id into rec_a;
    st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 08 A inserts record for S -> ok (%s)', case when st = 'ok' then 'PASS' else 'FAIL' end, st);
  begin insert into public.progress_records (seeker_id, company, updated_by) values (s2, '会社Z', a); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 09 A inserts record for S2 -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  begin insert into public.progress_records (seeker_id, company, updated_by) values (s, '会社Z', b); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 09b A inserts with updated_by = B -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  reset role;

  -- 10 B reads A's record (shared); 11 B edits it
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.progress_records where id = rec_a;
  res := res || format('%s 10 B selects A''s progress record -> visible (rows=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);
  insert into public.progress_records (seeker_id, company, updated_by) values (s, '会社Y', b);
  update public.progress_records set stage = '書類選考', updated_by = b where id = rec_a;
  get diagnostics n = row_count;
  res := res || format('%s 11 B updates A''s record -> 1 row (rows=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);
  reset role;

  -- 12 A cannot move a record; 12b updated_at bumped by trigger
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin update public.progress_records set seeker_id = s2 where id = rec_a; st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 12 A updates seeker_id -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  reset role;

  -- 13 S reads all records; 14 S cannot write
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.progress_records where seeker_id = s;
  res := res || format('%s 13 S selects records -> A''s and B''s (rows=%s)', case when n = 2 then 'PASS' else 'FAIL' end, n);
  begin insert into public.progress_records (seeker_id, company, updated_by) values (s, '会社S', s); st := 'ok';
  exception when others then st := sqlstate; end;
  update public.progress_records set memo = 'x', updated_by = s where seeker_id = s;
  get diagnostics n = row_count;
  res := res || format('%s 14 S inserts -> 42501 (%s), updates -> 0 rows (%s)', case when st = '42501' and n = 0 then 'PASS' else 'FAIL' end, st, n);
  update public.agents set display_name = 'x' where id = a;
  get diagnostics n = row_count;
  res := res || format('%s 14b S renames agent A -> 0 rows (%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  reset role;

  -- 15 C (link removed) sees nothing and cannot write
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.progress_records;
  begin insert into public.progress_records (seeker_id, company, updated_by) values (s, '会社C', c); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 15 C selects -> 0 (%s), inserts -> 42501 (%s)', case when n = 0 and st = '42501' then 'PASS' else 'FAIL' end, n, st);
  reset role;

  -- 16 delete / truncate records
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin delete from public.progress_records where id = rec_a; st := 'ok';
  exception when others then st := sqlstate; end;
  begin truncate public.progress_records; msg := 'ok';
  exception when others then msg := sqlstate; end;
  res := res || format('%s 16 A deletes -> 42501 (%s), truncates -> 42501 (%s)', case when st = '42501' and msg = '42501' then 'PASS' else 'FAIL' end, st, msg);
  update public.agents set display_name = 'x' where id = b;
  get diagnostics n = row_count;
  begin update public.agents set created_at = now() where id = a; st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 16b A renames B -> 0 rows (%s); A updates created_at -> 42501 (%s)', case when n = 0 and st = '42501' then 'PASS' else 'FAIL' end, n, st);

  -- 17 A places a hold
  begin
    insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company, memo)
      values (s, a, day, '10:00', '11:00', '会社A', 'メモA') returning id into hold_a;
    st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 17 A inserts hold -> ok (%s)', case when st = 'ok' then 'PASS' else 'FAIL' end, st);
  reset role;

  -- 18 B cannot read A's hold; 19 B gets it as a busy block
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.holds where id = hold_a;
  res := res || format('%s 18 B selects A''s hold -> 0 rows (%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  select count(*) into n from public.seeker_busy_blocks(s) bb
    where bb.date = day and bb.start_time = '10:00' and bb.end_time = '11:00';
  res := res || format('%s 19 B seeker_busy_blocks(S) -> A''s block (rows=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);
  -- 24 overlap is rejected without identity; 25 adjacent is fine
  begin
    insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
      values (s, b, day, '10:30', '11:30', '会社B');
    st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  res := res || format('%s 24 B overlapping hold -> 23P01 without company (%s: %s)',
    case when st = '23P01' and msg not like '%会社%' and msg not like '%' || a::text || '%' then 'PASS' else 'FAIL' end, st, msg);
  begin
    insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
      values (s, b, day, '11:00', '12:00', '会社B') returning id into hold_b;
    st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 25 B adjacent hold -> ok (%s)', case when st = 'ok' then 'PASS' else 'FAIL' end, st);
  reset role;

  select string_agg(p.parameter_name || ':' || p.data_type, ',' order by p.ordinal_position) into txt
    from information_schema.parameters p
    join information_schema.routines r on r.specific_name = p.specific_name
   where r.routine_schema = 'public' and r.routine_name = 'seeker_busy_blocks' and p.parameter_mode = 'OUT';
  res := res || format('%s 19b busy block columns exactly date/start_time/end_time (%s)',
    case when txt = 'date:date,start_time:time without time zone,end_time:time without time zone' then 'PASS' else 'FAIL' end, txt);

  -- 20 A's busy blocks exclude its own holds
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seeker_busy_blocks(s);
  select count(*) into n2 from public.seeker_busy_blocks(s2);
  res := res || format('%s 20 A busy blocks(S) -> only B''s (rows=%s); 21b A on S2 -> 0 (%s)', case when n = 1 and n2 = 0 then 'PASS' else 'FAIL' end, n, n2);
  select count(*) into n from public.holds where seeker_id = s;
  res := res || format('%s 20b A selects holds -> own only (rows=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);
  reset role;

  -- 21 C (unlinked) gets no busy blocks
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seeker_busy_blocks(s);
  reset role;
  res := res || format('%s 21 C seeker_busy_blocks(S) -> 0 (%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);

  -- 22 anon
  perform set_config('request.jwt.claims', '', true);
  set local role anon;
  begin perform * from public.seeker_busy_blocks(s); st := 'ok';
  exception when others then st := sqlstate; end;
  begin perform 1 from public.progress_records; msg := 'ok';
  exception when others then msg := sqlstate; end;
  begin perform 1 from public.holds; txt := 'ok';
  exception when others then txt := sqlstate; end;
  reset role;
  res := res || format('%s 22 anon: busy blocks %s, progress_records %s, holds %s (all 42501)',
    case when st = '42501' and msg = '42501' and txt = '42501' then 'PASS' else 'FAIL' end, st, msg, txt);

  -- 23 S reads all holds with details
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.holds where seeker_id = s and company is not null and agent_id in (a, b);
  res := res || format('%s 23 S selects holds -> both, with company/agent_id (rows=%s)', case when n = 2 then 'PASS' else 'FAIL' end, n);
  reset role;

  -- 27 expired holds are not busy blocks (expiry moved back as postgres)
  update public.holds set expires_at = now() - interval '1 minute' where id = hold_a;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seeker_busy_blocks(s);
  reset role;
  res := res || format('%s 27 B busy blocks after A''s hold expired -> 0 (%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  update public.holds set expires_at = now() + interval '1 hour' where id = hold_a;

  -- 26 deletes: B on A's hold 0; A own 1; S on B's 1
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = hold_a;
  get diagnostics n = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = hold_a;
  get diagnostics n2 = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = hold_b;
  get diagnostics n3 = row_count;
  reset role;
  res := res || format('%s 26 deletes: B on A''s %s, A own %s, S on B''s %s (expect 0/1/1)',
    case when n = 0 and n2 = 1 and n3 = 1 then 'PASS' else 'FAIL' end, n, n2, n3);

  -- 28-30 people tables
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seekers where id = s and display_name = '求職者A' and availability_url is not null;
  select count(*) into n2 from public.seekers where id = s2;
  res := res || format('%s 28 A selects seekers -> S with name/url (%s), not S2 (%s)', case when n = 1 and n2 = 0 then 'PASS' else 'FAIL' end, n, n2);
  select count(*) into n from public.agents;
  select count(*) into n2 from public.seeker_agents;
  res := res || format('%s 29/30 A selects agents -> own only (%s); seeker_agents -> own link only (%s)', case when n = 1 and n2 = 1 then 'PASS' else 'FAIL' end, n, n2);
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.agents;
  reset role;
  res := res || format('%s 29b S selects agents -> A and B (%s)', case when n = 2 then 'PASS' else 'FAIL' end, n);

  -- 31 grants snapshot
  select string_agg(t || ':' || p, ',' order by t, p) into txt
    from unnest(array['seekers','agents','seeker_agents','progress_records','holds']) t,
         unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
   where has_table_privilege('authenticated', 'public.' || t, p);
  res := res || format('%s 31a authenticated table grants (%s)',
    case when txt = 'agents:INSERT,agents:SELECT,holds:DELETE,holds:INSERT,holds:SELECT,progress_records:INSERT,progress_records:SELECT,seeker_agents:SELECT,seekers:SELECT'
    then 'PASS' else 'FAIL' end, txt);
  select count(*) into n
    from unnest(array['seekers','agents','seeker_agents','progress_records','holds']) t,
         unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
   where has_table_privilege('anon', 'public.' || t, p);
  res := res || format('%s 31b anon table grants -> none (%s)', case when n = 0 then 'PASS' else 'FAIL' end, n);
  select string_agg(column_name, ',' order by column_name) into txt
    from information_schema.columns
   where table_schema = 'public' and table_name = 'agents'
     and has_column_privilege('authenticated', 'public.agents', column_name, 'UPDATE');
  select string_agg(column_name, ',' order by column_name) into msg
    from information_schema.columns
   where table_schema = 'public' and table_name = 'progress_records'
     and has_column_privilege('authenticated', 'public.progress_records', column_name, 'UPDATE');
  res := res || format('%s 31c column UPDATE: agents(%s) progress_records(%s)',
    case when txt = 'display_name' and msg = 'company,memo,next_date,role,stage,updated_by' then 'PASS' else 'FAIL' end, txt, msg);
  res := res || format('%s 31d EXECUTE: busy blocks anon=%s auth=%s; auto-link anon=%s auth=%s; pilot schema usage auth=%s',
    case when not has_function_privilege('anon', 'public.seeker_busy_blocks(uuid)', 'EXECUTE')
          and has_function_privilege('authenticated', 'public.seeker_busy_blocks(uuid)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.pilot_link_new_agent()', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.pilot_link_new_agent()', 'EXECUTE')
          and not has_schema_privilege('authenticated', 'pilot', 'USAGE')
         then 'PASS' else 'FAIL' end,
    has_function_privilege('anon', 'public.seeker_busy_blocks(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.seeker_busy_blocks(uuid)', 'EXECUTE'),
    has_function_privilege('anon', 'public.pilot_link_new_agent()', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.pilot_link_new_agent()', 'EXECUTE'),
    has_schema_privilege('authenticated', 'pilot', 'USAGE'));

  -- 32 policy count and trigger presence
  select count(*) into n from pg_policies where schemaname = 'public';
  select count(*) into n2 from pg_trigger where tgname = 'agents_pilot_auto_link' and tgrelid = 'public.agents'::regclass;
  res := res || format('%s 32 policies = 15 (%s); auto-link trigger present (%s)', case when n = 15 and n2 = 1 then 'PASS' else 'FAIL' end, n, n2);

  -- 33 hold notification (pilot): no API access to the notify path
  select count(*) into n from pg_trigger
   where tgrelid = 'public.holds'::regclass and not tgisinternal;
  select count(*) into n2 from pg_trigger
   where tgname = 'holds_notify_after_insert' and tgrelid = 'public.holds'::regclass;
  res := res || format('%s 33a triggers on holds = 2 (%s); notify trigger present (%s)', case when n = 2 and n2 = 1 then 'PASS' else 'FAIL' end, n, n2);
  res := res || format('%s 33b EXECUTE: claim anon=%s auth=%s service_role=%s; notify trigger fn anon=%s auth=%s',
    case when not has_function_privilege('anon', 'public.claim_hold_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.claim_hold_notification(uuid)', 'EXECUTE')
          and has_function_privilege('service_role', 'public.claim_hold_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.holds_notify_after_insert()', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.holds_notify_after_insert()', 'EXECUTE')
         then 'PASS' else 'FAIL' end,
    has_function_privilege('anon', 'public.claim_hold_notification(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.claim_hold_notification(uuid)', 'EXECUTE'),
    has_function_privilege('service_role', 'public.claim_hold_notification(uuid)', 'EXECUTE'),
    has_function_privilege('anon', 'public.holds_notify_after_insert()', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.holds_notify_after_insert()', 'EXECUTE'));
  select count(*) into n
    from unnest(array['anon','authenticated']) r,
         unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
   where has_table_privilege(r, 'pilot.hold_notifications', p);
  select count(*) into n2 from pilot.settings where notify_holds;
  res := res || format('%s 33c anon/authenticated privileges on pilot.hold_notifications -> none (%s); notify_holds on (%s)', case when n = 0 and n2 = 1 then 'PASS' else 'FAIL' end, n, n2);

  select count(*) into n from unnest(res) x where x like 'FAIL%';
  raise exception 'RLS matrix (rolled back): % passed, % failed%', cardinality(res) - n, n,
    E'\n' || array_to_string(res, E'\n');
end;
$$;
