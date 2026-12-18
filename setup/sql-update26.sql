-- =====================================================================
--  SHIFTORA — DATABASE STEP Z: share a job with the customer, receipts
--  and expenses
--  Run AFTER steps A to Y. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  * Customer link: an administrator picks a job's photos and makes a
--    private link for the customer (no sign-in). Copies of the chosen photos
--    go into a separate storage area that only works through that link.
--    The link stops working when it expires or when it's turned off.
--  * Receipts: employees photograph a receipt and type the amount. An
--    administrator approves it (it's added to what that person is owed and
--    to the job's cost), declines it, or marks it repaid.
--  Safe to run again. The whole script runs as one transaction.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Customer links
-- ---------------------------------------------------------------------
create table if not exists public.job_shares (
  id            uuid primary key default gen_random_uuid(),
  token         text not null unique check (token ~ '^[a-f0-9]{48}$'),
  group_id      uuid not null references public.photo_groups(id) on delete cascade,
  title         text not null check (length(btrim(title)) between 1 and 140),
  message       text check (length(message) <= 2000),
  show_notes    boolean not null default true,
  show_details  boolean not null default true,
  photo_ids     uuid[] not null default '{}',
  files         jsonb not null default '[]'::jsonb,     -- [{photo_id, path, taken_at, note}] once the copies are uploaded
  ready         boolean not null default false,
  created_by    uuid not null references public.employees(id),
  created_at    timestamptz not null default now(),
  expires_at    timestamptz,
  revoked_at    timestamptz,
  files_removed boolean not null default false,
  view_count    integer not null default 0,
  last_view_at  timestamptz
);
create index if not exists job_shares_group_idx on public.job_shares (group_id, created_at desc);
alter table public.job_shares enable row level security;
revoke all on public.job_shares from anon, authenticated;
grant select on public.job_shares to authenticated;
drop policy if exists job_shares_admin on public.job_shares;
create policy job_shares_admin on public.job_shares for select to authenticated using ((select private.is_admin()));
drop trigger if exists audit_job_shares on public.job_shares;
create trigger audit_job_shares after insert or update or delete on public.job_shares
  for each row execute function private.audit_row_change('id');

-- the copies for customers live in their own private storage area: "<link>/<photo>.jpg"
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('job-shares', 'job-shares', false, 8388608, array['image/jpeg', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = 8388608, allowed_mime_types = array['image/jpeg', 'image/webp'];

create or replace function private.share_link_live(p_token text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.job_shares s
                  where s.token = p_token and s.revoked_at is null and not s.files_removed
                    and (s.expires_at is null or s.expires_at > now()));
$$;
-- uploading: administrators, into a link that isn't finished yet
create or replace function private.share_upload_ok(p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_admin() and exists (select 1 from public.job_shares s
    where s.token = split_part(p_name, '/', 1) and not s.ready and s.revoked_at is null and s.created_at > now() - interval '1 day');
$$;
-- reading a file: only while its link works (anyone with the link, no sign-in)
create or replace function private.share_file_ok(p_name text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.job_shares s
                  where s.token = split_part(p_name, '/', 1) and s.ready and s.revoked_at is null and not s.files_removed
                    and (s.expires_at is null or s.expires_at > now())
                    and s.files @> jsonb_build_array(jsonb_build_object('path', p_name)))
      or private.is_admin();
$$;
-- the storage rule for customers' photos runs as the signed-out visitor: it may use (only) this one helper.
-- (The private schema is never reachable through the API; this only lets the rule call the function.)
grant usage on schema private to anon;
revoke all on function private.share_file_ok(text), private.share_upload_ok(text) from public, anon, authenticated;
grant execute on function private.share_file_ok(text) to anon, authenticated;
grant execute on function private.share_upload_ok(text) to authenticated;
drop policy if exists job_shares_upload on storage.objects;
drop policy if exists job_shares_read on storage.objects;
drop policy if exists job_shares_delete on storage.objects;
create policy job_shares_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'job-shares' and (select private.share_upload_ok(name)));
create policy job_shares_read on storage.objects for select to anon, authenticated
  using (bucket_id = 'job-shares' and (select private.share_file_ok(name)));
create policy job_shares_delete on storage.objects for delete to authenticated
  using (bucket_id = 'job-shares' and (select private.is_admin()));

-- 1. an administrator starts a link (the app then uploads the photo copies and finishes it)
create or replace function public.admin_create_job_share(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_group uuid := nullif(p ->> 'group_id', '')::uuid;
  v_ids   uuid[];
  v_days  integer := nullif(p ->> 'days', '')::integer;
  v_token text := substr(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 1, 48);
  v_id    uuid;
begin
  if v_group is null or not exists (select 1 from public.photo_groups where id = v_group) then
    raise exception 'Photo group not found' using errcode = 'P0002';
  end if;
  select array_agg(value::uuid) into v_ids from jsonb_array_elements_text(coalesce(p -> 'photo_ids', '[]'::jsonb));
  if v_ids is null or cardinality(v_ids) = 0 then raise exception 'Choose at least one photo' using errcode = '22023'; end if;
  if cardinality(v_ids) > 200 then raise exception 'At most 200 photos in one link' using errcode = '22023'; end if;
  if exists (select 1 from unnest(v_ids) x where not exists (select 1 from public.job_photos ph where ph.id = x and ph.group_id = v_group)) then
    raise exception 'Some photos aren’t in this group' using errcode = '22023';
  end if;
  if v_days is not null and (v_days < 1 or v_days > 3650) then raise exception 'Choose 1 to 3650 days' using errcode = '22023'; end if;
  if length(btrim(coalesce(p ->> 'title', ''))) = 0 then raise exception 'Give the link a title' using errcode = '22023'; end if;
  insert into public.job_shares (token, group_id, title, message, show_notes, show_details, photo_ids, created_by, expires_at)
  values (v_token, v_group, left(btrim(p ->> 'title'), 140), nullif(btrim(coalesce(p ->> 'message', '')), ''),
          coalesce((p ->> 'show_notes')::boolean, true), coalesce((p ->> 'show_details')::boolean, true), v_ids, v_admin,
          case when v_days is null then null else now() + make_interval(days => v_days) end)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'token', v_token);
end;
$$;

-- 2. the copies are uploaded: the link works from now on
create or replace function public.admin_finish_job_share(p_id uuid, p_files jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_s     public.job_shares;
  v_files jsonb;
begin
  select * into v_s from public.job_shares where id = p_id for update;
  if not found then raise exception 'Link not found' using errcode = 'P0002'; end if;
  if v_s.ready then return jsonb_build_object('id', p_id, 'token', v_s.token); end if;
  -- only files of this link, for photos chosen for it, that really were uploaded
  select coalesce(jsonb_agg(jsonb_build_object('photo_id', ph.id, 'path', f ->> 'path', 'taken_at', ph.taken_at,
                                               'note', case when v_s.show_notes then ph.note end) order by ph.taken_at), '[]'::jsonb)
    into v_files
    from jsonb_array_elements(coalesce(p_files, '[]'::jsonb)) f
    join public.job_photos ph on ph.id = (f ->> 'photo_id')::uuid and ph.id = any (v_s.photo_ids)
   where f ->> 'path' = v_s.token || '/' || ph.id || '.jpg'
     and exists (select 1 from storage.objects o where o.bucket_id = 'job-shares' and o.name = f ->> 'path');
  if v_files = '[]'::jsonb then raise exception 'No photos were uploaded for this link' using errcode = '22023'; end if;
  update public.job_shares set files = v_files, ready = true where id = p_id;
  return jsonb_build_object('id', p_id, 'token', v_s.token, 'photos', jsonb_array_length(v_files));
end;
$$;

create or replace function public.admin_revoke_job_share(p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_s public.job_shares;
begin
  perform private.require_admin();
  update public.job_shares set revoked_at = coalesce(revoked_at, now()) where id = p_id returning * into v_s;
  if not found then raise exception 'Link not found' using errcode = 'P0002'; end if;
  return jsonb_build_object('id', p_id, 'paths', coalesce((select jsonb_agg(f ->> 'path') from jsonb_array_elements(v_s.files) f), '[]'::jsonb));
end;
$$;

-- links that ended (turned off or expired) and still have files: the app removes the files, then calls this
create or replace function public.admin_job_share_files_removed(p_ids uuid[])
returns void
language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  update public.job_shares set files_removed = true
   where id = any (coalesce(p_ids, '{}')) and (revoked_at is not null or (expires_at is not null and expires_at <= now()) or not ready);
end;
$$;

create or replace function public.admin_job_shares(p_group uuid default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'token', s.token, 'group_id', s.group_id, 'title', s.title, 'message', s.message,
                    'show_notes', s.show_notes, 'show_details', s.show_details, 'photos', jsonb_array_length(s.files), 'ready', s.ready,
                    'created_at', s.created_at, 'created_by_name', private.person_name(s.created_by), 'expires_at', s.expires_at,
                    'revoked_at', s.revoked_at, 'files_removed', s.files_removed, 'view_count', s.view_count, 'last_view_at', s.last_view_at,
                    'live', s.ready and s.revoked_at is null and not s.files_removed and (s.expires_at is null or s.expires_at > now()),
                    'paths', case when s.files_removed then '[]'::jsonb else coalesce((select jsonb_agg(f ->> 'path') from jsonb_array_elements(s.files) f), '[]'::jsonb) end)
                    order by s.created_at desc)
    from public.job_shares s where p_group is null or s.group_id = p_group), '[]'::jsonb);
end;
$$;

-- what the customer sees (no sign-in): the company, the job and the photos. Counts the visit.
create or replace function public.public_job_share(p_token text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_s  public.job_shares;
  v_g  public.photo_groups;
  v_cs public.company_settings := private.settings();
begin
  if p_token is null or p_token !~ '^[a-f0-9]{48}$' then return jsonb_build_object('state', 'not_found'); end if;
  select * into v_s from public.job_shares where token = p_token;
  if not found or not v_s.ready then return jsonb_build_object('state', 'not_found'); end if;
  if v_s.revoked_at is not null or v_s.files_removed then return jsonb_build_object('state', 'ended', 'company', v_cs.company_name); end if;
  if v_s.expires_at is not null and v_s.expires_at <= now() then return jsonb_build_object('state', 'expired', 'company', v_cs.company_name); end if;
  update public.job_shares set view_count = view_count + 1, last_view_at = now() where id = v_s.id;
  select * into v_g from public.photo_groups where id = v_s.group_id;
  return jsonb_build_object('state', 'ok',
    'company', jsonb_build_object('name', v_cs.company_name, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email,
                                  'address', v_cs.company_address, 'brand_color', v_cs.brand_color,
                                  'logo', (select image from public.company_logo where id = 1)),
    'title', v_s.title, 'message', v_s.message, 'expires_at', v_s.expires_at, 'created_at', v_s.created_at,
    'time_zone', v_cs.time_zone,
    'job', case when v_s.show_details then jsonb_build_object('address', concat_ws(', ', nullif(v_g.street, ''), nullif(v_g.locality, '')),
                                                              'customer', v_g.customer_name, 'description', v_g.description)
                else jsonb_build_object('address', concat_ws(', ', nullif(v_g.street, ''), nullif(v_g.locality, ''))) end,
    'photos', v_s.files);
end;
$$;

-- ---------------------------------------------------------------------
-- 2. Receipts and expenses
-- ---------------------------------------------------------------------
create table if not exists public.expenses (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.employees(id) on delete cascade,
  worksite_id uuid references public.worksites(id) on delete set null,
  spent_on    date not null,
  amount      numeric(10, 2) not null check (amount > 0 and amount <= 100000),
  category    text not null default 'materials' check (category in ('materials', 'fuel', 'tools', 'parking', 'meals', 'other')),
  vendor      text check (length(vendor) <= 120),
  note        text check (length(note) <= 1000),
  photo_path  text check (length(photo_path) <= 300),
  status      text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'paid', 'cancelled')),
  created_at  timestamptz not null default now(),
  created_by  uuid references public.employees(id),
  decided_by  uuid references public.employees(id),
  decided_at  timestamptz,
  admin_note  text check (length(admin_note) <= 1000),
  paid_at     timestamptz,
  paid_by     uuid references public.employees(id),
  paid_note   text check (length(paid_note) <= 300),
  request_id  uuid unique
);
create index if not exists expenses_emp_idx on public.expenses (employee_id, spent_on desc);
create index if not exists expenses_status_idx on public.expenses (status);
create index if not exists expenses_site_idx on public.expenses (worksite_id);
alter table public.expenses enable row level security;
revoke all on public.expenses from anon, authenticated;
grant select on public.expenses to authenticated;
drop policy if exists expenses_read on public.expenses;
create policy expenses_read on public.expenses for select to authenticated
  using ((select private.is_admin()) or employee_id = (select private.current_employee_id()));
drop trigger if exists audit_expenses on public.expenses;
create trigger audit_expenses after insert or update or delete on public.expenses
  for each row execute function private.audit_row_change('id');

-- receipt photos: "<employee>/<expense>.jpg", each person uploads into their own folder
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 8388608, array['image/jpeg', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = 8388608, allowed_mime_types = array['image/jpeg', 'image/webp'];
drop policy if exists receipts_upload on storage.objects;
drop policy if exists receipts_read on storage.objects;
drop policy if exists receipts_delete on storage.objects;
create policy receipts_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'receipts' and (select private.is_active_member())
              and (storage.foldername(name))[1] = (select private.current_employee_id())::text);
create policy receipts_read on storage.objects for select to authenticated
  using (bucket_id = 'receipts' and ((select private.is_admin()) or (storage.foldername(name))[1] = (select private.current_employee_id())::text));
create policy receipts_delete on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and (select private.is_admin()));

