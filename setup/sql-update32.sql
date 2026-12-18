-- =====================================================================
--  SHIFTORA — DATABASE STEP AF: automatic clock-in, Completed job sites,
--  pay stubs, "confirmed" notifications
--  Run AFTER steps A to AE. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Automatic clock-in, set per employee by an administrator:
--      - at a set time on chosen week days (once, or every week), and/or
--      - together with another employee: when that person clocks in, starts
--        lunch, ends lunch or clocks out, this employee does too, at the
--        same time and place. The other person isn't shown anything.
--    The shift is marked "Auto". The employee can still punch by hand.
--    Administrators get a notification for every automatic punch.
--  * Job sites: "Turned off" is now "Completed". A site is marked
--    Completed automatically when its crew has clocked in somewhere else
--    for 2 work days (can be changed or turned off). Clocking in at a
--    Completed site by location makes it Active again.
--  * Pay stubs with the company letterhead (Summary -> Pay stubs).
--  * Administrators are told when an employee confirms a schedule or notice.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- (a small repair from step AB: changing an accepted policy copy was refused with an unclear error)
create or replace function private.tg_policy_keep()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and tg_table_name = 'employee_policies' then
    if (to_jsonb(new) ->> 'created_by') is null and (to_jsonb(old) ->> 'created_by') is not null
       and (to_jsonb(new) - 'created_by') = (to_jsonb(old) - 'created_by') then
      return new;   -- the administrator who wrote it was deleted
    end if;
  end if;
  raise exception 'Policy versions and accepted copies are kept for good and can’t be changed or deleted' using errcode = '42501';
end;
$$;

-- ---------------------------------------------------------------------
-- 1. Settings and new columns
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists site_auto_complete boolean not null default true;
alter table public.company_settings add column if not exists site_complete_days integer not null default 2;
alter table public.company_settings drop constraint if exists company_settings_site_complete_days_check;
alter table public.company_settings add constraint company_settings_site_complete_days_check check (site_complete_days between 1 and 60);

alter table public.worksites add column if not exists completed_at timestamptz;
alter table public.worksites add column if not exists completed_auto boolean not null default false;
alter table public.worksites add column if not exists activated_at timestamptz;

alter table public.shifts add column if not exists auto_kind text;
alter table public.shifts drop constraint if exists shifts_auto_kind_check;
alter table public.shifts add constraint shifts_auto_kind_check check (auto_kind in ('follow', 'schedule'));
alter table public.shifts add column if not exists auto_from_shift_id uuid;      -- the other person's shift (no link kept if that shift is deleted)
alter table public.shifts add column if not exists auto_punches text[] not null default '{}';   -- 'in', 'lunch_start', 'lunch_end', 'out'
create index if not exists shifts_auto_from_idx on public.shifts (auto_from_shift_id) where auto_from_shift_id is not null;
alter table public.shift_breaks add column if not exists auto_follow text[] not null default '{}';   -- 'start', 'end'

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense',
                  'auto_punch', 'confirmed'));

-- ---------------------------------------------------------------------
-- 2. Job sites: Completed
-- ---------------------------------------------------------------------
create or replace function private.tg_worksite_status()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.is_active and not old.is_active then
    new.activated_at := now(); new.completed_at := null; new.completed_auto := false;
  elsif old.is_active and not new.is_active then
    new.completed_at := now();
    new.completed_auto := coalesce(current_setting('timeclock.site_auto', true), '') = 'on';
  end if;
  return new;
end;
$$;
drop trigger if exists worksites_status on public.worksites;
create trigger worksites_status before update of is_active on public.worksites
  for each row execute function private.tg_worksite_status();

-- A site is Completed when someone from its last day's crew has since clocked in elsewhere on N work days
-- (and nobody has clocked in at the site since). p_employee: only look at that person's earlier sites.
create or replace function private.auto_complete_sites(p_employee uuid default null)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_n integer;
begin
  if not v_cs.site_auto_complete then return 0; end if;
  perform set_config('timeclock.site_auto', 'on', true);
  with last_day as (
    select s.worksite_id, max(private.local_date(s.clock_in_at)) as d
      from public.shifts s group by s.worksite_id)
  update public.worksites w
     set is_active = false
    from last_day l
   where l.worksite_id = w.id and w.is_active
     and not exists (select 1 from public.shifts o where o.worksite_id = w.id and o.clock_out_at is null)
     and exists (
       select 1 from public.shifts c
        where c.worksite_id = w.id and private.local_date(c.clock_in_at) = l.d
          and (p_employee is null or c.employee_id = p_employee)
          and (select count(distinct private.local_date(x.clock_in_at)) from public.shifts x
                where x.employee_id = c.employee_id and x.worksite_id <> w.id
                  and private.local_date(x.clock_in_at) > greatest(l.d, coalesce(private.local_date(w.activated_at), l.d))) >= v_cs.site_complete_days);
  get diagnostics v_n = row_count;
  perform set_config('timeclock.site_auto', 'off', true);
  return v_n;
end;
$$;

create or replace function private.tg_shift_site_complete()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  begin
    perform private.auto_complete_sites(new.employee_id);
  exception when others then null;   -- never stops a clock-in
  end;
  return null;
end;
$$;
drop trigger if exists shifts_y_site_complete on public.shifts;
create trigger shifts_y_site_complete after insert on public.shifts
  for each row execute function private.tg_shift_site_complete();

-- the button on a job site card
create or replace function public.admin_set_worksite_status(p_worksite_id uuid, p_active boolean)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_w public.worksites;
begin
  perform set_config('app.audit_action', 'admin_set_worksite_status', true);
  update public.worksites set is_active = coalesce(p_active, true) where id = p_worksite_id returning * into v_w;
  if not found then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  return jsonb_build_object('id', v_w.id, 'is_active', v_w.is_active, 'completed_at', v_w.completed_at);
end;
$$;

-- clocking in by location at a Completed site makes it Active again (the rest is unchanged)
create or replace function public.clock_in(
  p_request_id   uuid,
  p_method       text,
  p_worksite_id  uuid default null,
  p_location     jsonb default null,
  p_custom_label text default null
)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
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
$$;

