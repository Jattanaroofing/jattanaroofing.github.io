-- =====================================================================
--  SHIFTORA — DATABASE STEP AR: more accurate weather for the rain alert
--  Run AFTER step AQ. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  The evening rain alert used the forecast for the nearest town. Now it uses the forecast for each job site's
--  exact spot: Environment Canada's high-resolution model (HRDPS, 2.5 km; through Open-Meteo, free, no key),
--  hour by hour during work hours (7 AM – 5 PM): how many mm, from what time, and the chance of rain.
--  If that service doesn't answer, it still uses the nearest town's forecast, like before.
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. When it finishes, Supabase shows
--  "Success. No rows returned".
-- =====================================================================
begin;

-- one Open-Meteo answer (hourly, the job site's own time zone) → rain during work hours on that day
create or replace function private.rain_read_point(p_content text, p_date date)
returns jsonb
language plpgsql immutable set search_path = ''
as $$
declare
  v_doc  jsonb;
  v_t    jsonb; v_p jsonb; v_r jsonb; v_c jsonb;
  n      int;
  i      int;
  v_hr   int;
  v_any  boolean := false;
  v_pop  int;
  v_mm   numeric := 0;
  v_from int;
  v_code int;
  v_pp   int;
  v_ra   numeric;
  v_storm boolean := false;
  v_snow boolean := false;
  v_wet  boolean;
  v_sum  text;
begin
  begin v_doc := p_content::jsonb; exception when others then return null; end;
  v_t := v_doc #> '{hourly,time}'; v_p := v_doc #> '{hourly,precipitation_probability}';
  v_r := v_doc #> '{hourly,precipitation}'; v_c := v_doc #> '{hourly,weather_code}';
  if jsonb_typeof(v_t) is distinct from 'array' then return null; end if;
  n := jsonb_array_length(v_t);
  for i in 0 .. n - 1 loop
    continue when left(v_t ->> i, 10) <> p_date::text;
    v_hr := substr(v_t ->> i, 12, 2)::int;
    continue when v_hr < 8 or v_hr > 17;   -- 7 AM to 5 PM (each value is for the hour before its time)
    v_any := true;
    v_pp := case when jsonb_typeof(v_p -> i) = 'number' then (v_p ->> i)::numeric::int end;
    v_ra := case when jsonb_typeof(v_r -> i) = 'number' then (v_r ->> i)::numeric end;
    v_code := case when jsonb_typeof(v_c -> i) = 'number' then (v_c ->> i)::numeric::int end;
    if v_pp is not null then v_pop := greatest(coalesce(v_pop, 0), v_pp); end if;
    v_mm := v_mm + coalesce(v_ra, 0);
    if v_code >= 95 then v_storm := true; end if;
    if v_code between 71 and 77 or v_code between 85 and 86 then v_snow := true; end if;
    if v_from is null and (coalesce(v_ra, 0) >= 0.2 or (coalesce(v_pp, 0) >= 60 and (v_code between 51 and 67 or v_code between 71 and 86 or v_code >= 95))) then
      v_from := v_hr - 1;
    end if;
  end loop;
  if not v_any then return jsonb_build_object('city', null, 'summary', null, 'pop', null, 'found', false, 'source', 'point'); end if;
  v_wet := v_mm >= 0.5 or v_storm or (v_from is not null and coalesce(v_pop, 0) >= 50);
  v_sum := case when v_storm then 'Thunderstorms' when v_snow and v_wet then 'Snow' when v_wet then 'Rain' when v_mm > 0 then 'A few drops' else 'Dry' end
           || case when v_from is not null and v_wet then ' from ' || to_char(make_time(v_from, 0, 0), 'FMHH12 AM') else '' end
           || case when v_mm >= 0.1 then format(', about %s mm', round(v_mm, 1)) else '' end
           || ' (7 AM – 5 PM)';
  return jsonb_build_object('city', null, 'summary', v_sum, 'pop', v_pop, 'found', true, 'words', v_wet, 'mm', round(v_mm, 1),
                            'from_hour', v_from, 'source', 'point');
end;
$$;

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
  v_pt    bigint;
begin
  for v_s in select * from jsonb_array_elements(v_sites) loop
    v_lat := (v_s ->> 'lat')::numeric; v_lon := (v_s ->> 'lon')::numeric;
    v_id := null; v_pt := null;
    begin
      v_pt := net.http_get(
        url := format('https://api.open-meteo.com/v1/gem?latitude=%s&longitude=%s&hourly=precipitation,precipitation_probability,weather_code&timezone=auto&forecast_days=3',
                      round(v_lat, 5), round(v_lon, 5)),
        headers := '{"Accept": "application/json"}'::jsonb, timeout_milliseconds := 20000);
    exception when others then
      raise notice 'Point forecast request not sent (%)', sqlerrm;
    end;
    begin
      v_id := net.http_get(
        url := format('https://api.weather.gc.ca/collections/citypageweather-realtime/items?f=json&lang=en&limit=20&bbox=%s,%s,%s,%s',
                      round(v_lon - 1.0, 3), round(v_lat - 0.65, 3), round(v_lon + 1.0, 3), round(v_lat + 0.65, 3)),
        headers := '{"Accept": "application/json"}'::jsonb, timeout_milliseconds := 20000);
    exception when others then
      raise notice 'Forecast request not sent (%)', sqlerrm;
    end;
    v_out := v_out || jsonb_build_array(v_s || jsonb_build_object('request_id', v_pt, 'request_id_ec', v_id));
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
  v_ec      text;
  v_eccode  int;
begin
  select * into v_row from private.rain_checks where for_date = p_date for update;
  if not found or v_row.finished_at is not null then return to_jsonb(v_row); end if;
  select * into v_cs from public.company_settings where id;
  for v_s in select * from jsonb_array_elements(v_row.sites) loop
    v_content := null; v_code := null; v_one := null; v_ec := null; v_eccode := null;
    if (v_s ->> 'request_id') is not null then
      select r.content, r.status_code into v_content, v_code from net._http_response r where r.id = (v_s ->> 'request_id')::bigint;
    end if;
    if (v_s ->> 'request_id_ec') is not null then
      select r.content, r.status_code into v_ec, v_eccode from net._http_response r where r.id = (v_s ->> 'request_id_ec')::bigint;
    end if;
    -- 1. the job site's exact spot: Environment Canada's 2.5 km model (through Open-Meteo), 7 AM – 5 PM
    if v_code between 200 and 299 then v_one := private.rain_read_point(v_content, p_date); end if;
    if not coalesce((v_one ->> 'found')::boolean, false) then
      -- 2. not there (yet): wait for it, then use the nearest town's forecast
      if v_content is null and (v_s ->> 'request_id') is not null and now() < v_row.requested_at + interval '20 minutes' then
        v_missing := v_missing + 1; continue;
      end if;
      if v_ec is null then
        if (v_s ->> 'request_id_ec') is not null and now() < v_row.requested_at + interval '20 minutes' then v_missing := v_missing + 1; continue; end if;
        if v_content is null then v_missing := v_missing + 1; continue; end if;
      elsif v_eccode between 200 and 299 then
        v_one := private.rain_read(v_ec, (v_s ->> 'lat')::numeric, (v_s ->> 'lon')::numeric, p_date);
        v_code := v_eccode;
      end if;
    end if;
    v_is_wet := coalesce((v_one ->> 'found')::boolean, false) and coalesce((v_one ->> 'words')::boolean, false)
                and coalesce((v_one ->> 'pop')::int, 100) >= v_cs.rain_alert_chance;
    v_r := jsonb_build_object('label', v_s ->> 'label', 'worksite_id', v_s ->> 'worksite_id', 'scheduled', v_s -> 'scheduled',
                              'city', v_one ->> 'city', 'summary', v_one ->> 'summary', 'pop', (v_one ->> 'pop')::int,
                              'source', coalesce(v_one ->> 'source', 'town'), 'mm', (v_one ->> 'mm')::numeric,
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
        || '. Tap to send a rain-day notice. Forecast: Environment Canada (2.5 km model at each job site).',
      'admin/schedule?rain=' || p_date::text,
      jsonb_build_object('for_date', p_date, 'sites', v_wet));
    update private.rain_checks set notified = true where for_date = p_date;
  end if;
  return (select to_jsonb(c) from private.rain_checks c where for_date = p_date);
end;
$$;

revoke all on function private.rain_read_point(text, date) from public, anon, authenticated;

commit;

notify pgrst, 'reload schema';
