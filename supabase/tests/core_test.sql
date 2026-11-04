-- Behavioural tests for the core migration. Every failure raises, and the runner
-- uses ON_ERROR_STOP, so reaching the final notice means all checks passed.
\set ON_ERROR_STOP on
set client_min_messages = warning;

create schema t;
grant usage on schema t to anon, authenticated;
create table t.ctx (key text primary key, value text);
grant select on t.ctx to anon, authenticated;

create function t.act(p_user uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_user::text, ''), false);
end;
$$;

create function t.get(p_key text) returns text language sql stable as $$
  select value from t.ctx where key = p_key;
$$;
grant execute on function t.get(text) to anon, authenticated;

insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'),
  ('00000000-0000-0000-0000-00000000000b'),
  ('00000000-0000-0000-0000-00000000000c');

-- Fixed cross-language vector. BeaconTokenTest.kt asserts the same value.
do $$
declare
  v text := encode(private.beacon_token(decode(repeat('0b', 32), 'hex'), 1892160000), 'hex');
begin
  assert v = 'ace239eb5711cd672796b50c', 'beacon vector mismatch: ' || v;
end;
$$;

-- Enrollment: alice's phone, bob's phone (relay), carol's phone (relay + map).
select t.act('00000000-0000-0000-0000-00000000000a');
set role authenticated;
select public.enroll_device('Alice A15', 'SM-A155F', 'v1') as e \gset alice_
select public.enroll_device('Bob A05', 'SM-A055F', 'v1', true, true) as e \gset bob_
reset role;
select t.act('00000000-0000-0000-0000-00000000000b');
insert into t.ctx values
  ('alice', :'alice_e' ::jsonb ->> 'device_id'),
  ('alice_token', :'alice_e' ::jsonb ->> 'device_token'),
  ('alice_secret', :'alice_e' ::jsonb ->> 'beacon_secret'),
  ('relay', :'bob_e' ::jsonb ->> 'device_id'),
  ('relay_token', :'bob_e' ::jsonb ->> 'device_token');
-- Both enrolled by the same account for fixture simplicity; hand the relay to bob.
update public.devices set owner_id = '00000000-0000-0000-0000-00000000000b' where id = t.get('relay')::uuid;

create function t.alice_beacon() returns text language sql stable as $$
  select encode(private.beacon_token(decode(t.get('alice_secret'), 'hex'),
    floor(extract(epoch from now()) / 900)::bigint), 'hex');
$$;

create function t.fix_count() returns bigint language sql stable as $$
  select count(*) from public.location_fixes where device_id = t.get('alice')::uuid;
$$;

create function t.expect_error(p_sql text, p_fragment text) returns void language plpgsql as $$
declare
  v_failed boolean := false;
begin
  begin
    execute p_sql;
  exception
    when others then
      v_failed := true;
      if sqlerrm !~* p_fragment then
        raise exception 'expected "%", got "%" for: %', p_fragment, sqlerrm, p_sql;
      end if;
  end;
  if not v_failed then
    raise exception 'statement should have failed: %', p_sql;
  end if;
end;
$$;

-- Secrets are unreachable by any client role.
set role authenticated;
do $$
begin
  perform t.expect_error('select * from private.device_secrets', 'permission denied');
  perform t.expect_error('select * from public.ssid_locations', 'permission denied');
  perform t.expect_error($q$update public.devices set status = 'active'$q$, 'permission denied');
  perform t.expect_error($q$insert into public.location_fixes (device_id, lat, lng, source, captured_at)
    values (gen_random_uuid(), 0, 0, 'gps', now())$q$, 'permission denied');
end;
$$;
reset role;

-- Always-on, consent-gated: an active device stores its own fixes and scans for
-- its own owner, at the short retention, and a bad token is always rejected.
set role anon;
do $$
declare
  stored boolean;
begin
  select public.device_report_location(t.get('alice')::uuid, t.get('alice_token'),
    -31.9, 26.87, 8, 'gps', now()) into stored;
  assert stored, 'active device should store its own fix';
  select public.device_report_scan(t.get('alice')::uuid, t.get('alice_token'),
    '[{"ssid":"x","bssid_hash":"y","rssi":-40}]', '[]', now()) into stored;
  assert stored, 'active device should store its own scan';
  perform t.expect_error($q$select public.device_sync(t.get('alice')::uuid, 'wrong')$q$, 'invalid device credentials');
end;
$$;
reset role;
do $$ begin
  assert t.fix_count() = 1, 'active fix not stored';
  assert (select count(*) from public.scan_reports) = 1, 'active scan not stored';
  assert (select expires_at < now() + interval '8 days' from public.location_fixes
          where device_id = t.get('alice')::uuid order by id desc limit 1), 'active fix should use 7-day retention';
end; $$;

-- Beacon privacy: a relay sighting of a phone that is NOT lost resolves to no one,
-- even though the phone is actively reporting its own location to its owner.
select public.relay_report(t.get('relay')::uuid, t.get('relay_token'), array[t.alice_beacon()], -31.9, 26.87, 5, now());
do $$ begin assert not exists (
  select 1 from public.location_fixes where device_id = t.get('alice')::uuid and source = 'relay'
), 'relay located a phone that is not lost'; end; $$;

