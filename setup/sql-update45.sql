-- =====================================================================
--  SHIFTORA — DATABASE STEP AS: a pay stub is made automatically when hours are submitted
--  Run AFTER step AR. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  When hours are submitted (by the employee, by an administrator, or by Automatic Submit hours), Shiftora makes the
--  pay stub for them right away: regular hours, overtime, double time and stat holiday pay at the wage rate, with the
--  year-to-date totals. The employee gets an alert and sees it in Earnings & payments; you see it in Summary → Pay stubs.
--  - Deductions (income tax, CPP, EI) aren't worked out by Shiftora: the automatic stub shows none. To add them, cancel it
--    and make a new one with the deductions (Summary → Pay stubs → New pay stub).
--  - Someone without a wage rate gets no automatic stub (make one by hand).
--  - Hours sent back for review, or put back to not submitted: the automatic stub is cancelled. When they're submitted
--    again, a new one is made. Part of the hours taken out: a new stub for the rest.
--  - Turn it off in Admin settings → Wages and overtime.
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. When it finishes, Supabase shows
--  "Success. No rows returned".
-- =====================================================================
begin;

alter table public.company_settings add column if not exists auto_paystubs boolean not null default true;
alter table public.paystubs add column if not exists submission_id uuid;
alter table public.paystubs add column if not exists is_auto boolean not null default false;
create unique index if not exists paystubs_submission_uq on public.paystubs (submission_id) where submission_id is not null and voided_at is null;

-- year to date: every pay stub of this person paid in the same year, up to this one (as when saving one by hand)
create or replace function private.paystub_ytd(p_emp uuid, p_pay date)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
           'gross', coalesce(sum(s.gross), 0), 'deductions', coalesce(sum(s.total_deductions), 0), 'net', coalesce(sum(s.net), 0),
           'by_deduction', coalesce((select jsonb_object_agg(k.label, k.total) from (
               select d ->> 'label' as label, sum((d ->> 'amount')::numeric) as total
                 from public.paystubs s2, jsonb_array_elements(s2.deductions) d
                where s2.employee_id = p_emp and s2.voided_at is null and extract(year from s2.pay_date) = extract(year from p_pay) and s2.pay_date <= p_pay
                group by d ->> 'label') k), '{}'::jsonb))
    from public.paystubs s
   where s.employee_id = p_emp and s.voided_at is null and extract(year from s.pay_date) = extract(year from p_pay) and s.pay_date <= p_pay;
$$;

-- the pay stub for one submission of hours
create or replace function private.auto_paystub(p_submission uuid)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_e     public.employees;
  v_dates date[];
  v_earn  jsonb;
  v_gross numeric;
  v_pay   date := private.local_date(now());
  v_row   public.paystubs;
  v_x     text;
begin
  if not coalesce(v_cs.auto_paystubs, true) then return null; end if;
  select * into v_sub from public.hour_submissions where id = p_submission;
  if v_sub.id is null or v_sub.period_start is null then return null; end if;
  if exists (select 1 from public.paystubs where submission_id = p_submission and voided_at is null) then return null; end if;
  select * into v_e from public.employees where id = v_sub.employee_id;
  if v_e.id is null then return null; end if;
  -- the days with hours in this submission
  select array_agg(distinct private.local_date(s.clock_in_at)) into v_dates
    from public.shifts s
   where s.clock_out_at is not null
     and s.work_group_id in (select r.work_group_id from public.reports r where r.submission_id = p_submission);
  if v_dates is null then return null; end if;
  -- someone without a wage rate: no automatic stub
  if exists (select 1 from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
              where d.work_date = any (v_dates) and (d.missing_rate or d.hourly_rate is null)) then return null; end if;
  v_x := trim(trailing '.' from trim(trailing '0' from to_char(v_cs.ot_multiplier, 'FM990.00')));
  with d as (
    select d.work_date, d.hourly_rate as rate, d.regular_minutes, d.overtime_minutes, d.double_time_minutes,
           coalesce((select sum(sd.net_minutes) from public.shift_details sd
                      where sd.employee_id = v_sub.employee_id and sd.work_date = d.work_date and not sd.is_active and sd.worksite_source = 'stat'), 0) as stat
      from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
     where d.work_date = any (v_dates)),
  lines as (
    select 1 as ord, 'Regular hours' as label, rate, sum(regular_minutes - stat) as minutes, 1.0::numeric as mult from d group by rate
    union all
    select 2, 'Overtime (' || v_x || '×)', rate, sum(overtime_minutes), v_cs.ot_multiplier from d group by rate
    union all
    select 3, 'Double time (' || trim(trailing '.' from trim(trailing '0' from to_char(v_cs.dt_multiplier, 'FM990.00'))) || '×)', rate, sum(double_time_minutes), v_cs.dt_multiplier from d group by rate
    union all
    select 4, 'Statutory holiday pay', rate, sum(stat), 1.0 from d group by rate)
  select coalesce(jsonb_agg(jsonb_build_object('label', label, 'hours', round(minutes / 60.0, 2), 'rate', round(rate * mult, 4),
                                               'amount', round(minutes / 60.0 * rate * mult, 2)) order by ord, rate), '[]'::jsonb)
    into v_earn
    from lines where minutes > 0;
  if jsonb_array_length(v_earn) = 0 then return null; end if;
  select sum((x ->> 'amount')::numeric) into v_gross from jsonb_array_elements(v_earn) x;

  perform set_config('app.audit_action', 'auto_paystub', true);
  insert into public.paystubs (employee_id, employee, company, period_start, period_end, pay_date, earnings, deductions, gross, total_deductions, net,
                               note, currency_code, show_employee, created_by, submission_id, is_auto)
  values (v_e.id,
          jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id, 'address', nullif(btrim(coalesce(v_e.residential_address, '')), '')),
          jsonb_build_object('name', v_cs.company_name, 'address', v_cs.company_address, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email),
          v_sub.period_start, v_sub.period_end, v_pay, v_earn, '[]'::jsonb, v_gross, 0, v_gross,
          'Made automatically when the hours were submitted. Deductions (income tax, CPP, EI) are not included.',
          v_cs.currency_code, true, null, p_submission, true)
  returning * into v_row;
  update public.paystubs set ytd = private.paystub_ytd(v_e.id, v_pay) where id = v_row.id returning * into v_row;
  -- hours sent back and submitted again: the automatic stub of the earlier submission no longer counts
  update public.paystubs p set voided_at = now(), void_reason = 'Replaced by No. ' || lpad(v_row.number::text, 5, '0') || ' (the hours were submitted again)'
   where p.employee_id = v_e.id and p.is_auto and p.voided_at is null and p.id <> v_row.id and p.submission_id is not null
     and not exists (select 1 from public.reports r where r.submission_id = p.submission_id);
  perform private.notify_employee(v_e.id, 'hours', 'Your pay stub is ready',
    format('Pay stub No. %s for %s – %s: %s %s. Open Earnings & payments to see or save it.', lpad(v_row.number::text, 5, '0'),
           to_char(v_row.period_start, 'Mon FMDD'), to_char(v_row.period_end, 'Mon FMDD, YYYY'), to_char(v_row.net, 'FM999,999,990.00'), v_row.currency_code),
    'earnings', null, jsonb_build_object('paystub', v_row.id));
  return v_row.id;
