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
-- Checks 34a-34n need the "Hold responses (pilot)" section applied too
-- (33a then expects 4 triggers on holds). The responses in 34a/34f/34j fire
-- the AFTER UPDATE notify trigger and the seeker's release in 34j the AFTER
-- DELETE one; as above, pg_net sends only after COMMIT, so nothing is sent.
-- Checks 35a-35i need the "Progress status (pilot)" section applied too
-- (status / next_at, consistency CHECKs, next_date dropped; 31c then
-- expects next_at and status instead of next_date). The record fixtures of
-- checks 08-15 carry status = 'awaiting_result' so that a CHECK failure
-- (23514) cannot mask the RLS result those checks expect.
-- Checks 36a-36e, and the changed expectations in 09b, 26, 31a, 31c and 34j,
-- need the "Security fixes (Step 1)" section applied in full (parts S-A
-- and S-B). Between S-A and S-B, 09b, 31a, 31c, 36b and 36c fail by design
-- (INSERT is still table-level and UPDATE (updated_by) still granted).
-- The record fixtures no longer name updated_by (the trigger sets it).
-- 36d/36e flip pilot.settings inside the rolled-back block; the switches
-- are back to their previous values after the run.
-- pilot.settings precondition: none on the live switch values. The
-- fixtures delete pilot.settings and insert a fresh row for S (check 03
-- does the same again), so notify_holds / notify_hold_responses take their
-- column defaults (true). 33c, 34n and the "on" halves of 36d/36e assume
-- those defaults; if the defaults are ever changed to false, insert the
-- fixture row with both switches set to true explicitly. The live row
-- (including switches turned off on purpose) is restored by the rollback.
-- Expected total: 71 checks.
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
  n4  int;
  day2 date := current_date + 31;
  r_a uuid;  -- A 10:00-11:00 (confirmed in 34a)
  r_b uuid;  -- B 11:00-12:00 (declined with a reason in 34f)
  r_c uuid;  -- A 13:00-14:00 (expired in 34e)
  r_d uuid;  -- A 15:00-16:00 (declined without a reason in 34f)
  r_e uuid;  -- B 16:00-17:00 (confirmed, then deleted by admin in 34j)
  st2 text;
  msg2 text;
  rec_p uuid;      -- A's 二次面接 / scheduled record (35a, 35g)
  ts timestamptz;  -- day 14:00 Asia/Tokyo
  st3 text;
  r_k uuid;    -- A 18:00-19:00 on day2 (kill switch, 36d)
  rel_a uuid;  -- r_a's release snapshot (34j; kill switch, 36e)
  rows_on  int;  -- 36e response claim with the switch on
  rows_on2 int;  -- 36e release claim with the switch on
  n5  int;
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
    insert into public.progress_records (seeker_id, company, stage, status)
      values (s, '会社X', '応募済み', 'awaiting_result') returning id into rec_a;
    st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 08 A inserts record for S -> ok (%s)', case when st = 'ok' then 'PASS' else 'FAIL' end, st);
  begin insert into public.progress_records (seeker_id, company, status) values (s2, '会社Z', 'awaiting_result'); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 09 A inserts record for S2 -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  begin insert into public.progress_records (seeker_id, company, status, updated_by) values (s, '会社Z', 'awaiting_result', b); st := 'ok';
  exception when others then st := sqlstate; end;
  res := res || format('%s 09b A inserts naming updated_by (= B) -> 42501, no INSERT privilege on the column (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);
  reset role;

  -- 10 B reads A's record (shared); 11 B edits it
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.progress_records where id = rec_a;
  res := res || format('%s 10 B selects A''s progress record -> visible (rows=%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);
  insert into public.progress_records (seeker_id, company, status) values (s, '会社Y', 'awaiting_result');
  update public.progress_records set stage = '書類選考' where id = rec_a;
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
  begin insert into public.progress_records (seeker_id, company, status) values (s, '会社S', 'awaiting_result'); st := 'ok';
  exception when others then st := sqlstate; end;
  update public.progress_records set memo = 'x' where seeker_id = s;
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
  begin insert into public.progress_records (seeker_id, company, status) values (s, '会社C', 'awaiting_result'); st := 'ok';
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

  -- 26 deletes of held holds: B on A's 0; A own 1; S on B's 0 (Step 1:
  -- the seeker answers a held hold with respond_to_hold, never deletes it);
  -- B own 1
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
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = hold_b;
  get diagnostics n4 = row_count;
  reset role;
  res := res || format('%s 26 deletes (held): B on A''s %s, A own %s, S on B''s %s, B own %s (expect 0/1/0/1)',
    case when n = 0 and n2 = 1 and n3 = 0 and n4 = 1 then 'PASS' else 'FAIL' end, n, n2, n3, n4);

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
    case when txt = 'agents:INSERT,agents:SELECT,holds:DELETE,holds:INSERT,holds:SELECT,seeker_agents:SELECT,seekers:SELECT'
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
    case when txt = 'display_name' and msg = 'company,memo,next_at,role,stage,status' then 'PASS' else 'FAIL' end, txt, msg);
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
  select count(*) into n3 from pg_trigger
   where tgname in ('holds_notify_after_respond', 'holds_notify_after_release') and tgrelid = 'public.holds'::regclass;
  res := res || format('%s 33a triggers on holds = 4 (%s); notify trigger present (%s); respond + release triggers present (%s)', case when n = 4 and n2 = 1 and n3 = 2 then 'PASS' else 'FAIL' end, n, n2, n3);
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

  -- 34 hold responses (pilot). Fresh fixtures on day2.
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, a, day2, '10:00', '11:00', '会社A') returning id into r_a;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, a, day2, '13:00', '14:00', '会社A') returning id into r_c;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, a, day2, '15:00', '16:00', '会社A') returning id into r_d;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, b, day2, '11:00', '12:00', '会社B') returning id into r_b;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, b, day2, '16:00', '17:00', '会社B') returning id into r_e;
  reset role;

  -- 34a S confirms r_a
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_a, 'confirmed', 'ignored'); st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  select count(*) into n from public.holds
   where id = r_a and status = 'confirmed' and responded_at is not null and decline_reason is null;
  res := res || format('%s 34a S confirms r_a -> ok (%s), confirmed / responded_at set / reason null (%s)', case when st = 'ok' and n = 1 then 'PASS' else 'FAIL' end, st, n);

  -- 34b exactly once
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_a, 'confirmed'); st := 'ok';
  exception when others then st := sqlstate; end;
  begin perform public.respond_to_hold(r_a, 'declined', 'x'); msg := 'ok';
  exception when others then msg := sqlstate; end;
  reset role;
  res := res || format('%s 34b S responds to r_a again: confirm %s, decline %s (both P0002)', case when st = 'P0002' and msg = 'P0002' then 'PASS' else 'FAIL' end, st, msg);

  -- 34c owning agent cannot respond; 34d other agent gets the same error
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_c, 'confirmed'); st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  reset role;
  res := res || format('%s 34c A (owner) responds to r_c -> P0002 (%s)', case when st = 'P0002' then 'PASS' else 'FAIL' end, st);
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_c, 'declined', 'x'); st2 := 'ok'; msg2 := '';
  exception when others then st2 := sqlstate; msg2 := sqlerrm; end;
  reset role;
  res := res || format('%s 34d B responds to A''s r_c -> P0002, same text as 34c (%s: %s)', case when st2 = 'P0002' and msg2 = msg then 'PASS' else 'FAIL' end, st2, msg2);

  -- 34e expired hold cannot be answered
  update public.holds set expires_at = now() - interval '1 minute' where id = r_c;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_c, 'confirmed'); st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  select count(*) into n from public.holds where id = r_c and status = 'held';
  res := res || format('%s 34e S confirms expired r_c -> P0002 (%s), still held (%s)', case when st = 'P0002' and n = 1 then 'PASS' else 'FAIL' end, st, n);

  -- 34f decline input rules: invalid decision 22023; 201 chars 22001;
  -- 'a<LF>b' stored as 'a b'; empty reason allowed (stored null)
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform public.respond_to_hold(r_b, 'maybe'); st := 'ok';
  exception when others then st := sqlstate; end;
  begin perform public.respond_to_hold(r_b, 'declined', repeat('あ', 201)); msg := 'ok';
  exception when others then msg := sqlstate; end;
  begin perform public.respond_to_hold(r_b, 'declined', E'  a\nb  '); txt := 'ok';
  exception when others then txt := sqlstate; end;
  begin perform public.respond_to_hold(r_d, 'declined', '   '); st2 := 'ok';
  exception when others then st2 := sqlstate; end;
  reset role;
  select count(*) into n from public.holds where id = r_b and status = 'declined' and decline_reason = 'a b';
  select count(*) into n2 from public.holds where id = r_d and status = 'declined' and decline_reason is null;
  res := res || format('%s 34f decision maybe %s (22023); 201 chars %s (22001); a\nb %s stored ''a b'' (%s); blank reason %s stored null (%s)',
    case when st = '22023' and msg = '22001' and txt = 'ok' and n = 1 and st2 = 'ok' and n2 = 1 then 'PASS' else 'FAIL' end, st, msg, txt, n, st2, n2);

  -- 34g a confirmed hold keeps blocking after its expires_at
  update public.holds set expires_at = now() - interval '1 minute' where id = r_a;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seeker_busy_blocks(s) bb
   where bb.date = day2 and bb.start_time = '10:00' and bb.end_time = '11:00';
  begin
    insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
      values (s, b, day2, '10:30', '11:30', '会社B');
    st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  res := res || format('%s 34g confirmed r_a past expires_at: B busy block (%s), B overlapping insert %s (23P01)', case when n = 1 and st = '23P01' then 'PASS' else 'FAIL' end, n, st);

  -- 34h a declined hold frees the slot at once
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.seeker_busy_blocks(s) bb
   where bb.date = day2 and bb.start_time = '11:00';
  begin
    insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
      values (s, a, day2, '11:00', '12:00', '会社A');
    st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  res := res || format('%s 34h declined r_b: not in A''s busy blocks (%s); A inserts 11:00-12:00 %s (ok)', case when n = 0 and st = 'ok' then 'PASS' else 'FAIL' end, n, st);

  -- 34i decline reason visible to the owning agent only
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.holds where id = r_b;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n2 from public.holds where id = r_b and decline_reason = 'a b';
  reset role;
  res := res || format('%s 34i A selects B''s declined r_b -> 0 (%s); B sees own reason (%s)', case when n = 0 and n2 = 1 then 'PASS' else 'FAIL' end, n, n2);

  -- 34j deletes by status, and the release snapshot: A on own confirmed 0;
  -- S on declined 0; B on own declined 0 (Step 1: declined holds are kept,
  -- nobody deletes them through the API); S on confirmed 1 (+1 snapshot
  -- for agent A); admin delete of a confirmed hold -> no snapshot
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = r_a;
  get diagnostics n = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = r_b;
  get diagnostics n2 = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = r_b;
  get diagnostics n3 = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.holds where id = r_a;
  get diagnostics n4 = row_count;
  perform public.respond_to_hold(r_e, 'confirmed');
  reset role;
  perform set_config('request.jwt.claims', '', true);
  delete from public.holds where id = r_e;
  select count(*) into st2 from pilot.hold_release_notifications
   where hold_id = r_a and agent_id = a and seeker_id = s and company = '会社A'
     and date = day2 and start_time = '10:00' and confirmed_at is not null and claimed_at is null;
  select count(*) into msg2 from pilot.hold_release_notifications where hold_id in (r_b, r_e);
  res := res || format('%s 34j deletes: A own confirmed %s, S declined %s, B own declined %s, S confirmed %s (expect 0/0/0/1); release snapshot %s (1); none for declined/admin %s (0)',
    case when n = 0 and n2 = 0 and n3 = 0 and n4 = 1 and st2 = '1' and msg2 = '0' then 'PASS' else 'FAIL' end, n, n2, n3, n4, st2, msg2);

  -- 34k no direct UPDATE on holds
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin update public.holds set status = 'confirmed' where id = r_d; st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin update public.holds set status = 'confirmed' where id = r_d; msg := 'ok';
  exception when others then msg := sqlstate; end;
  reset role;
  res := res || format('%s 34k direct UPDATE status: S %s, A %s (both 42501)', case when st = '42501' and msg = '42501' then 'PASS' else 'FAIL' end, st, msg);

  -- 34l inserts always start as held
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company, status, responded_at, decline_reason)
    values (s, a, day2, '18:00', '19:00', '会社A', 'confirmed', now(), null) returning id into hold_a;
  reset role;
  select count(*) into n from public.holds where id = hold_a and status = 'held' and responded_at is null;
  res := res || format('%s 34l A inserts status=confirmed -> stored held, responded_at null (%s)', case when n = 1 then 'PASS' else 'FAIL' end, n);

  -- 34m anon cannot call respond_to_hold
  perform set_config('request.jwt.claims', '', true);
  set local role anon;
  begin perform public.respond_to_hold(hold_a, 'confirmed'); st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  res := res || format('%s 34m anon respond_to_hold -> 42501 (%s)', case when st = '42501' then 'PASS' else 'FAIL' end, st);

  -- 34n catalog
  select count(*) into n
    from unnest(array['anon','authenticated']) r,
         unnest(array['pilot.hold_response_notifications','pilot.hold_release_notifications']) t,
         unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
   where has_table_privilege(r, t, p);
  select count(*) into n2 from pilot.settings where notify_hold_responses;
  res := res || format('%s 34n EXECUTE respond auth=%s anon=%s; claim response svc=%s auth=%s anon=%s; claim release svc=%s auth=%s anon=%s; trigger fns anon/auth=%s; pilot table privileges %s (0); notify_hold_responses on (%s)',
    case when has_function_privilege('authenticated', 'public.respond_to_hold(uuid,text,text)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.respond_to_hold(uuid,text,text)', 'EXECUTE')
          and has_function_privilege('service_role', 'public.claim_hold_response_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.claim_hold_response_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.claim_hold_response_notification(uuid)', 'EXECUTE')
          and has_function_privilege('service_role', 'public.claim_hold_release_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.claim_hold_release_notification(uuid)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.claim_hold_release_notification(uuid)', 'EXECUTE')
          and not (has_function_privilege('anon', 'public.holds_notify_after_respond()', 'EXECUTE')
                or has_function_privilege('authenticated', 'public.holds_notify_after_respond()', 'EXECUTE')
                or has_function_privilege('anon', 'public.holds_notify_after_release()', 'EXECUTE')
                or has_function_privilege('authenticated', 'public.holds_notify_after_release()', 'EXECUTE'))
          and n = 0 and n2 = 1
         then 'PASS' else 'FAIL' end,
    has_function_privilege('authenticated', 'public.respond_to_hold(uuid,text,text)', 'EXECUTE'),
    has_function_privilege('anon', 'public.respond_to_hold(uuid,text,text)', 'EXECUTE'),
    has_function_privilege('service_role', 'public.claim_hold_response_notification(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.claim_hold_response_notification(uuid)', 'EXECUTE'),
    has_function_privilege('anon', 'public.claim_hold_response_notification(uuid)', 'EXECUTE'),
    has_function_privilege('service_role', 'public.claim_hold_release_notification(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.claim_hold_release_notification(uuid)', 'EXECUTE'),
    has_function_privilege('anon', 'public.claim_hold_release_notification(uuid)', 'EXECUTE'),
    has_function_privilege('anon', 'public.holds_notify_after_respond()', 'EXECUTE')
      or has_function_privilege('authenticated', 'public.holds_notify_after_respond()', 'EXECUTE')
      or has_function_privilege('anon', 'public.holds_notify_after_release()', 'EXECUTE')
      or has_function_privilege('authenticated', 'public.holds_notify_after_release()', 'EXECUTE'),
    n, n2);

  -- 35 progress status (pilot). ts = day 14:00 JST.
  ts := (day + time '14:00') at time zone 'Asia/Tokyo';
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  -- 35a scheduled with a datetime: stored and read back unchanged
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社P', '二次面接', 'scheduled', ts) returning id into rec_p;
    st := 'ok';
  exception when others then st := sqlstate; end;
  select count(*) into n from public.progress_records
   where id = rec_p and status = 'scheduled' and next_at = ts
     and to_char(next_at at time zone 'Asia/Tokyo', 'HH24:MI') = '14:00';
  res := res || format('%s 35a A inserts 二次面接 / scheduled / day 14:00 JST -> ok (%s), reads back unchanged (%s)',
    case when st = 'ok' and n = 1 then 'PASS' else 'FAIL' end, st, n);
  -- 35b scheduled without next_at
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社Q', '二次面接', 'scheduled', null);
    st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  res := res || format('%s 35b A inserts scheduled without next_at -> 23514 consistent (%s: %s)',
    case when st = '23514' and msg like '%progress_records_status_consistent%' then 'PASS' else 'FAIL' end, st, msg);
  -- 35c next_at with a non-scheduled status
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社Q', '一次面接', 'unscheduled', ts);
    st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社Q', '一次面接', 'awaiting_result', ts);
    st2 := 'ok'; msg2 := '';
  exception when others then st2 := sqlstate; msg2 := sqlerrm; end;
  res := res || format('%s 35c A inserts unscheduled + next_at %s, awaiting_result + next_at %s (both 23514 consistent)',
    case when st = '23514' and msg like '%progress_records_status_consistent%'
          and st2 = '23514' and msg2 like '%progress_records_status_consistent%' then 'PASS' else 'FAIL' end, st, st2);
  -- 35d non-terminal stage without a status
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社Q', '一次面接', null, null);
    st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  res := res || format('%s 35d A inserts 一次面接 with status null -> 23514 consistent (%s)',
    case when st = '23514' and msg like '%progress_records_status_consistent%' then 'PASS' else 'FAIL' end, st);
  -- 35e unknown status code
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社Q', '応募済み', 'done', null);
    st := 'ok'; msg := '';
  exception when others then st := sqlstate; msg := sqlerrm; end;
  res := res || format('%s 35e A inserts status = done -> 23514 status_check (%s: %s)',
    case when st = '23514' and msg like '%progress_records_status_check%' then 'PASS' else 'FAIL' end, st, msg);
  -- 35f terminal stage: status and next_at must both be null
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社R', '内定', 'awaiting_result', null);
    st := 'ok';
  exception when others then st := sqlstate; end;
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社R', '内定', null, ts);
    st2 := 'ok';
  exception when others then st2 := sqlstate; end;
  begin
    insert into public.progress_records (seeker_id, company, stage, status, next_at)
      values (s, '会社R', '内定', null, null);
    st3 := 'ok';
  exception when others then st3 := sqlstate; end;
  res := res || format('%s 35f A inserts 内定 with status %s, with next_at %s (23514, 23514), both null %s (ok)',
    case when st = '23514' and st2 = '23514' and st3 = 'ok' then 'PASS' else 'FAIL' end, st, st2, st3);
  -- 35g updates: terminal keeping the status fails; terminal with nulls ok
  begin
    update public.progress_records set stage = '内定' where id = rec_p;
    st := 'ok';
  exception when others then st := sqlstate; end;
  update public.progress_records set stage = '内定', status = null, next_at = null where id = rec_p;
  get diagnostics n = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  update public.progress_records set status = 'scheduled', next_at = ts where id = rec_a;
  get diagnostics n2 = row_count;
  reset role;
  res := res || format('%s 35g A sets 内定 keeping status %s (23514); 内定 + nulls %s (1 row); B sets scheduled on rec_a %s (1 row)',
    case when st = '23514' and n = 1 and n2 = 1 then 'PASS' else 'FAIL' end, st, n, n2);
  -- 35h visibility follows progress_records: B and S read, C not, S cannot write
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.progress_records where id = rec_a and status = 'scheduled' and next_at = ts;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n2 from public.progress_records where id = rec_a and status = 'scheduled' and next_at = ts;
  update public.progress_records set status = 'unscheduled', next_at = null where id = rec_a;
  get diagnostics n4 = row_count;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into n3 from public.progress_records where id = rec_a;
  reset role;
  res := res || format('%s 35h status/next_at of rec_a: B %s, S %s (1/1); C %s (0); S updates status %s rows (0)',
    case when n = 1 and n2 = 1 and n3 = 0 and n4 = 0 then 'PASS' else 'FAIL' end, n, n2, n3, n4);
  -- 35i catalog
  select count(*) into n from information_schema.columns
   where table_schema = 'public' and table_name = 'progress_records' and column_name = 'next_date';
  select string_agg(column_name || ':' || data_type, ',' order by column_name) into txt
    from information_schema.columns
   where table_schema = 'public' and table_name = 'progress_records' and column_name in ('status', 'next_at');
  select count(*) into n2 from pg_constraint
   where conrelid = 'public.progress_records'::regclass and contype = 'c'
     and conname in ('progress_records_status_check', 'progress_records_status_consistent');
  select count(*) into n3 from pg_policies where schemaname = 'public';
  res := res || format('%s 35i next_date columns %s (0); %s; status constraints %s (2); policies %s (15)',
    case when n = 0 and txt = 'next_at:timestamp with time zone,status:text' and n2 = 2 and n3 = 15 then 'PASS' else 'FAIL' end, n, txt, n2, n3);

  -- 36 Security fixes (Step 1)
  -- 36a updated_by is not selectable (agent and seeker); the other columns are
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform updated_by from public.progress_records where id = rec_a; st := 'ok';
  exception when others then st := sqlstate; end;
  select count(*) into n from (
    select id, seeker_id, company, role, stage, status, next_at, memo, created_at, updated_at
      from public.progress_records where id = rec_a) x;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', s, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin perform updated_by from public.progress_records where seeker_id = s; st2 := 'ok';
  exception when others then st2 := sqlstate; end;
  reset role;
  res := res || format('%s 36a SELECT updated_by: A %s, S %s (both 42501); A selects the other columns of rec_a -> 1 row (%s)',
    case when st = '42501' and st2 = '42501' and n = 1 then 'PASS' else 'FAIL' end, st, st2, n);

  -- 36b updated_by is set by the trigger, and a client cannot set it
  select count(*) into n from public.progress_records where id = rec_a and updated_by = b;   -- B updated last (35g)
  select count(*) into n2 from public.progress_records where id = rec_p and updated_by = a;  -- A's insert + updates
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin update public.progress_records set updated_by = b where id = rec_a; st := 'ok';
  exception when others then st := sqlstate; end;
  reset role;
  res := res || format('%s 36b trigger: rec_a updated_by = B (%s), rec_p updated_by = A (%s); A sets updated_by -> 42501 (%s)',
    case when n = 1 and n2 = 1 and st = '42501' then 'PASS' else 'FAIL' end, n, n2, st);

  -- 36c catalog: column grants, trigger, delete policy, notify_headers
  select string_agg(column_name, ',' order by column_name) into txt
    from information_schema.columns
   where table_schema = 'public' and table_name = 'progress_records'
     and has_column_privilege('authenticated', 'public.progress_records', column_name, 'SELECT');
  select string_agg(column_name, ',' order by column_name) into msg
    from information_schema.columns
   where table_schema = 'public' and table_name = 'progress_records'
     and has_column_privilege('authenticated', 'public.progress_records', column_name, 'INSERT');
  select count(*) into n from pg_trigger
   where tgname = 'progress_records_set_updated_by' and tgrelid = 'public.progress_records'::regclass;
  select count(*) into n2 from pg_policies
   where schemaname = 'public' and tablename = 'holds' and cmd = 'DELETE'
     and policyname = 'seeker deletes confirmed, owning agent deletes held';
  select count(*) into n3 from pg_policies
   where schemaname = 'public' and tablename = 'holds' and cmd = 'DELETE';
  -- the release trigger fires only for confirmed holds (a dual-role user
  -- deleting their own held hold must not queue a release mail)
  select count(*) into n4 from pg_trigger
   where tgname = 'holds_notify_after_release' and tgrelid = 'public.holds'::regclass
     and pg_get_triggerdef(oid) like '%WHEN ((old.status = ''confirmed''::text))%';
  res := res || format('%s 36c column SELECT (%s); column INSERT (%s); set_updated_by trigger %s (1); holds DELETE policy new %s / total %s (1/1); release trigger WHEN confirmed %s (1); notify_headers EXECUTE anon=%s auth=%s',
    case when txt = 'company,created_at,id,memo,next_at,role,seeker_id,stage,status,updated_at'
          and msg = 'company,memo,next_at,role,seeker_id,stage,status'
          and n = 1 and n2 = 1 and n3 = 1 and n4 = 1
          and not has_function_privilege('anon', 'pilot.notify_headers()', 'EXECUTE')
          and not has_function_privilege('authenticated', 'pilot.notify_headers()', 'EXECUTE')
         then 'PASS' else 'FAIL' end, txt, msg, n, n2, n3, n4,
    has_function_privilege('anon', 'pilot.notify_headers()', 'EXECUTE'),
    has_function_privilege('authenticated', 'pilot.notify_headers()', 'EXECUTE'));

  -- 36d kill switch notify_holds inside claim_hold_notification: a fresh
  -- hold is not claimed while off (nothing recorded), and is while on
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.holds (seeker_id, agent_id, date, start_time, end_time, company)
    values (s, a, day2, '18:00', '19:00', '会社A') returning id into r_k;
  reset role;
  update pilot.settings set notify_holds = false;
  select count(*) into n from public.claim_hold_notification(r_k);
  select count(*) into n2 from pilot.hold_notifications where hold_id = r_k;
  update pilot.settings set notify_holds = true;
  select count(*) into n3 from public.claim_hold_notification(r_k);
  res := res || format('%s 36d notify_holds off: claim rows %s, recorded %s (0/0); on: claim rows %s (1)',
    case when n = 0 and n2 = 0 and n3 = 1 then 'PASS' else 'FAIL' end, n, n2, n3);

  -- 36e kill switch notify_hold_responses inside the response and release
  -- claims: r_b (declined in 34f) and r_a's release snapshot (34j) are not
  -- claimed while off, and are claimed (1 row each) once it is back on
  select id into rel_a from pilot.hold_release_notifications where hold_id = r_a;
  update pilot.settings set notify_hold_responses = false;
  select count(*) into n from public.claim_hold_response_notification(r_b);
  select count(*) into n2 from pilot.hold_response_notifications where hold_id = r_b;
  select count(*) into n3 from public.claim_hold_release_notification(rel_a);
  select count(*) into n4 from pilot.hold_release_notifications where id = rel_a and claimed_at is null;
  update pilot.settings set notify_hold_responses = true;
  -- ... and both are claimed once the switch is back on (positive path)
  select count(*) into rows_on from public.claim_hold_response_notification(r_b);
  select count(*) into rows_on2 from public.claim_hold_release_notification(rel_a);
  select count(*) into n5 from pilot.hold_release_notifications where id = rel_a and claimed_at is not null;
  res := res || format('%s 36e notify_hold_responses off: response claim %s, recorded %s (0/0); release claim %s, still unclaimed %s (0/1); on: response claim %s, release claim %s, release claimed %s (1/1/1)',
    case when rel_a is not null and n = 0 and n2 = 0 and n3 = 0 and n4 = 1
          and rows_on = 1 and rows_on2 = 1 and n5 = 1 then 'PASS' else 'FAIL' end,
    n, n2, n3, n4, rows_on, rows_on2, n5);

  select count(*) into n from unnest(res) x where x like 'FAIL%';
  raise exception 'RLS matrix (rolled back): % passed, % failed%', cardinality(res) - n, n,
    E'\n' || array_to_string(res, E'\n');
end;
$$;
