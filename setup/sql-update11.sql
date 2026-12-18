-- =====================================================================
--  SHIFTORA — DATABASE STEP K: Trash, instant backups, photos in Google Drive
--  Run AFTER steps A to J. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds:
--    * Trash: everything an administrator deletes can be restored for 7 days
--      (changeable in Admin settings), then it is emptied automatically
--      (photo files too);
--    * every change is backed up to Google Drive at once (the database itself
--      asks for the backup, so nothing waits for a phone). Older backup files
--      are thinned out: all from the last 2 days, one a day for 60 days, then
--      one a month;
--    * job photos are copied to Google Drive straight away. By default the
--      full photo then lives only in Google Drive (small previews stay in
--      Supabase); Admin settings can keep them in Supabase instead;
--    * photo groups and photos are now part of the backups.
--
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings and columns
-- ---------------------------------------------------------------------
alter table public.company_settings
  add column if not exists photo_storage text not null default 'drive',
  add column if not exists trash_days    integer not null default 7;
alter table public.company_settings drop constraint if exists company_settings_photo_storage_check;
alter table public.company_settings add constraint company_settings_photo_storage_check check (photo_storage in ('drive', 'supabase'));
alter table public.company_settings drop constraint if exists company_settings_trash_days_check;
alter table public.company_settings add constraint company_settings_trash_days_check check (trash_days between 1 and 365);

alter table public.job_photos
  add column if not exists drive_file_id    text,
  add column if not exists drive_synced_at  timestamptz,
  add column if not exists full_in_storage  boolean not null default true,
  add column if not exists drive_error      text,
  add column if not exists drive_folder_ok  boolean not null default true,
  add column if not exists sync_claimed_at  timestamptz;
alter table public.photo_groups
  add column if not exists drive_folder_id   text,
  add column if not exists drive_folder_name text;
alter table private.backup_config add column if not exists photos_folder_id text;
alter table public.backup_runs add column if not exists pruned_at timestamptz;
alter table public.delete_actions
  add column if not exists restored_at timestamptz,
  add column if not exists restored_by uuid,
  add column if not exists purged_at   timestamptz;
alter table public.deleted_shifts
  add column if not exists restored_at timestamptz,
  add column if not exists restored_by uuid,
  add column if not exists purged_at   timestamptz;
create table if not exists private.drive_trash (
  file_id  text primary key,
  added_at timestamptz not null default now()
);

-- photo groups and photos are recorded in the history (so backups notice them) and included in backups
drop trigger if exists photo_groups_audit on public.photo_groups;
create trigger photo_groups_audit after insert or update or delete on public.photo_groups for each row execute function private.audit_row_change('id');
drop trigger if exists job_photos_audit on public.job_photos;
create trigger job_photos_audit after insert or update or delete on public.job_photos for each row execute function private.audit_row_change('id');

create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['delete_actions', 'deleted_records', 'employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'deleted_shifts', 'shifts', 'shift_breaks', 'hour_submissions',
               'reports', 'report_snapshots', 'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log',
               'restore_runs', 'audit_log', 'company_logo', 'photo_groups', 'job_photos'];
$$;

