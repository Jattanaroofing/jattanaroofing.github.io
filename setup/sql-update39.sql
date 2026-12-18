-- =====================================================================
--  SHIFTORA — DATABASE STEP AM: phone alerts that keep trying (and say why not), and IncAtor instant
--  Run AFTER step AL. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. Phone alerts: every new alert still asks the push-alerts function to send it straight away. Now the
--     database also remembers the function's answer, and every 5 minutes it asks again for any alert that
--     hasn't gone out yet (up to an hour old). Admin → Notifications → Phone alerts shows what went wrong,
--     for example "push-alerts refused the database (401): turn off Verify JWT".
--  2. IncAtor instant: IncAtor's server sends new and changed jobs straight away (a work order you upload,
--     a job you create, a work order Auto Import brings in from Gmail). Shiftora checks the key, keeps the
--     addresses and makes the job sites at once, the same way as the daily look. A job IncAtor just added
--     always gets a look, even if it isn't among "the latest N jobs".
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Phone alerts
-- ---------------------------------------------------------------------
alter table private.push_config add column if not exists last_kick_id bigint;
alter table private.push_config add column if not exists last_kick_at timestamptz;
alter table private.push_config add column if not exists last_kick_why text;

-- ask the push-alerts function to send the alerts that haven't gone out yet; remember the request so its answer can be read
create or replace function private.push_kick(p_why text default 'new alert')
returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  v_cfg private.push_config;
  v_id  bigint;
  v_h   jsonb;
begin
  select * into v_cfg from private.push_config where id;
  if v_cfg.function_url is null or v_cfg.vapid_public is null or to_regproc('net.http_post') is null
     or not exists (select 1 from public.push_subscriptions) then
    return null;
  end if;
  v_h := jsonb_build_object('Content-Type', 'application/json', 'apikey', coalesce(v_cfg.function_apikey, ''));
  if v_cfg.function_apikey like 'eyJ%' then
    v_h := v_h || jsonb_build_object('Authorization', 'Bearer ' || v_cfg.function_apikey);   -- an older (JWT) project key also gets past "Verify JWT"
  end if;
  begin
    v_id := net.http_post(url := v_cfg.function_url, body := jsonb_build_object('action', 'send'), headers := v_h, timeout_milliseconds := 30000);
    update private.push_config set last_kick_id = v_id, last_kick_at = now(), last_kick_why = left(p_why, 40) where id;
  exception when others then
    raise warning 'Push alert request not sent: %', sqlerrm;
  end;
  return v_id;
end;
$$;

-- every new alert pokes the push-alerts function (once per statement). Never blocks the change itself.
create or replace function private.tg_push_kick()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.push_kick('new alert');
  return null;
end;
$$;

-- every 5 minutes: alerts from the last hour that haven't gone out yet get another try
create or replace function private.push_retry()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if exists (select 1 from public.notifications where pushed_at is null and created_at between now() - interval '55 minutes' and now() - interval '1 minute')
     or (to_regclass('public.employee_notifications') is not null
         and exists (select 1 from public.employee_notifications where pushed_at is null and created_at between now() - interval '55 minutes' and now() - interval '1 minute')) then
    perform private.push_kick('retry');
  end if;
end;
$$;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-push-retry';
  perform cron.schedule('shiftora-push-retry', '*/5 * * * *', 'select private.push_retry();');
exception when others then
  raise notice 'The 5-minute retry could not be scheduled (%). Alerts still go out straight away.', sqlerrm;
end $$;

-- Admin → Phone alerts: did the last request reach the push-alerts function, and what did it answer?
create or replace function public.admin_push_health()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cfg   private.push_config;
  r       record;
  v_resp  jsonb := null;
