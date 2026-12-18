-- =====================================================================
--  SHIFTORA — DATABASE STEP AI: job sites from IncAtor
--  Run AFTER steps A to AH. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  IncAtor (signed in to Snapora) hands Shiftora the addresses of its latest jobs and work orders.
--  Every day at 9 PM (your time; changeable in Admin settings → Location and worksites) Shiftora looks at
--  the latest 10 (changeable) and makes a job site with the full address for each new one, and sends you
--  an alert. When someone clocks in on that street, the hours go to that job site and they see the full
--  address (for example "123 Abc Street, Kelowna").
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists incator_sites boolean not null default true;
alter table public.company_settings add column if not exists incator_time time not null default '21:00';
alter table public.company_settings add column if not exists incator_jobs smallint not null default 10;
do $$ begin
  alter table public.company_settings add constraint company_settings_incator_jobs check (incator_jobs between 1 and 50);
exception when duplicate_object then null; end $$;

-- the new settings may be changed by administrators (otherwise the same as step AH)
CREATE OR REPLACE FUNCTION public.admin_update_settings(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin uuid := private.require_admin();
  v_key   text;
  v_type  text;
  v_was_safety boolean := (select safety_checklist_enabled from public.company_settings where id);
  v_allowed text[] := array['company_name', 'contact_email', 'contact_phone', 'company_address', 'time_zone',
    'week_starts_on', 'currency_code', 'date_format', 'time_format', 'default_lunch_minutes', 'max_lunch_minutes',
    'location_mode', 'allow_custom_manual_sites', 'grouping_mode', 'max_shift_hours', 'pay_period_type',
    'pay_period_anchor', 'default_hourly_rate', 'overtime_enabled', 'daily_ot_after_hours', 'daily_dt_after_hours',
    'weekly_ot_after_hours', 'ot_multiplier', 'dt_multiplier', 'require_report_approval', 'payment_methods',
    'backups_enabled', 'backup_after_change_minutes', 'backup_daily_hour', 'retention_years',
    'notes_employee_can_edit_days',
    'auto_submit_enabled', 'auto_submit_mode', 'auto_submit_weekday', 'auto_submit_monthday', 'auto_submit_hour',
    'require_clock_out_location', 'location_mismatch_meters', 'photo_storage', 'trash_days',
    'backup_auto_delete', 'backup_keep_days', 'brand_color', 'auto_end_lunch', 'auto_end_lunch_minutes', 'precise_address', 'location_fallback',
    'notification_keep_days', 'photo_auto_delete', 'photo_keep_days', 'notification_auto_delete',
    'safety_checklist_enabled', 'safety_checklist_mode',
    'message_auto_delete', 'message_keep_days', 'policy_required',
    'records_auto_delete', 'records_keep_months', 'records_delete_profiles',
    'site_auto_complete', 'site_complete_days',
    'rain_alert', 'rain_alert_time', 'rain_alert_chance', 'weekly_summary', 'weekly_summary_hour',
    'incator_sites', 'incator_time', 'incator_jobs'];
begin
  if jsonb_typeof(p) <> 'object' then raise exception 'Settings must be an object' using errcode = '22023'; end if;
  if p ? 'records_keep_months' and (jsonb_typeof(p -> 'records_keep_months') <> 'number' or (p ->> 'records_keep_months')::numeric < 49) then
    raise exception 'Employee records must be kept for at least 4 years and 1 month' using errcode = '22023';
  end if;
  if p ? 'records_keep_months' and (p ->> 'records_keep_months')::numeric > 600 then
    raise exception 'Choose 50 years or less' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_update_settings', true);
  for v_key in select jsonb_object_keys(p) loop
    if not v_key = any (v_allowed) then
      raise exception 'Unknown setting: %', v_key using errcode = '22023';
    end if;
    select format_type(a.atttypid, a.atttypmod) into v_type
    from pg_catalog.pg_attribute a
    where a.attrelid = 'public.company_settings'::regclass and a.attname = v_key and not a.attisdropped;
    execute format('update public.company_settings set %I = $1::%s, updated_by = $2 where id', v_key, v_type)
      using (case when jsonb_typeof(p -> v_key) = 'null' then null
                  when v_key in ('currency_code') then upper(btrim(p ->> v_key))
                  when jsonb_typeof(p -> v_key) = 'string' then nullif(btrim(p ->> v_key), '')
                  else p ->> v_key end), v_admin;
  end loop;
  if p ?| array['auto_submit_enabled', 'auto_submit_mode', 'auto_submit_weekday', 'auto_submit_monthday'] then
    update public.company_settings c
       set auto_submit_last_run = case
             when private.auto_submit_day(c, (now() at time zone c.time_zone)::date) < (now() at time zone c.time_zone)::date
             then private.auto_submit_day(c, (now() at time zone c.time_zone)::date)
             else private.auto_submit_day(c, (now() at time zone c.time_zone)::date) - 1 end
     where id;
  end if;
  if p ? 'photo_storage' then perform private.drive_kick(jsonb_build_object('action', 'photos')); end if;
  if p ? 'trash_days' then perform private.trash_purge(); end if;
  if p ?| array['auto_end_lunch', 'auto_end_lunch_minutes'] then perform private.auto_end_lunches(); end if;
  if p ?| array['notification_keep_days', 'notification_auto_delete'] then perform private.purge_old_notifications(); end if;
  if p ?| array['message_keep_days', 'message_auto_delete'] then perform private.purge_old_messages(); end if;
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
  if p ? 'safety_checklist_enabled' and not coalesce(v_was_safety, false)
     and (select safety_checklist_enabled from public.company_settings where id) then
    update public.company_settings set safety_checklist_since = now() where id;
  end if;
  if p ?| array['site_auto_complete', 'site_complete_days'] then perform private.auto_complete_sites(); end if;
  -- old employee records are deleted with the daily clean-up (or "Clean up now"), never the moment a setting changes
end;
$function$;

-- the new alert: a job site was made from IncAtor
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind = any (array['clock_in', 'clock_out', 'location', 'request', 'submitted',
  'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense', 'auto_punch', 'confirmed', 'rain', 'weekly', 'incator']));

