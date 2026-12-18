-- =====================================================================
--  SHIFTORA — DATABASE STEP O: automatic end of lunch, admin submits hours,
--  times to the second in alerts
--  Run AFTER steps A to N. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds:
--    * Admin settings -> "End lunch automatically after N minutes" (off by
--      default). A lunch that runs longer ends at exactly N minutes, also when
--      the employee forgets to tap End lunch or clocks out while on lunch.
--      The administrator gets an alert each time, and the shift shows it;
--    * administrators can submit hours for one, several or all employees;
--    * alerts show worked time to the second (e.g. "worked 2m 03s").
--  Shifts were always stored to the second; pay is worked out from the
--  exact time.
--
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings and columns
-- ---------------------------------------------------------------------
alter table public.company_settings
  add column if not exists auto_end_lunch         boolean not null default false,
  add column if not exists auto_end_lunch_minutes integer not null default 30;
alter table public.company_settings drop constraint if exists company_settings_auto_end_lunch_minutes_check;
alter table public.company_settings add constraint company_settings_auto_end_lunch_minutes_check check (auto_end_lunch_minutes between 5 and 240);
alter table public.shift_breaks add column if not exists auto_ended boolean not null default false;
alter table public.hour_submissions add column if not exists submitted_by uuid;

-- ---------------------------------------------------------------------
-- 2. Durations to the second: "8h 26m 12s", "2m 03s"
-- ---------------------------------------------------------------------
create or replace function private.duration_text(p_minutes numeric)
returns text
language sql immutable set search_path = ''
as $$
  select case when s >= 3600 then (s / 3600) || 'h ' || lpad(((s % 3600) / 60)::text, 2, '0') || 'm ' || lpad((s % 60)::text, 2, '0') || 's'
              when s >= 60 then (s / 60) || 'm ' || lpad((s % 60)::text, 2, '0') || 's'
              else s || 's' end
    from (select greatest(0, round(coalesce(p_minutes, 0) * 60))::bigint as s) x;
$$;

-- ---------------------------------------------------------------------
-- 3. Lunch ends automatically after the chosen number of minutes
-- ---------------------------------------------------------------------
-- A lunch can never be longer than the limit: ending it later (or clocking out while on lunch) stops it at the limit.
create or replace function private.tg_cap_lunch()
returns trigger
language plpgsql set search_path = ''
as $$
declare v_cs public.company_settings := private.settings();
begin
  if v_cs.auto_end_lunch and new.ended_at is not null and old.ended_at is null
     and new.ended_at > new.started_at + make_interval(mins => v_cs.auto_end_lunch_minutes) then
    new.ended_at := new.started_at + make_interval(mins => v_cs.auto_end_lunch_minutes);
    new.auto_ended := true;
  end if;
  return new;
end;
$$;
drop trigger if exists shift_breaks_cap_lunch on public.shift_breaks;
create trigger shift_breaks_cap_lunch before update of ended_at on public.shift_breaks for each row execute function private.tg_cap_lunch();

-- Ends every lunch that has gone past the limit (at exactly the limit). Returns how many.
create or replace function private.auto_end_lunches()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_n integer;
begin
  if not v_cs.auto_end_lunch then return 0; end if;
  perform set_config('app.audit_action', 'auto_end_lunch', true);
  update public.shift_breaks b
     set ended_at = b.started_at + make_interval(mins => v_cs.auto_end_lunch_minutes), auto_ended = true
   where b.ended_at is null and b.started_at + make_interval(mins => v_cs.auto_end_lunch_minutes) <= now();
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- The app calls this when it opens and while it is open (so it still happens without the schedule below).
create or replace function public.run_auto_end_lunch()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if private.current_employee_id() is null then raise exception 'Access denied' using errcode = '42501'; end if;
  return private.auto_end_lunches();
end;
$$;

-- Every minute (needs Supabase's pg_cron; skipped quietly if it isn't available).
do $$
begin
  create extension if not exists pg_cron with schema pg_catalog;
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-auto-end-lunch';
  perform cron.schedule('shiftora-auto-end-lunch', '* * * * *', 'select private.auto_end_lunches();');
exception when others then
  raise notice 'Schedule not set up (%). Lunches still end automatically whenever the app is open.', sqlerrm;
