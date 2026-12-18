-- =====================================================================
--  SHIFTORA — DATABASE STEP AQ: Ask Shiftora learns from how people use it
--  Run AFTER step AP. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  - Ask Shiftora remembers how people here word things. When it didn't understand and someone tapped what they meant
--    (or asked again another way), it learns that wording. Next time it understands it straight away, for everyone with
--    the same role (admins learn from admins, employees from employees).
--  - 👍 / 👎 on every answer: 👎 makes it forget a wording it learned wrongly.
--  - Each person's own most-asked questions are shown first in their chat.
--  - Admin settings → Ask Shiftora: what it has learned (forget any of it), questions it couldn't answer yet, and a switch.
--  - Questions are kept for 90 days, never with who asked (the admin list shows no names), and only through these functions.
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. When it finishes, Supabase shows
--  "Success. No rows returned".
-- =====================================================================
begin;

alter table public.company_settings add column if not exists ask_learning boolean not null default true;

create table if not exists public.ask_log (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid(),
  scope       text not null check (scope in ('admin', 'employee')),
  question    text not null check (char_length(question) between 1 and 300),
  norm        text not null check (char_length(norm) <= 300),
  outcome     text not null check (outcome in ('answered', 'guide', 'action', 'learned', 'unknown')),
  target      text check (char_length(target) <= 300),
  helpful     boolean,
  created_at  timestamptz not null default now()
);
create index if not exists ask_log_scope_idx on public.ask_log (scope, created_at desc);
create index if not exists ask_log_user_idx on public.ask_log (user_id, created_at desc);
create index if not exists ask_log_age_idx on public.ask_log (created_at);
alter table public.ask_log enable row level security;   -- no policies: only through the functions below

create table if not exists public.ask_memory (
  id           uuid primary key default gen_random_uuid(),
  scope        text not null check (scope in ('admin', 'employee')),
  phrase       text not null check (char_length(phrase) between 2 and 300),
  target       text not null check (char_length(target) between 3 and 300),
  label        text check (char_length(label) <= 200),
  uses         int not null default 1,
  last_used_at timestamptz not null default now(),
  created_at   timestamptz not null default now(),
  unique (scope, phrase)
);
alter table public.ask_memory enable row level security;   -- no policies: only through the functions below

create or replace function private.ask_scope()
returns text
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_member();
  return case when private.is_admin() then 'admin' else 'employee' end;
end;
$$;

-- every question: what happened to it (kept 90 days; who asked is never shown to anyone)
create or replace function public.ask_note(p_question text, p_norm text, p_outcome text, p_target text)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_scope text := private.ask_scope();
  v_id    uuid;
begin
  if not (private.settings()).ask_learning then return null; end if;
  if nullif(btrim(p_question), '') is null then return null; end if;
  insert into public.ask_log (scope, question, norm, outcome, target)
  values (v_scope, left(btrim(p_question), 300), left(coalesce(p_norm, ''), 300), p_outcome, left(p_target, 300))
  returning id into v_id;
  delete from public.ask_log where created_at < now() - interval '90 days';   -- kept 90 days
  if p_outcome = 'learned' then
    update public.ask_memory set uses = uses + 1, last_used_at = now() where scope = v_scope and phrase = left(p_norm, 300);
  end if;
  return v_id;
end;
$$;

