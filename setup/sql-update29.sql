-- =====================================================================
--  SHIFTORA — DATABASE STEP AC: delete old employee records automatically
--  Run AFTER steps A to AB. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  OFF until an administrator turns it on (Admin settings -> Auto delete).
--  When it's on, once a day, records older than the chosen time (at least
--  4 years and 1 month; 4 years and 1 month to start with) are deleted:
--  shifts and lunches, reports, submitted hours, payments, notes, correction
--  requests, old wage rates, safety checklists, time off, finished receipts
--  (and their photos), location notes and change history. People who left
--  that long ago and have nothing left can be removed too.
--  Everything goes to the Trash first (it can be restored there for the
--  Trash days), then it's removed for good.
--  Never deleted: anything newer, anyone still working's profile, receipts
--  waiting for approval or payment, and accepted policy copies.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Settings
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists records_auto_delete boolean not null default false;
alter table public.company_settings add column if not exists records_keep_months integer not null default 49;   -- 4 years and 1 month
alter table public.company_settings add column if not exists records_delete_profiles boolean not null default true;
alter table public.company_settings add column if not exists records_last_run jsonb;
alter table public.company_settings drop constraint if exists company_settings_records_keep_months_check;
alter table public.company_settings add constraint company_settings_records_keep_months_check check (records_keep_months between 49 and 600);