-- ---------------------------------------------------------------------
-- 3. Automatic clock-in
-- ---------------------------------------------------------------------
create table if not exists public.auto_clock (
  employee_id          uuid primary key references public.employees(id) on delete cascade,
  schedule_enabled     boolean not null default false,
  schedule_time        time,
  schedule_days        smallint[] not null default '{}',          -- 0 = Sunday ... 6 = Saturday
  schedule_repeat      text not null default 'weekly' check (schedule_repeat in ('once', 'weekly')),
  schedule_worksite_id uuid references public.worksites(id) on delete set null,
  schedule_out_time    time,
  schedule_last_in     date,
  schedule_last_out    date,
  follow_enabled       boolean not null default false,
  follow_employee_id   uuid references public.employees(id) on delete set null,
  updated_at           timestamptz not null default now(),
  updated_by           uuid,
  check (follow_employee_id is distinct from employee_id)
);
create index if not exists auto_clock_follow_idx on public.auto_clock (follow_employee_id) where follow_enabled;
alter table public.auto_clock enable row level security;
revoke all on public.auto_clock from anon, authenticated;   -- administrators only, through the functions below

-- clocks someone in without their phone. Returns the new shift, or null when they're already on the clock.
create or replace function private.auto_clock_in(p_emp uuid, p_site uuid, p_lat numeric, p_lon numeric, p_acc numeric, p_method text,
                                                 p_kind text, p_from_shift uuid, p_at timestamptz)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare v_id uuid; v_group uuid; v_was text := current_setting('app.audit_action', true);
begin
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_emp::text, 0));
  if not exists (select 1 from public.employee_access where employee_id = p_emp and status = 'active') then return null; end if;
  if exists (select 1 from public.shifts where employee_id = p_emp and clock_out_at is null) then return null; end if;
  update public.worksites set is_active = true where id = p_site and not is_active;
  v_group := private.open_group_for(p_emp, p_site);
  perform set_config('app.audit_action', 'auto_clock_in', true);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_at, clock_in_method, clock_in_latitude, clock_in_longitude,
                             clock_in_accuracy_m, clock_in_request_id, source, auto_kind, auto_from_shift_id, auto_punches)
  values (p_emp, v_group, p_site, coalesce(p_at, now()), p_method, round(p_lat, 6), round(p_lon, 6), p_acc, gen_random_uuid(), 'employee',
          p_kind, p_from_shift, array['in'])
  returning id into v_id;
  perform set_config('app.audit_action', coalesce(v_was, ''), true);
  return v_id;
end;
$$;

create or replace function private.auto_clock_out(p_shift uuid, p_at timestamptz, p_lunch integer, p_lat numeric, p_lon numeric, p_acc numeric,
                                                  p_street text, p_kind text, p_from_shift uuid)
returns boolean
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_s   public.shifts;
  v_cs  public.company_settings := private.settings();
  v_at  timestamptz;
  v_lunch integer;
  v_was text := current_setting('app.audit_action', true);
begin
  select * into v_s from public.shifts where id = p_shift for update;
  if not found or v_s.clock_out_at is not null then return false; end if;
  v_at := greatest(coalesce(v_s.clock_out_pending_at, p_at, now()), v_s.clock_in_at + interval '1 minute');
  -- used only when no lunch was punched: never as long as the shift
  v_lunch := greatest(0, least(coalesce(p_lunch, 0), v_cs.max_lunch_minutes, floor(extract(epoch from v_at - v_s.clock_in_at) / 60)::integer - 1));
  perform set_config('app.audit_action', 'auto_clock_out', true);
  update public.shifts
     set clock_out_pending_at = v_at, auto_punches = array_append(auto_punches, 'out'),
         auto_kind = coalesce(auto_kind, p_kind), auto_from_shift_id = coalesce(auto_from_shift_id, p_from_shift)
   where id = p_shift;
  perform private.finish_clock_out(p_shift, v_lunch, gen_random_uuid(),
    case when p_lat is not null and p_lon is not null
         then jsonb_build_object('latitude', p_lat, 'longitude', p_lon, 'accuracy', p_acc, 'street', p_street) end);
  perform set_config('app.audit_action', coalesce(v_was, ''), true);
  return true;
end;
$$;

create or replace function private.auto_punch_failed(p_emp uuid, p_what text, p_error text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform private.add_notification('auto_punch', p_emp,
    coalesce(private.person_name(p_emp), 'An employee') || ' couldn’t be ' || p_what || ' automatically', left(p_error, 300),
    'admin/hours', jsonb_build_object('failed', true));
exception when others then null;
end;
$$;

-- "with another employee": their clock-in and clock-out
create or replace function private.tg_follow_shift()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_f record;
begin
  if tg_op = 'INSERT' then
    if new.clock_out_at is not null or new.hours_only or new.clock_in_at < now() - interval '15 minutes' then return null; end if;
    for v_f in select a.employee_id from public.auto_clock a where a.follow_enabled and a.follow_employee_id = new.employee_id loop
      begin
        perform private.auto_clock_in(v_f.employee_id, new.worksite_id, new.clock_in_latitude, new.clock_in_longitude, new.clock_in_accuracy_m,
                                      new.clock_in_method, 'follow', new.id, new.clock_in_at);
      exception when others then
        perform private.auto_punch_failed(v_f.employee_id, 'clocked in', sqlerrm);
      end;
    end loop;
  elsif old.clock_out_at is null and new.clock_out_at is not null and not new.hours_only then
    for v_f in select s.id, s.employee_id from public.auto_clock a
                 join public.shifts s on s.employee_id = a.employee_id and s.clock_out_at is null and s.clock_in_at < new.clock_out_at
                where a.follow_enabled and a.follow_employee_id = new.employee_id loop
      begin
        perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_f.employee_id::text, 0));
        perform private.auto_clock_out(v_f.id, new.clock_out_at, new.lunch_minutes, new.clock_out_latitude, new.clock_out_longitude,
                                       new.clock_out_accuracy_m, new.clock_out_street, 'follow', new.id);
      exception when others then
        perform private.auto_punch_failed(v_f.employee_id, 'clocked out', sqlerrm);
      end;
    end loop;
  end if;
  return null;