-- Reset Alice's rows so the later lost-flow assertions can count from zero.
delete from public.location_fixes where device_id = t.get('alice')::uuid;
delete from public.scan_reports where device_id = t.get('alice')::uuid;

-- Only the owner can act on a device.
select t.act('00000000-0000-0000-0000-00000000000b');
set role authenticated;
do $$
begin
  perform t.expect_error($q$select public.declare_lost(t.get('alice')::uuid)$q$, 'device not found');
  perform t.expect_error($q$select public.issue_command(t.get('alice')::uuid, 'wipe')$q$, 'device not found');
  assert (select count(*) from public.devices where id = t.get('alice')::uuid) = 0, 'RLS leaked another owner''s device';
end;
$$;
reset role;

-- Lock and wipe require an open lost case; release does not.
select t.act('00000000-0000-0000-0000-00000000000a');
set role authenticated;
do $$
begin
  perform t.expect_error($q$select public.issue_command(t.get('alice')::uuid, 'wipe')$q$, 'not reported lost');
end;
$$;

-- Lost case without a case number lasts 7 days; with one, 30.
do $$
declare
  v timestamptz;
begin
  select public.declare_lost(t.get('alice')::uuid) into v;
  assert v between now() + interval '6 days' and now() + interval '8 days', '7-day window';
  select public.declare_lost(t.get('alice')::uuid, 'CAS 12/11/2026') into v;
  assert v between now() + interval '29 days' and now() + interval '31 days', '30-day window';
end;
$$;
reset role;

-- Device learns it is lost and receives commands exactly once.
do $$
declare
  a jsonb := public.device_sync(t.get('alice')::uuid, t.get('alice_token'));
  b jsonb := public.device_sync(t.get('alice')::uuid, t.get('alice_token'));
begin
  assert (a ->> 'lost')::boolean, 'device not told it is lost';
  assert jsonb_array_length(a -> 'commands') = 2, 'expected queued commands';
  assert jsonb_array_length(b -> 'commands') = 0, 'commands delivered twice';
end;
$$;

-- Self-reported fix is stored while lost.
do $$ begin
  assert public.device_report_location(t.get('alice')::uuid, t.get('alice_token'), -31.9, 26.87, 8, 'gps', now()), 'not stored';
  assert t.fix_count() = 1, 'expected one fix';
end; $$;

-- Relay resolves an opaque beacon to the owner, with the relay's own position.
select public.relay_report(t.get('relay')::uuid, t.get('relay_token'),
  array['00112233445566778899aabb', t.alice_beacon(), 'not-hex'], -31.8975, 26.8755, 10, now());
do $$
declare
  f public.location_fixes;
begin
  select * into f from public.location_fixes where device_id = t.get('alice')::uuid and source = 'relay';
  assert found, 'relay fix missing';
  assert f.lat = -31.8975 and f.lng = 26.8755, 'relay fix is not the relay position';
  assert f.accuracy_m = 60, 'relay accuracy should add BLE range';
end;
$$;

-- No column anywhere ties a fix back to the relay.
do $$ begin
  assert not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'location_fixes' and column_name ~ 'relay'
  ), 'location_fixes must not reference a relay';
end; $$;

-- A device that has not opted in cannot relay, and a stale sighting is refused.
do $$
begin
  perform t.expect_error($q$select public.relay_report(t.get('alice')::uuid, t.get('alice_token'),
    array['00112233445566778899aabb'], 0, 0, 5, now())$q$, 'relay not enabled');
  perform t.expect_error($q$select public.relay_report(t.get('relay')::uuid, t.get('relay_token'),
    array[t.alice_beacon()], 0, 0, 5, now() - interval '1 hour')$q$, 'stale sighting');
end;
$$;

-- A beacon from outside the +/-1 epoch window does not resolve.
do $$
declare
  before bigint := t.fix_count();
  old text := encode(private.beacon_token(decode(t.get('alice_secret'), 'hex'),
    floor(extract(epoch from now()) / 900)::bigint - 2), 'hex');
begin
  perform public.relay_report(t.get('relay')::uuid, t.get('relay_token'), array[old], 0, 0, 5, now());
  assert t.fix_count() = before, 'expired beacon resolved';
end;
$$;

-- Relay rate limit.
do $$
begin
  update private.relay_rate set calls = 60 where device_id = t.get('relay')::uuid;
  perform t.expect_error($q$select public.relay_report(t.get('relay')::uuid, t.get('relay_token'),
    array['00112233445566778899aabb'], 0, 0, 5, now())$q$, 'rate limited');
  update private.relay_rate set calls = 0 where device_id = t.get('relay')::uuid;
end;
$$;

-- One phone cannot promote a router into the trusted map; three can.
select public.contribute_ssid_fix(t.get('relay')::uuid, t.get('relay_token'), array[repeat('a', 64)], -31.90, 26.88, 10);
select public.contribute_ssid_fix(t.get('relay')::uuid, t.get('relay_token'), array[repeat('a', 64)], -31.90, 26.88, 10);
do $$
declare
  before bigint := (select count(*) from public.location_fixes where source = 'ssid');