end;
$$;

-- after hours are submitted (the moment the submission gets its dates and totals)
create or replace function private.tg_auto_paystub()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  begin
    perform private.auto_paystub(new.id);
  exception when others then
    raise warning 'Automatic pay stub not made for submission % (%)', new.id, sqlerrm;   -- submitting the hours never fails because of it
  end;
  return null;
end;
$$;
drop trigger if exists auto_paystub on public.hour_submissions;
create trigger auto_paystub after update of period_start on public.hour_submissions
  for each row when (old.period_start is null and new.period_start is not null)
  execute function private.tg_auto_paystub();

-- the hours behind an automatic stub changed: sent back for review, put back to not submitted, or part of them taken out.
-- The stub is cancelled (the employee no longer sees it); if some of the hours are still submitted, a new stub is made for them.
create or replace function private.sync_auto_paystub(p_submission uuid, p_removed boolean)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_stub public.paystubs;
  v_left int;
  v_ret  boolean;
begin
  if p_submission is null then return; end if;
  select * into v_stub from public.paystubs where submission_id = p_submission and is_auto and voided_at is null;
  if v_stub.id is null then return; end if;
  select count(*), coalesce(bool_or(status = 'returned'), false) into v_left, v_ret from public.reports where submission_id = p_submission;
  if v_left > 0 and not v_ret and not p_removed then return; end if;   -- nothing that matters changed (approved, paid …)
  perform set_config('app.audit_action', 'auto_paystub', true);
  update public.paystubs set voided_at = now(),
         void_reason = case when v_left = 0 then 'The hours were put back to not submitted'
                            when v_ret then 'The hours were sent back for review'
                            else 'Some of the hours were taken out' end
   where id = v_stub.id;
  if v_left > 0 and not v_ret then perform private.auto_paystub(p_submission); end if;   -- the hours still submitted get a new stub
end;
$$;
create or replace function private.tg_report_paystub()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  begin
    if tg_op = 'DELETE' then perform private.sync_auto_paystub(old.submission_id, true);
    else perform private.sync_auto_paystub(old.submission_id, false); end if;
  exception when others then
    raise warning 'Automatic pay stub not updated (%)', sqlerrm;
  end;
  return null;
end;
$$;
-- checked when the change is saved (after every report of it has been handled)
drop trigger if exists report_paystub_del on public.reports;
create constraint trigger report_paystub_del after delete on public.reports
  deferrable initially deferred for each row execute function private.tg_report_paystub();
drop trigger if exists report_paystub_upd on public.reports;
create constraint trigger report_paystub_upd after update of status, submission_id on public.reports
  deferrable initially deferred for each row
  when (old.status is distinct from new.status or old.submission_id is distinct from new.submission_id)
  execute function private.tg_report_paystub();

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
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily', 'stat_pay_auto', 'stat_notice', 'stat_notice_days', 'ask_learning', 'auto_paystubs'];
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


revoke all on function private.paystub_ytd(uuid, date), private.auto_paystub(uuid), private.tg_auto_paystub(),
  private.sync_auto_paystub(uuid, boolean), private.tg_report_paystub() from public, anon, authenticated;

commit;

notify pgrst, 'reload schema';
