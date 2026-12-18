-- =====================================================================
--  SHIFTORA — DATABASE STEP V: Snapora job pages (labels, description, customer, to-dos)
--  Run AFTER steps A to U. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  Every Snapora photo group gets:
--  * labels (for example "Re-roof", "Gutters"), a description and a customer name,
--  * a to-do list that the crew can tick off.
--  Anyone who can see a group's photos can see and change these; administrators always can.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

alter table public.photo_groups add column if not exists description   text;
alter table public.photo_groups add column if not exists customer_name text;
alter table public.photo_groups add column if not exists tags          text[] not null default '{}';
alter table public.photo_groups drop constraint if exists photo_groups_description_check;
alter table public.photo_groups add constraint photo_groups_description_check check (description is null or length(description) <= 4000);
alter table public.photo_groups drop constraint if exists photo_groups_customer_check;
alter table public.photo_groups add constraint photo_groups_customer_check check (customer_name is null or length(customer_name) <= 200);
alter table public.photo_groups drop constraint if exists photo_groups_tags_check;
alter table public.photo_groups add constraint photo_groups_tags_check check (cardinality(tags) <= 12);

create table if not exists public.photo_group_todos (
  id              uuid primary key default gen_random_uuid(),
  group_id        uuid not null references public.photo_groups (id) on delete cascade,
  body            text not null check (length(btrim(body)) between 1 and 500),
  done            boolean not null default false,
  created_by      uuid,
  created_by_name text,
  created_at      timestamptz not null default now(),
  done_by_name    text,
  done_at         timestamptz
);
create index if not exists photo_group_todos_group on public.photo_group_todos (group_id, created_at);
alter table public.photo_group_todos enable row level security;
revoke all on public.photo_group_todos from public, anon, authenticated;
grant select on public.photo_group_todos to authenticated;
drop policy if exists photo_group_todos_read on public.photo_group_todos;
-- visible to whoever can see the group (the group's own read rule applies inside)
create policy photo_group_todos_read on public.photo_group_todos for select to authenticated
  using (exists (select 1 from public.photo_groups g where g.id = photo_group_todos.group_id));
drop trigger if exists photo_group_todos_audit on public.photo_group_todos;
create trigger photo_group_todos_audit after insert or update or delete on public.photo_group_todos for each row execute function private.audit_row_change('id');

-- may this person change this group's details and to-dos?
create or replace function private.can_edit_photo_group(p_group uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_active_member() and exists (select 1 from public.photo_groups g where g.id = p_group)
     and (private.can_see_all_photos()
          or exists (select 1 from public.job_photos p where p.group_id = p_group and p.taken_by = private.current_employee_id()));
$$;

-- p: any of description, customer_name, tags (a key set to null clears it)
create or replace function public.set_photo_group_info(p_group_id uuid, p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_tags text[];
  v_g    public.photo_groups;
begin
  if not private.can_edit_photo_group(p_group_id) then raise exception 'Access denied' using errcode = '42501'; end if;
  if p is null or jsonb_typeof(p) <> 'object' or exists (select 1 from jsonb_object_keys(p) k where k not in ('description', 'customer_name', 'tags')) then
    raise exception 'Only description, customer_name and tags can be changed' using errcode = '22023';
  end if;
  if p ? 'tags' then
    -- tidied, and the same label only once (whatever its capitals); the first spelling is kept
    select coalesce(array_agg(t order by lower(t)), '{}') into v_tags
      from (select distinct on (lower(t)) t
              from (select left(btrim(regexp_replace(x, '\s+', ' ', 'g')), 40) t, n
                      from jsonb_array_elements_text(coalesce(nullif(p -> 'tags', 'null'::jsonb), '[]'::jsonb)) with ordinality as e(x, n)) y
             where t <> '' order by lower(t), n) z;
    if cardinality(v_tags) > 12 then raise exception 'Up to 12 labels' using errcode = '22023'; end if;
  end if;
  perform set_config('app.audit_action', 'set_photo_group_info', true);
  update public.photo_groups set
    description   = case when p ? 'description' then nullif(btrim(p ->> 'description'), '') else description end,
    customer_name = case when p ? 'customer_name' then nullif(btrim(p ->> 'customer_name'), '') else customer_name end,
    tags          = case when p ? 'tags' then v_tags else tags end,
    updated_at    = now()
  where id = p_group_id
  returning * into v_g;
  return jsonb_build_object('id', v_g.id, 'description', v_g.description, 'customer_name', v_g.customer_name, 'tags', to_jsonb(v_g.tags));
end;
$$;

create or replace function public.add_photo_group_todo(p_group_id uuid, p_body text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_t public.photo_group_todos; v_me uuid := private.current_employee_id();
begin
  if not private.can_edit_photo_group(p_group_id) then raise exception 'Access denied' using errcode = '42501'; end if;
  if length(btrim(coalesce(p_body, ''))) not between 1 and 500 then raise exception 'A to-do must be 1 to 500 characters.' using errcode = '22023'; end if;
  if (select count(*) from public.photo_group_todos where group_id = p_group_id) >= 300 then raise exception 'Up to 300 to-dos per group' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'add_photo_group_todo', true);
  insert into public.photo_group_todos (group_id, body, created_by, created_by_name)
  values (p_group_id, btrim(p_body), v_me, private.person_name(v_me))
  returning * into v_t;
  return to_jsonb(v_t);
end;
$$;

create or replace function public.set_photo_group_todo_done(p_todo_id uuid, p_done boolean)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_t public.photo_group_todos; v_me uuid := private.current_employee_id();
begin
  select * into v_t from public.photo_group_todos where id = p_todo_id;
  if v_t.id is null or not private.can_edit_photo_group(v_t.group_id) then raise exception 'Access denied' using errcode = '42501'; end if;
  perform set_config('app.audit_action', 'set_photo_group_todo_done', true);
  update public.photo_group_todos
     set done = coalesce(p_done, false),
         done_at = case when coalesce(p_done, false) then now() end,
         done_by_name = case when coalesce(p_done, false) then private.person_name(v_me) end
   where id = p_todo_id
  returning * into v_t;
  return to_jsonb(v_t);
end;
$$;

-- whoever added it, or an administrator
create or replace function public.delete_photo_group_todo(p_todo_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_t public.photo_group_todos;
begin
  select * into v_t from public.photo_group_todos where id = p_todo_id;
  if v_t.id is null or not private.can_edit_photo_group(v_t.group_id)
     or not (private.is_admin() or v_t.created_by = private.current_employee_id()) then
    raise exception 'Only the person who added a to-do, or an administrator, can delete it' using errcode = '42501';
  end if;
  perform set_config('app.audit_action', 'delete_photo_group_todo', true);
  delete from public.photo_group_todos where id = p_todo_id;
end;
$$;

-- the group overview gets the new details and the number of open to-dos (columns added at the end)
create or replace view public.photo_group_overview with (security_invoker = true) as
select g.id, g.label, g.street, g.locality, g.source, g.created_at,
       count(p.id)::integer                         as photo_count,
       min(p.taken_at)                              as first_taken_at,
       max(p.taken_at)                              as last_taken_at,
       min(p.work_date)                             as first_date,
       max(p.work_date)                             as last_date,
       (array_agg(p.thumb_path order by p.taken_at desc))[1:4] as cover_paths,
       array_agg(distinct p.taken_by_name) filter (where p.taken_by_name is not null) as people,
       g.description, g.customer_name, g.tags,
       (select count(*) from public.photo_group_todos t where t.group_id = g.id and not t.done)::integer as todos_open,
       (select count(*) from public.photo_group_todos t where t.group_id = g.id)::integer as todos_total,
       count(p.id) filter (where p.note is not null)::integer as notes_count
  from public.photo_groups g
  join public.job_photos p on p.group_id = g.id
 group by g.id;
grant select on public.photo_group_overview to authenticated;

-- the automatic photo clean-up keeps groups that still have details or to-dos
create or replace function private.auto_delete_old_photos()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_cs    public.company_settings := private.settings();
  v_cut   date;
  v_ids   uuid[];
  v_grp   uuid[];
  v_n     integer;
  v_g     integer;
  v_req   uuid := gen_random_uuid();
  v_admin uuid;
begin
  if not v_cs.photo_auto_delete then return 0; end if;
  v_cut := (now() at time zone v_cs.time_zone)::date - v_cs.photo_keep_days;
  select array_agg(id), array_agg(distinct group_id) into v_ids, v_grp
    from (select id, group_id from public.job_photos where work_date < v_cut order by work_date limit 5000) x;
  v_n := coalesce(array_length(v_ids, 1), 0);
  if v_n = 0 then return 0; end if;
  -- recorded in the Trash under the company's first administrator, labelled as automatic
  select a.employee_id into v_admin from public.employee_access a
   where a.role = 'admin' and a.status = 'active' order by a.approved_at limit 1;
  if v_admin is null then return 0; end if;
  insert into public.delete_actions (id, action, target_id, label, reason, deleted_by)
  values (v_req, 'photos', 'auto:' || v_cut::text,
          format('%s photo%s older than %s days (automatic clean-up)', v_n, case when v_n = 1 then '' else 's' end, v_cs.photo_keep_days),
          'Automatic clean-up (Admin settings -> Snapora)', v_admin);
  perform set_config('app.audit_action', 'auto_delete_old_photos', true);
  perform set_config('timeclock.admin_delete', 'on', true);
  perform private.purge(v_req, 'job_photos', format('t.id = any (%L::uuid[])', v_ids));
  -- an emptied group goes too, unless it still has a description, a customer, labels or to-dos
  v_g := private.purge(v_req, 'photo_groups', format('t.id = any (%L::uuid[]) and not exists (select 1 from public.job_photos p where p.group_id = t.id)
      and t.description is null and t.customer_name is null and cardinality(t.tags) = 0
      and not exists (select 1 from public.photo_group_todos td where td.group_id = t.id)', v_grp));
  perform private.end_delete(v_req, jsonb_build_object('deleted', v_n, 'groups', v_g, 'auto', true, 'paths', '[]'::jsonb));
  return v_n;
end;
$$;

revoke all on function private.can_edit_photo_group(uuid), private.auto_delete_old_photos() from public, anon, authenticated;
grant execute on function private.can_edit_photo_group(uuid) to authenticated;
revoke all on function public.set_photo_group_info(uuid, jsonb), public.add_photo_group_todo(uuid, text),
  public.set_photo_group_todo_done(uuid, boolean), public.delete_photo_group_todo(uuid) from public, anon, authenticated;
grant execute on function public.set_photo_group_info(uuid, jsonb), public.add_photo_group_todo(uuid, text),
  public.set_photo_group_todo_done(uuid, boolean), public.delete_photo_group_todo(uuid) to authenticated;

commit;
