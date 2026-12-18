-- =====================================================================
--  SHIFTORA — DATABASE STEP AT: lunch and clock-out together
--  Run AFTER step AS. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  When two people work at the same job site and one starts lunch, someone else at that site who starts lunch
--  within 5 minutes after them gets the same lunch start time. Clocking out works the same way: clocking out
--  within 5 minutes after a coworker at the same site uses that coworker's clock-out time.
--  - Example: Sam starts lunch at 4:33 PM; Dil taps Start lunch at 4:36 PM at the same site → Dil's lunch starts 4:33 PM.
--  - Only the earlier time is used (never a later one), and only for taps on the phone, Ask Shiftora, or an
--    administrator's Clock out / Start lunch buttons. Editing a shift by hand is never changed.
--  - Employees aren't told. The time actually tapped is kept, and administrators see in the shift details whose
--    time was used.
--  - Admin settings -> Clock-out and lunch: turn each one on or off, and set the minutes (1 to 30, 5 to start).
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. When it finishes, Supabase shows
--  "Success. No rows returned".
-- =====================================================================
begin;

alter table public.company_settings add column if not exists match_lunch boolean not null default true;
alter table public.company_settings add column if not exists match_clock_out boolean not null default true;
alter table public.company_settings add column if not exists match_minutes integer not null default 5;
alter table public.company_settings drop constraint if exists company_settings_match_minutes;
alter table public.company_settings add constraint company_settings_match_minutes check (match_minutes between 1 and 30);

-- the time actually tapped, and whose time was used
alter table public.shift_breaks add column if not exists start_pressed_at timestamptz;
alter table public.shift_breaks add column if not exists start_matched_to uuid references public.employees(id) on delete set null;
alter table public.shift_breaks add column if not exists start_matched_name text;
alter table public.shifts add column if not exists clock_out_pressed_at timestamptz;
alter table public.shifts add column if not exists clock_out_matched_to uuid references public.employees(id) on delete set null;
alter table public.shifts add column if not exists clock_out_matched_name text;

-- Lunch: a coworker at the same site started lunch up to N minutes earlier → use their start time
create or replace function private.tg_match_lunch()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_act   text := coalesce(current_setting('app.audit_action', true), '');
  v_site  uuid;
  v_in    timestamptz;
  v_floor timestamptz;
  v_at    timestamptz;
  v_who   uuid;
begin
  if tg_op = 'UPDATE' then
    -- the start time was changed afterwards (by hand): it's no longer a matched time
    if new.started_at is distinct from old.started_at and new.start_matched_to is not distinct from old.start_matched_to then
      new.start_pressed_at := null; new.start_matched_to := null; new.start_matched_name := null;
    end if;
    return new;
  end if;
  if not coalesce(v_cs.match_lunch, false) or v_act not in ('start_lunch', 'admin_start_lunch') or new.ended_at is not null then
    return new;
  end if;
  select s.worksite_id, s.clock_in_at into v_site, v_in from public.shifts s where s.id = new.shift_id;
  -- never before the clock-in, or before the end of an earlier lunch on this shift
  v_floor := greatest(v_in, (select max(b.ended_at) from public.shift_breaks b where b.shift_id = new.shift_id));
  select b.started_at, b.employee_id into v_at, v_who
    from public.shift_breaks b
    join public.shifts s on s.id = b.shift_id
   where s.worksite_id = v_site and b.employee_id <> new.employee_id and not coalesce(s.hours_only, false)
     and b.started_at >= new.started_at - make_interval(mins => v_cs.match_minutes)
     and b.started_at < new.started_at
   order by b.started_at
   limit 1;
  if v_at is not null and v_at >= v_floor then
    new.start_pressed_at   := new.started_at;
    new.started_at         := v_at;
    new.start_matched_to   := v_who;
    new.start_matched_name := split_part(coalesce(private.person_name(v_who), 'a coworker'), ' ', 1);
  end if;
  return new;
