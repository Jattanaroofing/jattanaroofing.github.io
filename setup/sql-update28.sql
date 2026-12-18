-- =====================================================================
--  SHIFTORA — DATABASE STEP AB: work app policy + deleting old messages
--  Run AFTER steps A to AA. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Work app policy: every employee reads it once and taps "I accept"
--    (people already working too). Each acceptance keeps an exact copy of
--    the text they accepted, with the date and time. Copies can't be changed
--    or deleted. When an administrator changes the policy, it becomes a new
--    version and everyone accepts it again.
--  * Schedule and notices are deleted automatically 14 days after the job
--    day (or after a notice was sent). The number of days can be changed,
--    or it can be turned off (Admin settings -> Auto delete).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists message_auto_delete boolean not null default true;
alter table public.company_settings add column if not exists message_keep_days integer not null default 14;
alter table public.company_settings drop constraint if exists company_settings_message_keep_days_check;
alter table public.company_settings add constraint company_settings_message_keep_days_check check (message_keep_days between 1 and 3650);
alter table public.company_settings add column if not exists policy_required boolean not null default true;

-- ---------------------------------------------------------------------
-- 2. Deleting old schedule messages and notices
-- ---------------------------------------------------------------------
-- a job is deleted N days after its day (and after it was sent); a notice N days after it was sent
create or replace function private.purge_old_messages()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_n integer;
begin
  if not v_cs.message_auto_delete then return 0; end if;
  perform set_config('app.audit_action', 'auto_delete_messages', true);
  delete from public.crew_messages m
   where m.created_at < now() - make_interval(days => v_cs.message_keep_days)
     and (m.kind = 'notice' or m.work_date < private.local_date(now()) - v_cs.message_keep_days);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

create or replace function private.run_daily_cleanup()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  return jsonb_build_object('notifications', private.purge_old_notifications(), 'photos', private.auto_delete_old_photos(),
                            'messages', private.purge_old_messages());
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Work app policy: versions and accepted copies (kept for good)
-- ---------------------------------------------------------------------
create table if not exists public.employee_policies (
  id         uuid primary key default gen_random_uuid(),
  version    integer not null unique check (version >= 1),
  title      text not null check (length(btrim(title)) between 1 and 140),
  body       text not null check (length(btrim(body)) between 1 and 20000),
  created_at timestamptz not null default now(),
  created_by uuid references public.employees(id) on delete set null
);
-- employee_id has no foreign key on purpose: a copy stays even if the employee record is deleted
create table if not exists public.policy_acceptances (
  id             uuid primary key default gen_random_uuid(),
  policy_id      uuid not null references public.employee_policies(id) on delete restrict,
  employee_id    uuid not null,
  version        integer not null,
  title          text not null,
  body           text not null,
  employee_name  text not null,
  employee_email text,
  company_name   text,
  accepted_at    timestamptz not null default now(),
  device         text check (length(device) <= 300),
  unique (employee_id, policy_id)
);
create index if not exists policy_acceptances_emp_idx on public.policy_acceptances (employee_id, accepted_at desc);

-- nobody can change or delete a policy version or an accepted copy
create or replace function private.tg_policy_keep()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and tg_table_name = 'employee_policies' and new.created_by is null and old.created_by is not null
     and (to_jsonb(new) - 'created_by') = (to_jsonb(old) - 'created_by') then
    return new;   -- the administrator who wrote it was deleted
  end if;
  raise exception 'Policy versions and accepted copies are kept for good and can’t be changed or deleted' using errcode = '42501';
end;
$$;
drop trigger if exists employee_policies_keep on public.employee_policies;
create trigger employee_policies_keep before update or delete on public.employee_policies
  for each row execute function private.tg_policy_keep();
drop trigger if exists policy_acceptances_keep on public.policy_acceptances;
create trigger policy_acceptances_keep before update or delete on public.policy_acceptances
  for each row execute function private.tg_policy_keep();
drop trigger if exists audit_employee_policies on public.employee_policies;
create trigger audit_employee_policies after insert on public.employee_policies
  for each row execute function private.audit_row_change('id');
drop trigger if exists audit_policy_acceptances on public.policy_acceptances;
create trigger audit_policy_acceptances after insert on public.policy_acceptances
  for each row execute function private.audit_row_change('id');

