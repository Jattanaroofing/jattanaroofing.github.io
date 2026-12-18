-- =====================================================================
--  SHIFTORA — DATABASE STEP S: carry on after 3 failed location tries
--  Run AFTER steps A to R. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds Admin settings -> Location and worksites -> "After 3 failed location
--  tries, let employees carry on without it". Off by default.
--  * Each failed try on a phone is recorded (who, what, when, why).
--  * After 3 failed tries within 30 minutes, clock in (choose the site),
--    clock out, start lunch and end lunch work without the location.
--  * Employees are not told; administrators get an alert and see it in the
--    shift details. Employees can't read the failure records or the setting.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.company_settings add column if not exists location_fallback boolean not null default false;

create table if not exists public.location_failures (
  id          bigint generated always as identity primary key,
  employee_id uuid not null references public.employees(id) on delete cascade,
  action      text not null check (action in ('clock_in', 'clock_out', 'start_lunch', 'end_lunch')),
  reason      text,
  created_at  timestamptz not null default now(),
  used_at     timestamptz,
  shift_id    uuid references public.shifts(id) on delete set null
);
create index if not exists location_failures_emp on public.location_failures (employee_id, action, created_at desc);
create index if not exists location_failures_shift on public.location_failures (shift_id);
alter table public.location_failures enable row level security;
revoke all on public.location_failures from public, anon, authenticated;
grant select on public.location_failures to authenticated;
drop policy if exists location_failures_admin_read on public.location_failures;
create policy location_failures_admin_read on public.location_failures for select to authenticated
  using ((select private.is_admin()));