-- phone alerts: the new kind can be switched off on its own (otherwise the same as step AH)
CREATE OR REPLACE FUNCTION public.admin_save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_device text, p_off_kinds text[] DEFAULT '{}'::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin uuid := private.require_admin();
  v_bad   text[];
begin
  if p_endpoint is null or p_endpoint !~ '^https://' then
    raise exception 'This browser gave an invalid push address.' using errcode = '22023';
  end if;
  select array_agg(k) into v_bad from unnest(coalesce(p_off_kinds, '{}')) k
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense',
                   'schedule', 'notice', 'hours', 'auto_punch', 'confirmed', 'rain', 'weekly', 'incator');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$function$;

-- ---------------------------------------------------------------------
-- 2. Job sites that came from IncAtor
-- ---------------------------------------------------------------------
alter table public.worksites drop constraint if exists worksites_source_check;
alter table public.worksites add constraint worksites_source_check check (source = any (array['device', 'admin', 'employee_manual', 'incator']));
alter table public.worksites add column if not exists incator_key text;
alter table public.worksites add column if not exists incator_address text;
alter table public.worksites add column if not exists street_norm text;
alter table public.worksites add column if not exists locality_norm text;
do $$ begin
  alter table public.worksites add constraint worksites_incator_key_key unique (incator_key);
exception when duplicate_object or duplicate_table then null; end $$;
do $$ begin
  alter table public.worksites add constraint worksites_incator_address_check check (incator_address is null or length(incator_address) <= 200);
exception when duplicate_object then null; end $$;
create index if not exists worksites_street_norm_idx on public.worksites (street_norm) where incator_key is not null;

