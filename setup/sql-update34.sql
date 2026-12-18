-- =====================================================================
--  SHIFTORA — DATABASE STEP AH: smart alerts and Snapora before / after
--  Run AFTER steps A to AG. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Rain alert (administrators only): at 6 PM (your time) the forecast
--    for tomorrow's scheduled job sites is checked with Environment
--    Canada. If rain is likely, administrators get a phone alert with a
--    one-tap "rain day" notice.
--  * Monday summary: Monday 7 AM, last week's hours, overtime, what needs
--    you and the job sites completed.
--  * Snapora: a photo can be marked Before, During or After (otherwise
--    Shiftora sorts it automatically).
--  Uses Supabase's built-in pg_cron and pg_net (already used by other
--  steps). Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings (Admin settings → Smart alerts)
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists rain_alert boolean not null default true;
alter table public.company_settings add column if not exists rain_alert_time time not null default '18:00';
alter table public.company_settings add column if not exists rain_alert_chance integer not null default 60;
alter table public.company_settings add column if not exists weekly_summary boolean not null default true;
alter table public.company_settings add column if not exists weekly_summary_hour smallint not null default 7;
do $$ begin
  alter table public.company_settings add constraint company_settings_rain_chance check (rain_alert_chance between 10 and 100);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.company_settings add constraint company_settings_weekly_hour check (weekly_summary_hour between 0 and 23);
exception when duplicate_object then null; end $$;

-- the new alert kinds
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind = any (array['clock_in', 'clock_out', 'location', 'request', 'submitted',
  'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense', 'auto_punch', 'confirmed', 'rain', 'weekly']));

-- the new settings may be changed by administrators (otherwise the same as step AF)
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
    'rain_alert', 'rain_alert_time', 'rain_alert_chance', 'weekly_summary', 'weekly_summary_hour'];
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

-- phone alerts: the new kinds can be switched off one by one (otherwise the same as step AF)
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
                   'schedule', 'notice', 'hours', 'auto_punch', 'confirmed', 'rain', 'weekly');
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
-- 2. Rain alert the evening before (administrators only)
--    Forecast: Environment and Climate Change Canada, City Page Weather
--    (free, also for businesses; the source is credited in the app).
-- ---------------------------------------------------------------------
create table if not exists private.rain_checks (
  for_date     date primary key,                 -- the work day that was checked (tomorrow)
  requested_at timestamptz not null default now(),
  finished_at  timestamptz,
  manual       boolean not null default false,
  sites        jsonb not null default '[]',      -- [{worksite_id, label, lat, lon, request_id}]
  result       jsonb,                            -- [{label, city, summary, pop, wet}]
  status       text,                             -- 'alert' | 'dry' | 'no_sites' | 'no_answer'
  notified     boolean not null default false
);
alter table private.rain_checks enable row level security;

-- tomorrow's job sites: scheduled jobs; otherwise the sites people worked at today or yesterday
create or replace function private.rain_sites(p_date date)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  with sched as (
    select distinct w.id, w.label, w.latitude, w.longitude
      from public.crew_messages m join public.worksites w on w.id = m.worksite_id
     where m.kind = 'schedule' and m.work_date = p_date and m.cancelled_at is null
       and w.latitude is not null and w.longitude is not null
  ), recent as (
    select distinct w.id, w.label, w.latitude, w.longitude
      from public.shifts s join public.worksites w on w.id = s.worksite_id
     where private.local_date(s.clock_in_at) between p_date - 2 and p_date - 1
       and w.is_active and w.latitude is not null and w.longitude is not null
  ), pick as (
    select * from sched union all select * from recent where not exists (select 1 from sched)
  )
  select coalesce(jsonb_agg(jsonb_build_object('worksite_id', id, 'label', label, 'lat', latitude, 'lon', longitude, 'scheduled', exists (select 1 from sched))
                            order by label), '[]'::jsonb)
    from (select * from pick limit 8) x;
$$;

-- ask Environment Canada for the forecast near each site (answers arrive a few seconds later)
create or replace function private.rain_request(p_date date, p_manual boolean default false)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_sites jsonb := private.rain_sites(p_date);
  v_out   jsonb := '[]'::jsonb;
  v_s     jsonb;
  v_id    bigint;
  v_lat   numeric; v_lon numeric;
