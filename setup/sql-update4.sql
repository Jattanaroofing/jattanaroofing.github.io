-- =====================================================================
--  EMPLOYEE TIME CLOCK — DATABASE STEP D (delete shifts)
--  Run AFTER steps A, B and C. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS": this
--   script turns Row Level Security on itself.)
--
--  Adds: administrators can delete any employee's shift (with a reason).
--  A deleted shift disappears from hours, groups, reports, pay and exports.
--  A copy is kept in "deleted_shifts" (and in the audit log and backups)
--  so there is always a record of what was deleted, by whom and why.
--  A restore never brings a deleted shift back.
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Record of deleted shifts (kept; cannot be changed or deleted)
-- ---------------------------------------------------------------------
create table public.deleted_shifts (
  id              uuid primary key,                 -- the deleted shift's id
  employee_id     uuid not null references public.employees(id) on delete restrict,
  work_date       date,
  clock_in_at     timestamptz not null,
  clock_out_at    timestamptz,
  net_minutes     numeric,
  worksite_label  text,
  report_status   text,
  deleted_at      timestamptz not null default now(),
  deleted_by      uuid not null references public.employees(id) on delete restrict,
  reason          text not null check (length(btrim(reason)) between 3 and 1000),
  shift           jsonb not null,                   -- the full shift as it was
  breaks          jsonb not null default '[]'::jsonb,
  revisions       jsonb not null default '[]'::jsonb,
  request_id      uuid unique
);
create index deleted_shifts_employee_idx on public.deleted_shifts (employee_id, deleted_at desc);

create trigger deleted_shifts_audit     after insert or update or delete on public.deleted_shifts for each row execute function private.audit_row_change('id');
create trigger deleted_shifts_immutable before update or delete on public.deleted_shifts for each row execute function private.block_changes();

alter table public.deleted_shifts enable row level security;
grant select on public.deleted_shifts to authenticated;
create policy deleted_shifts_read on public.deleted_shifts for select to authenticated
  using ((select private.is_admin()));

-- ---------------------------------------------------------------------
-- 2. Protected tables: only the delete-shift function may remove a shift
--    (and its lunch punches and edit history, which are copied first).
--    Browser roles have no delete permission on any table at all.
-- ---------------------------------------------------------------------
create or replace function private.block_changes()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'DELETE' and tg_table_name in ('shifts', 'shift_breaks', 'shift_revisions')
     and current_setting('timeclock.deleting_shift', true) = 'on' then
    return old;
  end if;
  raise exception '% records cannot be changed or deleted', tg_table_name using errcode = '42501';
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Administrator deletes a shift
-- ---------------------------------------------------------------------
create or replace function public.admin_delete_shift(p_shift_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_reason text := private.require_reason(p_reason);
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

-- ---------------------------------------------------------------------
-- 4. Backups include the deleted-shift record; restores never bring a deleted shift back
-- ---------------------------------------------------------------------
create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'deleted_shifts', 'shifts', 'shift_breaks', 'hour_submissions',
               'reports', 'report_snapshots', 'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log',
               'restore_runs', 'audit_log'];
$$;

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
      if v_tbl in ('shift_breaks', 'hour_submissions', 'deleted_shifts') then
        v_data := v_data || jsonb_build_object(v_tbl, '[]'::jsonb);   -- older backups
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

        -- shifts an administrator deleted are never brought back by a restore
        if v_tbl = 'shifts' and (exists (select 1 from public.deleted_shifts d where d.id = (v_row ->> 'id')::uuid)
                                 or exists (select 1 from jsonb_array_elements(v_data -> 'deleted_shifts') d where d ->> 'id' = v_row ->> 'id')) then
          v_present := v_present + 1;
          continue;
        end if;
        if v_tbl in ('shift_breaks', 'shift_revisions') and (exists (select 1 from public.deleted_shifts d where d.id = (v_row ->> 'shift_id')::uuid)
                                 or exists (select 1 from jsonb_array_elements(v_data -> 'deleted_shifts') d where d ->> 'id' = v_row ->> 'shift_id')) then
          v_present := v_present + 1;
          continue;
        end if;
        if v_tbl in ('notes', 'correction_requests') and v_row ->> 'shift_id' is not null
           and (exists (select 1 from public.deleted_shifts d where d.id = (v_row ->> 'shift_id')::uuid)
                or exists (select 1 from jsonb_array_elements(v_data -> 'deleted_shifts') d where d ->> 'id' = v_row ->> 'shift_id')) then
          v_row := jsonb_set(v_row, '{shift_id}', 'null'::jsonb);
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
-- 5. Function permissions
-- ---------------------------------------------------------------------
revoke all on function public.admin_delete_shift(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.admin_delete_shift(uuid, text, uuid) to authenticated;

commit;
