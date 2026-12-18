-- =====================================================================
--  SHIFTORA — DATABASE STEP W: add hours without times ("hours only")
--  Run AFTER steps A to V. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  An administrator can add hours for an employee with just a date and a
--  number of hours (for example 150 hours on Oct 31), instead of a start and
--  an end time. These "hours only" entries:
--  * count on that date in hours, pay, reports and exports like any shift,
--  * have no clock-in or clock-out time (they are stored from midnight of
--    that date, so they never clash with real shifts on the same days),
--  * can be edited (date, hours, job site) or deleted like any other shift.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.shifts add column if not exists hours_only boolean not null default false;
alter table public.shifts drop constraint if exists shifts_hours_only_check;
alter table public.shifts add constraint shifts_hours_only_check
  check (not hours_only or (clock_out_at is not null and lunch_minutes = 0));

-- real shifts still can't overlap each other; "hours only" entries don't take up clock time
alter table public.shifts drop constraint if exists shifts_no_overlap;
alter table public.shifts add constraint shifts_no_overlap exclude using gist (
  employee_id with =,
  tstzrange(clock_in_at, coalesce(clock_out_at, 'infinity'::timestamptz), '[)') with &&)
  where (not hours_only);

-- the shift list gets the new column (added at the end; nothing else changes)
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
       s.hours_only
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