-- ---------------------------------------------------------------------
-- 2. Saved copies of deleted items: Trash may restore or empty them
-- ---------------------------------------------------------------------
create or replace function private.block_changes()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if current_setting('timeclock.trash', true) = 'on' then
    if tg_op = 'DELETE' and tg_table_name in ('deleted_records', 'deleted_shifts') then
      return old;   -- restored from Trash: the item is back, so its "deleted" copy goes
    end if;
    if tg_op = 'UPDATE' and tg_table_name = 'deleted_records'
       and (to_jsonb(new) - 'data') = (to_jsonb(old) - 'data') and (to_jsonb(new) -> 'data') = '{}'::jsonb then
      return new;   -- Trash emptied: the copy goes, the "deleted" marker stays
    end if;
    if tg_op = 'UPDATE' and tg_table_name = 'deleted_shifts'
       and (to_jsonb(new) - 'shift' - 'breaks' - 'revisions' - 'purged_at') = (to_jsonb(old) - 'shift' - 'breaks' - 'revisions' - 'purged_at') then
      return new;
    end if;
    if tg_op = 'UPDATE' and tg_table_name = 'delete_actions'
       and (to_jsonb(new) - 'restored_at' - 'restored_by' - 'purged_at') = (to_jsonb(old) - 'restored_at' - 'restored_by' - 'purged_at') then
      return new;
    end if;
  end if;
  if current_setting('timeclock.clearing_history', true) = 'on' then
    if tg_op = 'DELETE' and tg_table_name in ('export_log', 'restore_runs') then
      return old;
    end if;
    if tg_op = 'UPDATE' and tg_table_name = 'deleted_records'
       and (to_jsonb(new) - 'data') = (to_jsonb(old) - 'data') and (to_jsonb(new) -> 'data') = '{}'::jsonb then
      return new;
    end if;
    if tg_op = 'UPDATE' and tg_table_name = 'deleted_shifts'
       and (to_jsonb(new) - 'shift' - 'breaks' - 'revisions') = (to_jsonb(old) - 'shift' - 'breaks' - 'revisions') then
      return new;
    end if;
  end if;
  if tg_op = 'DELETE' then
    if current_setting('timeclock.admin_delete', true) = 'on'
       and tg_table_name not in ('delete_actions', 'deleted_records', 'export_log', 'restore_runs') then
      return old;
    end if;
    if tg_table_name in ('shifts', 'shift_breaks', 'shift_revisions') and current_setting('timeclock.deleting_shift', true) = 'on' then
      return old;
    end if;
  elsif tg_op = 'UPDATE' and tg_table_name = 'shift_revisions' and current_setting('timeclock.admin_delete', true) = 'on'
        and (to_jsonb(new) - 'correction_request_id') = (to_jsonb(old) - 'correction_request_id') then
    return new;
  elsif tg_op = 'UPDATE' and tg_table_name = 'delete_actions' and (to_jsonb(old) -> 'summary') = '{}'::jsonb
        and (to_jsonb(new) - 'summary') = (to_jsonb(old) - 'summary') then
    return new;
  end if;
  raise exception '% records cannot be changed or deleted', tg_table_name using errcode = '42501';
end;
$$;

