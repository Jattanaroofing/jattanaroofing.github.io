-- =====================================================================
--  SHIFTORA — DATABASE STEP J: SNAPORA (job photos), lunch alerts
--  Run AFTER steps A to I. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS": this
--   script turns Row Level Security on itself.)
--
--  Adds:
--    * a private Supabase Storage bucket "job-photos" for the photo files;
--    * photo groups, made automatically from the street where photos are
--      taken (same street on another day -> same group);
--    * photos with date/time, location, street, the person who took them and
--      an optional note;
--    * administrators edit notes, move photos, rename groups and delete
--      photos or groups; employees can only add and view;
--    * administrators choose which employees may see everyone's photos
--      (the others see only their own);
--    * an alert for administrators when photos are added;
--    * alerts when an employee starts and ends lunch;
--    * each alert remembers whether it reached your phone (shown on the
--      Notifications page, to make phone alerts easy to check).
--
--  The whole script runs as one transaction: if anything fails, nothing changes.
--  Safe to run again (for example after a fix): parts already there are kept.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Storage bucket for the photo files (private: files are only shown through
--    short-lived signed links to people allowed to see them)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('job-photos', 'job-photos', false, 8388608, array['image/jpeg', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = 8388608, allowed_mime_types = array['image/jpeg', 'image/webp'];

-- ---------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------
alter table public.employees add column if not exists photos_see_all boolean not null default true;

create table if not exists public.photo_groups (
  id          uuid primary key default gen_random_uuid(),
  label       text not null check (length(btrim(label)) between 1 and 160),
  street      text check (length(street) <= 200),
  locality    text check (length(locality) <= 200),
  group_key   text not null unique,
  source      text not null default 'location' check (source in ('location', 'manual')),
  created_by  uuid,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.job_photos (
  id              uuid primary key,
  group_id        uuid not null references public.photo_groups (id) on delete cascade,
  taken_by        uuid not null,
  taken_by_name   text,
  taken_at        timestamptz not null,
  work_date       date not null,
  uploaded_at     timestamptz not null default now(),
  latitude        double precision check (latitude between -90 and 90),
  longitude       double precision check (longitude between -180 and 180),
  accuracy_m      real,
  street          text check (length(street) <= 200),
  locality        text check (length(locality) <= 200),
  location_source text not null default 'device' check (location_source in ('device', 'manual')),
  note            text check (length(note) <= 2000),
  storage_path    text not null unique,
  thumb_path      text not null unique,
  size_bytes      bigint,
  width           integer,
  height          integer,
  edited_at       timestamptz,
  edited_by       uuid
);
create index if not exists job_photos_group_idx on public.job_photos (group_id, taken_at desc);
create index if not exists job_photos_date_idx on public.job_photos (work_date);
create index if not exists job_photos_taker_idx on public.job_photos (taken_by);

-- files of deleted photos, waiting to be removed from Storage by the admin's app
create table if not exists private.photo_trash (
  path       text primary key,
  deleted_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 3. Who sees what
-- ---------------------------------------------------------------------
create or replace function private.can_see_all_photos()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_admin()
      or coalesce((select e.photos_see_all from public.employees e where e.id = private.current_employee_id()), false);
$$;

create or replace function private.can_see_photo_file(p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_active_member() and (
    private.can_see_all_photos()
    or split_part(p_name, '/', 1) = private.current_employee_id()::text);
$$;

alter table public.photo_groups enable row level security;
alter table public.job_photos enable row level security;
revoke all on public.photo_groups, public.job_photos from anon, authenticated;
grant select on public.photo_groups, public.job_photos to authenticated;

drop policy if exists job_photos_read on public.job_photos;
create policy job_photos_read on public.job_photos for select to authenticated
  using ((select private.is_active_member())
         and ((select private.can_see_all_photos()) or taken_by = (select private.current_employee_id())));
drop policy if exists photo_groups_read on public.photo_groups;
create policy photo_groups_read on public.photo_groups for select to authenticated
  using ((select private.is_active_member())
         and ((select private.can_see_all_photos())
              or exists (select 1 from public.job_photos p where p.group_id = photo_groups.id
                         and p.taken_by = (select private.current_employee_id()))));

-- Storage: everyone uploads only into their own folder; reading follows the rules above; only admins delete.
drop policy if exists snapora_upload on storage.objects;
drop policy if exists snapora_read on storage.objects;
drop policy if exists snapora_delete on storage.objects;
create policy snapora_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'job-photos'
              and (select private.is_active_member())
              and (storage.foldername(name))[1] = (select private.current_employee_id())::text);
create policy snapora_read on storage.objects for select to authenticated
  using (bucket_id = 'job-photos' and (select private.can_see_photo_file(name)));
create policy snapora_delete on storage.objects for delete to authenticated
  using (bucket_id = 'job-photos' and (select private.is_admin()));

-- Groups with their counts, as each person may see them (security_invoker: the rules above apply)
create or replace view public.photo_group_overview with (security_invoker = true) as
select g.id, g.label, g.street, g.locality, g.source, g.created_at,
       count(p.id)::integer                         as photo_count,
       min(p.taken_at)                              as first_taken_at,
       max(p.taken_at)                              as last_taken_at,
       min(p.work_date)                             as first_date,
       max(p.work_date)                             as last_date,
       (array_agg(p.thumb_path order by p.taken_at desc))[1:4] as cover_paths,
       array_agg(distinct p.taken_by_name) filter (where p.taken_by_name is not null) as people
  from public.photo_groups g
  join public.job_photos p on p.group_id = g.id
 group by g.id;
grant select on public.photo_group_overview to authenticated;

-- ---------------------------------------------------------------------
-- 4. Adding photos (the app uploads the files first, then registers them here)
-- ---------------------------------------------------------------------
create or replace function private.photo_key(p_street text, p_locality text)
returns text
language sql immutable set search_path = ''
as $$
  select 'loc|' || btrim(regexp_replace(lower(coalesce(p_street, '')), '[^a-z0-9]+', ' ', 'g'))
      || '|' || btrim(regexp_replace(lower(coalesce(p_locality, '')), '[^a-z0-9]+', ' ', 'g'));
$$;

create or replace function private.photo_group_for(p_street text, p_locality text, p_label text, p_me uuid)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_key   text;
  v_label text;
  v_id    uuid;
  v_src   text := 'location';
begin
  if nullif(btrim(coalesce(p_street, '')), '') is not null then
    v_key := private.photo_key(p_street, p_locality);
    v_label := left(btrim(p_street), 160);
  elsif nullif(btrim(coalesce(p_label, '')), '') is not null then
    v_key := 'name|' || btrim(regexp_replace(lower(p_label), '[^a-z0-9]+', ' ', 'g'));
    v_label := left(btrim(p_label), 160);
    v_src := 'manual';
  else
    raise exception 'No street found for these photos. Choose a group or type a name.' using errcode = '22023', hint = 'NEED_GROUP';
  end if;
  insert into public.photo_groups (label, street, locality, group_key, source, created_by)
  values (v_label, nullif(btrim(coalesce(p_street, '')), ''), nullif(btrim(coalesce(p_locality, '')), ''), v_key, v_src, p_me)
  on conflict (group_key) do nothing;
  select id into v_id from public.photo_groups where group_key = v_key;
  return v_id;
end;
$$;

-- p_items: [{id, path, thumb_path, taken_at, latitude, longitude, accuracy_m, street, locality, note, width, height, size_bytes}]
-- p_group_id: put every photo into this existing group (chosen by hand); p_group_label: new group name when there's no street.
create or replace function public.add_job_photos(p_items jsonb, p_group_id uuid default null, p_group_label text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me     uuid := private.current_employee_id();
  v_name   text;
  v_tz     text := (private.settings()).time_zone;
  v_item   jsonb;
  v_id     uuid;
  v_group  uuid;
  v_at     timestamptz;
  v_added  integer := 0;
  v_skip   integer := 0;
  v_groups jsonb := '{}'::jsonb;
  v_g      record;
  v_manual boolean;
begin
  if v_me is null or not private.is_active_member() then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'No photos to add' using errcode = '22023';
  end if;
  if jsonb_array_length(p_items) > 60 then
    raise exception 'Upload at most 60 photos at a time' using errcode = '22023';
  end if;
  if p_group_id is not null and not exists (select 1 from public.photo_groups where id = p_group_id) then
    raise exception 'That photo group no longer exists' using errcode = '22023';
  end if;
  select coalesce(display_name, full_name) into v_name from public.employees where id = v_me;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_id := (v_item->>'id')::uuid;
    if exists (select 1 from public.job_photos where id = v_id) then
      v_skip := v_skip + 1;           -- sent twice (e.g. retry after a lost connection): saved once
      continue;
    end if;
    if split_part(v_item->>'path', '/', 1) <> v_me::text or split_part(v_item->>'thumb_path', '/', 1) <> v_me::text
       or v_item->>'path' = v_item->>'thumb_path' then
      raise exception 'Photo files must be in your own folder' using errcode = '42501';
    end if;
    if not exists (select 1 from storage.objects where bucket_id = 'job-photos' and name = v_item->>'path')
       or not exists (select 1 from storage.objects where bucket_id = 'job-photos' and name = v_item->>'thumb_path') then
      raise exception 'A photo file did not finish uploading. Try again.' using errcode = '22023', hint = 'FILE_MISSING';
    end if;
    v_at := coalesce((v_item->>'taken_at')::timestamptz, now());
    if v_at > now() + interval '10 minutes' or v_at < now() - interval '3 days' then
      v_at := now();                  -- phone clock far off: use the server's time
    end if;
    v_manual := p_group_id is not null or nullif(btrim(coalesce(v_item->>'street', '')), '') is null;
    v_group := coalesce(p_group_id, private.photo_group_for(v_item->>'street', v_item->>'locality', p_group_label, v_me));
    insert into public.job_photos (id, group_id, taken_by, taken_by_name, taken_at, work_date, latitude, longitude, accuracy_m,
                                   street, locality, location_source, note, storage_path, thumb_path, size_bytes, width, height)
    values (v_id, v_group, v_me, v_name, v_at, (v_at at time zone v_tz)::date,
            (v_item->>'latitude')::double precision, (v_item->>'longitude')::double precision, (v_item->>'accuracy_m')::real,
            left(nullif(btrim(coalesce(v_item->>'street', '')), ''), 200), left(nullif(btrim(coalesce(v_item->>'locality', '')), ''), 200),
            case when v_manual and (v_item->>'latitude') is null then 'manual' else 'device' end,
            left(nullif(btrim(coalesce(v_item->>'note', '')), ''), 2000),
            v_item->>'path', v_item->>'thumb_path', (v_item->>'size_bytes')::bigint, (v_item->>'width')::integer, (v_item->>'height')::integer);
    v_added := v_added + 1;
    v_groups := jsonb_set(v_groups, array[v_group::text], to_jsonb(coalesce((v_groups->>v_group::text)::integer, 0) + 1));
  end loop;

  for v_g in select key::uuid as gid, value::integer as n from jsonb_each_text(v_groups) loop
    update public.photo_groups set updated_at = now() where id = v_g.gid;
    perform private.add_notification('photos', v_me,
      format('%s added %s photo%s', coalesce(v_name, 'An employee'), v_g.n, case when v_g.n = 1 then '' else 's' end),
      (select label from public.photo_groups where id = v_g.gid), 'admin/photos', jsonb_build_object('group_id', v_g.gid));
  end loop;

  return jsonb_build_object('added', v_added, 'already_saved', v_skip,
    'groups', coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'label', g.label, 'count', (v_groups->>g.id::text)::integer))
                         from public.photo_groups g where v_groups ? g.id::text), '[]'::jsonb));
end;
$$;

-- groups to choose from when a phone can't find the street (same visibility as the photos page)
create or replace function public.photo_group_choices()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select case when not private.is_active_member() then '[]'::jsonb else
    coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'label', g.label, 'locality', g.locality) order by g.updated_at desc)
                from public.photo_groups g
               where private.can_see_all_photos()
                  or exists (select 1 from public.job_photos p where p.group_id = g.id and p.taken_by = private.current_employee_id())), '[]'::jsonb) end;
