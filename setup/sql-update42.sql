-- =====================================================================
--  SHIFTORA — DATABASE STEP AP: a reminder before each stat holiday
--  Run AFTER step AO. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Administrators get an alert a few days before every stat holiday (7 days unless you change it in
--  Admin settings → Notification settings → Stat holiday reminder), for example:
--     "Family Day long weekend is on 15/02/27"
--     Saturday 13/02/27 to Monday 15/02/27: 3 days off, in 7 days.
--  It's sent from 8 AM, once per holiday (a long weekend with two holidays gets one alert).
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. When it finishes, Supabase shows
--  "Success. No rows returned".
-- =====================================================================
begin;

alter table public.company_settings add column if not exists stat_notice boolean not null default true;
alter table public.company_settings add column if not exists stat_notice_days int not null default 7;
alter table public.company_settings drop constraint if exists company_settings_stat_notice_days_check;
alter table public.company_settings add constraint company_settings_stat_notice_days_check check (stat_notice_days between 1 and 60);
alter table public.stat_holidays add column if not exists notice_at timestamptz;   -- when the reminder was sent

-- the days off around a holiday: weekend days and other stat holidays next to it
create or replace function private.stat_notice_text(p_day date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_today date := (now() at time zone v_cs.time_zone)::date;
  v_from  date := p_day;
  v_to    date := p_day;
  v_names text[];
  v_long  boolean;
  v_in    int := p_day - v_today;
  v_auto  int;
  v_title text;
  v_body  text;
  d       date;
  fmt     text := 'DD/MM/YY';
begin
  if not exists (select 1 from public.stat_holidays where holiday_date = p_day and not removed) then return null; end if;
  loop   -- back over the weekend and holidays before it
    d := v_from - 1;
    exit when not (extract(isodow from d) in (6, 7) or exists (select 1 from public.stat_holidays h where h.holiday_date = d and not h.removed));
    v_from := d;
  end loop;
  loop   -- and forward over the ones after it
    d := v_to + 1;
    exit when not (extract(isodow from d) in (6, 7) or exists (select 1 from public.stat_holidays h where h.holiday_date = d and not h.removed));
    v_to := d;
  end loop;
  v_long := v_to - v_from + 1 >= 3;
  select array_agg(name order by holiday_date) into v_names
    from public.stat_holidays where holiday_date between v_from and v_to and not removed;
  v_title := case when cardinality(v_names) > 1 then array_to_string(v_names[1:cardinality(v_names) - 1], ', ') || ' and ' || v_names[cardinality(v_names)]
                  else v_names[1] end
             || case when v_long then ' long weekend' else '' end || ' is on ' || to_char(p_day, fmt);
  select count(*) into v_auto from public.employees em join public.employee_access a on a.employee_id = em.id
   where a.status = 'active' and em.stat_pay_auto;
  v_body := concat_ws(' ',
    case when v_long then trim(to_char(v_from, 'FMDay')) || ' ' || to_char(v_from, fmt) || ' to ' || trim(to_char(v_to, 'FMDay')) || ' ' || to_char(v_to, fmt)
                          || ': ' || (v_to - v_from + 1) || ' days off'
         else trim(to_char(p_day, 'FMDay')) || ' ' || to_char(p_day, fmt) end
    || case when v_in = 0 then ', today.' when v_in = 1 then ', tomorrow.' when v_in > 1 then ', in ' || v_in || ' days.' else '.' end,
    case when v_cs.stat_pay_auto then 'Automatic stat pay is on: on the day Shiftora adds it for those who qualify (' || v_auto || ' employee' || case when v_auto = 1 then '' else 's' end || ' ticked).'
         else 'Stat pay: All work hours → Stat pay.' end);
  return jsonb_build_object('title', v_title, 'body', v_body, 'from', v_from, 'to', v_to, 'long', v_long, 'in_days', v_in,
                            'dates', (select coalesce(jsonb_agg(holiday_date order by holiday_date), '[]') from public.stat_holidays
                                       where holiday_date between v_from and v_to and not removed));
end;
$$;

-- sends the reminders that are due (every hour, from 8 AM): once per holiday, or once per long weekend
create or replace function private.stat_notice_tick()
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_local timestamp := now() at time zone v_cs.time_zone;
  hol     public.stat_holidays;
  t       jsonb;
begin
  if not coalesce(v_cs.stat_notice, true) then return; end if;
  perform private.seed_stat_holidays(extract(year from v_local)::int);
  perform private.seed_stat_holidays(extract(year from v_local)::int + 1);
  if v_local::time < time '08:00' then return; end if;
  for hol in select * from public.stat_holidays
              where not removed and notice_at is null
                and holiday_date > v_local::date and holiday_date <= v_local::date + v_cs.stat_notice_days
              order by holiday_date loop
    if (select notice_at from public.stat_holidays where holiday_date = hol.holiday_date) is not null then continue; end if;  -- sent with the one before it
    t := private.stat_notice_text(hol.holiday_date);
    continue when t is null;
    perform private.add_notification('stat', null, t ->> 'title', t ->> 'body', 'admin/hours',
      jsonb_build_object('holiday', hol.holiday_date, 'reminder', true));
    update public.stat_holidays set notice_at = now()
     where holiday_date in (select (x #>> '{}')::date from jsonb_array_elements(t -> 'dates') x) and notice_at is null;
  end loop;
end;
$$;

-- for Notification settings: when the next reminder goes out, and what it says
create or replace function public.admin_stat_notice_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_today date := (now() at time zone v_cs.time_zone)::date;
  hol     public.stat_holidays;
  t       jsonb;
begin
  select * into hol from public.stat_holidays where not removed and holiday_date > v_today order by holiday_date limit 1;
  if hol.holiday_date is not null then t := private.stat_notice_text(hol.holiday_date); end if;
  return jsonb_build_object('on', v_cs.stat_notice, 'days', v_cs.stat_notice_days, 'today', v_today,
    'scheduler', exists (select 1 from cron.job where jobname = 'shiftora-stat-notice'),
    'next', case when hol.holiday_date is null then null else jsonb_build_object(
      'holiday', hol.holiday_date, 'name', hol.name, 'sent_at', hol.notice_at,
      'send_on', greatest(v_today, hol.holiday_date - v_cs.stat_notice_days),
      'title', t ->> 'title', 'body', t ->> 'body') end);
exception when others then   -- no pg_cron
  return jsonb_build_object('on', v_cs.stat_notice, 'days', v_cs.stat_notice_days, 'scheduler', false, 'next', null);
end;
$$;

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
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily', 'stat_pay_auto', 'stat_notice', 'stat_notice_days'];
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


do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-stat-notice';
  perform cron.schedule('shiftora-stat-notice', '12 * * * *', 'select private.stat_notice_tick();');
exception when others then
  raise notice 'The stat holiday reminder could not be scheduled (%). Turn on pg_cron (Database → Extensions) and run this step again.', sqlerrm;
end $$;

-- holidays already this close when you install this get their reminder at the next check (from 8 AM)
do $$ begin
  perform private.seed_stat_holidays(extract(year from now() at time zone time_zone)::int + 1) from public.company_settings where id;
end $$;

revoke all on function private.stat_notice_text(date), private.stat_notice_tick() from public, anon, authenticated;
revoke all on function public.admin_stat_notice_status() from public, anon;
grant execute on function public.admin_stat_notice_status() to authenticated;

commit;

notify pgrst, 'reload schema';
