-- =====================================================================
--  SHIFTORA — DATABASE STEP Y: safety checklist before clock-in
--  Run AFTER steps A to X. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Optional (Admin settings → Safety checklist), off until you turn it on.
--  * A roofing checklist is ready to use; change, add, remove or reorder items.
--  * When it's on, employees go through it before clocking in (every clock-in,
--    or once a day). Each completed checklist is saved with the time, the
--    answers and the phone's location, and joined to the clock-in that follows.
--  * Administrators see every completed checklist (Job sites → Safety, and on
--    each employee).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.company_settings add column if not exists safety_checklist_enabled boolean not null default false;
alter table public.company_settings add column if not exists safety_checklist_mode text not null default 'daily';
alter table public.company_settings add column if not exists safety_checklist_since timestamptz;   -- when it was last turned on
alter table public.company_settings drop constraint if exists company_settings_safety_mode_check;
alter table public.company_settings add constraint company_settings_safety_mode_check check (safety_checklist_mode in ('daily', 'every'));

create table if not exists public.safety_checklist_items (
  id         uuid primary key default gen_random_uuid(),
  sort       integer not null default 0,
  text       text not null check (length(btrim(text)) between 2 and 300),
  help       text check (length(help) <= 300),
  allow_na   boolean not null default false,
  active     boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz
);
create table if not exists public.safety_checks (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees(id) on delete cascade,
  started_at   timestamptz,
  completed_at timestamptz not null default now(),
  answers      jsonb not null default '[]'::jsonb,
  notes        text check (length(notes) <= 2000),
  latitude     double precision,
  longitude    double precision,
  accuracy_m   double precision,
  street       text,
  locality     text,
  shift_id     uuid references public.shifts(id) on delete set null,
  worksite_id  uuid references public.worksites(id) on delete set null,
  request_id   uuid unique
);
create index if not exists safety_checks_emp_idx on public.safety_checks (employee_id, completed_at desc);
create index if not exists safety_checks_time_idx on public.safety_checks (completed_at desc);
create index if not exists safety_checks_site_idx on public.safety_checks (worksite_id);

alter table public.safety_checklist_items enable row level security;
alter table public.safety_checks enable row level security;
revoke all on public.safety_checklist_items, public.safety_checks from anon, authenticated;
grant select on public.safety_checklist_items, public.safety_checks to authenticated;
drop policy if exists safety_items_read on public.safety_checklist_items;
create policy safety_items_read on public.safety_checklist_items for select to authenticated using ((select private.current_employee_id()) is not null);
drop policy if exists safety_checks_read on public.safety_checks;
create policy safety_checks_read on public.safety_checks for select to authenticated
  using ((select private.is_admin()) or employee_id = (select private.current_employee_id()));

drop trigger if exists audit_safety_checklist_items on public.safety_checklist_items;
create trigger audit_safety_checklist_items after insert or update or delete on public.safety_checklist_items
  for each row execute function private.audit_row_change('id');
drop trigger if exists audit_safety_checks on public.safety_checks;
create trigger audit_safety_checks after insert or update or delete on public.safety_checks
  for each row execute function private.audit_row_change('id');

-- the roofing checklist (only the first time)
create or replace function private.roofing_checklist()
returns table (sort integer, text text, help text, allow_na boolean)
language sql immutable set search_path = ''
as $$
  values
    (10, 'I know the fall protection plan for this site', 'Needed for work 3 m (10 ft) or higher, or where a fall could cause serious injury.', false),
    (20, 'My harness is in good shape', 'Straps, stitching, buckles and D-ring checked. No cuts, burns or worn spots.', false),
    (30, 'Lanyard, lifeline and rope grab checked, and I will stay tied off to an anchor', null, false),
    (40, 'Roof anchors are installed and secure', null, true),
    (50, 'Ladder is in good condition, on firm footing, tied off, and goes 1 m (3 ft) above the roof edge', null, true),
    (60, 'Roof surface checked: no ice, frost, wet moss or loose debris', null, false),
    (70, 'Weather is safe to work: no lightning, strong wind or heavy rain', null, false),
    (80, 'Skylights, holes and openings are covered or guarded', null, true),
    (90, 'Power lines checked: we stay at least 3 m (10 ft) away', null, true),
    (100, 'I have my PPE on: safety glasses, gloves, non-slip boots, and a hard hat where needed', null, false),
    (110, 'Drop zone below is set up and marked; debris chute or bin is in place', null, true),
    (120, 'Tools, nail guns, cords and hoses checked', null, false),
    (130, 'I know where the first aid kit is and what to do in an emergency', null, false);