$$;

-- ---------------------------------------------------------------------
-- 5. Administrators: edit, move, rename, delete, who sees everyone's photos
-- ---------------------------------------------------------------------
create or replace function public.admin_update_photo(p_photo_id uuid, p_note text, p_group_id uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_old   uuid;
begin
  select group_id into v_old from public.job_photos where id = p_photo_id;
  if not found then raise exception 'Photo not found' using errcode = '22023'; end if;
  if p_group_id is not null and not exists (select 1 from public.photo_groups where id = p_group_id) then
    raise exception 'That photo group no longer exists' using errcode = '22023';
  end if;
  update public.job_photos
     set note = left(nullif(btrim(coalesce(p_note, '')), ''), 2000), group_id = coalesce(p_group_id, group_id),
         edited_at = now(), edited_by = v_admin
   where id = p_photo_id;
  if p_group_id is not null and p_group_id <> v_old then
    delete from public.photo_groups g where g.id = v_old and not exists (select 1 from public.job_photos p where p.group_id = g.id);
  end if;
end;
$$;

create or replace function public.admin_move_photos(p_photo_ids uuid[], p_group_id uuid)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_old   uuid[];
  v_n     integer;
begin
  if not exists (select 1 from public.photo_groups where id = p_group_id) then
    raise exception 'That photo group no longer exists' using errcode = '22023';
  end if;
  select array_agg(distinct group_id) into v_old from public.job_photos where id = any (p_photo_ids);
  update public.job_photos set group_id = p_group_id, edited_at = now(), edited_by = v_admin where id = any (p_photo_ids);
  get diagnostics v_n = row_count;
  delete from public.photo_groups g where g.id = any (coalesce(v_old, '{}')) and not exists (select 1 from public.job_photos p where p.group_id = g.id);
  return v_n;
end;
$$;

create or replace function public.admin_rename_photo_group(p_group_id uuid, p_label text)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if nullif(btrim(coalesce(p_label, '')), '') is null then raise exception 'Type a name' using errcode = '22023'; end if;
  update public.photo_groups set label = left(btrim(p_label), 160), updated_at = now() where id = p_group_id;
  if not found then raise exception 'Photo group not found' using errcode = '22023'; end if;
end;
$$;

-- Deletes photos (and groups left empty). Returns the file paths; the app removes those files from Storage.
create or replace function public.admin_delete_photos(p_photo_ids uuid[])
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_paths text[];
  v_groups uuid[];
begin
  select array_agg(distinct group_id), array_agg(storage_path) || array_agg(thumb_path)
    into v_groups, v_paths from public.job_photos where id = any (coalesce(p_photo_ids, '{}'));
  delete from public.job_photos where id = any (coalesce(p_photo_ids, '{}'));
  delete from public.photo_groups g where g.id = any (coalesce(v_groups, '{}')) and not exists (select 1 from public.job_photos p where p.group_id = g.id);
  insert into private.photo_trash (path) select unnest(coalesce(v_paths, '{}')) on conflict do nothing;
  return jsonb_build_object('deleted', coalesce(array_length(v_paths, 1), 0) / 2, 'paths', to_jsonb(coalesce(v_paths, '{}')));
end;
$$;

create or replace function public.admin_delete_photo_group(p_group_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_paths text[];
  v_n     integer;
begin
  if not exists (select 1 from public.photo_groups where id = p_group_id) then
    raise exception 'Photo group not found' using errcode = '22023';
  end if;
  select array_agg(storage_path) || array_agg(thumb_path), count(*) into v_paths, v_n from public.job_photos where group_id = p_group_id;
  delete from public.photo_groups where id = p_group_id;          -- its photos go with it
  insert into private.photo_trash (path) select unnest(coalesce(v_paths, '{}')) on conflict do nothing;
  return jsonb_build_object('deleted', v_n, 'paths', to_jsonb(coalesce(v_paths, '{}')));
end;
$$;

-- files still to be removed from Storage (e.g. the phone lost its connection while deleting)
create or replace function public.admin_photo_trash()
returns text[]
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select array_agg(path order by deleted_at) from (select path, deleted_at from private.photo_trash order by deleted_at limit 500) t), '{}');
end;
$$;
create or replace function public.admin_photo_trash_done(p_paths text[])
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  delete from private.photo_trash t
   where t.path = any (coalesce(p_paths, '{}'))
     and not exists (select 1 from storage.objects o where o.bucket_id = 'job-photos' and o.name = t.path);