end;
$$;
drop trigger if exists shift_breaks_a_match on public.shift_breaks;
create trigger shift_breaks_a_match before insert or update of started_at on public.shift_breaks
  for each row execute function private.tg_match_lunch();

-- Clock-out: a coworker at the same site clocked out up to N minutes earlier → use their clock-out time.
-- On the phone the time is fixed when "Clock out" is tapped (step 1), so it's matched then.
create or replace function private.tg_match_clock_out()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_act   text := coalesce(current_setting('app.audit_action', true), '');
  v_t     timestamptz;
  v_floor timestamptz;
  v_at    timestamptz;
  v_who   uuid;
  v_step1 boolean;
begin
  if old.clock_out_pending_at is not null and new.clock_out_pending_at is null and new.clock_out_at is null then
    -- "Keep working": the clock-out was cancelled
    new.clock_out_pressed_at := null; new.clock_out_matched_to := null; new.clock_out_matched_name := null;
    return new;
  end if;
  if old.clock_out_at is not null and new.clock_out_at is distinct from old.clock_out_at
     and new.clock_out_matched_to is not distinct from old.clock_out_matched_to then
    -- the clock-out was changed afterwards (by hand): it's no longer a matched time
    new.clock_out_pressed_at := null; new.clock_out_matched_to := null; new.clock_out_matched_name := null;
    return new;
  end if;
  if not coalesce(v_cs.match_clock_out, false) or coalesce(new.hours_only, false) then return new; end if;
  if old.clock_out_pending_at is null and new.clock_out_pending_at is not null and new.clock_out_at is null
     and v_act = 'begin_clock_out' then
    v_t := new.clock_out_pending_at; v_step1 := true;
  elsif old.clock_out_at is null and new.clock_out_at is not null and old.clock_out_pending_at is null
     and v_act in ('clock_out', 'admin_clock_out') then
    v_t := new.clock_out_at; v_step1 := false;
  else
    return new;
  end if;
  -- never before the clock-in, the start of a lunch, or the end of a lunch on this shift
  v_floor := (select max(greatest(b.started_at, coalesce(b.ended_at, b.started_at))) from public.shift_breaks b where b.shift_id = new.id);
  select coalesce(s.clock_out_at, s.clock_out_pending_at), s.employee_id into v_at, v_who
    from public.shifts s
   where s.worksite_id = new.worksite_id and s.employee_id <> new.employee_id and not coalesce(s.hours_only, false)
     and coalesce(s.clock_out_at, s.clock_out_pending_at) >= v_t - make_interval(mins => v_cs.match_minutes)
     and coalesce(s.clock_out_at, s.clock_out_pending_at) < v_t
   order by 1
   limit 1;
  if v_at is null or v_at <= new.clock_in_at or (v_floor is not null and v_at < v_floor) then return new; end if;
  new.clock_out_pressed_at   := v_t;
  new.clock_out_matched_to   := v_who;
  new.clock_out_matched_name := split_part(coalesce(private.person_name(v_who), 'a coworker'), ' ', 1);
  if v_step1 then new.clock_out_pending_at := v_at; else new.clock_out_at := v_at; end if;
  return new;
end;
$$;
drop trigger if exists shifts_match_out on public.shifts;
create trigger shifts_match_out before update of clock_out_at, clock_out_pending_at on public.shifts
  for each row execute function private.tg_match_clock_out();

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
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily', 'stat_pay_auto', 'stat_notice', 'stat_notice_days', 'ask_learning', 'auto_paystubs',
    'match_lunch', 'match_clock_out', 'match_minutes'];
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
  if p ?| array['stat_notice', 'stat_notice_days'] then perform private.stat_notice_tick(); end if;
  -- old employee records are deleted with the daily clean-up (or "Clean up now"), never the moment a setting changes
end;
$function$;

revoke all on function private.tg_match_lunch(), private.tg_match_clock_out() from public, anon, authenticated;

commit;

notify pgrst, 'reload schema';
