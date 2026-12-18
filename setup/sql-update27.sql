-- =====================================================================
--  SHIFTORA — DATABASE STEP AA: merge an employee's hours into one batch
--  Run AFTER steps A to Z. SQL Editor -> New query -> paste -> Run.
--  (Also: each scheduled job now carries its job site's position, so
--  employees see the weather for that day in My schedule.)
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  An administrator can put several submitted batches of the same employee
--  together into one batch, and can also add that person's hours that
--  aren't submitted yet. Nothing is lost: every shift and report keeps its
--  numbers; only the grouping changes. Batches with a payment recorded
--  can't be merged.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

create or replace function public.admin_merge_submissions(p_request_id uuid, p_into uuid, p_from uuid[], p_add_open boolean default false, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin  uuid := private.require_admin();
  v_into   public.hour_submissions;
  v_from   uuid[] := array(select distinct x from unnest(coalesce(p_from, '{}')) x where x is distinct from p_into);
  v_prev   public.delete_actions;
  v_g      record;
  v_r      jsonb;
  v_open   integer := 0;
  v_notes  text;
  v_moved  integer := 0;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_prev from public.delete_actions where id = p_request_id;
  if found then return v_prev.summary || jsonb_build_object('repeated_request', true); end if;
  select * into v_into from public.hour_submissions where id = p_into for update;
  if not found then raise exception 'Batch not found' using errcode = 'P0002'; end if;
  if cardinality(v_from) = 0 and not coalesce(p_add_open, false) then
    raise exception 'Choose at least one more batch, or add the hours that aren’t submitted yet' using errcode = '22023';
  end if;
  if exists (select 1 from unnest(v_from) x where not exists (select 1 from public.hour_submissions h where h.id = x)) then
    raise exception 'Batch not found' using errcode = 'P0002';
  end if;
  if exists (select 1 from public.hour_submissions h where h.id = any (v_from) and h.employee_id <> v_into.employee_id) then
    raise exception 'Only batches of the same employee can be merged' using errcode = '22023';
  end if;
  -- nothing paid: payments belong to reports and batches, so they must stay where they are
  if exists (select 1 from public.hour_submissions h where h.id = any (v_from || p_into) and (h.status <> 'submitted' or coalesce(h.amount_paid, 0) > 0))
     or exists (select 1 from public.reports r join public.payments p on p.report_id = r.id and p.voided_at is null
                 where r.submission_id = any (v_from || p_into)) then
    raise exception 'A batch with a payment recorded can’t be merged' using errcode = '22023';
  end if;
  if coalesce(p_add_open, false) and exists (select 1 from public.shifts where employee_id = v_into.employee_id and clock_out_at is null) then
    raise exception 'This person is on the clock. Their open hours can be added after they clock out.' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_into.employee_id::text, 0));

  -- the batches that go away are recorded like a delete (so a restore never brings them back), with nothing to restore
  perform private.begin_delete(p_request_id, 'merge_submissions', p_into::text, v_into.employee_id,
    'Merged hours of ' || coalesce(private.person_name(v_into.employee_id), 'an employee'), p_reason);
  perform set_config('app.audit_action', 'admin_merge_submissions', true);

  select string_agg(employee_note, E'\n' order by submitted_at) into v_notes
    from public.hour_submissions where (id = p_into or id = any (v_from)) and nullif(btrim(employee_note), '') is not null;
  update public.reports set submission_id = p_into where submission_id = any (v_from);
  get diagnostics v_moved = row_count;
  if cardinality(v_from) > 0 then
    perform private.purge(p_request_id, 'hour_submissions', format('t.id = any (%L::uuid[])', v_from));
  end if;

  -- hours that aren't submitted yet join the batch (each work group gets its report, as when the employee submits)
  if coalesce(p_add_open, false) then
    for v_g in
      select g.id from public.work_groups g
       where g.employee_id = v_into.employee_id and g.status in ('open', 'returned')
         and exists (select 1 from public.shifts s where s.work_group_id = g.id and s.clock_out_at is not null)
       order by g.opened_at
    loop
      perform set_config('timeclock.admin_delete', 'off', true);
      v_r := private.submit_report_for(v_into.employee_id, v_g.id, gen_random_uuid(), null);
      perform set_config('timeclock.admin_delete', 'on', true);
      perform set_config('app.audit_action', 'admin_merge_submissions', true);
      update public.reports set submission_id = p_into where id = (v_r ->> 'report_id')::uuid;
      v_open := v_open + 1;
    end loop;
  end if;

  update public.hour_submissions h
     set (period_start, period_end, shift_count, net_minutes, estimated_amount) =
         (select min(r.period_start), max(r.period_end),
                 coalesce(sum(jsonb_array_length(sn.snapshot -> 'shifts')), 0)::integer,
                 coalesce(sum(r.snapshot_net_minutes), 0), sum(r.snapshot_estimated_amount)
            from public.reports r
            join public.report_snapshots sn on sn.report_id = r.id and sn.version = r.submission_count
           where r.submission_id = h.id),
         employee_note = left(v_notes, 2000)
   where h.id = p_into
  returning * into v_into;

  -- the merged-away batches can't be brought back from the Trash (their hours are in this batch now)
  perform set_config('timeclock.trash', 'on', true);
  update public.deleted_records set data = '{}'::jsonb where action_id = p_request_id;
  update public.delete_actions set purged_at = now() where id = p_request_id;
  perform set_config('timeclock.trash', 'off', true);

  return private.end_delete(p_request_id, jsonb_build_object('submission_id', p_into, 'merged', cardinality(v_from), 'reports_moved', v_moved,
    'open_added', v_open, 'shift_count', v_into.shift_count, 'net_minutes', v_into.net_minutes, 'estimated_amount', v_into.estimated_amount));
end;
$$;

-- the schedule as an employee sees it: plus the job site's position (for the weather), never read times
create or replace function private.message_json(p_message uuid, p_employee uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('id', m.id, 'kind', m.kind, 'work_date', m.work_date, 'start_time', to_char(m.start_time, 'HH24:MI'),
           'worksite_id', m.worksite_id, 'worksite_label', w.label,
           'address', nullif(concat_ws(', ', w.street, w.locality), ''),
           'latitude', coalesce(w.latitude, (select s.clock_in_latitude from public.shifts s where s.worksite_id = w.id and s.clock_in_latitude is not null order by s.clock_in_at desc limit 1)),
           'longitude', coalesce(w.longitude, (select s.clock_in_longitude from public.shifts s where s.worksite_id = w.id and s.clock_in_longitude is not null order by s.clock_in_at desc limit 1)),
           'title', m.title, 'body', m.body, 'ask_confirm', m.ask_confirm,
           'created_at', m.created_at, 'updated_at', m.updated_at, 'cancelled', m.cancelled_at is not null,
           'from', private.person_name(m.created_by), 'confirmed_at', r.confirmed_at)
    from public.crew_messages m
    join public.crew_message_recipients r on r.message_id = m.id and r.employee_id = p_employee
    left join public.worksites w on w.id = m.worksite_id
   where m.id = p_message;
$$;
revoke all on function private.message_json(uuid, uuid) from public, anon, authenticated;

revoke all on function public.admin_merge_submissions(uuid, uuid, uuid[], boolean, text) from public, anon, authenticated;
grant execute on function public.admin_merge_submissions(uuid, uuid, uuid[], boolean, text) to authenticated;

commit;