end;
$$;
drop trigger if exists shifts_z_follow on public.shifts;
create trigger shifts_z_follow after insert or update of clock_out_at on public.shifts
  for each row execute function private.tg_follow_shift();

-- ... and their lunch
create or replace function private.tg_follow_break()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_f record; v_was text := current_setting('app.audit_action', true);
begin
  if tg_op = 'INSERT' then
    if new.started_at < now() - interval '15 minutes' or new.ended_at is not null then return null; end if;
    for v_f in select s.id, s.employee_id from public.auto_clock a
                 join public.shifts s on s.employee_id = a.employee_id and s.clock_out_at is null and s.clock_out_pending_at is null
                                     and s.clock_in_at <= new.started_at
                where a.follow_enabled and a.follow_employee_id = new.employee_id
                  and not exists (select 1 from public.shift_breaks b where b.shift_id = s.id and b.ended_at is null) loop
      begin
        perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_f.employee_id::text, 0));
        perform set_config('app.audit_action', 'auto_start_lunch', true);
        insert into public.shift_breaks (shift_id, employee_id, started_at, start_request_id, start_latitude, start_longitude, start_accuracy_m, start_street, auto_follow)
        values (v_f.id, v_f.employee_id, new.started_at, gen_random_uuid(), new.start_latitude, new.start_longitude, new.start_accuracy_m, new.start_street, array['start']);
        update public.shifts set auto_punches = array_append(auto_punches, 'lunch_start'), auto_kind = coalesce(auto_kind, 'follow'),
               auto_from_shift_id = coalesce(auto_from_shift_id, new.shift_id)
         where id = v_f.id;
      exception when others then
        perform private.auto_punch_failed(v_f.employee_id, 'put on lunch', sqlerrm);
      end;
    end loop;
  elsif old.ended_at is null and new.ended_at is not null then
    for v_f in select b.id, b.shift_id, s.employee_id from public.auto_clock a
                 join public.shifts s on s.employee_id = a.employee_id and s.clock_out_at is null
                 join public.shift_breaks b on b.shift_id = s.id and b.ended_at is null
                where a.follow_enabled and a.follow_employee_id = new.employee_id loop
      begin
        perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_f.employee_id::text, 0));
        perform set_config('app.audit_action', 'auto_end_lunch', true);
        update public.shift_breaks
           set ended_at = greatest(new.ended_at, started_at), end_request_id = gen_random_uuid(), end_latitude = new.end_latitude,
               end_longitude = new.end_longitude, end_accuracy_m = new.end_accuracy_m, end_street = new.end_street,
               auto_follow = array_append(auto_follow, 'end')
         where id = v_f.id and ended_at is null;
        update public.shifts set auto_punches = array_append(auto_punches, 'lunch_end'), auto_kind = coalesce(auto_kind, 'follow'),
               auto_from_shift_id = coalesce(auto_from_shift_id, new.shift_id)
         where id = v_f.shift_id;
      exception when others then
        perform private.auto_punch_failed(v_f.employee_id, 'taken off lunch', sqlerrm);
      end;
    end loop;
  end if;
  perform set_config('app.audit_action', coalesce(v_was, ''), true);
  return null;
end;
$$;
drop trigger if exists shift_breaks_z_follow on public.shift_breaks;
create trigger shift_breaks_z_follow after insert or update of ended_at on public.shift_breaks
  for each row execute function private.tg_follow_break();

-- "at a set time": checked every minute
create or replace function private.run_auto_clock()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_now   timestamp := now() at time zone v_cs.time_zone;
  v_today date := v_now::date;
  v_dow   smallint := extract(dow from v_now)::smallint;
  r       public.auto_clock;
  v_site  public.worksites;
  v_open  public.shifts;
  v_id    uuid;
  v_n     integer := 0;
  v_in_done boolean;
begin
  for r in select * from public.auto_clock where schedule_enabled and schedule_time is not null loop
    begin
      -- "once" that already ran on an earlier day is finished
      if r.schedule_repeat = 'once' and r.schedule_last_in is not null and r.schedule_last_in < v_today then
        update public.auto_clock set schedule_enabled = false where employee_id = r.employee_id;
        continue;
      end if;
      if not (v_dow = any (r.schedule_days)) then continue; end if;
      v_in_done := r.schedule_last_in is not distinct from v_today;
      if not v_in_done and v_now >= v_today + r.schedule_time and v_now < v_today + r.schedule_time + interval '30 minutes' then
        select * into v_site from public.worksites where id = r.schedule_worksite_id;
        if v_site.id is null then
          perform private.auto_punch_failed(r.employee_id, 'clocked in', 'The job site of their automatic clock-in no longer exists. Choose another one (Employees → Auto clock in).');
        else
          v_id := private.auto_clock_in(r.employee_id, v_site.id, v_site.latitude, v_site.longitude, null, 'admin', 'schedule', null,
                                        (v_today + r.schedule_time) at time zone v_cs.time_zone);
          if v_id is not null then v_n := v_n + 1; end if;
        end if;
        update public.auto_clock
           set schedule_last_in = v_today,
               schedule_enabled = not (schedule_repeat = 'once' and schedule_out_time is null)
         where employee_id = r.employee_id;
        v_in_done := true;
      end if;
      if r.schedule_out_time is not null and r.schedule_last_out is distinct from v_today
         and v_now >= v_today + r.schedule_out_time and v_now < v_today + r.schedule_out_time + interval '30 minutes' then
        select * into v_open from public.shifts where employee_id = r.employee_id and clock_out_at is null;
        if found and v_open.clock_in_at < (v_today + r.schedule_out_time) at time zone v_cs.time_zone then
          perform pg_advisory_xact_lock(hashtextextended('timeclock:' || r.employee_id::text, 0));
          if private.auto_clock_out(v_open.id, (v_today + r.schedule_out_time) at time zone v_cs.time_zone, v_cs.default_lunch_minutes,
                                    null, null, null, null, 'schedule', null) then v_n := v_n + 1; end if;
        end if;
        update public.auto_clock
           set schedule_last_out = v_today, schedule_enabled = not (schedule_repeat = 'once')
         where employee_id = r.employee_id;
      end if;
    exception when others then
      perform private.auto_punch_failed(r.employee_id, 'clocked in or out', sqlerrm);
      update public.auto_clock set schedule_last_in = v_today where employee_id = r.employee_id and schedule_last_in is distinct from v_today
         and v_now >= v_today + schedule_time;
    end;
  end loop;
  return v_n;
