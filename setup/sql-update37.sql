-- =====================================================================
--  SHIFTORA — DATABASE STEP AK: no second job site for an address you already have
--  Run AFTER steps A to AJ. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  When IncAtor's latest jobs and work orders are looked at, Shiftora first looks for a job site you
--  already have at that address: the same street and town, with the same house number or no house number
--  (for example "Westpoint Drive, Kelowna", made when someone clocked in there). That job site is used,
--  with IncAtor's full address, instead of making a new one. A job site with another house number on the
--  same street is a different job, so it gets its own.
--  It also tidies up: a job site made from IncAtor for an address you already had, with no hours at it yet,
--  is removed and its IncAtor address moves to the job site you had.
--  "How many of the latest jobs to look at" is now 1 to 10.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. How many of the latest jobs: 1 to 10
-- ---------------------------------------------------------------------
update public.company_settings set incator_jobs = 10 where incator_jobs > 10;
alter table public.company_settings drop constraint if exists company_settings_incator_jobs;
alter table public.company_settings add constraint company_settings_incator_jobs check (incator_jobs between 1 and 10);

-- ---------------------------------------------------------------------
-- 2. When a job site got its IncAtor address (a job site you already had counts from then on, not from when it was made)
-- ---------------------------------------------------------------------
alter table public.worksites add column if not exists incator_linked_at timestamptz;
update public.worksites set incator_linked_at = created_at where incator_key is not null and incator_linked_at is null;

-- street types ("st", "street", "ave", "avenue" …): a number right before one is the street's own name ("17 Street"), not a house number
create or replace function private.street_type(p text)
returns boolean
language sql immutable set search_path = ''
as $$
  select regexp_replace(lower(coalesce(p, '')), '[.,]+$', '') = any (array['st','street','ave','av','avenue','rd','road','dr','drive','cres','cr','crescent',
    'pl','place','blvd','boulevard','hwy','highway','ct','crt','court','ln','lane','terr','ter','terrace','pkwy','parkway','cir','circle','cl','close',
    'gt','gate','grv','grove','hts','heights','sq','square','trl','trail','rdg','ridge','pt','point','mtn','mountain','rte','route','way']);
$$;

-- a street name in one standard spelling: "123 W Abc St." → "abcstreet", "3401 17 Street" → "17street" (and "17 Street" stays "17street")
create or replace function private.street_norm(p text)
returns text
language plpgsql immutable set search_path = ''
as $$
declare
  w text[];
  n int;
  i int;
  k text;
  o text := '';
  ab constant jsonb := '{"st":"street","ave":"avenue","av":"avenue","rd":"road","dr":"drive","cres":"crescent","cr":"crescent","pl":"place",
    "blvd":"boulevard","hwy":"highway","ct":"court","crt":"court","ln":"lane","terr":"terrace","ter":"terrace","pkwy":"parkway","cir":"circle",
    "cl":"close","gt":"gate","grv":"grove","hts":"heights","sq":"square","trl":"trail","rdg":"ridge","pt":"point","mtn":"mountain","rte":"route"}';
  dirs constant text[] := array['n', 's', 'e', 'w', 'ne', 'nw', 'se', 'sw', 'north', 'south', 'east', 'west', 'northeast', 'northwest', 'southeast', 'southwest'];
begin
  if p is null or btrim(p) = '' then return null; end if;
  w := regexp_split_to_array(btrim(lower(regexp_replace(p, '[,]+', ' ', 'g'))), '\s+');
  -- the house or unit number in front ("123", "123a", "5-123", "#5", "unit 5"), but not the number of a numbered street
  while coalesce(array_length(w, 1), 0) > 1
        and (w[1] in ('unit', 'suite', 'apt', '-') or (w[1] ~ '^#?[0-9]+[a-z]?(-[0-9]+[a-z]?)?$' and not private.street_type(w[2]))) loop
    w := w[2:];
  end loop;
  n := coalesce(array_length(w, 1), 0);
  for i in 1 .. n loop
    k := regexp_replace(w[i], '\.$', '');
    if k = any (dirs) and (i = 1 or i = n or length(k) > 2) then continue; end if;
    if i > 1 and ab ? k then k := ab ->> k; end if;
    o := o || k;
  end loop;
  return nullif(regexp_replace(o, '[^a-z0-9]', '', 'g'), '');
end;
$$;

