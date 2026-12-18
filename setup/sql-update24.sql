-- =====================================================================
--  SHIFTORA — DATABASE STEP X: crew messages (schedule, notices), default
--  messages, time off, and alerts on employees' phones
--  Run AFTER steps A to W. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Schedule: an administrator tells chosen employees where they work on a
--    date ("Fri Nov 7: 1562 Longley Crescent, around 7:00 AM"). The time is
--    information only: nobody is clocked in automatically.
--  * Notices: a message to everyone or chosen people ("Rain day: no work today").
--  * Each employee gets it in Shiftora (and as a phone alert when they turned
--    alerts on) and can tap Confirm. Administrators see who confirmed and
--    when, and when each person first read it. Employees can't see read times.
--  * Default messages: ready-made messages the administrator can edit.
--  * Time off: employees ask for days off, administrators approve or decline.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------
create table if not exists public.crew_messages (
  id           uuid primary key default gen_random_uuid(),
  kind         text not null check (kind in ('schedule', 'notice')),
  work_date    date,
  start_time   time,
  worksite_id  uuid references public.worksites(id) on delete set null,
  title        text not null check (length(btrim(title)) between 1 and 140),
  body         text check (length(body) <= 2000),
  ask_confirm  boolean not null default true,
  created_by   uuid not null references public.employees(id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz,
  cancelled_at timestamptz,
  request_id   uuid unique,
  check (kind <> 'schedule' or work_date is not null)
);
create index if not exists crew_messages_date_idx on public.crew_messages (work_date);
create index if not exists crew_messages_time_idx on public.crew_messages (created_at desc);

create table if not exists public.crew_message_recipients (
  message_id   uuid not null references public.crew_messages(id) on delete cascade,
  employee_id  uuid not null references public.employees(id) on delete cascade,
  sent_at      timestamptz not null default now(),
  seen_at      timestamptz,          -- first time it was on their screen (administrators only)
  confirmed_at timestamptz,
  primary key (message_id, employee_id)
);
create index if not exists crew_message_recipients_emp_idx on public.crew_message_recipients (employee_id);

create table if not exists public.message_templates (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('schedule', 'notice')),
  name       text not null check (length(btrim(name)) between 1 and 60),
  title      text not null check (length(btrim(title)) between 1 and 140),
  body       text check (length(body) <= 2000),
  sort       integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz
);

create table if not exists public.time_off_requests (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.employees(id) on delete cascade,
  start_date  date not null,
  end_date    date not null,
  part_day    boolean not null default false,
  start_time  time,
  end_time    time,
  reason      text not null default 'vacation' check (reason in ('vacation', 'sick', 'personal', 'appointment', 'other')),
  note        text check (length(note) <= 1000),
  status      text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'cancelled')),
  created_at  timestamptz not null default now(),
  created_by  uuid references public.employees(id),
  decided_by  uuid references public.employees(id),
  decided_at  timestamptz,
  admin_note  text check (length(admin_note) <= 1000),
  request_id  uuid unique,
  check (end_date >= start_date and end_date - start_date <= 366),
  check (not part_day or (start_date = end_date and start_time is not null and end_time is not null and end_time > start_time))
);
create index if not exists time_off_requests_emp_idx on public.time_off_requests (employee_id, start_date);
create index if not exists time_off_requests_dates_idx on public.time_off_requests (start_date, end_date);

-- what each employee sees in their own bell (and gets as phone alerts)
create table if not exists public.employee_notifications (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.employees(id) on delete cascade,
  created_at  timestamptz not null default now(),
  kind        text not null check (kind in ('schedule', 'notice', 'time_off')),
  title       text not null,
  body        text,
  link        text,
  message_id  uuid references public.crew_messages(id) on delete cascade,
  data        jsonb not null default '{}'::jsonb,
  read_at     timestamptz,
  pushed_at   timestamptz,
  push_status text,
  push_detail text
);
create index if not exists employee_notifications_emp_idx on public.employee_notifications (employee_id, created_at desc);
create index if not exists employee_notifications_push_idx on public.employee_notifications (created_at) where pushed_at is null;

-- read access only through the functions below (so read times stay with administrators)
alter table public.crew_messages enable row level security;
alter table public.crew_message_recipients enable row level security;
alter table public.message_templates enable row level security;
alter table public.time_off_requests enable row level security;
alter table public.employee_notifications enable row level security;
revoke all on public.crew_messages, public.crew_message_recipients, public.message_templates,
  public.time_off_requests, public.employee_notifications from anon, authenticated;
grant select on public.crew_messages, public.crew_message_recipients, public.message_templates, public.time_off_requests to authenticated;
drop policy if exists crew_messages_admin on public.crew_messages;
create policy crew_messages_admin on public.crew_messages for select to authenticated using ((select private.is_admin()));
drop policy if exists crew_message_recipients_admin on public.crew_message_recipients;
create policy crew_message_recipients_admin on public.crew_message_recipients for select to authenticated using ((select private.is_admin()));
drop policy if exists message_templates_admin on public.message_templates;
create policy message_templates_admin on public.message_templates for select to authenticated using ((select private.is_admin()));
drop policy if exists time_off_read on public.time_off_requests;
create policy time_off_read on public.time_off_requests for select to authenticated
  using ((select private.is_admin()) or employee_id = (select private.current_employee_id()));

