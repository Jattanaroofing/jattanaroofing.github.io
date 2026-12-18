-- =====================================================================
--  SHIFTORA — DATABASE STEP AD: mark submitted hours as not submitted
--  Run AFTER steps A to AC. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  An administrator can put a batch of submitted hours (or one report)
--  back to "not submitted". Every shift and its hours stay exactly as they
--  are; they're just not submitted any more, so they can be checked,
--  changed and submitted again. Hours with a payment recorded can't be put
--  back (void the payment first). The employee is told.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- the employee's bell: "your hours are back to not submitted"
alter table public.employee_notifications drop constraint if exists employee_notifications_kind_check;
alter table public.employee_notifications add constraint employee_notifications_kind_check
  check (kind in ('schedule', 'notice', 'time_off', 'expense', 'hours'));

-- puts one report back; its shifts become "not submitted" again (shared by both functions below)
create or replace function private.unsubmit_report(p_action uuid, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_r public.reports; v_min numeric; v_n integer;
begin
  select * into v_r from public.reports where id = p_report_id for update;
  if not found then raise exception 'Report not found (it may already be deleted)' using errcode = 'P0002'; end if;
  if v_r.payment_status <> 'unpaid' or coalesce(v_r.amount_paid, 0) > 0
     or exists (select 1 from public.payments p where p.report_id = v_r.id and p.voided_at is null) then
    raise exception 'These hours have a payment recorded, so they can’t be put back to not submitted. Void the payment first.' using errcode = '22023';
  end if;
  select coalesce(sum(net_minutes), 0), count(*) into v_min, v_n from public.shifts where work_group_id = v_r.work_group_id;
  perform private.delete_report(p_action, p_report_id, false, p_reason);
  return jsonb_build_object('reports', 1, 'shifts', v_n, 'net_minutes', v_min, 'period_start', v_r.period_start, 'period_end', v_r.period_end,
                            'submission_id', v_r.submission_id, 'employee_id', v_r.employee_id);
end;
$$;

-- the record of it isn't something to restore (the hours are already back); it says what was done
create or replace function private.finish_unsubmit(p_action uuid, p_employee uuid, p_from date, p_to date, p_summary jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform set_config('timeclock.trash', 'on', true);
  update public.deleted_records set data = '{}'::jsonb where action_id = p_action;
  update public.delete_actions set purged_at = now() where id = p_action;
  perform set_config('timeclock.trash', 'off', true);
  perform private.notify_employee(p_employee, 'hours', 'Hours back to not submitted',
    'Your hours for ' || to_char(p_from, 'Mon FMDD') || case when p_to is distinct from p_from then ' – ' || to_char(p_to, 'Mon FMDD') else '' end
      || ' are back to not submitted. Check them and submit them again when they’re right.', 'hours', null, '{}'::jsonb);
  return private.end_delete(p_action, p_summary);
end;
$$;

-- a whole batch of submitted hours (Hours to pay)
create or replace function public.admin_unsubmit_submission(p_submission_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_h    public.hour_submissions;
  v_prev jsonb;
  v_rid  uuid;
  v_one  jsonb;
  v_rep  integer := 0;
  v_sh   integer := 0;
  v_min  numeric := 0;
begin
  perform private.require_admin();
  select * into v_h from public.hour_submissions where id = p_submission_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Submitted hours not found (they may already be back to not submitted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'unsubmit_submission', p_submission_id::text, v_h.employee_id,
    'Back to not submitted: ' || coalesce(private.person_name(v_h.employee_id), '') || ', ' || coalesce(to_char(v_h.period_start, 'YYYY-MM-DD'), '') || ' – ' || coalesce(to_char(v_h.period_end, 'YYYY-MM-DD'), ''), p_reason);
  if v_prev is not null then return v_prev; end if;
  if v_h.status <> 'submitted' or coalesce(v_h.amount_paid, 0) > 0 then
    raise exception 'These hours have a payment recorded, so they can’t be put back to not submitted. Void the payment first.' using errcode = '22023';
  end if;
  for v_rid in select id from public.reports where submission_id = p_submission_id order by period_start loop
    v_one := private.unsubmit_report(p_request_id, v_rid, p_reason);
    v_rep := v_rep + 1; v_sh := v_sh + (v_one ->> 'shifts')::int; v_min := v_min + (v_one ->> 'net_minutes')::numeric;
  end loop;
  perform private.purge(p_request_id, 'hour_submissions', format('t.id = %L', p_submission_id));
  return private.finish_unsubmit(p_request_id, v_h.employee_id, v_h.period_start, v_h.period_end,
    jsonb_build_object('submissions', 1, 'reports', v_rep, 'shifts', v_sh, 'net_minutes', v_min, 'employee_id', v_h.employee_id));
end;
$$;

-- one report (a report's sheet)
create or replace function public.admin_unsubmit_report(p_report_id uuid, p_reason text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_r public.reports; v_prev jsonb; v_one jsonb;
begin
  perform private.require_admin();
  select * into v_r from public.reports where id = p_report_id;
  if not found and not exists (select 1 from public.delete_actions where id = p_request_id) then
    raise exception 'Report not found (it may already be back to not submitted)' using errcode = 'P0002';
  end if;
  v_prev := private.begin_delete(p_request_id, 'unsubmit_report', p_report_id::text, v_r.employee_id,
    'Back to not submitted: ' || coalesce(private.person_name(v_r.employee_id), '') || ', ' || coalesce(to_char(v_r.period_start, 'YYYY-MM-DD'), '') || ' – ' || coalesce(to_char(v_r.period_end, 'YYYY-MM-DD'), ''), p_reason);
  if v_prev is not null then return v_prev; end if;
  v_one := private.unsubmit_report(p_request_id, p_report_id, p_reason);
  perform private.sync_submission(p_request_id, (v_one ->> 'submission_id')::uuid);
  return private.finish_unsubmit(p_request_id, v_r.employee_id, v_r.period_start, v_r.period_end,
    (v_one - 'submission_id' - 'period_start' - 'period_end'));
end;
$$;

-- employees may switch these alerts off on their phone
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
  select array_agg(k) into v_bad from unnest(coalesce(p_off_kinds, '{}')) k where k not in ('schedule', 'notice', 'time_off', 'expense', 'hours');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_me, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth, device = excluded.device,
         off_kinds = (select coalesce(array_agg(k), '{}') from unnest(public.push_subscriptions.off_kinds) k where k not in ('schedule', 'notice', 'time_off', 'expense', 'hours'))
                     || excluded.off_kinds,
         fail_count = 0, last_error = null;
  return public.my_push_status();
end;
$$;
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
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense',
                   'schedule', 'notice', 'hours');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$$;

revoke all on function private.unsubmit_report(uuid, uuid, text), private.finish_unsubmit(uuid, uuid, date, date, jsonb) from public, anon, authenticated;
revoke all on function public.admin_unsubmit_submission(uuid, text, uuid), public.admin_unsubmit_report(uuid, text, uuid),
  public.save_my_push_subscription(text, text, text, text, text[]), public.admin_save_push_subscription(text, text, text, text, text[])
  from public, anon, authenticated;
grant execute on function public.admin_unsubmit_submission(uuid, text, uuid), public.admin_unsubmit_report(uuid, text, uuid),
  public.save_my_push_subscription(text, text, text, text, text[]), public.admin_save_push_subscription(text, text, text, text, text[])
  to authenticated;

commit;