-- the house number at the start of an address: "787 Westpoint Dr" → "787", "#5-123 Abc St" → "123",
-- "Westpoint Drive" → null, "17 Street" → null (a numbered street), "3401 17 Street" → "3401"
create or replace function private.house_num(p text)
returns text
language sql immutable set search_path = ''
as $$
  select case when m is not null and not private.street_type(m[2]) then lower(m[1]) end
    from (select regexp_match(btrim(coalesce(p, '')), '^(?:unit\s+|suite\s+|apt\s+)?#?(?:[0-9]+[a-zA-Z]?-)?([0-9]+[a-zA-Z]?)[\s,]+([^\s,]+)', 'i') as m) x;
$$;

-- IncAtor job sites on a numbered street ("3401 17 Street") were filed under the wrong street before: put them right
update public.worksites w
   set incator_key = k.nk
  from (select id, split_part(incator_key, '|', 1) || '|' || private.street_norm(street) || '|' || split_part(incator_key, '|', 3) as nk
          from public.worksites where incator_key is not null and nullif(btrim(street), '') is not null) k
 where w.id = k.id and w.incator_key <> k.nk
   and not exists (select 1 from public.worksites x where x.incator_key = k.nk);
update public.worksites set street_norm = private.street_norm(street) where incator_key is not null;