$$;
do $$
begin
  if not exists (select 1 from public.safety_checklist_items) then
    insert into public.safety_checklist_items (sort, text, help, allow_na) select * from private.roofing_checklist();
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- Employees
-- ---------------------------------------------------------------------
-- what the app needs before clock-in: on or off, the items, and whether today's is already done
create or replace function public.my_safety_checklist()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_me uuid := private.require_member();
  v_cs public.company_settings := private.settings();
begin
  return jsonb_build_object(
    'enabled', v_cs.safety_checklist_enabled,
    'mode', v_cs.safety_checklist_mode,
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'text', i.text, 'help', i.help, 'allow_na', i.allow_na) order by i.sort, i.created_at)
                       from public.safety_checklist_items i where i.active), '[]'::jsonb),
    'done_today', (select jsonb_build_object('id', c.id, 'completed_at', c.completed_at)
                     from public.safety_checks c
                    where c.employee_id = v_me and private.local_date(c.completed_at) = private.local_date(now())
                    order by c.completed_at desc limit 1));
end;
$$;

create or replace function public.submit_safety_check(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me      uuid := private.require_member();
  v_req     uuid := nullif(p ->> 'request_id', '')::uuid;
  v_id      uuid;
  v_answers jsonb := '[]'::jsonb;
  v_item    public.safety_checklist_items;
  v_ans     text;
  v_loc     jsonb := p -> 'location';
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select id into v_id from public.safety_checks where request_id = v_req;
  if found then return jsonb_build_object('id', v_id, 'repeated_request', true); end if;
  -- every active item needs an answer: Yes (or N/A where allowed)
  for v_item in select * from public.safety_checklist_items where active order by sort, created_at loop
    v_ans := p -> 'answers' ->> v_item.id::text;
    if v_ans is null or v_ans not in ('yes', 'na') then
      raise exception 'Answer every item: %', v_item.text using errcode = '22023';
    end if;
    if v_ans = 'na' and not v_item.allow_na then
      raise exception '“%” must be Yes before you can start work. If it isn’t, stop and talk to your supervisor.', v_item.text using errcode = '22023';
    end if;
    v_answers := v_answers || jsonb_build_array(jsonb_build_object('id', v_item.id, 'text', v_item.text, 'answer', v_ans));
  end loop;
  if v_answers = '[]'::jsonb then raise exception 'The checklist has no items yet' using errcode = '22023'; end if;
  if length(coalesce(p ->> 'notes', '')) > 2000 then raise exception 'The note is too long (2000 characters at most)' using errcode = '22023'; end if;
  insert into public.safety_checks (employee_id, started_at, answers, notes, latitude, longitude, accuracy_m, street, locality, request_id)
  values (v_me, least(now(), coalesce(nullif(p ->> 'started_at', '')::timestamptz, now())), v_answers, nullif(btrim(coalesce(p ->> 'notes', '')), ''),
          case when jsonb_typeof(v_loc) = 'object' then (v_loc ->> 'latitude')::double precision end,
          case when jsonb_typeof(v_loc) = 'object' then (v_loc ->> 'longitude')::double precision end,
          case when jsonb_typeof(v_loc) = 'object' then (v_loc ->> 'accuracy')::double precision end,
          case when jsonb_typeof(v_loc) = 'object' then left(v_loc ->> 'street', 200) end,
          case when jsonb_typeof(v_loc) = 'object' then left(v_loc ->> 'locality', 120) end,
          v_req)
  returning id into v_id;
  return jsonb_build_object('id', v_id);
end;
$$;

-- the clock-in that follows a checklist is joined to it (within an hour)
create or replace function private.tg_shift_safety_link()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  update public.safety_checks c set shift_id = new.id, worksite_id = new.worksite_id
   where c.id = (select x.id from public.safety_checks x
                  where x.employee_id = new.employee_id and x.shift_id is null and x.completed_at > now() - interval '1 hour'
                  order by x.completed_at desc limit 1);
  return null;
end;
$$;
drop trigger if exists shifts_safety_link on public.shifts;
create trigger shifts_safety_link after insert on public.shifts
  for each row when (new.clock_in_method <> 'admin') execute function private.tg_shift_safety_link();

-- ---------------------------------------------------------------------
-- Administrators
-- ---------------------------------------------------------------------
create or replace function public.admin_safety_checks(p_from date, p_to date, p_employee uuid default null, p_worksite uuid default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings();
begin
  perform private.require_admin();
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Choose the dates' using errcode = '22023'; end if;
  return jsonb_build_object(
    'checks', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'employee_id', c.employee_id, 'name', private.person_name(c.employee_id),
                 'started_at', c.started_at, 'completed_at', c.completed_at, 'work_date', private.local_date(c.completed_at),
                 'answers', c.answers, 'notes', c.notes, 'latitude', c.latitude, 'longitude', c.longitude, 'accuracy_m', c.accuracy_m,
                 'street', c.street, 'locality', c.locality, 'shift_id', c.shift_id, 'worksite_id', c.worksite_id, 'worksite_label', w.label,
                 'clock_in_at', s.clock_in_at,
                 'na_count', (select count(*) from jsonb_array_elements(c.answers) a where a ->> 'answer' = 'na'),
                 'items', jsonb_array_length(c.answers)) order by c.completed_at desc)
        from public.safety_checks c
        left join public.worksites w on w.id = c.worksite_id
        left join public.shifts s on s.id = c.shift_id
       where private.local_date(c.completed_at) between p_from and p_to
         and (p_employee is null or c.employee_id = p_employee)
         and (p_worksite is null or c.worksite_id = p_worksite)), '[]'::jsonb),
    -- clock-ins by employees in those days that had no checklist that day (only counted while it's on)
    'missing', coalesce((select jsonb_agg(jsonb_build_object('shift_id', s.id, 'employee_id', s.employee_id, 'name', private.person_name(s.employee_id),
                 'clock_in_at', s.clock_in_at, 'worksite_label', w.label) order by s.clock_in_at desc)
        from public.shifts s join public.worksites w on w.id = s.worksite_id
       where v_cs.safety_checklist_enabled
         and s.clock_in_method <> 'admin' and not s.hours_only
         and private.local_date(s.clock_in_at) between p_from and p_to
         and s.clock_in_at >= coalesce(v_cs.safety_checklist_since, '-infinity'::timestamptz)
         and (p_employee is null or s.employee_id = p_employee)
         and (p_worksite is null or s.worksite_id = p_worksite)
         and not exists (select 1 from public.safety_checks c where c.shift_id = s.id)
         and not (v_cs.safety_checklist_mode = 'daily' and exists (select 1 from public.safety_checks c
                    where c.employee_id = s.employee_id and private.local_date(c.completed_at) = private.local_date(s.clock_in_at)
                      and c.completed_at <= s.clock_in_at + interval '1 minute'))), '[]'::jsonb));