-- Puts one saved row back into its table (all columns, the same id)
create or replace function private.trash_insert(p_tbl text, p_row jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cols text;
begin
  select string_agg(format('%I', a.attname), ', ' order by a.attnum) into v_cols
    from pg_catalog.pg_attribute a
   where a.attrelid = ('public.' || p_tbl)::regclass and a.attnum > 0 and not a.attisdropped and a.attgenerated = '';
  execute format('insert into public.%I (%s) overriding system value select %s from jsonb_populate_record(null::public.%I, $1)',
                 p_tbl, v_cols, v_cols, p_tbl) using p_row;
end;
$$;

-- Puts rows back in an order that respects links between them (a few passes, like a backup restore)
create or replace function private.trash_insert_all(p_rows jsonb)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_pending jsonb := p_rows;
  v_next    jsonb;
  v_row     jsonb;
  v_n       integer := 0;
  v_err     text;
begin
  for v_pass in 1..4 loop
    exit when jsonb_array_length(v_pending) = 0;
    v_next := '[]'::jsonb;
    for v_row in select value from jsonb_array_elements(v_pending) loop
      begin
        perform private.trash_insert(v_row ->> 't', v_row -> 'd');
        v_n := v_n + 1;
      exception when others then
        v_next := v_next || jsonb_build_array(v_row || jsonb_build_object('e', sqlerrm));
      end;
    end loop;
    v_pending := (select coalesce(jsonb_agg(value - 'e'), '[]'::jsonb) from jsonb_array_elements(v_next));
    if v_pass = 4 and jsonb_array_length(v_next) > 0 then
      v_err := v_next -> 0 ->> 'e';
      v_err := case when v_err like '%no_overlap%' then 'it overlaps a shift that was added for the same person since it was deleted'
                    when v_err like '%duplicate key%' then 'something with the same details was added again since it was deleted'
                    when v_err like '%foreign key%' then 'something it belongs to (such as the employee or site) is gone'
                    else v_err end;
      raise exception 'This can’t be restored: %.', v_err using errcode = 'P0001';
    end if;
  end loop;
  return v_n;
end;
$$;

create or replace function private.restore_deleted_shift(p_id uuid, p_admin uuid)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v public.deleted_shifts;
  v_rows jsonb;
  v_n integer;
begin
  select * into v from public.deleted_shifts where id = p_id for update;
  if not found or v.restored_at is not null then raise exception 'That shift is no longer in the Trash' using errcode = 'P0001'; end if;
  if v.purged_at is not null or v.shift = '{}'::jsonb then raise exception 'That shift was emptied from the Trash and can’t be restored' using errcode = 'P0001'; end if;
  if exists (select 1 from public.shifts where id = p_id) then raise exception 'That shift is already back' using errcode = 'P0001'; end if;
  v_rows := jsonb_build_array(jsonb_build_object('t', 'shifts', 'd', v.shift))
         || coalesce((select jsonb_agg(jsonb_build_object('t', 'shift_breaks', 'd', b)) from jsonb_array_elements(v.breaks) b), '[]'::jsonb)
         || coalesce((select jsonb_agg(jsonb_build_object('t', 'shift_revisions', 'd', r)) from jsonb_array_elements(v.revisions) r), '[]'::jsonb);
  v_n := private.trash_insert_all(v_rows);
  perform private.flag_reports_changed((v.shift ->> 'work_group_id')::uuid);
  perform set_config('timeclock.trash', 'on', true);
  delete from public.deleted_shifts where id = p_id;
  perform set_config('timeclock.trash', 'off', true);
  return v_n;
end;
$$;

-- Empties Trash items: older than the setting (automatic), one item, or everything. Photo files are queued for removal.
create or replace function private.trash_purge(p_kind text default null, p_id uuid default null, p_all boolean default false)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cut timestamptz := now() - make_interval(days => (private.settings()).trash_days);
  v_ids uuid[];
  v_sids uuid[];
  v_n integer := 0;
begin
  select coalesce(array_agg(a.id), '{}') into v_ids from public.delete_actions a
   where a.purged_at is null and a.restored_at is null and a.action <> 'clear_history'
     and (p_all or (p_kind = 'action' and a.id = p_id) or (p_kind is null and not p_all and a.deleted_at < v_cut));
  select coalesce(array_agg(s.id), '{}') into v_sids from public.deleted_shifts s
   where s.purged_at is null and s.restored_at is null
     and (p_all or (p_kind = 'shift' and s.id = p_id)
          or (p_kind = 'action' and exists (select 1 from public.delete_actions a where a.id = p_id and a.deleted_at = s.deleted_at))
          or (p_kind is null and not p_all and s.deleted_at < v_cut));
  if cardinality(v_ids) = 0 and cardinality(v_sids) = 0 then return 0; end if;
  -- photo files of deleted photos are removed for good (Supabase and Google Drive)
  insert into private.photo_trash (path)
  select p from public.deleted_records d, lateral (values (d.data ->> 'storage_path'), (d.data ->> 'thumb_path')) x(p)
   where d.action_id = any (v_ids) and d.table_name = 'job_photos' and p is not null
  on conflict do nothing;
  insert into private.drive_trash (file_id)
  select d.data ->> 'drive_file_id' from public.deleted_records d
   where d.action_id = any (v_ids) and d.table_name = 'job_photos' and d.data ->> 'drive_file_id' is not null
  on conflict do nothing;
  perform set_config('timeclock.trash', 'on', true);
  update public.deleted_records set data = '{}'::jsonb where action_id = any (v_ids) and data <> '{}'::jsonb;
  update public.delete_actions set purged_at = now() where id = any (v_ids);
  update public.deleted_shifts set shift = '{}'::jsonb, breaks = '[]'::jsonb, revisions = '[]'::jsonb, purged_at = now() where id = any (v_sids);
  perform set_config('timeclock.trash', 'off', true);
  v_n := cardinality(v_ids) + cardinality(v_sids);
  perform private.drive_kick(jsonb_build_object('action', 'cleanup'));
  return v_n;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. The Trash page (administrators)
-- ---------------------------------------------------------------------
create or replace function public.admin_trash()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_days  integer := (private.settings()).trash_days;
begin
  perform private.trash_purge();   -- anything older than the setting is emptied first
  return jsonb_build_object('trash_days', v_days, 'items', coalesce((
    select jsonb_agg(x order by x.deleted_at desc) from (
      select 'action' as kind, a.id, a.action, coalesce(a.label, a.action) as label, a.reason, a.deleted_at,
             a.deleted_at + make_interval(days => v_days) as empties_at,
             coalesce((select coalesce(e.display_name, e.full_name) from public.employees e where e.id = a.deleted_by), 'An administrator') as deleted_by_name,
             a.employee_id,
             coalesce((select coalesce(e.display_name, e.full_name) from public.employees e where e.id = a.employee_id),
                      (select d.data ->> 'full_name' from public.deleted_records d where d.action_id = a.id and d.table_name = 'employees' limit 1)) as employee_name,
             (select jsonb_object_agg(t, n) from (select d.table_name t, count(*) n from public.deleted_records d
                                                   where d.action_id = a.id and d.data <> '{}'::jsonb group by d.table_name) c) as counts,
             (select count(*) from public.deleted_shifts s where s.deleted_at = a.deleted_at and s.restored_at is null and s.purged_at is null) as shifts
        from public.delete_actions a
       where a.restored_at is null and a.purged_at is null and a.action <> 'clear_history'
         and (exists (select 1 from public.deleted_records d where d.action_id = a.id and d.data <> '{}'::jsonb)
              or exists (select 1 from public.deleted_shifts s where s.deleted_at = a.deleted_at and s.purged_at is null and s.restored_at is null))
      union all
      select 'shift', s.id, 'shift', coalesce('Shift ' || to_char(s.work_date, 'Mon DD, YYYY') || coalesce(' · ' || s.worksite_label, ''), 'Shift'),
             s.reason, s.deleted_at, s.deleted_at + make_interval(days => v_days),
             coalesce((select coalesce(e.display_name, e.full_name) from public.employees e where e.id = s.deleted_by), 'An administrator'),
             s.employee_id,
             (select coalesce(e.display_name, e.full_name) from public.employees e where e.id = s.employee_id),
             jsonb_build_object('minutes', s.net_minutes), 0
        from public.deleted_shifts s
       where s.restored_at is null and s.purged_at is null and s.shift <> '{}'::jsonb
         and not exists (select 1 from public.delete_actions a where a.deleted_at = s.deleted_at)
    ) x), '[]'::jsonb));
end;
$$;

create or replace function public.admin_restore_from_trash(p_kind text, p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_act   public.delete_actions;
  v_rows  jsonb;
  v_n     integer := 0;
  v_sid   uuid;
  v_order text[] := private.backup_tables();
begin
  perform set_config('app.audit_action', 'admin_restore_from_trash', true);
  if p_kind = 'shift' then
    v_n := private.restore_deleted_shift(p_id, v_admin);
    perform private.drive_kick(jsonb_build_object('trigger', 'auto_change'));
    return jsonb_build_object('restored', v_n);
  end if;
  if p_kind <> 'action' then raise exception 'Unknown Trash item' using errcode = '22023'; end if;
  select * into v_act from public.delete_actions where id = p_id for update;
  if not found or v_act.restored_at is not null then raise exception 'That item is no longer in the Trash' using errcode = 'P0001'; end if;
  if v_act.action = 'clear_history' then raise exception 'Cleared history can’t be restored' using errcode = 'P0001'; end if;
  if v_act.purged_at is not null then raise exception 'That item was emptied from the Trash and can’t be restored' using errcode = 'P0001'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('t', d.table_name, 'd', d.data)
                  order by coalesce(array_position(v_order, d.table_name), 99), d.deleted_at, d.id), '[]'::jsonb)
    into v_rows from public.deleted_records d where d.action_id = p_id and d.data <> '{}'::jsonb;
  if jsonb_array_length(v_rows) > 0 then v_n := private.trash_insert_all(v_rows); end if;
  -- shifts deleted in the same moment (with their report, site or employee) come back too
  for v_sid in select s.id from public.deleted_shifts s
                where s.deleted_at = v_act.deleted_at and s.restored_at is null and s.purged_at is null and s.shift <> '{}'::jsonb
                order by s.clock_in_at loop
    v_n := v_n + private.restore_deleted_shift(v_sid, v_admin);
  end loop;
  -- reports and submitted hours stay consistent with what came back
  perform private.flag_reports_changed((d.data ->> 'work_group_id')::uuid)
     from public.deleted_records d where d.action_id = p_id and d.table_name = 'shifts';
  perform set_config('timeclock.trash', 'on', true);
  delete from public.deleted_records where action_id = p_id;
  update public.delete_actions set restored_at = now(), restored_by = v_admin where id = p_id;
  perform set_config('timeclock.trash', 'off', true);
  perform private.drive_kick(jsonb_build_object('action', 'photos'));
  return jsonb_build_object('restored', v_n, 'label', v_act.label);
