-- =====================================================================
--  SHIFTORA — DATABASE STEP AG: backups include the newer records
--  Run AFTER steps A to AF. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Google Drive backups, downloaded backups and one-year files now also
--  contain: schedule and notices (with who read and confirmed them),
--  message templates, the safety checklist and completed checklists,
--  receipts, time off, the work app policy with every accepted copy,
--  automatic clock-in rules, pay stubs, Snapora to-do items and merged
--  job site names.
--  Not included on purpose: customer share links (they contain private
--  link codes), phone alert registrations and the bell notifications.
--  Restores bring these back too, and still accept older backup files.
--  Restoring into a new project: the backed-up work app policy replaces the
--  default one the new project starts with (if nobody has accepted it yet),
--  so every accepted copy comes back.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- Order matters: a table comes after the tables it points to (restores insert in this order).
create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['delete_actions', 'deleted_records', 'employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'deleted_shifts', 'shifts', 'shift_breaks', 'hour_submissions',
               'reports', 'report_snapshots', 'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log',
               'restore_runs', 'audit_log', 'company_logo', 'photo_groups', 'job_photos',
               'worksite_aliases', 'photo_group_todos', 'message_templates', 'crew_messages', 'crew_message_recipients',
               'safety_checklist_items', 'safety_checks', 'expenses', 'time_off_requests',
               'employee_policies', 'policy_acceptances', 'auto_clock', 'paystubs'];
$$;

-- Policy versions and accepted copies stay kept for good. One exception: a restore replaces the
-- default policy a new project starts with, when nobody has accepted it, by the backed-up one.
create or replace function private.tg_policy_keep()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and tg_table_name = 'employee_policies' then
    if (to_jsonb(new) ->> 'created_by') is null and (to_jsonb(old) ->> 'created_by') is not null
       and (to_jsonb(new) - 'created_by') = (to_jsonb(old) - 'created_by') then
      return new;   -- the administrator who wrote it was deleted
    end if;
  end if;
  if tg_op = 'DELETE' and tg_table_name = 'employee_policies' and current_setting('timeclock.policy_restore', true) = 'on'
     and not exists (select 1 from public.policy_acceptances a where a.policy_id = old.id) then
    return old;
  end if;
  raise exception 'Policy versions and accepted copies are kept for good and can’t be changed or deleted' using errcode = '42501';
end;
$$;

-- Restores: older files without the newer tables are accepted; every key column is matched;
-- pay stub numbers continue after the restored ones (otherwise the same as before).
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
  v_dfile   jsonb;
  v_where   text;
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
      if not v_tbl = any (array['employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'shifts', 'reports', 'report_snapshots',
               'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log', 'restore_runs', 'audit_log']) then
        v_data := v_data || jsonb_build_object(v_tbl, '[]'::jsonb);   -- older backups
      else
        raise exception 'Backup is missing the "%" table.', v_tbl using errcode = '22023';
      end if;
    end if;
  end loop;

  -- everything deleted by an administrator (listed in this project or in the file) is never brought back
  v_dfile := coalesce((select jsonb_object_agg((d ->> 'table_name') || ':' || (d ->> 'record_id'), true)
                       from jsonb_array_elements(v_data -> 'deleted_records') d), '{}'::jsonb);
  perform set_config('app.audit_action', 'restore_backup', true);
  begin  -- everything below is undone at the end when this is only a validation (dry run)
    foreach v_tbl in array private.backup_tables() loop
      select a.attname into v_pk
      from pg_catalog.pg_index i
      join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
      where i.indrelid = ('public.' || v_tbl)::regclass and i.indisprimary;
      -- every column of the key (schedule recipients are keyed by message and employee)
      select string_agg(format('%I::text = ($1 ->> %L)', a.attname, a.attname), ' and ' order by k.n) into v_where
      from pg_catalog.pg_index i
      cross join lateral unnest(i.indkey::int2[]) with ordinality k(attnum, n)
      join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum
      where i.indrelid = ('public.' || v_tbl)::regclass and i.indisprimary;
      select string_agg(format('%I', a.attname), ', ' order by a.attnum) into v_cols
      from pg_catalog.pg_attribute a
      where a.attrelid = ('public.' || v_tbl)::regclass and a.attnum > 0 and not a.attisdropped and a.attgenerated = '';

      v_added := 0; v_present := 0; v_diff := 0; v_errors := '[]'::jsonb; v_pending := '[]'::jsonb;
      -- a new project's default policy (accepted by nobody) gives way to the backed-up policy of the same version
      if v_tbl = 'employee_policies' then
        perform set_config('timeclock.policy_restore', 'on', true);
        delete from public.employee_policies p
         using jsonb_array_elements(v_data -> 'employee_policies') f
         where p.version = (f ->> 'version')::int and p.id::text <> f ->> 'id'
           and not exists (select 1 from public.employee_policies x where x.id::text = f ->> 'id')
           and not exists (select 1 from public.policy_acceptances a where a.policy_id = p.id);
        perform set_config('timeclock.policy_restore', 'off', true);
      end if;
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

        -- accepted policy copies are kept for good, also for people who were deleted later
        if v_tbl <> 'policy_acceptances' and private.restore_is_deleted(v_tbl, v_row, v_pk, v_dfile) then
          v_present := v_present + 1;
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

        execute format('select to_jsonb(t) from public.%I t where %s', v_tbl, v_where) into v_exist using v_row;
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

    -- pay stub numbers continue after the highest restored number
    perform pg_catalog.setval('public.paystub_number_seq', greatest((select coalesce(max(number), 0) from public.paystubs), 1));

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