end;
$$;

-- replace the whole list (the order given is the order shown); items left out are switched off, never lost
create or replace function public.admin_save_safety_items(p_items jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_it    jsonb;
  v_n     integer := 0;
  v_keep  uuid[] := '{}';
  v_id    uuid;
begin
  if jsonb_typeof(p_items) <> 'array' then raise exception 'The list must be an array' using errcode = '22023'; end if;
  if jsonb_array_length(p_items) > 60 then raise exception 'At most 60 items' using errcode = '22023'; end if;
  for v_it in select * from jsonb_array_elements(p_items) loop
    v_n := v_n + 1;
    if length(btrim(coalesce(v_it ->> 'text', ''))) < 2 then raise exception 'Item % is empty', v_n using errcode = '22023'; end if;
    if length(v_it ->> 'text') > 300 or length(coalesce(v_it ->> 'help', '')) > 300 then raise exception 'Item % is too long (300 characters at most)', v_n using errcode = '22023'; end if;
    v_id := nullif(v_it ->> 'id', '')::uuid;
    if v_id is not null and exists (select 1 from public.safety_checklist_items where id = v_id) then
      update public.safety_checklist_items
         set sort = v_n * 10, text = btrim(v_it ->> 'text'), help = nullif(btrim(coalesce(v_it ->> 'help', '')), ''),
             allow_na = coalesce((v_it ->> 'allow_na')::boolean, false), active = true, updated_at = now()
       where id = v_id
         and (sort, text, coalesce(help, ''), allow_na, active) is distinct from
             (v_n * 10, btrim(v_it ->> 'text'), coalesce(nullif(btrim(coalesce(v_it ->> 'help', '')), ''), ''), coalesce((v_it ->> 'allow_na')::boolean, false), true);
    else
      insert into public.safety_checklist_items (sort, text, help, allow_na)
      values (v_n * 10, btrim(v_it ->> 'text'), nullif(btrim(coalesce(v_it ->> 'help', '')), ''), coalesce((v_it ->> 'allow_na')::boolean, false))
      returning id into v_id;
    end if;
    v_keep := v_keep || v_id;
  end loop;
  update public.safety_checklist_items set active = false, updated_at = now() where active and not (id = any (v_keep));
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'text', i.text, 'help', i.help, 'allow_na', i.allow_na) order by i.sort)
                   from public.safety_checklist_items i where i.active), '[]'::jsonb);
