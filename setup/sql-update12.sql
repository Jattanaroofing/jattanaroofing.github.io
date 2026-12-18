-- =====================================================================
--  SHIFTORA — DATABASE STEP L: lunch locations, backup clean-up, yearly files
--  Run AFTER steps A to K. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds:
--    * Start lunch and End lunch save where the phone is (like clock-in and
--      clock-out); administrators see each place;
--    * Google Drive backup files older than 50 days are deleted
--      automatically (on by default; the number of days is changeable in
--      Admin settings). The newest backup is always kept, and every backup
--      file is complete, so the latest files still hold all current data;
--    * "everything from one year" files (same format as a backup, so they
--      can be opened in Data & backups or restored).
--
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings and columns
-- ---------------------------------------------------------------------
alter table public.company_settings
  add column if not exists backup_auto_delete boolean not null default true,
  add column if not exists backup_keep_days   integer not null default 50;
alter table public.company_settings drop constraint if exists company_settings_backup_keep_days_check;
alter table public.company_settings add constraint company_settings_backup_keep_days_check check (backup_keep_days between 1 and 3650);

alter table public.shift_breaks
  add column if not exists start_latitude   numeric(9,6) check (start_latitude between -90 and 90),
  add column if not exists start_longitude  numeric(9,6) check (start_longitude between -180 and 180),
  add column if not exists start_accuracy_m numeric(9,1) check (start_accuracy_m >= 0),
  add column if not exists start_street     text check (start_street is null or length(start_street) <= 120),
  add column if not exists end_latitude     numeric(9,6) check (end_latitude between -90 and 90),
  add column if not exists end_longitude    numeric(9,6) check (end_longitude between -180 and 180),
  add column if not exists end_accuracy_m   numeric(9,1) check (end_accuracy_m >= 0),
  add column if not exists end_street       text check (end_street is null or length(end_street) <= 120);

-- ---------------------------------------------------------------------
-- 2. Lunch punches with the phone's location
-- ---------------------------------------------------------------------
-- {latitude, longitude, accuracy, street} from the phone, checked; null when none was sent
create or replace function private.clean_location(p_location jsonb)
returns jsonb
language plpgsql immutable set search_path = ''
as $$
declare v_lat numeric; v_lon numeric; v_acc numeric;
begin
  if p_location is null or jsonb_typeof(p_location) = 'null' then return null; end if;
  begin
    v_lat := (p_location ->> 'latitude')::numeric;
    v_lon := (p_location ->> 'longitude')::numeric;
    v_acc := nullif(p_location ->> 'accuracy', '')::numeric;
  exception when others then
    raise exception 'Invalid location data' using errcode = '22023';
  end;
  if v_lat is null or v_lon is null or v_lat not between -90 and 90 or v_lon not between -180 and 180 or v_acc < 0 then
    raise exception 'Invalid location data' using errcode = '22023';
  end if;
  return jsonb_build_object('lat', round(v_lat, 6), 'lon', round(v_lon, 6), 'acc', round(least(v_acc, 99999999), 1),
    'street', left(nullif(btrim(regexp_replace(coalesce(p_location ->> 'street', ''), '\s+', ' ', 'g')), ''), 120));
end;
$$;

drop function if exists public.start_lunch(uuid);
drop function if exists public.end_lunch(uuid);

create or replace function public.start_lunch(p_request_id uuid, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks; v_loc jsonb;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_b from public.shift_breaks where start_request_id = p_request_id;
  if found then
    if v_b.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true);
  end if;
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001'; end if;
  if v_shift.clock_out_pending_at is not null then
    raise exception 'You are clocking out. Finish or cancel the clock-out first.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.shift_breaks where shift_id = v_shift.id and ended_at is null) then
    raise exception 'You are already on lunch.' using errcode = 'P0001';
  end if;
  v_loc := private.clean_location(p_location);
  if v_loc is null and (private.settings()).require_clock_out_location then
    raise exception 'Your location is needed to start lunch. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
  end if;
  perform set_config('app.audit_action', 'start_lunch', true);
  insert into public.shift_breaks (shift_id, employee_id, start_request_id, start_latitude, start_longitude, start_accuracy_m, start_street)
  values (v_shift.id, v_me, p_request_id, (v_loc ->> 'lat')::numeric, (v_loc ->> 'lon')::numeric, (v_loc ->> 'acc')::numeric, v_loc ->> 'street');
  return private.shift_json(v_shift.id);
