-- =====================================================================
--  SHIFTORA — DATABASE STEP AN: daily IncAtor look on/off, and admins clock in / start lunch / end lunch for employees
--  Run AFTER step AM. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. "Look at IncAtor's jobs every day" can be turned off. Jobs IncAtor sends straight away (a work order
--     you upload, a job you create, Auto Import from Gmail), "Look now", Snapora and everything else IncAtor
--     asks for keep working.
--  2. Administrators can clock an employee in (at a job site from the list, or a name typed in), start their
--     lunch and end it. Each one is saved in the shift's history with the administrator's name, and the
--     employee gets an alert.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Daily IncAtor look on/off
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists incator_daily boolean not null default true;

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
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily'];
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
  v_due   timestamp;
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
  -- (step AL) "done" means done at or after today's time, so moving the time later in the day still gets a look at the new time;
  -- a "Look now" never counts as the daily look
  -- (step AN) only when the daily look is on: jobs IncAtor sends straight away don't depend on it
  if v_cs.incator_sites and v_cs.incator_daily then
    v_due := v_local::date + v_cs.incator_time;
    -- linked to IncAtor's server (step AJ): ask it for the latest addresses 20 minutes before the time
    -- (or right away, if the time was moved to earlier than now and today's look hasn't run yet)
    if exists (select 1 from private.incator_link)
       and v_local >= v_due - interval '20 minutes'
       and coalesce((select incator_daily_at at time zone v_cs.time_zone from private.smart_state where id), '-infinity') < v_due
       and (select incator_ask_at is null or incator_ask_at <= coalesce(incator_daily_at, '-infinity')     -- not asked since the last daily look
                   or incator_ask_at at time zone v_cs.time_zone < v_due - interval '20 minutes'
              from private.smart_state where id) then
      update private.smart_state set incator_req_on = v_local::date, incator_ask_at = now() where id;
      perform private.incator_fetch();
    end if;
    if v_local >= v_due
       and coalesce((select incator_daily_at at time zone v_cs.time_zone from private.smart_state where id), '-infinity') < v_due
       and private.incator_collect() <> 'waiting' then
      update private.smart_state set incator_checked_on = v_local::date, incator_daily_at = now() where id;
      perform private.incator_check(false);
    end if;
  end if;
  delete from private.rain_checks where for_date < v_local::date - 30;
end;
$function$;

revoke all on function private.smart_tick() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Administrators clock in, start lunch and end lunch for an employee
-- ---------------------------------------------------------------------
alter table public.shift_revisions drop constraint if exists shift_revisions_change_kind_check;
alter table public.shift_revisions add constraint shift_revisions_change_kind_check
  check (change_kind in ('admin_edit', 'admin_add', 'worksite_change', 'admin_clock_out', 'admin_clock_in', 'admin_start_lunch', 'admin_end_lunch'));

-- the administrator's first name, for the employee's alert
create or replace function private.admin_first_name(p_admin uuid)
returns text
language sql stable security definer set search_path = ''
as $$
  select coalesce(nullif(btrim(e.preferred_name), ''), nullif(split_part(btrim(e.full_name), ' ', 1), ''), 'Your administrator') from public.employees e where e.id = p_admin;
$$;

