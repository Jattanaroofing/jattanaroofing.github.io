-- =====================================================================
--  SHIFTORA — DATABASE STEP AO: stat holiday pay, and "Paid" without a wage rate
--  Run AFTER step AN. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. Stat holiday pay (All work hours → Stat pay):
--     - BC's statutory holidays are listed for this year and next (you can add your own or remove one).
--     - BC rule: someone employed for 30 days who worked on at least 15 of the 30 days before the holiday
--       gets an average day's pay: their hours (and pay) in those 30 days divided by the days they worked.
--     - Automatic: on the holiday (from 6 AM) Shiftora adds it for the employees you chose, and tells you
--       who got it and who didn't (and why). Or add it yourself for anyone, any amount of hours.
--     - It shows in All work hours as "Stat holiday pay" (hours only, on the holiday's date), is part of
--       Submit hours and Paid like any other hours, and never counts toward overtime.
--  2. Submitted hours can be marked Paid even when the employee has no wage rate (enter the amount you
--     paid, or leave it empty).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Stat holiday pay
-- ---------------------------------------------------------------------
alter table public.worksites drop constraint if exists worksites_source_check;
alter table public.worksites add constraint worksites_source_check check (source in ('device', 'admin', 'employee_manual', 'incator', 'stat'));
alter table public.company_settings add column if not exists stat_pay_auto boolean not null default false;
alter table public.employees add column if not exists stat_pay_auto boolean not null default true;

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind = any (array['clock_in', 'clock_out', 'location', 'request', 'submitted',
  'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense', 'auto_punch', 'confirmed', 'rain', 'weekly', 'incator', 'stat']));

