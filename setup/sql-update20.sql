-- =====================================================================
--  SHIFTORA — DATABASE STEP T: clean-ups, job site names and merging, your layout
--  Run AFTER steps A to S. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Notifications are deleted automatically after 32 days (Admin settings ->
--    Notification settings; 1 to 3650 days). Administrators can delete them any time.
--  * Snapora photos older than 60 days go to the Trash automatically (Admin
--    settings -> Snapora; can be turned off, 1 to 3650 days). From the Trash they
--    can still be restored until the Trash empties itself.
--  * Administrators can rename job sites and merge two job sites into one.
--  * Each person's layout is saved: navigation bar, section order, rotating backgrounds.
--  * 8 more glass backgrounds; 2 more clock designs (Shiftora logo, and "Match the
--    background", which gives every background its own clock). Clocks still on the
--    original Classic design switch to "Match the background".
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists notification_keep_days integer not null default 32;
alter table public.company_settings add column if not exists photo_auto_delete boolean not null default true;
alter table public.company_settings add column if not exists photo_keep_days integer not null default 60;
alter table public.company_settings drop constraint if exists company_settings_notification_keep_days_check;
alter table public.company_settings add constraint company_settings_notification_keep_days_check check (notification_keep_days between 1 and 3650);
alter table public.company_settings drop constraint if exists company_settings_photo_keep_days_check;
alter table public.company_settings add constraint company_settings_photo_keep_days_check check (photo_keep_days between 1 and 3650);

-- ---------------------------------------------------------------------
-- 2. Notifications: automatic clean-up and deleting
-- ---------------------------------------------------------------------
create or replace function private.purge_old_notifications()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_n integer;
begin
  delete from public.notifications
   where created_at < now() - make_interval(days => (select notification_keep_days from public.company_settings where id));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- p_ids = these notifications; p_all = every notification. Returns how many were deleted.
create or replace function public.admin_delete_notifications(p_ids uuid[] default null, p_all boolean default false)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_n integer;
begin
  perform private.require_admin();
  perform set_config('app.audit_action', 'admin_delete_notifications', true);
  if coalesce(p_all, false) then
    delete from public.notifications;
  elsif p_ids is not null then
    delete from public.notifications where id = any (p_ids);
  else
    raise exception 'Choose notifications to delete' using errcode = '22023';
  end if;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Snapora: photos older than N days go to the Trash
-- ---------------------------------------------------------------------
create or replace function private.auto_delete_old_photos()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_cut   date;
  v_ids   uuid[];
  v_grp   uuid[];
  v_n     integer;
  v_g     integer;
  v_req   uuid := gen_random_uuid();
  v_admin uuid;
begin
  if not v_cs.photo_auto_delete then return 0; end if;
  v_cut := (now() at time zone v_cs.time_zone)::date - v_cs.photo_keep_days;
  select array_agg(id), array_agg(distinct group_id) into v_ids, v_grp
    from (select id, group_id from public.job_photos where work_date < v_cut order by work_date limit 5000) x;
  v_n := coalesce(array_length(v_ids, 1), 0);
  if v_n = 0 then return 0; end if;
  -- recorded in the Trash under the company's first administrator, labelled as automatic
  select a.employee_id into v_admin from public.employee_access a
   where a.role = 'admin' and a.status = 'active' order by a.approved_at limit 1;
  if v_admin is null then return 0; end if;
  insert into public.delete_actions (id, action, target_id, label, reason, deleted_by)
  values (v_req, 'photos', 'auto:' || v_cut::text,
          format('%s photo%s older than %s days (automatic clean-up)', v_n, case when v_n = 1 then '' else 's' end, v_cs.photo_keep_days),
          'Automatic clean-up (Admin settings -> Snapora)', v_admin);
  perform set_config('app.audit_action', 'auto_delete_old_photos', true);
  perform set_config('timeclock.admin_delete', 'on', true);
  perform private.purge(v_req, 'job_photos', format('t.id = any (%L::uuid[])', v_ids));
  v_g := private.purge(v_req, 'photo_groups', format('t.id = any (%L::uuid[]) and not exists (select 1 from public.job_photos p where p.group_id = t.id)', v_grp));
  perform private.end_delete(v_req, jsonb_build_object('deleted', v_n, 'groups', v_g, 'auto', true, 'paths', '[]'::jsonb));
  return v_n;
end;
$$;

create or replace function private.run_daily_cleanup()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  return jsonb_build_object('notifications', private.purge_old_notifications(), 'photos', private.auto_delete_old_photos());
end;
$$;

-- An administrator can also run the clean-up now (Admin settings)
create or replace function public.admin_run_cleanup()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return private.run_daily_cleanup();
end;
$$;

do $$
begin
  create extension if not exists pg_cron with schema pg_catalog;
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-daily-cleanup';
  perform cron.schedule('shiftora-daily-cleanup', '23 10 * * *', 'select private.run_daily_cleanup();');   -- 10:23 UTC = early morning in Canada
exception when others then
  raise notice 'Daily schedule not set up (%). Use Admin settings -> Snapora -> Clean up now instead.', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 4. Job sites: rename, and merge one site into another
-- ---------------------------------------------------------------------
create table if not exists public.worksite_aliases (
  site_key    text primary key,
  worksite_id uuid not null references public.worksites(id) on delete cascade,
  merged_at   timestamptz not null default now(),
  merged_by   uuid
);
alter table public.worksite_aliases enable row level security;
revoke all on public.worksite_aliases from public, anon, authenticated;
grant select on public.worksite_aliases to authenticated;
drop policy if exists worksite_aliases_admin_read on public.worksite_aliases;
create policy worksite_aliases_admin_read on public.worksite_aliases for select to authenticated using ((select private.is_admin()));

create or replace function public.admin_rename_worksite(p_worksite_id uuid, p_label text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_label text := btrim(regexp_replace(coalesce(p_label, ''), '\s+', ' ', 'g'));
begin
  perform private.require_admin();
  if length(v_label) not between 1 and 160 then raise exception 'The name must be 1 to 160 characters.' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_rename_worksite', true);
  update public.worksites set label = v_label where id = p_worksite_id;
  if not found then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  return jsonb_build_object('worksite_id', p_worksite_id, 'label', v_label);
end;
$$;

-- Everything at p_from (hours, groups, reports, notes, correction requests) moves to p_into. Open hours join the
-- person's open group there; finished groups keep their status with a new cycle number. p_from disappears and its
-- street keeps sending new clock-ins to p_into.
create or replace function public.admin_merge_worksites(p_from uuid, p_into uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_from   public.worksites;
  v_into   public.worksites;
  g        public.work_groups;
  v_target uuid;
  v_cycle  integer;
  v_groups integer := 0;
  v_shifts integer := 0;
  v_n      integer;
begin
  if p_from is null or p_into is null or p_from = p_into then raise exception 'Choose two different job sites' using errcode = '22023'; end if;
  select * into v_from from public.worksites where id = p_from for update;
  select * into v_into from public.worksites where id = p_into for update;
  if v_from.id is null or v_into.id is null then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  if exists (select 1 from public.shifts where worksite_id = p_from and clock_out_at is null) then
    raise exception 'Someone is clocked in at % right now. Merge after they clock out.', v_from.label using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
  end if;
  perform set_config('app.audit_action', 'admin_merge_worksites', true);
  for g in select * from public.work_groups where worksite_id = p_from order by employee_id, cycle_number loop
    perform pg_advisory_xact_lock(hashtextextended('timeclock:' || g.employee_id::text, 0));
    v_target := null;
    if g.status = 'open' then
      select id into v_target from public.work_groups where employee_id = g.employee_id and worksite_id = p_into and status = 'open';
    end if;
    if v_target is null then
      select coalesce(max(cycle_number), 0) + 1 into v_cycle from public.work_groups where employee_id = g.employee_id and worksite_id = p_into;
      insert into public.work_groups (employee_id, worksite_id, cycle_number, status, opened_at, closed_at)
      values (g.employee_id, p_into, v_cycle, g.status, g.opened_at, g.closed_at)
      returning id into v_target;
    end if;
    update public.shifts set work_group_id = v_target, worksite_id = p_into where work_group_id = g.id;
    get diagnostics v_n = row_count; v_shifts := v_shifts + v_n;
    update public.reports set work_group_id = v_target where work_group_id = g.id;
    update public.notes set work_group_id = v_target where work_group_id = g.id;
    update public.correction_requests set work_group_id = v_target where work_group_id = g.id;
    perform set_config('timeclock.admin_delete', 'on', true);
    delete from public.work_groups where id = g.id;
    perform set_config('timeclock.admin_delete', 'off', true);
    v_groups := v_groups + 1;
  end loop;
  -- shifts without a group at that site (should not exist) follow too
  update public.shifts set worksite_id = p_into where worksite_id = p_from;
  update public.worksite_aliases set worksite_id = p_into where worksite_id = p_from;
  insert into public.worksite_aliases (site_key, worksite_id, merged_by) values (v_from.site_key, p_into, v_admin)
  on conflict (site_key) do update set worksite_id = excluded.worksite_id, merged_at = now(), merged_by = excluded.merged_by;
  update public.worksites set available_for_manual = available_for_manual or v_from.available_for_manual where id = p_into;
  delete from public.worksites where id = p_from;
  return jsonb_build_object('into', p_into, 'label', v_into.label, 'groups', v_groups, 'shifts', v_shifts);
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Clock-in: a merged street goes to the site it was merged into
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
    -- a street whose site was merged into another one by the administrator goes to that site
    select w.id into v_site from public.worksite_aliases al join public.worksites w on w.id = al.worksite_id
     where al.site_key = v_key and w.is_active;
    if v_site is null and not exists (select 1 from public.worksite_aliases where site_key = v_key) then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, country, latitude, longitude, source, created_by)
      values (v_key, v_label, v_street, v_loc, left(p_location ->> 'region', 80), left(p_location ->> 'postal_code', 20),
              left(p_location ->> 'country', 80), round(v_lat, 6), round(v_lon, 6), 'device', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key and is_active;
    end if;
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

-- ---------------------------------------------------------------------
-- 6. Each person's layout and the new designs
-- ---------------------------------------------------------------------
alter table public.employee_preferences add column if not exists ui_prefs jsonb not null default '{}'::jsonb;

-- Merges the given keys into the saved layout (a key set to null is removed)
create or replace function public.set_my_ui_prefs(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me  uuid := private.current_employee_id();
  v_cur jsonb;
  v_key text;
  v_new jsonb;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p is null or jsonb_typeof(p) <> 'object' then raise exception 'Layout must be an object' using errcode = '22023'; end if;
  for v_key in select jsonb_object_keys(p) loop
    if v_key not in ('nav', 'nav_opacity', 'order_settings', 'order_admin', 'bg_rotate', 'bg_mode') then
      raise exception 'Unknown layout setting: %', v_key using errcode = '22023';
    end if;
  end loop;
  select coalesce(ui_prefs, '{}'::jsonb) into v_cur from public.employee_preferences where employee_id = v_me;
  v_new := jsonb_strip_nulls(coalesce(v_cur, '{}'::jsonb) || p);
  if length(v_new::text) > 4000 then raise exception 'Layout is too large' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'set_my_ui_prefs', true);
  insert into public.employee_preferences (employee_id, ui_prefs) values (v_me, v_new)
  on conflict (employee_id) do update set ui_prefs = excluded.ui_prefs;
  return v_new;
end;
$$;

alter table public.employee_preferences drop constraint if exists employee_preferences_app_design_check;
alter table public.employee_preferences add constraint employee_preferences_app_design_check
  check (app_design in ('standard', 'glass-aurora', 'glass-borealis', 'glass-nebula', 'glass-lagoon', 'glass-ember', 'glass-ocean', 'glass-dark', 'glass-light', 'glass-sunset', 'glass-sakura', 'glass-iris', 'glass-tropic', 'glass-galaxy', 'glass-mint', 'glass-rosegold', 'glass-midnight', 'glass-citrus', 'glass-arctic', 'glass-lava', 'neon', 'graphite', 'cedar', 'nordic', 'terminal'));
create or replace function public.set_my_app_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('standard', 'glass-aurora', 'glass-borealis', 'glass-nebula', 'glass-lagoon', 'glass-ember', 'glass-ocean', 'glass-dark', 'glass-light', 'glass-sunset', 'glass-sakura', 'glass-iris', 'glass-tropic', 'glass-galaxy', 'glass-mint', 'glass-rosegold', 'glass-midnight', 'glass-citrus', 'glass-arctic', 'glass-lava', 'neon', 'graphite', 'cedar', 'nordic', 'terminal') then
    raise exception 'Unknown app design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_app_design', true);
  insert into public.employee_preferences (employee_id, app_design) values (v_me, p_design)
  on conflict (employee_id) do update set app_design = excluded.app_design;
end;
$$;

-- clocks still on the original design follow the background from now on (only the first time this step runs)
do $$
declare v_had boolean;
begin
  select coalesce(bool_or(pg_get_constraintdef(oid) like '%''match''%'), false) into v_had
    from pg_constraint where conname = 'employee_preferences_clock_design_check';
  alter table public.employee_preferences drop constraint if exists employee_preferences_clock_design_check;
  alter table public.employee_preferences add constraint employee_preferences_clock_design_check
    check (clock_design in ('match', 'logo', 'classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit', 'liquid', 'frost', 'prism', 'rose', 'smoke', 'seaglass'));
  if not v_had then update public.employee_preferences set clock_design = 'match' where clock_design = 'classic'; end if;
end $$;
alter table public.employee_preferences alter column clock_design set default 'match';
create or replace function public.set_my_clock_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('match', 'logo', 'classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit', 'liquid', 'frost', 'prism', 'rose', 'smoke', 'seaglass') then
    raise exception 'Unknown clock design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_clock_design', true);
  insert into public.employee_preferences (employee_id, clock_design) values (v_me, p_design)
  on conflict (employee_id) do update set clock_design = excluded.clock_design;
end;
$$;

-- Admin settings: the new switches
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
    'backup_auto_delete', 'backup_keep_days', 'brand_color', 'auto_end_lunch', 'auto_end_lunch_minutes', 'precise_address', 'location_fallback',
    'notification_keep_days', 'photo_auto_delete', 'photo_keep_days'];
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
  if p ? 'notification_keep_days' then perform private.purge_old_notifications(); end if;
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
end;
$$;

revoke all on function private.purge_old_notifications(), private.auto_delete_old_photos(), private.run_daily_cleanup() from public, anon, authenticated;
revoke all on function public.admin_delete_notifications(uuid[], boolean), public.admin_run_cleanup(), public.admin_rename_worksite(uuid, text),
  public.admin_merge_worksites(uuid, uuid), public.set_my_ui_prefs(jsonb), public.set_my_app_design(text), public.set_my_clock_design(text)
  from public, anon, authenticated;
grant execute on function public.admin_delete_notifications(uuid[], boolean), public.admin_run_cleanup(), public.admin_rename_worksite(uuid, text),
  public.admin_merge_worksites(uuid, uuid), public.set_my_ui_prefs(jsonb), public.set_my_app_design(text), public.set_my_clock_design(text)
  to authenticated;

commit;