end;
$$;

create or replace function public.admin_set_photo_access(p_employee_id uuid, p_see_all boolean)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  update public.employees set photos_see_all = coalesce(p_see_all, true) where id = p_employee_id;
  if not found then raise exception 'Employee not found' using errcode = '22023'; end if;
end;
$$;

-- people list for the "Who can see everyone's photos" screen
create or replace function public.admin_photo_access()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return coalesce((select jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name),
                     'role', a.role, 'status', a.status, 'see_all', e.photos_see_all,
                     'photos', (select count(*) from public.job_photos p where p.taken_by = e.id))
                     order by a.role, coalesce(e.display_name, e.full_name))
                     from public.employees e join public.employee_access a on a.employee_id = e.id
                    where a.status <> 'disabled'), '[]'::jsonb);
end;
$$;

-- what each person sees in the app (so the page can say "you see only your own photos")
create or replace function public.my_photo_access()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('see_all', private.can_see_all_photos(), 'admin', private.is_admin(),
    'total_bytes', case when private.is_admin() then (select coalesce(sum(size_bytes), 0) from public.job_photos) end,
    'total_photos', case when private.is_admin() then (select count(*) from public.job_photos) end);
$$;

-- ---------------------------------------------------------------------
-- 6. Alerts: a new kind "photos added"
-- ---------------------------------------------------------------------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch'));