end;
$$;

create or replace function public.admin_trash_delete_forever(p_kind text, p_id uuid)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_kind not in ('action', 'shift') then raise exception 'Unknown Trash item' using errcode = '22023'; end if;
  return private.trash_purge(p_kind, p_id, false);
end;
$$;

create or replace function public.admin_empty_trash()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return private.trash_purge(null, null, true);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Photos: deleting goes to the Trash (files stay until the Trash is emptied)
-- ---------------------------------------------------------------------
drop function if exists public.admin_delete_photos(uuid[]);
drop function if exists public.admin_delete_photo_group(uuid);

create or replace function public.admin_delete_photos(p_photo_ids uuid[], p_request_id uuid default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_req    uuid := coalesce(p_request_id, gen_random_uuid());
  v_prev   jsonb;
  v_groups uuid[];
  v_n      integer;
  v_g      integer;
  v_label  text;
begin
  select array_agg(distinct group_id), count(*) into v_groups, v_n from public.job_photos where id = any (coalesce(p_photo_ids, '{}'));
  select string_agg(distinct g.label, ', ') into v_label from public.photo_groups g where g.id = any (coalesce(v_groups, '{}'));
  v_prev := private.begin_delete(v_req, 'photos', array_to_string(p_photo_ids, ','), null,
                                 format('%s photo%s · %s', v_n, case when v_n = 1 then '' else 's' end, coalesce(v_label, 'Snapora')), null);
  if v_prev is not null then return v_prev; end if;
  perform private.purge(v_req, 'job_photos', format('t.id = any (%L::uuid[])', p_photo_ids));
  -- a group left without photos goes to the Trash with them
  v_g := private.purge(v_req, 'photo_groups', format('t.id = any (%L::uuid[]) and not exists (select 1 from public.job_photos p where p.group_id = t.id)', coalesce(v_groups, '{}')));
  return private.end_delete(v_req, jsonb_build_object('deleted', v_n, 'groups', v_g, 'paths', '[]'::jsonb));
end;
$$;

create or replace function public.admin_delete_photo_group(p_group_id uuid, p_request_id uuid default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_req   uuid := coalesce(p_request_id, gen_random_uuid());
  v_prev  jsonb;
  v_g     public.photo_groups;
  v_n     integer;
begin
  select * into v_g from public.photo_groups where id = p_group_id;
  if not found then
    perform private.require_admin();
    raise exception 'Photo group not found' using errcode = '22023';
  end if;
  v_prev := private.begin_delete(v_req, 'photo_group', p_group_id::text, null, 'Photo group · ' || v_g.label, null);
  if v_prev is not null then return v_prev; end if;
  v_n := private.purge(v_req, 'job_photos', format('t.group_id = %L', p_group_id));
  perform private.purge(v_req, 'photo_groups', format('t.id = %L', p_group_id));
  return private.end_delete(v_req, jsonb_build_object('deleted', v_n, 'paths', '[]'::jsonb));
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Asking the drive-backup function to work (instant backups, photo copies, clean-up)
-- ---------------------------------------------------------------------
create or replace function private.drive_kick(p_body jsonb)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cfg private.backup_config;
begin
  select * into v_cfg from private.backup_config where id;
  if v_cfg.function_url is null or v_cfg.drive_refresh_token is null or to_regproc('net.http_post') is null then return; end if;
  begin
    perform net.http_post(
      url := v_cfg.function_url,
      body := p_body,
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-token', v_cfg.cron_token, 'apikey', coalesce(v_cfg.function_apikey, '')),
      timeout_milliseconds := 120000);
  exception when others then
    raise warning 'Backup request not sent: %', sqlerrm;
  end;
end;
$$;

-- Every recorded change asks for a backup right away (once per change, after it is saved)
create or replace function private.tg_backup_now()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if current_setting('timeclock.backup_asked', true) = 'on' then return null; end if;
  perform set_config('timeclock.backup_asked', 'on', true);
  if (private.settings()).backups_enabled then
    perform private.drive_kick(jsonb_build_object('trigger', 'auto_change'));
  end if;
  return null;
end;
$$;
drop trigger if exists audit_log_backup_now on public.audit_log;
create trigger audit_log_backup_now after insert on public.audit_log for each statement execute function private.tg_backup_now();

-- the 5-minute safety net (if the schedule is set up) also moves photos and empties old Trash items
create or replace function private.request_backup_if_needed()
returns text
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs      public.company_settings := private.settings();
  v_cfg     private.backup_config;
  v_last    public.backup_runs;
  v_attempt timestamptz;
  v_trigger text;
begin
  perform private.trash_purge();
  select * into v_cfg from private.backup_config where id;
  if v_cfg.drive_refresh_token is null or v_cfg.function_url is null then return 'not connected'; end if;
  if exists (select 1 from public.job_photos where drive_file_id is null or not drive_folder_ok
             or (v_cs.photo_storage = 'drive' and full_in_storage) or (v_cs.photo_storage = 'supabase' and not full_in_storage))
     or exists (select 1 from private.photo_trash) or exists (select 1 from private.drive_trash) then
    perform private.drive_kick(jsonb_build_object('action', 'photos'));
  end if;
  if not v_cs.backups_enabled then return 'disabled'; end if;
  if exists (select 1 from public.backup_runs where status = 'running' and started_at > now() - interval '15 minutes') then
    return 'running';
  end if;
  select * into v_last from public.backup_runs where status = 'succeeded' order by finished_at desc limit 1;
  select max(started_at) into v_attempt from public.backup_runs where trigger <> 'manual';
  if private.data_version() > coalesce(v_last.data_version, 0)
     and (v_attempt is null or v_attempt < now() - make_interval(mins => v_cs.backup_after_change_minutes)) then
    v_trigger := 'auto_change';
  elsif (v_last.id is null or v_last.finished_at < now() - interval '23 hours')
     and extract(hour from now() at time zone v_cs.time_zone) >= v_cs.backup_daily_hour
     and (v_attempt is null or v_attempt < now() - interval '1 hour') then
    v_trigger := 'scheduled';
  else
    return 'nothing to do';
  end if;
  perform private.drive_kick(jsonb_build_object('trigger', v_trigger));
  return v_trigger;
end;
$$;

-- ---------------------------------------------------------------------
-- 6. For the drive-backup function only (project secret key)
-- ---------------------------------------------------------------------
create or replace function public.svc_check_cron_token(p_token text)
returns boolean
language sql stable security definer set search_path = ''
as $$ select p_token is not null and p_token = (select cron_token from private.backup_config where id); $$;

-- after a successful backup: is there newer data to back up again?
create or replace function public.svc_backup_behind()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select (private.settings()).backups_enabled
     and private.data_version() > coalesce((select data_version from public.backup_runs where status = 'succeeded' order by finished_at desc limit 1), 0);
$$;

-- backup files that can be thinned out: keep everything from the last 2 days, the newest of each day for 60 days,
-- the newest of each month after that, and always the newest backup
create or replace function public.svc_backup_prune_list()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  with r as (
    select b.id, b.drive_file_id, b.finished_at,
           row_number() over (order by b.finished_at desc) as newest,
           row_number() over (partition by (b.finished_at at time zone (private.settings()).time_zone)::date order by b.finished_at desc) as day_rank,
           row_number() over (partition by date_trunc('month', b.finished_at at time zone (private.settings()).time_zone) order by b.finished_at desc) as month_rank
      from public.backup_runs b
     where b.status = 'succeeded' and b.drive_file_id is not null and b.pruned_at is null)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'drive_file_id', drive_file_id)), '[]'::jsonb)
    from r
   where newest > 1
     and finished_at < now() - interval '2 days'
     and not (day_rank = 1 and finished_at >= now() - interval '60 days')
     and not (month_rank = 1);