-- the audit log records every change (like the other tables)
drop trigger if exists audit_crew_messages on public.crew_messages;
create trigger audit_crew_messages after insert or update or delete on public.crew_messages
  for each row execute function private.audit_row_change('id');
drop trigger if exists audit_message_templates on public.message_templates;
create trigger audit_message_templates after insert or update or delete on public.message_templates
  for each row execute function private.audit_row_change('id');
drop trigger if exists audit_time_off_requests on public.time_off_requests;
create trigger audit_time_off_requests after insert or update or delete on public.time_off_requests
  for each row execute function private.audit_row_change('id');

-- administrators' alerts: a new kind for time off requests
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off'));

-- ---------------------------------------------------------------------
-- 2. Default messages (only the first time; edit them in Schedule → Default messages)
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from public.message_templates) then
    insert into public.message_templates (kind, name, title, body, sort) values
      ('schedule', 'Next job', '{date}: {site}',
       'You’re on {site} ({address}) on {date}, around {time}. Bring your harness, lanyard, gloves and water. Tap Confirm so we know you got this.', 10),
      ('schedule', 'Tear-off day', 'Tear-off at {site} on {date}',
       'Tear-off at {site} on {date}, around {time}. Wear old clothes, safety glasses and gloves. Tarps and the bin will be on site.', 20),
      ('schedule', 'Shingle delivery', 'Material delivery at {site}',
       'Shingles and materials arrive at {site} on {date}, around {time}. Help unload and stack them safely on the roof.', 30),
      ('schedule', 'Inspection / estimate', 'Inspection at {site}',
       'Roof inspection at {site} on {date}, around {time}. Bring the ladder, camera and measuring tape.', 40),
      ('notice', 'Rain day', 'Rain day: no work today',
       'It’s too wet to work on roofs today. Stay home. We’ll message you about tomorrow.', 10),
      ('notice', 'Too windy', 'Too windy: no roof work today',
       'Wind is too strong for safe roof work today. Stay home unless we call you.', 20),
      ('notice', 'Starting later', 'Starting later today',
       'We’re starting later today, around {time}. Wait for the go-ahead before you head out.', 30),
      ('notice', 'Heat warning', 'Heat warning: early start',
       'It’s going to be very hot. We start early and finish before the worst heat. Bring extra water, take shade breaks and tell us if you feel unwell.', 40),
      ('notice', 'Smoke / air quality', 'Poor air quality today',
       'Wildfire smoke is heavy today. Work is cancelled or shortened. Watch for another message before you head out.', 50),
      ('notice', 'Safety meeting', 'Safety meeting',
       'Short safety meeting before work, around {time}. Please be on time.', 60);
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Helpers
-- ---------------------------------------------------------------------
create or replace function private.require_member()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  return v_me;
end;
$$;

create or replace function private.notify_employee(p_employee uuid, p_kind text, p_title text, p_body text, p_link text,
                                                   p_message uuid default null, p_data jsonb default '{}'::jsonb)
returns void
language sql volatile security definer set search_path = ''
as $$
  insert into public.employee_notifications (employee_id, kind, title, body, link, message_id, data)
  values (p_employee, p_kind, left(p_title, 200), left(p_body, 500), p_link, p_message, coalesce(p_data, '{}'::jsonb));
$$;