-- The phone reports a failed location try. Returns whether it may carry on without the location.
create or replace function public.report_location_failure(p_action text, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me uuid := private.current_employee_id();
  v_n  integer;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_action is null or p_action not in ('clock_in', 'clock_out', 'start_lunch', 'end_lunch') then
    raise exception 'Unknown action' using errcode = '22023';
  end if;
  -- at most 60 records an hour per person
  if (select count(*) from public.location_failures where employee_id = v_me and created_at > now() - interval '1 hour') < 60 then
    insert into public.location_failures (employee_id, action, reason)
    values (v_me, p_action, left(nullif(btrim(regexp_replace(coalesce(p_reason, ''), '\s+', ' ', 'g')), ''), 200));
  end if;
  select count(*) into v_n from public.location_failures
   where employee_id = v_me and action = p_action and used_at is null and created_at > now() - interval '30 minutes';
  return jsonb_build_object('ok', (private.settings()).location_fallback and v_n >= 3);
end;
$$;

-- True (and the failed tries are used up) when the setting is on and the phone failed 3 times in 30 minutes.
create or replace function private.take_location_waiver(p_employee uuid, p_action text)
returns boolean
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if not coalesce((private.settings()).location_fallback, false) then return false; end if;
  if (select count(*) from public.location_failures
       where employee_id = p_employee and action = p_action and used_at is null and created_at > now() - interval '30 minutes') < 3 then
    return false;
  end if;
  update public.location_failures set used_at = now()
   where employee_id = p_employee and action = p_action and used_at is null and created_at > now() - interval '30 minutes';
  return true;
end;
$$;

-- Links the used tries to the shift and tells the administrators.
create or replace function private.note_location_waiver(p_employee uuid, p_action text, p_shift uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_name text := coalesce(private.person_name(p_employee), 'An employee');
  v_site text := (select w.label from public.shifts s join public.worksites w on w.id = s.worksite_id where s.id = p_shift);
  v_what text := case p_action when 'clock_in' then 'clocked in' when 'clock_out' then 'clocked out'
                               when 'start_lunch' then 'started lunch' else 'ended lunch' end;
begin
  update public.location_failures set shift_id = p_shift
   where employee_id = p_employee and action = p_action and used_at = now() and shift_id is null;
  perform private.add_notification('location', p_employee, v_name || ' ' || v_what || ' without location',
    'The phone couldn’t find its location 3 times, so it was saved without it.' || coalesce(' Site: ' || v_site || '.', ''),
    'admin/hours', jsonb_build_object('shift_id', p_shift, 'action', p_action));
end;
$$;

revoke all on function public.report_location_failure(text, text) from public, anon, authenticated;
grant execute on function public.report_location_failure(text, text) to authenticated;
revoke all on function private.take_location_waiver(uuid, text), private.note_location_waiver(uuid, text, uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Clock in: with location_mode "phone location only", a site may be chosen after 3 failed tries
-- ---------------------------------------------------------------------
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
    insert into public.worksites (site_key, label, street, locality, region, postal_code, country, latitude, longitude, source, created_by)
    values (v_key, v_label, v_street, v_loc, left(p_location ->> 'region', 80), left(p_location ->> 'postal_code', 20),
            left(p_location ->> 'country', 80), round(v_lat, 6), round(v_lon, 6), 'device', v_me)
    on conflict (site_key) do nothing;
    select id into v_site from public.worksites where site_key = v_key and is_active;
    if v_site is null then
      raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
    end if;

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

-- Clock out
create or replace function public.clock_out(p_request_id uuid, p_lunch_minutes integer, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_cs public.company_settings := private.settings();
        v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_shift from public.shifts where clock_out_request_id = p_request_id;
  if found then
    if v_shift.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_shift.id) || jsonb_build_object('repeated_request', true);
  end if;
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001', hint = 'NOT_CLOCKED_IN'; end if;
  if v_cs.require_clock_out_location and p_location is null then
    v_waived := private.take_location_waiver(v_me, 'clock_out');
    if not v_waived then
      raise exception 'Your location is needed to clock out. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
    end if;
  end if;
  perform set_config('app.audit_action', 'clock_out', true);
  perform private.finish_clock_out(v_shift.id, p_lunch_minutes, p_request_id, p_location);
  if v_waived then perform private.note_location_waiver(v_me, 'clock_out', v_shift.id); end if;
  return private.shift_json(v_shift.id);
end;
$$;

-- Start and end lunch
create or replace function public.start_lunch(p_request_id uuid, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks; v_loc jsonb;
        v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_b from public.shift_breaks where start_request_id = p_request_id;
  if found then
    if v_b.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true);
  end if;
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001'; end if;
  if v_shift.clock_out_pending_at is not null then
    raise exception 'You are clocking out. Finish or cancel the clock-out first.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.shift_breaks where shift_id = v_shift.id and ended_at is null) then
    raise exception 'You are already on lunch.' using errcode = 'P0001';
  end if;
  v_loc := private.clean_location(p_location);
  if v_loc is null and (private.settings()).require_clock_out_location then
    v_waived := private.take_location_waiver(v_me, 'start_lunch');
    if not v_waived then
      raise exception 'Your location is needed to start lunch. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
    end if;
  end if;
  perform set_config('app.audit_action', 'start_lunch', true);
  insert into public.shift_breaks (shift_id, employee_id, start_request_id, start_latitude, start_longitude, start_accuracy_m, start_street)
  values (v_shift.id, v_me, p_request_id, (v_loc ->> 'lat')::numeric, (v_loc ->> 'lon')::numeric, (v_loc ->> 'acc')::numeric, v_loc ->> 'street');
  if v_waived then perform private.note_location_waiver(v_me, 'start_lunch', v_shift.id); end if;
  return private.shift_json(v_shift.id);
end;
$$;

create or replace function public.end_lunch(p_request_id uuid, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks; v_loc jsonb;
        v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_b from public.shift_breaks where end_request_id = p_request_id;
  if found then
    if v_b.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_b.shift_id) || jsonb_build_object('repeated_request', true);
  end if;
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.shift_breaks where shift_id = v_shift.id and ended_at is null) then
    raise exception 'You are not on lunch.' using errcode = 'P0001';
  end if;
  v_loc := private.clean_location(p_location);
  if v_loc is null and (private.settings()).require_clock_out_location then
    v_waived := private.take_location_waiver(v_me, 'end_lunch');
    if not v_waived then
      raise exception 'Your location is needed to end lunch. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
    end if;
  end if;
  perform set_config('app.audit_action', 'end_lunch', true);
  update public.shift_breaks
     set ended_at = now(), end_request_id = p_request_id,
         end_latitude = (v_loc ->> 'lat')::numeric, end_longitude = (v_loc ->> 'lon')::numeric,
         end_accuracy_m = (v_loc ->> 'acc')::numeric, end_street = v_loc ->> 'street'
   where shift_id = v_shift.id and ended_at is null;
  if v_waived then perform private.note_location_waiver(v_me, 'end_lunch', v_shift.id); end if;
  return private.shift_json(v_shift.id);
end;
$$;

-- Employees' apps don't receive this setting
create or replace function public.get_my_dashboard()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_me    uuid := private.current_employee_id();
  v_cs    public.company_settings := private.settings();
  v_today date;
  v_active jsonb;
  v_group uuid;
begin
  if v_me is null then
    raise exception 'Access denied' using errcode = '42501';
  end if;
  v_today := (now() at time zone v_cs.time_zone)::date;

  select private.shift_json(s.id), s.work_group_id into v_active, v_group
  from public.shifts s where s.employee_id = v_me and s.clock_out_at is null;

  if v_group is null then
    select g.id into v_group from public.work_groups g
    where g.employee_id = v_me and g.status = 'open'
    order by (select max(s.clock_in_at) from public.shifts s where s.work_group_id = g.id) desc nulls last
    limit 1;
  end if;

  return jsonb_build_object(
    'server_now', now(),
    'today', v_today,
    'profile', (select jsonb_build_object(
                  'employee_id', e.id, 'employee_number', e.employee_number, 'full_name', e.full_name,
                  'display_name', e.display_name, 'preferred_name', e.preferred_name, 'job_title', e.job_title,
                  'email', g.google_email, 'role', a.role, 'status', a.status,
                  'employment_start_date', e.employment_start_date)
                from public.employees e
                join public.employee_access a on a.employee_id = e.id
                left join public.employee_google_accounts g on g.employee_id = e.id and g.revoked_at is null
                where e.id = v_me),
    'preferences', coalesce((select to_jsonb(p) - 'employee_id' - 'updated_at' from public.employee_preferences p where p.employee_id = v_me),
                            '{"theme":"system","clock_format":"company","show_seconds":true,"reduce_motion":false}'::jsonb),
    'settings', to_jsonb(v_cs) - 'default_hourly_rate' - 'backups_enabled' - 'backup_after_change_minutes' - 'backup_daily_hour' - 'id' - 'location_fallback'
                - 'overtime_enabled' - 'daily_ot_after_hours' - 'daily_dt_after_hours' - 'weekly_ot_after_hours' - 'ot_multiplier' - 'dt_multiplier',
    'active_shift', v_active,
    'today_net_minutes', (select coalesce(sum(net_minutes), 0) from public.shifts
                          where employee_id = v_me and clock_out_at is not null
                            and (clock_in_at at time zone v_cs.time_zone)::date = v_today),
    'current_rate', private.rate_on(v_me, v_today),
    'current_group', case when v_group is null then null else
                       (select jsonb_build_object('work_group_id', g.id, 'worksite_label', w.label, 'cycle_number', g.cycle_number,
                                                  'status', g.status) || private.group_totals(g.id)
                        from public.work_groups g join public.worksites w on w.id = g.worksite_id where g.id = v_group) end,
    'open_groups', (select count(*) from public.work_groups where employee_id = v_me and status in ('open', 'returned')),
    'open_hours', (select jsonb_build_object(
                      'shift_count', count(*),
                      'net_minutes', coalesce(sum(s.net_minutes), 0),
                      'estimated_amount', coalesce(sum(round(s.net_minutes / 60.0 * private.rate_on(s.employee_id, private.local_date(s.clock_in_at)), 2)), 0),
                      'first_date', min(private.local_date(s.clock_in_at)),
                      'last_date', max(private.local_date(s.clock_in_at)))
                   from public.shifts s join public.work_groups g on g.id = s.work_group_id
                   where s.employee_id = v_me and s.clock_out_at is not null and g.status in ('open', 'returned')),
    'last_submission', (select jsonb_build_object('id', h.id, 'status', h.status, 'submitted_at', h.submitted_at,
                                                  'net_minutes', h.net_minutes, 'paid_on', h.paid_on, 'amount_paid', h.amount_paid)
                        from public.hour_submissions h where h.employee_id = v_me order by h.submitted_at desc limit 1),
    'reports', (select jsonb_build_object(
                  'submitted',    count(*) filter (where status in ('submitted', 'under_review')),
                  'returned',     count(*) filter (where status = 'returned'),
                  'approved',     count(*) filter (where status = 'approved'),
                  'latest_status', (select status from public.reports where employee_id = v_me order by submitted_at desc limit 1),
                  'latest_payment_status', (select payment_status from public.reports where employee_id = v_me order by submitted_at desc limit 1))
                from public.reports where employee_id = v_me),
    'payments', jsonb_build_object(
                  'outstanding', (select coalesce(sum(greatest(coalesce(approved_amount, 0) - amount_paid, 0)), 0)
                                  from public.reports where employee_id = v_me and status = 'approved'),
                  'last_payment', (select jsonb_build_object('amount', amount, 'paid_on', paid_on)
                                   from public.payments where employee_id = v_me and voided_at is null
                                   order by paid_on desc, created_at desc limit 1))
  );
end;
$$;

-- Admin settings: the new switch
create or replace function public.admin_update_settings(p jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_key   text;
  v_type  text;
  v_allowed text[] := array['company_name', 'contact_email', 'contact_phone', 'company_address', 'time_zone',
    'week_starts_on', 'currency_code', 'date_format', 'time_format', 'default_lunch_minutes', 'max_lunch_minutes',
    'location_mode', 'allow_custom_manual_sites', 'grouping_mode', 'max_shift_hours', 'pay_period_type',
    'pay_period_anchor', 'default_hourly_rate', 'overtime_enabled', 'daily_ot_after_hours', 'daily_dt_after_hours',
    'weekly_ot_after_hours', 'ot_multiplier', 'dt_multiplier', 'require_report_approval', 'payment_methods',
    'backups_enabled', 'backup_after_change_minutes', 'backup_daily_hour', 'retention_years',
    'notes_employee_can_edit_days',
    'auto_submit_enabled', 'auto_submit_mode', 'auto_submit_weekday', 'auto_submit_monthday', 'auto_submit_hour',
    'require_clock_out_location', 'location_mismatch_meters', 'photo_storage', 'trash_days',
    'backup_auto_delete', 'backup_keep_days', 'brand_color', 'auto_end_lunch', 'auto_end_lunch_minutes', 'precise_address', 'location_fallback'];
begin
  if jsonb_typeof(p) <> 'object' then raise exception 'Settings must be an object' using errcode = '22023'; end if;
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
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
end;
$$;

revoke all on function public.admin_update_settings(jsonb) from public, anon, authenticated;
grant execute on function public.admin_update_settings(jsonb) to authenticated;

commit;
