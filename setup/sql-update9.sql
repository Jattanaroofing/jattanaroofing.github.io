-- =====================================================================
--  SHIFTORA — DATABASE STEP I
--  Run AFTER steps A to H. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS": this
--   script turns Row Level Security on itself.)
--
--  Adds:
--    * administrators can delete a site (Manage sites). A site that has
--      hours is only deleted together with its hours, after a clear warning;
--      copies are kept in the "Deleted items" record and a restore never
--      brings a deleted site back;
--    * automatic "Submit hours": the administrator picks the day (every week
--      or once a month); on that day each employee's finished hours are
--      submitted for them and marked "Auto-submitted";
--    * notifications for administrators (clock-in, clock-out, requests,
--      submitted hours, notes, location differences);
--    * clock-out needs the phone's location (can be turned off in Admin
--      settings). If the clock-out place is far from the clock-in place the
--      shift is flagged and the administrator is notified;
--    * a choice of clock designs for every employee;
--    * phone push alerts for administrators (with the push-alerts function).
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. New settings, columns and tables
-- ---------------------------------------------------------------------
alter table public.company_settings
  add column auto_submit_enabled      boolean  not null default false,
  add column auto_submit_mode         text     not null default 'weekly' check (auto_submit_mode in ('weekly', 'monthly')),
  add column auto_submit_weekday      smallint not null default 5 check (auto_submit_weekday between 0 and 6),
  add column auto_submit_monthday     smallint not null default 1 check (auto_submit_monthday between 1 and 28),
  add column auto_submit_hour         smallint not null default 20 check (auto_submit_hour between 0 and 23),
  add column auto_submit_last_run     date,
  add column require_clock_out_location boolean not null default true,
  add column location_mismatch_meters integer  not null default 150 check (location_mismatch_meters between 20 and 5000);

alter table public.hour_submissions add column is_auto boolean not null default false;

alter table public.employee_preferences
  add column clock_design text not null default 'classic'
    check (clock_design in ('classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit'));

alter table public.shifts
  add column clock_out_latitude   numeric(9,6) check (clock_out_latitude between -90 and 90),
  add column clock_out_longitude  numeric(9,6) check (clock_out_longitude between -180 and 180),
  add column clock_out_accuracy_m numeric(9,1) check (clock_out_accuracy_m >= 0),
  add column clock_out_street     text check (clock_out_street is null or length(clock_out_street) <= 120),
  add column clock_out_distance_m numeric(10,1),
  add column location_mismatch    boolean;     -- null = not compared (no clock-in position to compare with)