end;
$$;

do $$
begin
  create extension if not exists pg_cron with schema pg_catalog;
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-auto-clock';
  perform cron.schedule('shiftora-auto-clock', '* * * * *', 'select private.run_auto_clock();');
exception when others then
  raise notice 'Schedule not set up (%). Automatic clock-in at a set time needs Supabase''s pg_cron.', sqlerrm;
end $$;

-- administrators are told about every automatic punch (and never the person whose clock was followed)
create or replace function private.auto_how(p_shift public.shifts)
returns text
language sql stable security definer set search_path = ''
as $$
  select case when p_shift.auto_kind = 'schedule' then 'at the set time'
              else coalesce('with ' || (select private.person_name(s.employee_id) from public.shifts s where s.id = p_shift.auto_from_shift_id), 'automatically') end;
$$;

create or replace function private.tg_notify_shift()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_name text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_site text := (select label from public.worksites where id = new.worksite_id);
begin
  if tg_op = 'INSERT' then
    if new.clock_out_at is null then
      if 'in' = any (new.auto_punches) then
        perform private.add_notification('auto_punch', new.employee_id, v_name || ' was clocked in automatically',
          v_site || ' · ' || private.auto_how(new), 'admin/hours',
          jsonb_build_object('shift_id', new.id, 'at', new.clock_in_at, 'auto', true));
      else
        perform private.add_notification('clock_in', new.employee_id, v_name || ' clocked in',
          v_site || case when new.clock_in_method = 'manual' then ' (site chosen by hand, not confirmed by location)' else '' end,
          'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_in_at));
      end if;
    end if;
  elsif old.clock_out_at is null and new.clock_out_at is not null then
    if 'out' = any (new.auto_punches) then
      perform private.add_notification('auto_punch', new.employee_id, v_name || ' was clocked out automatically',
        v_site || ' · worked ' || private.duration_text(new.net_minutes) || ' · ' || private.auto_how(new), 'admin/hours',
        jsonb_build_object('shift_id', new.id, 'at', new.clock_out_at, 'auto', true));
    else
      perform private.add_notification('clock_out', new.employee_id,
        case when current_setting('app.audit_action', true) = 'admin_clock_out' then v_name || ' was clocked out by an administrator'
             else v_name || ' clocked out' end,
        v_site || ' · worked ' || private.duration_text(new.net_minutes),
        'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_out_at));
      if coalesce(new.location_mismatch, false) then
        perform private.add_notification('location', new.employee_id, v_name || ' clocked out far from where they clocked in',
          'About ' || round(new.clock_out_distance_m)::int || ' m apart. Site: ' || v_site || '.',
          'admin/hours', jsonb_build_object('shift_id', new.id, 'distance_m', new.clock_out_distance_m));
      end if;
    end if;
  end if;
  return null;
end;
$$;

create or replace function private.tg_notify_break()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_name  text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_shift public.shifts;
  v_site  text;
  v_min   integer;
begin
  select * into v_shift from public.shifts where id = new.shift_id;
  v_site := (select label from public.worksites where id = v_shift.worksite_id);
  if tg_op = 'INSERT' then
    if 'start' = any (new.auto_follow) then
      perform private.add_notification('auto_punch', new.employee_id, v_name || '’s lunch was started automatically',
        coalesce(v_site, '') || ' · ' || private.auto_how(v_shift), 'admin',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.started_at, 'auto', true));
    else
      perform private.add_notification('lunch', new.employee_id, v_name || ' started lunch',
        coalesce(v_site, '') || coalesce(case when new.start_street is not null and position(lower(new.start_street) in lower(coalesce(v_site, ''))) = 0 then ' · at ' || new.start_street end, ''), 'admin',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.started_at, 'street', new.start_street));
    end if;
  elsif old.ended_at is null and new.ended_at is not null then
    v_min := round(extract(epoch from new.ended_at - new.started_at) / 60);
    if 'end' = any (new.auto_follow) then
      perform private.add_notification('auto_punch', new.employee_id, v_name || '’s lunch was ended automatically',
        v_min || ' min lunch' || coalesce(' · ' || v_site, '') || ' · ' || private.auto_how(v_shift), 'admin',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'auto', true));
    elsif new.auto_ended then
      -- always told, also when it happened as they clocked out or ended lunch late
      perform private.add_notification('lunch', new.employee_id, v_name || '’s lunch ended automatically',
        'After ' || v_min || ' min, at ' || to_char(new.ended_at at time zone (private.settings()).time_zone, 'FMHH12:MI AM')
          || coalesce(' · ' || v_site, ''), 'admin/hours',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'auto', true));
    elsif v_shift.clock_out_pending_at is null and v_shift.clock_out_at is null then
      perform private.add_notification('lunch', new.employee_id, v_name || ' ended lunch',
        v_min || ' min lunch' || coalesce(' · ' || v_site, '')
          || coalesce(case when new.end_street is not null and position(lower(new.end_street) in lower(coalesce(v_site, ''))) = 0 then ' · at ' || new.end_street end, ''), 'admin',
        jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min, 'street', new.end_street));
    end if;
  end if;
  return null;
end;
$$;

