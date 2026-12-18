-- =====================================================================
--  SHIFTORA — DATABASE STEP AJ: addresses straight from IncAtor's server, and Submit hours on the 29th–31st
--  Run AFTER steps A to AI. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Every day, 20 minutes before your "Job sites from IncAtor" time, Shiftora asks IncAtor's own server
--  (where your Gmail work orders arrive) for the addresses of your latest work orders and jobs, even when
--  IncAtor isn't open. At the time itself it makes the job sites and sends you the alerts (step AI).
--  The link (the server's address and a key that only reads addresses) is handed over by IncAtor itself
--  the next time you open Snapora in IncAtor. You never copy or paste the key.
--  Also: Automatic Submit hours can be set to the 29th, 30th or 31st (a shorter month uses its last day).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- the link to IncAtor's server (only this database can read it; never sent to any app)
create table if not exists private.incator_link (
  id            boolean primary key default true check (id),
  url           text not null,
  key           text not null,
  linked_at     timestamptz not null default now(),
  last_fetch    timestamptz,
  last_fetch_ok boolean,
  last_error    text,
  last_count    integer
);
alter table private.incator_link enable row level security;
alter table private.smart_state add column if not exists incator_req_id bigint;
alter table private.smart_state add column if not exists incator_req_at timestamptz;
alter table private.smart_state add column if not exists incator_req_on date;

-- IncAtor (signed in to Snapora as an administrator) hands over the link
create or replace function public.admin_incator_link(p_url text, p_key text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_url is null or p_url !~ '^https://[a-z0-9]{10,40}\.supabase\.co/functions/v1/incator/shiftora/addresses$' then
    raise exception 'That is not the address of an IncAtor server' using errcode = '22023';
  end if;
  if p_key is null or length(p_key) not between 20 and 200 or p_key !~ '^[A-Za-z0-9_-]+$' then
    raise exception 'That key does not look right' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_incator_link', true);
  insert into private.incator_link (id, url, key, linked_at) values (true, p_url, p_key, now())
  on conflict (id) do update set url = excluded.url, key = excluded.key,
    linked_at = case when private.incator_link.url = excluded.url and private.incator_link.key = excluded.key then private.incator_link.linked_at else now() end;
  return jsonb_build_object('linked', true);
end;
$$;

create or replace function public.admin_incator_unlink()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_incator_unlink', true);
  delete from private.incator_link;
  return jsonb_build_object('linked', false);
end;
$$;

-- storing a list of addresses (from IncAtor itself or from its server): the same as step AI
create or replace function private.incator_store(p_jobs jsonb)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_at   timestamptz := clock_timestamp();
  v_n    int := 0;
  e      jsonb;
  r      bigint;
  v_date date;
begin
  if jsonb_typeof(p_jobs) <> 'array' then return 0; end if;
  for e, r in select x, o from jsonb_array_elements(p_jobs) with ordinality t(x, o) limit 60 loop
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
  if v_n > 0 then update private.smart_state set incator_shared_at = v_at where id; end if;
  delete from private.incator_jobs where shared_at < v_at - interval '120 days';
  return v_n;
end;
$$;

create or replace function public.admin_incator_share(p_jobs jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_n int;
begin
  if jsonb_typeof(p_jobs) <> 'array' or jsonb_array_length(p_jobs) > 60 then
    raise exception 'Send a list of up to 60 jobs' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_incator_share', true);
  v_n := private.incator_store(p_jobs);
  return jsonb_build_object('stored', v_n, 'at', (select incator_shared_at from private.smart_state where id));
end;
$$;

-- ask IncAtor's server (the answer arrives a few seconds later)
create or replace function private.incator_fetch()
returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  l    private.incator_link;
  v_n  int := (select incator_jobs from public.company_settings where id);
  v_id bigint;
begin
  select * into l from private.incator_link where id;
  if not found then return null; end if;
  begin
    v_id := net.http_get(url := l.url || '?n=' || v_n, headers := jsonb_build_object('x-shiftora-key', l.key, 'Accept', 'application/json'),
                         timeout_milliseconds := 30000);
  exception when others then
    update private.incator_link set last_fetch = now(), last_fetch_ok = false, last_error = left(sqlerrm, 300) where id;
    return null;
  end;
  update private.smart_state set incator_req_id = v_id, incator_req_at = now() where id;
  return v_id;
end;
$$;

-- read the server's answer: 'ok', 'waiting', 'failed' or 'none'
create or replace function private.incator_collect()
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  st     private.smart_state;
  v_code int;
  v_body text;
  v_doc  jsonb;
  v_n    int;
begin
  select * into st from private.smart_state where id;
  if st.incator_req_id is null then return 'none'; end if;
  select r.status_code, r.content into v_code, v_body from net._http_response r where r.id = st.incator_req_id;
  if not found then
    if st.incator_req_at > now() - interval '15 minutes' then return 'waiting'; end if;
    update private.incator_link set last_fetch = now(), last_fetch_ok = false, last_error = 'IncAtor’s server didn’t answer' where id;
    update private.smart_state set incator_req_id = null where id;
    return 'failed';
  end if;
  update private.smart_state set incator_req_id = null where id;
  begin v_doc := v_body::jsonb; exception when others then v_doc := null; end;
  if v_code <> 200 or v_doc is null or jsonb_typeof(v_doc -> 'jobs') <> 'array' then
    update private.incator_link set last_fetch = now(), last_fetch_ok = false,
      last_error = case when v_code = 403 then 'IncAtor’s server refused the key: open Snapora in IncAtor once to link again'
                        else format('IncAtor’s server answered %s', v_code) end where id;
    return 'failed';
  end if;
  v_n := private.incator_store(v_doc -> 'jobs');
  update private.incator_link set last_fetch = now(), last_fetch_ok = true, last_error = null, last_count = v_n where id;
  return 'ok';
end;
$$;

-- the 10-minute clock: also asks IncAtor's server, 20 minutes before the daily look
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
  if v_cs.incator_sites then
    -- linked to IncAtor's server (step AJ): ask it for the latest addresses 20 minutes before the time
    if exists (select 1 from private.incator_link)
       and v_local::time >= v_cs.incator_time - interval '20 minutes' and v_local::time - v_cs.incator_time < interval '3 hours'
       and (select incator_req_on from private.smart_state where id) is distinct from v_local::date then
      update private.smart_state set incator_req_on = v_local::date where id;
      perform private.incator_fetch();
    end if;
    if v_local::time >= v_cs.incator_time
       and (select incator_checked_on from private.smart_state where id) is distinct from v_local::date
       and private.incator_collect() <> 'waiting' then
      update private.smart_state set incator_checked_on = v_local::date where id;
      perform private.incator_check(false);
    end if;
  end if;
  delete from private.rain_checks where for_date < v_local::date - 30;
end;
$function$;

create or replace function public.admin_incator_check_now()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  st      private.smart_state;
  r       text := 'none';
begin
  -- linked to IncAtor's server: ask it first (Admin settings tries again after a few seconds for the answer)
  if exists (select 1 from private.incator_link) then
    select * into st from private.smart_state where id;
    if st.incator_req_id is null or st.incator_req_at < now() - interval '2 minutes' then
      perform private.incator_fetch();
      if (select incator_req_id from private.smart_state where id) is not null then return jsonb_build_object('waiting', true); end if;
    else
      r := private.incator_collect();
      if r = 'waiting' then return jsonb_build_object('waiting', true); end if;
    end if;
  end if;
  return private.incator_check(true) || jsonb_build_object('fetched', r);
end;
$$;

-- Admin settings status: also whether Shiftora is linked to IncAtor's server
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
    'server', (select jsonb_build_object('linked_at', l.linked_at, 'last_fetch', l.last_fetch, 'ok', l.last_fetch_ok, 'error', l.last_error, 'count', l.last_count,
                                         'host', substring(l.url from '^https://([a-z0-9]+)\.supabase\.co')) from private.incator_link l),
    'jobs', (select coalesce(jsonb_agg(jsonb_build_object('address', j.address, 'kind', j.kind, 'date', j.job_date, 'site', w.label, 'worksite_id', w.id, 'note', j.note)
                                       order by j.rank), '[]'::jsonb)
               from (select * from private.incator_jobs where shared_at = st.incator_shared_at order by rank limit v_cs.incator_jobs) j
               left join public.worksites w on w.id = j.worksite_id),
    'sites', (select coalesce(jsonb_agg(jsonb_build_object('worksite_id', id, 'label', label, 'created_at', created_at, 'is_active', is_active) order by created_at desc), '[]'::jsonb)
                from (select * from public.worksites where incator_key is not null order by created_at desc limit 10) w));
end;
$function$;

revoke all on function private.incator_store(jsonb), private.incator_fetch(), private.incator_collect() from public, anon, authenticated;
revoke all on function public.admin_incator_link(text, text), public.admin_incator_unlink() from public, anon;
grant execute on function public.admin_incator_link(text, text), public.admin_incator_unlink() to authenticated;

-- ---------------------------------------------------------------------
-- Automatic Submit hours: the 29th, 30th and 31st too (in a shorter month: its last day)
-- ---------------------------------------------------------------------
alter table public.company_settings drop constraint if exists company_settings_auto_submit_monthday_check;
alter table public.company_settings add constraint company_settings_auto_submit_monthday_check check (auto_submit_monthday between 1 and 31);

create or replace function private.auto_submit_day(p_cs public.company_settings, p_today date)
returns date
language plpgsql immutable set search_path = ''
as $$
declare v_first date; v_s date;
begin
  if p_cs.auto_submit_mode = 'weekly' then
    return p_today - ((extract(dow from p_today)::integer - p_cs.auto_submit_weekday + 7) % 7);
  end if;
  -- the chosen day of this month, or the month's last day when it is shorter (31 → Nov 30, Feb 28 or 29)
  v_first := date_trunc('month', p_today)::date;
  v_s := least(v_first + (p_cs.auto_submit_monthday - 1), (v_first + interval '1 month' - interval '1 day')::date);
  if v_s > p_today then
    v_first := (v_first - interval '1 month')::date;
    v_s := least(v_first + (p_cs.auto_submit_monthday - 1), (v_first + interval '1 month' - interval '1 day')::date);
  end if;
  return v_s;
end;
$$;

commit;