begin
  for v_s in select * from jsonb_array_elements(v_sites) loop
    v_lat := (v_s ->> 'lat')::numeric; v_lon := (v_s ->> 'lon')::numeric;
    v_id := null;
    begin
      v_id := net.http_get(
        url := format('https://api.weather.gc.ca/collections/citypageweather-realtime/items?f=json&lang=en&limit=20&bbox=%s,%s,%s,%s',
                      round(v_lon - 1.0, 3), round(v_lat - 0.65, 3), round(v_lon + 1.0, 3), round(v_lat + 0.65, 3)),
        headers := '{"Accept": "application/json"}'::jsonb, timeout_milliseconds := 20000);
    exception when others then
      raise notice 'Forecast request not sent (%)', sqlerrm;
    end;
    v_out := v_out || jsonb_build_array(v_s || jsonb_build_object('request_id', v_id));
  end loop;
  insert into private.rain_checks (for_date, requested_at, manual, sites, result, status, finished_at, notified)
  values (p_date, now(), p_manual, v_out, null, case when jsonb_array_length(v_out) = 0 then 'no_sites' end,
          case when jsonb_array_length(v_out) = 0 then now() end, false)
  on conflict (for_date) do update
     set requested_at = now(), manual = excluded.manual, sites = excluded.sites, result = null, status = excluded.status,
         finished_at = excluded.finished_at,
         notified = case when excluded.manual then false else private.rain_checks.notified end;   -- one evening alert a day
  return v_out;
end;
$$;

-- one Environment Canada answer → tomorrow's daytime forecast at the city nearest to (lat, lon)
-- Written to read the answer whether texts come as plain words or as {"en": …, "fr": …}.
create or replace function private.rain_read(p_content text, p_lat numeric, p_lon numeric, p_date date)
returns jsonb
language plpgsql immutable set search_path = ''
as $$
declare
  v_doc   jsonb;
  v_best  jsonb;
  v_bestd numeric := 1e9;
  v_f     jsonb;
  v_d     numeric;
  v_day   text := trim(to_char(p_date, 'FMDay'));
  v_fc    jsonb;
  v_txt   text;
  v_pick  jsonb;
  v_sum   text;
  v_pop   int;
  v_city  text;
  m       text[];