-- the settings on each employee's card
create or replace function public.admin_auto_clock()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'employee_id', a.employee_id,
      'schedule_enabled', a.schedule_enabled, 'schedule_time', to_char(a.schedule_time, 'HH24:MI'), 'schedule_days', to_jsonb(a.schedule_days),
      'schedule_repeat', a.schedule_repeat, 'schedule_worksite_id', a.schedule_worksite_id,
      'worksite_label', (select w.label from public.worksites w where w.id = a.schedule_worksite_id),
      'schedule_out_time', to_char(a.schedule_out_time, 'HH24:MI'), 'schedule_last_in', a.schedule_last_in,
      'follow_enabled', a.follow_enabled, 'follow_employee_id', a.follow_employee_id,
      'follow_name', private.person_name(a.follow_employee_id)))
    from public.auto_clock a), '[]'::jsonb);
end;
$$;

create or replace function public.admin_save_auto_clock(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid := (p ->> 'employee_id')::uuid;
  v_sch   boolean := coalesce((p ->> 'schedule_enabled')::boolean, false);
  v_time  time := nullif(p ->> 'schedule_time', '')::time;
  v_out   time := nullif(p ->> 'schedule_out_time', '')::time;
  v_days  smallint[] := coalesce((select array_agg(distinct d::smallint order by d::smallint) from jsonb_array_elements_text(coalesce(p -> 'schedule_days', '[]'::jsonb)) d), '{}');
  v_rep   text := coalesce(nullif(p ->> 'schedule_repeat', ''), 'weekly');
  v_site  uuid := nullif(p ->> 'schedule_worksite_id', '')::uuid;
  v_fol   boolean := coalesce((p ->> 'follow_enabled')::boolean, false);
  v_who   uuid := nullif(p ->> 'follow_employee_id', '')::uuid;
  v_cur   uuid;
  v_i     integer := 0;
begin
  if not exists (select 1 from public.employees where id = v_emp) then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  if v_rep not in ('once', 'weekly') then raise exception 'Choose once or every week' using errcode = '22023'; end if;
  if exists (select 1 from unnest(v_days) d where d not between 0 and 6) then raise exception 'Unknown week day' using errcode = '22023'; end if;
  if v_sch then
    if v_time is null then raise exception 'Choose the clock-in time.' using errcode = '22023'; end if;
    if cardinality(v_days) = 0 then raise exception 'Choose at least one day of the week.' using errcode = '22023'; end if;
    if v_site is null or not exists (select 1 from public.worksites where id = v_site) then raise exception 'Choose the job site.' using errcode = '22023'; end if;
    if v_out is not null and v_out <= v_time then raise exception 'The clock-out time must be after the clock-in time.' using errcode = '22023'; end if;
  end if;
  if v_fol then
    if v_who is null or not exists (select 1 from public.employees where id = v_who) then raise exception 'Choose the employee to clock in with.' using errcode = '22023'; end if;
    if v_who = v_emp then raise exception 'Choose a different employee.' using errcode = '22023'; end if;
    -- no circles (A with B, B with A)
    v_cur := v_who;
    while v_cur is not null and v_i < 100 loop
      if v_cur = v_emp then raise exception 'That would go in a circle: that employee is already clocked in with this one.' using errcode = '22023'; end if;
      select a.follow_employee_id into v_cur from public.auto_clock a where a.employee_id = v_cur and a.follow_enabled;
      if not found then v_cur := null; end if;
      v_i := v_i + 1;
    end loop;
  end if;
  perform set_config('app.audit_action', 'admin_save_auto_clock', true);
  insert into public.auto_clock (employee_id, schedule_enabled, schedule_time, schedule_days, schedule_repeat, schedule_worksite_id, schedule_out_time,
                                 follow_enabled, follow_employee_id, updated_by)
  values (v_emp, v_sch, v_time, v_days, v_rep, v_site, v_out, v_fol, v_who, v_admin)
  on conflict (employee_id) do update
     set schedule_enabled = excluded.schedule_enabled, schedule_time = excluded.schedule_time, schedule_days = excluded.schedule_days,
         schedule_repeat = excluded.schedule_repeat, schedule_worksite_id = excluded.schedule_worksite_id, schedule_out_time = excluded.schedule_out_time,
         -- a changed schedule starts fresh (so "once" can run again)
         schedule_last_in = case when (public.auto_clock.schedule_time, public.auto_clock.schedule_days, public.auto_clock.schedule_repeat, public.auto_clock.schedule_enabled)
                                      is distinct from (excluded.schedule_time, excluded.schedule_days, excluded.schedule_repeat, excluded.schedule_enabled)
                                 then null else public.auto_clock.schedule_last_in end,
         schedule_last_out = case when (public.auto_clock.schedule_out_time, public.auto_clock.schedule_days, public.auto_clock.schedule_repeat, public.auto_clock.schedule_enabled)
                                       is distinct from (excluded.schedule_out_time, excluded.schedule_days, excluded.schedule_repeat, excluded.schedule_enabled)
                                  then null else public.auto_clock.schedule_last_out end,
         follow_enabled = excluded.follow_enabled, follow_employee_id = excluded.follow_employee_id,
         updated_at = now(), updated_by = excluded.updated_by;
  return (select x from jsonb_array_elements(public.admin_auto_clock()) x where (x ->> 'employee_id')::uuid = v_emp);
end;
$$;

-- after an administrator changes a shift: the automatic shifts that came from it
create or replace function public.admin_linked_auto_shifts(p_shift_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(jsonb_build_object('shift_id', s.id, 'employee_id', s.employee_id, 'name', private.person_name(s.employee_id),
                                                       'auto_punches', to_jsonb(s.auto_punches)) order by private.person_name(s.employee_id))
                     from public.shifts s where s.auto_from_shift_id = p_shift_id and not s.hours_only), '[]'::jsonb);
end;
$$;

