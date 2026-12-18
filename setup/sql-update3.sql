-- =====================================================================
--  EMPLOYEE TIME CLOCK — UPDATE 3
--  Run AFTER database steps A and B. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS": this
--   script turns Row Level Security on itself.)
--
--  Adds:
--    * lunch punches (start / end lunch while on the clock)
--    * two-step clock-out: the time is fixed the moment "Clock out" is tapped
--    * administrator can clock employees out
--    * "Submit hours" batches, and marking a batch as paid
--    * backups requested by the app right after every change
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Lunch punches and the two-step clock-out
-- ---------------------------------------------------------------------
create table public.shift_breaks (
  id               uuid primary key default gen_random_uuid(),
  shift_id         uuid not null,
  employee_id      uuid not null references public.employees(id) on delete restrict,
  started_at       timestamptz not null default now(),
  ended_at         timestamptz,
  start_request_id uuid unique,
  end_request_id   uuid unique,
  created_at       timestamptz not null default now(),
  foreign key (shift_id, employee_id) references public.shifts (id, employee_id),
  check (ended_at is null or ended_at >= started_at)
);
create unique index shift_breaks_one_open on public.shift_breaks (shift_id) where ended_at is null;
create index shift_breaks_shift_idx on public.shift_breaks (shift_id);

alter table public.shifts
  add column clock_out_pending_at timestamptz,
  add constraint shifts_pending_only_while_active check (clock_out_pending_at is null or clock_out_at is null);

alter table public.shift_revisions drop constraint shift_revisions_change_kind_check;
alter table public.shift_revisions add constraint shift_revisions_change_kind_check
  check (change_kind in ('admin_edit', 'admin_add', 'worksite_change', 'admin_clock_out'));

-- ---------------------------------------------------------------------
-- 2. Submitted hours (one batch per "Submit hours")
-- ---------------------------------------------------------------------
create table public.hour_submissions (
  id                 uuid primary key default gen_random_uuid(),
  employee_id        uuid not null references public.employees(id) on delete restrict,
  submitted_at       timestamptz not null default now(),
  request_id         uuid not null unique,
  employee_note      text check (employee_note is null or length(employee_note) <= 2000),
  period_start       date,
  period_end         date,
  shift_count        integer not null default 0,
  net_minutes        numeric not null default 0,
  estimated_amount   numeric(12,2),
  currency_code      text not null,
  status             text not null default 'submitted' check (status in ('submitted', 'paid')),
  paid_at            timestamptz,
  paid_by            uuid references public.employees(id) on delete restrict,
  paid_on            date,
  payment_method     text check (payment_method is null or length(payment_method) <= 60),
  payment_reference  text check (payment_reference is null or length(payment_reference) <= 80),
  amount_paid        numeric(12,2),
  paid_request_id    uuid unique,
  unique (id, employee_id)
);
create index hour_submissions_status_idx on public.hour_submissions (status, submitted_at desc);

alter table public.reports add column submission_id uuid;
alter table public.reports add constraint reports_submission_fk
  foreign key (submission_id, employee_id) references public.hour_submissions (id, employee_id);
create index reports_submission_idx on public.reports (submission_id);

-- A payment reference may repeat across the reports of one batch, but never twice on one report.
drop index public.payments_reference_unique;
create unique index payments_reference_unique on public.payments (report_id, lower(reference))
  where reference is not null and voided_at is null;

-- Backups requested by the app after a change
alter table public.backup_runs drop constraint backup_runs_trigger_check;
alter table public.backup_runs add constraint backup_runs_trigger_check
  check (trigger in ('manual', 'auto_change', 'scheduled', 'app_change'));
alter table public.company_settings drop constraint company_settings_backup_after_change_minutes_check;
alter table public.company_settings add constraint company_settings_backup_after_change_minutes_check
  check (backup_after_change_minutes between 1 and 1440);
update public.company_settings set backup_after_change_minutes = 2 where backup_after_change_minutes = 10;
alter table public.company_settings alter column backup_after_change_minutes set default 2;

-- ---------------------------------------------------------------------
-- 3. Triggers, Row Level Security, views
-- ---------------------------------------------------------------------
create trigger shift_breaks_audit     after insert or update or delete on public.shift_breaks     for each row execute function private.audit_row_change('id');
create trigger hour_submissions_audit after insert or update or delete on public.hour_submissions for each row execute function private.audit_row_change('id');
create trigger shift_breaks_no_delete     before delete on public.shift_breaks     for each row execute function private.block_changes();
create trigger hour_submissions_no_delete before delete on public.hour_submissions for each row execute function private.block_changes();

