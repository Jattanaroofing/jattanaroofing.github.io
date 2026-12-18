-- =====================================================================
--  EMPLOYEE TIME CLOCK — DATABASE STEP E (optional reasons)
--  Run AFTER steps A, B, C and D. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Makes the reason OPTIONAL when an administrator edits, adds or deletes a
--  shift. If no reason is typed, the history records "Edited by an
--  administrator" (or "Added…" / "Deleted…"), together with who did it and when.
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
-- =====================================================================
begin;

-- Reason typed by the administrator, or a standard wording when left empty.
create or replace function private.reason_or(p_reason text, p_default text)
returns text
language sql immutable set search_path = ''
as $$
  select case
    when p_reason is null or length(btrim(p_reason)) = 0 then p_default
    when length(btrim(p_reason)) < 3 then p_default || ': ' || btrim(p_reason)
    else left(btrim(p_reason), 1000)
  end;
$$;

revoke all on function private.reason_or(text, text) from public, anon, authenticated;

-- Same functions as before; only the reason line changed.
create or replace function public.admin_update_shift(
  p_shift_id         uuid,
  p_clock_in_local   timestamp,
  p_clock_out_local  timestamp,
  p_lunch_minutes    integer,
  p_worksite_id      uuid,
  p_reason           text,
  p_correction_id    uuid default null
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
  v_in  := p_clock_in_local at time zone v_cs.time_zone;
  v_out := p_clock_out_local at time zone v_cs.time_zone;
  if v_in is null then raise exception 'Clock-in time is required' using errcode = '22023'; end if;
  if v_in > now() + interval '1 minute' or v_out > now() + interval '1 minute' then
    raise exception 'Times cannot be in the future' using errcode = '22023';
  end if;
  if v_out is not null and v_out <= v_in then
    raise exception 'Clock-out must be after clock-in' using errcode = '22023';
  end if;
  if v_out is null and v_old.clock_out_at is not null then
    raise exception 'A completed shift must keep a clock-out time' using errcode = '22023';
  end if;
  if coalesce(p_lunch_minutes, 0) < 0 or coalesce(p_lunch_minutes, 0) > v_cs.max_lunch_minutes then
    raise exception 'Lunch must be between 0 and % minutes', v_cs.max_lunch_minutes using errcode = '22023';
  end if;
  if v_out is null and coalesce(p_lunch_minutes, 0) > 0 then
    raise exception 'Lunch can only be set once the shift has a clock-out time' using errcode = '22023';
  end if;
  if v_out is not null and coalesce(p_lunch_minutes, 0) > 0
     and p_lunch_minutes * 60 >= extract(epoch from (v_out - v_in)) then
    raise exception 'Lunch cannot be as long as the shift' using errcode = '22023';
  end if;
  if p_correction_id is not null and not exists (select 1 from public.correction_requests
                                                 where id = p_correction_id and employee_id = v_old.employee_id) then
    raise exception 'Correction request not found for this employee' using errcode = 'P0002';
  end if;

  v_site := coalesce(p_worksite_id, v_old.worksite_id);
  v_group := v_old.work_group_id;
  if v_site <> v_old.worksite_id then
    if not exists (select 1 from public.worksites where id = v_site) then
      raise exception 'Worksite not found' using errcode = 'P0002';
    end if;
    v_group := private.open_group_for(v_old.employee_id, v_site);
    v_kind := 'worksite_change';
  end if;

  perform set_config('app.audit_action', 'admin_update_shift', true);
  update public.shifts
     set clock_in_at = v_in, clock_out_at = v_out, lunch_minutes = coalesce(p_lunch_minutes, 0),
         worksite_id = v_site, work_group_id = v_group,
         needs_review = case when v_out is not null and extract(epoch from (v_out - v_in)) > v_cs.max_shift_hours * 3600
                             then true else false end,
         review_reason = case when v_out is not null and extract(epoch from (v_out - v_in)) > v_cs.max_shift_hours * 3600
                              then 'Shift longer than ' || v_cs.max_shift_hours || ' hours' else null end
   where id = p_shift_id;

  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, correction_request_id, changed_by)
  values (p_shift_id,
          coalesce((select max(revision_no) from public.shift_revisions where shift_id = p_shift_id), 0) + 1,
          v_kind,
          jsonb_build_object('clock_in_at', v_old.clock_in_at, 'clock_out_at', v_old.clock_out_at,
                             'lunch_minutes', v_old.lunch_minutes, 'worksite_id', v_old.worksite_id,
                             'work_group_id', v_old.work_group_id, 'net_minutes', v_old.net_minutes),
          (select jsonb_build_object('clock_in_at', s.clock_in_at, 'clock_out_at', s.clock_out_at,
                                     'lunch_minutes', s.lunch_minutes, 'worksite_id', s.worksite_id,
                                     'work_group_id', s.work_group_id, 'net_minutes', s.net_minutes)
           from public.shifts s where s.id = p_shift_id),
          v_reason, p_correction_id, v_admin);

  perform private.flag_reports_changed(v_old.work_group_id);
  if v_group <> v_old.work_group_id then perform private.flag_reports_changed(v_group); end if;
  return private.shift_json(p_shift_id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another shift for this employee.' using errcode = '23P01';
  when unique_violation then
    raise exception 'This employee already has an active shift.' using errcode = '23505';
end;
$$;

create or replace function public.admin_add_shift(
  p_employee_id     uuid,
  p_worksite_id     uuid,
  p_clock_in_local  timestamp,
  p_clock_out_local timestamp,
  p_lunch_minutes   integer,
  p_reason          text,
  p_request_id      uuid,
  p_correction_id   uuid default null
)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_cs     public.company_settings := private.settings();
  v_reason text := private.reason_or(p_reason, 'Added by an administrator');
  v_in     timestamptz := p_clock_in_local at time zone v_cs.time_zone;
  v_out    timestamptz := p_clock_out_local at time zone v_cs.time_zone;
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
  if v_in is null or v_out is null or v_out <= v_in then
    raise exception 'Enter a clock-in and a later clock-out time' using errcode = '22023';
  end if;
  if v_out > now() + interval '1 minute' then
    raise exception 'Times cannot be in the future' using errcode = '22023';
  end if;
  if coalesce(p_lunch_minutes, 0) < 0 or coalesce(p_lunch_minutes, 0) > v_cs.max_lunch_minutes
     or coalesce(p_lunch_minutes, 0) * 60 >= extract(epoch from (v_out - v_in)) and coalesce(p_lunch_minutes, 0) > 0 then
    raise exception 'Invalid lunch duration' using errcode = '22023';
  end if;
  if p_correction_id is not null and not exists (select 1 from public.correction_requests
                                                 where id = p_correction_id and employee_id = p_employee_id) then
    raise exception 'Correction request not found for this employee' using errcode = 'P0002';
  end if;

  perform set_config('app.audit_action', 'admin_add_shift', true);
  v_group := private.open_group_for(p_employee_id, p_worksite_id);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_at, clock_out_at, lunch_minutes,
                             clock_in_method, clock_in_request_id, source)
  values (p_employee_id, v_group, p_worksite_id, v_in, v_out, coalesce(p_lunch_minutes, 0), 'admin', p_request_id, 'admin_added')
  returning id into v_id;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, correction_request_id, changed_by)
  values (v_id, 1, 'admin_add', null,
          jsonb_build_object('clock_in_at', v_in, 'clock_out_at', v_out, 'lunch_minutes', coalesce(p_lunch_minutes, 0),
                             'worksite_id', p_worksite_id, 'work_group_id', v_group),
          v_reason, p_correction_id, v_admin);
  return private.shift_json(v_id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another shift for this employee.' using errcode = '23P01';
end;
$$;

create or replace function public.admin_delete_shift(p_shift_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_reason text := private.reason_or(p_reason, 'Deleted by an administrator');
  v_emp    uuid;
  v_old    public.shifts;
  v_done   public.deleted_shifts;
  v_site   text;
  v_rep    text;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_done from public.deleted_shifts where request_id = p_request_id;
  if found then return to_jsonb(v_done) - 'shift' - 'breaks' - 'revisions' || jsonb_build_object('repeated_request', true); end if;
  select employee_id into v_emp from public.shifts where id = p_shift_id;
  if v_emp is null then
    if exists (select 1 from public.deleted_shifts where id = p_shift_id) then
      raise exception 'This shift was already deleted.' using errcode = 'P0001';
    end if;
    raise exception 'Shift not found' using errcode = 'P0002';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_emp::text, 0));
  select * into v_old from public.shifts where id = p_shift_id for update;
  if not found then raise exception 'Shift not found' using errcode = 'P0002'; end if;

  select w.label into v_site from public.worksites w where w.id = v_old.worksite_id;
  select r.status into v_rep from public.reports r where r.work_group_id = v_old.work_group_id
   order by r.submitted_at desc nulls last limit 1;

  perform set_config('app.audit_action', 'admin_delete_shift', true);
  insert into public.deleted_shifts (id, employee_id, work_date, clock_in_at, clock_out_at, net_minutes, worksite_label, report_status,
                                     deleted_by, reason, shift, breaks, revisions, request_id)
  values (v_old.id, v_old.employee_id, private.local_date(v_old.clock_in_at), v_old.clock_in_at, v_old.clock_out_at, v_old.net_minutes,
          v_site, v_rep, v_admin, v_reason, to_jsonb(v_old),
          coalesce((select jsonb_agg(to_jsonb(b) order by b.started_at) from public.shift_breaks b where b.shift_id = p_shift_id), '[]'::jsonb),
          coalesce((select jsonb_agg(to_jsonb(r) order by r.revision_no) from public.shift_revisions r where r.shift_id = p_shift_id), '[]'::jsonb),
          p_request_id)
  returning * into v_done;

  -- notes and correction requests stay; they just no longer point at the shift
  update public.notes set shift_id = null where shift_id = p_shift_id;
  update public.correction_requests set shift_id = null,
         work_group_id = coalesce(work_group_id, v_old.work_group_id)
   where shift_id = p_shift_id;

  perform set_config('timeclock.deleting_shift', 'on', true);
  delete from public.shift_revisions where shift_id = p_shift_id;
  delete from public.shift_breaks    where shift_id = p_shift_id;
  delete from public.shifts          where id = p_shift_id;
  perform set_config('timeclock.deleting_shift', 'off', true);

  -- submitted reports that contained this shift are marked "changed after submission"
  perform private.flag_reports_changed(v_old.work_group_id);
  return to_jsonb(v_done) - 'shift' - 'breaks' - 'revisions';
end;
$$;

commit;