-- a job site you already have at this address (or null)
--   same street (however it's written) and the same town (when both are known), and
--   the same house number, or a job site without a house number that isn't an IncAtor address yet
create or replace function private.incator_match(p_num text, p_streetn text, p_loc text, p_not uuid default null)
returns uuid
language sql stable set search_path = ''
as $$
  select w.id
    from public.worksites w
   cross join lateral (
     select coalesce(nullif(btrim(w.street), ''), split_part(w.label, ',', 1)) as st,
            lower(nullif(btrim(coalesce(nullif(btrim(w.locality), ''),
                  case when nullif(btrim(w.street), '') is null then nullif(btrim(split_part(w.label, ',', 2)), '') end)), '')) as loc,
            coalesce(private.house_num(w.street), private.house_num(w.label),
                     case when w.incator_key is not null then nullif(split_part(w.incator_key, '|', 1), '') end) as num
   ) x
   where (p_not is null or w.id <> p_not)
     and p_streetn is not null
     and private.street_norm(x.st) = p_streetn
     and (x.loc is null or p_loc is null or x.loc = p_loc)
     and (x.num is not distinct from p_num or p_num is null or (x.num is null and w.incator_key is null))
   order by (x.num is not distinct from p_num) desc, (w.incator_key is not null) desc, w.is_active desc, w.created_at
   limit 1;
$$;

-- give a job site you already have its IncAtor address; one without a house number gets the full address as its name
-- (so whoever clocks in there sees the full address). Returns the name it has now.
create or replace function private.incator_attach(p_site uuid, p_key text, p_address text, p_label text, p_num text,
                                                  p_street text, p_locality text, p_region text, p_postal text, p_at timestamptz)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  v_label text;
begin
  update public.worksites w
     set incator_key = p_key, incator_address = left(p_address, 200), incator_linked_at = coalesce(p_at, now()),
         label = case when p_num is not null and private.house_num(w.street) is null and private.house_num(w.label) is null
                      then left(p_label, 160) else w.label end,
         street = coalesce(nullif(btrim(w.street), ''), left(p_street, 120)),
         locality = coalesce(nullif(btrim(w.locality), ''), left(p_locality, 120)),
         region = coalesce(w.region, left(p_region, 80)),
         postal_code = coalesce(w.postal_code, left(p_postal, 20)),
         is_active = true
   where w.id = p_site and w.incator_key is null
   returning w.label into v_label;
  return v_label;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. The daily look (and "Look now"): a job site you already have is used instead of a new one
-- ---------------------------------------------------------------------
create or replace function private.incator_check(p_manual boolean default false)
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
  for j in select * from private.incator_jobs where shared_at = v_at order by rank limit least(v_cs.incator_jobs, 10) loop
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

-- ---------------------------------------------------------------------
-- 4. Tidy up: job sites made from IncAtor for an address you already had
--    No hours there yet: removed, and the IncAtor address moves to the job site you had.
--    Hours already there: kept, and you get an alert to merge them (Job sites → Merge).
-- ---------------------------------------------------------------------
do $$
declare
  d       public.worksites;
  m       public.worksites;
  v_id    uuid;
  v_now   text;
  v_moved int := 0;
  v_kept  int := 0;
begin
  perform set_config('app.audit_action', 'incator_dedupe', true);
  for d in select * from public.worksites where source = 'incator' and incator_key is not null order by created_at desc loop
    v_id := private.incator_match(nullif(split_part(d.incator_key, '|', 1), ''), split_part(d.incator_key, '|', 2),
                                  nullif(split_part(d.incator_key, '|', 3), ''), d.id);
    if v_id is null then continue; end if;
    select * into m from public.worksites where id = v_id;
    if m.created_at >= d.created_at then continue; end if;      -- keep the job site you had first
    if exists (select 1 from public.shifts where worksite_id = d.id) then
      v_kept := v_kept + 1;
      perform private.add_notification('incator', null, 'Two job sites for one address: ' || d.label,
        format('%s (from IncAtor) and %s are the same address. Merge them in Job sites so the hours are together.', d.label, m.label),
        'admin/groups', jsonb_build_object('worksite_id', d.id, 'into', m.id));
      continue;
    end if;
    update private.incator_jobs set worksite_id = m.id where worksite_id = d.id;
    update public.worksites set incator_key = null where id = d.id;
    begin
      delete from public.worksites where id = d.id;
    exception when foreign_key_violation then
      update public.worksites set is_active = false, available_for_manual = false where id = d.id;   -- can't be removed: Completed
    end;
    if m.incator_key is null then
      v_now := private.incator_attach(m.id, d.incator_key, coalesce(d.incator_address, d.label), d.label,
                                      nullif(split_part(d.incator_key, '|', 1), ''), d.street, d.locality, d.region, d.postal_code,
                                      coalesce(d.incator_linked_at, d.created_at));
    end if;
    v_moved := v_moved + 1;
  end loop;
  raise notice 'Job sites from IncAtor for an address you already had: % tidied up, % kept (they have hours: merge them in Job sites)', v_moved, v_kept;
end $$;

-- ---------------------------------------------------------------------
-- 5. Clock-in: a job site you already had counts from when it got its IncAtor address
--    (otherwise the same as step AI)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.clock_in(p_request_id uuid, p_method text, p_worksite_id uuid DEFAULT NULL::uuid, p_location jsonb DEFAULT NULL::jsonb, p_custom_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_me    uuid := private.current_employee_id();
  v_cs    public.company_settings := private.settings();
  v_shift public.shifts;
  v_site  uuid;
  v_group uuid;
  v_street text; v_loc text; v_key text; v_label text;
  v_lat numeric; v_lon numeric; v_acc numeric;
  v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;

  -- One clock action at a time per employee (double taps, two devices).
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));

  -- Same request repeated (e.g. network dropped after saving): return the saved shift.
  select * into v_shift from public.shifts where clock_in_request_id = p_request_id;
  if found then
    if v_shift.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_shift.id) || jsonb_build_object('repeated_request', true);
  end if;

  if exists (select 1 from public.shifts where employee_id = v_me and clock_out_at is null) then
    raise exception 'You are already clocked in. Clock out first.' using errcode = 'P0001', hint = 'ALREADY_CLOCKED_IN';
  end if;

  if p_method = 'device' then
    if v_cs.location_mode = 'manual_only' then
      raise exception 'Location clock-in is turned off. Please choose a worksite.' using errcode = '22023';
    end if;
    begin
      v_lat := (p_location ->> 'latitude')::numeric;
      v_lon := (p_location ->> 'longitude')::numeric;
      v_acc := nullif(p_location ->> 'accuracy', '')::numeric;
    exception when others then
      raise exception 'Invalid location data' using errcode = '22023';
    end;
    if v_lat is null or v_lon is null or v_lat not between -90 and 90 or v_lon not between -180 and 180 then
      raise exception 'Invalid location data' using errcode = '22023';
    end if;
    v_street := nullif(btrim(regexp_replace(coalesce(p_location ->> 'street', ''), '\s+', ' ', 'g')), '');
    v_loc    := nullif(btrim(regexp_replace(coalesce(p_location ->> 'locality', ''), '\s+', ' ', 'g')), '');
    if v_street is null then
      raise exception 'The street could not be determined from your location.' using errcode = '22023', hint = 'NO_STREET';
    end if;
    if length(v_street) > 120 or length(coalesce(v_loc, '')) > 120 then
      raise exception 'Location text is too long' using errcode = '22023';
    end if;
    v_key := 'street:' || lower(v_street)
             || case when v_cs.grouping_mode = 'street_locality' then '|' || lower(coalesce(v_loc, '')) else '' end;
    v_label := v_street || coalesce(', ' || v_loc, '');
    -- a job address from IncAtor on this street (Admin settings → Location and worksites): the hours go there
    if v_cs.incator_sites then
      select w.id into v_site from public.worksites w
       where w.incator_key is not null and w.is_active and w.street_norm = private.street_norm(v_street)
         and (w.locality_norm is null or w.locality_norm = lower(coalesce(v_loc, '')))
         and (coalesce(w.incator_linked_at, w.created_at) > now() - interval '60 days'
              or exists (select 1 from public.shifts s where s.worksite_id = w.id and s.clock_in_at > now() - interval '30 days'))
       order by coalesce(w.incator_linked_at, w.created_at) desc limit 1;
    end if;
    if v_site is null then
    -- a street whose site was merged into another one by the administrator goes to that site
    select w.id into v_site from public.worksite_aliases al join public.worksites w on w.id = al.worksite_id
     where al.site_key = v_key;
    if v_site is null and not exists (select 1 from public.worksite_aliases where site_key = v_key) then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, country, latitude, longitude, source, created_by)
      values (v_key, v_label, v_street, v_loc, left(p_location ->> 'region', 80), left(p_location ->> 'postal_code', 20),
              left(p_location ->> 'country', 80), round(v_lat, 6), round(v_lon, 6), 'device', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key;
    end if;
    end if;
    if v_site is null then
      raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
    end if;
    -- working at a Completed site again makes it Active
    update public.worksites set is_active = true where id = v_site and not is_active;

  elsif p_method = 'manual' then
    if v_cs.location_mode = 'device_only' then
      v_waived := private.take_location_waiver(v_me, 'clock_in');
      if not v_waived then
        raise exception 'Manual worksite selection is turned off. Please allow location access.' using errcode = '22023';
      end if;
    end if;
    if p_worksite_id is not null then
      select id into v_site from public.worksites where id = p_worksite_id and is_active and available_for_manual;
      if v_site is null then
        raise exception 'That worksite is not available for manual selection.' using errcode = '22023';
      end if;
    elsif (v_cs.allow_custom_manual_sites or v_waived) and length(btrim(coalesce(p_custom_label, ''))) between 2 and 120 then
      v_label := btrim(regexp_replace(p_custom_label, '\s+', ' ', 'g'));
      v_key := 'manual:' || lower(v_label);
      insert into public.worksites (site_key, label, source, created_by)
      values (v_key, v_label, 'employee_manual', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key and is_active;
      if v_site is null then
        raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
      end if;
    else
      raise exception 'Please choose a worksite.' using errcode = '22023';
    end if;
  else
    raise exception 'Unknown clock-in method' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', 'clock_in', true);
  v_group := private.open_group_for(v_me, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_method,
                             clock_in_latitude, clock_in_longitude, clock_in_accuracy_m, clock_in_request_id, source)
  values (v_me, v_group, v_site, case when p_method = 'device' then 'device' else 'manual' end,
          round(v_lat, 6), round(v_lon, 6), v_acc, p_request_id, 'employee')
  returning * into v_shift;
  if v_waived then perform private.note_location_waiver(v_me, 'clock_in', v_shift.id); end if;
  return private.shift_json(v_shift.id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another recorded shift. Contact your administrator.' using errcode = '23P01';
end;
$function$;

-- ---------------------------------------------------------------------
-- 6. Admin settings status: which IncAtor jobs went to a job site you already had
-- ---------------------------------------------------------------------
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
    'jobs', (select coalesce(jsonb_agg(jsonb_build_object('address', j.address, 'kind', j.kind, 'date', j.job_date, 'site', w.label, 'worksite_id', w.id, 'note', j.note,
                                                          'existing', w.source is distinct from 'incator')
                                       order by j.rank), '[]'::jsonb)
               from (select * from private.incator_jobs where shared_at = st.incator_shared_at order by rank limit least(v_cs.incator_jobs, 10)) j
               left join public.worksites w on w.id = j.worksite_id),
    'sites', (select coalesce(jsonb_agg(jsonb_build_object('worksite_id', id, 'label', label, 'created_at', created_at, 'is_active', is_active) order by created_at desc), '[]'::jsonb)
                from (select * from public.worksites where incator_key is not null order by coalesce(incator_linked_at, created_at) desc limit 10) w));
end;
$function$;

revoke all on function private.street_type(text), private.house_num(text), private.incator_match(text, text, text, uuid),
  private.incator_attach(uuid, text, text, text, text, text, text, text, text, timestamptz), private.incator_check(boolean) from public, anon, authenticated;
revoke all on function public.admin_incator_status() from public, anon;
grant execute on function public.admin_incator_status() to authenticated;

commit;