alter table public.shift_breaks     enable row level security;
alter table public.hour_submissions enable row level security;
revoke all on public.shift_breaks, public.hour_submissions from anon, authenticated;
grant select on public.shift_breaks, public.hour_submissions to authenticated;
create policy shift_breaks_read on public.shift_breaks for select to authenticated
  using (employee_id = (select private.current_employee_id()) or (select private.is_admin()));
create policy hour_submissions_read on public.hour_submissions for select to authenticated
  using (employee_id = (select private.current_employee_id()) or (select private.is_admin()));

create view public.submission_details with (security_invoker = true) as
select h.*,
       e.employee_number,
       e.full_name,
       coalesce(e.display_name, e.full_name) as display_name,
       x.report_count,
       x.worksites,
       x.amount_due,
       x.amount_paid_total,
       x.current_net_minutes,
       x.current_estimated_amount,
       x.has_returned,
       x.missing_rate,
       x.changed_after_submission
from public.hour_submissions h
join public.employees e on e.id = h.employee_id
left join lateral (
  select count(r.id)                                                           as report_count,
         string_agg(distinct gs.worksite_label, '; ')                          as worksites,
         coalesce(sum(coalesce(r.approved_amount, r.snapshot_estimated_amount)), 0) as amount_due,
         coalesce(sum(r.amount_paid), 0)                                       as amount_paid_total,
         coalesce(sum(gs.net_minutes), 0)                                      as current_net_minutes,
         coalesce(sum(gs.estimated_amount), 0)                                 as current_estimated_amount,
         coalesce(bool_or(r.status = 'returned'), false)                       as has_returned,
         coalesce(bool_or(gs.missing_rate), false)                             as missing_rate,
         coalesce(bool_or(r.changed_after_submission), false)                  as changed_after_submission
  from public.reports r
  join public.group_summaries gs on gs.work_group_id = r.work_group_id
  where r.submission_id = h.id) x on true;
revoke all on public.submission_details from anon, authenticated;
grant select on public.submission_details to authenticated;

-- ---------------------------------------------------------------------
-- 4. Helpers
-- ---------------------------------------------------------------------
-- Minutes of lunch punched on a shift, counted up to a given moment.
create or replace function private.break_minutes(p_shift_id uuid, p_upto timestamptz)
returns integer
language sql stable security definer set search_path = ''
as $$
  select coalesce(round(sum(extract(epoch from (least(coalesce(b.ended_at, p_upto), p_upto) - b.started_at))) / 60.0), 0)::integer
  from public.shift_breaks b
  where b.shift_id = p_shift_id and b.started_at < p_upto;
$$;

create or replace function private.shift_json(p_shift_id uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'shift_id', s.id, 'employee_id', s.employee_id, 'work_group_id', s.work_group_id,
    'cycle_number', g.cycle_number, 'worksite_id', w.id, 'worksite_label', w.label,
    'worksite_source', w.source, 'clock_in_method', s.clock_in_method,
    'clock_in_at', s.clock_in_at, 'clock_out_at', s.clock_out_at,
    'clock_out_pending_at', s.clock_out_pending_at,
    'lunch_started_at', (select b.started_at from public.shift_breaks b where b.shift_id = s.id and b.ended_at is null),
    'break_count', (select count(*) from public.shift_breaks b where b.shift_id = s.id),
    'break_minutes_closed', coalesce((select round(sum(extract(epoch from (b.ended_at - b.started_at))) / 60.0, 2)
                                      from public.shift_breaks b where b.shift_id = s.id and b.ended_at is not null), 0),
    'lunch_minutes', s.lunch_minutes, 'gross_minutes', s.gross_minutes, 'net_minutes', s.net_minutes,
    'needs_review', s.needs_review, 'review_reason', s.review_reason, 'server_now', now())
  from public.shifts s
  join public.work_groups g on g.id = s.work_group_id
  join public.worksites w on w.id = s.worksite_id
  where s.id = p_shift_id;
$$;