-- a street name in one standard spelling: "123 W Abc St." → "abcstreet" (house number, directions and dots don't matter)
create or replace function private.street_norm(p text)
returns text
language plpgsql immutable set search_path = ''
as $$
declare
  w text[];
  n int;
  i int;
  k text;
  o text := '';
  ab constant jsonb := '{"st":"street","ave":"avenue","av":"avenue","rd":"road","dr":"drive","cres":"crescent","cr":"crescent","pl":"place",
    "blvd":"boulevard","hwy":"highway","ct":"court","crt":"court","ln":"lane","terr":"terrace","ter":"terrace","pkwy":"parkway","cir":"circle",
    "cl":"close","gt":"gate","grv":"grove","hts":"heights","sq":"square","trl":"trail","rdg":"ridge","pt":"point","mtn":"mountain","rte":"route"}';
  dirs constant text[] := array['n', 's', 'e', 'w', 'ne', 'nw', 'se', 'sw', 'north', 'south', 'east', 'west', 'northeast', 'northwest', 'southeast', 'southwest'];
begin
  if p is null or btrim(p) = '' then return null; end if;
  w := regexp_split_to_array(btrim(lower(regexp_replace(p, '[,]+', ' ', 'g'))), '\s+');
  -- the house or unit number in front ("123", "123a", "5-123", "#5", "unit 5")
  while coalesce(array_length(w, 1), 0) > 1 and (w[1] ~ '^#?[0-9]+[a-z]?(-[0-9]+[a-z]?)?$' or w[1] in ('unit', 'suite', 'apt', '-')) loop
    w := w[2:];
  end loop;
  n := coalesce(array_length(w, 1), 0);
  for i in 1 .. n loop
    k := regexp_replace(w[i], '\.$', '');
    if k = any (dirs) and (i = 1 or i = n or length(k) > 2) then continue; end if;
    if i > 1 and ab ? k then k := ab ->> k; end if;
    o := o || k;
  end loop;
  return nullif(regexp_replace(o, '[^a-z0-9]', '', 'g'), '');
end;
$$;

-- an IncAtor job site always knows its street in the standard spelling (used at clock-in)
create or replace function private.tg_worksite_norm()
returns trigger
language plpgsql set search_path = ''
as $$
begin
  if new.incator_key is not null then
    new.street_norm := private.street_norm(new.street);
    new.locality_norm := lower(nullif(btrim(coalesce(new.locality, '')), ''));
  else
    new.street_norm := null; new.locality_norm := null;
  end if;
  return new;
end;
$$;
drop trigger if exists worksites_norm on public.worksites;
create trigger worksites_norm before insert or update of street, locality, incator_key on public.worksites
  for each row execute function private.tg_worksite_norm();

-- the latest jobs and work orders IncAtor handed over
create table if not exists private.incator_jobs (
  job_key     text primary key,                 -- IncAtor's own id for the job or work order
  address     text not null,                    -- as written in IncAtor
  num         text,
  street      text,
  locality    text,
  region      text,
  postal      text,
  job_date    date,
  kind        text not null default 'job',      -- 'job' | 'work order'
  rank        integer not null default 0,       -- 1 = newest
  shared_at   timestamptz not null default now(),
  worksite_id uuid references public.worksites (id) on delete set null,
  checked_at  timestamptz,
  note        text
);
alter table private.incator_jobs enable row level security;
alter table private.smart_state add column if not exists incator_shared_at timestamptz;
alter table private.smart_state add column if not exists incator_checked_on date;
alter table private.smart_state add column if not exists incator_last_check timestamptz;