-- the message as one employee sees it (never the read time)
create or replace function private.message_json(p_message uuid, p_employee uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('id', m.id, 'kind', m.kind, 'work_date', m.work_date, 'start_time', to_char(m.start_time, 'HH24:MI'),
           'worksite_id', m.worksite_id, 'worksite_label', w.label,
           'address', nullif(concat_ws(', ', w.street, w.locality), ''),
           'title', m.title, 'body', m.body, 'ask_confirm', m.ask_confirm,
           'created_at', m.created_at, 'updated_at', m.updated_at, 'cancelled', m.cancelled_at is not null,
           'from', private.person_name(m.created_by), 'confirmed_at', r.confirmed_at)
    from public.crew_messages m
    join public.crew_message_recipients r on r.message_id = m.id and r.employee_id = p_employee
    left join public.worksites w on w.id = m.worksite_id
   where m.id = p_message;
$$;

create or replace function private.message_alert_body(p_message uuid)
returns text
language sql stable security definer set search_path = ''
as $$
  select left(regexp_replace(coalesce(nullif(btrim(m.body), ''), m.title), '\s+', ' ', 'g'), 300)
    from public.crew_messages m where m.id = p_message;
$$;

-- check the people a message goes to: active employees only, at least one
create or replace function private.clean_recipients(p_ids uuid[])
returns uuid[]
language plpgsql stable security definer set search_path = ''
as $$
declare v uuid[];
begin
  select array_agg(distinct a.employee_id) into v
    from unnest(coalesce(p_ids, '{}')) x(id)
    join public.employee_access a on a.employee_id = x.id and a.status = 'active';
  if v is null or cardinality(v) = 0 then
    raise exception 'Choose at least one active employee' using errcode = '22023';
  end if;
  if cardinality(v) <> (select count(distinct x) from unnest(p_ids) x) then
    raise exception 'Some of the chosen people are not active employees' using errcode = '22023';
  end if;
  return v;
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Administrators: send, change, cancel, remind, list
-- ---------------------------------------------------------------------
create or replace function public.admin_send_crew_message(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_kind  text := coalesce(p ->> 'kind', 'notice');
  v_req   uuid := nullif(p ->> 'request_id', '')::uuid;
  v_date  date := nullif(p ->> 'work_date', '')::date;
  v_time  time := nullif(p ->> 'start_time', '')::time;
  v_site  uuid := nullif(p ->> 'worksite_id', '')::uuid;
  v_title text := btrim(coalesce(p ->> 'title', ''));
  v_body  text := nullif(btrim(coalesce(p ->> 'body', '')), '');
  v_ids   uuid[];
  v_id    uuid;
  v_emp   uuid;
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select id into v_id from public.crew_messages where request_id = v_req;
  if found then
    return jsonb_build_object('message_id', v_id, 'repeated_request', true,
      'sent', (select count(*) from public.crew_message_recipients where message_id = v_id));
  end if;
  if v_kind not in ('schedule', 'notice') then raise exception 'Unknown message kind' using errcode = '22023'; end if;
  if v_kind = 'schedule' and v_date is null then raise exception 'Choose the date' using errcode = '22023'; end if;
  if v_kind = 'schedule' and v_date < private.local_date(now()) - 1 then raise exception 'Choose today or a later date' using errcode = '22023'; end if;
  if v_title = '' then raise exception 'Write a title' using errcode = '22023'; end if;
  if length(v_title) > 140 then raise exception 'The title is too long (140 characters at most)' using errcode = '22023'; end if;
  if length(coalesce(v_body, '')) > 2000 then raise exception 'The message is too long (2000 characters at most)' using errcode = '22023'; end if;
  if v_site is not null and not exists (select 1 from public.worksites where id = v_site) then
    raise exception 'Job site not found' using errcode = 'P0002';
  end if;
  select array_agg(value::uuid) into v_ids from jsonb_array_elements_text(coalesce(p -> 'employee_ids', '[]'::jsonb));
  v_ids := private.clean_recipients(v_ids);

  insert into public.crew_messages (kind, work_date, start_time, worksite_id, title, body, ask_confirm, created_by, request_id)
  values (v_kind, v_date, v_time, v_site, v_title, v_body, coalesce((p ->> 'ask_confirm')::boolean, true), v_admin, v_req)
  returning id into v_id;
  foreach v_emp in array v_ids loop
    insert into public.crew_message_recipients (message_id, employee_id) values (v_id, v_emp);
    perform private.notify_employee(v_emp, v_kind, v_title, private.message_alert_body(v_id), 'messages?m=' || v_id, v_id);
  end loop;
  return jsonb_build_object('message_id', v_id, 'sent', cardinality(v_ids));
end;
$$;

-- change a message: everyone on it gets "Changed: ..." and confirms again
create or replace function public.admin_update_crew_message(p_id uuid, p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_m     public.crew_messages;
  v_ids   uuid[];
  v_emp   uuid;
  v_title text := btrim(coalesce(p ->> 'title', ''));
  v_new   uuid[];
begin
  select * into v_m from public.crew_messages where id = p_id for update;
  if not found then raise exception 'Message not found' using errcode = 'P0002'; end if;
  if v_m.cancelled_at is not null then raise exception 'This message was cancelled' using errcode = '22023'; end if;
  if v_title = '' then raise exception 'Write a title' using errcode = '22023'; end if;
  if v_m.kind = 'schedule' and nullif(p ->> 'work_date', '') is null then raise exception 'Choose the date' using errcode = '22023'; end if;
  if nullif(p ->> 'worksite_id', '') is not null and not exists (select 1 from public.worksites where id = (p ->> 'worksite_id')::uuid) then
    raise exception 'Job site not found' using errcode = 'P0002';
  end if;
  update public.crew_messages
     set title = left(v_title, 140), body = nullif(btrim(coalesce(p ->> 'body', '')), ''),
         work_date = case when kind = 'schedule' then (p ->> 'work_date')::date else work_date end,
         start_time = nullif(p ->> 'start_time', '')::time,
         worksite_id = nullif(p ->> 'worksite_id', '')::uuid,
         ask_confirm = coalesce((p ->> 'ask_confirm')::boolean, ask_confirm),
         updated_at = now()
   where id = p_id;
  -- people: keep, add or take off
  if p ? 'employee_ids' then
    select array_agg(value::uuid) into v_ids from jsonb_array_elements_text(p -> 'employee_ids');
    v_ids := private.clean_recipients(v_ids);
    for v_emp in select employee_id from public.crew_message_recipients where message_id = p_id and not (employee_id = any (v_ids)) loop
      perform private.notify_employee(v_emp, v_m.kind, 'Cancelled: ' || v_m.title, 'You’re no longer on this.', 'messages', null);
    end loop;
    delete from public.crew_message_recipients where message_id = p_id and not (employee_id = any (v_ids));
    select array_agg(x) into v_new from unnest(v_ids) x
     where not exists (select 1 from public.crew_message_recipients r where r.message_id = p_id and r.employee_id = x);
    insert into public.crew_message_recipients (message_id, employee_id) select p_id, x from unnest(coalesce(v_new, '{}')) x;
  end if;
  -- everyone still on it: confirm again
  update public.crew_message_recipients set confirmed_at = null, seen_at = null, sent_at = now() where message_id = p_id;
  for v_emp in select employee_id from public.crew_message_recipients where message_id = p_id loop
    perform private.notify_employee(v_emp, v_m.kind,
      case when v_emp = any (coalesce(v_new, '{}')) then left(v_title, 140) else 'Changed: ' || left(v_title, 140) end,
      private.message_alert_body(p_id), 'messages?m=' || p_id, p_id);
  end loop;
  return jsonb_build_object('message_id', p_id, 'sent', (select count(*) from public.crew_message_recipients where message_id = p_id));
end;
$$;

create or replace function public.admin_cancel_crew_message(p_id uuid, p_tell boolean default true)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_m     public.crew_messages;
  v_emp   uuid;
begin
  select * into v_m from public.crew_messages where id = p_id for update;
  if not found then raise exception 'Message not found' using errcode = 'P0002'; end if;
  if v_m.cancelled_at is not null then return jsonb_build_object('message_id', p_id, 'already', true); end if;
  update public.crew_messages set cancelled_at = now() where id = p_id;
  if coalesce(p_tell, true) then
    for v_emp in select employee_id from public.crew_message_recipients where message_id = p_id loop
      perform private.notify_employee(v_emp, v_m.kind, 'Cancelled: ' || v_m.title,
        case when v_m.kind = 'schedule' then 'This is cancelled. Wait for a new message.' else 'Please ignore this message.' end,
        'messages?m=' || p_id, p_id);
    end loop;
  end if;
  return jsonb_build_object('message_id', p_id);
end;
$$;

-- send it again to the people who haven't confirmed yet
create or replace function public.admin_remind_crew_message(p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_m     public.crew_messages;
  v_emp   uuid;
  v_n     integer := 0;
begin
  select * into v_m from public.crew_messages where id = p_id;
  if not found then raise exception 'Message not found' using errcode = 'P0002'; end if;
  if v_m.cancelled_at is not null then raise exception 'This message was cancelled' using errcode = '22023'; end if;
  for v_emp in select employee_id from public.crew_message_recipients where message_id = p_id and confirmed_at is null loop
    perform private.notify_employee(v_emp, v_m.kind, 'Reminder: ' || v_m.title, private.message_alert_body(p_id), 'messages?m=' || p_id, p_id);
    v_n := v_n + 1;
  end loop;
  return jsonb_build_object('message_id', p_id, 'reminded', v_n);
end;
$$;

-- schedule and notices between two dates, with each person's read and confirm times
create or replace function public.admin_crew_board(p_from date, p_to date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
begin
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 120 then
    raise exception 'Choose up to 120 days' using errcode = '22023';
  end if;
  return jsonb_build_object(
    'messages', coalesce((select jsonb_agg(x order by x ->> 'sort_key') from (
      select jsonb_build_object('id', m.id, 'kind', m.kind, 'work_date', m.work_date, 'start_time', to_char(m.start_time, 'HH24:MI'),
               'worksite_id', m.worksite_id, 'worksite_label', w.label, 'address', nullif(concat_ws(', ', w.street, w.locality), ''),
               'title', m.title, 'body', m.body, 'ask_confirm', m.ask_confirm, 'created_at', m.created_at, 'updated_at', m.updated_at,
               'cancelled_at', m.cancelled_at, 'from', private.person_name(m.created_by),
               'sort_key', coalesce(m.work_date::text, (m.created_at at time zone v_cs.time_zone)::date::text) || coalesce(to_char(m.start_time, 'HH24:MI'), '99') || m.created_at::text,
               'people', coalesce((select jsonb_agg(jsonb_build_object('employee_id', r.employee_id, 'name', private.person_name(r.employee_id),
                                     'sent_at', r.sent_at, 'seen_at', r.seen_at, 'confirmed_at', r.confirmed_at) order by private.person_name(r.employee_id))
                                   from public.crew_message_recipients r where r.message_id = m.id), '[]'::jsonb)) x
        from public.crew_messages m
        left join public.worksites w on w.id = m.worksite_id
       where (m.kind = 'schedule' and m.work_date between p_from and p_to)
          or (m.kind = 'notice' and (m.created_at at time zone v_cs.time_zone)::date between p_from and p_to)) s), '[]'::jsonb),
    'time_off', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'employee_id', t.employee_id, 'name', private.person_name(t.employee_id),
                   'start_date', t.start_date, 'end_date', t.end_date, 'part_day', t.part_day,
                   'start_time', to_char(t.start_time, 'HH24:MI'), 'end_time', to_char(t.end_time, 'HH24:MI'),
                   'reason', t.reason, 'status', t.status) order by t.start_date)
        from public.time_off_requests t
       where t.status in ('approved', 'pending') and t.start_date <= p_to and t.end_date >= p_from), '[]'::jsonb));
end;
$$;

-- default messages
create or replace function public.admin_save_message_template(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_id    uuid := nullif(p ->> 'id', '')::uuid;
  v_kind  text := coalesce(p ->> 'kind', 'notice');
  v_name  text := btrim(coalesce(p ->> 'name', ''));
  v_title text := btrim(coalesce(p ->> 'title', ''));
begin
  if v_kind not in ('schedule', 'notice') then raise exception 'Unknown message kind' using errcode = '22023'; end if;
  if v_name = '' then raise exception 'Give the message a name' using errcode = '22023'; end if;
  if v_title = '' then raise exception 'Write a title' using errcode = '22023'; end if;
  if length(v_name) > 60 or length(v_title) > 140 or length(coalesce(p ->> 'body', '')) > 2000 then
    raise exception 'Too long: name 60, title 140, message 2000 characters at most' using errcode = '22023';
  end if;
  if v_id is null then
    insert into public.message_templates (kind, name, title, body, sort)
    values (v_kind, v_name, v_title, nullif(btrim(coalesce(p ->> 'body', '')), ''),
            coalesce((select max(sort) from public.message_templates where kind = v_kind), 0) + 10)
    returning id into v_id;
  else
    update public.message_templates set kind = v_kind, name = v_name, title = v_title,
           body = nullif(btrim(coalesce(p ->> 'body', '')), ''), updated_at = now()
     where id = v_id;
    if not found then raise exception 'Default message not found' using errcode = 'P0002'; end if;
  end if;
  return jsonb_build_object('id', v_id);
end;
$$;

create or replace function public.admin_delete_message_template(p_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  delete from public.message_templates where id = p_id;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Employees: their messages, Confirm, and (quietly) when they read them
-- ---------------------------------------------------------------------
create or replace function public.my_crew_messages()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_me    uuid := private.require_member();
  v_cs    public.company_settings := private.settings();
  v_today date := private.local_date(now());
begin
  return jsonb_build_object(
    'today', v_today,
    'schedule', coalesce((select jsonb_agg(private.message_json(m.id, v_me) order by m.work_date, m.start_time nulls last, m.created_at)
        from public.crew_messages m join public.crew_message_recipients r on r.message_id = m.id and r.employee_id = v_me
       where m.kind = 'schedule' and m.work_date >= v_today - 1 and (m.cancelled_at is null or m.cancelled_at > now() - interval '2 days')), '[]'::jsonb),
    'notices', coalesce((select jsonb_agg(private.message_json(m.id, v_me) order by m.created_at desc)
        from public.crew_messages m join public.crew_message_recipients r on r.message_id = m.id and r.employee_id = v_me
       where m.kind = 'notice' and m.created_at > now() - interval '21 days'), '[]'::jsonb),
    'past', coalesce((select jsonb_agg(private.message_json(x.id, v_me) order by x.work_date desc) from (
        select m.id, m.work_date from public.crew_messages m join public.crew_message_recipients r on r.message_id = m.id and r.employee_id = v_me
         where m.kind = 'schedule' and m.work_date < v_today - 1 and m.cancelled_at is null
         order by m.work_date desc limit 20) x), '[]'::jsonb));
end;
$$;

create or replace function public.confirm_crew_message(p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  if exists (select 1 from public.crew_messages where id = p_id and cancelled_at is not null) then
    raise exception 'This was cancelled, so there is nothing to confirm' using errcode = '22023';
  end if;
  update public.crew_message_recipients set confirmed_at = coalesce(confirmed_at, now()), seen_at = coalesce(seen_at, now())
   where message_id = p_id and employee_id = v_me;
  if not found then raise exception 'Message not found' using errcode = 'P0002'; end if;
  update public.employee_notifications set read_at = coalesce(read_at, now()) where employee_id = v_me and message_id = p_id;
  return private.message_json(p_id, v_me);
end;
$$;

-- the app calls this when messages are on the screen
create or replace function public.messages_shown(p_ids uuid[])
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  update public.crew_message_recipients set seen_at = now()
   where employee_id = v_me and message_id = any (coalesce(p_ids, '{}')) and seen_at is null;
end;
$$;

-- the bell
create or replace function public.my_notifications(p_limit integer default 60)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  return jsonb_build_object(
    'unread', (select count(*) from public.employee_notifications where employee_id = v_me and read_at is null),
    'items', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from (
        select n.id, n.created_at, n.kind, n.title, n.body, n.link, n.message_id, n.data, (n.read_at is not null) as is_read
          from public.employee_notifications n where n.employee_id = v_me
         order by n.created_at desc limit least(greatest(coalesce(p_limit, 60), 1), 200)) x), '[]'::jsonb));
end;
$$;

create or replace function public.mark_my_notifications_read(p_ids uuid[] default null)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  update public.employee_notifications set read_at = now()
   where employee_id = v_me and read_at is null and (p_ids is null or id = any (p_ids));
  -- a message whose alert they opened counts as read
  update public.crew_message_recipients r set seen_at = now()
    from public.employee_notifications n
   where n.employee_id = v_me and r.employee_id = v_me and r.message_id = n.message_id and r.seen_at is null
     and p_ids is not null and n.id = any (p_ids);
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Time off
-- ---------------------------------------------------------------------
create or replace function private.time_off_text(t public.time_off_requests)
returns text
language sql stable security definer set search_path = ''
as $$
  select case when t.part_day then to_char(t.start_date, 'Dy Mon FMDD') || ', ' || to_char(t.start_time, 'FMHH12:MI AM') || ' – ' || to_char(t.end_time, 'FMHH12:MI AM')
              when t.start_date = t.end_date then to_char(t.start_date, 'Dy Mon FMDD')
              else to_char(t.start_date, 'Dy Mon FMDD') || ' – ' || to_char(t.end_date, 'Dy Mon FMDD') end;
$$;

create or replace function private.check_time_off(p jsonb, p_employee uuid, p_skip uuid default null)
returns void
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_from date := nullif(p ->> 'start_date', '')::date;
  v_to   date := coalesce(nullif(p ->> 'end_date', '')::date, nullif(p ->> 'start_date', '')::date);
  v_part boolean := coalesce((p ->> 'part_day')::boolean, false);
begin
  if v_from is null then raise exception 'Choose the first day' using errcode = '22023'; end if;
  if v_to < v_from then raise exception 'The last day can’t be before the first day' using errcode = '22023'; end if;
  if v_to - v_from > 366 then raise exception 'Choose at most a year at a time' using errcode = '22023'; end if;
  if v_part and v_to <> v_from then raise exception 'Part of a day is for one day only' using errcode = '22023'; end if;
  if v_part and (nullif(p ->> 'start_time', '') is null or nullif(p ->> 'end_time', '') is null
                 or (p ->> 'end_time')::time <= (p ->> 'start_time')::time) then
    raise exception 'Choose the times: the end must be after the start' using errcode = '22023';
  end if;
  if coalesce(p ->> 'reason', 'vacation') not in ('vacation', 'sick', 'personal', 'appointment', 'other') then
    raise exception 'Choose a reason' using errcode = '22023';
  end if;
  if length(coalesce(p ->> 'note', '')) > 1000 then raise exception 'The note is too long (1000 characters at most)' using errcode = '22023'; end if;
  if exists (select 1 from public.time_off_requests t
              where t.employee_id = p_employee and t.status in ('pending', 'approved') and t.id is distinct from p_skip
                and t.start_date <= v_to and t.end_date >= v_from
                and (not v_part or not t.part_day
                     or (t.start_time < (p ->> 'end_time')::time and t.end_time > (p ->> 'start_time')::time))) then
    raise exception 'There is already time off on these days' using errcode = '23P01';
  end if;
end;
$$;

-- an employee asks
create or replace function public.request_time_off(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me  uuid := private.require_member();
  v_req uuid := nullif(p ->> 'request_id', '')::uuid;
  v_t   public.time_off_requests;
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_t from public.time_off_requests where request_id = v_req;
  if found then return to_jsonb(v_t) || jsonb_build_object('repeated_request', true); end if;
  perform private.check_time_off(p, v_me);
  if (p ->> 'start_date')::date < private.local_date(now()) - 30 then
    raise exception 'That’s too long ago. Ask your administrator to add it.' using errcode = '22023';
  end if;
  insert into public.time_off_requests (employee_id, start_date, end_date, part_day, start_time, end_time, reason, note, created_by, request_id)
  values (v_me, (p ->> 'start_date')::date, coalesce(nullif(p ->> 'end_date', '')::date, (p ->> 'start_date')::date),
          coalesce((p ->> 'part_day')::boolean, false),
          case when coalesce((p ->> 'part_day')::boolean, false) then (p ->> 'start_time')::time end,
          case when coalesce((p ->> 'part_day')::boolean, false) then (p ->> 'end_time')::time end,
          coalesce(p ->> 'reason', 'vacation'), nullif(btrim(coalesce(p ->> 'note', '')), ''), v_me, v_req)
  returning * into v_t;
  perform private.add_notification('time_off', v_me, coalesce(private.person_name(v_me), 'An employee') || ' asked for time off',
    private.time_off_text(v_t) || ' · ' || initcap(v_t.reason) || coalesce(' · ' || v_t.note, ''), 'admin/schedule?timeoff=' || v_t.id,
    jsonb_build_object('time_off_id', v_t.id));
  return to_jsonb(v_t);
end;
$$;

create or replace function public.cancel_my_time_off(p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me uuid := private.require_member();
  v_t  public.time_off_requests;
begin
  select * into v_t from public.time_off_requests where id = p_id and employee_id = v_me for update;
  if not found then raise exception 'Request not found' using errcode = 'P0002'; end if;
  if v_t.status not in ('pending', 'approved') then raise exception 'This request is already %', v_t.status using errcode = '22023'; end if;
  if v_t.status = 'approved' and v_t.end_date < private.local_date(now()) then
    raise exception 'This time off is already over' using errcode = '22023';
  end if;
  update public.time_off_requests set status = 'cancelled' where id = p_id returning * into v_t;
  perform private.add_notification('time_off', v_me, coalesce(private.person_name(v_me), 'An employee') || ' cancelled time off',
    private.time_off_text(v_t), 'admin/schedule', jsonb_build_object('time_off_id', v_t.id));
  return to_jsonb(v_t);
end;
$$;

create or replace function public.my_time_off()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(t) - 'created_by' - 'decided_by' - 'request_id' || jsonb_build_object('decided_by_name', private.person_name(t.decided_by))
                            order by t.start_date desc), '[]'::jsonb)
    from public.time_off_requests t
   where t.employee_id = private.require_member() and (t.end_date >= private.local_date(now()) - 365);
$$;

-- an administrator approves or declines
create or replace function public.admin_decide_time_off(p_id uuid, p_approve boolean, p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_t     public.time_off_requests;
begin
  select * into v_t from public.time_off_requests where id = p_id for update;
  if not found then raise exception 'Request not found' using errcode = 'P0002'; end if;
  if v_t.status = 'cancelled' then raise exception 'The employee cancelled this request' using errcode = '22023'; end if;
  if p_approve and v_t.status <> 'approved' and exists (select 1 from public.time_off_requests x
       where x.employee_id = v_t.employee_id and x.id <> v_t.id and x.status = 'approved' and x.start_date <= v_t.end_date and x.end_date >= v_t.start_date
         and (not v_t.part_day or not x.part_day or (x.start_time < v_t.end_time and x.end_time > v_t.start_time))) then
    raise exception 'This person already has approved time off on these days' using errcode = '23P01';
  end if;
  update public.time_off_requests
     set status = case when p_approve then 'approved' else 'declined' end, decided_by = v_admin, decided_at = now(),
         admin_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = p_id returning * into v_t;
  perform private.notify_employee(v_t.employee_id, 'time_off',
    case when p_approve then 'Time off approved' else 'Time off declined' end,
    private.time_off_text(v_t) || coalesce(' · ' || v_t.admin_note, ''), 'schedule', null, jsonb_build_object('time_off_id', v_t.id));
  return to_jsonb(v_t);
end;
$$;

-- an administrator adds time off for someone (already approved)
create or replace function public.admin_add_time_off(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid := nullif(p ->> 'employee_id', '')::uuid;
  v_req   uuid := nullif(p ->> 'request_id', '')::uuid;
  v_t     public.time_off_requests;
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_t from public.time_off_requests where request_id = v_req;
  if found then return to_jsonb(v_t) || jsonb_build_object('repeated_request', true); end if;
  if v_emp is null or not exists (select 1 from public.employees where id = v_emp) then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
  perform private.check_time_off(p, v_emp);
  insert into public.time_off_requests (employee_id, start_date, end_date, part_day, start_time, end_time, reason, note, status,
                                        created_by, decided_by, decided_at, request_id)
  values (v_emp, (p ->> 'start_date')::date, coalesce(nullif(p ->> 'end_date', '')::date, (p ->> 'start_date')::date),
          coalesce((p ->> 'part_day')::boolean, false),
          case when coalesce((p ->> 'part_day')::boolean, false) then (p ->> 'start_time')::time end,
          case when coalesce((p ->> 'part_day')::boolean, false) then (p ->> 'end_time')::time end,
          coalesce(p ->> 'reason', 'vacation'), nullif(btrim(coalesce(p ->> 'note', '')), ''), 'approved',
          v_admin, v_admin, now(), v_req)
  returning * into v_t;
  if coalesce((p ->> 'tell')::boolean, true) then
    perform private.notify_employee(v_emp, 'time_off', 'Time off added for you', private.time_off_text(v_t), 'schedule', null,
      jsonb_build_object('time_off_id', v_t.id));
  end if;
  return to_jsonb(v_t);
end;
$$;

create or replace function public.admin_time_off(p_status text default null, p_from date default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return coalesce((select jsonb_agg(to_jsonb(t) || jsonb_build_object('name', private.person_name(t.employee_id),
                                     'decided_by_name', private.person_name(t.decided_by)) order by t.status <> 'pending', t.start_date)
    from public.time_off_requests t
   where (p_status is null or t.status = p_status)
     and (p_from is null or t.end_date >= p_from)), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Phone alerts for everyone (employees get their schedule, notices and time off answers)
-- ---------------------------------------------------------------------
create or replace function public.save_my_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_device text, p_off_kinds text[] default '{}')
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me  uuid := private.require_member();
  v_bad text[];
begin
  if p_endpoint is null or p_endpoint !~ '^https://' then
    raise exception 'This browser gave an invalid push address.' using errcode = '22023';
  end if;
  select array_agg(k) into v_bad from unnest(coalesce(p_off_kinds, '{}')) k where k not in ('schedule', 'notice', 'time_off');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  -- an administrator's phone keeps its administrator alert choices
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_me, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth, device = excluded.device,
         off_kinds = (select coalesce(array_agg(k), '{}') from unnest(public.push_subscriptions.off_kinds) k where k not in ('schedule', 'notice', 'time_off'))
                     || excluded.off_kinds,
         fail_count = 0, last_error = null;
  return public.my_push_status();
end;
$$;

create or replace function public.remove_my_push_subscription(p_endpoint text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  delete from public.push_subscriptions where endpoint = p_endpoint and employee_id = v_me;
end;
$$;

create or replace function public.my_push_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_me  uuid := private.require_member();
  v_cfg private.push_config;
begin
  select * into v_cfg from private.push_config where id;
  return jsonb_build_object('public_key', v_cfg.vapid_public, 'server_ready', v_cfg.vapid_public is not null and v_cfg.function_url is not null,
    'devices', coalesce((select jsonb_agg(jsonb_build_object('endpoint', s.endpoint, 'device', s.device, 'created_at', s.created_at,
                                                             'last_success_at', s.last_success_at, 'last_error', s.last_error))
                         from public.push_subscriptions s where s.employee_id = v_me), '[]'::jsonb));
end;
$$;

-- administrators' phones may also switch off these kinds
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
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off',
                   'schedule', 'notice');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$$;

-- for the push-alerts function: employees' alerts that haven't been sent yet, and their phones
create or replace function public.svc_push_claim_people(p_limit integer default 100)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_items jsonb;
begin
  update public.employee_notifications set pushed_at = now(), push_status = 'skipped', push_detail = 'Too old for the lock screen'
   where pushed_at is null and created_at < now() - interval '1 hour';
  with c as (
    select id from public.employee_notifications where pushed_at is null
     order by created_at limit greatest(1, least(coalesce(p_limit, 100), 300)) for update skip locked
  ), u as (
    update public.employee_notifications n set pushed_at = now() from c where n.id = c.id
    returning n.id, n.employee_id, n.kind, n.title, n.body, n.link, n.created_at
  )
  select coalesce(jsonb_agg(to_jsonb(u) order by u.created_at), '[]'::jsonb) into v_items from u;
  return jsonb_build_object('items', v_items, 'subscriptions', case when v_items = '[]'::jsonb then '[]'::jsonb else
    coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'employee_id', s.employee_id, 'endpoint', s.endpoint, 'p256dh', s.p256dh,
        'auth', s.auth, 'off_kinds', s.off_kinds,
        'unread', (select count(*) from public.employee_notifications x where x.employee_id = s.employee_id and x.read_at is null)))
      from public.push_subscriptions s
      join public.employee_access a on a.employee_id = s.employee_id and a.status = 'active'
     where s.employee_id in (select (i ->> 'employee_id')::uuid from jsonb_array_elements(v_items) i)), '[]'::jsonb) end);
end;
$$;

create or replace function public.svc_push_mark_people(p_ids uuid[], p_status text, p_detail text)
returns void
language sql volatile security definer set search_path = ''
as $$
  update public.employee_notifications set push_status = left(p_status, 20), push_detail = left(p_detail, 300)
   where id = any (coalesce(p_ids, '{}'));
$$;

-- the phones of one person (for "Send a test alert"), whatever their role
create or replace function public.svc_push_my_targets(p_employee_id uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'employee_id', s.employee_id, 'endpoint', s.endpoint,
           'p256dh', s.p256dh, 'auth', s.auth, 'off_kinds', s.off_kinds)), '[]'::jsonb)
    from public.push_subscriptions s
    join public.employee_access a on a.employee_id = s.employee_id and a.status = 'active'
   where s.employee_id = p_employee_id;