-- lunch started / ended (not when lunch simply closes because the employee is clocking out)
create or replace function private.tg_notify_break()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_name  text := coalesce(private.person_name(new.employee_id), 'An employee');
  v_shift public.shifts;
  v_site  text;
  v_min   integer;
begin
  select * into v_shift from public.shifts where id = new.shift_id;
  v_site := (select label from public.worksites where id = v_shift.worksite_id);
  if tg_op = 'INSERT' then
    perform private.add_notification('lunch', new.employee_id, v_name || ' started lunch', v_site, 'admin',
      jsonb_build_object('shift_id', new.shift_id, 'at', new.started_at));
  elsif old.ended_at is null and new.ended_at is not null
        and v_shift.clock_out_pending_at is null and v_shift.clock_out_at is null then
    v_min := round(extract(epoch from new.ended_at - new.started_at) / 60);
    perform private.add_notification('lunch', new.employee_id, v_name || ' ended lunch',
      v_min || ' min lunch' || coalesce(' · ' || v_site, ''), 'admin',
      jsonb_build_object('shift_id', new.shift_id, 'at', new.ended_at, 'minutes', v_min));
  end if;
  return null;
end;
$$;
drop trigger if exists shift_breaks_notify on public.shift_breaks;
create trigger shift_breaks_notify after insert or update on public.shift_breaks for each row execute function private.tg_notify_break();
revoke all on function private.tg_notify_break() from public, anon, authenticated;