-- IncAtor hands over its latest jobs (administrators only; Snapora inside IncAtor does this by itself)
create or replace function public.admin_incator_share(p_jobs jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_at    timestamptz := now();
  v_n     int := 0;
  e       jsonb;
  r       bigint;
  v_date  date;
begin
  if jsonb_typeof(p_jobs) <> 'array' or jsonb_array_length(p_jobs) > 60 then
    raise exception 'Send a list of up to 60 jobs' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_incator_share', true);
  for e, r in select x, o from jsonb_array_elements(p_jobs) with ordinality t(x, o) loop
    if length(coalesce(e ->> 'key', '')) not between 1 and 80 or length(btrim(coalesce(e ->> 'address', ''))) not between 3 and 200 then continue; end if;
    v_date := null;
    begin v_date := nullif(e ->> 'date', '')::date; exception when others then v_date := null; end;
    insert into private.incator_jobs (job_key, address, num, street, locality, region, postal, job_date, kind, rank, shared_at)
    values (e ->> 'key', btrim(e ->> 'address'), left(nullif(btrim(e ->> 'num'), ''), 20), left(nullif(btrim(e ->> 'street'), ''), 120),
            left(nullif(btrim(e ->> 'locality'), ''), 120), left(nullif(btrim(e ->> 'region'), ''), 80), left(nullif(btrim(e ->> 'postal'), ''), 20),
            v_date, case when e ->> 'kind' = 'work order' then 'work order' else 'job' end, r, v_at)
    on conflict (job_key) do update
       set address = excluded.address, num = excluded.num, street = excluded.street, locality = excluded.locality, region = excluded.region,
           postal = excluded.postal, job_date = excluded.job_date, kind = excluded.kind, rank = excluded.rank, shared_at = excluded.shared_at;
    v_n := v_n + 1;
  end loop;
  update private.smart_state set incator_shared_at = v_at where id;
  delete from private.incator_jobs where shared_at < v_at - interval '120 days';
  return jsonb_build_object('stored', v_n, 'at', v_at);
end;
$$;

-- the daily look: the latest N jobs; a job site (with the full address) for each new one, and an alert
create or replace function private.incator_check(p_manual boolean default false)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_cs      public.company_settings;
  v_at      timestamptz := (select incator_shared_at from private.smart_state where id);
  j         private.incator_jobs;
  v_key     text;
  v_site    uuid;
  v_label   text;
  v_created jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_streetn text;
begin
  select * into v_cs from public.company_settings where id;
  update private.smart_state set incator_last_check = now() where id;
  if v_at is null then return jsonb_build_object('looked', 0, 'created', v_created, 'shared', false); end if;
  perform set_config('app.audit_action', 'incator_check', true);
  for j in select * from private.incator_jobs where shared_at = v_at order by rank limit v_cs.incator_jobs loop
    v_n := v_n + 1;
    v_streetn := private.street_norm(j.street);
    if v_streetn is null then
      update private.incator_jobs set checked_at = now(), note = 'no street in the address' where job_key = j.job_key; continue;
    end if;
    v_key := coalesce(lower(regexp_replace(j.num, '\s', '', 'g')), '') || '|' || v_streetn || '|' || coalesce(lower(btrim(j.locality)), '');
    v_label := left(concat_ws(' ', j.num, j.street) || coalesce(', ' || j.locality, ''), 160);
    select id into v_site from public.worksites where incator_key = v_key;
    if v_site is null then
      -- a job site you already made with exactly this name: it becomes the IncAtor job site (no new one)
      select id into v_site from public.worksites where incator_key is null and source = 'admin' and lower(label) = lower(v_label) limit 1;
      if v_site is not null then
        update public.worksites set incator_key = v_key, incator_address = left(j.address, 200),
               street = coalesce(street, j.street), locality = coalesce(locality, j.locality), is_active = true
         where id = v_site;
      end if;
    end if;
    if v_site is null then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, source, available_for_manual, is_active,
                                    incator_key, incator_address)
      values ('incator:' || v_key, v_label, left(j.street, 120), left(j.locality, 120), left(j.region, 80), left(j.postal, 20), 'incator', true, true,
              v_key, left(j.address, 200))
      on conflict (site_key) do nothing
      returning id into v_site;
      if v_site is not null then
        v_created := v_created || jsonb_build_array(jsonb_build_object('worksite_id', v_site, 'label', v_label, 'address', j.address, 'kind', j.kind));
        perform private.add_notification('incator', null, 'New job site from IncAtor: ' || v_label,
          format('From the %s for %s. Anyone who clocks in on %s%s goes to this job site and sees the full address.',
                 case when j.kind = 'work order' then 'work order' else 'job' end, j.address, j.street, coalesce(', ' || j.locality, '')),
          'admin/groups', jsonb_build_object('worksite_id', v_site, 'address', j.address));
      else
        select id into v_site from public.worksites where site_key = 'incator:' || v_key;
      end if;
    end if;
    update private.incator_jobs set worksite_id = v_site, checked_at = now(), note = null where job_key = j.job_key;
  end loop;
  return jsonb_build_object('looked', v_n, 'created', v_created, 'shared', true, 'shared_at', v_at);
