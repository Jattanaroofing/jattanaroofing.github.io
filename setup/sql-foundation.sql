-- =====================================================================
--  EMPLOYEE TIME CLOCK — PART 1: SECURE FOUNDATION
--  Run this ONCE in Supabase:  SQL Editor  ->  New query  ->  paste  ->  Run
--
--  What this creates
--    * employees                 one row per person (stable UUID id + employee number)
--    * employee_access           role (admin / employee) and status (active / suspended / disabled)
--    * employee_google_accounts  the ONE approved Google account linked to each employee
--    * access_requests           Google accounts that signed in but are not approved (yet)
--    * company_settings          one row of company-wide settings
--    * audit_log                 append-only history of every change to the tables above
--
--  Security model (short version)
--    * Row Level Security is ON for every table. The browser can only READ rows the
--      signed-in person is allowed to see, and can never write to any table directly.
--    * Every change goes through a database function (RPC) that checks, on the
--      server, who the caller is and what they are allowed to do.
--    * "Who is the caller" comes only from the Supabase-signed login token
--      (auth.uid()) and the database tables — never from anything the browser sends.
--    * Access is re-checked on every single request, so suspending someone
--      takes effect immediately, and signing out kills the session server-side.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 0. Private schema for helper functions (NOT exposed through the API)
-- ---------------------------------------------------------------------
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;   -- needed so RLS policies can call the helpers

-- Harden defaults for tables/functions created later (Part 2) by the dashboard/SQL editor:
-- new tables are NOT automatically readable/writable by browser roles, and new functions
-- are NOT automatically callable by anonymous visitors. Part 2 grants access explicitly.
alter default privileges in schema public revoke all on tables    from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
alter default privileges in schema private revoke execute on functions from public;

-- ---------------------------------------------------------------------
-- 1. Types
-- ---------------------------------------------------------------------
create type public.app_role       as enum ('admin', 'employee');
create type public.account_status as enum ('active', 'suspended', 'disabled');
--   active    = may use the app
--   suspended = temporarily blocked (e.g. on leave); history kept
--   disabled  = access revoked (e.g. no longer employed); history kept

-- ---------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------

-- 2a. Employee profile. "id" is the permanent identifier every Part 2 table points to.
create table public.employees (
  id               uuid primary key default gen_random_uuid(),
  employee_number  integer generated always as identity unique,   -- friendly number: 1, 2, 3 ...
  full_name        text not null check (length(btrim(full_name)) between 1 and 120),
  preferred_name   text check (preferred_name is null or length(btrim(preferred_name)) between 1 and 60),
  created_at       timestamptz not null default now(),
  created_by       uuid references public.employees(id) on delete restrict,
  updated_at       timestamptz not null default now()
);
comment on table public.employees is 'One row per person. Never deleted; access is revoked via employee_access.status.';

-- 2b. Role and status (separate table so nobody can change it by editing a profile).
create table public.employee_access (
  employee_id        uuid primary key references public.employees(id) on delete restrict,
  role               public.app_role not null default 'employee',
  status             public.account_status not null default 'active',
  status_reason      text check (status_reason is null or length(status_reason) <= 300),
  status_changed_at  timestamptz not null default now(),
  status_changed_by  uuid references public.employees(id) on delete restrict,
  approved_at        timestamptz not null default now(),
  approved_by        uuid references public.employees(id) on delete restrict,  -- null only for the first admin
  updated_at         timestamptz not null default now()
);
create index employee_access_role_status_idx on public.employee_access (role, status);