$$;

create or replace function public.svc_backup_mark_pruned(p_ids uuid[])
returns void
language sql volatile security definer set search_path = ''
as $$ update public.backup_runs set pruned_at = now() where id = any (coalesce(p_ids, '{}')); $$;

-- photos that need copying to Drive, moving between Drive folders, or moving between Supabase and Drive
create or replace function public.svc_photo_sync_batch(p_limit integer default 8)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_items jsonb;
begin
  with c as (
    select p.id from public.job_photos p
     where (p.sync_claimed_at is null or p.sync_claimed_at < now() - interval '3 minutes')
       and (p.drive_file_id is null or not p.drive_folder_ok
            or (v_cs.photo_storage = 'drive' and p.full_in_storage)
            or (v_cs.photo_storage = 'supabase' and not p.full_in_storage))
       and (p.drive_error is null or p.drive_synced_at is null or p.drive_synced_at < now() - interval '10 minutes')
     order by p.uploaded_at
     limit greatest(1, least(coalesce(p_limit, 8), 25))
     for update skip locked
  ), u as (
    update public.job_photos p set sync_claimed_at = now() from c where p.id = c.id returning p.*
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'storage_path', u.storage_path, 'thumb_path', u.thumb_path,
           'drive_file_id', u.drive_file_id, 'full_in_storage', u.full_in_storage, 'drive_folder_ok', u.drive_folder_ok,
           'taken_at', u.taken_at, 'taken_by_name', u.taken_by_name, 'street', u.street, 'locality', u.locality, 'note', u.note,
           'group_id', g.id, 'group_label', g.label, 'group_folder_id', g.drive_folder_id, 'group_folder_name', g.drive_folder_name)), '[]'::jsonb)
    into v_items
    from u join public.photo_groups g on g.id = u.group_id;
  return jsonb_build_object('mode', v_cs.photo_storage, 'company', v_cs.company_name,
    'photos_folder_id', (select photos_folder_id from private.backup_config where id),
    'items', v_items,
    'renames', coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'label', g.label, 'folder_id', g.drive_folder_id))
                           from public.photo_groups g where g.drive_folder_id is not null and g.drive_folder_name is distinct from g.label), '[]'::jsonb));
