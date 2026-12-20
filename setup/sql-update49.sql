-- =====================================================================
--  SHIFTORA — DATABASE STEP AW: IncAtor can see which job sites are Completed (read-only)
--  Run AFTER step AV. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  IncAtor emails an invoice automatically when a job is Completed, even when IncAtor is closed. Every 5 minutes
--  IncAtor's server asks Shiftora which job sites are Completed, with this function:
--    public.incator_worksites(p_key) → the newest 2000 job sites (oldest first): id, label, street, locality,
--    incator_key, incator_address, is_active, completed_at, completed_auto, created_at.
--  - Same key and same check as incator_push (the IncAtor link key). A wrong key gets "not linked".
--  - Only IncAtor's server can call it (anon, with the link key). Signed-in users can't.
--  - It only reads. It never changes anything in Shiftora; Shiftora still marks job sites Completed its own way.
--  Keep this function, and the meaning of those fields, in every future Shiftora version (IncAtor relies on them).
--  Nothing else changes: IncAtor instant (incator_push) and everything from earlier steps stay as they are.
--  Safe to run again (and fine if you already ran IncAtor's copy of it). Supabase shows "Success. No rows returned".
-- =====================================================================
begin;
create or replace function public.incator_worksites(p_key text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  l private.incator_link;
begin
  select * into l from private.incator_link where id;
  if not found or p_key is null or length(p_key) < 20 or l.key is distinct from p_key then
    raise exception 'not linked' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', w.id, 'label', w.label, 'street', w.street, 'locality', w.locality,
             'incator_key', w.incator_key, 'incator_address', w.incator_address,
             'is_active', w.is_active, 'completed_at', w.completed_at, 'completed_auto', w.completed_auto,
             'created_at', w.created_at) order by w.created_at)
      from (select * from public.worksites order by created_at desc limit 2000) w
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.incator_worksites(text) from public, authenticated;
grant execute on function public.incator_worksites(text) to anon;
commit;
notify pgrst, 'reload schema';