-- learn: this wording means that (a question or a step-by-step guide)
create or replace function public.ask_learn(p_phrase text, p_target text, p_label text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_scope text := private.ask_scope();
begin
  if not (private.settings()).ask_learning then return; end if;
  if char_length(btrim(coalesce(p_phrase, ''))) < 2 or p_target !~ '^(ask|guide):' then return; end if;
  insert into public.ask_memory (scope, phrase, target, label)
  values (v_scope, left(btrim(p_phrase), 300), left(p_target, 300), left(p_label, 200))
  on conflict (scope, phrase) do update set target = excluded.target, label = excluded.label, uses = public.ask_memory.uses + 1, last_used_at = now();
  delete from public.ask_memory where id in (select id from public.ask_memory where scope = v_scope
                                              order by uses desc, last_used_at desc offset 500);
end;
$$;

-- 👍 / 👎 on an answer (only your own); 👎 on a learned answer forgets that wording
create or replace function public.ask_feedback(p_id uuid, p_helpful boolean)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_scope text := private.ask_scope();
  r       public.ask_log;
  v_forgot boolean := false;
begin
  update public.ask_log set helpful = p_helpful where id = p_id and user_id = auth.uid() returning * into r;
  if r.id is null then return jsonb_build_object('ok', false); end if;
  if p_helpful is false and r.outcome = 'learned' then
    delete from public.ask_memory where scope = v_scope and phrase = r.norm;
    v_forgot := found;
  end if;
  return jsonb_build_object('ok', true, 'forgot', v_forgot);
end;
$$;

-- what the chat needs: the learned wordings for your role, and your own most-asked questions
create or replace function public.ask_brain()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_scope text := private.ask_scope();
begin
  return jsonb_build_object(
    'on', (private.settings()).ask_learning,
    'memory', coalesce((select jsonb_agg(jsonb_build_object('phrase', phrase, 'target', target, 'label', label, 'uses', uses) order by uses desc)
                          from public.ask_memory where scope = v_scope), '[]'),
    'mine', coalesce((select jsonb_agg(x.q order by x.n desc, x.last desc) from (
                        select (array_agg(question order by created_at desc))[1] as q, count(*) as n, max(created_at) as last
                          from public.ask_log
                         where user_id = auth.uid() and created_at > now() - interval '60 days'
                           and outcome in ('answered', 'guide', 'learned') and helpful is not false
                         group by norm having count(*) >= 2
                         order by count(*) desc, max(created_at) desc limit 6) x), '[]'));
end;
$$;

-- Admin settings → Ask Shiftora
create or replace function public.admin_ask_insights()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return jsonb_build_object(
    'on', (private.settings()).ask_learning,
    'learned', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'scope', scope, 'phrase', phrase, 'label', label, 'target', target, 'uses', uses,
                                                             'last_used_at', last_used_at) order by last_used_at desc)
                           from public.ask_memory), '[]'),
    'unknown', coalesce((select jsonb_agg(jsonb_build_object('question', x.q, 'scope', x.scope, 'times', x.n, 'last', x.last) order by x.last desc)
                           from (select (array_agg(question order by created_at desc))[1] as q, scope, count(*) as n, max(created_at) as last
                                   from public.ask_log where outcome = 'unknown' and created_at > now() - interval '30 days'
                                  group by scope, norm order by max(created_at) desc limit 40) x), '[]'),
    'stats', (select jsonb_build_object('asked', count(*), 'understood', count(*) filter (where outcome <> 'unknown'),
                                        'helpful', count(*) filter (where helpful), 'not_helpful', count(*) filter (where helpful is false))
                from public.ask_log where created_at > now() - interval '30 days'));
end;
$$;

create or replace function public.admin_ask_forget(p_id uuid)   -- null: forget everything it learned
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_id is null then delete from public.ask_memory where true; else delete from public.ask_memory where id = p_id; end if;
end;
$$;

CREATE OR REPLACE FUNCTION public.admin_update_settings(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    'records_auto_delete', 'records_keep_months', 'records_delete_profiles',
    'site_auto_complete', 'site_complete_days',
    'rain_alert', 'rain_alert_time', 'rain_alert_chance', 'weekly_summary', 'weekly_summary_hour',
    'incator_sites', 'incator_time', 'incator_jobs', 'incator_daily', 'stat_pay_auto', 'stat_notice', 'stat_notice_days', 'ask_learning'];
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
  if p ?| array['site_auto_complete', 'site_complete_days'] then perform private.auto_complete_sites(); end if;
  if p ?| array['stat_notice', 'stat_notice_days'] then perform private.stat_notice_tick(); end if;
  -- old employee records are deleted with the daily clean-up (or "Clean up now"), never the moment a setting changes
end;
$function$;


revoke all on function private.ask_scope() from public, anon, authenticated;
revoke all on function public.ask_note(text, text, text, text), public.ask_learn(text, text, text), public.ask_feedback(uuid, boolean),
  public.ask_brain(), public.admin_ask_insights(), public.admin_ask_forget(uuid) from public, anon;
grant execute on function public.ask_note(text, text, text, text), public.ask_learn(text, text, text), public.ask_feedback(uuid, boolean),
  public.ask_brain(), public.admin_ask_insights(), public.admin_ask_forget(uuid) to authenticated;
revoke all on table public.ask_log, public.ask_memory from anon, authenticated;

commit;

notify pgrst, 'reload schema';