alter table public.employee_policies enable row level security;
alter table public.policy_acceptances enable row level security;
revoke all on public.employee_policies, public.policy_acceptances from anon, authenticated;
-- read through the functions below only

-- the first version. {company} and {contact} are filled in with the company's name and phone (or email)
create or replace function private.default_policy_body()
returns text
language sql immutable set search_path = ''
as $$
  select '{company} uses the Shiftora app to run our jobs. It records:' || E'\n'
      || '- your clock-in, clock-out and lunch times, and your location when you tap those buttons' || E'\n'
      || '- your answers to the safety checklist, and where and when you completed it' || E'\n'
      || '- when work messages (schedules and notices) are delivered, opened and confirmed' || E'\n'
      || '- receipts, job photos and time off requests you send' || E'\n\n'
      || 'We use this only for payroll, job safety, scheduling and job records. Location is not tracked at any other time. '
      || 'Only management can see this information.' || E'\n\n'
      || 'To see what''s recorded about you, ask {contact}.';
$$;
insert into public.employee_policies (version, title, body)
select 1, 'Shiftora work app: what it records', private.default_policy_body()
 where not exists (select 1 from public.employee_policies);

-- the text as employees read it (and as it's kept in their copy)
create or replace function private.render_policy(p_text text)
returns text
language sql stable security definer set search_path = ''
as $$
  select replace(replace(p_text, '{company}', c.company_name),
                 '{contact}', 'the office' || coalesce(' (' || coalesce(nullif(btrim(c.contact_phone), ''), nullif(btrim(c.contact_email), '')) || ')', ''))
    from public.company_settings c where c.id;
$$;

create or replace function private.current_policy()
returns public.employee_policies
language sql stable security definer set search_path = ''
as $$ select * from public.employee_policies order by version desc limit 1; $$;

create or replace function private.policy_json(p public.employee_policies)
returns jsonb
language sql stable security definer set search_path = ''
as $$ select case when p.id is null then null else jsonb_build_object('id', p.id, 'version', p.version, 'title', private.render_policy(p.title),
         'body', private.render_policy(p.body), 'source_title', p.title, 'source_body', p.body, 'created_at', p.created_at) end; $$;

-- employees: do I still have to accept it?
create or replace function public.my_policy_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_me   uuid := private.require_member();
  v_p    public.employee_policies := private.current_policy();
  v_role public.app_role := (select role from public.employee_access where employee_id = v_me);
  v_acc  public.policy_acceptances;
  v_last public.policy_acceptances;
begin
  select * into v_acc from public.policy_acceptances where employee_id = v_me and policy_id = v_p.id;
  select * into v_last from public.policy_acceptances where employee_id = v_me order by accepted_at desc limit 1;
  return jsonb_build_object(
    'required', (select policy_required from public.company_settings where id) and coalesce(v_role::text, '') <> 'admin' and v_p.id is not null,
    'policy', private.policy_json(v_p),
    'accepted_at', v_acc.accepted_at,
    'changed', v_acc.id is null and v_last.id is not null,
    'last', case when v_last.id is null then null else jsonb_build_object('version', v_last.version, 'accepted_at', v_last.accepted_at) end);
end;
$$;

create or replace function public.accept_policy(p_policy_id uuid, p_device text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me  uuid := private.require_member();
  v_p   public.employee_policies := private.current_policy();
  v_row public.policy_acceptances;
begin
  if p_policy_id is distinct from v_p.id then
    raise exception 'The policy was just changed. Please read the new version.' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'accept_policy', true);
  insert into public.policy_acceptances (policy_id, employee_id, version, title, body, employee_name, employee_email, company_name, device)
  select v_p.id, v_me, v_p.version, private.render_policy(v_p.title), private.render_policy(v_p.body), e.full_name,
         (select g.google_email from public.employee_google_accounts g where g.employee_id = v_me and g.revoked_at is null order by g.created_at desc limit 1),
         (select company_name from public.company_settings where id), left(nullif(btrim(p_device), ''), 300)
    from public.employees e where e.id = v_me
  on conflict (employee_id, policy_id) do nothing;
  select * into v_row from public.policy_acceptances where employee_id = v_me and policy_id = v_p.id;
  return jsonb_build_object('id', v_row.id, 'version', v_row.version, 'accepted_at', v_row.accepted_at);
end;
$$;

-- employees: the copies they accepted
create or replace function public.my_policy_copies()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(a) - 'device' order by a.accepted_at desc), '[]'::jsonb)
    from public.policy_acceptances a where a.employee_id = private.require_member();