end $$;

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
  elsif old.ended_at is null and new.ended_at is not null then
    v_min := round(extract(epoch from new.ended_at - new.started_at) / 60);
    if new.auto_ended then
      -- always told, also when it happened as they clocked out or ended lunch late
      perform private.add_notification('lunch', new.employee_id, v_name || '’s lunch ended automatically',
        'After ' || v_min || ' min, at ' || to_char(new.ended_at at time zone (private.settings()).time_zone, 'FMHH12:MI AM')
          || coalesce(' · ' || v_site, ''), 'admin/hours',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'auto', true));
    elsif v_shift.clock_out_pending_at is null and v_shift.clock_out_at is null then
      perform private.add_notification('lunch', new.employee_id, v_name || ' ended lunch',
        v_min || ' min lunch' || coalesce(' · ' || v_site, '')
          || coalesce(case when new.end_street is not null and position(lower(new.end_street) in lower(coalesce(v_site, ''))) = 0 then ' · at ' || new.end_street end, ''), 'admin',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'street', new.end_street));
    end if;
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Alerts: worked time to the second
-- ---------------------------------------------------------------------
create or replace function private.tg_notify_shift()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_name text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_site text := (select label from public.worksites where id = new.worksite_id);
begin
  if tg_op = 'INSERT' then
    if new.clock_out_at is null then
      perform private.add_notification('clock_in', new.employee_id, v_name || ' clocked in',
        v_site || case when new.clock_in_method = 'manual' then ' (site chosen by hand, not confirmed by location)' else '' end,
        'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_in_at));
    end if;
  elsif old.clock_out_at is null and new.clock_out_at is not null then
    perform private.add_notification('clock_out', new.employee_id,
      case when current_setting('app.audit_action', true) = 'admin_clock_out' then v_name || ' was clocked out by an administrator'
           else v_name || ' clocked out' end,
      v_site || ' · worked ' || private.duration_text(new.net_minutes),
      'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_out_at));
    if coalesce(new.location_mismatch, false) then
      perform private.add_notification('location', new.employee_id, v_name || ' clocked out far from where they clocked in',
        'About ' || round(new.clock_out_distance_m)::int || ' m apart. Site: ' || v_site || '.',
        'admin/hours', jsonb_build_object('shift_id', new.id, 'distance_m', new.clock_out_distance_m));
    end if;
  end if;
  return null;
end;
$$;

create or replace function private.tg_notify_submission()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare v_name text := coalesce(private.person_name(new.employee_id), 'An employee');
begin
  if old.shift_count = 0 and new.shift_count > 0 then
    perform private.add_notification(case when new.is_auto then 'auto_submitted' else 'submitted' end, new.employee_id,
      case when new.is_auto then 'Hours auto-submitted for ' || v_name
           when current_setting('timeclock.admin_submit', true) = 'on' then 'Hours submitted for ' || v_name || ' by an administrator'
           else v_name || ' submitted their hours' end,
      private.duration_text(new.net_minutes) || ' · ' || new.shift_count || ' shift' || case when new.shift_count = 1 then '' else 's' end,
      'admin/summary', jsonb_build_object('submission_id', new.id, 'auto', new.is_auto));
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Administrators submit hours for employees
-- ---------------------------------------------------------------------
-- p_employee_ids: the chosen employees; null = everyone who has finished, unsubmitted hours.
create or replace function public.admin_submit_hours(p_employee_ids uuid[] default null, p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   record;
  v_r     jsonb;
  v_out   jsonb := '[]'::jsonb;
  v_note  text := coalesce(nullif(btrim(p_note), ''), 'Submitted by an administrator');
begin
  if length(v_note) > 2000 then raise exception 'Note is too long (2000 characters max).' using errcode = '22023'; end if;
  perform private.auto_end_lunches();
  for v_emp in
    select e.id, coalesce(e.display_name, e.full_name) as name
      from public.employees e
     where (p_employee_ids is null or e.id = any (p_employee_ids))
       and exists (select 1 from public.work_groups g
                    where g.employee_id = e.id and g.status in ('open', 'returned')
                      and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null))
     order by name
  loop
    if exists (select 1 from public.shifts where employee_id = v_emp.id and clock_out_at is null) then
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'on_the_clock');
      continue;
    end if;
    begin
      perform set_config('timeclock.admin_submit', 'on', true);
      v_r := private.submit_hours_for(v_emp.id, gen_random_uuid(), v_note, false);
      perform set_config('timeclock.admin_submit', 'off', true);
      update public.hour_submissions set submitted_by = v_admin where id = (v_r ->> 'id')::uuid;
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'submitted',
        'net_minutes', v_r -> 'net_minutes', 'shift_count', v_r -> 'shift_count', 'estimated_amount', v_r -> 'estimated_amount');
    exception when others then
      perform set_config('timeclock.admin_submit', 'off', true);
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'failed', 'error', sqlerrm);
    end;
  end loop;
  -- chosen people with nothing to submit
  if p_employee_ids is not null then
    v_out := v_out || coalesce((select jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'status', 'nothing'))
      from public.employees e where e.id = any (p_employee_ids)
       and not exists (select 1 from jsonb_array_elements(v_out) x where (x ->> 'employee_id')::uuid = e.id)), '[]'::jsonb);
  end if;
  return jsonb_build_object('results', v_out,
    'submitted', (select count(*) from jsonb_array_elements(v_out) x where x ->> 'status' = 'submitted'),
    'on_the_clock', (select count(*) from jsonb_array_elements(v_out) x where x ->> 'status' = 'on_the_clock'));
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Settings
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
    'backup_auto_delete', 'backup_keep_days', 'brand_color', 'auto_end_lunch', 'auto_end_lunch_minutes'];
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
  if p ?| array['auto_end_lunch', 'auto_end_lunch_minutes'] then perform private.auto_end_lunches(); end if;
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.duration_text(numeric), private.tg_cap_lunch(), private.auto_end_lunches(), private.tg_notify_break(),
  private.tg_notify_shift(), private.tg_notify_submission() from public, anon, authenticated;
revoke all on function public.run_auto_end_lunch(), public.admin_submit_hours(uuid[], text), public.admin_update_settings(jsonb) from public, anon, authenticated;
grant execute on function public.run_auto_end_lunch(), public.admin_submit_hours(uuid[], text), public.admin_update_settings(jsonb) to authenticated;

commit;
