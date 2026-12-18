-- =====================================================================
--  SHIFTORA — DATABASE STEP AU: "lunch and clock-out together" in the work app policy
--  Run AFTER step AT. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Adds this paragraph to the end of your current work app policy, as a new version:
--    "Lunch and clock-out together: when you work at the same job site as a coworker and you tap Start lunch or
--     Clock out within 5 minutes after that coworker, your lunch start or clock-out is recorded at the coworker's
--     earlier time, and your paid time is counted to that time. You won't get an alert each time this happens.
--     Your recorded times are always in your shift details."
--  - The 5 follows the minutes in Admin settings -> Clock-out and lunch ({together_minutes} in the policy text).
--  - Everyone is asked to read and accept the new version the next time they open Shiftora (if "Employees must
--    read and accept the policy" is on). The copies they accepted before are kept.
--  - Your own changes to the policy text are kept; the paragraph is only added once.
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again. When it finishes, Supabase shows "Success. No rows returned".
-- =====================================================================
begin;

-- the text as employees read it (and as it's kept in their copy): {together_minutes} is the minutes setting
create or replace function private.render_policy(p_text text)
returns text
language sql stable security definer set search_path = ''
as $$
  select replace(replace(replace(p_text, '{company}', c.company_name),
                 '{contact}', 'the office' || coalesce(' (' || coalesce(nullif(btrim(c.contact_phone), ''), nullif(btrim(c.contact_email), '')) || ')', '')),
                 '{together_minutes}', coalesce(c.match_minutes, 5)::text)
    from public.company_settings c where c.id;
$$;
revoke all on function private.render_policy(text) from public, anon, authenticated;

do $$
declare
  v_p public.employee_policies;
begin
  select * into v_p from public.employee_policies order by version desc limit 1;
  if v_p.id is not null and position('Lunch and clock-out together' in v_p.body) = 0 then
    insert into public.employee_policies (version, title, body)
    values (v_p.version + 1, v_p.title,
            rtrim(v_p.body) || E'\n\n'
            || 'Lunch and clock-out together: when you work at the same job site as a coworker and you tap Start lunch or Clock out '
            || 'within {together_minutes} minutes after that coworker, your lunch start or clock-out is recorded at the coworker''s earlier time, '
            || 'and your paid time is counted to that time. You won''t get an alert each time this happens. '
            || 'Your recorded times are always in your shift details.');
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