create table if not exists public.stat_holidays (
  holiday_date  date primary key,
  name          text not null check (length(btrim(name)) between 2 and 80),
  is_custom     boolean not null default false,       -- added by you (not one of BC's)
  removed       boolean not null default false,       -- one of BC's that you don't give
  auto_done_at  timestamptz,                          -- when Shiftora added it automatically
  auto_result   jsonb,
  created_at    timestamptz not null default now()
);
alter table public.stat_holidays enable row level security;
drop policy if exists stat_holidays_read on public.stat_holidays;
create policy stat_holidays_read on public.stat_holidays for select to authenticated
  using ((select private.is_admin()) or (select private.is_active_member()));
revoke all on public.stat_holidays from anon, authenticated;
grant select on public.stat_holidays to authenticated;

-- Easter Sunday (for Good Friday)
create or replace function private.easter(p_year int)
returns date
language plpgsql immutable set search_path = ''
as $$
declare a int; b int; c int; d int; e int; f int; g int; h int; i int; k int; l int; m int;
begin
  a := p_year % 19; b := p_year / 100; c := p_year % 100; d := b / 4; e := b % 4; f := (b + 8) / 25; g := (b - f + 1) / 3;
  h := (19 * a + b - d - g + 15) % 30; i := c / 4; k := c % 4; l := (32 + 2 * e + 2 * i - h - k) % 7; m := (a + 11 * h + 22 * l) / 451;
  return make_date(p_year, (h + l - 7 * m + 114) / 31, ((h + l - 7 * m + 114) % 31) + 1);
end;
$$;

-- the n-th weekday of a month (dow: 0 Sunday … 6 Saturday)
create or replace function private.nth_dow(p_year int, p_month int, p_dow int, p_n int)
returns date
language sql immutable set search_path = ''
as $$
  select make_date(p_year, p_month, 1) + ((p_dow - extract(dow from make_date(p_year, p_month, 1))::int + 7) % 7) + 7 * (p_n - 1);
$$;

-- British Columbia's statutory holidays (Employment Standards Act)
create or replace function private.bc_stat_holidays(p_year int)
returns table (holiday_date date, name text)
language sql immutable set search_path = ''
as $$
  values
    (make_date(p_year, 1, 1), 'New Year’s Day'),
    (private.nth_dow(p_year, 2, 1, 3), 'Family Day'),
    (private.easter(p_year) - 2, 'Good Friday'),
    (make_date(p_year, 5, 24) - ((extract(dow from make_date(p_year, 5, 24))::int + 6) % 7), 'Victoria Day'),
    (case when extract(dow from make_date(p_year, 7, 1)) = 0 then make_date(p_year, 7, 2) else make_date(p_year, 7, 1) end, 'Canada Day'),
    (private.nth_dow(p_year, 8, 1, 1), 'B.C. Day'),
    (private.nth_dow(p_year, 9, 1, 1), 'Labour Day'),
    (make_date(p_year, 9, 30), 'National Day for Truth and Reconciliation'),
    (private.nth_dow(p_year, 10, 1, 2), 'Thanksgiving Day'),
    (make_date(p_year, 11, 11), 'Remembrance Day'),
    (make_date(p_year, 12, 25), 'Christmas Day');
$$;

create or replace function private.seed_stat_holidays(p_year int)
returns void
language sql volatile security definer set search_path = ''
as $$
  insert into public.stat_holidays (holiday_date, name)
  select holiday_date, name from private.bc_stat_holidays(p_year)
  on conflict (holiday_date) do nothing;
$$;

select private.seed_stat_holidays(extract(year from now() at time zone time_zone)::int) from public.company_settings where id;
select private.seed_stat_holidays(extract(year from now() at time zone time_zone)::int + 1) from public.company_settings where id;

-- the "Stat holiday pay" line in All work hours (not a place anyone clocks in)
create or replace function private.stat_site()
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare v_id uuid;
begin
  select id into v_id from public.worksites where site_key = 'stat:holiday';
  if v_id is null then
    insert into public.worksites (site_key, label, source, available_for_manual, is_active)
    values ('stat:holiday', 'Stat holiday pay', 'stat', false, true)
    on conflict (site_key) do nothing
    returning id into v_id;
    if v_id is null then select id into v_id from public.worksites where site_key = 'stat:holiday'; end if;
  end if;
  return v_id;
end;
$$;

-- BC rule for one employee and one holiday
create or replace function private.stat_pay_calc(p_emp uuid, p_day date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_from   date := p_day - 30;
  v_to     date := p_day - 1;
  v_start  date;
  v_days   int;
  v_min    numeric;
  v_amt    numeric;
  v_rated  boolean;
  v_emp30  boolean;
  v_ok     boolean;
begin
  -- employed since: the start date on their profile, or else when they were added / first worked
  select coalesce(e.employment_start_date,
                  least((e.created_at at time zone cs.time_zone)::date,
                        (select min(sd.work_date) from public.shift_details sd where sd.employee_id = p_emp and sd.worksite_source is distinct from 'stat')))
    into v_start
    from public.employees e cross join public.company_settings cs where e.id = p_emp and cs.id;
  select count(distinct sd.work_date), coalesce(sum(sd.net_minutes), 0), sum(sd.estimated_amount), coalesce(bool_and(sd.hourly_rate is not null), false)
    into v_days, v_min, v_amt, v_rated
    from public.shift_details sd
   where sd.employee_id = p_emp and not sd.is_active and sd.worksite_source is distinct from 'stat'
     and sd.work_date between v_from and v_to and sd.net_minutes > 0;
  v_emp30 := v_start is not null and v_start <= p_day - 30;
  v_ok := v_emp30 and v_days >= 15;
  return jsonb_build_object(
    'eligible', v_ok, 'employed_30_days', v_emp30, 'days_worked', v_days, 'total_minutes', v_min,
    'avg_minutes', case when v_days > 0 then round(v_min / v_days) end,
    'avg_pay', case when v_days > 0 and v_rated then round(v_amt / v_days, 2) end,
    'from', v_from, 'to', v_to,
    'reason', case when v_ok then format('Worked %s of the 30 days before', v_days)
                   when not v_emp30 then 'Employed less than 30 days before the holiday'
                   else format('Worked %s of the 30 days before (needs 15)', v_days) end);
end;
$$;

-- the stat pay entry already there for this employee and holiday (or null)
create or replace function private.stat_entry(p_emp uuid, p_day date)
returns public.shifts
language sql stable security definer set search_path = ''
as $$
  select s.* from public.shifts s join public.worksites w on w.id = s.worksite_id
   where s.employee_id = p_emp and w.source = 'stat' and s.hours_only and private.local_date(s.clock_in_at) = p_day
   limit 1;
$$;

-- add stat pay: "hours only" on the holiday's date, line "Stat holiday pay"
create or replace function private.add_stat_entry(p_emp uuid, p_day date, p_minutes int, p_why text, p_by uuid, p_request_id uuid)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_site  uuid := private.stat_site();
  v_by    uuid := coalesce(p_by, (select employee_id from public.employee_access where role = 'admin' and status = 'active' order by approved_at limit 1));
  v_in    timestamptz;
  v_group uuid;
  v_id    uuid;
  v_name  text := coalesce((select name from public.stat_holidays where holiday_date = p_day), 'Stat holiday');
begin
  if (private.stat_entry(p_emp, p_day)).id is not null then return null; end if;
  perform private.check_hours_only(p_day, p_minutes);
  v_in := p_day::timestamp at time zone v_cs.time_zone;
  perform set_config('app.audit_action', 'stat_pay', true);
  v_group := private.open_group_for(p_emp, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_at, clock_out_at, lunch_minutes,
                             clock_in_method, clock_in_request_id, source, hours_only)
  values (p_emp, v_group, v_site, v_in, v_in + make_interval(mins => p_minutes), 0, 'admin', coalesce(p_request_id, gen_random_uuid()), 'admin_added', true)
  returning id into v_id;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (v_id, 1, 'admin_add', null,
          jsonb_build_object('hours_only', true, 'work_date', p_day, 'net_minutes', p_minutes, 'clock_in_at', v_in,
                             'clock_out_at', v_in + make_interval(mins => p_minutes), 'lunch_minutes', 0, 'worksite_id', v_site,
                             'work_group_id', v_group, 'stat_holiday', v_name),
          left('Stat holiday pay: ' || v_name || coalesce(' — ' || nullif(btrim(p_why), ''), ''), 1000), v_by);
  perform private.notify_employee(p_emp, 'hours', 'Stat holiday pay added',
    format('%s (%s): %s.', v_name, to_char(p_day, 'Mon DD'), private.hm(p_minutes)), 'hours');
  return v_id;
end;
$$;

-- Admin → All work hours → Stat pay: holidays, who gets it automatically, and the setting
create or replace function public.admin_stat_pay_overview()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_today date := (now() at time zone v_cs.time_zone)::date;
begin
  perform private.seed_stat_holidays(extract(year from v_today)::int);
  perform private.seed_stat_holidays(extract(year from v_today)::int + 1);
  return jsonb_build_object(
    'auto', v_cs.stat_pay_auto, 'today', v_today,
    'holidays', (select coalesce(jsonb_agg(jsonb_build_object('date', h.holiday_date, 'name', h.name, 'is_custom', h.is_custom, 'removed', h.removed,
                                                              'auto_done_at', h.auto_done_at, 'auto_result', h.auto_result,
                                                              'given', (select count(*) from public.shifts s join public.worksites w on w.id = s.worksite_id
                                                                         where w.source = 'stat' and s.hours_only and private.local_date(s.clock_in_at) = h.holiday_date))
                                           order by h.holiday_date), '[]'::jsonb)
                   from public.stat_holidays h where h.holiday_date between v_today - 366 and v_today + 400),
    'employees', (select coalesce(jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'auto', e.stat_pay_auto)
                                            order by coalesce(e.display_name, e.full_name)), '[]'::jsonb)
                    from public.employees e join public.employee_access a on a.employee_id = e.id where a.status = 'active'));