-- 2c. The approved Google account for each employee.
--     The admin approves an EMAIL; on first sign-in it is permanently bound to that
--     person's Supabase user id AND Google's unchangeable account id ("subject").
create table public.employee_google_accounts (
  id              uuid primary key default gen_random_uuid(),
  employee_id     uuid not null references public.employees(id) on delete restrict,
  google_email    text not null
                  check (google_email = lower(btrim(google_email))
                         and google_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  auth_user_id    uuid references auth.users(id) on delete set null,
  google_subject  text,
  linked_at       timestamptz,
  created_at      timestamptz not null default now(),
  created_by      uuid references public.employees(id) on delete restrict,
  revoked_at      timestamptz,
  revoked_by      uuid references public.employees(id) on delete restrict
);
-- At most ONE active Google account per employee, and each Google account belongs to ONE employee.
create unique index employee_google_accounts_one_active_per_employee on public.employee_google_accounts (employee_id)    where revoked_at is null;
create unique index employee_google_accounts_email_active         on public.employee_google_accounts (google_email)   where revoked_at is null;
create unique index employee_google_accounts_user_active          on public.employee_google_accounts (auth_user_id)   where revoked_at is null;
create unique index employee_google_accounts_subject_active       on public.employee_google_accounts (google_subject) where revoked_at is null;

-- 2d. People who signed in with Google but are not approved. Lets the admin approve
--     them with one tap. Creating a request grants NOTHING.
create table public.access_requests (
  id              uuid primary key default gen_random_uuid(),
  auth_user_id    uuid not null unique references auth.users(id) on delete cascade,
  google_email    text not null,
  google_subject  text not null,
  display_name    text,
  status          text not null default 'pending' check (status in ('pending', 'approved', 'dismissed')),
  requested_at    timestamptz not null default now(),
  last_seen_at    timestamptz not null default now(),
  resolved_at     timestamptz,
  resolved_by     uuid references public.employees(id) on delete restrict,
  employee_id     uuid references public.employees(id) on delete restrict
);
create index access_requests_pending_idx on public.access_requests (requested_at desc) where status = 'pending';

-- 2e. Company-wide settings (exactly one row).
create table public.company_settings (
  id              boolean primary key default true check (id),
  company_name    text not null default 'My Company' check (length(btrim(company_name)) between 1 and 120),
  time_zone       text not null default 'America/Vancouver',
  week_starts_on  smallint not null default 0 check (week_starts_on between 0 and 6),  -- 0 = Sunday
  currency_code   text not null default 'CAD' check (currency_code ~ '^[A-Z]{3}$'),
  updated_at      timestamptz not null default now(),
  updated_by      uuid references public.employees(id) on delete restrict
);
insert into public.company_settings default values;

-- 2f. Audit log — append-only, cannot be edited or deleted by anyone.
create table public.audit_log (
  id                  bigint generated always as identity primary key,
  occurred_at         timestamptz not null default now(),
  actor_employee_id   uuid references public.employees(id) on delete restrict,
  actor_auth_user_id  uuid,
  actor_kind          text not null,                -- 'authenticated' (app user) or 'database' (SQL editor / owner)
  action              text not null,                -- e.g. 'admin_set_status'
  target_table        text not null,
  target_id           text,
  operation           text not null check (operation in ('INSERT', 'UPDATE', 'DELETE')),
  old_data            jsonb,
  new_data            jsonb
);
create index audit_log_occurred_idx on public.audit_log (occurred_at desc);
create index audit_log_target_idx   on public.audit_log (target_table, target_id);
create index audit_log_actor_idx    on public.audit_log (actor_employee_id);

-- ---------------------------------------------------------------------
-- 3. Private helper functions (used by RLS policies and RPCs)
-- ---------------------------------------------------------------------

-- Is the caller's login session still alive on the server?
-- (Signing out deletes the session, so a copied token stops working immediately.)
create or replace function private.session_is_live()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from auth.sessions s
    where s.id = nullif(auth.jwt() ->> 'session_id', '')::uuid
      and s.user_id = auth.uid()
  );
$$;

-- The caller's employee id — ONLY if their linked Google account is active,
-- their status is 'active', and their session is live. Otherwise NULL.
create or replace function private.current_employee_id()
returns uuid
language sql stable security definer set search_path = ''
as $$
  select g.employee_id
  from public.employee_google_accounts g
  join public.employee_access a on a.employee_id = g.employee_id
  where g.auth_user_id = auth.uid()
    and g.revoked_at is null
    and a.status = 'active'
    and private.session_is_live()
  limit 1;