end;
$$;

create or replace function public.end_lunch(p_request_id uuid, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks; v_loc jsonb;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_b from public.shift_breaks where end_request_id = p_request_id;
  if found then
    if v_b.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true);
  end if;
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.shift_breaks where shift_id = v_shift.id and ended_at is null) then
    raise exception 'You are not on lunch.' using errcode = 'P0001';
  end if;
  v_loc := private.clean_location(p_location);
  if v_loc is null and (private.settings()).require_clock_out_location then
    raise exception 'Your location is needed to end lunch. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
  end if;
  perform set_config('app.audit_action', 'end_lunch', true);
  update public.shift_breaks
     set ended_at = now(), end_request_id = p_request_id,
         end_latitude = (v_loc ->> 'lat')::numeric, end_longitude = (v_loc ->> 'lon')::numeric,
         end_accuracy_m = (v_loc ->> 'acc')::numeric, end_street = v_loc ->> 'street'
   where shift_id = v_shift.id and ended_at is null;
  return private.shift_json(v_shift.id);
end;
$$;

-- lunch alerts name the street the phone was on
create or replace function private.tg_notify_break()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_name  text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_shift public.shifts;
  v_site  text;
  v_min   integer;
begin
  select * into v_shift from public.shifts where id = new.shift_id;
  v_site := (select label from public.worksites where id = v_shift.worksite_id);
  if tg_op = 'INSERT' then
    perform private.add_notification('lunch', new.employee_id, v_name || ' started lunch',
      coalesce(v_site, '') || coalesce(case when new.start_street is not null and position(lower(new.start_street) in lower(coalesce(v_site, ''))) = 0 then ' · at ' || new.start_street end, ''), 'admin',
      jsonb_build_object('shift_id', new.shift_id, 'at', new.started_at, 'street', new.start_street));
  elsif old.ended_at is null and new.ended_at is not null
        and v_shift.clock_out_pending_at is null and v_shift.clock_out_at is null then
    v_min := round(extract(epoch from new.ended_at - new.started_at) / 60);
    perform private.add_notification('lunch', new.employee_id, v_name || ' ended lunch',
      v_min || ' min lunch' || coalesce(' · ' || v_site, '')
        || coalesce(case when new.end_street is not null and position(lower(new.end_street) in lower(coalesce(v_site, ''))) = 0 then ' · at ' || new.end_street end, ''), 'admin',
      jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'street', new.end_street));
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Google Drive backup files: automatic clean-up by age
-- ---------------------------------------------------------------------
create or replace function public.svc_backup_retention()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('auto_delete', c.backup_auto_delete, 'keep_days', c.backup_keep_days,
    'newest_file_id', (select b.drive_file_id from public.backup_runs b
                        where b.status = 'succeeded' and b.drive_file_id is not null and b.pruned_at is null
                        order by b.finished_at desc limit 1))
    from public.company_settings c where c.id;
$$;

-- Backups to remove: thinned out (all from 2 days, one a day for 60 days, one a month),
-- and, when automatic deleting is on, everything older than the chosen number of days.
-- The newest backup is never in the list.
create or replace function public.svc_backup_prune_list()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  with c as (select * from public.company_settings where id),
  r as (
    select b.id, b.drive_file_id, b.finished_at,
           row_number() over (order by b.finished_at desc) as newest,
           row_number() over (partition by (b.finished_at at time zone (select time_zone from c))::date order by b.finished_at desc) as day_rank,
           row_number() over (partition by date_trunc('month', b.finished_at at time zone (select time_zone from c)) order by b.finished_at desc) as month_rank
      from public.backup_runs b
     where b.status = 'succeeded' and b.drive_file_id is not null and b.pruned_at is null)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'drive_file_id', drive_file_id)), '[]'::jsonb)
    from r
   where newest > 1
     and (((select backup_auto_delete from c) and finished_at < now() - make_interval(days => (select backup_keep_days from c)))
          or (finished_at < now() - interval '2 days'
              and not (day_rank = 1 and finished_at >= now() - interval '60 days')
              and not (month_rank = 1)));