end;
$$;

-- who qualifies for one holiday (BC rule), and who already has it
create or replace function public.admin_stat_pay_preview(p_day date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
begin
  return (select coalesce(jsonb_agg(x order by x ->> 'name'), '[]'::jsonb) from (
    select private.stat_pay_calc(e.id, p_day) || jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'auto', e.stat_pay_auto,
             'given_minutes', (private.stat_entry(e.id, p_day)).net_minutes, 'given_shift_id', (private.stat_entry(e.id, p_day)).id) as x
      from public.employees e join public.employee_access a on a.employee_id = e.id where a.status = 'active') t);
end;
$$;

create or replace function public.admin_add_stat_pay(p_employee_id uuid, p_day date, p_minutes int, p_note text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_id    uuid;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select id into v_id from public.shifts where clock_in_request_id = p_request_id;
  if found then return private.shift_json(v_id) || jsonb_build_object('repeated_request', true); end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  if p_day > private.local_date(now()) then
    raise exception 'Stat pay can be added on the holiday or after it, not before.' using errcode = '22023';
  end if;
  if (private.stat_entry(p_employee_id, p_day)).id is not null then
    raise exception '% already has stat pay for this day. Change it in All work hours.',
      (select coalesce(display_name, full_name) from public.employees where id = p_employee_id) using errcode = 'P0001';
  end if;
  v_id := private.add_stat_entry(p_employee_id, p_day, p_minutes, coalesce(nullif(btrim(p_note), ''), 'added by an administrator'), v_admin, p_request_id);
  return private.shift_json(v_id);
end;
$$;

create or replace function public.admin_set_stat_pay_auto(p_employee_id uuid, p_on boolean)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_set_stat_pay_auto', true);
  update public.employees set stat_pay_auto = coalesce(p_on, true) where id = p_employee_id;
  if not found then raise exception 'Employee not found' using errcode = 'P0002'; end if;
end;
$$;

-- add your own holiday (for example Boxing Day), rename one, or stop giving one of BC's
create or replace function public.admin_save_stat_holiday(p_day date, p_name text, p_removed boolean default false)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_day is null then raise exception 'Choose a date' using errcode = '22023'; end if;
  if length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'Enter the holiday’s name' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_save_stat_holiday', true);
  insert into public.stat_holidays (holiday_date, name, is_custom, removed)
  values (p_day, btrim(p_name), not exists (select 1 from private.bc_stat_holidays(extract(year from p_day)::int) b where b.holiday_date = p_day), coalesce(p_removed, false))
  on conflict (holiday_date) do update set name = excluded.name, removed = excluded.removed;
end;
$$;

create or replace function public.admin_delete_stat_holiday(p_day date)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_delete_stat_holiday', true);
  delete from public.stat_holidays where holiday_date = p_day and is_custom;                 -- your own: gone
  update public.stat_holidays set removed = true where holiday_date = p_day and not is_custom;   -- BC's: hidden (comes back with Restore)
end;
$$;

-- automatic stat pay: on the holiday from 6 AM (or up to a week later if Shiftora was off), once per holiday
create or replace function private.stat_pay_tick()
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_local timestamp := now() at time zone v_cs.time_zone;
  hol     public.stat_holidays;
  e       record;
  c       jsonb;
  v_res   jsonb;
  v_got   text[];
  v_not   text[];
begin
  if not v_cs.stat_pay_auto then return; end if;
  perform private.seed_stat_holidays(extract(year from v_local)::int);
  for hol in select * from public.stat_holidays
              where not removed and auto_done_at is null
                and holiday_date between v_local::date - 7 and v_local::date
                and (holiday_date < v_local::date or v_local::time >= time '06:00')
              order by holiday_date loop
    v_res := '[]'::jsonb; v_got := '{}'; v_not := '{}';
    for e in select em.id, coalesce(em.display_name, em.full_name) as name
               from public.employees em join public.employee_access a on a.employee_id = em.id
              where a.status = 'active' and em.stat_pay_auto order by 2 loop
      c := private.stat_pay_calc(e.id, hol.holiday_date);
      if (private.stat_entry(e.id, hol.holiday_date)).id is not null then
        v_res := v_res || jsonb_build_array(jsonb_build_object('name', e.name, 'result', 'already had it'));
      elsif (c ->> 'eligible')::boolean and coalesce((c ->> 'avg_minutes')::int, 0) > 0 then
        perform private.add_stat_entry(e.id, hol.holiday_date, (c ->> 'avg_minutes')::int, 'added automatically (BC rule: ' || (c ->> 'reason') || ')', null, null);
        v_res := v_res || jsonb_build_array(jsonb_build_object('name', e.name, 'result', 'added', 'minutes', (c ->> 'avg_minutes')::int));
        v_got := v_got || (e.name || ' ' || private.hm((c ->> 'avg_minutes')::numeric));
      else
        v_res := v_res || jsonb_build_array(jsonb_build_object('name', e.name, 'result', 'not eligible', 'reason', c ->> 'reason'));
        v_not := v_not || (e.name || ' (' || lower(c ->> 'reason') || ')');
      end if;
    end loop;
    update public.stat_holidays set auto_done_at = now(), auto_result = v_res where holiday_date = hol.holiday_date;
    perform private.add_notification('stat', null, 'Stat holiday pay: ' || hol.name,
      concat_ws(' ', case when cardinality(v_got) > 0 then 'Added for ' || array_to_string(v_got, ', ') || '.' else 'Nobody qualified this time.' end,
                case when cardinality(v_not) > 0 then 'Not added: ' || array_to_string(v_not, '; ') || '.' end,
                'Change it in All work hours → Stat pay.'),
      'admin/hours', jsonb_build_object('holiday', hol.holiday_date));
  end loop;
end;
$$;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-stat-pay';
  perform cron.schedule('shiftora-stat-pay', '7 * * * *', 'select private.stat_pay_tick();');
exception when others then
  raise notice 'Automatic stat pay could not be scheduled (%). You can still add it in All work hours → Stat pay.', sqlerrm;
end $$;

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
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily', 'stat_pay_auto'];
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

-- stat holiday pay is paid at the regular rate and never counts toward overtime
create or replace function public.daily_hours(p_from date, p_to date, p_employee_id uuid default null)
returns table (
  employee_id uuid, employee_number integer, full_name text, work_date date, week_start date,
  shift_count bigint, worksites text, first_clock_in timestamptz, last_clock_out timestamptz,
  lunch_minutes bigint, net_minutes numeric, regular_minutes numeric, overtime_minutes numeric,
  double_time_minutes numeric, hourly_rate numeric, estimated_amount numeric, missing_rate boolean
)
language sql stable security invoker set search_path = ''
as $$
  with cs as (select * from public.company_settings where id),
  d as (
    select sd.employee_id, sd.employee_number, sd.full_name, sd.work_date,
           count(*) as shift_count, string_agg(distinct sd.worksite_label, '; ') as worksites,
           min(sd.clock_in_at) as first_in, max(sd.clock_out_at) as last_out,
           sum(sd.lunch_minutes)::bigint as lunch, sum(sd.net_minutes) as net,
           coalesce(sum(sd.net_minutes) filter (where sd.worksite_source = 'stat'), 0) as stat,   -- stat holiday pay: paid, but not time worked
           max(sd.hourly_rate) as rate, bool_or(sd.hourly_rate is null) as missing
    from public.shift_details sd
    where not sd.is_active
      and sd.work_date between p_from - 6 and p_to
      and (p_employee_id is null or sd.employee_id = p_employee_id)
    group by sd.employee_id, sd.employee_number, sd.full_name, sd.work_date),
  t as (
    select d.*, cs.overtime_enabled as oe, cs.daily_ot_after_hours * 60 as dot, cs.daily_dt_after_hours * 60 as ddt,
           cs.weekly_ot_after_hours * 60 as wot, cs.ot_multiplier as om, cs.dt_multiplier as dm,
           d.work_date - ((extract(dow from d.work_date)::int - cs.week_starts_on + 7) % 7) as wk
    from d cross join cs),
  u as (
    select t.*,
           case when oe then least(net - stat, dot) else net - stat end                    as reg0,
           case when oe then greatest(0, least(net - stat, ddt) - dot) else 0 end         as ot0,
           case when oe then greatest(0, net - stat - ddt) else 0 end                     as dt0
    from t),
  w as (
    select u.*, sum(reg0) over (partition by u.employee_id, wk order by work_date) as cum from u),
  f as (
    select w.*, case when oe then greatest(0, cum - wot) - greatest(0, cum - reg0 - wot) else 0 end as wex from w)
  select f.employee_id, f.employee_number, f.full_name, f.work_date, f.wk, f.shift_count, f.worksites,
         f.first_in, f.last_out, f.lunch, f.net,
         f.reg0 - f.wex + f.stat, f.ot0 + f.wex, f.dt0, f.rate,
         round(((f.reg0 - f.wex + f.stat) * coalesce(f.rate, 0) + (f.ot0 + f.wex) * coalesce(f.rate, 0) * f.om
                + f.dt0 * coalesce(f.rate, 0) * f.dm) / 60.0, 2),
         f.missing
  from f
  where f.work_date between p_from and p_to
  order by f.employee_number, f.work_date;
$$;

-- ---------------------------------------------------------------------
-- 2. "Paid" without a wage rate
-- ---------------------------------------------------------------------
-- Like "Mark as paid", but also for hours where the employee has no wage rate: those are approved with the
-- amount you paid (shared by hours), or with no amount if you leave it empty.
create or replace function public.admin_mark_hours_paid(p_submission_id uuid, p_paid_on date, p_method text, p_reference text,
                                                        p_note text, p_request_id uuid, p_amount numeric)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_sub   public.hour_submissions;
  v_rep   public.reports;
  v_t     jsonb;
  v_rated numeric := 0;
  v_mins  numeric := 0;
  v_n     int := 0;
  v_i     int := 0;
  v_left  numeric;
  v_given numeric := 0;
  v_share numeric;
  v_note  text := coalesce(nullif(btrim(p_note), ''), 'Paid without a wage rate in Shiftora');
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  if p_amount is not null and p_amount < 0 then raise exception 'The amount can’t be negative' using errcode = '22023'; end if;
  select * into v_sub from public.hour_submissions where id = p_submission_id for update;
  if not found then raise exception 'Submitted hours not found' using errcode = 'P0002'; end if;
  if v_sub.paid_request_id = p_request_id then return to_jsonb(v_sub) || jsonb_build_object('repeated_request', true); end if;
  if v_sub.status = 'paid' then raise exception 'These hours are already marked as paid.' using errcode = 'P0001'; end if;
  if exists (select 1 from public.reports where submission_id = v_sub.id and status = 'returned') then
    raise exception 'Some of these hours were returned for review. They must be resubmitted before they can be paid.' using errcode = 'P0001';
  end if;
  -- what the hours with a rate come to, and the minutes of the ones without
  for v_rep in select * from public.reports where submission_id = v_sub.id loop
    v_t := private.group_totals(v_rep.work_group_id);
    if coalesce((v_t ->> 'missing_rate')::boolean, false) and v_rep.status in ('submitted', 'under_review') then
      v_n := v_n + 1; v_mins := v_mins + coalesce((v_t ->> 'net_minutes')::numeric, 0);
    else
      v_rated := v_rated + coalesce(v_rep.approved_amount, (v_t ->> 'estimated_amount')::numeric, 0);
    end if;
  end loop;
  v_left := greatest(coalesce(p_amount, 0) - v_rated, 0);
  for v_rep in select * from public.reports where submission_id = v_sub.id and status in ('submitted', 'under_review') order by submitted_at, id loop
    v_t := private.group_totals(v_rep.work_group_id);
    if coalesce((v_t ->> 'missing_rate')::boolean, false) then
      v_i := v_i + 1;
      v_share := case when p_amount is null then 0
                      when v_i = v_n then v_left - v_given
                      when v_mins > 0 then round(v_left * coalesce((v_t ->> 'net_minutes')::numeric, 0) / v_mins, 2)
                      else 0 end;
      v_given := v_given + v_share;
      perform public.admin_review_report(v_rep.id, 'approve', v_note, greatest(v_share, 0));
    end if;
  end loop;
  select * into v_sub from public.hour_submissions where id = p_submission_id;
  if v_sub.status = 'paid' then
    -- nothing left to pay (no amount entered): just record the payment details
    if p_paid_on is null or p_paid_on > private.local_date(now()) then
      raise exception 'Enter the actual payment date (not in the future)' using errcode = '22023';
    end if;
    perform set_config('app.audit_action', 'admin_mark_submission_paid', true);
    update public.hour_submissions
       set paid_at = now(), paid_by = v_admin, paid_on = p_paid_on, payment_method = nullif(btrim(p_method), ''),
           payment_reference = nullif(btrim(p_reference), ''), paid_request_id = p_request_id
     where id = v_sub.id
    returning * into v_sub;
    return to_jsonb(v_sub) || jsonb_build_object('paid_now', 0, 'without_rate', v_n);
  end if;
  return public.admin_mark_submission_paid(p_submission_id, p_paid_on, p_method, p_reference, p_note, p_request_id)
         || jsonb_build_object('without_rate', v_n);
end;
$$;

revoke all on function private.easter(int), private.nth_dow(int, int, int, int), private.bc_stat_holidays(int), private.seed_stat_holidays(int),
  private.stat_site(), private.stat_pay_calc(uuid, date), private.stat_entry(uuid, date), private.add_stat_entry(uuid, date, int, text, uuid, uuid),
  private.stat_pay_tick() from public, anon, authenticated;
revoke all on function public.admin_stat_pay_overview(), public.admin_stat_pay_preview(date), public.admin_add_stat_pay(uuid, date, int, text, uuid),
  public.admin_set_stat_pay_auto(uuid, boolean), public.admin_save_stat_holiday(date, text, boolean), public.admin_delete_stat_holiday(date),
  public.admin_mark_hours_paid(uuid, date, text, text, text, uuid, numeric) from public, anon;
grant execute on function public.admin_stat_pay_overview(), public.admin_stat_pay_preview(date), public.admin_add_stat_pay(uuid, date, int, text, uuid),
  public.admin_set_stat_pay_auto(uuid, boolean), public.admin_save_stat_holiday(date, text, boolean), public.admin_delete_stat_holiday(date),
  public.admin_mark_hours_paid(uuid, date, text, text, text, uuid, numeric) to authenticated;

commit;

notify pgrst, 'reload schema';