-- Notifications for administrators (short-lived; not part of the backup)
create table public.notifications (
  id          uuid primary key default gen_random_uuid(),
  created_at  timestamptz not null default now(),
  kind        text not null check (kind in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note')),
  employee_id uuid,
  title       text not null,
  body        text,
  link        text,
  data        jsonb not null default '{}'::jsonb,
  read_by     uuid[] not null default '{}'
);
create index notifications_time_idx on public.notifications (created_at desc);
alter table public.notifications enable row level security;
grant select on public.notifications to authenticated;
create policy notifications_read on public.notifications for select to authenticated using ((select private.is_admin()));

-- live delivery to the open app (skipped quietly where Realtime isn't available)
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.notifications;
  end if;
exception when others then
  raise notice 'Realtime not set up for notifications (%). The app checks for news every 20 seconds instead.', sqlerrm;
end $$;

-- the list of shifts shows where the clock-out happened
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
       s.location_mismatch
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


-- the list of submitted hours shows which ones were submitted automatically
create or replace view public.submission_details with (security_invoker = true) as
select h.id, h.employee_id, h.submitted_at, h.request_id, h.employee_note, h.period_start, h.period_end, h.shift_count, h.net_minutes,
       h.estimated_amount, h.currency_code, h.status, h.paid_at, h.paid_by, h.paid_on, h.payment_method, h.payment_reference,
       h.amount_paid, h.paid_request_id,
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
       x.changed_after_submission,
       h.is_auto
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

-- ---------------------------------------------------------------------
-- 2. Clock-out with location
-- ---------------------------------------------------------------------
create or replace function private.distance_m(p_lat1 numeric, p_lon1 numeric, p_lat2 numeric, p_lon2 numeric)
returns numeric
language sql immutable set search_path = ''
as $$
  select round((2 * 6371000 * asin(sqrt(least(1,
           power(sin(radians((p_lat2 - p_lat1)::float8) / 2), 2)
           + cos(radians(p_lat1::float8)) * cos(radians(p_lat2::float8)) * power(sin(radians((p_lon2 - p_lon1)::float8) / 2), 2)))))::numeric, 1);
$$;

drop function private.finish_clock_out(uuid, integer, uuid);
create or replace function private.finish_clock_out(p_shift_id uuid, p_lunch_minutes integer, p_request_id uuid, p_location jsonb default null)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs     public.company_settings := private.settings();
  v_shift  public.shifts;
  v_site   public.worksites;
  v_out    timestamptz;
  v_gross  numeric;
  v_lunch  integer;
  v_review text;
  v_lat numeric; v_lon numeric; v_acc numeric; v_street text;
  v_rlat numeric; v_rlon numeric;
  v_dist numeric; v_mismatch boolean;
begin
  select * into v_shift from public.shifts where id = p_shift_id for update;
  select * into v_site from public.worksites where id = v_shift.worksite_id;
  v_out := coalesce(v_shift.clock_out_pending_at, now());
  v_gross := extract(epoch from (v_out - v_shift.clock_in_at)) / 60.0;
  if v_gross <= 0 then
    raise exception 'Clock-out must be after clock-in' using errcode = '22023';
  end if;

  if p_location is not null then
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
    v_street := left(nullif(btrim(regexp_replace(coalesce(p_location ->> 'street', ''), '\s+', ' ', 'g')), ''), 120);
    -- compare with where the shift started (the phone's clock-in position, else the site's saved position)
    v_rlat := coalesce(v_shift.clock_in_latitude, case when v_shift.clock_in_method = 'device' then v_site.latitude end);
    v_rlon := coalesce(v_shift.clock_in_longitude, case when v_shift.clock_in_method = 'device' then v_site.longitude end);
    if v_rlat is not null and v_rlon is not null then
      v_dist := private.distance_m(v_rlat, v_rlon, v_lat, v_lon);
      v_mismatch := v_dist > v_cs.location_mismatch_meters;
    end if;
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
         clock_out_latitude = round(v_lat, 6),
         clock_out_longitude = round(v_lon, 6),
         clock_out_accuracy_m = v_acc,
         clock_out_street = v_street,
         clock_out_distance_m = v_dist,
         location_mismatch = v_mismatch,
         needs_review = needs_review or v_gross > v_cs.max_shift_hours * 60 or v_review is not null or coalesce(v_mismatch, false),
         review_reason = coalesce(case when v_gross > v_cs.max_shift_hours * 60
                                       then 'Shift longer than ' || v_cs.max_shift_hours || ' hours' end,
                                  v_review,
                                  case when coalesce(v_mismatch, false)
                                       then 'Clocked out about ' || round(v_dist)::text || ' m from where the shift started' end,
                                  review_reason)
   where id = p_shift_id;
end;
$$;

drop function public.clock_out(uuid, integer);
create or replace function public.clock_out(p_request_id uuid, p_lunch_minutes integer, p_location jsonb default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id(); v_shift public.shifts; v_cs public.company_settings := private.settings();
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
    raise exception 'Your location is needed to clock out. Allow location access and try again.' using errcode = '22023', hint = 'LOCATION_REQUIRED';
  end if;
  perform set_config('app.audit_action', 'clock_out', true);
  perform private.finish_clock_out(v_shift.id, p_lunch_minutes, p_request_id, p_location);
  return private.shift_json(v_shift.id);
end;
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
    'needs_review', s.needs_review, 'review_reason', s.review_reason,
    'location_mismatch', s.location_mismatch, 'clock_out_distance_m', s.clock_out_distance_m, 'clock_out_street', s.clock_out_street,
    'server_now', now())
  from public.shifts s
  join public.work_groups g on g.id = s.work_group_id
  join public.worksites w on w.id = s.worksite_id
  where s.id = p_shift_id;
$$;

-- ---------------------------------------------------------------------
-- 3. Notifications for administrators
-- ---------------------------------------------------------------------
create or replace function private.add_notification(p_kind text, p_employee uuid, p_title text, p_body text, p_link text, p_data jsonb default '{}'::jsonb)
returns void
language sql volatile security definer set search_path = ''
as $$
  insert into public.notifications (kind, employee_id, title, body, link, data)
  values (p_kind, p_employee, left(p_title, 200), left(p_body, 500), p_link, coalesce(p_data, '{}'::jsonb));
$$;

create or replace function private.person_name(p_employee uuid)
returns text
language sql stable security definer set search_path = ''
as $$ select coalesce(e.display_name, e.full_name) from public.employees e where e.id = p_employee; $$;

create or replace function private.tg_notify_shift()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_name text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_site text := (select label from public.worksites where id = new.worksite_id);
  v_mins numeric;
begin
  if tg_op = 'INSERT' then
    if new.clock_out_at is null then
      perform private.add_notification('clock_in', new.employee_id, v_name || ' clocked in',
        v_site || case when new.clock_in_method = 'manual' then ' (site chosen by hand, not confirmed by location)' else '' end,
        'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_in_at));
    end if;
  elsif old.clock_out_at is null and new.clock_out_at is not null then
    v_mins := new.net_minutes;
    perform private.add_notification('clock_out', new.employee_id,
      case when current_setting('app.audit_action', true) = 'admin_clock_out' then v_name || ' was clocked out by an administrator'
           else v_name || ' clocked out' end,
      v_site || ' · worked ' || floor(v_mins / 60)::int || 'h ' || lpad((round(v_mins)::int % 60)::text, 2, '0') || 'm',
      'admin/hours', jsonb_build_object('shift_id', new.id, 'at', new.clock_out_at));
    if coalesce(new.location_mismatch, false) then
      perform private.add_notification('location', new.employee_id, v_name || ' clocked out far from where they clocked in',
        'About ' || round(new.clock_out_distance_m)::int || ' m apart. Site: ' || v_site || '.',
        'admin/hours', jsonb_build_object('shift_id', new.id, 'distance_m', new.clock_out_distance_m));
    end if;
  end if;
  return null;
end;
$$;
create trigger shifts_notify after insert or update on public.shifts for each row execute function private.tg_notify_shift();

create or replace function private.tg_notify_correction()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.add_notification('request', new.employee_id, coalesce(private.person_name(new.employee_id), 'An employee') || ' sent a correction request',
    left(new.message, 200), 'admin/hours', jsonb_build_object('correction_id', new.id));
  return null;
end;
$$;
create trigger corrections_notify after insert on public.correction_requests for each row execute function private.tg_notify_correction();

create or replace function private.tg_notify_access_request()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.add_notification('request', null, coalesce(new.display_name, new.google_email) || ' asked for access',
    new.google_email, 'admin/employees', jsonb_build_object('access_request_id', new.id));
  return null;
end;
$$;
create trigger access_requests_notify after insert on public.access_requests for each row execute function private.tg_notify_access_request();

create or replace function private.tg_notify_submission()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare v_name text := coalesce(private.person_name(new.employee_id), 'An employee');
begin
  if old.shift_count = 0 and new.shift_count > 0 then
    perform private.add_notification(case when new.is_auto then 'auto_submitted' else 'submitted' end, new.employee_id,
      case when new.is_auto then 'Hours auto-submitted for ' || v_name else v_name || ' submitted their hours' end,
      floor(new.net_minutes / 60)::int || 'h ' || lpad((round(new.net_minutes)::int % 60)::text, 2, '0') || 'm · ' || new.shift_count || ' shifts',
      'admin/summary', jsonb_build_object('submission_id', new.id, 'auto', new.is_auto));
  end if;
  return null;
end;
$$;
create trigger hour_submissions_notify after update on public.hour_submissions for each row execute function private.tg_notify_submission();

create or replace function private.tg_notify_note()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.add_notification('note', new.employee_id, coalesce(private.person_name(new.employee_id), 'An employee') || ' added a note',
    new.title, 'admin/notes', jsonb_build_object('note_id', new.id));
  return null;
end;
$$;
create trigger notes_notify after insert on public.notes for each row execute function private.tg_notify_note();

create or replace function public.admin_notifications(p_limit integer default 60)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return jsonb_build_object(
    'server_now', now(),
    'unread', (select count(*) from public.notifications n where not (v_admin = any (n.read_by))),
    'items', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc)
                       from (select n.id, n.created_at, n.kind, n.employee_id, n.title, n.body, n.link, n.data,
                                    (v_admin = any (n.read_by)) as is_read
                             from public.notifications n order by n.created_at desc
                             limit least(greatest(coalesce(p_limit, 60), 1), 200)) x), '[]'::jsonb));