$$;

-- administrators: who accepted what
create or replace function public.admin_policy_overview()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_p public.employee_policies := private.current_policy();
begin
  return jsonb_build_object(
    'required', (select policy_required from public.company_settings where id),
    'policy', private.policy_json(v_p),
    'versions', (select count(*) from public.employee_policies),
    'people', coalesce((select jsonb_agg(jsonb_build_object(
        'employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'role', a.role, 'status', a.status,
        'accepted_at', (select x.accepted_at from public.policy_acceptances x where x.employee_id = e.id and x.policy_id = v_p.id),
        'last_version', (select x.version from public.policy_acceptances x where x.employee_id = e.id order by x.accepted_at desc limit 1),
        'last_accepted_at', (select max(x.accepted_at) from public.policy_acceptances x where x.employee_id = e.id),
        'copies', (select count(*) from public.policy_acceptances x where x.employee_id = e.id))
        order by coalesce(e.display_name, e.full_name))
      from public.employees e join public.employee_access a on a.employee_id = e.id), '[]'::jsonb));
end;
$$;

create or replace function public.admin_policy_copies(p_employee uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(to_jsonb(a) order by a.accepted_at desc)
                     from public.policy_acceptances a where a.employee_id = p_employee), '[]'::jsonb);
end;
$$;

-- a changed policy is a new version: everyone accepts it again
create or replace function public.admin_save_policy(p_title text, p_body text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_p     public.employee_policies := private.current_policy();
  v_title text := btrim(coalesce(p_title, ''));
  v_body  text := btrim(coalesce(p_body, ''));
  v_new   public.employee_policies;
begin
  if v_title = '' then raise exception 'Write a title' using errcode = '22023'; end if;
  if length(v_title) > 140 then raise exception 'The title is too long (140 characters at most)' using errcode = '22023'; end if;
  if v_body = '' then raise exception 'Write the policy text' using errcode = '22023'; end if;
  if length(v_body) > 20000 then raise exception 'The policy is too long (20,000 characters at most)' using errcode = '22023'; end if;
  if v_p.id is not null and v_p.title = v_title and v_p.body = v_body then
    return private.policy_json(v_p) || jsonb_build_object('unchanged', true);
  end if;
  perform set_config('app.audit_action', 'admin_save_policy', true);
  insert into public.employee_policies (version, title, body, created_by)
  values (coalesce(v_p.version, 0) + 1, v_title, v_body, v_admin)
  returning * into v_new;
  return private.policy_json(v_new);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Settings: the new keys
-- ---------------------------------------------------------------------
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
    'safety_checklist_enabled', 'safety_checklist_mode',
    'message_auto_delete', 'message_keep_days', 'policy_required'];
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
  if p ?| array['message_keep_days', 'message_auto_delete'] then perform private.purge_old_messages(); end if;
  if p ?| array['backup_auto_delete', 'backup_keep_days'] then perform private.drive_kick(jsonb_build_object('action', 'prune')); end if;
  if p ? 'safety_checklist_enabled' and not coalesce(v_was_safety, false)
     and (select safety_checklist_enabled from public.company_settings where id) then
    update public.company_settings set safety_checklist_since = now() where id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.purge_old_messages(), private.run_daily_cleanup(), private.tg_policy_keep(), private.default_policy_body(),
  private.current_policy(), private.policy_json(public.employee_policies), private.render_policy(text)
  from public, anon, authenticated;
revoke all on function public.my_policy_status(), public.accept_policy(uuid, text), public.my_policy_copies(),
  public.admin_policy_overview(), public.admin_policy_copies(uuid), public.admin_save_policy(text, text),
  public.admin_update_settings(jsonb)
  from public, anon, authenticated;
grant execute on function public.my_policy_status(), public.accept_policy(uuid, text), public.my_policy_copies(),
  public.admin_policy_overview(), public.admin_policy_copies(uuid), public.admin_save_policy(text, text),
  public.admin_update_settings(jsonb)
  to authenticated;

commit;
