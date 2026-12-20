-- =====================================================================
--  SHIFTORA — DATABASE STEP AX: photos from IncAtor's Job Photos go into Snapora
--  Run AFTER step AW. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  IncAtor sends the photos taken in its Job Photos to Snapora (the Snapora page inside IncAtor). They become normal
--  Snapora photos (same storage, thumbnails and folders), visible in Snapora and Shiftora, with their phase
--  (Before / During / After), note and the time they were taken.
--  - Each IncAtor photo keeps its IncAtor id (job_photos.src, e.g. 'incator:k3x9a1'). The same photo is never added twice.
--  - Every IncAtor id ever received is remembered (private.incator_photo_srcs), even after the photo is deleted in
--    Snapora or Shiftora, so a deleted photo never comes back when another phone, iPad or Mac offers it again.
--  - Only signed-in, active Shiftora people can add photos (the same rule as taking photos in Snapora).
--  Nothing else changes: IncAtor instant (incator_push), incator_worksites and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. Supabase shows "Success. No rows returned".
-- =====================================================================
begin;

alter table public.job_photos add column if not exists src text;
alter table public.job_photos drop constraint if exists job_photos_src_check;
alter table public.job_photos add constraint job_photos_src_check check (src is null or (src like 'incator:%' and length(src) <= 200));
create unique index if not exists job_photos_src_uq on public.job_photos (src) where src is not null;