-- new kinds of alerts
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('clock_in', 'clock_out', 'location', 'request', 'submitted', 'auto_submitted', 'note', 'photos', 'lunch', 'time_off', 'expense'));
alter table public.employee_notifications drop constraint if exists employee_notifications_kind_check;
alter table public.employee_notifications add constraint employee_notifications_kind_check
  check (kind in ('schedule', 'notice', 'time_off', 'expense'));

create or replace function private.expense_text(x public.expenses)
returns text
language sql stable security definer set search_path = ''
as $$
  select to_char(x.amount, 'FM999G999G990D00') || ' ' || (select currency_code from public.company_settings where id) || ' · ' || initcap(x.category)
         || coalesce(' · ' || x.vendor, '') || ' · ' || to_char(x.spent_on, 'Mon FMDD');
$$;

create or replace function private.check_expense(p jsonb)
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if nullif(p ->> 'spent_on', '') is null then raise exception 'Choose the date on the receipt' using errcode = '22023'; end if;
  if (p ->> 'spent_on')::date > private.local_date(now()) then raise exception 'The date can’t be in the future' using errcode = '22023'; end if;
  if nullif(p ->> 'amount', '') is null or (p ->> 'amount')::numeric <= 0 then raise exception 'Enter the amount (more than 0)' using errcode = '22023'; end if;
  if (p ->> 'amount')::numeric > 100000 then raise exception 'That amount is too large' using errcode = '22023'; end if;
  if coalesce(p ->> 'category', 'materials') not in ('materials', 'fuel', 'tools', 'parking', 'meals', 'other') then
    raise exception 'Choose what it was for' using errcode = '22023';
  end if;
  if length(coalesce(p ->> 'vendor', '')) > 120 or length(coalesce(p ->> 'note', '')) > 1000 then
    raise exception 'Too long: store 120, note 1000 characters at most' using errcode = '22023';
  end if;
  if nullif(p ->> 'worksite_id', '') is not null and not exists (select 1 from public.worksites where id = (p ->> 'worksite_id')::uuid) then
    raise exception 'Job site not found' using errcode = 'P0002';
  end if;