begin
  select * into v_cfg from private.push_config where id;
  if v_cfg.last_kick_id is not null and to_regclass('net._http_response') is not null then
    execute 'select status_code, left(content, 300) as content, error_msg, timed_out from net._http_response where id = $1' into r using v_cfg.last_kick_id;
    if found then
      v_resp := jsonb_build_object('status', r.status_code, 'body', r.content, 'error', left(r.error_msg, 300), 'timed_out', r.timed_out);
    end if;
  end if;
  return jsonb_build_object(
    'ready', v_cfg.function_url is not null and v_cfg.vapid_public is not null,
    'key_kind', case when v_cfg.function_apikey is null then 'none' when v_cfg.function_apikey like 'eyJ%' then 'jwt' else 'publishable' end,
    'last_kick_at', v_cfg.last_kick_at, 'last_kick_why', v_cfg.last_kick_why, 'answer', v_resp,
    'waiting', (select count(*) from public.notifications where pushed_at is null and created_at > now() - interval '1 hour'),
    'oldest_waiting', (select min(created_at) from public.notifications where pushed_at is null and created_at > now() - interval '1 hour'),
    'retry_on', exists (select 1 from cron.job where jobname = 'shiftora-push-retry' and active));
end;
$$;

-- Admin → Phone alerts → "Check the database’s way": ask the push-alerts function now (its answer shows a moment later)
create or replace function public.admin_push_kick_now()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_id    bigint;
begin
  v_id := private.push_kick('check');
  return jsonb_build_object('asked', v_id is not null);
end;
$$;

revoke all on function private.push_kick(text), private.tg_push_kick(), private.push_retry() from public, anon, authenticated;
revoke all on function public.admin_push_health(), public.admin_push_kick_now() from public, anon;
grant execute on function public.admin_push_health(), public.admin_push_kick_now() to authenticated;

-- ---------------------------------------------------------------------
-- 2. IncAtor instant
-- ---------------------------------------------------------------------
-- the job-site look, also taking the jobs IncAtor just added (p_new)
create or replace function private.incator_check(p_manual boolean, p_new text[])
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_cs      public.company_settings;
  v_at      timestamptz := (select incator_shared_at from private.smart_state where id);
  j         private.incator_jobs;
  v_key     text;
  v_site    uuid;
  v_label   text;
  v_now     text;
  v_created jsonb := '[]'::jsonb;
  v_linked  jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_streetn text;
  v_num     text;
  v_loc     text;
begin
  select * into v_cs from public.company_settings where id;
  update private.smart_state set incator_last_check = now() where id;
  if v_at is null then return jsonb_build_object('looked', 0, 'created', v_created, 'linked', v_linked, 'shared', false); end if;
  perform set_config('app.audit_action', 'incator_check', true);
  -- the latest jobs (how many you chose), and any job IncAtor just added (sent straight away by IncAtor's server)
  for j in select * from private.incator_jobs
            where shared_at = v_at and (rank <= least(v_cs.incator_jobs, 10) or job_key = any (coalesce(p_new[1:10], '{}')))
            order by rank loop
    v_n := v_n + 1;
    v_streetn := private.street_norm(j.street);
    if v_streetn is null then
      update private.incator_jobs set checked_at = now(), note = 'no street in the address' where job_key = j.job_key; continue;
    end if;
    v_num := nullif(lower(regexp_replace(coalesce(j.num, ''), '\s', '', 'g')), '');
    v_loc := nullif(lower(btrim(coalesce(j.locality, ''))), '');
    v_key := coalesce(v_num, '') || '|' || v_streetn || '|' || coalesce(v_loc, '');
    v_label := left(concat_ws(' ', j.num, j.street) || coalesce(', ' || j.locality, ''), 160);
    select id into v_site from public.worksites where incator_key = v_key;
    if v_site is null then
      -- a job site you already have at this address: use it (no new one)
      v_site := private.incator_match(v_num, v_streetn, v_loc);
      if v_site is not null then
        v_now := private.incator_attach(v_site, v_key, j.address, v_label, v_num, j.street, j.locality, j.region, j.postal, now());
        if v_now is not null then
          v_linked := v_linked || jsonb_build_array(jsonb_build_object('worksite_id', v_site, 'label', v_now, 'address', j.address, 'kind', j.kind));
          perform private.add_notification('incator', null, 'IncAtor job at a job site you already have: ' || v_now,
            format('The %s for %s goes to your job site %s (no new job site was made). Anyone who clocks in on %s%s goes there and sees the full address.',
                   case when j.kind = 'work order' then 'work order' else 'job' end, j.address, v_now, j.street, coalesce(', ' || j.locality, '')),
            'admin/groups', jsonb_build_object('worksite_id', v_site, 'address', j.address));
        end if;
      end if;
    end if;
    if v_site is null then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, source, available_for_manual, is_active,
                                    incator_key, incator_address, incator_linked_at)
      values ('incator:' || v_key, v_label, left(j.street, 120), left(j.locality, 120), left(j.region, 80), left(j.postal, 20), 'incator', true, true,
              v_key, left(j.address, 200), now())
      on conflict (site_key) do nothing
      returning id into v_site;
      if v_site is not null then
        v_created := v_created || jsonb_build_array(jsonb_build_object('worksite_id', v_site, 'label', v_label, 'address', j.address, 'kind', j.kind));
        perform private.add_notification('incator', null, 'New job site from IncAtor: ' || v_label,
          format('From the %s for %s. Anyone who clocks in on %s%s goes to this job site and sees the full address.',
                 case when j.kind = 'work order' then 'work order' else 'job' end, j.address, j.street, coalesce(', ' || j.locality, '')),
          'admin/groups', jsonb_build_object('worksite_id', v_site, 'address', j.address));
      else
        select id into v_site from public.worksites where site_key = 'incator:' || v_key;
      end if;
    end if;
    update private.incator_jobs set worksite_id = v_site, checked_at = now(), note = null where job_key = j.job_key;
  end loop;
  return jsonb_build_object('looked', v_n, 'created', v_created, 'linked', v_linked, 'shared', true, 'shared_at', v_at);
