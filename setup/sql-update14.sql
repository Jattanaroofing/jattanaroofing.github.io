-- =====================================================================
--  SHIFTORA — DATABASE STEP N: six more glass clock designs
--  Run AFTER steps A to M. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Lets employees choose the new designs: Liquid glass, Frost, Prism,
--  Rose glass, Smoked glass and Sea glass.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.employee_preferences drop constraint if exists employee_preferences_clock_design_check;
alter table public.employee_preferences add constraint employee_preferences_clock_design_check
  check (clock_design in ('classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit',
                          'liquid', 'frost', 'prism', 'rose', 'smoke', 'seaglass'));

create or replace function public.set_my_clock_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('classic', 'neon', 'aurora', 'minimal', 'sunset', 'ocean', 'galaxy', 'retro', 'gold', 'glass', 'orbit',
                                          'liquid', 'frost', 'prism', 'rose', 'smoke', 'seaglass') then
    raise exception 'Unknown clock design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_clock_design', true);
  insert into public.employee_preferences (employee_id, clock_design) values (v_me, p_design)
  on conflict (employee_id) do update set clock_design = excluded.clock_design;
end;
$$;
revoke all on function public.set_my_clock_design(text) from public, anon, authenticated;
grant execute on function public.set_my_clock_design(text) to authenticated;

commit;