-- ... get the same times: only the punches that were automatic (what the employee punched by hand stays)
create or replace function public.admin_apply_shift_to_linked(p_shift_id uuid, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_tz    text := (private.settings()).time_zone;
  v_a     public.shifts;
  v_b     public.shifts;
  v_in    timestamptz; v_out timestamptz; v_lunch integer; v_site uuid;
  v_out_r jsonb := '[]'::jsonb;
  v_reason text := coalesce(nullif(btrim(p_reason), ''), 'Same change as the shift this one was clocked with');
begin
  select * into v_a from public.shifts where id = p_shift_id;
  if not found then raise exception 'Shift not found' using errcode = 'P0002'; end if;
  for v_b in select * from public.shifts where auto_from_shift_id = p_shift_id and not hours_only order by clock_in_at loop
    v_in    := case when 'in' = any (v_b.auto_punches) then v_a.clock_in_at else v_b.clock_in_at end;
    v_site  := case when 'in' = any (v_b.auto_punches) then v_a.worksite_id else v_b.worksite_id end;
    v_out   := case when 'out' = any (v_b.auto_punches) then coalesce(v_a.clock_out_at, v_b.clock_out_at) else v_b.clock_out_at end;
    v_lunch := case when v_out is null then 0
                    when v_b.auto_punches && array['out', 'lunch_start', 'lunch_end'] then v_a.lunch_minutes else v_b.lunch_minutes end;
    if (v_in, v_out, v_lunch, v_site) is not distinct from (v_b.clock_in_at, v_b.clock_out_at, v_b.lunch_minutes, v_b.worksite_id) then
      v_out_r := v_out_r || jsonb_build_object('shift_id', v_b.id, 'name', private.person_name(v_b.employee_id), 'status', 'same');
      continue;
    end if;
    begin
      perform public.admin_update_shift(v_b.id, (v_in at time zone v_tz)::timestamp, (v_out at time zone v_tz)::timestamp, v_lunch, v_site, v_reason, null);
      v_out_r := v_out_r || jsonb_build_object('shift_id', v_b.id, 'name', private.person_name(v_b.employee_id), 'status', 'changed');
    exception when others then
      v_out_r := v_out_r || jsonb_build_object('shift_id', v_b.id, 'name', private.person_name(v_b.employee_id), 'status', 'failed', 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('results', v_out_r, 'changed', (select count(*) from jsonb_array_elements(v_out_r) x where x ->> 'status' = 'changed'));
end;
$$;

-- shifts as the app reads them: plus the Auto mark
create or replace view public.shift_details with (security_invoker = true) as
select s.id                         as shift_id,
       s.employee_id,
       e.employee_number,
       e.full_name,
       coalesce(e.display_name, e.full_name) as display_name,
       s.work_group_id,
       g.cycle_number,
       g.status                     as group_status,
       s.worksite_id,
       w.label                      as worksite_label,
       w.street,
       w.locality,
       w.source                     as worksite_source,
       s.clock_in_method,
       s.clock_in_at,
       s.clock_out_at,
       (s.clock_out_at is null)     as is_active,
       (s.clock_in_at at time zone cs.time_zone)::date as work_date,
       s.lunch_minutes,
       s.gross_minutes,
       s.net_minutes,
       r.hourly_rate,
       round(s.net_minutes / 60.0 * r.hourly_rate, 2) as estimated_amount,
       rep.id                       as report_id,
       rep.status                   as report_status,
       rep.payment_status,
       s.needs_review,
       s.review_reason,
       s.source,
       s.clock_in_latitude,
       s.clock_in_longitude,
       s.clock_in_accuracy_m,
       (select count(*) from public.shift_revisions sr where sr.shift_id = s.id) as revision_count,
       cs.time_zone,
       cs.currency_code,
       s.clock_out_latitude,
       s.clock_out_longitude,
       s.clock_out_street,
       s.clock_out_distance_m,
       s.location_mismatch,
       s.hours_only,
       s.auto_kind,
       s.auto_punches,
       -- who it was clocked with: administrators only (an employee can't read another person's shift, so they get nothing here)
       (select coalesce(e2.display_name, e2.full_name) from public.shifts s2 join public.employees e2 on e2.id = s2.employee_id
         where s2.id = s.auto_from_shift_id and s2.employee_id <> s.employee_id) as auto_with,
       w.is_active                  as worksite_active
from public.shifts s
join public.employees e   on e.id = s.employee_id
join public.work_groups g on g.id = s.work_group_id
join public.worksites w   on w.id = s.worksite_id
cross join public.company_settings cs
left join public.reports rep on rep.work_group_id = s.work_group_id
left join lateral (
  select wr.hourly_rate from public.wage_rates wr
  where wr.employee_id = s.employee_id
    and wr.effective_from <= (s.clock_in_at at time zone cs.time_zone)::date
  order by wr.effective_from desc limit 1) r on true;
grant select on public.shift_details to authenticated;

-- ---------------------------------------------------------------------
-- 4. "Confirmed" notifications for administrators
-- ---------------------------------------------------------------------
create or replace function private.tg_notify_confirmed()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_m public.crew_messages;
begin
  if old.confirmed_at is null and new.confirmed_at is not null then
    select * into v_m from public.crew_messages where id = new.message_id;
    perform private.add_notification('confirmed', new.employee_id,
      coalesce(private.person_name(new.employee_id), 'An employee') || ' confirmed: ' || coalesce(v_m.title, 'your message'),
      case when v_m.kind = 'schedule' then 'Job on ' || to_char(v_m.work_date, 'Dy, Mon FMDD') else 'Notice' end,
      'admin/schedule', jsonb_build_object('message_id', new.message_id, 'at', new.confirmed_at));
  end if;
  return null;
exception when others then return null;   -- never stops a Confirm
end;
$$;
drop trigger if exists crew_message_recipients_confirmed on public.crew_message_recipients;
create trigger crew_message_recipients_confirmed after update of confirmed_at on public.crew_message_recipients
  for each row execute function private.tg_notify_confirmed();

-- administrators may switch the two new alerts off on their phone
create or replace function public.admin_save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_device text, p_off_kinds text[] default '{}')
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_bad   text[];
begin
  if p_endpoint is null or p_endpoint !~ '^https://' then
    raise exception 'This browser gave an invalid push address.' using errcode = '22023';
  end if;
  select array_agg(k) into v_bad from unnest(coalesce(p_off_kinds, '{}')) k
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense',
                   'schedule', 'notice', 'hours', 'auto_punch', 'confirmed');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Pay stubs
