-- =====================================================================
--  SHIFTORA — DATABASE STEP AV: a phone-alert test with Shiftora closed, and pay stub deductions
--  Run AFTER step AU. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. Phone alerts: "Test with Shiftora closed" (Notification settings → Phone alerts). About a minute after the
--     tap, the database itself makes a test alert, the same way as a real clock-in alert. It goes the whole way
--     (database → push-alerts function → phone), so close Shiftora after tapping and watch the lock screen.
--  2. Pay stub deductions (Admin settings → Pay stubs): for each employee, deductions such as income tax, CPP and
--     EI, as a percentage of the gross pay or a fixed amount. Every automatic pay stub made from now on takes them
--     off. Pay stubs already made don't change. The net pay never goes below zero.
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Phone alerts: a test that goes the whole way, with Shiftora closed
-- ---------------------------------------------------------------------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind = any (array['clock_in', 'clock_out', 'location', 'request',
  'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense', 'auto_punch', 'confirmed', 'rain', 'weekly', 'incator', 'stat', 'test']));
alter table public.employee_notifications drop constraint if exists employee_notifications_kind_check;
alter table public.employee_notifications add constraint employee_notifications_kind_check check (kind = any (array['schedule', 'notice', 'time_off', 'expense', 'hours', 'test']));

create table if not exists private.push_tests (
  employee_id uuid primary key references public.employees(id) on delete cascade,
  due_at      timestamptz not null,
  asked_at    timestamptz not null default now(),
  is_admin    boolean not null default false
);
alter table private.push_tests add column if not exists is_admin boolean not null default false;

-- the person taps "Test with Shiftora closed": a test alert is made about a minute later
create or replace function public.request_push_test()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  insert into private.push_tests (employee_id, due_at, is_admin) values (v_me, now() + interval '20 seconds', private.is_admin())
  on conflict (employee_id) do update set due_at = excluded.due_at, asked_at = now(), is_admin = excluded.is_admin;
  return jsonb_build_object('due_at', now() + interval '20 seconds',
    'scheduler', exists (select 1 from cron.job where jobname = 'shiftora-push-test' and active));
end;
$$;

-- every minute: make the test alerts that are due (an administrator's goes to administrators' phones,
-- an employee's to that employee's phones), the same way real alerts are made
create or replace function private.push_test_tick()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  t record;
  n integer := 0;
begin
  for t in delete from private.push_tests where due_at <= now() returning * loop
    if t.is_admin then
      insert into public.notifications (kind, employee_id, title, body, link)
      values ('test', t.employee_id, 'Test alert: phone alerts work',
              'This came from the database while Shiftora was closed, the same way as a real alert (' || split_part(coalesce(private.person_name(t.employee_id), ''), ' ', 1) || '’s test).',
              'admin/notifications');
    else
      perform private.notify_employee(t.employee_id, 'test', 'Test alert: phone alerts work',
              'This came while Shiftora was closed, the same way as your schedule and notices.', 'messages', null, '{}'::jsonb);
    end if;
    n := n + 1;
  end loop;
  return n;
end;
$$;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-push-test';
  perform cron.schedule('shiftora-push-test', '* * * * *', 'select private.push_test_tick();');
exception when others then
  raise notice 'The phone-alert test could not be scheduled (%).', sqlerrm;
end $$;

revoke all on function public.request_push_test() from public, anon;
grant execute on function public.request_push_test() to authenticated;
revoke all on function private.push_test_tick() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Pay stub deductions for each employee
-- ---------------------------------------------------------------------
create table if not exists public.employee_deductions (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.employees(id) on delete cascade,
  label       text not null check (length(btrim(label)) between 1 and 80),
  kind        text not null check (kind in ('percent', 'amount')),
  value       numeric(12, 4) not null check (value >= 0 and (kind <> 'percent' or value <= 100)),
  sort        integer not null default 0,
  created_at  timestamptz not null default now(),
  updated_by  uuid references public.employees(id) on delete set null
);
create index if not exists employee_deductions_emp_idx on public.employee_deductions (employee_id, sort);
alter table public.employee_deductions enable row level security;
revoke all on public.employee_deductions from anon, authenticated;
-- read and changed only through the functions below

-- Admin settings → Pay stubs: everyone and their deductions
create or replace function public.admin_deductions_overview()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', e.full_name, 'number', e.employee_number, 'role', x.role,
             'deductions', coalesce((select jsonb_agg(jsonb_build_object('label', d.label, 'kind', d.kind, 'value', d.value) order by d.sort, d.created_at)
                                       from public.employee_deductions d where d.employee_id = e.id), '[]'::jsonb))
           order by e.full_name)
      from public.employees e
      join public.employee_access x on x.employee_id = e.id
     where x.status = 'active'), '[]'::jsonb);