$$;

-- a new employee alert pokes the push-alerts function too
drop trigger if exists employee_notifications_push on public.employee_notifications;
create trigger employee_notifications_push after insert on public.employee_notifications
  for each statement execute function private.tg_push_kick();

-- old employee alerts are cleaned up with the administrators' ones
create or replace function private.purge_old_notifications()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_n integer; v_m integer;
begin
  if not v_cs.notification_auto_delete then return 0; end if;
  delete from public.notifications where created_at < now() - make_interval(days => v_cs.notification_keep_days);
  get diagnostics v_n = row_count;
  delete from public.employee_notifications where created_at < now() - make_interval(days => v_cs.notification_keep_days);
  get diagnostics v_m = row_count;
  return v_n + v_m;
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.require_member(), private.notify_employee(uuid, text, text, text, text, uuid, jsonb),
  private.message_json(uuid, uuid), private.message_alert_body(uuid), private.clean_recipients(uuid[]),
  private.time_off_text(public.time_off_requests), private.check_time_off(jsonb, uuid, uuid), private.purge_old_notifications()
  from public, anon, authenticated;

revoke all on function public.admin_send_crew_message(jsonb), public.admin_update_crew_message(uuid, jsonb),
  public.admin_cancel_crew_message(uuid, boolean), public.admin_remind_crew_message(uuid), public.admin_crew_board(date, date),
  public.admin_save_message_template(jsonb), public.admin_delete_message_template(uuid),
  public.my_crew_messages(), public.confirm_crew_message(uuid), public.messages_shown(uuid[]),
  public.my_notifications(integer), public.mark_my_notifications_read(uuid[]),
  public.request_time_off(jsonb), public.cancel_my_time_off(uuid), public.my_time_off(),
  public.admin_decide_time_off(uuid, boolean, text), public.admin_add_time_off(jsonb), public.admin_time_off(text, date),
  public.save_my_push_subscription(text, text, text, text, text[]), public.remove_my_push_subscription(text), public.my_push_status(),
  public.admin_save_push_subscription(text, text, text, text, text[]),
  public.svc_push_claim_people(integer), public.svc_push_mark_people(uuid[], text, text), public.svc_push_my_targets(uuid)
  from public, anon, authenticated;
grant execute on function public.admin_send_crew_message(jsonb), public.admin_update_crew_message(uuid, jsonb),
  public.admin_cancel_crew_message(uuid, boolean), public.admin_remind_crew_message(uuid), public.admin_crew_board(date, date),
  public.admin_save_message_template(jsonb), public.admin_delete_message_template(uuid),
  public.my_crew_messages(), public.confirm_crew_message(uuid), public.messages_shown(uuid[]),
  public.my_notifications(integer), public.mark_my_notifications_read(uuid[]),
  public.request_time_off(jsonb), public.cancel_my_time_off(uuid), public.my_time_off(),
  public.admin_decide_time_off(uuid, boolean, text), public.admin_add_time_off(jsonb), public.admin_time_off(text, date),
  public.save_my_push_subscription(text, text, text, text, text[]), public.remove_my_push_subscription(text), public.my_push_status(),
  public.admin_save_push_subscription(text, text, text, text, text[])
  to authenticated;
grant execute on function public.svc_push_claim_people(integer), public.svc_push_mark_people(uuid[], text, text),
  public.svc_push_my_targets(uuid) to service_role;

commit;