end;
$$;

-- the daily look and "Look now" (unchanged: the latest jobs you chose)
create or replace function private.incator_check(p_manual boolean default false)
returns jsonb
language sql security definer set search_path = ''
as $$ select private.incator_check(p_manual, '{}'::text[]); $$;

-- IncAtor's server calls this when its jobs change (no sign-in: the key from linking is the proof)
create or replace function public.incator_push(p_key text, p_jobs jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  l     private.incator_link;
  v_cs  public.company_settings;
  v_n   int;
  v_new text[];
  v_r   jsonb;
begin
  select * into l from private.incator_link where id;
  if not found or p_key is null or length(p_key) < 20 or l.key is distinct from p_key then
    raise exception 'not linked' using errcode = '42501';
  end if;
  if jsonb_typeof(p_jobs) is distinct from 'array' or jsonb_array_length(p_jobs) > 60 then
    raise exception 'Send a list of up to 60 jobs' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'incator_push', true);
  -- jobs Shiftora hasn't seen before (a work order just uploaded, a job just made, one Auto Import just brought in)
  select coalesce(array_agg(k), '{}') into v_new
    from (select e ->> 'key' as k from jsonb_array_elements(p_jobs) e
           where length(coalesce(e ->> 'key', '')) between 1 and 80
             and not exists (select 1 from private.incator_jobs j where j.job_key = e ->> 'key')
           limit 10) x;
  v_n := private.incator_store(p_jobs);
  update private.incator_link set last_fetch = now(), last_fetch_ok = true, last_error = null, last_count = v_n where id;
  select * into v_cs from public.company_settings where id;
  if not coalesce(v_cs.incator_sites, false) then
    return jsonb_build_object('stored', v_n, 'sites', false, 'created', '[]'::jsonb);
  end if;
  v_r := private.incator_check(false, v_new);
  return jsonb_build_object('stored', v_n, 'sites', true, 'new', to_jsonb(v_new), 'looked', v_r -> 'looked',
                            'created', coalesce(v_r -> 'created', '[]'::jsonb), 'linked', coalesce(v_r -> 'linked', '[]'::jsonb));
end;
$$;

revoke all on function private.incator_check(boolean, text[]), private.incator_check(boolean) from public, anon, authenticated;
revoke all on function public.incator_push(text, jsonb) from public, authenticated;
grant execute on function public.incator_push(text, jsonb) to anon;

commit;

-- let the Data API see the new functions straight away
notify pgrst, 'reload schema';