$$;

-- files removed by Drive file id (deleted by an administrator, or by age)
create or replace function public.svc_backup_mark_pruned_files(p_file_ids text[])
returns void
language sql volatile security definer set search_path = ''
as $$ update public.backup_runs set pruned_at = now() where drive_file_id = any (coalesce(p_file_ids, '{}')) and pruned_at is null; $$;

-- ---------------------------------------------------------------------
-- 4. Everything from one year, as a backup-format file
-- ---------------------------------------------------------------------
create or replace function public.admin_data_years()
returns integer[]
language plpgsql stable security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_years integer[];
begin
  perform private.require_admin();
  select array_agg(y order by y desc) into v_years from (
    select distinct extract(year from s.clock_in_at at time zone v_cs.time_zone)::integer as y from public.shifts s
    union select extract(year from now() at time zone v_cs.time_zone)::integer) x;
  return v_years;
end;
$$;

create or replace function public.admin_export_year(p_year integer)
returns text
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cs     public.company_settings := private.settings();
  v_from   date;
  v_to     date;
  v_data   jsonb := '{}'::jsonb;
  v_counts jsonb := '{}'::jsonb;
  v_tbl    text;
  v_rows   jsonb;
  v_shifts uuid[];
  v_groups uuid[];
  v_reps   uuid[];
  v_emps   uuid[];
  v_sites  uuid[];
  v_pgroups uuid[];