end;
$$;

-- one person's deductions (the whole list is replaced). p_items: [{label, kind: 'percent'|'amount', value}]
create or replace function public.admin_set_deductions(p_employee uuid, p_items jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  x       jsonb;
  i       integer := 0;
  v_label text;
  v_kind  text;
  v_value numeric;
begin
  if not exists (select 1 from public.employees where id = p_employee) then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' then raise exception 'Invalid list' using errcode = '22023'; end if;
  if jsonb_array_length(p_items) > 12 then raise exception 'At most 12 deductions per person' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_set_deductions', true);
  delete from public.employee_deductions where employee_id = p_employee;
  for x in select * from jsonb_array_elements(p_items) loop
    v_label := btrim(coalesce(x ->> 'label', ''));
    v_kind  := coalesce(x ->> 'kind', 'percent');
    begin
      v_value := nullif(btrim(coalesce(x ->> 'value', '')), '')::numeric;
    exception when others then
      raise exception 'The value for “%” isn’t a number', v_label using errcode = '22023';
    end;
    if v_label = '' and v_value is null then continue; end if;
    if v_label = '' then raise exception 'Every deduction needs a name' using errcode = '22023'; end if;
    if v_kind not in ('percent', 'amount') then raise exception 'Invalid kind' using errcode = '22023'; end if;
    if v_value is null or v_value < 0 then raise exception 'The value for “%” must be 0 or more', v_label using errcode = '22023'; end if;
    if v_kind = 'percent' and v_value > 100 then raise exception '“%” can’t be more than 100%%', v_label using errcode = '22023'; end if;
    insert into public.employee_deductions (employee_id, label, kind, value, sort, updated_by)
    values (p_employee, left(v_label, 80), v_kind, round(v_value, 4), i, v_admin);
    i := i + 1;
  end loop;
  return jsonb_build_object('saved', i);
end;
$$;

-- for "New pay stub": one person's deductions
create or replace function public.admin_get_deductions(p_employee uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(jsonb_build_object('label', d.label, 'kind', d.kind, 'value', d.value) order by d.sort, d.created_at)
                     from public.employee_deductions d where d.employee_id = p_employee), '[]'::jsonb);
end;
$$;

revoke all on function public.admin_deductions_overview(), public.admin_set_deductions(uuid, jsonb), public.admin_get_deductions(uuid) from public, anon;
grant execute on function public.admin_deductions_overview(), public.admin_set_deductions(uuid, jsonb), public.admin_get_deductions(uuid) to authenticated;

-- the automatic pay stub (step AS), now with the person's deductions
create or replace function private.auto_paystub(p_submission uuid)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_e     public.employees;
  v_dates date[];
  v_earn  jsonb;
  v_gross numeric;
  v_pay   date := private.local_date(now());
  v_row   public.paystubs;
  v_x     text;
  v_ded   jsonb := '[]'::jsonb;
  v_dsum  numeric := 0;
  v_amt   numeric;
  v_d     record;