end;
$$;

-- an employee adds a receipt
create or replace function public.add_expense(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me  uuid := private.require_member();
  v_req uuid := nullif(p ->> 'request_id', '')::uuid;
  v_x   public.expenses;
  v_path text := nullif(p ->> 'photo_path', '');
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_x from public.expenses where request_id = v_req;
  if found then return to_jsonb(v_x) || jsonb_build_object('repeated_request', true); end if;
  perform private.check_expense(p);
  if v_path is not null and (split_part(v_path, '/', 1) <> v_me::text
     or not exists (select 1 from storage.objects o where o.bucket_id = 'receipts' and o.name = v_path)) then
    raise exception 'The receipt photo wasn’t uploaded. Try again.' using errcode = '22023';
  end if;
  if (p ->> 'spent_on')::date < private.local_date(now()) - 365 then
    raise exception 'That receipt is more than a year old. Ask your administrator to add it.' using errcode = '22023';
  end if;
  insert into public.expenses (employee_id, worksite_id, spent_on, amount, category, vendor, note, photo_path, created_by, request_id)
  values (v_me, nullif(p ->> 'worksite_id', '')::uuid, (p ->> 'spent_on')::date, round((p ->> 'amount')::numeric, 2),
          coalesce(p ->> 'category', 'materials'), nullif(btrim(coalesce(p ->> 'vendor', '')), ''), nullif(btrim(coalesce(p ->> 'note', '')), ''),
          v_path, v_me, v_req)
  returning * into v_x;
  perform private.add_notification('expense', v_me, coalesce(private.person_name(v_me), 'An employee') || ' added a receipt',
    private.expense_text(v_x), 'admin/expenses?x=' || v_x.id, jsonb_build_object('expense_id', v_x.id));
  return to_jsonb(v_x);
end;
$$;

create or replace function public.cancel_my_expense(p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me uuid := private.require_member();
  v_x  public.expenses;
begin
  update public.expenses set status = 'cancelled' where id = p_id and employee_id = v_me and status = 'pending' returning * into v_x;
  if not found then raise exception 'Only a receipt that is still waiting can be taken back' using errcode = '22023'; end if;
  return to_jsonb(v_x);
end;
$$;

create or replace function public.my_expenses()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'items', coalesce((select jsonb_agg(to_jsonb(x) - 'created_by' - 'decided_by' - 'paid_by' - 'request_id'
                         || jsonb_build_object('worksite_label', w.label) order by x.spent_on desc, x.created_at desc)
                       from public.expenses x left join public.worksites w on w.id = x.worksite_id
                      where x.employee_id = private.require_member() and x.spent_on >= private.local_date(now()) - 400), '[]'::jsonb),
    'owed', (select coalesce(sum(amount), 0) from public.expenses where employee_id = private.current_employee_id() and status = 'approved'),
    'waiting', (select coalesce(sum(amount), 0) from public.expenses where employee_id = private.current_employee_id() and status = 'pending'));
$$;

create or replace function public.admin_expenses(p_status text default null, p_from date default null, p_to date default null,
                                                 p_employee uuid default null, p_worksite uuid default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_admin();
  return coalesce((select jsonb_agg(to_jsonb(x) || jsonb_build_object('name', private.person_name(x.employee_id), 'worksite_label', w.label,
                                     'decided_by_name', private.person_name(x.decided_by), 'paid_by_name', private.person_name(x.paid_by))
                                     order by x.status <> 'pending', x.spent_on desc, x.created_at desc)
    from public.expenses x left join public.worksites w on w.id = x.worksite_id
   where (p_status is null or x.status = p_status)
     and (p_from is null or x.spent_on >= p_from) and (p_to is null or x.spent_on <= p_to)
     and (p_employee is null or x.employee_id = p_employee)
     and (p_worksite is null or x.worksite_id = p_worksite)), '[]'::jsonb);
end;
$$;

-- an administrator approves or declines (and may correct the amount or job site)
create or replace function public.admin_decide_expense(p_id uuid, p_approve boolean, p_note text default null, p_amount numeric default null, p_worksite uuid default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_x     public.expenses;
begin
  select * into v_x from public.expenses where id = p_id for update;
  if not found then raise exception 'Receipt not found' using errcode = 'P0002'; end if;
  if v_x.status in ('paid', 'cancelled') then raise exception 'This receipt is already %', case when v_x.status = 'paid' then 'repaid' else 'cancelled' end using errcode = '22023'; end if;
  if p_amount is not null and (p_amount <= 0 or p_amount > 100000) then raise exception 'Enter an amount more than 0' using errcode = '22023'; end if;
  if p_worksite is not null and not exists (select 1 from public.worksites where id = p_worksite) then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  update public.expenses
     set status = case when p_approve then 'approved' else 'declined' end, decided_by = v_admin, decided_at = now(),
         admin_note = nullif(btrim(coalesce(p_note, '')), ''), amount = coalesce(round(p_amount, 2), amount),
         worksite_id = coalesce(p_worksite, worksite_id)
   where id = p_id returning * into v_x;
  perform private.notify_employee(v_x.employee_id, 'expense', case when p_approve then 'Receipt approved' else 'Receipt declined' end,
    private.expense_text(v_x) || coalesce(' · ' || v_x.admin_note, ''), 'earnings', null, jsonb_build_object('expense_id', v_x.id));
  return to_jsonb(v_x);
end;
$$;

-- an administrator adds a receipt for someone (already approved)
create or replace function public.admin_add_expense(p jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_emp   uuid := nullif(p ->> 'employee_id', '')::uuid;
  v_req   uuid := nullif(p ->> 'request_id', '')::uuid;
  v_x     public.expenses;
begin
  if v_req is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_x from public.expenses where request_id = v_req;
  if found then return to_jsonb(v_x) || jsonb_build_object('repeated_request', true); end if;
  if v_emp is null or not exists (select 1 from public.employees where id = v_emp) then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  perform private.check_expense(p);
  insert into public.expenses (employee_id, worksite_id, spent_on, amount, category, vendor, note, status, created_by, decided_by, decided_at, request_id)
  values (v_emp, nullif(p ->> 'worksite_id', '')::uuid, (p ->> 'spent_on')::date, round((p ->> 'amount')::numeric, 2),
          coalesce(p ->> 'category', 'materials'), nullif(btrim(coalesce(p ->> 'vendor', '')), ''), nullif(btrim(coalesce(p ->> 'note', '')), ''),
          'approved', v_admin, v_admin, now(), v_req)
  returning * into v_x;
  return to_jsonb(v_x);
end;
$$;

-- repaid: approved receipts are marked repaid (with an optional note, e.g. "with pay on Nov 14")
create or replace function public.admin_mark_expenses_paid(p_ids uuid[], p_note text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_n     integer;
  v_emp   uuid;
begin
  update public.expenses set status = 'paid', paid_at = now(), paid_by = v_admin, paid_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = any (coalesce(p_ids, '{}')) and status = 'approved';
  get diagnostics v_n = row_count;
  for v_emp in select distinct employee_id from public.expenses where id = any (coalesce(p_ids, '{}')) and status = 'paid' and paid_at > now() - interval '5 seconds' loop
    perform private.notify_employee(v_emp, 'expense', 'Receipts repaid',
      (select to_char(sum(amount), 'FM999G999G990D00') || ' ' || (select currency_code from public.company_settings where id)
         from public.expenses where id = any (p_ids) and employee_id = v_emp and status = 'paid') || coalesce(' · ' || nullif(btrim(p_note), ''), ''),
      'earnings', null);
  end loop;
  return jsonb_build_object('paid', v_n);
end;
$$;

-- alert kinds on phones: employees may switch off receipt answers too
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
  select array_agg(k) into v_bad from unnest(coalesce(p_off_kinds, '{}')) k where k not in ('schedule', 'notice', 'time_off', 'expense');
  if v_bad is not null then raise exception 'Unknown alert kind: %', array_to_string(v_bad, ', ') using errcode = '22023'; end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, device, off_kinds)
  values (v_me, p_endpoint, p_p256dh, p_auth, left(p_device, 200), coalesce(p_off_kinds, '{}'))
  on conflict (endpoint) do update
     set employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth, device = excluded.device,
         off_kinds = (select coalesce(array_agg(k), '{}') from unnest(public.push_subscriptions.off_kinds) k where k not in ('schedule', 'notice', 'time_off', 'expense'))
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
                   'schedule', 'notice');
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
-- 3. Permissions
-- ---------------------------------------------------------------------
revoke all on function private.share_link_live(text), private.expense_text(public.expenses), private.check_expense(jsonb) from public, anon, authenticated;
revoke all on function public.admin_create_job_share(jsonb), public.admin_finish_job_share(uuid, jsonb), public.admin_revoke_job_share(uuid),
  public.admin_job_share_files_removed(uuid[]), public.admin_job_shares(uuid), public.public_job_share(text),
  public.add_expense(jsonb), public.cancel_my_expense(uuid), public.my_expenses(),
  public.admin_expenses(text, date, date, uuid, uuid), public.admin_decide_expense(uuid, boolean, text, numeric, uuid),
  public.admin_add_expense(jsonb), public.admin_mark_expenses_paid(uuid[], text),
  public.save_my_push_subscription(text, text, text, text, text[]), public.admin_save_push_subscription(text, text, text, text, text[])
  from public, anon, authenticated;
grant execute on function public.admin_create_job_share(jsonb), public.admin_finish_job_share(uuid, jsonb), public.admin_revoke_job_share(uuid),
  public.admin_job_share_files_removed(uuid[]), public.admin_job_shares(uuid),
  public.add_expense(jsonb), public.cancel_my_expense(uuid), public.my_expenses(),
  public.admin_expenses(text, date, date, uuid, uuid), public.admin_decide_expense(uuid, boolean, text, numeric, uuid),
  public.admin_add_expense(jsonb), public.admin_mark_expenses_paid(uuid[], text),
  public.save_my_push_subscription(text, text, text, text, text[]), public.admin_save_push_subscription(text, text, text, text, text[])
  to authenticated;
-- the customer's page works without signing in
grant execute on function public.public_job_share(text) to anon, authenticated;

commit;