begin
  perform private.require_admin();
  if p_year is null or p_year < 2000 or p_year > 2100 then raise exception 'Choose a year between 2000 and 2100.' using errcode = '22023'; end if;
  v_from := make_date(p_year, 1, 1);
  v_to := make_date(p_year, 12, 31);
  select coalesce(array_agg(id), '{}'), coalesce(array_agg(distinct work_group_id), '{}') into v_shifts, v_groups
    from public.shifts where (clock_in_at at time zone v_cs.time_zone)::date between v_from and v_to;
  select coalesce(array_agg(id), '{}') into v_reps from public.reports where work_group_id = any (v_groups);
  select coalesce(array_agg(distinct group_id), '{}') into v_pgroups from public.job_photos where work_date between v_from and v_to;
  select coalesce(array_agg(distinct worksite_id), '{}') into v_sites from (
    select worksite_id from public.shifts where id = any (v_shifts)
    union select worksite_id from public.work_groups where id = any (v_groups)) x;
  -- everyone: names are needed to read the file (small table)
  select coalesce(array_agg(id), '{}') into v_emps from public.employees;

  foreach v_tbl in array private.backup_tables() loop
    v_rows := case v_tbl
      when 'employees' then (select jsonb_agg(to_jsonb(t)) from public.employees t)
      when 'employee_access' then (select jsonb_agg(to_jsonb(t)) from public.employee_access t)
      when 'company_settings' then (select jsonb_agg(to_jsonb(t)) from public.company_settings t)
      when 'worksites' then (select jsonb_agg(to_jsonb(t)) from public.worksites t where id = any (v_sites))
      when 'work_groups' then (select jsonb_agg(to_jsonb(t)) from public.work_groups t where id = any (v_groups))
      when 'wage_rates' then (select jsonb_agg(to_jsonb(t)) from public.wage_rates t where employee_id = any (v_emps))
      when 'shifts' then (select jsonb_agg(to_jsonb(t)) from public.shifts t where id = any (v_shifts))
      when 'shift_breaks' then (select jsonb_agg(to_jsonb(t)) from public.shift_breaks t where shift_id = any (v_shifts))
      when 'shift_revisions' then (select jsonb_agg(to_jsonb(t)) from public.shift_revisions t where shift_id = any (v_shifts))
      when 'hour_submissions' then (select jsonb_agg(to_jsonb(t)) from public.hour_submissions t
                                     where (t.submitted_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'reports' then (select jsonb_agg(to_jsonb(t)) from public.reports t where id = any (v_reps))
      when 'report_snapshots' then (select jsonb_agg(to_jsonb(t)) from public.report_snapshots t where report_id = any (v_reps))
      when 'payments' then (select jsonb_agg(to_jsonb(t)) from public.payments t where report_id = any (v_reps) or paid_on between v_from and v_to)
      when 'correction_requests' then (select jsonb_agg(to_jsonb(t)) from public.correction_requests t
                                        where shift_id = any (v_shifts) or (t.created_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'notes' then (select jsonb_agg(to_jsonb(t)) from public.notes t where (t.created_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'photo_groups' then (select jsonb_agg(to_jsonb(t)) from public.photo_groups t where id = any (v_pgroups))
      when 'job_photos' then (select jsonb_agg(to_jsonb(t)) from public.job_photos t where work_date between v_from and v_to)
      else '[]'::jsonb end;
    v_rows := coalesce(v_rows, '[]'::jsonb);
    v_data := v_data || jsonb_build_object(v_tbl, v_rows);
    v_counts := v_counts || jsonb_build_object(v_tbl, jsonb_array_length(v_rows));
  end loop;
  return jsonb_build_object(
    'format', 'employee-time-tracker-backup',
    'format_version', 1,
    'schema_version', 2,
    'created_at', now(),
    'company_name', v_cs.company_name,
    'time_zone', v_cs.time_zone,
    'currency_code', v_cs.currency_code,
    'scope', jsonb_build_object('year', p_year, 'from', v_from, 'to', v_to),
    'record_counts', v_counts,
    'notes', 'Records from ' || p_year || ' only (shifts by work date, with their lunch punches, reports and payments; notes and submissions dated in that year; everyone''s names and wage rates). All timestamps are UTC (ISO 8601). Work dates use the company time zone above.',
    'checksum_sha256', encode(sha256(convert_to(v_data::text, 'UTF8')), 'hex'),
    'data', v_data)::text;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Settings
-- ---------------------------------------------------------------------
create or replace function public.admin_update_settings(p jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_key   text;
  v_type  text;
  v_allowed text[] := array['company_name', 'contact_email', 'contact_phone', 'company_address', 'time_zone',
    'week_starts_on', 'currency_code', 'date_format', 'time_format', 'default_lunch_minutes', 'max_lunch_minutes',
    'location_mode', 'allow_custom_manual_sites', 'grouping_mode', 'max_shift_hours', 'pay_period_type',
    'pay_period_anchor', 'default_hourly_rate', 'overtime_enabled', 'daily_ot_after_hours', 'daily_dt_after_hours',
    'weekly_ot_after_hours', 'ot_multiplier', 'dt_multiplier', 'require_report_approval', 'payment_methods',
    'backups_enabled', 'backup_after_change_minutes', 'backup_daily_hour', 'retention_years',
    'notes_employee_can_edit_days',
    'auto_submit_enabled', 'auto_submit_mode', 'auto_submit_weekday', 'auto_submit_monthday', 'auto_submit_hour',
    'require_clock_out_location', 'location_mismatch_meters', 'photo_storage', 'trash_days',
    'backup_auto_delete', 'backup_keep_days'];
begin
  if jsonb_typeof(p) <> 'object' then raise exception 'Settings must be an object' using errcode = '22023'; end if;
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
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.clean_location(jsonb), private.tg_notify_break() from public, anon, authenticated;
revoke all on function public.start_lunch(uuid, jsonb), public.end_lunch(uuid, jsonb), public.admin_data_years(), public.admin_export_year(integer),
  public.admin_update_settings(jsonb) from public, anon, authenticated;
grant execute on function public.start_lunch(uuid, jsonb), public.end_lunch(uuid, jsonb), public.admin_data_years(), public.admin_export_year(integer),
  public.admin_update_settings(jsonb) to authenticated;
revoke all on function public.svc_backup_retention(), public.svc_backup_prune_list(), public.svc_backup_mark_pruned_files(text[]) from public, anon, authenticated;
grant execute on function public.svc_backup_retention(), public.svc_backup_prune_list(), public.svc_backup_mark_pruned_files(text[]) to service_role;

commit;
