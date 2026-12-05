-- Qwabi Track core schema.
--
-- Trust model:
--   * Owners authenticate with Supabase Auth and read their own rows through RLS.
--   * Phones authenticate to RPCs with a per-device token, because the Kotlin
--     foreground service has no JS runtime and must not depend on a user session.
--   * Every secret lives in the `private` schema, which no client role can reach.
--   * All writes go through SECURITY DEFINER functions; clients get no direct
--     insert/update/delete on any table.
--
-- Reporting model (always-on, consent-gated): every enrolled phone reports its
-- own position continuously to ITS OWN owner, like a find-my service. The abuse
-- protections are therefore structural, not storage-gating:
--   * a phone is enrolled only with a recorded consent version, and shows a
--     persistent foreground-service notification the whole time it reports;
--   * a fix is readable only by the device's owner (RLS), never by anyone else;
--   * the community relay resolves a beacon to an owner ONLY while that owner has
--     declared the phone lost, so a phone that is not lost cannot be located by
--     any other person through the mesh, and who relayed a fix is never stored.
-- Retention is tiered: routine fixes expire in 7 days, fixes taken while the
-- phone is reported lost in 30, and purge_expired() enforces both.

create extension if not exists pgcrypto with schema extensions;

create schema if not exists private;
revoke all on schema private from public;

create type public.device_status as enum ('active', 'lost', 'released');
create type public.fix_source as enum ('gps', 'network', 'relay', 'ssid');
create type public.command_kind as enum ('report_location', 'lock', 'wipe', 'clear_lost', 'release');
create type public.command_state as enum ('pending', 'delivered', 'done', 'failed');

create table public.devices (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users (id) on delete cascade,
  label text not null check (char_length(label) between 1 and 60),
  model text check (char_length(model) <= 80),
  status public.device_status not null default 'active',
  consent_version text not null,
  consent_at timestamptz not null default now(),
  relay_opt_in boolean not null default false,
  map_opt_in boolean not null default false,
  lost_since timestamptz,
  lost_until timestamptz,
  saps_case_number text check (char_length(saps_case_number) <= 40),
  last_seen_at timestamptz,
  created_at timestamptz not null default now()
);
create index devices_owner_idx on public.devices (owner_id);
create index devices_lost_idx on public.devices (id) where status = 'lost';

-- Never exposed to a client role. The beacon secret also lives on the phone,
-- which has to derive tokens while offline.
create table private.device_secrets (
  device_id uuid primary key references public.devices (id) on delete cascade,
  token_hash bytea not null,
  beacon_secret bytea not null
);

create table public.location_fixes (
  id bigint generated always as identity primary key,
  device_id uuid not null references public.devices (id) on delete cascade,
  lat double precision not null check (lat between -90 and 90),
  lng double precision not null check (lng between -180 and 180),
  accuracy_m real,
  source public.fix_source not null,
  area_label text,
  captured_at timestamptz not null,
  received_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days'
  -- Deliberately no relay column: who relayed a fix must never be recoverable.
);
create index location_fixes_device_idx on public.location_fixes (device_id, captured_at desc);

create table public.scan_reports (
  id bigint generated always as identity primary key,
  device_id uuid not null references public.devices (id) on delete cascade,
  wifi jsonb not null default '[]',
  ble jsonb not null default '[]',
  captured_at timestamptz not null,
  expires_at timestamptz not null default now() + interval '30 days'
);
create index scan_reports_device_idx on public.scan_reports (device_id, captured_at desc);