-- ---------------------------------------------------------------------
create sequence if not exists public.paystub_number_seq;
-- employee_id has no foreign key on purpose: a pay stub stays even if the employee record is deleted
create table if not exists public.paystubs (
  id               uuid primary key default gen_random_uuid(),
  number           bigint not null unique default nextval('public.paystub_number_seq'),
  employee_id      uuid not null,
  employee         jsonb not null,                 -- name, number, address as printed
  company          jsonb not null,                 -- name, address, phone, email as printed
  period_start     date not null,
  period_end       date not null,
  pay_date         date not null,
  earnings         jsonb not null default '[]'::jsonb,     -- [{label, hours, rate, amount}]
  deductions       jsonb not null default '[]'::jsonb,     -- [{label, amount}]
  gross            numeric(12,2) not null,
  total_deductions numeric(12,2) not null,
  net              numeric(12,2) not null,
  ytd              jsonb not null default '{}'::jsonb,
  note             text check (length(note) <= 1000),
  currency_code    text not null,
  show_employee    boolean not null default true,
  created_at       timestamptz not null default now(),
  created_by       uuid,
  voided_at        timestamptz,
  void_reason      text,
  check (period_end >= period_start)
);
create index if not exists paystubs_emp_idx on public.paystubs (employee_id, pay_date desc);
alter table public.paystubs enable row level security;
revoke all on public.paystubs from anon, authenticated;
revoke all on sequence public.paystub_number_seq from anon, authenticated;
drop trigger if exists audit_paystubs on public.paystubs;
create trigger audit_paystubs after insert or update on public.paystubs
  for each row execute function private.audit_row_change('id');

-- hours and pay from the recorded shifts, to start a pay stub from
create or replace function public.admin_paystub_draft(p_employee uuid, p_from date, p_to date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_cs public.company_settings := private.settings(); v_e public.employees;
begin
  select * into v_e from public.employees where id = p_employee;
  if not found then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  if p_from is null or p_to is null or p_from > p_to then raise exception 'Choose the first and the last day of the pay period.' using errcode = '22023'; end if;
  return jsonb_build_object(
    'employee', jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id, 'address', v_e.residential_address),
    'earnings', coalesce((
      select jsonb_agg(jsonb_build_object('label', 'Regular hours', 'hours', round(x.minutes / 60.0, 2), 'rate', x.rate,
                                          'amount', round(x.minutes / 60.0 * coalesce(x.rate, 0), 2)) order by x.rate)
        from (select d.hourly_rate as rate, sum(d.net_minutes) as minutes
                from public.shift_details d
               where d.employee_id = p_employee and not d.is_active and d.work_date between p_from and p_to
               group by d.hourly_rate) x where x.minutes > 0), '[]'::jsonb),
    'shifts', (select count(*) from public.shift_details d where d.employee_id = p_employee and not d.is_active and d.work_date between p_from and p_to),
    'receipts', coalesce((select sum(amount) from public.expenses x where x.employee_id = p_employee and x.status = 'approved'), 0),
    'last', (select jsonb_build_object('number', s.number, 'period_end', s.period_end, 'pay_date', s.pay_date, 'deductions', s.deductions)
               from public.paystubs s where s.employee_id = p_employee and s.voided_at is null order by s.pay_date desc, s.created_at desc limit 1),
    'overlap', (select jsonb_agg(jsonb_build_object('number', s.number, 'period_start', s.period_start, 'period_end', s.period_end))
                  from public.paystubs s where s.employee_id = p_employee and s.voided_at is null and s.period_start <= p_to and s.period_end >= p_from));
end;
$$;

