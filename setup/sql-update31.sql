-- =====================================================================
--  SHIFTORA — DATABASE STEP AE: submit an employee's hours for chosen dates
--  Run AFTER steps A to AD. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  When an administrator submits hours for employees, they can choose the
--  dates (from ... to ...). Only finished shifts on those days are
--  submitted; the hours on other days stay "not submitted", exactly as they
--  are. Without dates it works as before (everything not submitted yet).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- one employee's finished shifts from p_from to p_to (work days), as one batch
create or replace function private.submit_range_for(p_emp uuid, p_from date, p_to date, p_note text, p_admin uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs   public.company_settings := private.settings();
  v_sub  public.hour_submissions;
  v_g    public.work_groups;
  v_into uuid;
  v_r    jsonb;
  v_n    integer := 0;
  v_in   uuid[];
begin
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_emp::text, 0));
  if p_note is not null and length(p_note) > 2000 then
    raise exception 'Note is too long (2000 characters max).' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_submit_hours', true);
  insert into public.hour_submissions (employee_id, request_id, employee_note, currency_code, is_auto, submitted_by)
  values (p_emp, gen_random_uuid(), nullif(btrim(p_note), ''), v_cs.currency_code, false, p_admin)
  returning * into v_sub;

  for v_g in
    select g.* from public.work_groups g
     where g.employee_id = p_emp and g.status in ('open', 'returned')
       and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null
                    and private.local_date(s.clock_in_at) between p_from and p_to)
     order by g.opened_at
  loop
    select array_agg(s.id) into v_in from public.shifts s
     where s.work_group_id = v_g.id and s.clock_out_at is not null and private.local_date(s.clock_in_at) between p_from and p_to;
    if exists (select 1 from public.shifts s where s.work_group_id = v_g.id and not (s.id = any (v_in))) then
      -- the group also has hours on other days (or someone on the clock): those stay where they are,
      -- and the chosen days move to a group of their own that is submitted now
      insert into public.work_groups (employee_id, worksite_id, cycle_number, status)
      values (p_emp, v_g.worksite_id,
              (select coalesce(max(cycle_number), 0) + 1 from public.work_groups where employee_id = p_emp and worksite_id = v_g.worksite_id), 'returned')
      returning id into v_into;
      update public.shifts set work_group_id = v_into where id = any (v_in);
    else
      v_into := v_g.id;
    end if;
    v_r := private.submit_report_for(p_emp, v_into, gen_random_uuid(), p_note);
    perform set_config('app.audit_action', 'admin_submit_hours', true);
    update public.reports set submission_id = v_sub.id, submitted_by = p_admin where id = (v_r ->> 'report_id')::uuid;
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then
    raise exception 'There are no hours to submit on those days.' using errcode = 'P0001', hint = 'NOTHING_TO_SUBMIT';
  end if;

  update public.hour_submissions h
     set (period_start, period_end, shift_count, net_minutes, estimated_amount) =
         (select min(r.period_start), max(r.period_end),
                 coalesce(sum(jsonb_array_length(sn.snapshot -> 'shifts')), 0)::integer,
                 coalesce(sum(r.snapshot_net_minutes), 0), sum(r.snapshot_estimated_amount)
          from public.reports r
          join public.report_snapshots sn on sn.report_id = r.id and sn.version = r.submission_count
          where r.submission_id = h.id)
   where h.id = v_sub.id
  returning * into v_sub;
  return to_jsonb(v_sub);
end;
$$;

-- the administrator's "Submit hours": now with optional dates
drop function if exists public.admin_submit_hours(uuid[], text);
create or replace function public.admin_submit_hours(p_employee_ids uuid[] default null, p_note text default null,
                                                     p_from date default null, p_to date default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   record;
  v_r     jsonb;
  v_out   jsonb := '[]'::jsonb;
  v_note  text := coalesce(nullif(btrim(p_note), ''), 'Submitted by an administrator');
  v_range boolean := p_from is not null or p_to is not null;
  v_from  date := coalesce(p_from, '1900-01-01');
  v_to    date := coalesce(p_to, '2999-12-31');
begin
  if length(v_note) > 2000 then raise exception 'Note is too long (2000 characters max).' using errcode = '22023'; end if;
  if v_from > v_to then raise exception 'The first day must be before the last day.' using errcode = '22023'; end if;
  perform private.auto_end_lunches();
  for v_emp in
    select e.id, coalesce(e.display_name, e.full_name) as name
      from public.employees e
     where (p_employee_ids is null or e.id = any (p_employee_ids))
       and exists (select 1 from public.work_groups g
                    where g.employee_id = e.id and g.status in ('open', 'returned')
                      and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null
                                   and (not v_range or private.local_date(s.clock_in_at) between v_from and v_to)))
     order by name
  loop
    -- someone on the clock: everything at once must wait; chosen days that don't include that shift can go
    if exists (select 1 from public.shifts where employee_id = v_emp.id and clock_out_at is null
                and (not v_range or private.local_date(clock_in_at) between v_from and v_to)) then
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'on_the_clock');
      continue;
    end if;
    begin
      perform set_config('timeclock.admin_submit', 'on', true);
      if v_range then
        v_r := private.submit_range_for(v_emp.id, v_from, v_to, v_note, v_admin);
      else
        v_r := private.submit_hours_for(v_emp.id, gen_random_uuid(), v_note, false);
        update public.hour_submissions set submitted_by = v_admin where id = (v_r ->> 'id')::uuid;
      end if;
      perform set_config('timeclock.admin_submit', 'off', true);
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'submitted',
        'net_minutes', v_r -> 'net_minutes', 'shift_count', v_r -> 'shift_count', 'estimated_amount', v_r -> 'estimated_amount',
        'period_start', v_r -> 'period_start', 'period_end', v_r -> 'period_end');
    exception when others then
      perform set_config('timeclock.admin_submit', 'off', true);
      v_out := v_out || jsonb_build_object('employee_id', v_emp.id, 'name', v_emp.name, 'status', 'failed', 'error', sqlerrm);
    end;
  end loop;
  -- chosen people with nothing to submit
  if p_employee_ids is not null then
    v_out := v_out || coalesce((select jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'status', 'nothing'))
      from public.employees e where e.id = any (p_employee_ids)
       and not exists (select 1 from jsonb_array_elements(v_out) x where (x ->> 'employee_id')::uuid = e.id)), '[]'::jsonb);
  end if;
  return jsonb_build_object('results', v_out,
    'submitted', (select count(*) from jsonb_array_elements(v_out) x where x ->> 'status' = 'submitted'),
    'on_the_clock', (select count(*) from jsonb_array_elements(v_out) x where x ->> 'status' = 'on_the_clock'));
end;
$$;

revoke all on function private.submit_range_for(uuid, date, date, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_submit_hours(uuid[], text, date, date) from public, anon, authenticated;
grant execute on function public.admin_submit_hours(uuid[], text, date, date) to authenticated;

commit;
