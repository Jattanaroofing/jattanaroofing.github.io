-- =====================================================================
--  SHIFTORA — DATABASE STEP P: app designs (themes)
--  Run AFTER steps A to O. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Saves each person's chosen app design (Settings -> App design), so it
--  follows them to every phone and computer they sign in on.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.employee_preferences add column if not exists app_design text not null default 'standard';
alter table public.employee_preferences drop constraint if exists employee_preferences_app_design_check;
alter table public.employee_preferences add constraint employee_preferences_app_design_check
  check (app_design in ('standard', 'glass-light', 'glass-dark', 'glass-aurora', 'glass-sunset', 'glass-ocean',
                        'neon', 'graphite', 'paper', 'blueprint', 'roofline', 'cedar', 'nordic', 'terminal', 'candy', 'gold'));

create or replace function public.set_my_app_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('standard', 'glass-light', 'glass-dark', 'glass-aurora', 'glass-sunset', 'glass-ocean',
                                          'neon', 'graphite', 'paper', 'blueprint', 'roofline', 'cedar', 'nordic', 'terminal', 'candy', 'gold') then
    raise exception 'Unknown app design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_app_design', true);
  insert into public.employee_preferences (employee_id, app_design) values (v_me, p_design)
  on conflict (employee_id) do update set app_design = excluded.app_design;
end;
$$;
revoke all on function public.set_my_app_design(text) from public, anon, authenticated;
grant execute on function public.set_my_app_design(text) to authenticated;

commit;