$$;

create or replace function private.is_admin()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1
    from public.employee_google_accounts g
    join public.employee_access a on a.employee_id = g.employee_id
    where g.auth_user_id = auth.uid()
      and g.revoked_at is null
      and a.status = 'active'
      and a.role = 'admin'
      and private.session_is_live()
  );
$$;

create or replace function private.is_active_member()
returns boolean
language sql stable security definer set search_path = ''
as $$ select private.current_employee_id() is not null; $$;

create or replace function private.require_admin()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare v_id uuid;
begin
  if not private.is_admin() then
    raise exception 'Administrator access required' using errcode = '42501';
  end if;
  v_id := private.current_employee_id();
  return v_id;
end;
$$;

-- Generic "updated_at" trigger.
create or replace function private.touch_updated_at()
returns trigger language plpgsql set search_path = ''
as $$ begin new.updated_at := now(); return new; end; $$;

-- Generic audit trigger. Attach it to any table (Part 2 tables too).
-- RPCs label the change with set_config('app.audit_action', '<name>', true).
create or replace function private.audit_row_change()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid   uuid := auth.uid();
  v_emp   uuid;
  v_id    text;
  v_old   jsonb := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  v_new   jsonb := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
begin
  if v_uid is not null then
    select g.employee_id into v_emp
    from public.employee_google_accounts g
    where g.auth_user_id = v_uid and g.revoked_at is null
    limit 1;
  end if;
  v_id := coalesce(v_new, v_old) ->> coalesce(nullif(tg_argv[0], ''), 'id');
  insert into public.audit_log (actor_employee_id, actor_auth_user_id, actor_kind, action,
                                target_table, target_id, operation, old_data, new_data)
  values (v_emp, v_uid,
          case when v_uid is null then 'database' else 'authenticated' end,
          coalesce(nullif(current_setting('app.audit_action', true), ''), lower(tg_table_name) || '.' || lower(tg_op)),
          tg_table_name, v_id, tg_op, v_old, v_new);
  return null;
end;
$$;

-- Audit log is append-only for everyone, including the database owner.
create or replace function private.block_audit_changes()
returns trigger language plpgsql set search_path = ''
as $$ begin raise exception 'audit_log is append-only' using errcode = '42501'; end; $$;

create or replace function private.validate_company_settings()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = new.time_zone) then
    raise exception 'Unknown time zone: %', new.time_zone using errcode = '22023';
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Triggers
-- ---------------------------------------------------------------------
create trigger employees_touch        before update on public.employees        for each row execute function private.touch_updated_at();
create trigger employee_access_touch  before update on public.employee_access  for each row execute function private.touch_updated_at();
create trigger company_settings_touch before update on public.company_settings for each row execute function private.touch_updated_at();
create trigger company_settings_check before insert or update on public.company_settings for each row execute function private.validate_company_settings();

create trigger employees_audit                after insert or update or delete on public.employees                for each row execute function private.audit_row_change('id');
create trigger employee_access_audit          after insert or update or delete on public.employee_access          for each row execute function private.audit_row_change('employee_id');
create trigger employee_google_accounts_audit after insert or update or delete on public.employee_google_accounts for each row execute function private.audit_row_change('id');
create trigger access_requests_audit          after insert or update or delete on public.access_requests          for each row execute function private.audit_row_change('id');
create trigger company_settings_audit         after insert or update or delete on public.company_settings         for each row execute function private.audit_row_change('id');

create trigger audit_log_no_update   before update or delete on public.audit_log for each row execute function private.block_audit_changes();
create trigger audit_log_no_truncate before truncate on public.audit_log for each statement execute function private.block_audit_changes();

-- ---------------------------------------------------------------------
-- 5. Row Level Security — browser roles may only READ, and only what they're allowed
-- ---------------------------------------------------------------------
alter table public.employees                enable row level security;
alter table public.employee_access          enable row level security;
alter table public.employee_google_accounts enable row level security;
alter table public.access_requests          enable row level security;
alter table public.company_settings         enable row level security;
alter table public.audit_log                enable row level security;