end;
$$;

create or replace function public.admin_mark_notifications_read(p_ids uuid[] default null)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_n integer;
begin
  update public.notifications set read_by = array_append(read_by, v_admin)
   where not (v_admin = any (read_by)) and (p_ids is null or id = any (p_ids));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

create or replace function public.admin_clear_notifications(p_older_than_days integer default 0)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_n integer;
begin
  perform private.require_admin();
  delete from public.notifications
   where created_at <= case when coalesce(p_older_than_days, 0) <= 0 then now() else now() - make_interval(days => p_older_than_days) end;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Automatic "Submit hours"
-- ---------------------------------------------------------------------
-- The body of submit_report, for a given employee (used by the employee's own button and by the automatic run).
create or replace function private.submit_report_for(p_me uuid, p_work_group_id uuid, p_request_id uuid, p_note text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs      public.company_settings := private.settings();
  v_group   public.work_groups;
  v_report  public.reports;
  v_snap    jsonb;
  v_version integer;
begin
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_me::text, 0));

  select * into v_report from public.reports where submit_request_id = p_request_id;
  if found then
    if v_report.employee_id <> p_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return jsonb_build_object('report_id', v_report.id, 'status', v_report.status, 'repeated_request', true);
  end if;

  select * into v_group from public.work_groups where id = p_work_group_id for update;
  if not found or v_group.employee_id <> p_me then
    raise exception 'Work group not found' using errcode = 'P0002';
  end if;
  if v_group.status not in ('open', 'returned') then
    raise exception 'This work group has already been submitted.' using errcode = 'P0001', hint = 'ALREADY_SUBMITTED';
  end if;
  if exists (select 1 from public.shifts where work_group_id = v_group.id and clock_out_at is null) then
    raise exception 'Clock out before submitting this work group.' using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
  end if;
  if not exists (select 1 from public.shifts where work_group_id = v_group.id and clock_out_at is not null) then
    raise exception 'There are no completed shifts to submit.' using errcode = 'P0001';
  end if;
  if p_note is not null and length(p_note) > 2000 then
    raise exception 'Note is too long (2000 characters max).' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', coalesce(nullif(current_setting('app.audit_action', true), ''), 'submit_report'), true);
  v_snap := private.build_report_snapshot(v_group.id, p_note);

  select * into v_report from public.reports where work_group_id = v_group.id for update;
  if found then   -- resubmission after "Returned for review"
    update public.reports
       set status = 'submitted', submitted_at = now(), submitted_by = p_me, submit_request_id = p_request_id,
           submission_count = submission_count + 1, employee_note = nullif(btrim(p_note), ''),
           period_start = (v_snap #>> '{period,start}')::date, period_end = (v_snap #>> '{period,end}')::date,
           snapshot_net_minutes = (v_snap #>> '{totals,net_minutes}')::numeric,
           snapshot_estimated_amount = (v_snap #>> '{totals,estimated_amount}')::numeric,
           changed_after_submission = false
     where id = v_report.id
    returning * into v_report;
  else
    insert into public.reports (employee_id, work_group_id, status, submitted_by, submit_request_id, employee_note,
                                period_start, period_end, snapshot_net_minutes, snapshot_estimated_amount, currency_code)
    values (p_me, v_group.id, 'submitted', p_me, p_request_id, nullif(btrim(p_note), ''),
            (v_snap #>> '{period,start}')::date, (v_snap #>> '{period,end}')::date,
            (v_snap #>> '{totals,net_minutes}')::numeric, (v_snap #>> '{totals,estimated_amount}')::numeric, v_cs.currency_code)
    returning * into v_report;
  end if;
  v_version := v_report.submission_count;
  v_snap := v_snap || jsonb_build_object('report_id', v_report.id, 'version', v_version, 'submitted_at', v_report.submitted_at);
  insert into public.report_snapshots (report_id, version, snapshot, sha256, created_by)
  values (v_report.id, v_version, v_snap, encode(sha256(convert_to(v_snap::text, 'UTF8')), 'hex'), p_me);

  update public.work_groups set status = 'submitted', closed_at = now() where id = v_group.id;

  return jsonb_build_object('report_id', v_report.id, 'status', v_report.status, 'version', v_version,
                            'net_minutes', v_report.snapshot_net_minutes, 'estimated_amount', v_report.snapshot_estimated_amount);
end;
$$;

create or replace function public.submit_report(p_work_group_id uuid, p_request_id uuid, p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'submit_report', true);
  return private.submit_report_for(v_me, p_work_group_id, p_request_id, p_note);
end;
$$;

create or replace function private.submit_hours_for(p_me uuid, p_request_id uuid, p_note text, p_auto boolean)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_g     record;
  v_r     jsonb;
  v_n     integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_me::text, 0));
  select * into v_sub from public.hour_submissions where request_id = p_request_id;
  if found then
    if v_sub.employee_id <> p_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return to_jsonb(v_sub) || jsonb_build_object('repeated_request', true);
  end if;
  if exists (select 1 from public.shifts where employee_id = p_me and clock_out_at is null) then
    raise exception 'Clock out before submitting your hours.' using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
  end if;
  if p_note is not null and length(p_note) > 2000 then
    raise exception 'Note is too long (2000 characters max).' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', case when p_auto then 'auto_submit_hours' else 'submit_hours' end, true);
  insert into public.hour_submissions (employee_id, request_id, employee_note, currency_code, is_auto)
  values (p_me, p_request_id, nullif(btrim(p_note), ''), v_cs.currency_code, coalesce(p_auto, false))
  returning * into v_sub;

  for v_g in
    select g.id from public.work_groups g
    where g.employee_id = p_me and g.status in ('open', 'returned')
      and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null)
    order by g.opened_at
  loop
    v_r := private.submit_report_for(p_me, v_g.id, gen_random_uuid(), p_note);
    perform set_config('app.audit_action', case when p_auto then 'auto_submit_hours' else 'submit_hours' end, true);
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

create or replace function public.submit_hours(p_request_id uuid, p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  return private.submit_hours_for(v_me, p_request_id, p_note, false);
end;
$$;

-- The most recent scheduled day (today or earlier).
create or replace function private.auto_submit_day(p_cs public.company_settings, p_today date)
returns date
language plpgsql immutable set search_path = ''
as $$
declare v_s date;
begin
  if p_cs.auto_submit_mode = 'weekly' then
    return p_today - ((extract(dow from p_today)::integer - p_cs.auto_submit_weekday + 7) % 7);
  end if;
  v_s := make_date(extract(year from p_today)::integer, extract(month from p_today)::integer, p_cs.auto_submit_monthday);
  if v_s > p_today then v_s := (v_s - interval '1 month')::date; end if;
  return v_s;
end;
$$;

-- The scheduled run. p_now is only for testing; the schedule calls it with no arguments.
create or replace function private.run_auto_submit(p_now timestamptz default now())
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs      public.company_settings := private.settings();
  v_today   date;
  v_hour    integer;
  v_s       date;           -- the most recent scheduled day (today or earlier)
  v_emp     record;
  v_done    integer := 0;
  v_skipped integer := 0;
  v_failed  integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('timeclock:auto_submit', 0));
  delete from public.notifications where created_at < p_now - interval '90 days';
  if not v_cs.auto_submit_enabled then return jsonb_build_object('ran', false, 'reason', 'off'); end if;

  v_today := (p_now at time zone v_cs.time_zone)::date;
  v_hour  := extract(hour from (p_now at time zone v_cs.time_zone))::integer;
  v_s := private.auto_submit_day(v_cs, v_today);
  if v_cs.auto_submit_last_run is not null and v_cs.auto_submit_last_run >= v_s then
    return jsonb_build_object('ran', false, 'reason', 'already done', 'day', v_s);
  end if;
  if v_today = v_s and v_hour < v_cs.auto_submit_hour then
    return jsonb_build_object('ran', false, 'reason', 'not yet', 'day', v_s);
  end if;

  for v_emp in select a.employee_id from public.employee_access a where a.status = 'active' order by a.employee_id loop
    if not exists (select 1 from public.work_groups g
                   where g.employee_id = v_emp.employee_id and g.status in ('open', 'returned')
                     and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null)) then
      continue;   -- nothing to submit
    end if;
    if exists (select 1 from public.shifts where employee_id = v_emp.employee_id and clock_out_at is null) then
      v_skipped := v_skipped + 1;   -- still on the clock: tried again later
      continue;
    end if;
    begin
      perform private.submit_hours_for(v_emp.employee_id, gen_random_uuid(), 'Submitted automatically', true);
      v_done := v_done + 1;
    exception when others then
      v_failed := v_failed + 1;
    end;
  end loop;

  if v_today > v_s or v_skipped = 0 then
    update public.company_settings set auto_submit_last_run = v_s where id;
  end if;
  return jsonb_build_object('ran', true, 'day', v_s, 'submitted', v_done, 'still_working', v_skipped, 'failed', v_failed);
end;
$$;

-- Called by the app whenever someone opens it (so it still happens if the schedule below isn't running).
create or replace function public.run_auto_submit_if_due()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if private.current_employee_id() is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if not (select auto_submit_enabled from public.company_settings where id) then
    return jsonb_build_object('ran', false, 'reason', 'off');
  end if;
  return private.run_auto_submit(now());
end;
$$;

-- Hourly schedule (needs Supabase's pg_cron; skipped quietly if it isn't available).
do $$
begin
  create extension if not exists pg_cron with schema pg_catalog;
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-auto-submit';
  perform cron.schedule('shiftora-auto-submit', '7 * * * *', 'select private.run_auto_submit();');
exception when others then
  raise notice 'Hourly schedule not set up (%). Hours are still submitted when anyone opens the app.', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 5. Settings: the new options administrators may change
-- ---------------------------------------------------------------------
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
    'require_clock_out_location', 'location_mismatch_meters'];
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
  -- changing the day starts a fresh cycle: a day that has already passed is not made up for
  if p ?| array['auto_submit_enabled', 'auto_submit_mode', 'auto_submit_weekday', 'auto_submit_monthday'] then
    update public.company_settings c
       set auto_submit_last_run = case
             when private.auto_submit_day(c, (now() at time zone c.time_zone)::date) < (now() at time zone c.time_zone)::date
             then private.auto_submit_day(c, (now() at time zone c.time_zone)::date)
             else private.auto_submit_day(c, (now() at time zone c.time_zone)::date) - 1 end
     where id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Clock design (each person's own choice)
-- ---------------------------------------------------------------------
create or replace function public.set_my_clock_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit') then
    raise exception 'Unknown clock design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_clock_design', true);
  insert into public.employee_preferences (employee_id, clock_design) values (v_me, p_design)
  on conflict (employee_id) do update set clock_design = excluded.clock_design;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Administrator deletes a site
-- ---------------------------------------------------------------------
create or replace function public.admin_worksite_usage(p_worksite_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'shifts',    (select count(*) from public.shifts where worksite_id = p_worksite_id),
    'active',    (select count(*) from public.shifts where worksite_id = p_worksite_id and clock_out_at is null),
    'employees', (select count(distinct employee_id) from public.shifts where worksite_id = p_worksite_id),
    'minutes',   (select coalesce(sum(net_minutes), 0) from public.shifts where worksite_id = p_worksite_id and clock_out_at is not null),
    'reports',   (select count(*) from public.reports r join public.work_groups g on g.id = r.work_group_id where g.worksite_id = p_worksite_id),
    'paid_reports', (select count(*) from public.reports r join public.work_groups g on g.id = r.work_group_id
                      where g.worksite_id = p_worksite_id and r.payment_status <> 'unpaid'));
end;
$$;

-- A site without hours is simply removed. A site with hours is removed only when p_delete_hours is true,
-- which also deletes its shifts, reports and payments (copies are kept in "Deleted items").
create or replace function public.admin_delete_worksite(p_worksite_id uuid, p_delete_hours boolean, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_site    public.worksites;
  v_prev    jsonb;
  v_n       integer;
  v_rid     uuid;
  v_sid     uuid;
  v_out     jsonb;
  v_subs    uuid[] := '{}';
  v_sub     uuid;
  v_shifts  integer := 0;
  v_reports integer := 0;
  v_pay     integer := 0;
  v_reason  text := coalesce(nullif(btrim(p_reason), ''), 'Deleted with its site');
begin
  perform private.require_admin();
  select * into v_site from public.worksites where id = p_worksite_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Site not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  if found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    if exists (select 1 from public.shifts where worksite_id = p_worksite_id and clock_out_at is null) then
      raise exception 'Someone is clocked in at this site right now. Clock them out first.' using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
    end if;
    select count(*) into v_n from public.shifts where worksite_id = p_worksite_id;
    if v_n > 0 and not coalesce(p_delete_hours, false) then
      raise exception 'This site has % recorded shifts. Turn the site off to keep them, or delete the site together with its hours.', v_n
        using errcode = 'P0001', hint = 'HAS_HOURS';
    end if;
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_worksite', p_worksite_id::text, null, 'Site ' || coalesce(v_site.label, ''), p_reason);
  if v_prev is not null then return v_prev; end if;

  -- reports (with their shifts and payments) first, then any hours not yet submitted
  for v_rid in select r.id from public.reports r join public.work_groups g on g.id = r.work_group_id
                where g.worksite_id = p_worksite_id order by r.submitted_at loop
    v_out := private.delete_report(p_request_id, v_rid, true, v_reason);
    v_reports := v_reports + 1;
    v_shifts  := v_shifts + coalesce((v_out ->> 'shifts_deleted')::integer, 0);
    v_pay     := v_pay + coalesce((v_out ->> 'payments')::integer, 0);
    if v_out ->> 'submission_id' is not null then v_subs := v_subs || (v_out ->> 'submission_id')::uuid; end if;
  end loop;
  for v_sid in select id from public.shifts where worksite_id = p_worksite_id order by clock_in_at loop
    perform public.admin_delete_shift(v_sid, v_reason, gen_random_uuid());
    v_shifts := v_shifts + 1;
  end loop;

  perform set_config('timeclock.admin_delete', 'on', true);
  perform set_config('app.audit_action', 'admin_delete_worksite', true);
  update public.notes set work_group_id = null
   where work_group_id in (select id from public.work_groups where worksite_id = p_worksite_id);
  update public.correction_requests set work_group_id = null
   where work_group_id in (select id from public.work_groups where worksite_id = p_worksite_id);
  perform private.purge(p_request_id, 'work_groups', format('t.worksite_id = %L', p_worksite_id));
  perform private.purge(p_request_id, 'worksites', format('t.id = %L', p_worksite_id));
  for v_sub in select distinct unnest(v_subs) loop
    perform private.sync_submission(p_request_id, v_sub);
  end loop;
  return private.end_delete(p_request_id, jsonb_build_object('sites', 1, 'shifts_deleted', v_shifts, 'reports', v_reports, 'payments', v_pay));
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.distance_m(numeric, numeric, numeric, numeric) from public, anon, authenticated;
revoke all on function private.finish_clock_out(uuid, integer, uuid, jsonb) from public, anon, authenticated;
revoke all on function private.add_notification(text, uuid, text, text, text, jsonb) from public, anon, authenticated;
revoke all on function private.person_name(uuid) from public, anon, authenticated;
revoke all on function private.tg_notify_shift() from public, anon, authenticated;
revoke all on function private.tg_notify_correction() from public, anon, authenticated;
revoke all on function private.tg_notify_access_request() from public, anon, authenticated;
revoke all on function private.tg_notify_submission() from public, anon, authenticated;
revoke all on function private.tg_notify_note() from public, anon, authenticated;
revoke all on function private.submit_report_for(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function private.submit_hours_for(uuid, uuid, text, boolean) from public, anon, authenticated;
revoke all on function private.run_auto_submit(timestamptz) from public, anon, authenticated;
revoke all on function private.auto_submit_day(public.company_settings, date) from public, anon, authenticated;
revoke all on function private.shift_json(uuid) from public, anon, authenticated;

revoke all on function public.clock_out(uuid, integer, jsonb) from public, anon, authenticated;
revoke all on function public.submit_report(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.submit_hours(uuid, text) from public, anon, authenticated;
revoke all on function public.run_auto_submit_if_due() from public, anon, authenticated;
revoke all on function public.admin_update_settings(jsonb) from public, anon, authenticated;
revoke all on function public.set_my_clock_design(text) from public, anon, authenticated;
revoke all on function public.admin_notifications(integer) from public, anon, authenticated;
revoke all on function public.admin_mark_notifications_read(uuid[]) from public, anon, authenticated;
revoke all on function public.admin_clear_notifications(integer) from public, anon, authenticated;
revoke all on function public.admin_worksite_usage(uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_worksite(uuid, boolean, text, uuid) from public, anon, authenticated;

grant execute on function public.clock_out(uuid, integer, jsonb) to authenticated;
grant execute on function public.submit_report(uuid, uuid, text) to authenticated;
grant execute on function public.submit_hours(uuid, text) to authenticated;
grant execute on function public.run_auto_submit_if_due() to authenticated;
grant execute on function public.admin_update_settings(jsonb) to authenticated;
grant execute on function public.set_my_clock_design(text) to authenticated;
grant execute on function public.admin_notifications(integer) to authenticated;
grant execute on function public.admin_mark_notifications_read(uuid[]) to authenticated;
grant execute on function public.admin_clear_notifications(integer) to authenticated;
grant execute on function public.admin_worksite_usage(uuid) to authenticated;
grant execute on function public.admin_delete_worksite(uuid, boolean, text, uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 9. Phone push alerts for administrators
--    The push-alerts Edge Function makes its own key pair the first time an
--    administrator turns alerts on; the private half stays in this private
--    table (never sent to a browser, never in backups). Each new alert row
--    pokes the function (pg_net), which sends it to every administrator phone
--    that turned alerts on.
-- ---------------------------------------------------------------------
do $$
begin
  create extension if not exists pg_net;
exception when others then
  raise notice 'pg_net is not available (%). Phone push alerts need it: Database -> Extensions -> pg_net.', sqlerrm;
end $$;

create table private.push_config (
  id             boolean primary key default true check (id),
  vapid_public   text,
  vapid_private  jsonb,
  function_url   text,
  function_apikey text,
  updated_at     timestamptz not null default now()
);
insert into private.push_config (id) values (true);

alter table public.notifications add column pushed_at timestamptz;
-- alerts made before this step were never meant to be pushed
update public.notifications set pushed_at = created_at;

create table public.push_subscriptions (
  id              uuid primary key default gen_random_uuid(),
  employee_id     uuid not null,
  endpoint        text not null unique check (endpoint ~ '^https://' and length(endpoint) <= 1000),
  p256dh          text not null check (length(p256dh) between 80 and 100),
  auth            text not null check (length(auth) between 16 and 30),
  device          text check (length(device) <= 200),
  off_kinds       text[] not null default '{}',
  created_at      timestamptz not null default now(),
  last_success_at timestamptz,
  last_error      text,
  fail_count      integer not null default 0
);
create index push_subscriptions_employee_idx on public.push_subscriptions (employee_id);
alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from anon, authenticated;
grant select on public.push_subscriptions to authenticated;
create policy push_subscriptions_own on public.push_subscriptions for select to authenticated
  using (employee_id = (select private.current_employee_id()) and (select private.is_admin()));

-- an administrator turns alerts on for this phone / computer (or changes which kinds it gets)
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
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$$;

create or replace function public.admin_remove_push_subscription(p_endpoint text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  delete from public.push_subscriptions where endpoint = p_endpoint and employee_id = v_admin;
  return public.admin_push_status();
end;
$$;

-- what the Notifications page needs to show: is the server side ready, which of my devices get alerts
create or replace function public.admin_push_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cfg   private.push_config;
begin
  select * into v_cfg from private.push_config where id;
  return jsonb_build_object(
    'public_key', v_cfg.vapid_public,
    'server_ready', v_cfg.vapid_public is not null and v_cfg.function_url is not null,
    'pg_net', to_regproc('net.http_post') is not null,
    'devices', coalesce((select jsonb_agg(jsonb_build_object('endpoint', s.endpoint, 'device', s.device, 'off_kinds', s.off_kinds,
                         'created_at', s.created_at, 'last_success_at', s.last_success_at, 'last_error', s.last_error) order by s.created_at)
                         from public.push_subscriptions s where s.employee_id = v_admin), '[]'::jsonb));
end;
$$;

-- ---- called only by the push-alerts function, with the project's secret key ----
create or replace function public.svc_push_get_config()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('vapid_public', vapid_public, 'vapid_private', vapid_private, 'function_url', function_url,
                            'subject', coalesce(nullif((select contact_email from public.company_settings limit 1), ''), null))
    from private.push_config where id;
$$;

-- stores the key pair the first time (never replaces an existing one) and remembers the function's address
create or replace function public.svc_push_init(p_public text, p_private jsonb, p_function_url text, p_function_apikey text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  update private.push_config
     set vapid_public  = coalesce(vapid_public, p_public),
         vapid_private = coalesce(vapid_private, p_private),
         function_url  = coalesce(p_function_url, function_url),
         function_apikey = coalesce(p_function_apikey, function_apikey),
         updated_at = now()
   where id;
  return public.svc_push_get_config();
end;
$$;

-- takes the alerts that haven't been pushed yet (each one exactly once) and the phones to send them to
create or replace function public.svc_push_claim(p_limit integer default 50)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_items jsonb;
begin
  -- an alert older than an hour is stale news on a lock screen: mark it done without sending
  update public.notifications set pushed_at = now() where pushed_at is null and created_at < now() - interval '1 hour';
  with c as (
    select id from public.notifications where pushed_at is null
     order by created_at limit greatest(1, least(coalesce(p_limit, 50), 200)) for update skip locked
  ), u as (
    update public.notifications n set pushed_at = now() from c where n.id = c.id
    returning n.id, n.kind, n.title, n.body, n.link, n.created_at
  )
  select coalesce(jsonb_agg(to_jsonb(u) order by u.created_at), '[]'::jsonb) into v_items from u;
  return jsonb_build_object('items', v_items, 'subscriptions', case when v_items = '[]'::jsonb then '[]'::jsonb else
    coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'employee_id', s.employee_id, 'endpoint', s.endpoint, 'p256dh', s.p256dh,
        'auth', s.auth, 'off_kinds', s.off_kinds,
        'unread', (select count(*) from public.notifications x where not (s.employee_id = any (x.read_by)))))
      from public.push_subscriptions s
      join public.employee_access a on a.employee_id = s.employee_id and a.role = 'admin' and a.status = 'active'), '[]'::jsonb) end);
end;
$$;

-- phones of one administrator (for "Send a test alert")
create or replace function public.svc_push_targets(p_employee_id uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'employee_id', s.employee_id, 'endpoint', s.endpoint,
           'p256dh', s.p256dh, 'auth', s.auth, 'off_kinds', s.off_kinds)), '[]'::jsonb)
    from public.push_subscriptions s
    join public.employee_access a on a.employee_id = s.employee_id and a.role = 'admin' and a.status = 'active'
   where s.employee_id = p_employee_id;
$$;

-- results: delivered / phone no longer subscribed (removed) / failed
create or replace function public.svc_push_report(p_ok uuid[], p_gone uuid[], p_failed jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v jsonb;
begin
  update public.push_subscriptions set last_success_at = now(), fail_count = 0, last_error = null where id = any (coalesce(p_ok, '{}'));
  delete from public.push_subscriptions where id = any (coalesce(p_gone, '{}'));
  for v in select * from jsonb_array_elements(coalesce(p_failed, '[]'::jsonb)) loop
    update public.push_subscriptions set fail_count = fail_count + 1, last_error = left(v->>'error', 300)
     where id = (v->>'id')::uuid;
  end loop;
  delete from public.push_subscriptions where fail_count >= 50;
end;
$$;

-- every new alert pokes the push-alerts function (once per statement). Never blocks the change itself.
create or replace function private.tg_push_kick()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare v_cfg private.push_config;
begin
  select * into v_cfg from private.push_config where id;
  if v_cfg.function_url is null or v_cfg.vapid_public is null or to_regproc('net.http_post') is null
     or not exists (select 1 from public.push_subscriptions) then
    return null;
  end if;
  begin
    perform net.http_post(
      url := v_cfg.function_url,
      body := jsonb_build_object('action', 'send'),
      headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', coalesce(v_cfg.function_apikey, '')),
      timeout_milliseconds := 30000);
  exception when others then
    raise warning 'Push alert request not sent: %', sqlerrm;
  end;
  return null;
end;
$$;
create trigger notifications_push after insert on public.notifications
  for each statement execute function private.tg_push_kick();

revoke all on function private.tg_push_kick() from public, anon, authenticated;
revoke all on function public.admin_save_push_subscription(text, text, text, text, text[]) from public, anon, authenticated;
revoke all on function public.admin_remove_push_subscription(text) from public, anon, authenticated;
revoke all on function public.admin_push_status() from public, anon, authenticated;
revoke all on function public.svc_push_get_config() from public, anon, authenticated;
revoke all on function public.svc_push_init(text, jsonb, text, text) from public, anon, authenticated;
revoke all on function public.svc_push_claim(integer) from public, anon, authenticated;
revoke all on function public.svc_push_targets(uuid) from public, anon, authenticated;
revoke all on function public.svc_push_report(uuid[], uuid[], jsonb) from public, anon, authenticated;
grant execute on function public.admin_save_push_subscription(text, text, text, text, text[]) to authenticated;
grant execute on function public.admin_remove_push_subscription(text) to authenticated;
grant execute on function public.admin_push_status() to authenticated;
grant execute on function public.svc_push_get_config(), public.svc_push_init(text, jsonb, text, text), public.svc_push_claim(integer),
  public.svc_push_targets(uuid), public.svc_push_report(uuid[], uuid[], jsonb) to service_role;


commit;