end;
$$;

create or replace function public.svc_photo_set_photos_folder(p_folder_id text)
returns void
language sql volatile security definer set search_path = ''
as $$ update private.backup_config set photos_folder_id = p_folder_id where id; $$;

create or replace function public.svc_photo_set_group_folder(p_group_id uuid, p_folder_id text, p_name text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform set_config('app.audit_action', 'photo_drive_sync', true);
  update public.photo_groups set drive_folder_id = p_folder_id, drive_folder_name = p_name where id = p_group_id;
end;
$$;

create or replace function public.svc_photo_mark(p_photo_id uuid, p_drive_file_id text, p_full_in_storage boolean, p_folder_ok boolean, p_error text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform set_config('app.audit_action', 'photo_drive_sync', true);
  update public.job_photos
     set drive_file_id = coalesce(p_drive_file_id, drive_file_id),
         drive_synced_at = now(),
         full_in_storage = coalesce(p_full_in_storage, full_in_storage),
         drive_folder_ok = coalesce(p_folder_ok, drive_folder_ok),
         drive_error = left(p_error, 300),
         sync_claimed_at = null
   where id = p_photo_id;
end;
$$;

-- files of photos emptied from the Trash, to remove from Supabase Storage and Google Drive
create or replace function public.svc_files_to_remove()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'storage', coalesce((select jsonb_agg(path) from (select path from private.photo_trash order by deleted_at limit 200) x), '[]'::jsonb),
    'drive', coalesce((select jsonb_agg(file_id) from (select file_id from private.drive_trash order by added_at limit 100) y), '[]'::jsonb));
$$;
create or replace function public.svc_files_removed(p_paths text[], p_drive_ids text[])
returns void
language sql volatile security definer set search_path = ''
as $$
  delete from private.photo_trash where path = any (coalesce(p_paths, '{}'));
  delete from private.drive_trash where file_id = any (coalesce(p_drive_ids, '{}'));
$$;

-- a person viewing a full-size photo kept in Google Drive: may they see it, and where is it?
create or replace function public.photo_for_viewer(p_photo_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v public.job_photos;
begin
  if not private.is_active_member() then raise exception 'Not signed in' using errcode = '42501'; end if;
  select * into v from public.job_photos where id = p_photo_id;
  if not found or not (private.can_see_all_photos() or v.taken_by = private.current_employee_id()) then
    raise exception 'Photo not found' using errcode = 'P0002';
  end if;
  return jsonb_build_object('id', v.id, 'drive_file_id', v.drive_file_id, 'full_in_storage', v.full_in_storage, 'storage_path', v.storage_path);
end;
$$;

-- what the Snapora page shows administrators about where photos are
create or replace function public.my_photo_access()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('see_all', private.can_see_all_photos(), 'admin', private.is_admin(),
    'mode', (private.settings()).photo_storage,
    'drive_connected', case when private.is_admin() then (select drive_refresh_token is not null from private.backup_config where id) end,
    'total_bytes', case when private.is_admin() then (select coalesce(sum(size_bytes), 0) from public.job_photos) end,
    'total_photos', case when private.is_admin() then (select count(*) from public.job_photos) end,
    'in_drive', case when private.is_admin() then (select count(*) from public.job_photos where drive_file_id is not null) end,
    'waiting', case when private.is_admin() then (select count(*) from public.job_photos where drive_file_id is null) end,
    'drive_errors', case when private.is_admin() then (select count(*) from public.job_photos where drive_error is not null) end);
$$;

-- renaming or moving photos also tidies the Drive folders
create or replace function private.tg_photo_drive_tidy()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_table_name = 'job_photos' and new.group_id is distinct from old.group_id and new.drive_file_id is not null then
    new.drive_folder_ok := false;
  end if;
  return new;
end;
$$;
drop trigger if exists job_photos_drive_tidy on public.job_photos;
create trigger job_photos_drive_tidy before update of group_id on public.job_photos for each row execute function private.tg_photo_drive_tidy();

-- ---------------------------------------------------------------------
-- 7. Settings: photo storage and Trash days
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
    'require_clock_out_location', 'location_mismatch_meters', 'photo_storage', 'trash_days'];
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
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.trash_insert(text, jsonb), private.trash_insert_all(jsonb), private.restore_deleted_shift(uuid, uuid),
  private.trash_purge(text, uuid, boolean), private.drive_kick(jsonb), private.tg_backup_now(), private.tg_photo_drive_tidy()
  from public, anon, authenticated;
revoke all on function public.admin_trash(), public.admin_restore_from_trash(text, uuid), public.admin_trash_delete_forever(text, uuid),
  public.admin_empty_trash(), public.admin_delete_photos(uuid[], uuid), public.admin_delete_photo_group(uuid, uuid),
  public.photo_for_viewer(uuid), public.my_photo_access(), public.admin_update_settings(jsonb) from public, anon, authenticated;
grant execute on function public.admin_trash(), public.admin_restore_from_trash(text, uuid), public.admin_trash_delete_forever(text, uuid),
  public.admin_empty_trash(), public.admin_delete_photos(uuid[], uuid), public.admin_delete_photo_group(uuid, uuid),
  public.photo_for_viewer(uuid), public.my_photo_access(), public.admin_update_settings(jsonb) to authenticated;
revoke all on function public.svc_check_cron_token(text), public.svc_backup_behind(), public.svc_backup_prune_list(), public.svc_backup_mark_pruned(uuid[]),
  public.svc_photo_sync_batch(integer), public.svc_photo_set_photos_folder(text), public.svc_photo_set_group_folder(uuid, text, text),
  public.svc_photo_mark(uuid, text, boolean, boolean, text), public.svc_files_to_remove(), public.svc_files_removed(text[], text[])
  from public, anon, authenticated;
grant execute on function public.svc_check_cron_token(text), public.svc_backup_behind(), public.svc_backup_prune_list(), public.svc_backup_mark_pruned(uuid[]),
  public.svc_photo_sync_batch(integer), public.svc_photo_set_photos_folder(text), public.svc_photo_set_group_folder(uuid, text, text),
  public.svc_photo_mark(uuid, text, boolean, boolean, text), public.svc_files_to_remove(), public.svc_files_removed(text[], text[])
  to service_role;

commit;