-- did the alert reach the phone(s)? (written by the push-alerts function)
alter table public.notifications add column if not exists push_status text, add column if not exists push_detail text;
create or replace function public.svc_push_mark(p_ids uuid[], p_status text, p_detail text)
returns void
language sql volatile security definer set search_path = ''
as $$
  update public.notifications set push_status = left(p_status, 40), push_detail = left(p_detail, 300) where id = any (coalesce(p_ids, '{}'));
$$;
revoke all on function public.svc_push_mark(uuid[], text, text) from public, anon, authenticated;
grant execute on function public.svc_push_mark(uuid[], text, text) to service_role;

create or replace function public.admin_notifications(p_limit integer default 60)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  return jsonb_build_object(
    'server_now', now(),
    'unread', (select count(*) from public.notifications n where not (v_admin = any (n.read_by))),
    'phones', (select count(*) from public.push_subscriptions),
    'items', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc)
                       from (select n.id, n.created_at, n.kind, n.employee_id, n.title, n.body, n.link, n.data,
                                    (v_admin = any (n.read_by)) as is_read, n.pushed_at, n.push_status, n.push_detail
                             from public.notifications n order by n.created_at desc
                             limit least(greatest(coalesce(p_limit, 60), 1), 200)) x), '[]'::jsonb));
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
   where k not in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_admin, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
         device = excluded.device, off_kinds = excluded.off_kinds, fail_count = 0, last_error = null;
  return public.admin_push_status();
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.can_see_all_photos(), private.can_see_photo_file(text), private.photo_key(text, text),
  private.photo_group_for(text, text, text, uuid) from public, anon;
revoke all on function private.photo_group_for(text, text, text, uuid), private.photo_key(text, text) from authenticated;
grant execute on function private.can_see_all_photos(), private.can_see_photo_file(text) to authenticated;   -- used inside the read rules

revoke all on function public.add_job_photos(jsonb, uuid, text), public.photo_group_choices(), public.admin_update_photo(uuid, text, uuid),
  public.admin_move_photos(uuid[], uuid), public.admin_rename_photo_group(uuid, text), public.admin_delete_photos(uuid[]),
  public.admin_delete_photo_group(uuid), public.admin_photo_trash(), public.admin_photo_trash_done(text[]),
  public.admin_set_photo_access(uuid, boolean), public.admin_photo_access(), public.my_photo_access(),
  public.admin_save_push_subscription(text, text, text, text, text[]) from public, anon, authenticated;
grant execute on function public.add_job_photos(jsonb, uuid, text), public.photo_group_choices(), public.admin_update_photo(uuid, text, uuid),
  public.admin_move_photos(uuid[], uuid), public.admin_rename_photo_group(uuid, text), public.admin_delete_photos(uuid[]),
  public.admin_delete_photo_group(uuid), public.admin_photo_trash(), public.admin_photo_trash_done(text[]),
  public.admin_set_photo_access(uuid, boolean), public.admin_photo_access(), public.my_photo_access(),
  public.admin_save_push_subscription(text, text, text, text, text[]) to authenticated;

commit;