-- Remove every default privilege, then grant SELECT only. No INSERT/UPDATE/DELETE for anyone.
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
grant select on public.employees, public.employee_access, public.employee_google_accounts,
                public.access_requests, public.company_settings, public.audit_log
  to authenticated;

create policy employees_read on public.employees
  for select to authenticated
  using (id = (select private.current_employee_id()) or (select private.is_admin()));

create policy employee_access_read on public.employee_access
  for select to authenticated
  using (employee_id = (select private.current_employee_id()) or (select private.is_admin()));

create policy employee_google_accounts_read on public.employee_google_accounts
  for select to authenticated
  using (employee_id = (select private.current_employee_id()) or (select private.is_admin()));

create policy access_requests_read on public.access_requests
  for select to authenticated
  using ((select private.is_admin()) or (auth_user_id = (select auth.uid()) and (select private.session_is_live())));

create policy company_settings_read on public.company_settings
  for select to authenticated
  using ((select private.is_active_member()));

create policy audit_log_read on public.audit_log
  for select to authenticated
  using ((select private.is_admin()));

-- A convenient read-only view. security_invoker = true means the RLS rules
-- above still apply to whoever is reading it.
create view public.employee_directory with (security_invoker = true) as
select e.id               as employee_id,
       e.employee_number,
       e.full_name,
       e.preferred_name,
       a.role,
       a.status,
       a.status_reason,
       a.status_changed_at,
       g.google_email,
       (g.auth_user_id is not null) as is_linked,
       g.linked_at,
       e.created_at
from public.employees e
join public.employee_access a on a.employee_id = e.id
left join public.employee_google_accounts g on g.employee_id = e.id and g.revoked_at is null;

revoke all on public.employee_directory from anon, authenticated;
grant select on public.employee_directory to authenticated;

-- ---------------------------------------------------------------------
-- 6. App functions (RPCs) — the ONLY way to change data
-- ---------------------------------------------------------------------

-- Called by the app right after Google sign-in, and whenever it re-checks access.
-- Links an admin-approved email to the signed-in Google identity (first time only),
-- records an access request for unknown accounts, and reports the caller's state.
create or replace function public.resolve_my_access()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_uid       uuid := auth.uid();
  v_email     text;
  v_sub       text;
  v_verified  boolean;
  v_name      text;
  v_acct      public.employee_google_accounts%rowtype;
  v_access    public.employee_access%rowtype;
  v_emp       public.employees%rowtype;
  v_company   text;
  v_req       text;