-- Paying a $0 report counts as paid; keep the submission batch status in step with its reports.
create or replace function private.recompute_report_payment(p_report_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_paid numeric; v_due numeric; v_sub uuid;
begin
  select coalesce(sum(amount), 0) into v_paid from public.payments where report_id = p_report_id and voided_at is null;
  select coalesce(approved_amount, snapshot_estimated_amount), submission_id into v_due, v_sub from public.reports where id = p_report_id;
  update public.reports
     set amount_paid = v_paid,
         payment_status = case when v_due is not null and v_due <= 0 and status = 'approved' then 'paid'
                               when v_paid <= 0 then 'unpaid'
                               when v_due is not null and v_paid >= v_due then 'paid'
                               else 'partially_paid' end
   where id = p_report_id;
  if v_sub is not null then
    update public.hour_submissions h
       set status = case when not exists (select 1 from public.reports r where r.submission_id = h.id and r.payment_status <> 'paid')
                         then 'paid' else 'submitted' end,
           amount_paid = (select coalesce(sum(r.amount_paid), 0) from public.reports r where r.submission_id = h.id)
     where h.id = v_sub;
  end if;
end;
$$;

-- Shared clock-out: fixes the out time, works out lunch, saves. Caller holds the employee lock.
create or replace function private.finish_clock_out(p_shift_id uuid, p_lunch_minutes integer, p_request_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs     public.company_settings := private.settings();
  v_shift  public.shifts;
  v_out    timestamptz;
  v_gross  numeric;
  v_lunch  integer;
  v_review text;
begin
  select * into v_shift from public.shifts where id = p_shift_id for update;
  v_out := coalesce(v_shift.clock_out_pending_at, now());
  v_gross := extract(epoch from (v_out - v_shift.clock_in_at)) / 60.0;
  if v_gross <= 0 then
    raise exception 'Clock-out must be after clock-in' using errcode = '22023';
  end if;

  if exists (select 1 from public.shift_breaks where shift_id = p_shift_id) then
    -- lunch was punched: use the punched time (an open lunch ends at the clock-out time)
    update public.shift_breaks set ended_at = greatest(v_out, started_at) where shift_id = p_shift_id and ended_at is null;
    v_lunch := private.break_minutes(p_shift_id, v_out);
    if v_lunch >= v_gross then v_lunch := greatest(0, ceil(v_gross)::integer - 1); end if;
    if v_lunch > v_cs.max_lunch_minutes then
      v_review := 'Punched lunch longer than ' || v_cs.max_lunch_minutes || ' minutes';
    end if;
  else
    if p_lunch_minutes is null or p_lunch_minutes < 0 or p_lunch_minutes > v_cs.max_lunch_minutes then
      raise exception 'Lunch must be between 0 and % minutes.', v_cs.max_lunch_minutes using errcode = '22023';
    end if;
    if p_lunch_minutes > 0 and p_lunch_minutes >= v_gross then
      raise exception 'The lunch break cannot be as long as the whole shift (% minutes worked).', floor(v_gross) using errcode = '22023';
    end if;
    v_lunch := p_lunch_minutes;
  end if;

  update public.shifts
     set clock_out_at = v_out,
         clock_out_pending_at = null,
         lunch_minutes = v_lunch,
         clock_out_request_id = p_request_id,
         needs_review = needs_review or v_gross > v_cs.max_shift_hours * 60 or v_review is not null,
         review_reason = coalesce(case when v_gross > v_cs.max_shift_hours * 60
                                       then 'Shift longer than ' || v_cs.max_shift_hours || ' hours' end,
                                  v_review, review_reason)
   where id = p_shift_id;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Employee functions
-- ---------------------------------------------------------------------
create or replace function public.start_lunch(p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks;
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
  perform set_config('app.audit_action', 'start_lunch', true);
  insert into public.shift_breaks (shift_id, employee_id, start_request_id) values (v_shift.id, v_me, p_request_id);
  return private.shift_json(v_shift.id);
end;
$$;

create or replace function public.end_lunch(p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_b public.shift_breaks;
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
  perform set_config('app.audit_action', 'end_lunch', true);
  update public.shift_breaks set ended_at = now(), end_request_id = p_request_id
   where shift_id = v_shift.id and ended_at is null;
  if not found then raise exception 'You are not on lunch.' using errcode = 'P0001'; end if;
  return private.shift_json(v_shift.id);
end;
$$;

-- Step 1 of clocking out: the clock-out time is fixed now (timer stops).
create or replace function public.begin_clock_out()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001', hint = 'NOT_CLOCKED_IN'; end if;
  if v_shift.clock_out_pending_at is null then
    perform set_config('app.audit_action', 'begin_clock_out', true);
    update public.shifts set clock_out_pending_at = now() where id = v_shift.id;
  end if;
  return private.shift_json(v_shift.id);
end;
$$;

-- "Keep working": cancels step 1, the shift keeps running.
create or replace function public.cancel_clock_out()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_shift from public.shifts where employee_id = v_me and clock_out_at is null for update;
  if not found then raise exception 'You are not clocked in.' using errcode = 'P0001'; end if;
  if v_shift.clock_out_pending_at is not null then
    perform set_config('app.audit_action', 'cancel_clock_out', true);
    update public.shifts set clock_out_pending_at = null where id = v_shift.id;
  end if;
  return private.shift_json(v_shift.id);
end;
$$;

-- Step 2: confirm. p_lunch_minutes is only used when no lunch was punched.
create or replace function public.clock_out(p_request_id uuid, p_lunch_minutes integer)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts;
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
  perform set_config('app.audit_action', 'clock_out', true);
  perform private.finish_clock_out(v_shift.id, p_lunch_minutes, p_request_id);
  return private.shift_json(v_shift.id);
end;
$$;

-- Submit all completed, unsubmitted hours in one go. New hours start fresh afterwards.
create or replace function public.submit_hours(p_request_id uuid, p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me    uuid := private.current_employee_id();
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_g     record;
  v_r     jsonb;
  v_n     integer := 0;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));
  select * into v_sub from public.hour_submissions where request_id = p_request_id;
  if found then
    if v_sub.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return to_jsonb(v_sub) || jsonb_build_object('repeated_request', true);
  end if;
  if exists (select 1 from public.shifts where employee_id = v_me and clock_out_at is null) then
    raise exception 'Clock out before submitting your hours.' using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
  end if;
  if p_note is not null and length(p_note) > 2000 then
    raise exception 'Note is too long (2000 characters max).' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', 'submit_hours', true);
  insert into public.hour_submissions (employee_id, request_id, employee_note, currency_code)
  values (v_me, p_request_id, nullif(btrim(p_note), ''), v_cs.currency_code)
  returning * into v_sub;

  for v_g in
    select g.id from public.work_groups g
    where g.employee_id = v_me and g.status in ('open', 'returned')
      and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null)
    order by g.opened_at
  loop
    v_r := public.submit_report(v_g.id, gen_random_uuid(), p_note);
    perform set_config('app.audit_action', 'submit_hours', true);
    update public.reports set submission_id = v_sub.id where id = (v_r ->> 'report_id')::uuid;
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then
    raise exception 'There are no new hours to submit.' using errcode = 'P0001', hint = 'NOTHING_TO_SUBMIT';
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
    'settings', to_jsonb(v_cs) - 'default_hourly_rate' - 'backups_enabled' - 'backup_after_change_minutes' - 'backup_daily_hour' - 'id'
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

-- ---------------------------------------------------------------------
-- 6. Administrator functions
-- ---------------------------------------------------------------------
create or replace function public.admin_clock_out(p_shift_id uuid, p_lunch_minutes integer, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid;
  v_old   public.shifts;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select employee_id into v_emp from public.shifts where id = p_shift_id;
  if v_emp is null then raise exception 'Shift not found' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_emp::text, 0));
  select * into v_old from public.shifts where clock_out_request_id = p_request_id;
  if found then return private.shift_json(v_old.id) || jsonb_build_object('repeated_request', true); end if;
  select * into v_old from public.shifts where id = p_shift_id for update;
  if v_old.clock_out_at is not null then
    raise exception 'This shift is already clocked out.' using errcode = 'P0001';
  end if;
  perform set_config('app.audit_action', 'admin_clock_out', true);
  perform private.finish_clock_out(p_shift_id, p_lunch_minutes, p_request_id);
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (p_shift_id,
          coalesce((select max(revision_no) from public.shift_revisions where shift_id = p_shift_id), 0) + 1,
          'admin_clock_out',
          jsonb_build_object('clock_in_at', v_old.clock_in_at, 'clock_out_at', null, 'lunch_minutes', v_old.lunch_minutes,
                             'worksite_id', v_old.worksite_id, 'work_group_id', v_old.work_group_id),
          (select jsonb_build_object('clock_in_at', s.clock_in_at, 'clock_out_at', s.clock_out_at, 'lunch_minutes', s.lunch_minutes,
                                     'worksite_id', s.worksite_id, 'work_group_id', s.work_group_id, 'net_minutes', s.net_minutes)
           from public.shifts s where s.id = p_shift_id),
          coalesce(nullif(btrim(p_reason), ''), 'Clocked out by an administrator'),
          v_admin);
  return private.shift_json(p_shift_id);
end;
$$;

-- Mark a whole "Submit hours" batch as paid: approves its reports and records the payment.
create or replace function public.admin_mark_submission_paid(
  p_submission_id uuid, p_paid_on date, p_method text, p_reference text, p_note text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_rep   public.reports;
  v_due   numeric;
  v_paid  numeric := 0;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_sub from public.hour_submissions where id = p_submission_id for update;
  if not found then raise exception 'Submitted hours not found' using errcode = 'P0002'; end if;
  if v_sub.paid_request_id = p_request_id then
    return to_jsonb(v_sub) || jsonb_build_object('repeated_request', true);
  end if;
  if v_sub.status = 'paid' then raise exception 'These hours are already marked as paid.' using errcode = 'P0001'; end if;
  if p_paid_on is null or p_paid_on > (now() at time zone v_cs.time_zone)::date then
    raise exception 'Enter the actual payment date (not in the future)' using errcode = '22023';
  end if;

  for v_rep in select * from public.reports where submission_id = v_sub.id order by submitted_at for update loop
    if v_rep.status = 'returned' then
      raise exception 'Some of these hours were returned for review. They must be resubmitted before they can be paid.' using errcode = 'P0001';
    end if;
    if v_rep.status in ('submitted', 'under_review') then
      perform public.admin_review_report(v_rep.id, 'approve', p_note, null);
    end if;
    select * into v_rep from public.reports where id = v_rep.id;
    v_due := coalesce(v_rep.approved_amount, v_rep.snapshot_estimated_amount, 0) - v_rep.amount_paid;
    if v_due > 0 then
      perform public.admin_record_payment(v_rep.id, round(v_due, 2), p_paid_on, p_method, p_reference, p_note, gen_random_uuid());
      v_paid := v_paid + round(v_due, 2);
    else
      perform private.recompute_report_payment(v_rep.id);
    end if;
  end loop;

  perform set_config('app.audit_action', 'admin_mark_submission_paid', true);
  update public.hour_submissions
     set status = 'paid', paid_at = now(), paid_by = v_admin, paid_on = p_paid_on,
         payment_method = nullif(btrim(p_method), ''), payment_reference = nullif(btrim(p_reference), ''),
         amount_paid = (select coalesce(sum(r.amount_paid), 0) from public.reports r where r.submission_id = v_sub.id),
         paid_request_id = p_request_id
   where id = v_sub.id
  returning * into v_sub;
  return to_jsonb(v_sub) || jsonb_build_object('paid_now', v_paid);
end;
$$;

create or replace function public.admin_dashboard()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_cs public.company_settings := private.settings();
begin
  return jsonb_build_object(
    'server_now', now(),
    'active_employees', (select count(*) from public.employee_access where status = 'active'),
    'clocked_in', (select coalesce(jsonb_agg(jsonb_build_object(
                                     'shift_id', s.id, 'employee_id', e.id, 'name', coalesce(e.display_name, e.full_name),
                                     'since', s.clock_in_at, 'worksite', w.label, 'method', s.clock_in_method,
                                     'pending_since', s.clock_out_pending_at,
                                     'lunch_started_at', (select b.started_at from public.shift_breaks b where b.shift_id = s.id and b.ended_at is null),
                                     'break_count', (select count(*) from public.shift_breaks b where b.shift_id = s.id),
                                     'break_minutes_closed', coalesce((select round(sum(extract(epoch from (b.ended_at - b.started_at))) / 60.0, 2)
                                                                       from public.shift_breaks b where b.shift_id = s.id and b.ended_at is not null), 0))
                                   order by s.clock_in_at), '[]'::jsonb)
                   from public.shifts s join public.employees e on e.id = s.employee_id join public.worksites w on w.id = s.worksite_id
                   where s.clock_out_at is null),
    'submissions_waiting', (select count(*) from public.hour_submissions where status = 'submitted'),
    'submissions_waiting_amount', (select coalesce(sum(estimated_amount), 0) from public.hour_submissions where status = 'submitted'),
    'reports_pending', (select count(*) from public.reports where status in ('submitted', 'under_review')),
    'reports_flagged', (select count(*) from public.reports where flagged),
    'reports_changed', (select count(*) from public.reports where changed_after_submission),
    'corrections_open', (select count(*) from public.correction_requests where status = 'open'),
    'access_requests', (select count(*) from public.access_requests where status = 'pending'),
    'shifts_needing_review', (select count(*) from public.shifts where needs_review),
    'outstanding_amount', (select coalesce(sum(greatest(approved_amount - amount_paid, 0)), 0) from public.reports where status = 'approved'),
    'unpaid_reports', (select count(*) from public.reports where status = 'approved' and payment_status <> 'paid'),
    'hours_today', (select coalesce(sum(net_minutes), 0) from public.shifts
                    where clock_out_at is not null and (clock_in_at at time zone v_cs.time_zone)::date = (now() at time zone v_cs.time_zone)::date),
    'missing_rates', (select count(*) from public.employee_access a where a.status = 'active'
                      and not exists (select 1 from public.wage_rates w where w.employee_id = a.employee_id))
  );
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Backups: include the new tables; backups requested by the app
-- ---------------------------------------------------------------------
create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'shifts', 'shift_breaks', 'hour_submissions',
               'reports', 'report_snapshots', 'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log',
               'restore_runs', 'audit_log'];
$$;

create or replace function public.svc_backup_begin(p_trigger text, p_cron_token text default null, p_requested_by uuid default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cfg  private.backup_config;
  v_cs   public.company_settings := private.settings();
  v_last public.backup_runs;
  v_id   uuid;
  v_ver  bigint := private.data_version();
begin
  select * into v_cfg from private.backup_config where id;
  if p_trigger in ('auto_change', 'scheduled') then
    if p_cron_token is null or p_cron_token is distinct from v_cfg.cron_token then
      raise exception 'Invalid scheduler token' using errcode = '42501';
    end if;
    if not v_cs.backups_enabled then return jsonb_build_object('skip', 'Automatic backups are turned off'); end if;
  elsif p_trigger = 'app_change' then
    if p_requested_by is null then raise exception 'Requester required' using errcode = '22023'; end if;
    if not v_cs.backups_enabled then return jsonb_build_object('skip', 'Automatic backups are turned off'); end if;
  elsif p_trigger = 'manual' then
    if p_requested_by is null then raise exception 'Requester required' using errcode = '22023'; end if;
  else
    raise exception 'Invalid trigger' using errcode = '22023';
  end if;
  if v_cfg.drive_refresh_token is null then
    return jsonb_build_object('skip', 'Google Drive is not connected');
  end if;
  update public.backup_runs set status = 'failed', finished_at = now(), error = 'Timed out'
   where status = 'running' and started_at < now() - interval '15 minutes';
  select * into v_last from public.backup_runs where status = 'succeeded' order by finished_at desc limit 1;
  if p_trigger in ('auto_change', 'app_change') and v_last.id is not null and v_last.data_version >= v_ver then
    return jsonb_build_object('skip', 'No changes since the last backup');
  end if;
  if p_trigger = 'scheduled' and v_last.id is not null and v_last.finished_at > now() - interval '20 hours' then
    return jsonb_build_object('skip', 'A backup succeeded recently');
  end if;
  begin
    insert into public.backup_runs (trigger, status, requested_by, data_version, attempts)
    values (p_trigger, 'running', p_requested_by, v_ver, 0)
    returning id into v_id;
  exception when unique_violation then
    return jsonb_build_object('skip', 'Another backup is already running');
  end;
  return jsonb_build_object('run_id', v_id, 'data_version', v_ver);
end;
$$;

-- Restore: same as before, but also accepts backups made before update 3.
create or replace function private.restore_backup(p_text text, p_apply boolean, p_admin uuid, p_source text, p_file_name text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_doc     jsonb;
  v_data    jsonb;
  v_tbl     text;
  v_pk      text;
  v_cols    text;
  v_row     jsonb;
  v_exist   jsonb;
  v_summary jsonb := '{}'::jsonb;
  v_tsum    jsonb;
  v_pending jsonb;
  v_next    jsonb;
  v_pass    integer;
  v_added   integer;
  v_present integer;
  v_diff    integer;
  v_errors  jsonb;
  v_result  jsonb;
  v_seq     text;
  v_col     text;
  v_match   boolean;
  v_other   uuid;
  v_acc     public.employee_google_accounts;
  v_caller  uuid := private.current_employee_id();
begin
  begin
    v_doc := p_text::jsonb;
  exception when others then
    raise exception 'The file is not valid JSON (it may be damaged or incomplete).' using errcode = '22P02';
  end;
  if jsonb_typeof(v_doc) <> 'object' or v_doc ->> 'format' is distinct from 'employee-time-tracker-backup' then
    raise exception 'This is not an Employee Time Tracker backup file.' using errcode = '22023';
  end if;
  if (v_doc ->> 'format_version')::int is distinct from 1 then
    raise exception 'Unsupported backup format version: %', v_doc ->> 'format_version' using errcode = '22023';
  end if;
  v_data := v_doc -> 'data';
  if jsonb_typeof(v_data) <> 'object' then
    raise exception 'Backup has no data section.' using errcode = '22023';
  end if;
  if encode(sha256(convert_to(v_data::text, 'UTF8')), 'hex') is distinct from v_doc ->> 'checksum_sha256' then
    raise exception 'Checksum mismatch: the backup file is corrupted or was edited. Nothing was restored.' using errcode = '22023';
  end if;
  foreach v_tbl in array private.backup_tables() loop
    if jsonb_typeof(v_data -> v_tbl) is distinct from 'array' then
      if v_tbl in ('shift_breaks', 'hour_submissions') then
        v_data := v_data || jsonb_build_object(v_tbl, '[]'::jsonb);   -- older backups (before update 3)
      else
        raise exception 'Backup is missing the "%" table.', v_tbl using errcode = '22023';
      end if;
    end if;
  end loop;

  perform set_config('app.audit_action', 'restore_backup', true);
  begin  -- everything below is undone at the end when this is only a validation (dry run)
    foreach v_tbl in array private.backup_tables() loop
      select a.attname into v_pk
      from pg_catalog.pg_index i
      join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
      where i.indrelid = ('public.' || v_tbl)::regclass and i.indisprimary;
      select string_agg(format('%I', a.attname), ', ' order by a.attnum) into v_cols
      from pg_catalog.pg_attribute a
      where a.attrelid = ('public.' || v_tbl)::regclass and a.attnum > 0 and not a.attisdropped and a.attgenerated = '';

      v_added := 0; v_present := 0; v_diff := 0; v_errors := '[]'::jsonb; v_pending := '[]'::jsonb;
      -- counters (friendly employee numbers, history ids) move past both current and file values
      if v_tbl in ('employees', 'audit_log', 'export_log', 'shift_revisions') then
        v_col := case when v_tbl = 'employees' then 'employee_number' else 'id' end;
        v_seq := pg_catalog.pg_get_serial_sequence('public.' || v_tbl, v_col);
        execute format('select pg_catalog.setval(%L, greatest((select coalesce(max(%I), 0) from public.%I), '
                       '(select coalesce(max((x ->> %L)::bigint), 0) from jsonb_array_elements($1) x), 1))',
                       v_seq, v_col, v_tbl, v_col) using v_data -> v_tbl;
      end if;
      -- classify rows
      for v_row in select value from jsonb_array_elements(v_data -> v_tbl) loop
        if v_row -> v_pk is null then
          v_errors := v_errors || jsonb_build_array('row without ' || v_pk);
          continue;
        end if;

        -- history tables: matched by content, because their numeric ids are per-project counters
        v_match := null;
        if v_tbl = 'audit_log' then
          v_match := exists (select 1 from public.audit_log a
                             where a.occurred_at = (v_row ->> 'occurred_at')::timestamptz and a.action = v_row ->> 'action'
                               and a.target_table = v_row ->> 'target_table' and a.operation = v_row ->> 'operation'
                               and a.target_id is not distinct from v_row ->> 'target_id');
        elsif v_tbl = 'export_log' then
          v_match := exists (select 1 from public.export_log a
                             where a.exported_at = (v_row ->> 'exported_at')::timestamptz and a.export_type = v_row ->> 'export_type'
                               and a.exported_by is not distinct from (v_row ->> 'exported_by')::uuid);
        elsif v_tbl = 'shift_revisions' then
          v_match := exists (select 1 from public.shift_revisions a
                             where a.shift_id = (v_row ->> 'shift_id')::uuid and a.revision_no = (v_row ->> 'revision_no')::int);
        end if;
        if v_match is not null then
          if v_match then
            v_present := v_present + 1;
            continue;
          end if;
          execute format('select exists (select 1 from public.%I where id = $1)', v_tbl) into v_match using (v_row ->> 'id')::bigint;
          if v_match then
            v_row := jsonb_set(v_row, '{id}', to_jsonb(nextval(pg_catalog.pg_get_serial_sequence('public.' || v_tbl, 'id'))));
          end if;
          v_pending := v_pending || jsonb_build_array(v_row);
          continue;
        end if;

        execute format('select to_jsonb(t) from public.%I t where %I::text = $1', v_tbl, v_pk) into v_exist using v_row ->> v_pk;
        if v_exist is not null then
          v_present := v_present + 1;
          if exists (select 1 from jsonb_each(v_row) r where (v_exist -> r.key) is distinct from r.value) then
            v_diff := v_diff + 1;   -- current version kept
          end if;
        elsif v_tbl = 'company_settings' then
          v_present := v_present + 1;
        else
          if v_tbl = 'employees' then
            -- friendly number already used by someone else in this project
            select id into v_other from public.employees where employee_number = (v_row ->> 'employee_number')::int;
            if v_other is not null then
              if v_other = v_caller and private.is_placeholder(v_caller) then
                update public.employees
                   set employee_number = nextval(pg_catalog.pg_get_serial_sequence('public.employees', 'employee_number'))
                 where id = v_caller;
              else
                v_row := jsonb_set(v_row, '{employee_number}',
                                   to_jsonb(nextval(pg_catalog.pg_get_serial_sequence('public.employees', 'employee_number'))));
              end if;
            end if;
          end if;
          if v_tbl = 'employee_google_accounts' and v_row ->> 'revoked_at' is null then
            select * into v_acc from public.employee_google_accounts
            where google_email = v_row ->> 'google_email' and revoked_at is null;
            if found and v_acc.employee_id <> (v_row ->> 'employee_id')::uuid then
              -- Disaster recovery: the admin who set up this new project signs in with the SAME Google
              -- account as their restored record -> hand the login over to the restored record.
              if v_acc.employee_id = v_caller and private.is_placeholder(v_caller)
                 and (v_acc.google_subject is null or v_row ->> 'google_subject' is null
                      or v_acc.google_subject = v_row ->> 'google_subject') then
                update public.employee_google_accounts set revoked_at = now() where id = v_acc.id;
                update public.employee_access
                   set status = 'disabled', status_changed_at = now(),
                       status_reason = 'Setup placeholder replaced by the restored employee record'
                 where employee_id = v_caller;
                v_row := jsonb_set(v_row, '{auth_user_id}', to_jsonb(v_acc.auth_user_id));
                if v_row ->> 'google_subject' is null then
                  v_row := jsonb_set(v_row, '{google_subject}', to_jsonb(v_acc.google_subject));
                end if;
              else
                v_errors := v_errors || jsonb_build_array('Google account ' || (v_row ->> 'google_email')
                                                          || ' already belongs to a current employee; not restored');
                continue;
              end if;
            end if;
          end if;
          if v_tbl = 'employee_google_accounts' and v_row ->> 'auth_user_id' is not null
             and not exists (select 1 from auth.users u where u.id = (v_row ->> 'auth_user_id')::uuid) then
            v_row := jsonb_set(v_row, '{auth_user_id}', 'null'::jsonb);   -- person re-links on next Google sign-in
          end if;
          if v_tbl = 'access_requests'
             and not exists (select 1 from auth.users u where u.id = (v_row ->> 'auth_user_id')::uuid) then
            v_errors := v_errors || jsonb_build_array('access request skipped: login no longer exists');
            continue;
          end if;
          v_pending := v_pending || jsonb_build_array(v_row);
        end if;
      end loop;
      -- insert missing rows (a few passes so rows that depend on each other can land)
      for v_pass in 1..3 loop
        exit when jsonb_array_length(v_pending) = 0;
        v_next := '[]'::jsonb;
        for v_row in select value from jsonb_array_elements(v_pending) loop
          begin
            execute format('insert into public.%I (%s) overriding system value select %s from jsonb_populate_record(null::public.%I, $1)',
                           v_tbl, v_cols, v_cols, v_tbl) using v_row;
            v_added := v_added + 1;
          exception when others then
            v_next := v_next || jsonb_build_array(v_row || jsonb_build_object('__error', sqlerrm));
          end;
        end loop;
        v_pending := (select coalesce(jsonb_agg(value - '__error'), '[]'::jsonb) from jsonb_array_elements(v_next));
        if v_pass = 3 then
          v_errors := v_errors || (select coalesce(jsonb_agg(value ->> '__error'), '[]'::jsonb)
                                   from (select value from jsonb_array_elements(v_next) limit 5) x);
        end if;
      end loop;
      v_tsum := jsonb_build_object('in_file', jsonb_array_length(v_data -> v_tbl), 'already_present', v_present,
                                   'present_but_different_kept_current', v_diff, 'added', v_added,
                                   'not_restored', jsonb_array_length(v_data -> v_tbl) - v_present - v_added,
                                   'errors', v_errors);
      v_summary := v_summary || jsonb_build_object(v_tbl, v_tsum);
    end loop;

    -- keep identity counters ahead of restored ids
    for v_tbl, v_col in
      select c.relname, a.attname from pg_catalog.pg_attribute a
      join pg_catalog.pg_class c on c.oid = a.attrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public' and a.attidentity <> '' and c.relname = any (private.backup_tables())
    loop
      v_seq := pg_catalog.pg_get_serial_sequence('public.' || v_tbl, v_col);
      execute format('select pg_catalog.setval(%L, greatest((select coalesce(max(%I), 0) from public.%I), 1))', v_seq, v_col, v_tbl);
    end loop;

    v_result := jsonb_build_object('mode', case when p_apply then 'restored' else 'validation_only' end,
                                   'backup_created_at', v_doc ->> 'created_at',
                                   'backup_data_version', v_doc ->> 'data_version',
                                   'checksum_ok', true, 'tables', v_summary);
    if not p_apply then
      raise exception using errcode = 'P0901', message = 'dry run';
    end if;
    insert into public.restore_runs (restored_by, source, file_name, checksum, summary)
    values (p_admin, p_source, left(p_file_name, 200), v_doc ->> 'checksum_sha256', v_result);
  exception when sqlstate 'P0901' then
    null;   -- validation only: all changes rolled back, summary kept
  end;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Function permissions (new functions only; replaced ones keep theirs)
-- ---------------------------------------------------------------------
revoke all on function
  private.break_minutes(uuid, timestamptz), private.finish_clock_out(uuid, integer, uuid),
  public.start_lunch(uuid), public.end_lunch(uuid), public.begin_clock_out(), public.cancel_clock_out(),
  public.submit_hours(uuid, text), public.admin_clock_out(uuid, integer, text, uuid),
  public.admin_mark_submission_paid(uuid, date, text, text, text, uuid)
  from public, anon, authenticated;
grant execute on function
  public.start_lunch(uuid), public.end_lunch(uuid), public.begin_clock_out(), public.cancel_clock_out(),
  public.submit_hours(uuid, text), public.admin_clock_out(uuid, integer, text, uuid),
  public.admin_mark_submission_paid(uuid, date, text, text, text, uuid)
  to authenticated;

commit;
