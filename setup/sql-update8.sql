-- =====================================================================
--  EMPLOYEE TIME CLOCK — DATABASE STEP H (clear history logs, storage)
--  Run AFTER steps A to G. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds, for administrators only:
--    * clear the history logs to save space: audit (history) log, export
--      log, backup log, restore log, and the saved copies of deleted items.
--      Employees' shifts, reports, payments, notes and all other records are
--      NOT touched;
--    * a fuller storage report (database used by Supabase, your records,
--      history logs, Supabase's own tables, file storage).
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
-- =====================================================================
begin;

-- History tables may be cleared only by admin_clear_history (below).
create or replace function private.block_audit_changes()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'DELETE' and current_setting('timeclock.clearing_history', true) = 'on' then
    return old;
  end if;
  raise exception 'audit_log is append-only' using errcode = '42501';
end;
$$;

create or replace function private.block_changes()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if current_setting('timeclock.clearing_history', true) = 'on' then
    if tg_op = 'DELETE' and tg_table_name in ('export_log', 'restore_runs') then
      return old;
    end if;
    -- saved copies of deleted items: the copy is emptied, the "deleted" marker stays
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
    return new;   -- unlink a deleted correction request from the edit history
  elsif tg_op = 'UPDATE' and tg_table_name = 'delete_actions' and (to_jsonb(old) -> 'summary') = '{}'::jsonb
        and (to_jsonb(new) - 'summary') = (to_jsonb(old) - 'summary') then
    return new;   -- the summary is written once, when the delete finishes
  end if;
  raise exception '% records cannot be changed or deleted', tg_table_name using errcode = '42501';
end;
$$;

-- Clear history to save space. p_kinds: any of 'audit_log', 'export_log', 'backup_runs',
-- 'restore_runs', 'deleted_copies'. p_older_than_days: only entries older than this many days
-- (null or 0 = everything). Employees' shifts, reports, payments and notes are never touched.
create or replace function public.admin_clear_history(p_kinds text[], p_older_than_days integer, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_prev   public.delete_actions;
  v_cutoff timestamptz := case when coalesce(p_older_than_days, 0) <= 0 then now() else now() - make_interval(days => p_older_than_days) end;
  v_sum    jsonb := '{}'::jsonb;
  v_n      integer;
  v_keep   uuid;
  v_kinds  text[];
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_prev from public.delete_actions where id = p_request_id;
  if found then return v_prev.summary || jsonb_build_object('repeated_request', true); end if;
  select coalesce(array_agg(k), '{}') into v_kinds from unnest(p_kinds) k
   where k in ('audit_log', 'export_log', 'backup_runs', 'restore_runs', 'deleted_copies');
  if cardinality(v_kinds) = 0 then raise exception 'Choose what to clear.' using errcode = '22023'; end if;
  if p_older_than_days is not null and (p_older_than_days < 0 or p_older_than_days > 36500) then
    raise exception 'Days must be between 0 and 36500.' using errcode = '22023';
  end if;
  perform set_config('timeclock.clearing_history', 'on', true);

  if 'audit_log' = any (v_kinds) then
    delete from public.audit_log where occurred_at <= v_cutoff;
    get diagnostics v_n = row_count; v_sum := v_sum || jsonb_build_object('audit_log', v_n);
  end if;
  if 'export_log' = any (v_kinds) then
    delete from public.export_log where exported_at <= v_cutoff;
    get diagnostics v_n = row_count; v_sum := v_sum || jsonb_build_object('export_log', v_n);
  end if;
  if 'restore_runs' = any (v_kinds) then
    delete from public.restore_runs where restored_at <= v_cutoff;
    get diagnostics v_n = row_count; v_sum := v_sum || jsonb_build_object('restore_runs', v_n);
  end if;
  if 'backup_runs' = any (v_kinds) then
    -- the latest successful backup is always kept (it tells the app when the last backup was)
    select id into v_keep from public.backup_runs where status = 'succeeded' order by finished_at desc nulls last limit 1;
    delete from public.backup_runs
     where status <> 'running' and id is distinct from v_keep and coalesce(finished_at, started_at) <= v_cutoff;
    get diagnostics v_n = row_count; v_sum := v_sum || jsonb_build_object('backup_runs', v_n);
  end if;
  if 'deleted_copies' = any (v_kinds) then
    update public.deleted_records set data = '{}'::jsonb where data <> '{}'::jsonb and deleted_at <= v_cutoff;
    get diagnostics v_n = row_count;
    v_sum := v_sum || jsonb_build_object('deleted_copies', v_n);
    update public.deleted_shifts set shift = '{}'::jsonb, breaks = '[]'::jsonb, revisions = '[]'::jsonb
     where (shift <> '{}'::jsonb or breaks <> '[]'::jsonb or revisions <> '[]'::jsonb) and deleted_at <= v_cutoff;
    get diagnostics v_n = row_count;
    v_sum := jsonb_set(v_sum, '{deleted_copies}', to_jsonb((v_sum ->> 'deleted_copies')::int + v_n));
  end if;
  perform set_config('timeclock.clearing_history', 'off', true);

  -- a record that the history was cleared (also stops a restore from bringing it back)
  insert into public.delete_actions (id, action, target_id, label, deleted_by, summary)
  values (p_request_id, 'clear_history', 'history', 'History cleared', v_admin,
          v_sum || jsonb_build_object('kinds', to_jsonb(v_kinds), 'cutoff', v_cutoff, 'older_than_days', coalesce(p_older_than_days, 0)));
  return v_sum || jsonb_build_object('cutoff', v_cutoff);
end;
$$;

create or replace function private.restore_is_deleted(p_tbl text, p_row jsonb, p_pk text, p_file jsonb)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_tbl not in ('delete_actions', 'deleted_records') and (
    -- history an administrator cleared is not brought back by a restore
       (p_tbl in ('audit_log', 'export_log', 'restore_runs') and exists (
          select 1 from public.delete_actions c
          where c.action = 'clear_history' and c.summary -> 'kinds' ? p_tbl
            and coalesce(p_row ->> 'occurred_at', p_row ->> 'exported_at', p_row ->> 'restored_at')::timestamptz <= (c.summary ->> 'cutoff')::timestamptz))
    or
       exists (select 1 from public.deleted_records d where d.table_name = p_tbl and d.record_id = p_row ->> p_pk)
    or p_file ? (p_tbl || ':' || (p_row ->> p_pk))
    -- everything belonging to a deleted employee
    or (p_row ? 'employee_id' and p_row ->> 'employee_id' is not null
        and (exists (select 1 from public.deleted_records d where d.table_name = 'employees' and d.record_id = p_row ->> 'employee_id')
             or p_file ? ('employees:' || (p_row ->> 'employee_id'))))
    -- lunch punches and edit history of a deleted shift
    or (p_tbl in ('shift_breaks', 'shift_revisions')
        and (exists (select 1 from public.deleted_records d where d.table_name = 'shifts' and d.record_id = p_row ->> 'shift_id')
             or p_file ? ('shifts:' || (p_row ->> 'shift_id'))))
    -- snapshots and payments of a deleted report
    or (p_tbl in ('report_snapshots', 'payments')
        and (exists (select 1 from public.deleted_records d where d.table_name = 'reports' and d.record_id = p_row ->> 'report_id')
             or p_file ? ('reports:' || (p_row ->> 'report_id')))));
$$;

-- Fuller storage report (replaces step F's version)
create or replace function public.admin_storage_usage()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_tables jsonb := '[]'::jsonb; v_t text; v_rows bigint; v_b bigint;
  v_rec bigint := 0; v_hist bigint := 0; v_db bigint; v_files bigint := 0; v_nfiles bigint := 0;
  v_history text[] := array['audit_log', 'export_log', 'backup_runs', 'restore_runs', 'deleted_records', 'delete_actions', 'deleted_shifts'];
begin
  perform private.require_admin();
  foreach v_t in array private.backup_tables() || array['backup_runs'] loop
    if to_regclass('public.' || v_t) is null then continue; end if;
    execute format('select count(*) from public.%I', v_t) into v_rows;
    v_b := pg_catalog.pg_total_relation_size(('public.' || v_t)::regclass);
    if v_t = any (v_history) then v_hist := v_hist + v_b; else v_rec := v_rec + v_b; end if;
    v_tables := v_tables || jsonb_build_array(jsonb_build_object('table', v_t, 'rows', v_rows, 'bytes', v_b, 'history', v_t = any (v_history)));
  end loop;
  v_db := pg_catalog.pg_database_size(pg_catalog.current_database());
  if to_regclass('storage.objects') is not null then
    execute 'select count(*), coalesce(sum((metadata ->> ''size'')::bigint), 0) from storage.objects' into v_nfiles, v_files;
  end if;
  return jsonb_build_object(
    'database_bytes', v_db,
    'app_bytes', v_rec + v_hist,
    'records_bytes', v_rec,
    'history_bytes', v_hist,
    'system_bytes', greatest(v_db - v_rec - v_hist, 0),
    'file_storage_bytes', v_files,
    'file_storage_count', v_nfiles,
    'tables', (select jsonb_agg(x order by (x ->> 'bytes')::bigint desc) from jsonb_array_elements(v_tables) x),
    'backups', (select jsonb_build_object('files', count(*), 'bytes', coalesce(sum(size_bytes), 0), 'last_bytes',
                       (select size_bytes from public.backup_runs where status = 'succeeded' order by finished_at desc nulls last limit 1))
                from public.backup_runs where status = 'succeeded'),
    'measured_at', now());
end;
$$;

revoke all on function public.admin_clear_history(text[], integer, uuid) from public, anon, authenticated;
grant execute on function public.admin_clear_history(text[], integer, uuid) to authenticated;

commit;