-- receipt photos of deleted receipts, removed from storage by the app (like deleted photos)
create table if not exists private.receipt_trash (
  path       text primary key,
  deleted_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 2. The clean-up
-- ---------------------------------------------------------------------
create or replace function private.records_cutoff()
returns date
language sql stable security definer set search_path = ''
as $$ select ((now() at time zone c.time_zone)::date - make_interval(months => c.records_keep_months))::date from public.company_settings c where c.id; $$;

create or replace function private.auto_delete_old_records(p_force boolean default false)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_cut   date;
  v_cutts timestamptz;
  v_req   uuid := gen_random_uuid();
  v_admin uuid;
  v_r     uuid[];
  v_s     uuid[];
  v_c     uuid[];
  v_sub   uuid[];
  v_e     record;
  v_sum   jsonb := '{}'::jsonb;
  v_n     integer;
  v_total integer := 0;
  v_t     text;
  v_keep  text := '';
begin
  if not (v_cs.records_auto_delete or p_force) then return jsonb_build_object('off', true); end if;
  v_cut := private.records_cutoff();
  v_cutts := (v_cut::timestamp at time zone v_cs.time_zone);
  -- recorded in the Trash under the company's first administrator, labelled as automatic
  select a.employee_id into v_admin from public.employee_access a
   where a.role = 'admin' and a.status = 'active' order by a.approved_at limit 1;
  if v_admin is null then return jsonb_build_object('deleted', 0); end if;

  begin
    insert into public.delete_actions (id, action, target_id, label, reason, deleted_by)
    values (v_req, 'old_records', 'auto:' || v_cut::text,
            format('Employee records from before %s (automatic clean-up, older than %s)', to_char(v_cut, 'Mon FMDD, YYYY'),
                   concat_ws(' and ', case when v_cs.records_keep_months / 12 > 0 then (v_cs.records_keep_months / 12) || ' year' || case when v_cs.records_keep_months / 12 = 1 then '' else 's' end end,
                             case when v_cs.records_keep_months % 12 > 0 then (v_cs.records_keep_months % 12) || ' month' || case when v_cs.records_keep_months % 12 = 1 then '' else 's' end end)),
            'Automatic clean-up (Admin settings -> Auto delete -> Employee records)', v_admin);
    perform set_config('app.audit_action', 'auto_delete_old_records', true);
    perform set_config('timeclock.admin_delete', 'on', true);
    perform set_config('timeclock.deleting_shift', 'on', true);

    -- reports whose whole period is that old (and with no newer payment)
    select coalesce(array_agg(r.id), '{}') into v_r from public.reports r
     where r.period_end < v_cut
       and not exists (select 1 from public.payments p where p.report_id = r.id and p.created_at >= v_cutts);
    -- their shifts, and older shifts that were never submitted (a report that's still kept keeps all its shifts)
    select coalesce(array_agg(s.id), '{}') into v_s from public.shifts s
     where private.local_date(s.clock_in_at) < v_cut and s.clock_out_at is not null
       and not exists (select 1 from public.reports r where r.work_group_id = s.work_group_id and not (r.id = any (v_r)));
    -- correction requests about them, and old finished ones
    select coalesce(array_agg(c.id), '{}') into v_c from public.correction_requests c
     where c.shift_id = any (v_s) or c.report_id = any (v_r) or (c.created_at < v_cutts and c.status <> 'pending');
    select coalesce(array_agg(distinct r.submission_id) filter (where r.submission_id is not null), '{}') into v_sub
      from public.reports r where r.id = any (v_r);

    update public.shift_revisions set correction_request_id = null
     where correction_request_id = any (v_c) and not (shift_id = any (v_s));
    update public.notes set shift_id = null where shift_id = any (v_s)
       and not (coalesce(note_date, created_at::date) < v_cut and updated_at < v_cutts);

    v_n := private.purge(v_req, 'shift_revisions', format('t.shift_id = any (%L::uuid[])', v_s)); v_sum := v_sum || jsonb_build_object('shift_revisions', v_n);
    v_n := private.purge(v_req, 'shift_breaks', format('t.shift_id = any (%L::uuid[])', v_s)); v_sum := v_sum || jsonb_build_object('lunches', v_n);
    v_n := private.purge(v_req, 'notes', format('coalesce(t.note_date, t.created_at::date) < %L::date and t.updated_at < %L::timestamptz', v_cut, v_cutts));
    v_sum := v_sum || jsonb_build_object('notes', v_n); v_total := v_total + v_n;
    v_n := private.purge(v_req, 'correction_requests', format('t.id = any (%L::uuid[])', v_c)); v_sum := v_sum || jsonb_build_object('correction_requests', v_n); v_total := v_total + v_n;
    v_n := private.purge(v_req, 'payments', format('t.report_id = any (%L::uuid[])', v_r)); v_sum := v_sum || jsonb_build_object('payments', v_n); v_total := v_total + v_n;
    perform private.purge(v_req, 'report_snapshots', format('t.report_id = any (%L::uuid[])', v_r));
    v_n := private.purge(v_req, 'reports', format('t.id = any (%L::uuid[])', v_r)); v_sum := v_sum || jsonb_build_object('reports', v_n); v_total := v_total + v_n;
    v_n := private.purge(v_req, 'shifts', format('t.id = any (%L::uuid[])', v_s)); v_sum := v_sum || jsonb_build_object('shifts', v_n); v_total := v_total + v_n;
    -- submitted-hours batches: gone when all their reports are; otherwise brought up to date
    for v_t in select unnest(v_sub)::text loop
      perform private.sync_submission(v_req, v_t::uuid);
    end loop;
    v_n := private.purge(v_req, 'hour_submissions', format('t.period_end < %L::date and not exists (select 1 from public.reports r where r.submission_id = t.id)', v_cut));
    v_sum := v_sum || jsonb_build_object('submissions', v_n + (select count(*) from unnest(v_sub) x where not exists (select 1 from public.hour_submissions h where h.id = x))::integer);
    -- work groups with nothing left in them (an open one only when it's that old too)
    update public.notes n set work_group_id = null where n.work_group_id in (select g.id from public.work_groups g
      where not exists (select 1 from public.shifts s where s.work_group_id = g.id) and not exists (select 1 from public.reports r where r.work_group_id = g.id)
        and (g.status <> 'open' or g.opened_at < v_cutts));
    update public.correction_requests c set work_group_id = null where c.work_group_id in (select g.id from public.work_groups g
      where not exists (select 1 from public.shifts s where s.work_group_id = g.id) and not exists (select 1 from public.reports r where r.work_group_id = g.id)
        and (g.status <> 'open' or g.opened_at < v_cutts));
    perform private.purge(v_req, 'work_groups', format('not exists (select 1 from public.shifts s where s.work_group_id = t.id) and not exists (select 1 from public.reports r where r.work_group_id = t.id) and (t.status <> ''open'' or t.opened_at < %L::timestamptz)', v_cutts));
    -- a wage rate that was replaced before then (the rate in force on that day stays)
    v_n := private.purge(v_req, 'wage_rates', format('exists (select 1 from public.wage_rates w where w.employee_id = t.employee_id and w.effective_from > t.effective_from and w.effective_from <= %L::date)', v_cut));
    v_sum := v_sum || jsonb_build_object('wage_rates', v_n); v_total := v_total + v_n;
    perform private.purge(v_req, 'deleted_shifts', format('t.deleted_at < %L::timestamptz and t.purged_at is not null', v_cutts));
    v_n := private.purge(v_req, 'safety_checks', format('t.started_at < %L::timestamptz', v_cutts)); v_sum := v_sum || jsonb_build_object('safety_checks', v_n); v_total := v_total + v_n;
    v_n := private.purge(v_req, 'time_off_requests', format('t.end_date < %L::date', v_cut)); v_sum := v_sum || jsonb_build_object('time_off', v_n); v_total := v_total + v_n;
    -- receipts that are finished (paid, declined or cancelled); waiting ones stay
    v_n := private.purge(v_req, 'expenses', format('t.spent_on < %L::date and t.created_at < %L::timestamptz and t.status in (''paid'', ''declined'', ''cancelled'')', v_cut, v_cutts));
    v_sum := v_sum || jsonb_build_object('receipts', v_n); v_total := v_total + v_n;
    delete from public.location_failures where created_at < v_cutts;
    -- the change history of that time (it holds copies of those records)
    perform set_config('timeclock.clearing_history', 'on', true);
    delete from public.audit_log where occurred_at < v_cutts;
    get diagnostics v_n = row_count; v_sum := v_sum || jsonb_build_object('history', v_n);
    perform set_config('timeclock.clearing_history', 'off', true);

    -- people who left that long ago and have nothing left
    v_n := 0;
    if v_cs.records_delete_profiles then
      for v_e in
        select e.id, e.full_name from public.employees e join public.employee_access a on a.employee_id = e.id
         where a.role <> 'admin' and a.status <> 'active' and coalesce(a.status_changed_at, a.updated_at) < v_cutts
           and not exists (select 1 from public.shifts x where x.employee_id = e.id)
           and not exists (select 1 from public.reports x where x.employee_id = e.id)
           and not exists (select 1 from public.hour_submissions x where x.employee_id = e.id)
           and not exists (select 1 from public.payments x where x.employee_id = e.id or x.created_by = e.id or x.voided_by = e.id)
           and not exists (select 1 from public.work_groups x where x.employee_id = e.id)
           and not exists (select 1 from public.expenses x where x.employee_id = e.id)
           and not exists (select 1 from public.notes x where x.employee_id = e.id)
           and not exists (select 1 from public.correction_requests x where x.employee_id = e.id)
           and not exists (select 1 from public.deleted_shifts x where x.employee_id = e.id or x.deleted_by = e.id)
           and not exists (select 1 from public.shift_revisions x where x.changed_by = e.id)
           and not exists (select 1 from public.report_snapshots x where x.created_by = e.id)
      loop
        begin
          foreach v_t in array array['wage_rates', 'employee_preferences', 'employee_google_accounts', 'employee_access', 'access_requests', 'employees'] loop
            perform private.purge(v_req, v_t, case when v_t = 'employees' then format('t.id = %L', v_e.id) else format('t.employee_id = %L', v_e.id) end);
          end loop;
          v_n := v_n + 1;
        exception when others then
          v_keep := v_keep || v_e.full_name || '; ';   -- still linked to something: the profile stays
        end;
      end loop;
    end if;
    v_sum := v_sum || jsonb_build_object('profiles', v_n); v_total := v_total + v_n;

    perform set_config('timeclock.deleting_shift', 'off', true);
    -- the change history would keep a copy of every deleted row: only the Trash keeps one (until it's emptied)
    perform set_config('timeclock.clearing_history', 'on', true);
    delete from public.audit_log where occurred_at = now() and action = 'auto_delete_old_records' and operation <> 'INSERT';
    perform set_config('timeclock.clearing_history', 'off', true);
    if v_total = 0 and coalesce((v_sum ->> 'history')::int, 0) = 0 then
      raise exception 'nothing to delete' using errcode = 'TCNIL';   -- leaves no empty entry in the Trash
    end if;
    perform private.end_delete(v_req, v_sum || jsonb_build_object('auto', true, 'before', v_cut));
  exception when sqlstate 'TCNIL' then
    v_sum := jsonb_build_object('deleted', 0);
    v_total := 0;
  end;
  v_sum := v_sum || jsonb_build_object('deleted', v_total, 'before', v_cut, 'ran_at', now())
                 || case when v_keep <> '' then jsonb_build_object('kept_profiles', v_keep) else '{}'::jsonb end;
  if v_total > 0 then update public.company_settings set records_last_run = v_sum where id; end if;
  return v_sum;
end;
$$;

create or replace function private.run_daily_cleanup()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_rec jsonb;
begin
  begin
    v_rec := private.auto_delete_old_records();
  exception when others then
    v_rec := jsonb_build_object('error', sqlerrm, 'ran_at', now());
    update public.company_settings set records_last_run = v_rec where id;
  end;
  return jsonb_build_object('notifications', private.purge_old_notifications(), 'photos', private.auto_delete_old_photos(),
                            'messages', private.purge_old_messages(), 'records', coalesce((v_rec ->> 'deleted')::int, 0))
         || case when v_rec ? 'error' then jsonb_build_object('records_error', v_rec ->> 'error') else '{}'::jsonb end;
end;
$$;

-- administrators: what would be deleted now (nothing is deleted)
create or replace function public.admin_old_records_preview()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_cut date := private.records_cutoff(); v_cs public.company_settings := private.settings();
  v_cutts timestamptz;
begin
  v_cutts := (v_cut::timestamp at time zone v_cs.time_zone);
  return jsonb_build_object('before', v_cut,
    'shifts', (select count(*) from public.shifts s where private.local_date(s.clock_in_at) < v_cut and s.clock_out_at is not null
                 and not exists (select 1 from public.reports r where r.work_group_id = s.work_group_id and (r.period_end >= v_cut
                   or exists (select 1 from public.payments p where p.report_id = r.id and p.created_at >= v_cutts)))),
    'reports', (select count(*) from public.reports r where r.period_end < v_cut
                  and not exists (select 1 from public.payments p where p.report_id = r.id and p.created_at >= v_cutts)),
    'safety_checks', (select count(*) from public.safety_checks where started_at < v_cutts),
    'receipts', (select count(*) from public.expenses where spent_on < v_cut and created_at < v_cutts and status in ('paid', 'declined', 'cancelled')),
    'time_off', (select count(*) from public.time_off_requests where end_date < v_cut),
    'oldest', (select private.local_date(min(clock_in_at)) from public.shifts),
    'last_run', v_cs.records_last_run);
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Receipt photos of deleted receipts: removed when the Trash is emptied
-- ---------------------------------------------------------------------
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
  -- and receipt photos of deleted receipts
  insert into private.receipt_trash (path)
  select d.data ->> 'photo_path' from public.deleted_records d
   where d.action_id = any (v_ids) and d.table_name = 'expenses' and nullif(d.data ->> 'photo_path', '') is not null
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

create or replace function public.admin_receipt_trash()
returns text[]
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select array_agg(path order by deleted_at) from (select path, deleted_at from private.receipt_trash order by deleted_at limit 500) t), '{}');
end;
$$;
create or replace function public.admin_receipt_trash_done(p_paths text[])
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  delete from private.receipt_trash t
   where t.path = any (coalesce(p_paths, '{}'))
     and not exists (select 1 from storage.objects o where o.bucket_id = 'receipts' and o.name = t.path);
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
    'message_auto_delete', 'message_keep_days', 'policy_required',
    'records_auto_delete', 'records_keep_months', 'records_delete_profiles'];
begin
  if jsonb_typeof(p) <> 'object' then raise exception 'Settings must be an object' using errcode = '22023'; end if;
  if p ? 'records_keep_months' and (jsonb_typeof(p -> 'records_keep_months') <> 'number' or (p ->> 'records_keep_months')::numeric < 49) then
    raise exception 'Employee records must be kept for at least 4 years and 1 month' using errcode = '22023';
  end if;
  if p ? 'records_keep_months' and (p ->> 'records_keep_months')::numeric > 600 then
    raise exception 'Choose 50 years or less' using errcode = '22023';
  end if;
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
  -- old employee records are deleted with the daily clean-up (or "Clean up now"), never the moment a setting changes
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Permissions
-- ---------------------------------------------------------------------
revoke all on private.receipt_trash from public, anon, authenticated;
revoke all on function private.records_cutoff(), private.auto_delete_old_records(boolean), private.run_daily_cleanup(),
  private.trash_purge(text, uuid, boolean) from public, anon, authenticated;
revoke all on function public.admin_old_records_preview(), public.admin_receipt_trash(), public.admin_receipt_trash_done(text[]),
  public.admin_update_settings(jsonb) from public, anon, authenticated;
grant execute on function public.admin_old_records_preview(), public.admin_receipt_trash(), public.admin_receipt_trash_done(text[]),
  public.admin_update_settings(jsonb) to authenticated;

commit;