begin
  begin v_doc := p_content::jsonb; exception when others then return null; end;
  for v_f in select * from jsonb_array_elements(coalesce(v_doc -> 'features', '[]'::jsonb)) loop
    if jsonb_typeof(v_f #> '{geometry,coordinates}') <> 'array' then continue; end if;
    v_d := power(((v_f #>> '{geometry,coordinates,0}')::numeric - p_lon) * cos(radians(p_lat)), 2) + power((v_f #>> '{geometry,coordinates,1}')::numeric - p_lat, 2);
    if v_d < v_bestd and jsonb_path_exists(v_f, 'lax $.**.forecasts') then v_bestd := v_d; v_best := v_f; end if;
  end loop;
  if v_best is null then return null; end if;
  v_city := coalesce(v_best #>> '{properties,name,en}', v_best #>> '{properties,name}', v_best #>> '{properties,location,name,en}',
                     v_best #>> '{properties,location,name,value,en}', v_best #>> '{properties,location,name}', v_best #>> '{id}');
  if v_city ~ '^\s*[{\[]' then v_city := null; end if;
  -- the daytime period of that weekday ("Saturday", not "Saturday night")
  for v_fc in select case when jsonb_typeof(a) = 'array' then e else a end
                from jsonb_path_query(v_best, 'lax $.**.forecasts') a
                left join lateral jsonb_array_elements(case when jsonb_typeof(a) = 'array' then a else '[]'::jsonb end) e on true loop
    v_txt := v_fc::text;
    if v_txt ~* ('"' || v_day || '"') and v_txt !~* (v_day || ' night') then v_pick := v_fc; exit; end if;
  end loop;
  if v_pick is null then return jsonb_build_object('city', v_city, 'summary', null, 'pop', null, 'wet', false, 'found', false); end if;
  -- short summary (abbreviated forecast), in English
  v_sum := coalesce(jsonb_path_query_first(v_pick, 'lax $.abbreviatedForecast.textSummary.en') #>> '{}',
                    jsonb_path_query_first(v_pick, 'lax $.abbreviatedForecast.textSummary') #>> '{}',
                    jsonb_path_query_first(v_pick, 'lax $.textSummary.en') #>> '{}',
                    jsonb_path_query_first(v_pick, 'lax $.textSummary') #>> '{}');
  if v_sum ~ '^\s*[{\[]' then v_sum := null; end if;
  -- chance of rain: the "pop" number, or "60 percent chance" in the text
  select max(x::int) into v_pop from (
    select (regexp_matches(v_pick::text, '"pop"\s*:\s*(?:\{[^{}]*?"(?:value|en)"\s*:\s*){0,2}"?([0-9]{1,3})', 'g'))[1] x
    union all
    select (regexp_matches(v_pick::text, '([0-9]{1,3}) percent chance', 'gi'))[1]) y
   where x::int between 0 and 100;
  return jsonb_build_object('city', v_city, 'summary', coalesce(v_sum, ''), 'pop', v_pop, 'found', true,
    'words', v_pick::text ~* '\m(rain|showers|drizzle|thunderstorms?|wet snow|snow|flurries|ice pellets|freezing)\M');
end;
$$;

-- read the answers; if rain is likely anywhere, alert the administrators (once)
create or replace function private.rain_finish(p_date date)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_row     private.rain_checks;
  v_cs      public.company_settings;
  v_s       jsonb;
  v_r       jsonb;
  v_res     jsonb := '[]'::jsonb;
  v_wet     jsonb := '[]'::jsonb;
  v_missing int := 0;
  v_content text;
  v_code    int;
  v_one     jsonb;
  v_is_wet  boolean;
begin
  select * into v_row from private.rain_checks where for_date = p_date for update;
  if not found or v_row.finished_at is not null then return to_jsonb(v_row); end if;
  select * into v_cs from public.company_settings where id;
  for v_s in select * from jsonb_array_elements(v_row.sites) loop
    v_content := null; v_code := null;
    if (v_s ->> 'request_id') is not null then
      select r.content, r.status_code into v_content, v_code from net._http_response r where r.id = (v_s ->> 'request_id')::bigint;
    end if;
    if v_content is null then v_missing := v_missing + 1; continue; end if;
    v_one := case when v_code between 200 and 299 then private.rain_read(v_content, (v_s ->> 'lat')::numeric, (v_s ->> 'lon')::numeric, p_date) end;
    v_is_wet := coalesce((v_one ->> 'found')::boolean, false) and coalesce((v_one ->> 'words')::boolean, false)
                and coalesce((v_one ->> 'pop')::int, 100) >= v_cs.rain_alert_chance;
    v_r := jsonb_build_object('label', v_s ->> 'label', 'worksite_id', v_s ->> 'worksite_id', 'scheduled', v_s -> 'scheduled',
                              'city', v_one ->> 'city', 'summary', v_one ->> 'summary', 'pop', (v_one ->> 'pop')::int,
                              'wet', v_is_wet, 'read', v_one is not null and coalesce((v_one ->> 'found')::boolean, false), 'http', v_code);
    v_res := v_res || jsonb_build_array(v_r);
    if v_is_wet then v_wet := v_wet || jsonb_build_array(v_r); end if;
  end loop;
  -- still waiting for answers (give them 20 minutes)
  if v_missing > 0 and now() < v_row.requested_at + interval '20 minutes' then
    update private.rain_checks set result = v_res where for_date = p_date;
    return jsonb_build_object('waiting', v_missing);
  end if;
  update private.rain_checks
     set result = v_res, finished_at = now(),
         status = case when jsonb_array_length(v_wet) > 0 then 'alert'
                       when jsonb_array_length(v_res) = 0 or not exists (select 1 from jsonb_array_elements(v_res) x where (x ->> 'read')::boolean) then 'no_answer'
                       else 'dry' end
   where for_date = p_date;
  if jsonb_array_length(v_wet) > 0 and not v_row.notified then
    perform private.add_notification('rain', null,
      format('Rain likely tomorrow (%s)', trim(to_char(p_date, 'FMDy, FMMon FMDD'))),
      (select string_agg(format('%s: %s%s', x ->> 'label', coalesce(nullif(x ->> 'summary', ''), 'rain'),
                                case when x ->> 'pop' is not null then format(' (%s%%)', x ->> 'pop') else '' end), ' · ')
         from jsonb_array_elements(v_wet) x)
        || '. Tap to send a rain-day notice. Forecast: Environment Canada.',
      'admin/schedule?rain=' || p_date::text,
      jsonb_build_object('for_date', p_date, 'sites', v_wet));
    update private.rain_checks set notified = true where for_date = p_date;
  end if;
  return (select to_jsonb(c) from private.rain_checks c where for_date = p_date);
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Monday morning summary of last week (administrators only)
-- ---------------------------------------------------------------------
create table if not exists private.smart_state (
  id          boolean primary key default true check (id),
  weekly_sent date                                   -- the Monday the last summary was for
);
insert into private.smart_state (id) values (true) on conflict do nothing;
alter table private.smart_state enable row level security;

create or replace function private.weekly_summary(p_monday date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings;
  v_from  date := p_monday - 7;
  v_to    date := p_monday - 1;
  v_min   numeric; v_shifts int; v_people int;
  v_ot    numeric := 0;
  v_todo  jsonb;
  v_ntodo int;
  v_sites text[];
begin
  select * into v_cs from public.company_settings where id;
  select coalesce(sum(net_minutes), 0), count(*), count(distinct employee_id) into v_min, v_shifts, v_people
    from public.shift_details where work_date between v_from and v_to and not is_active;
  if v_cs.overtime_enabled then
    -- the same rule as the app's estimate: hours over the daily limit, then weekly hours over the weekly limit
    with d as (
      select employee_id, work_date, sum(net_minutes) / 60.0 h from public.shift_details
       where work_date between v_from and v_to and not is_active group by 1, 2
    ), e as (
      select employee_id,
             sum(greatest(0, h - coalesce(v_cs.daily_ot_after_hours, 1e9))) dot,
             sum(least(h, coalesce(v_cs.daily_ot_after_hours, 1e9))) reg
        from d group by 1
    )
    select coalesce(sum(dot + greatest(0, reg - coalesce(v_cs.weekly_ot_after_hours, 1e9))), 0) * 60 into v_ot from e;
  end if;
  v_todo := jsonb_build_object(
    'corrections', (select count(*) from public.correction_requests where status = 'open'),
    'access', (select count(*) from public.access_requests where status = 'pending'),
    'time_off', (select count(*) from public.time_off_requests where status = 'pending'),
    'receipts', (select count(*) from public.expenses where status = 'pending'),
    'long_open', (select count(*) from public.shifts where clock_out_at is null and clock_in_at < now() - interval '16 hours'));
  select coalesce(sum(value::int), 0) into v_ntodo from jsonb_each_text(v_todo);
  select array_agg(label order by completed_at) into v_sites from public.worksites
   where completed_at is not null and private.local_date(completed_at) between v_from and v_to;
  return jsonb_build_object('from', v_from, 'to', v_to, 'minutes', round(v_min), 'shifts', v_shifts, 'people', v_people,
    'overtime_minutes', case when v_cs.overtime_enabled then round(v_ot) end, 'todo', v_todo, 'todo_count', v_ntodo,
    'completed_sites', coalesce(to_jsonb(v_sites), '[]'::jsonb));
end;
$$;

create or replace function private.hm(p_minutes numeric)
returns text language sql immutable set search_path = ''
as $$ select format('%s h %s m', floor(coalesce(p_minutes, 0) / 60)::int, lpad((round(coalesce(p_minutes, 0))::int % 60)::text, 2, '0')) $$;

create or replace function private.send_weekly_summary(p_monday date)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  s jsonb := private.weekly_summary(p_monday);
  v_body text;
  v_n int := jsonb_array_length(s -> 'completed_sites');
begin
  v_body := concat_ws(' · ',
    format('%s–%s', trim(to_char((s ->> 'from')::date, 'FMMon FMDD')), trim(to_char((s ->> 'to')::date, 'FMMon FMDD'))),
    format('%s %s', s ->> 'people', case when (s ->> 'people')::int = 1 then 'person' else 'people' end),
    format('%s %s', s ->> 'shifts', case when (s ->> 'shifts')::int = 1 then 'shift' else 'shifts' end),
    case when s ->> 'overtime_minutes' is not null then 'overtime ' || private.hm((s ->> 'overtime_minutes')::numeric) end,
    case when (s ->> 'todo_count')::int > 0 then format('%s %s need%s you', s ->> 'todo_count', case when (s ->> 'todo_count')::int = 1 then 'thing' else 'things' end,
                                                       case when (s ->> 'todo_count')::int = 1 then 's' else '' end) else 'nothing waiting for you' end,
    case when v_n > 0 then format('%s job %s completed (%s)', v_n, case when v_n = 1 then 'site' else 'sites' end,
                                  (select string_agg(x, ', ') from jsonb_array_elements_text(s -> 'completed_sites') x)) end);
  perform private.add_notification('weekly', null, 'Last week: ' || private.hm((s ->> 'minutes')::numeric) || ' worked', v_body, 'admin/summary', s);
  return s || jsonb_build_object('title', 'Last week: ' || private.hm((s ->> 'minutes')::numeric) || ' worked', 'body', v_body);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. The clock for both (every 10 minutes; acts at your local times)
-- ---------------------------------------------------------------------
create or replace function private.smart_tick()
returns void
language plpgsql security definer set search_path = ''
as $$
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
  delete from private.rain_checks where for_date < v_local::date - 30;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. For Admin settings: status, "Check now" and "Send it now"
-- ---------------------------------------------------------------------
create or replace function public.admin_smart_status()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_last  private.rain_checks;
begin
  -- a check still waiting for its answers is finished here as soon as they are in
  select * into v_last from private.rain_checks order by requested_at desc limit 1;
  if found and v_last.finished_at is null then perform private.rain_finish(v_last.for_date); end if;
  return jsonb_build_object(
    'rain', (select to_jsonb(c) - 'sites' from private.rain_checks c order by requested_at desc limit 1),
    'weekly_sent', (select weekly_sent from private.smart_state where id),
    'scheduler', exists (select 1 from pg_catalog.pg_extension where extname = 'pg_cron'),
    'web_requests', exists (select 1 from pg_catalog.pg_extension where extname = 'pg_net'));
end;
$$;

create or replace function public.admin_rain_check_now()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_tom   date := (now() at time zone (select time_zone from public.company_settings where id))::date + 1;
begin
  perform set_config('app.audit_action', 'admin_rain_check_now', true);
  return jsonb_build_object('for_date', v_tom, 'sites', private.rain_request(v_tom, true));
end;
$$;

create or replace function public.admin_weekly_summary_now()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_local date := (now() at time zone (select time_zone from public.company_settings where id))::date;
begin
  perform set_config('app.audit_action', 'admin_weekly_summary_now', true);
  -- the week before the most recent Monday (today, if it is Monday)
  return private.send_weekly_summary(v_local - (extract(isodow from v_local)::int - 1));
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Snapora: Before / During / After (empty = sorted automatically)
-- ---------------------------------------------------------------------
alter table public.job_photos add column if not exists phase text;
do $$ begin
  alter table public.job_photos add constraint job_photos_phase_check check (phase in ('before', 'during', 'after'));
exception when duplicate_object then null; end $$;

create or replace function public.set_photo_phase(p_photo_ids uuid[], p_phase text)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_me uuid := private.current_employee_id();
  v_n  int;
begin
  if v_me is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  if p_phase is not null and p_phase not in ('before', 'during', 'after') then
    raise exception 'Choose Before, During or After' using errcode = '22023';
  end if;
  if exists (select 1 from public.job_photos p where p.id = any (p_photo_ids) and not private.can_edit_photo_group(p.group_id)) then
    raise exception 'Access denied' using errcode = '42501';
  end if;
  perform set_config('app.audit_action', 'set_photo_phase', true);
  update public.job_photos set phase = p_phase where id = any (p_photo_ids) and phase is distinct from p_phase;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Who may call what
-- ---------------------------------------------------------------------
revoke all on function private.rain_sites(date), private.rain_request(date, boolean), private.rain_read(text, numeric, numeric, date),
  private.rain_finish(date), private.weekly_summary(date), private.hm(numeric), private.send_weekly_summary(date), private.smart_tick()
  from public, anon, authenticated;
revoke all on function public.admin_smart_status(), public.admin_rain_check_now(), public.admin_weekly_summary_now(), public.set_photo_phase(uuid[], text) from public, anon;
grant execute on function public.admin_smart_status(), public.admin_rain_check_now(), public.admin_weekly_summary_now(), public.set_photo_phase(uuid[], text) to authenticated;

-- every 10 minutes (needs Supabase's pg_cron and pg_net; skipped quietly if they aren't available)
do $$
begin
  create extension if not exists pg_cron with schema pg_catalog;
  create extension if not exists pg_net;
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-smart-alerts';
  perform cron.schedule('shiftora-smart-alerts', '*/10 * * * *', 'select private.smart_tick();');
exception when others then
  raise notice 'Smart alerts schedule not set up (%). Turn on pg_cron and pg_net under Database -> Extensions, then run this step again.', sqlerrm;
end $$;

commit;