create table public.device_commands (
  id uuid primary key default gen_random_uuid(),
  device_id uuid not null references public.devices (id) on delete cascade,
  kind public.command_kind not null,
  state public.command_state not null default 'pending',
  message text check (char_length(message) <= 200),
  detail text,
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index device_commands_pending_idx on public.device_commands (device_id) where state = 'pending';

create table public.device_events (
  id bigint generated always as identity primary key,
  device_id uuid not null references public.devices (id) on delete cascade,
  kind text not null,
  detail text,
  created_at timestamptz not null default now()
);
create index device_events_device_idx on public.device_events (device_id, created_at desc);

-- Local positioning map. Server-only: owners receive an area label through a
-- derived fix and can never query this table or see a precise router position.
create table public.ssid_locations (
  bssid_hash text primary key,
  lat double precision not null,
  lng double precision not null,
  radius_m real not null default 75,
  area_label text,
  is_operator boolean not null default false,
  contributors integer not null default 0,
  updated_at timestamptz not null default now()
);

create table private.ssid_contributors (
  bssid_hash text not null,
  device_id uuid not null references public.devices (id) on delete cascade,
  primary key (bssid_hash, device_id)
);

create table private.relay_rate (
  device_id uuid not null references public.devices (id) on delete cascade,
  hour_bucket bigint not null,
  calls integer not null default 0,
  primary key (device_id, hour_bucket)
);

-- RLS: owners read their own rows. There are no write policies by design.
alter table public.devices enable row level security;
alter table public.location_fixes enable row level security;
alter table public.scan_reports enable row level security;
alter table public.device_commands enable row level security;
alter table public.device_events enable row level security;
alter table public.ssid_locations enable row level security;

revoke all on all tables in schema public from anon, authenticated;

create policy devices_owner_read on public.devices
  for select to authenticated using (owner_id = (select auth.uid()));

create policy fixes_owner_read on public.location_fixes
  for select to authenticated using (
    exists (select 1 from public.devices d where d.id = device_id and d.owner_id = (select auth.uid())));

create policy scans_owner_read on public.scan_reports
  for select to authenticated using (
    exists (select 1 from public.devices d where d.id = device_id and d.owner_id = (select auth.uid())));

create policy commands_owner_read on public.device_commands
  for select to authenticated using (
    exists (select 1 from public.devices d where d.id = device_id and d.owner_id = (select auth.uid())));

create policy events_owner_read on public.device_events
  for select to authenticated using (
    exists (select 1 from public.devices d where d.id = device_id and d.owner_id = (select auth.uid())));

grant select on public.devices, public.location_fixes, public.scan_reports,
  public.device_commands, public.device_events to authenticated;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

create function private.hash_token(p_token text) returns bytea
language sql immutable set search_path = '' as $$
  select extensions.digest(p_token, 'sha256');
$$;

-- Raises rather than returning false so a bad token can never fall through.
create function private.require_device(p_device_id uuid, p_token text) returns public.devices
language plpgsql set search_path = '' as $$
declare
  v_device public.devices;
begin
  select d.* into v_device
  from public.devices d
  join private.device_secrets s on s.device_id = d.id
  where d.id = p_device_id and s.token_hash = private.hash_token(p_token);

  if not found then
    raise exception 'invalid device credentials' using errcode = '28000';
  end if;
  if v_device.status = 'released' then
    raise exception 'device released' using errcode = '28000';
  end if;
  return v_device;
end;
$$;

create function private.require_owned_device(p_device_id uuid) returns public.devices
language plpgsql set search_path = '' as $$
declare
  v_device public.devices;
begin
  select * into v_device from public.devices
  where id = p_device_id and owner_id = (select auth.uid());
  if not found then
    raise exception 'device not found' using errcode = 'P0002';
  end if;
  return v_device;
end;
$$;

create function private.is_lost(p_device public.devices) returns boolean
language sql stable set search_path = '' as $$
  select p_device.status = 'lost' and p_device.lost_until > now();
$$;

create function private.require_valid_position(p_lat double precision, p_lng double precision, p_captured_at timestamptz)
returns void language plpgsql stable set search_path = '' as $$
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception 'invalid position' using errcode = '22023';
  end if;
  if p_captured_at is null or p_captured_at > now() + interval '2 minutes' then
    raise exception 'invalid capture time' using errcode = '22023';
  end if;
end;
$$;

-- Must match BeaconToken.kt: HMAC-SHA256(secret, int64 big-endian epoch), first
-- 12 bytes. Epoch length is 900 seconds.
create function private.beacon_token(p_secret bytea, p_epoch bigint) returns bytea
language sql immutable set search_path = '' as $$
  select substring(extensions.hmac(int8send(p_epoch), p_secret, 'sha256') from 1 for 12);
$$;

-- ---------------------------------------------------------------------------
-- Owner API (authenticated)
-- ---------------------------------------------------------------------------

-- Runs on the phone being enrolled, so consent is given by whoever holds it.
-- The token and beacon secret are returned exactly once.
create function public.enroll_device(
  p_label text,
  p_model text,
  p_consent_version text,
  p_relay_opt_in boolean default false,
  p_map_opt_in boolean default false
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_owner uuid := (select auth.uid());
  v_id uuid;
  v_token text := encode(extensions.gen_random_bytes(32), 'hex');
  v_secret bytea := extensions.gen_random_bytes(32);
begin
  if v_owner is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if coalesce(p_consent_version, '') = '' then
    raise exception 'consent required' using errcode = '22023';
  end if;
  if (select count(*) from public.devices where owner_id = v_owner and status <> 'released') >= 5 then
    raise exception 'device limit reached' using errcode = '53400';
  end if;

  insert into public.devices (owner_id, label, model, consent_version, relay_opt_in, map_opt_in)
  values (v_owner, p_label, p_model, p_consent_version, coalesce(p_relay_opt_in, false), coalesce(p_map_opt_in, false))
  returning id into v_id;

  insert into private.device_secrets (device_id, token_hash, beacon_secret)
  values (v_id, private.hash_token(v_token), v_secret);

  insert into public.device_events (device_id, kind) values (v_id, 'enrolled');

  return jsonb_build_object(
    'device_id', v_id,
    'device_token', v_token,
    'beacon_secret', encode(v_secret, 'hex')
  );
end;
$$;

-- A lost case lasts 7 days, or 30 with a SAPS case number, and can be renewed.
-- The expiry is what stops "lost" being used as a permanent tracking switch.
create function public.declare_lost(p_device_id uuid, p_saps_case_number text default null)
returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_owned_device(p_device_id);
  v_case text := nullif(trim(p_saps_case_number), '');
  v_until timestamptz := now() + case when v_case is null then interval '7 days' else interval '30 days' end;
begin
  if v_device.status = 'released' then
    raise exception 'device released' using errcode = '22023';
  end if;

  update public.devices
  set status = 'lost',
      lost_since = coalesce(case when private.is_lost(v_device) then lost_since end, now()),
      lost_until = v_until,
      saps_case_number = coalesce(v_case, saps_case_number)
  where id = p_device_id;

  insert into public.device_commands (device_id, kind) values (p_device_id, 'report_location');
  insert into public.device_events (device_id, kind, detail)
  values (p_device_id, 'declared_lost', case when v_case is null then 'no case number' else 'case number supplied' end);

  return v_until;
end;
$$;

create function public.mark_recovered(p_device_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_owned_device(p_device_id);
begin
  if v_device.status <> 'lost' then
    return;
  end if;
  update public.devices set status = 'active', lost_since = null, lost_until = null where id = p_device_id;
  insert into public.device_commands (device_id, kind) values (p_device_id, 'clear_lost');
  insert into public.device_events (device_id, kind) values (p_device_id, 'recovered');
end;
$$;

-- Lock and wipe need an open lost case. Release is always allowed: an owner must
-- always be able to take Qwabi off their own phone.
create function public.issue_command(p_device_id uuid, p_kind public.command_kind, p_message text default null)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_owned_device(p_device_id);
  v_id uuid;
begin
  if p_kind in ('lock', 'wipe', 'report_location') and not private.is_lost(v_device) then
    raise exception 'device is not reported lost' using errcode = '22023';
  end if;
  if p_kind = 'clear_lost' then
    raise exception 'use mark_recovered' using errcode = '22023';
  end if;

  insert into public.device_commands (device_id, kind, message)
  values (p_device_id, p_kind, p_message)
  returning id into v_id;
  insert into public.device_events (device_id, kind) values (p_device_id, 'command_' || p_kind::text);
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Device API (device token; callable with the anon key)
-- ---------------------------------------------------------------------------

create function public.device_sync(p_device_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_device(p_device_id, p_token);
  v_lost boolean := private.is_lost(v_device);
  v_commands jsonb;
begin
  update public.devices set last_seen_at = now() where id = p_device_id;

  with claimed as (
    update public.device_commands
    set state = 'delivered'
    where device_id = p_device_id and state = 'pending'
    returning id, kind, message, created_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'message', message) order by created_at), '[]')
  into v_commands from claimed;

  return jsonb_build_object(
    'lost', v_lost,
    'relay_opt_in', v_device.relay_opt_in,
    'map_opt_in', v_device.map_opt_in,
    'commands', v_commands,
    'server_time', extract(epoch from now())::bigint
  );
end;
$$;

create function public.device_ack_command(p_device_id uuid, p_token text, p_command_id uuid, p_ok boolean, p_detail text default null)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_device(p_device_id, p_token);
  v_kind public.command_kind;
begin
  update public.device_commands
  set state = case when p_ok then 'done'::public.command_state else 'failed'::public.command_state end,
      detail = left(p_detail, 200),
      completed_at = now()
  where id = p_command_id and device_id = v_device.id and state = 'delivered'
  returning kind into v_kind;

  if v_kind = 'release' and p_ok then
    update public.devices set status = 'released', lost_since = null, lost_until = null where id = v_device.id;
    delete from private.device_secrets where device_id = v_device.id;
  end if;
end;
$$;

-- Stores the phone's own fix for its owner. Retention is longer while lost.
create function public.device_report_location(
  p_device_id uuid,
  p_token text,
  p_lat double precision,
  p_lng double precision,
  p_accuracy_m real,
  p_source public.fix_source,
  p_captured_at timestamptz
) returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_device(p_device_id, p_token);
begin
  perform private.require_valid_position(p_lat, p_lng, p_captured_at);
  if p_source not in ('gps', 'network') then
    raise exception 'invalid source' using errcode = '22023';
  end if;

  update public.devices set last_seen_at = now() where id = p_device_id;

  insert into public.location_fixes (device_id, lat, lng, accuracy_m, source, captured_at, expires_at)
  values (p_device_id, p_lat, p_lng, p_accuracy_m, p_source, p_captured_at,
          now() + case when private.is_lost(v_device) then interval '30 days' else interval '7 days' end);
  return true;
end;
$$;

-- p_wifi: [{ssid, bssid_hash, rssi}], p_ble: [{name, rssi}].
-- Also derives an SSID-map fix when known routers are in range. Device-sourced
-- map entries need three distinct contributors before they are trusted.
create function public.device_report_scan(
  p_device_id uuid,
  p_token text,
  p_wifi jsonb,
  p_ble jsonb,
  p_captured_at timestamptz
) returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_device(p_device_id, p_token);
  v_pos record;
begin
  if p_captured_at is null or p_captured_at > now() + interval '2 minutes' then
    raise exception 'invalid capture time' using errcode = '22023';
  end if;
  if jsonb_typeof(p_wifi) <> 'array' or jsonb_typeof(p_ble) <> 'array'
     or jsonb_array_length(p_wifi) > 100 or jsonb_array_length(p_ble) > 100 then
    raise exception 'invalid scan payload' using errcode = '22023';
  end if;

  update public.devices set last_seen_at = now() where id = p_device_id;

  insert into public.scan_reports (device_id, wifi, ble, captured_at, expires_at)
  values (p_device_id, p_wifi, p_ble, p_captured_at,
          now() + case when private.is_lost(v_device) then interval '30 days' else interval '7 days' end);

  -- Weighted centroid: signal power in dBm converted to linear scale.
  select sum(l.lat * w.weight) / sum(w.weight) as lat,
         sum(l.lng * w.weight) / sum(w.weight) as lng,
         max(l.radius_m) as radius_m,
         (array_agg(l.area_label order by w.weight desc) filter (where l.area_label is not null))[1] as area_label
  into v_pos
  from jsonb_array_elements(p_wifi) as e(value)
  cross join lateral (
    select power(10.0, coalesce((e.value ->> 'rssi')::double precision, -90) / 10.0) as weight
  ) w
  join public.ssid_locations l on l.bssid_hash = e.value ->> 'bssid_hash'
  where l.is_operator or l.contributors >= 3;

  if v_pos.lat is not null then
    insert into public.location_fixes (device_id, lat, lng, accuracy_m, source, area_label, captured_at)
    values (p_device_id, v_pos.lat, v_pos.lng, v_pos.radius_m, 'ssid', v_pos.area_label, p_captured_at);
  end if;
  return true;
end;
$$;

-- A relay reports beacons only when it has heard one. It always gets the same
-- empty response, so it cannot learn whether a nearby phone is reported lost.
create function public.relay_report(
  p_device_id uuid,
  p_token text,
  p_beacons text[],
  p_lat double precision,
  p_lng double precision,
  p_accuracy_m real,
  p_captured_at timestamptz
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_relay public.devices := private.require_device(p_device_id, p_token);
  v_bucket bigint := floor(extract(epoch from now()) / 3600);
  v_epoch bigint := floor(extract(epoch from p_captured_at) / 900);
  v_calls integer;
  v_tokens bytea[];
begin
  if not v_relay.relay_opt_in then
    raise exception 'relay not enabled' using errcode = '42501';
  end if;
  perform private.require_valid_position(p_lat, p_lng, p_captured_at);
  if p_captured_at < now() - interval '10 minutes' then
    raise exception 'stale sighting' using errcode = '22023';
  end if;
  if cardinality(p_beacons) not between 1 and 32 then
    raise exception 'invalid beacon list' using errcode = '22023';
  end if;

  insert into private.relay_rate as r (device_id, hour_bucket, calls)
  values (p_device_id, v_bucket, 1)
  on conflict (device_id, hour_bucket) do update set calls = r.calls + 1
  returning calls into v_calls;
  if v_calls > 60 then
    raise exception 'rate limited' using errcode = '53400';
  end if;

  select array_agg(decode(b, 'hex')) into v_tokens
  from unnest(p_beacons) as b
  where b ~ '^[0-9a-fA-F]{24}$';
  if v_tokens is null then
    return;
  end if;

  -- Only lost devices are candidates, so a beacon from a phone that is not
  -- lost matches nothing and leaves no trace. +/-1 epoch tolerates clock skew
  -- on a phone that has been offline for a while.
  -- Accuracy adds 50 m because the fix is the relay's position, not the phone's.
  insert into public.location_fixes (device_id, lat, lng, accuracy_m, source, captured_at)
  select distinct on (d.id) d.id, p_lat, p_lng, coalesce(p_accuracy_m, 0) + 50, 'relay'::public.fix_source, p_captured_at
  from public.devices d
  join private.device_secrets s on s.device_id = d.id
  cross join generate_series(v_epoch - 1, v_epoch + 1) as e
  where d.status = 'lost'
    and d.lost_until > now()
    and d.id <> p_device_id
    and private.beacon_token(s.beacon_secret, e) = any (v_tokens);
end;
$$;

-- Opt-in map building from a device's own good fix. One device counts once per
-- router, so a single phone can never promote a router into the trusted map.
create function public.contribute_ssid_fix(
  p_device_id uuid,
  p_token text,
  p_bssid_hashes text[],
  p_lat double precision,
  p_lng double precision,
  p_accuracy_m real
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_device public.devices := private.require_device(p_device_id, p_token);
  v_hash text;
begin
  perform private.require_valid_position(p_lat, p_lng, now());
  if not v_device.map_opt_in or private.is_lost(v_device) or p_accuracy_m is null or p_accuracy_m > 50 then
    return;
  end if;
  if cardinality(p_bssid_hashes) > 50 then
    raise exception 'too many routers' using errcode = '22023';
  end if;

  foreach v_hash in array p_bssid_hashes loop
    continue when v_hash !~ '^[0-9a-f]{64}$';

    insert into private.ssid_contributors (bssid_hash, device_id)
    values (v_hash, p_device_id)
    on conflict do nothing;
    continue when not found;

    insert into public.ssid_locations as l (bssid_hash, lat, lng, contributors)
    values (v_hash, p_lat, p_lng, 1)
    on conflict (bssid_hash) do update
    set lat = case when l.is_operator then l.lat else (l.lat * l.contributors + excluded.lat) / (l.contributors + 1) end,
        lng = case when l.is_operator then l.lng else (l.lng * l.contributors + excluded.lng) / (l.contributors + 1) end,
        contributors = l.contributors + 1,
        updated_at = now();
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Maintenance
-- ---------------------------------------------------------------------------

create function public.purge_expired() returns void
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.location_fixes where expires_at < now();
  delete from public.scan_reports where expires_at < now();
  delete from private.relay_rate where hour_bucket < floor(extract(epoch from now()) / 3600) - 24;

  update public.devices set status = 'active', lost_since = null, lost_until = null
  where status = 'lost' and lost_until < now();
end;
$$;

revoke all on all functions in schema public from public;
revoke all on all functions in schema private from public;

grant execute on function
  public.enroll_device(text, text, text, boolean, boolean),
  public.declare_lost(uuid, text),
  public.mark_recovered(uuid),
  public.issue_command(uuid, public.command_kind, text)
to authenticated;

grant execute on function
  public.device_sync(uuid, text),
  public.device_ack_command(uuid, text, uuid, boolean, text),
  public.device_report_location(uuid, text, double precision, double precision, real, public.fix_source, timestamptz),
  public.device_report_scan(uuid, text, jsonb, jsonb, timestamptz),
  public.relay_report(uuid, text, text[], double precision, double precision, real, timestamptz),
  public.contribute_ssid_fix(uuid, text, text[], double precision, double precision, real)
to anon, authenticated;

alter publication supabase_realtime add table public.location_fixes, public.devices;

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('qwabi-purge-expired', '17 * * * *', 'select public.purge_expired()');
  end if;
end;
$$;
