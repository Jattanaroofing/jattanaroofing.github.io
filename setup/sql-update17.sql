-- =====================================================================
--  SHIFTORA — DATABASE STEP Q: new app designs and glass opacity
--  Run AFTER steps A to O (step P is included here, so it can be skipped).
--  SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Saves each person's app design (now with the new glass designs) and how
--  see-through the glass is (Settings -> Glass opacity).
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.employee_preferences add column if not exists app_design text not null default 'standard';
alter table public.employee_preferences add column if not exists glass_opacity integer;
alter table public.employee_preferences drop constraint if exists employee_preferences_app_design_check;
-- designs that were removed go back to the standard look
update public.employee_preferences set app_design = 'standard'
 where app_design not in ('standard', 'glass-aurora', 'glass-borealis', 'glass-nebula', 'glass-lagoon', 'glass-ember', 'glass-ocean', 'glass-dark',
                          'glass-light', 'glass-sunset', 'glass-sakura', 'glass-iris', 'neon', 'graphite', 'cedar', 'nordic', 'terminal');
alter table public.employee_preferences add constraint employee_preferences_app_design_check
  check (app_design in ('standard', 'glass-aurora', 'glass-borealis', 'glass-nebula', 'glass-lagoon', 'glass-ember', 'glass-ocean', 'glass-dark',
                        'glass-light', 'glass-sunset', 'glass-sakura', 'glass-iris', 'neon', 'graphite', 'cedar', 'nordic', 'terminal'));
alter table public.employee_preferences drop constraint if exists employee_preferences_glass_opacity_check;
alter table public.employee_preferences add constraint employee_preferences_glass_opacity_check check (glass_opacity is null or glass_opacity between 10 and 95);

create or replace function public.set_my_app_design(p_design text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_design is null or p_design not in ('standard', 'glass-aurora', 'glass-borealis', 'glass-nebula', 'glass-lagoon', 'glass-ember', 'glass-ocean', 'glass-dark',
                                          'glass-light', 'glass-sunset', 'glass-sakura', 'glass-iris', 'neon', 'graphite', 'cedar', 'nordic', 'terminal') then
    raise exception 'Unknown app design' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_app_design', true);
  insert into public.employee_preferences (employee_id, app_design) values (v_me, p_design)
  on conflict (employee_id) do update set app_design = excluded.app_design;
end;
$$;

-- null = the design's own glass
create or replace function public.set_my_glass_opacity(p_opacity integer)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_me uuid := private.current_employee_id();
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_opacity is not null and (p_opacity < 10 or p_opacity > 95) then
    raise exception 'Glass opacity must be 10 to 95 percent.' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'set_my_glass_opacity', true);
  insert into public.employee_preferences (employee_id, glass_opacity) values (v_me, p_opacity)
  on conflict (employee_id) do update set glass_opacity = excluded.glass_opacity;
end;
$$;

revoke all on function public.set_my_app_design(text), public.set_my_glass_opacity(integer) from public, anon, authenticated;
grant execute on function public.set_my_app_design(text), public.set_my_glass_opacity(integer) to authenticated;

commit;