-- submitted reports remember which lines were "hours only" (same snapshot as before plus that one key)
create or replace function private.build_report_snapshot(p_group_id uuid, p_note text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cs     public.company_settings := private.settings();
  v_group  public.work_groups;
  v_totals jsonb := private.group_totals(p_group_id);
begin
  select * into v_group from public.work_groups where id = p_group_id;
  return jsonb_build_object(
    'schema', 'report-snapshot/1',
    'generated_at', now(),
    'time_zone', v_cs.time_zone,
    'currency_code', v_cs.currency_code,
    'company_name', v_cs.company_name,
    'employee', (select jsonb_build_object('employee_id', e.id, 'employee_number', e.employee_number,
                          'full_name', e.full_name, 'display_name', coalesce(e.display_name, e.full_name),
                          'email', g.google_email)
                 from public.employees e
                 left join public.employee_google_accounts g on g.employee_id = e.id and g.revoked_at is null
                 where e.id = v_group.employee_id),
    'worksite', (select jsonb_build_object('worksite_id', w.id, 'label', w.label, 'street', w.street,
                          'locality', w.locality, 'source', w.source)
                 from public.worksites w where w.id = v_group.worksite_id),
    'work_group', jsonb_build_object('work_group_id', v_group.id, 'cycle_number', v_group.cycle_number),
    'period', jsonb_build_object('start', v_totals ->> 'period_start', 'end', v_totals ->> 'period_end'),
    'shifts', coalesce((select jsonb_agg(jsonb_build_object(
                  'shift_id', s.id,
                  'work_date', private.local_date(s.clock_in_at),
                  'clock_in_at', s.clock_in_at,
                  'clock_out_at', s.clock_out_at,
                  'clock_in_local', to_char(s.clock_in_at at time zone v_cs.time_zone, 'YYYY-MM-DD HH24:MI'),
                  'clock_out_local', to_char(s.clock_out_at at time zone v_cs.time_zone, 'YYYY-MM-DD HH24:MI'),
                  'lunch_minutes', s.lunch_minutes,
                  'gross_minutes', s.gross_minutes,
                  'net_minutes', s.net_minutes,
                  'hourly_rate', private.rate_on(s.employee_id, private.local_date(s.clock_in_at)),
                  'estimated_amount', round(s.net_minutes / 60.0 * private.rate_on(s.employee_id, private.local_date(s.clock_in_at)), 2),
                  'clock_in_method', s.clock_in_method,
                  'source', s.source,
                  'hours_only', s.hours_only) order by s.clock_in_at)
                from public.shifts s where s.work_group_id = p_group_id and s.clock_out_at is not null), '[]'::jsonb),
    'totals', v_totals - 'period_start' - 'period_end',
    'notes', coalesce((select jsonb_agg(jsonb_build_object('note_id', n.id, 'title', n.title, 'body', n.body,
                                 'note_date', n.note_date, 'updated_at', n.updated_at) order by n.created_at)
                from public.notes n
                where n.employee_id = v_group.employee_id and not n.archived
                  and (n.work_group_id = p_group_id
                       or n.shift_id in (select id from public.shifts where work_group_id = p_group_id))), '[]'::jsonb),
    'employee_note', nullif(btrim(p_note), ''),
    'estimate_notice', 'Estimated earnings = net hours x hourly rate in effect on each shift date. Not an official payroll result; no deductions or overtime premiums applied.'
  );
end;
$$;

-- shared checks for an "hours only" entry
create or replace function private.check_hours_only(p_work_date date, p_minutes integer)
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if p_work_date is null then raise exception 'Choose a date' using errcode = '22023'; end if;
  if p_work_date > private.local_date(now()) then raise exception 'The date cannot be in the future' using errcode = '22023'; end if;
  if p_work_date < date '2000-01-01' then raise exception 'Choose a later date' using errcode = '22023'; end if;
  if p_minutes is null or p_minutes < 1 then raise exception 'Enter how many hours (more than 0)' using errcode = '22023'; end if;
  if p_minutes > 999 * 60 then raise exception 'Enter at most 999 hours at a time' using errcode = '22023'; end if;
end;
$$;

-- Administrator adds hours with only a date (no start or end time)
create or replace function public.admin_add_hours(
  p_employee_id   uuid,
  p_worksite_id   uuid,
  p_work_date     date,
  p_minutes       integer,
  p_reason        text,
  p_request_id    uuid,
  p_correction_id uuid default null
)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_cs     public.company_settings := private.settings();
  v_reason text := private.reason_or(p_reason, 'Hours added by an administrator');
  v_in     timestamptz;
  v_out    timestamptz;
  v_group  uuid;
  v_id     uuid;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select id into v_id from public.shifts where clock_in_request_id = p_request_id;
  if found then return private.shift_json(v_id) || jsonb_build_object('repeated_request', true); end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.worksites where id = p_worksite_id) then
    raise exception 'Worksite not found' using errcode = 'P0002';
  end if;
  perform private.check_hours_only(p_work_date, p_minutes);
  if p_correction_id is not null and not exists (select 1 from public.correction_requests
                                                 where id = p_correction_id and employee_id = p_employee_id) then
    raise exception 'Correction request not found for this employee' using errcode = 'P0002';
  end if;
  v_in  := p_work_date::timestamp at time zone v_cs.time_zone;
  v_out := v_in + make_interval(mins => p_minutes);

  perform set_config('app.audit_action', 'admin_add_hours', true);
  v_group := private.open_group_for(p_employee_id, p_worksite_id);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_at, clock_out_at, lunch_minutes,
                             clock_in_method, clock_in_request_id, source, hours_only)
  values (p_employee_id, v_group, p_worksite_id, v_in, v_out, 0, 'admin', p_request_id, 'admin_added', true)
  returning id into v_id;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, correction_request_id, changed_by)
  values (v_id, 1, 'admin_add', null,
          jsonb_build_object('hours_only', true, 'work_date', p_work_date, 'net_minutes', p_minutes,
                             'clock_in_at', v_in, 'clock_out_at', v_out, 'lunch_minutes', 0,
                             'worksite_id', p_worksite_id, 'work_group_id', v_group),
          v_reason, p_correction_id, v_admin);
  return private.shift_json(v_id) || jsonb_build_object('hours_only', true);
end;
$$;

-- Administrator changes an "hours only" entry (date, hours, job site),
-- or turns a finished shift into "hours only"
create or replace function public.admin_update_hours(
  p_shift_id      uuid,
  p_work_date     date,
  p_minutes       integer,
  p_worksite_id   uuid,
  p_reason        text,
  p_correction_id uuid default null
)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_cs     public.company_settings := private.settings();
  v_reason text := private.reason_or(p_reason, 'Edited by an administrator');
  v_old    public.shifts;
  v_in     timestamptz;
  v_out    timestamptz;
  v_group  uuid;
  v_site   uuid;
  v_kind   text := 'admin_edit';