begin
  if not coalesce(v_cs.auto_paystubs, true) then return null; end if;
  select * into v_sub from public.hour_submissions where id = p_submission;
  if v_sub.id is null or v_sub.period_start is null then return null; end if;
  if exists (select 1 from public.paystubs where submission_id = p_submission and voided_at is null) then return null; end if;
  select * into v_e from public.employees where id = v_sub.employee_id;
  if v_e.id is null then return null; end if;
  -- the days with hours in this submission
  select array_agg(distinct private.local_date(s.clock_in_at)) into v_dates
    from public.shifts s
   where s.clock_out_at is not null
     and s.work_group_id in (select r.work_group_id from public.reports r where r.submission_id = p_submission);
  if v_dates is null then return null; end if;
  -- someone without a wage rate: no automatic stub
  if exists (select 1 from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
              where d.work_date = any (v_dates) and (d.missing_rate or d.hourly_rate is null)) then return null; end if;
  v_x := trim(trailing '.' from trim(trailing '0' from to_char(v_cs.ot_multiplier, 'FM990.00')));
  with d as (
    select d.work_date, d.hourly_rate as rate, d.regular_minutes, d.overtime_minutes, d.double_time_minutes,
           coalesce((select sum(sd.net_minutes) from public.shift_details sd
                      where sd.employee_id = v_sub.employee_id and sd.work_date = d.work_date and not sd.is_active and sd.worksite_source = 'stat'), 0) as stat
      from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
     where d.work_date = any (v_dates)),
  lines as (
    select 1 as ord, 'Regular hours' as label, rate, sum(regular_minutes - stat) as minutes, 1.0::numeric as mult from d group by rate
    union all
    select 2, 'Overtime (' || v_x || '×)', rate, sum(overtime_minutes), v_cs.ot_multiplier from d group by rate
    union all
    select 3, 'Double time (' || trim(trailing '.' from trim(trailing '0' from to_char(v_cs.dt_multiplier, 'FM990.00'))) || '×)', rate, sum(double_time_minutes), v_cs.dt_multiplier from d group by rate
    union all
    select 4, 'Statutory holiday pay', rate, sum(stat), 1.0 from d group by rate)
  select coalesce(jsonb_agg(jsonb_build_object('label', label, 'hours', round(minutes / 60.0, 2), 'rate', round(rate * mult, 4),
                                               'amount', round(minutes / 60.0 * rate * mult, 2)) order by ord, rate), '[]'::jsonb)
    into v_earn
    from lines where minutes > 0;
  if jsonb_array_length(v_earn) = 0 then return null; end if;
  select sum((x ->> 'amount')::numeric) into v_gross from jsonb_array_elements(v_earn) x;
  -- this person's deductions (Admin settings → Pay stubs): a percentage of the gross pay, or a fixed amount.
  -- They never take the net pay below zero.
  for v_d in select * from public.employee_deductions x where x.employee_id = v_e.id and x.value > 0 order by x.sort, x.created_at loop
    v_amt := case when v_d.kind = 'percent' then round(v_gross * v_d.value / 100.0, 2) else round(v_d.value, 2) end;
    v_amt := least(v_amt, greatest(v_gross - v_dsum, 0));
    if v_amt > 0 then
      v_ded := v_ded || jsonb_build_array(jsonb_build_object('label', v_d.label, 'amount', v_amt,
                 'basis', case when v_d.kind = 'percent' then trim(trailing '.' from trim(trailing '0' from to_char(v_d.value, 'FM990.0000'))) || '%' else null end));
      v_dsum := v_dsum + v_amt;
    end if;
  end loop;

  perform set_config('app.audit_action', 'auto_paystub', true);
  insert into public.paystubs (employee_id, employee, company, period_start, period_end, pay_date, earnings, deductions, gross, total_deductions, net,
                               note, currency_code, show_employee, created_by, submission_id, is_auto)
  values (v_e.id,
          jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id, 'address', nullif(btrim(coalesce(v_e.residential_address, '')), '')),
          jsonb_build_object('name', v_cs.company_name, 'address', v_cs.company_address, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email),
          v_sub.period_start, v_sub.period_end, v_pay, v_earn, v_ded, v_gross, v_dsum, v_gross - v_dsum,
          case when jsonb_array_length(v_ded) > 0
               then 'Made automatically when the hours were submitted. Deductions are the percentages and amounts set for this employee.'
               else 'Made automatically when the hours were submitted. Deductions (income tax, CPP, EI) are not included.' end,
          v_cs.currency_code, true, null, p_submission, true)
  returning * into v_row;
  update public.paystubs set ytd = private.paystub_ytd(v_e.id, v_pay) where id = v_row.id returning * into v_row;
  -- hours sent back and submitted again: the automatic stub of the earlier submission no longer counts
  update public.paystubs p set voided_at = now(), void_reason = 'Replaced by No. ' || lpad(v_row.number::text, 5, '0') || ' (the hours were submitted again)'
   where p.employee_id = v_e.id and p.is_auto and p.voided_at is null and p.id <> v_row.id and p.submission_id is not null
     and not exists (select 1 from public.reports r where r.submission_id = p.submission_id);
  perform private.notify_employee(v_e.id, 'hours', 'Your pay stub is ready',
    format('Pay stub No. %s for %s – %s: %s %s. Open Earnings & payments to see or save it.', lpad(v_row.number::text, 5, '0'),
           to_char(v_row.period_start, 'Mon FMDD'), to_char(v_row.period_end, 'Mon FMDD, YYYY'), to_char(v_row.net, 'FM999,999,990.00'), v_row.currency_code),
    'earnings', null, jsonb_build_object('paystub', v_row.id));
  return v_row.id;
end;
$$;

revoke all on function private.auto_paystub(uuid) from public, anon, authenticated;

commit;

notify pgrst, 'reload schema';
