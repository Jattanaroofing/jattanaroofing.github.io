-- =====================================================================
--  EMPLOYEE TIME CLOCK — DATABASE STEP F (delete anything + storage used)
--  Run AFTER steps A to E. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds, for administrators only:
--    * delete a report (any status, even paid), a batch of submitted hours,
--      a payment, a note, a correction request, a wage rate, or a whole
--      employee with all of their data;
--    * see how much database storage the app uses.
--  Every deleted row is copied into "deleted_records" (admins only), so there
--  is a record of what was deleted, by whom and when, and a restore from an
--  older backup never brings it back.
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Record of deletions
-- ---------------------------------------------------------------------
create table public.delete_actions (
  id           uuid primary key,                -- the request id (a double tap repeats nothing)
  action       text not null,
  target_id    text not null,
  employee_id  uuid,                            -- whose data (no link, so it survives deleting that person)
  label        text,
  reason       text,
  summary      jsonb not null default '{}'::jsonb,
  deleted_by   uuid not null,
  deleted_at   timestamptz not null default now()
);
create table public.deleted_records (
  id           uuid primary key default gen_random_uuid(),
  action_id    uuid not null references public.delete_actions(id) on delete restrict,
  table_name   text not null,
  record_id    text not null,
  employee_id  uuid,
  data         jsonb not null,
  deleted_at   timestamptz not null default now()
);
create index deleted_records_lookup on public.deleted_records (table_name, record_id);
create index delete_actions_time on public.delete_actions (deleted_at desc);

create trigger delete_actions_immutable  before update or delete on public.delete_actions  for each row execute function private.block_changes();
create trigger deleted_records_immutable before update or delete on public.deleted_records for each row execute function private.block_changes();
create trigger delete_actions_audit after insert on public.delete_actions for each row execute function private.audit_row_change('id');

alter table public.delete_actions  enable row level security;
alter table public.deleted_records enable row level security;
grant select on public.delete_actions, public.deleted_records to authenticated;
create policy delete_actions_read  on public.delete_actions  for select to authenticated using ((select private.is_admin()));
create policy deleted_records_read on public.deleted_records for select to authenticated using ((select private.is_admin()));

-- History tables keep the id of whoever acted, even after that person is deleted
-- (their name stays in "deleted_records"). The history itself is never changed.
alter table public.audit_log    drop constraint if exists audit_log_actor_employee_id_fkey;
alter table public.export_log   drop constraint if exists export_log_exported_by_fkey;
alter table public.restore_runs drop constraint if exists restore_runs_restored_by_fkey;
alter table public.backup_runs  drop constraint if exists backup_runs_requested_by_fkey;

-- ---------------------------------------------------------------------
-- 2. Protected tables: rows can only be removed by the delete functions below
--    (browser roles have no delete permission on any table at all)
-- ---------------------------------------------------------------------
create or replace function private.block_changes()
returns trigger language plpgsql set search_path = ''
as $$
begin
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

-- Deletes rows of one table matching a condition, keeping a copy of each.
create or replace function private.purge(p_action uuid, p_table text, p_where text)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_pk text; v_n integer;
begin
  select a.attname into v_pk
  from pg_catalog.pg_index i
  join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
  where i.indrelid = ('public.' || p_table)::regclass and i.indisprimary;
  execute format(
    'with d as (delete from public.%I t where %s returning t.*) '
    'insert into public.deleted_records (action_id, table_name, record_id, employee_id, data) '
    'select $1, %L, to_jsonb(d) ->> %L, coalesce((to_jsonb(d) ->> ''employee_id''), case when %L = ''employees'' then to_jsonb(d) ->> ''id'' end)::uuid, to_jsonb(d) from d',
    p_table, p_where, p_table, v_pk, p_table) using p_action;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Starts a delete: checks the caller is an administrator and handles repeated requests.