-- every IncAtor photo id ever received (kept when the photo is deleted, so it isn't added again)
create table if not exists private.incator_photo_srcs (
  src         text primary key,
  photo_id    uuid,
  received_at timestamptz not null default now(),
  received_by uuid
);
insert into private.incator_photo_srcs (src, photo_id) select src, id from public.job_photos where src is not null on conflict (src) do nothing;

-- which of these IncAtor photos Snapora already has (or had and deleted): they're skipped before uploading
create or replace function public.incator_photos_seen(p_srcs text[])
returns text[]
language plpgsql stable security definer set search_path = ''
as $$
begin
  if private.current_employee_id() is null or not private.is_active_member() then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if coalesce(array_length(p_srcs, 1), 0) > 200 then raise exception 'At most 200 at a time' using errcode = '22023'; end if;
  return coalesce((select array_agg(s.src) from private.incator_photo_srcs s where s.src = any (coalesce(p_srcs, '{}'))), '{}');
end;
$$;

-- IncAtor photos, already uploaded to the person's own folder in Storage (like add_job_photos), into one job folder:
--   p_group_id: the job folder Snapora found (same match as IncAtor's job photos: address and around the date), or
--   null: Snapora's own folder for the street (p_street, p_locality), made the usual way if there isn't one yet.
--   p_items: [{id, src, path, thumb_path, taken_at, phase, note, width, height, size_bytes}]
-- Returns {added: [src…], skipped: [src…], group: {id, label}}. A src received before is skipped (never added twice).
create or replace function public.add_incator_photos(p_items jsonb, p_group_id uuid default null, p_street text default null,
                                                    p_locality text default null, p_label text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me      uuid := private.current_employee_id();
  v_name    text;
  v_tz      text := (private.settings()).time_zone;
  v_item    jsonb;
  v_id      uuid;
  v_src     text;
  v_phase   text;
  v_at      timestamptz;
  v_group   uuid := p_group_id;
  v_added   text[] := '{}';
  v_skipped text[] := '{}';
  v_n       integer;
begin
  if v_me is null or not private.is_active_member() then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'No photos to add' using errcode = '22023';
  end if;
  if jsonb_array_length(p_items) > 20 then
    raise exception 'At most 20 photos at a time' using errcode = '22023';
  end if;
  if p_group_id is not null and not exists (select 1 from public.photo_groups where id = p_group_id) then
    raise exception 'That photo group no longer exists' using errcode = '22023';
  end if;
  select coalesce(display_name, full_name) into v_name from public.employees where id = v_me;
  perform set_config('app.audit_action', 'add_incator_photos', true);

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_src := btrim(coalesce(v_item ->> 'src', ''));
    if v_src not like 'incator:%' or length(v_src) > 200 or length(v_src) < 9 then
      raise exception 'Each photo needs its IncAtor id' using errcode = '22023';
    end if;
    v_id := (v_item ->> 'id')::uuid;
    -- received before (still here, or deleted since): skipped. Two devices at once: only one gets in.
    insert into private.incator_photo_srcs (src, photo_id, received_by) values (v_src, v_id, v_me) on conflict (src) do nothing;
    get diagnostics v_n = row_count;
    if v_n = 0 or exists (select 1 from public.job_photos where id = v_id) then
      v_skipped := v_skipped || v_src;
      -- this copy's files were uploaded for nothing (another device was a moment faster): Snapora's usual clean-up
      -- (the photo Trash list, emptied by an administrator's app) removes them; only files of the caller's own, unused ones
      insert into private.photo_trash (path)
      select o.name from storage.objects o
       where o.bucket_id = 'job-photos' and o.name in (v_item ->> 'path', v_item ->> 'thumb_path')
         and split_part(o.name, '/', 1) = v_me::text
         and not exists (select 1 from public.job_photos j where j.storage_path = o.name or j.thumb_path = o.name)
      on conflict (path) do nothing;
      continue;
    end if;
    if split_part(v_item ->> 'path', '/', 1) <> v_me::text or split_part(v_item ->> 'thumb_path', '/', 1) <> v_me::text
       or v_item ->> 'path' = v_item ->> 'thumb_path' then
      raise exception 'Photo files must be in your own folder' using errcode = '42501';
    end if;
    if not exists (select 1 from storage.objects where bucket_id = 'job-photos' and name = v_item ->> 'path')
       or not exists (select 1 from storage.objects where bucket_id = 'job-photos' and name = v_item ->> 'thumb_path') then
      raise exception 'A photo file did not finish uploading. Try again.' using errcode = '22023', hint = 'FILE_MISSING';
    end if;
    v_phase := coalesce(nullif(btrim(coalesce(v_item ->> 'phase', '')), ''), 'during');
    if v_phase not in ('before', 'during', 'after') then v_phase := 'during'; end if;
    -- the time it was taken in IncAtor (only a time in the future, from a phone clock that's off, becomes now)
    v_at := coalesce((v_item ->> 'taken_at')::timestamptz, now());
    if v_at > now() + interval '10 minutes' or v_at < timestamptz '2000-01-01' then v_at := now(); end if;
    if v_group is null then
      v_group := private.photo_group_for(p_street, p_locality, coalesce(nullif(btrim(coalesce(p_label, '')), ''), 'IncAtor photos'), v_me);
    end if;
    insert into public.job_photos (id, group_id, taken_by, taken_by_name, taken_at, work_date, street, locality, location_source,
                                   note, storage_path, thumb_path, size_bytes, width, height, phase, src)
    values (v_id, v_group, v_me, v_name, v_at, (v_at at time zone v_tz)::date,
            left(nullif(btrim(coalesce(p_street, '')), ''), 200), left(nullif(btrim(coalesce(p_locality, '')), ''), 200), 'manual',
            left(nullif(btrim(coalesce(v_item ->> 'note', '')), ''), 2000),
            v_item ->> 'path', v_item ->> 'thumb_path', (v_item ->> 'size_bytes')::bigint, (v_item ->> 'width')::integer,
            (v_item ->> 'height')::integer, v_phase, v_src);
    v_added := v_added || v_src;
  end loop;

  if array_length(v_added, 1) > 0 then
    update public.photo_groups set updated_at = now() where id = v_group;
    perform private.add_notification('photos', v_me,
      format('%s added %s photo%s from IncAtor', coalesce(v_name, 'Someone'), array_length(v_added, 1), case when array_length(v_added, 1) = 1 then '' else 's' end),
      (select label from public.photo_groups where id = v_group), 'admin/photos', jsonb_build_object('group_id', v_group));
  end if;
  return jsonb_build_object('added', to_jsonb(v_added), 'skipped', to_jsonb(v_skipped),
    'group', (select jsonb_build_object('id', g.id, 'label', g.label) from public.photo_groups g where g.id = v_group));
end;
$$;

revoke all on function public.incator_photos_seen(text[]), public.add_incator_photos(jsonb, uuid, text, text, text) from public, anon;
grant execute on function public.incator_photos_seen(text[]), public.add_incator_photos(jsonb, uuid, text, text, text) to authenticated;

commit;

notify pgrst, 'reload schema';