end;
$$;

-- put the roofing list back (the current items are switched off)
create or replace function public.admin_reset_safety_items()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  update public.safety_checklist_items set active = false, updated_at = now() where active;
  insert into public.safety_checklist_items (sort, text, help, allow_na) select * from private.roofing_checklist();
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'text', i.text, 'help', i.help, 'allow_na', i.allow_na) order by i.sort)
                   from public.safety_checklist_items i where i.active), '[]'::jsonb);
end;
$$;

-- settings: the two new keys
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
    'safety_checklist_enabled', 'safety_checklist_mode'];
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
  if p ?| array['notification_keep_days', 'notification_auto_delete'] then perform private.purge_old_notifications(); end if;
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
  if p ? 'safety_checklist_enabled' and not coalesce(v_was_safety, false)
     and (select safety_checklist_enabled from public.company_settings where id) then
    update public.company_settings set safety_checklist_since = now() where id;
  end if;
end;
$$;

revoke all on function private.roofing_checklist(), private.tg_shift_safety_link() from public, anon, authenticated;
revoke all on function public.my_safety_checklist(), public.submit_safety_check(jsonb),
  public.admin_safety_checks(date, date, uuid, uuid), public.admin_save_safety_items(jsonb), public.admin_reset_safety_items()
  from public, anon, authenticated;
grant execute on function public.my_safety_checklist(), public.submit_safety_check(jsonb),
  public.admin_safety_checks(date, date, uuid, uuid), public.admin_save_safety_items(jsonb), public.admin_reset_safety_items()
  to authenticated;

commit;