end;
$$;

-- the 10-minute clock (step AH) now also does the daily IncAtor look
CREATE OR REPLACE FUNCTION private.smart_tick()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_cs    public.company_settings;
  v_local timestamp;
  v_tom   date;
  v_row   private.rain_checks;
  v_mon   date;
begin
  select * into v_cs from public.company_settings where id;
  v_local := now() at time zone v_cs.time_zone;
  v_tom := v_local::date + 1;
  if v_cs.rain_alert then
    select * into v_row from private.rain_checks where for_date = v_tom;
    -- ask 20 minutes before the alert time, read the answers at the alert time
    -- (a "Check now" earlier in the day doesn't replace the evening check)
    if v_local::time >= v_cs.rain_alert_time - interval '20 minutes' and v_local::time - v_cs.rain_alert_time < interval '3 hours'
       and (not found or (v_row.manual and (v_row.requested_at at time zone v_cs.time_zone) < v_local::date + (v_cs.rain_alert_time - interval '20 minutes'))) then
      perform private.rain_request(v_tom, false);
    elsif found and v_row.finished_at is null and v_local::time >= v_cs.rain_alert_time then
      perform private.rain_finish(v_tom);
    end if;
  end if;
  if v_cs.weekly_summary and extract(isodow from v_local) = 1 and extract(hour from v_local) >= v_cs.weekly_summary_hour then
    v_mon := v_local::date;
    if (select weekly_sent from private.smart_state where id) is distinct from v_mon then
      update private.smart_state set weekly_sent = v_mon where id;
      perform private.send_weekly_summary(v_mon);
    end if;
  end if;
  -- job sites from IncAtor, once a day at the time you chose
  if v_cs.incator_sites and v_local::time >= v_cs.incator_time
     and (select incator_checked_on from private.smart_state where id) is distinct from v_local::date then
    update private.smart_state set incator_checked_on = v_local::date where id;
    perform private.incator_check(false);
  end if;
  delete from private.rain_checks where for_date < v_local::date - 30;
end;
$function$;

create or replace function public.admin_incator_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings;
  st      private.smart_state;
begin
  select * into v_cs from public.company_settings where id;
  select * into st from private.smart_state where id;
  return jsonb_build_object(
    'shared_at', st.incator_shared_at, 'last_check', st.incator_last_check,
    'jobs', (select coalesce(jsonb_agg(jsonb_build_object('address', j.address, 'kind', j.kind, 'date', j.job_date, 'site', w.label, 'worksite_id', w.id, 'note', j.note)
                                       order by j.rank), '[]'::jsonb)
               from (select * from private.incator_jobs where shared_at = st.incator_shared_at order by rank limit v_cs.incator_jobs) j
               left join public.worksites w on w.id = j.worksite_id),
    'sites', (select coalesce(jsonb_agg(jsonb_build_object('worksite_id', id, 'label', label, 'created_at', created_at, 'is_active', is_active) order by created_at desc), '[]'::jsonb)
                from (select * from public.worksites where incator_key is not null order by created_at desc limit 10) w));
end;
$$;

create or replace function public.admin_incator_check_now()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return private.incator_check(true);
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Clock-in: on the street of a recent IncAtor job site, the hours go there
--    (only job sites that are Active, made in the last 60 days or worked at in the last 30)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.clock_in(p_request_id uuid, p_method text, p_worksite_id uuid DEFAULT NULL::uuid, p_location jsonb DEFAULT NULL::jsonb, p_custom_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_me    uuid := private.current_employee_id();
  v_cs    public.company_settings := private.settings();
  v_shift public.shifts;
  v_site  uuid;
  v_group uuid;
  v_street text; v_loc text; v_key text; v_label text;
  v_lat numeric; v_lon numeric; v_acc numeric;
  v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;

  -- One clock action at a time per employee (double taps, two devices).
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));

  -- Same request repeated (e.g. network dropped after saving): return the saved shift.
  select * into v_shift from public.shifts where clock_in_request_id = p_request_id;
  if found then
    if v_shift.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_shift.id) || jsonb_build_object('repeated_request', true);
  end if;

  if exists (select 1 from public.shifts where employee_id = v_me and clock_out_at is null) then
    raise exception 'You are already clocked in. Clock out first.' using errcode = 'P0001', hint = 'ALREADY_CLOCKED_IN';
  end if;

  if p_method = 'device' then
    if v_cs.location_mode = 'manual_only' then
      raise exception 'Location clock-in is turned off. Please choose a worksite.' using errcode = '22023';
    end if;
    begin
      v_lat := (p_location ->> 'latitude')::numeric;
      v_lon := (p_location ->> 'longitude')::numeric;
      v_acc := nullif(p_location ->> 'accuracy', '')::numeric;
    exception when others then
      raise exception 'Invalid location data' using errcode = '22023';
    end;
    if v_lat is null or v_lon is null or v_lat not between -90 and 90 or v_lon not between -180 and 180 then
      raise exception 'Invalid location data' using errcode = '22023';
    end if;
    v_street := nullif(btrim(regexp_replace(coalesce(p_location ->> 'street', ''), '\s+', ' ', 'g')), '');
    v_loc    := nullif(btrim(regexp_replace(coalesce(p_location ->> 'locality', ''), '\s+', ' ', 'g')), '');
    if v_street is null then
      raise exception 'The street could not be determined from your location.' using errcode = '22023', hint = 'NO_STREET';
    end if;
    if length(v_street) > 120 or length(coalesce(v_loc, '')) > 120 then
      raise exception 'Location text is too long' using errcode = '22023';
    end if;
    v_key := 'street:' || lower(v_street)
             || case when v_cs.grouping_mode = 'street_locality' then '|' || lower(coalesce(v_loc, '')) else '' end;
    v_label := v_street || coalesce(', ' || v_loc, '');
    -- a job address from IncAtor on this street (Admin settings → Location and worksites): the hours go there
    if v_cs.incator_sites then
      select w.id into v_site from public.worksites w
       where w.incator_key is not null and w.is_active and w.street_norm = private.street_norm(v_street)
         and (w.locality_norm is null or w.locality_norm = lower(coalesce(v_loc, '')))
         and (w.created_at > now() - interval '60 days'
              or exists (select 1 from public.shifts s where s.worksite_id = w.id and s.clock_in_at > now() - interval '30 days'))
       order by w.created_at desc limit 1;
    end if;
    if v_site is null then
    -- a street whose site was merged into another one by the administrator goes to that site
    select w.id into v_site from public.worksite_aliases al join public.worksites w on w.id = al.worksite_id
     where al.site_key = v_key;
    if v_site is null and not exists (select 1 from public.worksite_aliases where site_key = v_key) then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, country, latitude, longitude, source, created_by)
      values (v_key, v_label, v_street, v_loc, left(p_location ->> 'region', 80), left(p_location ->> 'postal_code', 20),
              left(p_location ->> 'country', 80), round(v_lat, 6), round(v_lon, 6), 'device', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key;
    end if;
    end if;
    if v_site is null then
      raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
    end if;
    -- working at a Completed site again makes it Active
    update public.worksites set is_active = true where id = v_site and not is_active;

  elsif p_method = 'manual' then
    if v_cs.location_mode = 'device_only' then
      v_waived := private.take_location_waiver(v_me, 'clock_in');
      if not v_waived then
        raise exception 'Manual worksite selection is turned off. Please allow location access.' using errcode = '22023';
      end if;
    end if;
    if p_worksite_id is not null then
      select id into v_site from public.worksites where id = p_worksite_id and is_active and available_for_manual;
      if v_site is null then
        raise exception 'That worksite is not available for manual selection.' using errcode = '22023';
      end if;
    elsif (v_cs.allow_custom_manual_sites or v_waived) and length(btrim(coalesce(p_custom_label, ''))) between 2 and 120 then
      v_label := btrim(regexp_replace(p_custom_label, '\s+', ' ', 'g'));
      v_key := 'manual:' || lower(v_label);
      insert into public.worksites (site_key, label, source, created_by)
      values (v_key, v_label, 'employee_manual', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key and is_active;
      if v_site is null then
        raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
      end if;
    else
      raise exception 'Please choose a worksite.' using errcode = '22023';
    end if;
  else
    raise exception 'Unknown clock-in method' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', 'clock_in', true);
  v_group := private.open_group_for(v_me, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_method,
                             clock_in_latitude, clock_in_longitude, clock_in_accuracy_m, clock_in_request_id, source)
  values (v_me, v_group, v_site, case when p_method = 'device' then 'device' else 'manual' end,
          round(v_lat, 6), round(v_lon, 6), v_acc, p_request_id, 'employee')
  returning * into v_shift;
  if v_waived then perform private.note_location_waiver(v_me, 'clock_in', v_shift.id); end if;
  return private.shift_json(v_shift.id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another recorded shift. Contact your administrator.' using errcode = '23P01';
end;
$function$;

-- the street and town of an IncAtor job site can be corrected like a company site
CREATE OR REPLACE FUNCTION public.admin_upsert_worksite(p_worksite_id uuid, p_label text, p_street text DEFAULT NULL::text, p_locality text DEFAULT NULL::text, p_available_for_manual boolean DEFAULT true, p_is_active boolean DEFAULT true)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_admin uuid := private.require_admin(); v_id uuid;
begin
  perform set_config('app.audit_action', 'admin_upsert_worksite', true);
  if p_worksite_id is null then
    insert into public.worksites (site_key, label, street, locality, source, available_for_manual, is_active, created_by)
    values ('admin:' || lower(btrim(regexp_replace(p_label, '\s+', ' ', 'g'))), btrim(p_label), nullif(btrim(p_street), ''),
            nullif(btrim(p_locality), ''), 'admin', coalesce(p_available_for_manual, true), coalesce(p_is_active, true), v_admin)
    returning id into v_id;
  else
    update public.worksites
       set label = btrim(p_label),
           street = case when source in ('admin', 'incator') then nullif(btrim(p_street), '') else street end,
           locality = case when source in ('admin', 'incator') then nullif(btrim(p_locality), '') else locality end,
           available_for_manual = coalesce(p_available_for_manual, available_for_manual),
           is_active = coalesce(p_is_active, is_active)
     where id = p_worksite_id
    returning id into v_id;
    if v_id is null then raise exception 'Worksite not found' using errcode = 'P0002'; end if;
  end if;
  return v_id;
exception when unique_violation then
  raise exception 'A worksite with that name already exists' using errcode = '23505';
end;
$function$;

-- ---------------------------------------------------------------------
-- 4. Who may call what
-- ---------------------------------------------------------------------
revoke all on function private.street_norm(text), private.incator_check(boolean) from public, anon, authenticated;
revoke all on function public.admin_incator_share(jsonb), public.admin_incator_status(), public.admin_incator_check_now() from public, anon;
grant execute on function public.admin_incator_share(jsonb), public.admin_incator_status(), public.admin_incator_check_now() to authenticated;

commit;