begin
  assert (select contributors from public.ssid_locations where bssid_hash = repeat('a', 64)) = 1, 'same device counted twice';
  perform public.device_report_scan(t.get('alice')::uuid, t.get('alice_token'),
    jsonb_build_array(jsonb_build_object('ssid', 'Changa-family-WiFi', 'bssid_hash', repeat('a', 64), 'rssi', -50)), '[]', now());
  assert (select count(*) from public.location_fixes where source = 'ssid') = before, 'untrusted router produced a fix';
  update public.ssid_locations set contributors = 3 where bssid_hash = repeat('a', 64);
  insert into public.ssid_locations (bssid_hash, lat, lng, area_label, is_operator)
  values (repeat('b', 64), -31.92, 26.90, 'Ezibeleni', true);
  perform public.device_report_scan(t.get('alice')::uuid, t.get('alice_token'),
    jsonb_build_array(
      jsonb_build_object('bssid_hash', repeat('a', 64), 'rssi', -80),
      jsonb_build_object('bssid_hash', repeat('b', 64), 'rssi', -40)), '[]', now());
  assert exists (select 1 from public.location_fixes
    where source = 'ssid' and area_label = 'Ezibeleni' and lat < -31.915), 'weighted fix should sit by the strong router';
end;
$$;

-- When a lost case expires, the phone keeps reporting (always-on) but the mesh
-- can no longer locate it, and new fixes drop back to the short retention.
update public.devices set lost_until = now() - interval '1 minute' where id = t.get('alice')::uuid;
do $$
declare
  relay_before bigint := (select count(*) from public.location_fixes
    where device_id = t.get('alice')::uuid and source = 'relay');
begin
  assert public.device_report_location(t.get('alice')::uuid, t.get('alice_token'), -31.9, 26.87, 1, 'gps', now()), 'should still store after expiry';
  assert (select expires_at < now() + interval '8 days' from public.location_fixes
          where device_id = t.get('alice')::uuid order by id desc limit 1), 'post-expiry fix should use short retention';
  assert not (public.device_sync(t.get('alice')::uuid, t.get('alice_token')) ->> 'lost')::boolean, 'expired case still reports lost';
  perform public.relay_report(t.get('relay')::uuid, t.get('relay_token'), array[t.alice_beacon()], 0, 0, 5, now());
  assert (select count(*) from public.location_fixes where device_id = t.get('alice')::uuid and source = 'relay') = relay_before, 'mesh located an expired-case phone';
end;
$$;

-- Purge removes expired data and closes expired cases.
update public.location_fixes set expires_at = now() - interval '1 day';
select public.purge_expired();
do $$ begin
  assert t.fix_count() = 0, 'expired fixes not purged';
  assert (select status from public.devices where id = t.get('alice')::uuid) = 'active', 'expired case not closed';
end; $$;

-- Recovery clears the case and queues clear_lost.
select t.act('00000000-0000-0000-0000-00000000000a');
set role authenticated;
select public.declare_lost(t.get('alice')::uuid);
select public.mark_recovered(t.get('alice')::uuid);
reset role;
do $$ begin
  assert (select status from public.devices where id = t.get('alice')::uuid) = 'active', 'not recovered';
  assert exists (select 1 from public.device_commands where kind = 'clear_lost' and state = 'pending'), 'no clear_lost';
end; $$;

-- Release works while not lost, and revokes the device's credentials.
select t.act('00000000-0000-0000-0000-00000000000a');
set role authenticated;
select public.issue_command(t.get('alice')::uuid, 'release') as release_id \gset
reset role;
select public.device_sync(t.get('alice')::uuid, t.get('alice_token'));
select public.device_ack_command(t.get('alice')::uuid, t.get('alice_token'), :'release_id', true);
do $$
begin
  assert (select status from public.devices where id = t.get('alice')::uuid) = 'released', 'not released';
  assert not exists (select 1 from private.device_secrets where device_id = t.get('alice')::uuid), 'secrets kept after release';
  perform t.expect_error($q$select public.device_sync(t.get('alice')::uuid, t.get('alice_token'))$q$, 'invalid device credentials');
end;
$$;

-- Enrollment needs consent and a signed-in user, and is capped per owner.
select t.act(null);
set role anon;
do $$ begin
  perform t.expect_error($q$select public.enroll_device('x', 'y', 'v1')$q$, 'permission denied');
end; $$;
reset role;
select t.act('00000000-0000-0000-0000-00000000000c');
set role authenticated;
do $$
declare
  i integer;
begin
  perform t.expect_error($q$select public.enroll_device('x', 'y', '')$q$, 'consent required');
  for i in 1..5 loop
    perform public.enroll_device('phone ' || i, 'y', 'v1');
  end loop;
  perform t.expect_error($q$select public.enroll_device('x', 'y', 'v1')$q$, 'device limit');
end;
$$;
reset role;

\echo ALL BACKEND TESTS PASSED