-- One-year files include the newer records of that year.
create or replace function public.admin_export_year(p_year integer)
returns text
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cs     public.company_settings := private.settings();
  v_from   date;
  v_to     date;
  v_data   jsonb := '{}'::jsonb;
  v_counts jsonb := '{}'::jsonb;
  v_tbl    text;
  v_rows   jsonb;
  v_shifts uuid[];
  v_groups uuid[];
  v_reps   uuid[];
  v_emps   uuid[];
  v_sites  uuid[];
  v_pgroups uuid[];
begin
  perform private.require_admin();
  if p_year is null or p_year < 2000 or p_year > 2100 then raise exception 'Choose a year between 2000 and 2100.' using errcode = '22023'; end if;
  v_from := make_date(p_year, 1, 1);
  v_to := make_date(p_year, 12, 31);
  select coalesce(array_agg(id), '{}'), coalesce(array_agg(distinct work_group_id), '{}') into v_shifts, v_groups
    from public.shifts where (clock_in_at at time zone v_cs.time_zone)::date between v_from and v_to;
  select coalesce(array_agg(id), '{}') into v_reps from public.reports where work_group_id = any (v_groups);
  select coalesce(array_agg(distinct group_id), '{}') into v_pgroups from public.job_photos where work_date between v_from and v_to;
  select coalesce(array_agg(distinct worksite_id), '{}') into v_sites from (
    select worksite_id from public.shifts where id = any (v_shifts)
    union select worksite_id from public.work_groups where id = any (v_groups)) x;
  -- everyone: names are needed to read the file (small table)
  select coalesce(array_agg(id), '{}') into v_emps from public.employees;

  foreach v_tbl in array private.backup_tables() loop
    v_rows := case v_tbl
      when 'employees' then (select jsonb_agg(to_jsonb(t)) from public.employees t)
      when 'employee_access' then (select jsonb_agg(to_jsonb(t)) from public.employee_access t)
      when 'company_settings' then (select jsonb_agg(to_jsonb(t)) from public.company_settings t)
      when 'worksites' then (select jsonb_agg(to_jsonb(t)) from public.worksites t where id = any (v_sites))
      when 'work_groups' then (select jsonb_agg(to_jsonb(t)) from public.work_groups t where id = any (v_groups))
      when 'wage_rates' then (select jsonb_agg(to_jsonb(t)) from public.wage_rates t where employee_id = any (v_emps))
      when 'shifts' then (select jsonb_agg(to_jsonb(t)) from public.shifts t where id = any (v_shifts))
      when 'shift_breaks' then (select jsonb_agg(to_jsonb(t)) from public.shift_breaks t where shift_id = any (v_shifts))
      when 'shift_revisions' then (select jsonb_agg(to_jsonb(t)) from public.shift_revisions t where shift_id = any (v_shifts))
      when 'hour_submissions' then (select jsonb_agg(to_jsonb(t)) from public.hour_submissions t
                                     where (t.submitted_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'reports' then (select jsonb_agg(to_jsonb(t)) from public.reports t where id = any (v_reps))
      when 'report_snapshots' then (select jsonb_agg(to_jsonb(t)) from public.report_snapshots t where report_id = any (v_reps))
      when 'payments' then (select jsonb_agg(to_jsonb(t)) from public.payments t where report_id = any (v_reps) or paid_on between v_from and v_to)
      when 'correction_requests' then (select jsonb_agg(to_jsonb(t)) from public.correction_requests t
                                        where shift_id = any (v_shifts) or (t.created_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'notes' then (select jsonb_agg(to_jsonb(t)) from public.notes t where (t.created_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'photo_groups' then (select jsonb_agg(to_jsonb(t)) from public.photo_groups t where id = any (v_pgroups))
      when 'job_photos' then (select jsonb_agg(to_jsonb(t)) from public.job_photos t where work_date between v_from and v_to)
      when 'worksite_aliases' then (select jsonb_agg(to_jsonb(t)) from public.worksite_aliases t where worksite_id = any (v_sites))
      when 'photo_group_todos' then (select jsonb_agg(to_jsonb(t)) from public.photo_group_todos t where group_id = any (v_pgroups))
      when 'message_templates' then (select jsonb_agg(to_jsonb(t)) from public.message_templates t)
      when 'crew_messages' then (select jsonb_agg(to_jsonb(t)) from public.crew_messages t
                                  where coalesce(t.work_date, (t.created_at at time zone v_cs.time_zone)::date) between v_from and v_to)
      when 'crew_message_recipients' then (select jsonb_agg(to_jsonb(r)) from public.crew_message_recipients r join public.crew_messages t on t.id = r.message_id
                                            where coalesce(t.work_date, (t.created_at at time zone v_cs.time_zone)::date) between v_from and v_to)
      when 'safety_checklist_items' then (select jsonb_agg(to_jsonb(t)) from public.safety_checklist_items t)
      when 'safety_checks' then (select jsonb_agg(to_jsonb(t)) from public.safety_checks t where (t.started_at at time zone v_cs.time_zone)::date between v_from and v_to)
      when 'expenses' then (select jsonb_agg(to_jsonb(t)) from public.expenses t where t.spent_on between v_from and v_to)
      when 'time_off_requests' then (select jsonb_agg(to_jsonb(t)) from public.time_off_requests t where t.start_date <= v_to and t.end_date >= v_from)
      when 'employee_policies' then (select jsonb_agg(to_jsonb(t)) from public.employee_policies t)
      when 'policy_acceptances' then (select jsonb_agg(to_jsonb(t)) from public.policy_acceptances t)
      when 'auto_clock' then (select jsonb_agg(to_jsonb(t)) from public.auto_clock t)
      when 'paystubs' then (select jsonb_agg(to_jsonb(t)) from public.paystubs t where t.pay_date between v_from and v_to)
      else '[]'::jsonb end;
    v_rows := coalesce(v_rows, '[]'::jsonb);
    v_data := v_data || jsonb_build_object(v_tbl, v_rows);
    v_counts := v_counts || jsonb_build_object(v_tbl, jsonb_array_length(v_rows));
  end loop;
  return jsonb_build_object(
    'format', 'employee-time-tracker-backup',
    'format_version', 1,
    'schema_version', 2,
    'created_at', now(),
    'company_name', v_cs.company_name,
    'time_zone', v_cs.time_zone,
    'currency_code', v_cs.currency_code,
    'scope', jsonb_build_object('year', p_year, 'from', v_from, 'to', v_to),
    'record_counts', v_counts,
    'notes', 'Records from ' || p_year || ' only (shifts by work date, with their lunch punches, reports and payments; notes and submissions dated in that year; everyone''s names and wage rates; schedule and notices, safety checklists, receipts, time off and pay stubs of that year; the work app policy with every accepted copy; automatic clock-in rules). All timestamps are UTC (ISO 8601). Work dates use the company time zone above.',
    'checksum_sha256', encode(sha256(convert_to(v_data::text, 'UTF8')), 'hex'),
    'data', v_data)::text;
end;
$$;

-- A restore (or bringing something back from the Trash) never sets off automatic punches or
-- marks job sites Completed: those only follow real clock-ins.
drop trigger if exists shifts_y_site_complete on public.shifts;
create trigger shifts_y_site_complete after insert on public.shifts
  for each row when (coalesce(current_setting('app.audit_action', true), '') not in ('restore_backup', 'admin_restore_from_trash'))
  execute function private.tg_shift_site_complete();
drop trigger if exists shifts_z_follow on public.shifts;
create trigger shifts_z_follow after insert or update of clock_out_at on public.shifts
  for each row when (coalesce(current_setting('app.audit_action', true), '') not in ('restore_backup', 'admin_restore_from_trash'))
  execute function private.tg_follow_shift();
drop trigger if exists shift_breaks_z_follow on public.shift_breaks;
create trigger shift_breaks_z_follow after insert or update of ended_at on public.shift_breaks
  for each row when (coalesce(current_setting('app.audit_action', true), '') not in ('restore_backup', 'admin_restore_from_trash'))
  execute function private.tg_follow_break();

revoke all on function private.backup_tables(), private.restore_backup(text, boolean, uuid, text, text) from public, anon, authenticated;
revoke all on function public.admin_export_year(integer) from public, anon;
grant execute on function public.admin_export_year(integer) to authenticated;

commit;