create or replace function public.admin_save_paystub(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_e     public.employees;
  v_emp   uuid := (p ->> 'employee_id')::uuid;
  v_from  date := (p ->> 'period_start')::date;
  v_to    date := (p ->> 'period_end')::date;
  v_pay   date := coalesce(nullif(p ->> 'pay_date', '')::date, private.local_date(now()));
  v_earn  jsonb;
  v_ded   jsonb;
  v_gross numeric; v_tded numeric;
  v_row   public.paystubs;
  v_ytd   jsonb;
begin
  select * into v_e from public.employees where id = v_emp;
  if not found then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  if v_from is null or v_to is null or v_from > v_to then raise exception 'Choose the first and the last day of the pay period.' using errcode = '22023'; end if;
  -- clean lines: a label and an amount each
  select coalesce(jsonb_agg(jsonb_build_object('label', left(btrim(x ->> 'label'), 80),
           'hours', case when nullif(x ->> 'hours', '') is null then null else round((x ->> 'hours')::numeric, 2) end,
           'rate', case when nullif(x ->> 'rate', '') is null then null else round((x ->> 'rate')::numeric, 4) end,
           'amount', round((x ->> 'amount')::numeric, 2)) order by ord), '[]'::jsonb)
    into v_earn
    from jsonb_array_elements(coalesce(p -> 'earnings', '[]'::jsonb)) with ordinality t(x, ord)
   where btrim(coalesce(x ->> 'label', '')) <> '' and nullif(x ->> 'amount', '') is not null;
  select coalesce(jsonb_agg(jsonb_build_object('label', left(btrim(x ->> 'label'), 80), 'amount', round((x ->> 'amount')::numeric, 2)) order by ord), '[]'::jsonb)
    into v_ded
    from jsonb_array_elements(coalesce(p -> 'deductions', '[]'::jsonb)) with ordinality t(x, ord)
   where btrim(coalesce(x ->> 'label', '')) <> '' and nullif(x ->> 'amount', '') is not null and (x ->> 'amount')::numeric <> 0;
  if jsonb_array_length(v_earn) = 0 then raise exception 'Add at least one line of earnings.' using errcode = '22023'; end if;
  if jsonb_array_length(v_earn) > 30 or jsonb_array_length(v_ded) > 30 then raise exception 'Too many lines (30 at most).' using errcode = '22023'; end if;
  if exists (select 1 from jsonb_array_elements(v_earn) x where (x ->> 'amount')::numeric < 0)
     or exists (select 1 from jsonb_array_elements(v_ded) x where (x ->> 'amount')::numeric < 0) then
    raise exception 'Amounts can’t be negative.' using errcode = '22023';
  end if;
  select coalesce(sum((x ->> 'amount')::numeric), 0) into v_gross from jsonb_array_elements(v_earn) x;
  select coalesce(sum((x ->> 'amount')::numeric), 0) into v_tded from jsonb_array_elements(v_ded) x;
  if v_tded > v_gross then raise exception 'The deductions are more than the earnings.' using errcode = '22023'; end if;

  perform set_config('app.audit_action', 'admin_save_paystub', true);
  insert into public.paystubs (employee_id, employee, company, period_start, period_end, pay_date, earnings, deductions, gross, total_deductions, net,
                               note, currency_code, show_employee, created_by)
  values (v_emp,
          jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id,
                             'address', nullif(btrim(coalesce(p ->> 'employee_address', v_e.residential_address, '')), '')),
          jsonb_build_object('name', v_cs.company_name, 'address', v_cs.company_address, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email),
          v_from, v_to, v_pay, v_earn, v_ded, v_gross, v_tded, v_gross - v_tded,
          nullif(btrim(coalesce(p ->> 'note', '')), ''), v_cs.currency_code, coalesce((p ->> 'show_employee')::boolean, true), v_admin)
  returning * into v_row;
  -- year to date: every pay stub of this person paid in the same year, up to this one
  select jsonb_build_object(
           'gross', coalesce(sum(s.gross), 0), 'deductions', coalesce(sum(s.total_deductions), 0), 'net', coalesce(sum(s.net), 0),
           'by_deduction', coalesce((select jsonb_object_agg(k.label, k.total) from (
               select d ->> 'label' as label, sum((d ->> 'amount')::numeric) as total
                 from public.paystubs s2, jsonb_array_elements(s2.deductions) d
                where s2.employee_id = v_emp and s2.voided_at is null and extract(year from s2.pay_date) = extract(year from v_pay) and s2.pay_date <= v_pay
                group by d ->> 'label') k), '{}'::jsonb))
    into v_ytd
    from public.paystubs s
   where s.employee_id = v_emp and s.voided_at is null and extract(year from s.pay_date) = extract(year from v_pay) and s.pay_date <= v_pay;
  update public.paystubs set ytd = v_ytd where id = v_row.id returning * into v_row;
  return to_jsonb(v_row);
end;
$$;

create or replace function public.admin_paystubs(p_employee uuid default null, p_year integer default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(to_jsonb(s) order by s.pay_date desc, s.number desc)
                     from public.paystubs s
                    where (p_employee is null or s.employee_id = p_employee)
                      and (p_year is null or extract(year from s.pay_date) = p_year)), '[]'::jsonb);
end;
$$;

create or replace function public.admin_void_paystub(p_id uuid, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_row public.paystubs;
begin
  perform set_config('app.audit_action', 'admin_void_paystub', true);
  update public.paystubs set voided_at = now(), void_reason = nullif(btrim(coalesce(p_reason, '')), '')
   where id = p_id and voided_at is null returning * into v_row;
  if not found then raise exception 'Pay stub not found (or already cancelled)' using errcode = 'P0002'; end if;
  return to_jsonb(v_row);
end;
$$;

-- employees: their own pay stubs
create or replace function public.my_paystubs()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(s) - 'created_by' - 'void_reason' order by s.pay_date desc, s.number desc), '[]'::jsonb)
    from public.paystubs s
   where s.employee_id = private.require_member() and s.show_employee and s.voided_at is null;
$$;

-- settings: the new keys
create or replace function public.admin_update_settings(p jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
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
    'site_auto_complete', 'site_complete_days'];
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
$$;

-- ---------------------------------------------------------------------
-- 6. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.tg_worksite_status(), private.auto_complete_sites(uuid), private.tg_shift_site_complete(),
  private.auto_clock_in(uuid, uuid, numeric, numeric, numeric, text, text, uuid, timestamptz),
  private.auto_clock_out(uuid, timestamptz, integer, numeric, numeric, numeric, text, text, uuid),
  private.auto_punch_failed(uuid, text, text), private.tg_follow_shift(), private.tg_follow_break(), private.run_auto_clock(),
  private.auto_how(public.shifts), private.tg_notify_shift(), private.tg_notify_break(), private.tg_notify_confirmed()
  from public, anon, authenticated;
revoke all on function public.admin_set_worksite_status(uuid, boolean), public.admin_auto_clock(), public.admin_save_auto_clock(jsonb),
  public.admin_linked_auto_shifts(uuid), public.admin_apply_shift_to_linked(uuid, text),
  public.admin_paystub_draft(uuid, date, date), public.admin_save_paystub(jsonb), public.admin_paystubs(uuid, integer),
  public.admin_void_paystub(uuid, text), public.my_paystubs(), public.admin_update_settings(jsonb),
  public.admin_save_push_subscription(text, text, text, text, text[]),
  public.clock_in(uuid, text, uuid, jsonb, text)
  from public, anon, authenticated;
grant execute on function public.admin_set_worksite_status(uuid, boolean), public.admin_auto_clock(), public.admin_save_auto_clock(jsonb),
  public.admin_linked_auto_shifts(uuid), public.admin_apply_shift_to_linked(uuid, text),
  public.admin_paystub_draft(uuid, date, date), public.admin_save_paystub(jsonb), public.admin_paystubs(uuid, integer),
  public.admin_void_paystub(uuid, text), public.my_paystubs(), public.admin_update_settings(jsonb),
  public.admin_save_push_subscription(text, text, text, text, text[]),
  public.clock_in(uuid, text, uuid, jsonb, text)
  to authenticated;

commit;