create or replace function private.begin_delete(p_request_id uuid, p_action text, p_target text, p_employee uuid, p_label text, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_prev public.delete_actions;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_prev from public.delete_actions where id = p_request_id;
  if found then return v_prev.summary || jsonb_build_object('repeated_request', true); end if;
  if p_employee is not null then
    perform pg_advisory_xact_lock(hashtextextended('timeclock:' || p_employee::text, 0));
  end if;
  insert into public.delete_actions (id, action, target_id, employee_id, label, reason, deleted_by)
  values (p_request_id, p_action, p_target, p_employee, left(p_label, 300), nullif(left(btrim(coalesce(p_reason, '')), 1000), ''), v_admin);
  perform set_config('app.audit_action', 'admin_' || p_action, true);
  perform set_config('timeclock.admin_delete', 'on', true);
  return null;
end;
$$;

create or replace function private.end_delete(p_request_id uuid, p_summary jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform set_config('timeclock.admin_delete', 'off', true);
  update public.delete_actions set summary = coalesce(nullif(p_summary, '{}'::jsonb), '{"done": true}'::jsonb) where id = p_request_id;
  return p_summary;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Helpers
-- ---------------------------------------------------------------------
-- Brings a submitted-hours batch up to date after some of its reports were deleted.
create or replace function private.sync_submission(p_action uuid, p_submission_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if p_submission_id is null then return; end if;
  if not exists (select 1 from public.reports where submission_id = p_submission_id) then
    perform private.purge(p_action, 'hour_submissions', format('t.id = %L', p_submission_id));
    return;
  end if;
  update public.hour_submissions h
     set (period_start, period_end, shift_count, net_minutes, estimated_amount) =
         (select min(r.period_start), max(r.period_end),
                 coalesce(sum(jsonb_array_length(sn.snapshot -> 'shifts')), 0)::integer,
                 coalesce(sum(r.snapshot_net_minutes), 0), sum(r.snapshot_estimated_amount)
          from public.reports r
          join public.report_snapshots sn on sn.report_id = r.id and sn.version = r.submission_count
          where r.submission_id = h.id),
         status = case when not exists (select 1 from public.reports r where r.submission_id = h.id and r.payment_status <> 'paid')
                       then 'paid' else 'submitted' end,
         amount_paid = (select coalesce(sum(r.amount_paid), 0) from public.reports r where r.submission_id = h.id)
   where h.id = p_submission_id;
end;
$$;

-- Deletes one report. Its shifts are deleted too, or (by default) go back to "not submitted".
create or replace function private.delete_report(p_action uuid, p_report_id uuid, p_delete_shifts boolean, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_r      public.reports;
  v_g      public.work_groups;
  v_other  uuid;
  v_sid    uuid;
  v_shifts integer := 0;
  v_pay    integer;
begin
  select * into v_r from public.reports where id = p_report_id for update;
  if not found then raise exception 'Report not found' using errcode = 'P0002'; end if;
  select * into v_g from public.work_groups where id = v_r.work_group_id for update;

  if p_delete_shifts then
    for v_sid in select id from public.shifts where work_group_id = v_g.id order by clock_in_at loop
      perform public.admin_delete_shift(v_sid, coalesce(nullif(btrim(p_reason), ''), 'Deleted with its report'), gen_random_uuid());
      v_shifts := v_shifts + 1;
    end loop;
    perform set_config('timeclock.admin_delete', 'on', true);
  end if;

  v_pay := private.purge(p_action, 'payments', format('t.report_id = %L', v_r.id));
  perform private.purge(p_action, 'report_snapshots', format('t.report_id = %L', v_r.id));
  update public.correction_requests set report_id = null where report_id = v_r.id;
  perform private.purge(p_action, 'reports', format('t.id = %L', v_r.id));

  if exists (select 1 from public.shifts where work_group_id = v_g.id) then
    -- the hours are kept and become "not submitted" again
    select id into v_other from public.work_groups
     where employee_id = v_g.employee_id and worksite_id = v_g.worksite_id and status = 'open' and id <> v_g.id;
    if v_other is null then
      update public.work_groups set status = 'open', closed_at = null where id = v_g.id;
    else
      update public.shifts set work_group_id = v_other where work_group_id = v_g.id;
      update public.notes set work_group_id = v_other where work_group_id = v_g.id;
      update public.correction_requests set work_group_id = v_other where work_group_id = v_g.id;
      perform private.purge(p_action, 'work_groups', format('t.id = %L', v_g.id));
    end if;
  else
    update public.notes set work_group_id = null where work_group_id = v_g.id;
    update public.correction_requests set work_group_id = null where work_group_id = v_g.id;
    perform private.purge(p_action, 'work_groups', format('t.id = %L', v_g.id));
  end if;
  return jsonb_build_object('reports', 1, 'payments', v_pay, 'shifts_deleted', v_shifts, 'submission_id', v_r.submission_id);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. What administrators can delete
-- ---------------------------------------------------------------------
create or replace function public.admin_delete_report(p_report_id uuid, p_delete_shifts boolean, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_r public.reports; v_prev jsonb; v_out jsonb;
begin
  perform private.require_admin();
  select * into v_r from public.reports where id = p_report_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Report not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_report', p_report_id::text, v_r.employee_id,
                                 'Report ' || coalesce(to_char(v_r.period_start, 'YYYY-MM-DD'), '') || ' – ' || coalesce(to_char(v_r.period_end, 'YYYY-MM-DD'), ''), p_reason);
  if v_prev is not null then return v_prev; end if;
  v_out := private.delete_report(p_request_id, p_report_id, coalesce(p_delete_shifts, false), p_reason);
  perform private.sync_submission(p_request_id, (v_out ->> 'submission_id')::uuid);
  return private.end_delete(p_request_id, v_out - 'submission_id');
end;
$$;

create or replace function public.admin_delete_submission(p_submission_id uuid, p_delete_shifts boolean, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_h public.hour_submissions; v_prev jsonb; v_rid uuid; v_one jsonb; v_rep integer := 0; v_pay integer := 0; v_sh integer := 0;
begin
  perform private.require_admin();
  select * into v_h from public.hour_submissions where id = p_submission_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Submitted hours not found (they may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_submission', p_submission_id::text, v_h.employee_id,
                                 'Submitted hours ' || coalesce(to_char(v_h.period_start, 'YYYY-MM-DD'), '') || ' – ' || coalesce(to_char(v_h.period_end, 'YYYY-MM-DD'), ''), p_reason);
  if v_prev is not null then return v_prev; end if;
  for v_rid in select id from public.reports where submission_id = p_submission_id loop
    v_one := private.delete_report(p_request_id, v_rid, coalesce(p_delete_shifts, false), p_reason);
    v_rep := v_rep + 1; v_pay := v_pay + (v_one ->> 'payments')::int; v_sh := v_sh + (v_one ->> 'shifts_deleted')::int;
  end loop;
  perform private.purge(p_request_id, 'hour_submissions', format('t.id = %L', p_submission_id));
  return private.end_delete(p_request_id, jsonb_build_object('submissions', 1, 'reports', v_rep, 'payments', v_pay, 'shifts_deleted', v_sh));
end;
$$;

create or replace function public.admin_delete_payment(p_payment_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_p public.payments; v_prev jsonb;
begin
  perform private.require_admin();
  select * into v_p from public.payments where id = p_payment_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Payment not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_payment', p_payment_id::text, v_p.employee_id, 'Payment ' || v_p.amount, p_reason);
  if v_prev is not null then return v_prev; end if;
  perform private.purge(p_request_id, 'payments', format('t.id = %L', p_payment_id));
  perform private.recompute_report_payment(v_p.report_id);
  return private.end_delete(p_request_id, jsonb_build_object('payments', 1));
end;
$$;

create or replace function public.admin_delete_note(p_note_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_n public.notes; v_prev jsonb;
begin
  perform private.require_admin();
  select * into v_n from public.notes where id = p_note_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Note not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_note', p_note_id::text, v_n.employee_id, 'Note: ' || v_n.title, p_reason);
  if v_prev is not null then return v_prev; end if;
  perform private.purge(p_request_id, 'notes', format('t.id = %L', p_note_id));
  return private.end_delete(p_request_id, jsonb_build_object('notes', 1));
end;
$$;

create or replace function public.admin_delete_correction(p_correction_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_c public.correction_requests; v_prev jsonb;
begin
  perform private.require_admin();
  select * into v_c from public.correction_requests where id = p_correction_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Correction request not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_correction', p_correction_id::text, v_c.employee_id, 'Correction request', p_reason);
  if v_prev is not null then return v_prev; end if;
  update public.shift_revisions set correction_request_id = null where correction_request_id = p_correction_id;
  perform private.purge(p_request_id, 'correction_requests', format('t.id = %L', p_correction_id));
  return private.end_delete(p_request_id, jsonb_build_object('correction_requests', 1));
end;
$$;

create or replace function public.admin_delete_wage_rate(p_rate_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_w public.wage_rates; v_prev jsonb;
begin
  perform private.require_admin();
  select * into v_w from public.wage_rates where id = p_rate_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Wage rate not found (it may already be deleted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_wage_rate', p_rate_id::text, v_w.employee_id,
                                 'Wage rate ' || v_w.hourly_rate || ' from ' || v_w.effective_from, p_reason);
  if v_prev is not null then return v_prev; end if;
  perform private.purge(p_request_id, 'wage_rates', format('t.id = %L', p_rate_id));
  return private.end_delete(p_request_id, jsonb_build_object('wage_rates', 1));
end;
$$;

-- Deletes a person and ALL of their data (hours, reports, payments, notes, login link).
create or replace function public.admin_delete_employee(p_employee_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_e     public.employees;
  v_prev  jsonb;
  v_sum   jsonb := '{}'::jsonb;
  v_t     text;
  v_n     integer;
  T       text := quote_literal(p_employee_id);
begin
  select * into v_e from public.employees where id = p_employee_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Employee not found (they may already be deleted)' using errcode = 'P0002';
  end if;
  if p_employee_id = v_admin then
    raise exception 'You can''t delete yourself.' using errcode = 'P0001';
  end if;
  -- someone who changed OTHER people's official records as an administrator can't be removed
  -- without losing who made those changes; deactivate them instead
  if exists (select 1 from public.payments where created_by = p_employee_id and employee_id <> p_employee_id)
     or exists (select 1 from public.shift_revisions r join public.shifts s on s.id = r.shift_id where r.changed_by = p_employee_id and s.employee_id <> p_employee_id)
     or exists (select 1 from public.report_snapshots n join public.reports r on r.id = n.report_id where n.created_by = p_employee_id and r.employee_id <> p_employee_id)
     or exists (select 1 from public.reports where submitted_by = p_employee_id and employee_id <> p_employee_id)
     or exists (select 1 from public.deleted_shifts where deleted_by = p_employee_id and employee_id <> p_employee_id) then
    raise exception 'This person made changes to other employees'' records as an administrator, so they can''t be deleted. Deactivate them instead.'
      using errcode = 'P0001';
  end if;
  v_prev := private.begin_delete(p_request_id, 'delete_employee', p_employee_id::text, p_employee_id,
                                 'Employee ' || coalesce(v_e.full_name, '') || ' (#' || coalesce(v_e.employee_number::text, '') || ')', p_reason);
  if v_prev is not null then return v_prev; end if;

  -- they no longer appear as "approved by", "created by" etc. on anyone else's records
  update public.access_requests          set resolved_by = null       where resolved_by = p_employee_id;
  update public.correction_requests      set resolved_by = null       where resolved_by = p_employee_id and employee_id <> p_employee_id;
  update public.employee_access          set approved_by = null       where approved_by = p_employee_id and employee_id <> p_employee_id;
  update public.employee_access          set status_changed_by = null where status_changed_by = p_employee_id and employee_id <> p_employee_id;
  update public.employee_google_accounts set created_by = null        where created_by = p_employee_id and employee_id <> p_employee_id;
  update public.employee_google_accounts set revoked_by = null        where revoked_by = p_employee_id and employee_id <> p_employee_id;
  update public.employees                set created_by = null        where created_by = p_employee_id and id <> p_employee_id;
  update public.hour_submissions         set paid_by = null           where paid_by = p_employee_id and employee_id <> p_employee_id;
  update public.payments                 set voided_by = null         where voided_by = p_employee_id and employee_id <> p_employee_id;
  update public.reports                  set approved_by = null       where approved_by = p_employee_id and employee_id <> p_employee_id;
  update public.reports                  set reviewed_by = null       where reviewed_by = p_employee_id and employee_id <> p_employee_id;
  update public.wage_rates               set created_by = null        where created_by = p_employee_id and employee_id <> p_employee_id;
  update public.worksites                set created_by = null        where created_by = p_employee_id;
  update public.company_settings         set updated_by = null        where updated_by = p_employee_id;
  update private.backup_config           set drive_connected_by = null where drive_connected_by = p_employee_id;
  delete from private.drive_oauth_states where employee_id = p_employee_id;

  -- their own records, children first
  foreach v_t in array array['shift_revisions', 'shift_breaks', 'notes', 'payments', 'report_snapshots', 'correction_requests',
                             'reports', 'hour_submissions', 'shifts', 'work_groups', 'wage_rates', 'deleted_shifts',
                             'employee_preferences', 'employee_google_accounts', 'employee_access', 'access_requests', 'employees'] loop
    v_n := private.purge(p_request_id, v_t, case
      when v_t = 'shift_revisions'  then format('t.shift_id in (select id from public.shifts where employee_id = %s)', T)
      when v_t = 'report_snapshots' then format('t.report_id in (select id from public.reports where employee_id = %s)', T)
      when v_t = 'employees'        then format('t.id = %s', T)
      else format('t.employee_id = %s', T) end);
    if v_n > 0 then v_sum := v_sum || jsonb_build_object(v_t, v_n); end if;
  end loop;
  return private.end_delete(p_request_id, v_sum);
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Storage used
-- ---------------------------------------------------------------------
create or replace function public.admin_storage_usage()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_tables jsonb := '[]'::jsonb; v_t text; v_rows bigint; v_app bigint := 0; v_b bigint;
begin
  perform private.require_admin();
  foreach v_t in array private.backup_tables() || array['backup_runs'] loop
    if to_regclass('public.' || v_t) is null then continue; end if;
    execute format('select count(*) from public.%I', v_t) into v_rows;
    v_b := pg_catalog.pg_total_relation_size(('public.' || v_t)::regclass);
    v_app := v_app + v_b;
    v_tables := v_tables || jsonb_build_array(jsonb_build_object('table', v_t, 'rows', v_rows, 'bytes', v_b));
  end loop;
  return jsonb_build_object(
    'database_bytes', pg_catalog.pg_database_size(pg_catalog.current_database()),
    'app_bytes', v_app,
    'tables', (select jsonb_agg(x order by (x ->> 'bytes')::bigint desc) from jsonb_array_elements(v_tables) x),
    'backups', (select jsonb_build_object('files', count(*), 'bytes', coalesce(sum(size_bytes), 0), 'last_bytes',
                       (select size_bytes from public.backup_runs where status = 'succeeded' order by finished_at desc nulls last limit 1))
                from public.backup_runs where status = 'succeeded'),
    'measured_at', now());
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Backups include the deletion records; restores never bring deleted data back
-- ---------------------------------------------------------------------
create or replace function private.restore_is_deleted(p_tbl text, p_row jsonb, p_pk text, p_file jsonb)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_tbl not in ('delete_actions', 'deleted_records') and (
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

create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['delete_actions', 'deleted_records', 'employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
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
  v_dfile   jsonb;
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
      if v_tbl in ('shift_breaks', 'hour_submissions', 'deleted_shifts', 'delete_actions', 'deleted_records') then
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

        if private.restore_is_deleted(v_tbl, v_row, v_pk, v_dfile) then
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
-- 7. Function permissions
-- ---------------------------------------------------------------------
revoke all on function private.purge(uuid, text, text) from public, anon, authenticated;
revoke all on function private.begin_delete(uuid, text, text, uuid, text, text) from public, anon, authenticated;
revoke all on function private.end_delete(uuid, jsonb) from public, anon, authenticated;
revoke all on function private.sync_submission(uuid, uuid) from public, anon, authenticated;
revoke all on function private.delete_report(uuid, uuid, boolean, text) from public, anon, authenticated;
revoke all on function private.restore_is_deleted(text, jsonb, text, jsonb) from public, anon, authenticated;

revoke all on function public.admin_delete_report(uuid, boolean, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_submission(uuid, boolean, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_payment(uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_note(uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_correction(uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_wage_rate(uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_employee(uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.admin_storage_usage() from public, anon, authenticated;
grant execute on function public.admin_delete_report(uuid, boolean, text, uuid) to authenticated;
grant execute on function public.admin_delete_submission(uuid, boolean, text, uuid) to authenticated;
grant execute on function public.admin_delete_payment(uuid, text, uuid) to authenticated;
grant execute on function public.admin_delete_note(uuid, text, uuid) to authenticated;
grant execute on function public.admin_delete_correction(uuid, text, uuid) to authenticated;
grant execute on function public.admin_delete_wage_rate(uuid, text, uuid) to authenticated;
grant execute on function public.admin_delete_employee(uuid, text, uuid) to authenticated;
grant execute on function public.admin_storage_usage() to authenticated;

commit;
