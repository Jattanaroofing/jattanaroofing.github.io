-- =====================================================================
--  SHIFTORA — DATABASE STEP AL: the daily IncAtor look at the new time, after you change the time
--  Run AFTER step AK. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Before: once the daily look had run, nothing more happened that day, even if you then moved the time
--  later (for example from 7:50 PM to 9:00 PM). Now the daily look counts as done only when it ran at or after
--  today's time, so it runs again at the new time (IncAtor's server is asked 20 minutes before it).
--  "Look now" still never replaces the daily look. Nothing is made twice: a job site that already
--  exists is used again.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table private.smart_state add column if not exists incator_daily_at timestamptz;   -- when the daily look last ran
alter table private.smart_state add column if not exists incator_ask_at timestamptz;     -- when the daily ask to IncAtor's server last went out

-- the 10-minute clock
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
  if v_cs.incator_sites then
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

-- Admin settings: also when the daily look last ran (for "Next daily look")
CREATE OR REPLACE FUNCTION public.admin_incator_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings;
  st      private.smart_state;
begin
  select * into v_cs from public.company_settings where id;
  select * into st from private.smart_state where id;
  return jsonb_build_object(
    'shared_at', st.incator_shared_at, 'last_check', st.incator_last_check,
    'daily_at', st.incator_daily_at,
    -- the next daily look (your time zone), and whether it's due now (the 10-minute clock picks it up)
    'next_due', to_char(case when coalesce(st.incator_daily_at at time zone v_cs.time_zone, '-infinity') >= (now() at time zone v_cs.time_zone)::date + v_cs.incator_time
                             then (now() at time zone v_cs.time_zone)::date + 1 + v_cs.incator_time
                             else (now() at time zone v_cs.time_zone)::date + v_cs.incator_time end, 'YYYY-MM-DD"T"HH24:MI'),
    'due_now', (now() at time zone v_cs.time_zone) >= (now() at time zone v_cs.time_zone)::date + v_cs.incator_time
               and coalesce(st.incator_daily_at at time zone v_cs.time_zone, '-infinity') < (now() at time zone v_cs.time_zone)::date + v_cs.incator_time,
    'server', (select jsonb_build_object('linked_at', l.linked_at, 'last_fetch', l.last_fetch, 'ok', l.last_fetch_ok, 'error', l.last_error, 'count', l.last_count,
                                         'host', substring(l.url from '^https://([a-z0-9]+)\.supabase\.co')) from private.incator_link l),
    'jobs', (select coalesce(jsonb_agg(jsonb_build_object('address', j.address, 'kind', j.kind, 'date', j.job_date, 'site', w.label, 'worksite_id', w.id, 'note', j.note,
                                                          'existing', w.source is distinct from 'incator')
                                       order by j.rank), '[]'::jsonb)
               from (select * from private.incator_jobs where shared_at = st.incator_shared_at order by rank limit least(v_cs.incator_jobs, 10)) j
               left join public.worksites w on w.id = j.worksite_id),
    'sites', (select coalesce(jsonb_agg(jsonb_build_object('worksite_id', id, 'label', label, 'created_at', created_at, 'is_active', is_active) order by created_at desc), '[]'::jsonb)
                from (select * from public.worksites where incator_key is not null order by coalesce(incator_linked_at, created_at) desc limit 10) w));
end;
$function$;

revoke all on function private.smart_tick() from public, anon, authenticated;
revoke all on function public.admin_incator_status() from public, anon;
grant execute on function public.admin_incator_status() to authenticated;

commit;