begin
  if v_uid is null then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if not private.session_is_live() then
    return jsonb_build_object('state', 'session_invalid');
  end if;

  -- The Google identity, as recorded by Supabase Auth (trusted; not supplied by the browser).
  select lower(i.identity_data ->> 'email'),
         i.provider_id,
         coalesce((i.identity_data ->> 'email_verified')::boolean, false),
         left(coalesce(i.identity_data ->> 'full_name', i.identity_data ->> 'name'), 120)
    into v_email, v_sub, v_verified, v_name
  from auth.identities i
  where i.user_id = v_uid and i.provider = 'google'
  order by i.created_at nulls last
  limit 1;

  if v_sub is null then
    return jsonb_build_object('state', 'not_approved', 'email', auth.jwt() ->> 'email',
                              'reason', 'Please sign in with Google.');
  end if;

  -- Already linked?
  select * into v_acct from public.employee_google_accounts
  where auth_user_id = v_uid and revoked_at is null;

  if not found then
    -- Is this email approved and waiting to be linked?
    select * into v_acct from public.employee_google_accounts
    where google_email = v_email and revoked_at is null and auth_user_id is null
    for update;

    if found and v_verified and (v_acct.google_subject is null or v_acct.google_subject = v_sub) then
      perform set_config('app.audit_action', 'link_google_account', true);
      update public.employee_google_accounts
         set auth_user_id = v_uid, google_subject = v_sub, linked_at = now()
       where id = v_acct.id
      returning * into v_acct;
      update public.access_requests
         set status = 'approved', resolved_at = now(), employee_id = v_acct.employee_id
       where auth_user_id = v_uid and status = 'pending';
    else
      -- Unknown (or mismatched) account: record a request. This grants nothing.
      perform set_config('app.audit_action', 'access_request', true);
      insert into public.access_requests (auth_user_id, google_email, google_subject, display_name)
      values (v_uid, coalesce(v_email, ''), v_sub, v_name)
      on conflict (auth_user_id) do update
        set last_seen_at = now(),
            -- an old 'approved' request whose access was later replaced goes back to the queue
            status      = case when public.access_requests.status = 'approved' then 'pending' else public.access_requests.status end,
            resolved_at = case when public.access_requests.status = 'approved' then null else public.access_requests.resolved_at end
      returning status into v_req;
      return jsonb_build_object('state', 'not_approved', 'email', v_email, 'request_status', v_req);
    end if;
  end if;

  select * into v_access from public.employee_access where employee_id = v_acct.employee_id;
  select * into v_emp    from public.employees       where id          = v_acct.employee_id;

  if v_access.status <> 'active' then
    return jsonb_build_object('state', v_access.status::text, 'email', v_email);
  end if;

  select company_name into v_company from public.company_settings where id;

  return jsonb_build_object(
    'state',           'active',
    'email',           v_email,
    'employee_id',     v_emp.id,
    'employee_number', v_emp.employee_number,
    'full_name',       v_emp.full_name,
    'preferred_name',  v_emp.preferred_name,
    'role',            v_access.role::text,
    'company_name',    v_company
  );
end;
$$;