begin
  select * into v_old from public.shifts where id = p_shift_id for update;
  if not found then raise exception 'Shift not found' using errcode = 'P0002'; end if;
  if v_old.clock_out_at is null then
    raise exception 'This shift is still running. Clock it out first.' using errcode = '22023';
  end if;
  perform private.check_hours_only(p_work_date, p_minutes);
  if p_correction_id is not null and not exists (select 1 from public.correction_requests
                                                 where id = p_correction_id and employee_id = v_old.employee_id) then
    raise exception 'Correction request not found for this employee' using errcode = 'P0002';
  end if;
  v_in  := p_work_date::timestamp at time zone v_cs.time_zone;
  v_out := v_in + make_interval(mins => p_minutes);

  v_site := coalesce(p_worksite_id, v_old.worksite_id);
  v_group := v_old.work_group_id;
  if v_site <> v_old.worksite_id then
    if not exists (select 1 from public.worksites where id = v_site) then
      raise exception 'Worksite not found' using errcode = 'P0002';
    end if;
    v_group := private.open_group_for(v_old.employee_id, v_site);
    v_kind := 'worksite_change';
  end if;

  perform set_config('app.audit_action', 'admin_update_hours', true);
  update public.shifts
     set clock_in_at = v_in, clock_out_at = v_out, lunch_minutes = 0, hours_only = true,
         worksite_id = v_site, work_group_id = v_group, needs_review = false, review_reason = null
   where id = p_shift_id;

  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, correction_request_id, changed_by)
  values (p_shift_id,
          coalesce((select max(revision_no) from public.shift_revisions where shift_id = p_shift_id), 0) + 1,
          v_kind,
          jsonb_build_object('hours_only', v_old.hours_only, 'clock_in_at', v_old.clock_in_at, 'clock_out_at', v_old.clock_out_at,
                             'lunch_minutes', v_old.lunch_minutes, 'worksite_id', v_old.worksite_id,
                             'work_group_id', v_old.work_group_id, 'net_minutes', v_old.net_minutes),
          (select jsonb_build_object('hours_only', true, 'work_date', p_work_date, 'clock_in_at', s.clock_in_at, 'clock_out_at', s.clock_out_at,
                                     'lunch_minutes', s.lunch_minutes, 'worksite_id', s.worksite_id,
                                     'work_group_id', s.work_group_id, 'net_minutes', s.net_minutes)
           from public.shifts s where s.id = p_shift_id),
          v_reason, p_correction_id, v_admin);

  perform private.flag_reports_changed(v_old.work_group_id);
  if v_group <> v_old.work_group_id then perform private.flag_reports_changed(v_group); end if;
  return private.shift_json(p_shift_id) || jsonb_build_object('hours_only', true);
end;
$$;

-- Editing an "hours only" entry with real times turns it back into a normal shift
create or replace function private.tg_shift_times_clear_hours_only()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if old.hours_only and new.hours_only and current_setting('app.audit_action', true) = 'admin_update_shift' then
    new.hours_only := false;
  end if;
  return new;
end;
$$;
drop trigger if exists shifts_clear_hours_only on public.shifts;
create trigger shifts_clear_hours_only before update on public.shifts
  for each row execute function private.tg_shift_times_clear_hours_only();

revoke all on function private.check_hours_only(date, integer), private.tg_shift_times_clear_hours_only() from public, anon, authenticated;
revoke all on function public.admin_add_hours(uuid, uuid, date, integer, text, uuid, uuid),
  public.admin_update_hours(uuid, date, integer, uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.admin_add_hours(uuid, uuid, date, integer, text, uuid, uuid),
  public.admin_update_hours(uuid, date, integer, uuid, text, uuid) to authenticated;

commit;