create or replace function private.shift_snapshot(p_shift uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('clock_in_at', s.clock_in_at, 'clock_out_at', s.clock_out_at, 'lunch_minutes', s.lunch_minutes,
                            'worksite_id', s.worksite_id, 'work_group_id', s.work_group_id,
                            'lunch_started_at', (select max(b.started_at) from public.shift_breaks b where b.shift_id = s.id),
                            'on_lunch', exists (select 1 from public.shift_breaks b where b.shift_id = s.id and b.ended_at is null))
    from public.shifts s where s.id = p_shift;
$$;

create or replace function public.admin_clock_in(p_employee_id uuid, p_worksite_id uuid, p_custom_label text, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_shift public.shifts;
  v_site  uuid;
  v_label text;
  v_key   text;
  v_group uuid;
  v_name  text;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select e.full_name into v_name from public.employees e join public.employee_access a on a.employee_id = e.id
   where e.id = p_employee_id and a.status = 'active';
  if v_name is null then raise exception 'That employee isn’t active.' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_employee_id::text, 0));
  select * into v_shift from public.shifts where clock_in_request_id = p_request_id;
  if found then return private.shift_json(v_shift.id) || jsonb_build_object('repeated_request', true); end if;
  if exists (select 1 from public.shifts where employee_id = p_employee_id and clock_out_at is null) then
    raise exception '% is already clocked in.', v_name using errcode = 'P0001', hint = 'ALREADY_CLOCKED_IN';
  end if;
  if p_worksite_id is not null then
    select id, label into v_site, v_label from public.worksites where id = p_worksite_id;
    if v_site is null then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  elsif length(btrim(coalesce(p_custom_label, ''))) between 2 and 120 then
    v_label := btrim(regexp_replace(p_custom_label, '\s+', ' ', 'g'));
    v_key := 'manual:' || lower(v_label);
    insert into public.worksites (site_key, label, source, created_by) values (v_key, v_label, 'admin', v_admin)
    on conflict (site_key) do nothing;
    select id into v_site from public.worksites where site_key = v_key;
  else
    raise exception 'Choose a job site or type one in.' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_clock_in', true);
  update public.worksites set is_active = true where id = v_site and not is_active;   -- working at a Completed site again makes it Active
  v_group := private.open_group_for(p_employee_id, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_method, clock_in_request_id, source)
  values (p_employee_id, v_group, v_site, 'admin', p_request_id, 'employee')
  returning * into v_shift;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (v_shift.id, 1, 'admin_clock_in', null, private.shift_snapshot(v_shift.id),
          coalesce(nullif(btrim(p_reason), ''), 'Clocked in by an administrator'), v_admin);
  perform private.notify_employee(p_employee_id, 'hours', private.admin_first_name(v_admin) || ' clocked you in',
    format('At %s, %s.', v_label, to_char(now() at time zone (private.settings()).time_zone, 'FMHH12:MI AM')), 'home');
  return private.shift_json(v_shift.id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another recorded shift for %.', v_name using errcode = '23P01';
end;
$$;

create or replace function public.admin_start_lunch(p_shift_id uuid, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid;
  v_shift public.shifts;
  v_b     public.shift_breaks;
  v_old   jsonb;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select employee_id into v_emp from public.shifts where id = p_shift_id;
  if v_emp is null then raise exception 'Shift not found' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_emp::text, 0));
  select * into v_b from public.shift_breaks where start_request_id = p_request_id;
  if found then return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true); end if;
  select * into v_shift from public.shifts where id = p_shift_id for update;
  if v_shift.clock_out_at is not null then raise exception 'This shift is already clocked out.' using errcode = 'P0001'; end if;
  if v_shift.clock_out_pending_at is not null then
    raise exception 'They’re clocking out. Finish or cancel the clock-out first.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.shift_breaks where shift_id = p_shift_id and ended_at is null) then
    raise exception 'Already on lunch.' using errcode = 'P0001';
  end if;
  v_old := private.shift_snapshot(p_shift_id);
  perform set_config('app.audit_action', 'admin_start_lunch', true);
  insert into public.shift_breaks (shift_id, employee_id, start_request_id) values (p_shift_id, v_emp, p_request_id);
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (p_shift_id, coalesce((select max(revision_no) from public.shift_revisions where shift_id = p_shift_id), 0) + 1,
          'admin_start_lunch', v_old, private.shift_snapshot(p_shift_id), 'Lunch started by an administrator', v_admin);
  perform private.notify_employee(v_emp, 'hours', private.admin_first_name(v_admin) || ' started your lunch',
    format('At %s. Tap End lunch when you’re back.', to_char(now() at time zone (private.settings()).time_zone, 'FMHH12:MI AM')), 'home');
  return private.shift_json(p_shift_id);
end;
$$;

create or replace function public.admin_end_lunch(p_shift_id uuid, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid;
  v_shift public.shifts;
  v_b     public.shift_breaks;
  v_old   jsonb;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select employee_id into v_emp from public.shifts where id = p_shift_id;
  if v_emp is null then raise exception 'Shift not found' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_emp::text, 0));
  select * into v_b from public.shift_breaks where end_request_id = p_request_id;
  if found then return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true); end if;
  select * into v_shift from public.shifts where id = p_shift_id for update;
  if v_shift.clock_out_at is not null then raise exception 'This shift is already clocked out.' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.shift_breaks where shift_id = p_shift_id and ended_at is null) then
    raise exception 'Not on lunch.' using errcode = 'P0001';
  end if;
  v_old := private.shift_snapshot(p_shift_id);
  perform set_config('app.audit_action', 'admin_end_lunch', true);
  update public.shift_breaks set ended_at = now(), end_request_id = p_request_id where shift_id = p_shift_id and ended_at is null;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (p_shift_id, coalesce((select max(revision_no) from public.shift_revisions where shift_id = p_shift_id), 0) + 1,
          'admin_end_lunch', v_old, private.shift_snapshot(p_shift_id), 'Lunch ended by an administrator', v_admin);
  perform private.notify_employee(v_emp, 'hours', private.admin_first_name(v_admin) || ' ended your lunch',
    format('At %s.', to_char(now() at time zone (private.settings()).time_zone, 'FMHH12:MI AM')), 'home');
  return private.shift_json(p_shift_id);
end;
$$;

revoke all on function private.admin_first_name(uuid), private.shift_snapshot(uuid) from public, anon, authenticated;
revoke all on function public.admin_clock_in(uuid, uuid, text, text, uuid), public.admin_start_lunch(uuid, uuid), public.admin_end_lunch(uuid, uuid) from public, anon;
grant execute on function public.admin_clock_in(uuid, uuid, text, text, uuid), public.admin_start_lunch(uuid, uuid), public.admin_end_lunch(uuid, uuid) to authenticated;

commit;

notify pgrst, 'reload schema';