-- An active employee may change their own preferred (display) name. Nothing else.
create or replace function public.update_my_profile(p_preferred_name text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then
    raise exception 'Access denied' using errcode = '42501';
  end if;
  perform set_config('app.audit_action', 'update_my_profile', true);
  update public.employees
     set preferred_name = nullif(btrim(p_preferred_name), '')
   where id = v_me;
end;
$$;

-- ADMIN: add an employee by their Google email. They become active as soon as they sign in.
create or replace function public.admin_create_employee(
  p_full_name    text,
  p_google_email text,
  p_role         public.app_role default 'employee'
)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_email text := lower(btrim(p_google_email));
  v_emp   uuid;
begin
  if exists (select 1 from public.employee_google_accounts where google_email = v_email and revoked_at is null) then
    raise exception 'That Google account is already assigned to an employee' using errcode = '23505';
  end if;
  perform set_config('app.audit_action', 'admin_create_employee', true);
  insert into public.employees (full_name, created_by) values (btrim(p_full_name), v_admin) returning id into v_emp;
  insert into public.employee_access (employee_id, role, status, approved_by, status_changed_by)
  values (v_emp, coalesce(p_role, 'employee'), 'active', v_admin, v_admin);
  insert into public.employee_google_accounts (employee_id, google_email, created_by)
  values (v_emp, v_email, v_admin);
  return v_emp;
end;
$$;

-- ADMIN: approve someone who already signed in (from the Requests list).
create or replace function public.admin_approve_request(
  p_request_id uuid,
  p_full_name  text default null,
  p_role       public.app_role default 'employee'
)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_req   public.access_requests%rowtype;
  v_ok    boolean;
  v_emp   uuid;
begin
  select * into v_req from public.access_requests where id = p_request_id and status = 'pending' for update;
  if not found then
    raise exception 'Request not found or already handled' using errcode = 'P0002';
  end if;
  -- Re-confirm the Google identity still exists and is verified.
  select coalesce((i.identity_data ->> 'email_verified')::boolean, false) into v_ok
  from auth.identities i
  where i.user_id = v_req.auth_user_id and i.provider = 'google' and i.provider_id = v_req.google_subject;
  if not coalesce(v_ok, false) then
    raise exception 'This Google account is no longer valid' using errcode = '22023';
  end if;
  if exists (select 1 from public.employee_google_accounts
             where revoked_at is null
               and (google_email = v_req.google_email or auth_user_id = v_req.auth_user_id or google_subject = v_req.google_subject)) then
    raise exception 'That Google account is already assigned to an employee' using errcode = '23505';
  end if;

  perform set_config('app.audit_action', 'admin_approve_request', true);
  insert into public.employees (full_name, created_by)
  values (coalesce(nullif(btrim(p_full_name), ''), nullif(btrim(v_req.display_name), ''), v_req.google_email), v_admin)
  returning id into v_emp;
  insert into public.employee_access (employee_id, role, status, approved_by, status_changed_by)
  values (v_emp, coalesce(p_role, 'employee'), 'active', v_admin, v_admin);
  insert into public.employee_google_accounts (employee_id, google_email, auth_user_id, google_subject, linked_at, created_by)
  values (v_emp, v_req.google_email, v_req.auth_user_id, v_req.google_subject, now(), v_admin);
  update public.access_requests
     set status = 'approved', resolved_at = now(), resolved_by = v_admin, employee_id = v_emp
   where id = v_req.id;
  return v_emp;
end;
$$;

-- ADMIN: dismiss a request (the person still has no access).
create or replace function public.admin_dismiss_request(p_request_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_dismiss_request', true);
  update public.access_requests
     set status = 'dismissed', resolved_at = now(), resolved_by = v_admin
   where id = p_request_id and status = 'pending';
  if not found then
    raise exception 'Request not found or already handled' using errcode = 'P0002';
  end if;
end;
$$;

-- ADMIN: activate / suspend / disable an employee. History is always kept.
create or replace function public.admin_set_status(
  p_employee_id uuid,
  p_status      public.account_status,
  p_reason      text default null
)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_employee_id = v_admin then
    raise exception 'You cannot change your own status' using errcode = '42501';
  end if;
  if p_status is null then
    raise exception 'Status is required' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_set_status', true);
  update public.employee_access
     set status = p_status,
         status_reason = nullif(btrim(p_reason), ''),
         status_changed_at = now(),
         status_changed_by = v_admin
   where employee_id = p_employee_id;
  if not found then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
end;
$$;

-- ADMIN: make someone an admin or an employee. Admins cannot change their own role,
-- so there is always at least one active admin.
create or replace function public.admin_set_role(p_employee_id uuid, p_role public.app_role)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_employee_id = v_admin then
    raise exception 'You cannot change your own role' using errcode = '42501';
  end if;
  if p_role is null then
    raise exception 'Role is required' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_set_role', true);
  update public.employee_access set role = p_role where employee_id = p_employee_id;
  if not found then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
end;
$$;

-- ADMIN: correct an employee's name.
create or replace function public.admin_update_employee(
  p_employee_id    uuid,
  p_full_name      text,
  p_preferred_name text default null
)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_update_employee', true);
  update public.employees
     set full_name = btrim(p_full_name),
         preferred_name = nullif(btrim(p_preferred_name), '')
   where id = p_employee_id;
  if not found then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
end;
$$;

-- ADMIN: move an employee to a different Google account (e.g. they lost the old one).
-- The old link is revoked (kept for history); the employee id and all records stay the same.
create or replace function public.admin_replace_google_account(p_employee_id uuid, p_new_google_email text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_email text := lower(btrim(p_new_google_email));
begin
  if p_employee_id = v_admin then
    raise exception 'You cannot replace your own Google account; ask another administrator' using errcode = '42501';
  end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
  if exists (select 1 from public.employee_google_accounts where google_email = v_email and revoked_at is null) then
    raise exception 'That Google account is already assigned to an employee' using errcode = '23505';
  end if;
  perform set_config('app.audit_action', 'admin_replace_google_account', true);
  update public.employee_google_accounts
     set revoked_at = now(), revoked_by = v_admin
   where employee_id = p_employee_id and revoked_at is null;
  insert into public.employee_google_accounts (employee_id, google_email, created_by)
  values (p_employee_id, v_email, v_admin);
end;
$$;

-- ADMIN: company settings.
create or replace function public.admin_update_company_settings(
  p_company_name   text,
  p_time_zone      text,
  p_week_starts_on smallint,
  p_currency_code  text
)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform set_config('app.audit_action', 'admin_update_company_settings', true);
  update public.company_settings
     set company_name   = btrim(p_company_name),
         time_zone      = btrim(p_time_zone),
         week_starts_on = p_week_starts_on,
         currency_code  = upper(btrim(p_currency_code)),
         updated_by     = v_admin
   where id;
end;
$$;

-- ADMIN: live security report — checks every table in the public schema.
create or replace function public.admin_security_report()
returns table (
  table_name               text,
  rls_enabled              boolean,
  anon_privileges          text,
  browser_write_privileges text,
  ok                       boolean
)
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return query
  select c.relname::text,
         c.relrowsecurity,
         coalesce((select string_agg(p, ', ') from unnest(array['SELECT','INSERT','UPDATE','DELETE']) p
                   where has_table_privilege('anon', c.oid, p)), ''),
         coalesce((select string_agg(p, ', ') from unnest(array['INSERT','UPDATE','DELETE','TRUNCATE']) p
                   where has_table_privilege('authenticated', c.oid, p)), ''),
         (c.relkind = 'v' or c.relrowsecurity)
           and not has_table_privilege('anon', c.oid, 'SELECT')
           and not has_table_privilege('authenticated', c.oid, 'INSERT')
           and not has_table_privilege('authenticated', c.oid, 'UPDATE')
           and not has_table_privilege('authenticated', c.oid, 'DELETE')
  from pg_catalog.pg_class c
  join pg_catalog.pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind in ('r', 'p', 'v')
  order by 1;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. First administrator — can ONLY be run by the project owner in the
--    Supabase SQL Editor. It is not reachable from the website or API,
--    and it refuses to run if an active administrator already exists.
-- ---------------------------------------------------------------------
create or replace function private.bootstrap_first_admin(p_google_email text, p_full_name text)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_email text := lower(btrim(p_google_email));
  v_emp   uuid;
begin
  if exists (select 1 from public.employee_access where role = 'admin' and status = 'active') then
    raise exception 'An active administrator already exists. Add more administrators from inside the app.';
  end if;
  if exists (select 1 from public.employee_google_accounts where google_email = v_email and revoked_at is null) then
    raise exception 'That Google account is already assigned to an employee.';
  end if;
  perform set_config('app.audit_action', 'bootstrap_first_admin', true);
  insert into public.employees (full_name) values (btrim(p_full_name)) returning id into v_emp;
  insert into public.employee_access (employee_id, role, status, status_reason)
  values (v_emp, 'admin', 'active', 'Initial administrator');
  insert into public.employee_google_accounts (employee_id, google_email) values (v_emp, v_email);
  return v_emp;
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Function permissions — lock everything down, then open only what the app needs
-- ---------------------------------------------------------------------
revoke all on all functions in schema public  from public, anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;

-- Helpers that RLS policies call (they only ever describe the caller themselves):
grant execute on function private.session_is_live(), private.current_employee_id(),
                          private.is_admin(), private.is_active_member()
  to authenticated;

-- RPCs callable by signed-in users (each one checks permissions itself):
grant execute on function
  public.resolve_my_access(),
  public.update_my_profile(text),
  public.admin_create_employee(text, text, public.app_role),
  public.admin_approve_request(uuid, text, public.app_role),
  public.admin_dismiss_request(uuid),
  public.admin_set_status(uuid, public.account_status, text),
  public.admin_set_role(uuid, public.app_role),
  public.admin_update_employee(uuid, text, text),
  public.admin_replace_google_account(uuid, text),
  public.admin_update_company_settings(text, text, smallint, text),
  public.admin_security_report()
  to authenticated;

-- private.bootstrap_first_admin: deliberately NOT granted to anyone (owner only).

commit;
