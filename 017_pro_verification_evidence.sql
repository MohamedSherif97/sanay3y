-- 017_pro_verification_evidence.sql
-- Free verification path (no national ID, no SMS): a technician uploads 3 work
-- photos and gives 2 references; staff reviews and decides. Purely additive.

create table if not exists public.pro_work_photos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  storage_path text not null,
  caption text,
  created_at timestamptz not null default now()
);
create index if not exists pro_work_photos_user_idx on public.pro_work_photos(user_id);

create table if not exists public.pro_references (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  full_name text not null,
  phone text not null,
  created_at timestamptz not null default now()
);
create index if not exists pro_references_user_idx on public.pro_references(user_id);

alter table public.pro_work_photos enable row level security;
alter table public.pro_references enable row level security;

drop policy if exists pro_work_photos_own on public.pro_work_photos;
create policy pro_work_photos_own on public.pro_work_photos for select using (auth.uid() = user_id or public.is_staff());
drop policy if exists pro_work_photos_own_ins on public.pro_work_photos;
create policy pro_work_photos_own_ins on public.pro_work_photos for insert with check (auth.uid() = user_id);
drop policy if exists pro_work_photos_own_del on public.pro_work_photos;
create policy pro_work_photos_own_del on public.pro_work_photos for delete using (auth.uid() = user_id);

drop policy if exists pro_references_own on public.pro_references;
create policy pro_references_own on public.pro_references for select using (auth.uid() = user_id or public.is_staff());
drop policy if exists pro_references_own_ins on public.pro_references;
create policy pro_references_own_ins on public.pro_references for insert with check (auth.uid() = user_id);
drop policy if exists pro_references_own_del on public.pro_references;
create policy pro_references_own_del on public.pro_references for delete using (auth.uid() = user_id);

drop policy if exists sanay3y_kyc_pro_insert on storage.objects;
create policy sanay3y_kyc_pro_insert on storage.objects for insert to authenticated
with check (bucket_id = 'sanay3y-kyc-private'
  and (storage.foldername(name))[1] = 'pro'
  and (storage.foldername(name))[2] = auth.uid()::text);

drop policy if exists sanay3y_kyc_read on storage.objects;
create policy sanay3y_kyc_read on storage.objects for select to authenticated
using (bucket_id = 'sanay3y-kyc-private' and (
  ((storage.foldername(name))[1] = 'pro' and (storage.foldername(name))[2] = auth.uid()::text)
  or public.is_staff()));

create or replace function public._require_pro()
returns uuid language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_role text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  select role::text into v_role from public.profiles where id = v_uid;
  if v_role is distinct from 'professional' then raise exception 'PROFESSIONAL_ONLY' using errcode = '42501'; end if;
  return v_uid;
end $$;
revoke execute on function public._require_pro() from public, anon;

create or replace function public.rpc_add_pro_work_photo(p_storage_path text, p_caption text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int; v_id uuid;
begin
  if coalesce(length(trim(p_storage_path)),0) < 5 then raise exception 'PHOTO_REQUIRED' using errcode='22023'; end if;
  select count(*) into v_n from public.pro_work_photos where user_id = v_uid;
  if v_n >= 3 then raise exception 'TOO_MANY_PHOTOS' using errcode='22023'; end if;
  insert into public.pro_work_photos(user_id, storage_path, caption)
  values (v_uid, p_storage_path, nullif(trim(coalesce(p_caption,'')),''))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.rpc_delete_pro_work_photo(p_id uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int;
begin
  delete from public.pro_work_photos where id = p_id and user_id = v_uid;
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'PHOTO_NOT_FOUND' using errcode='22023'; end if;
  return v_n;
end $$;

create or replace function public.rpc_add_pro_reference(p_full_name text, p_phone text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int; v_id uuid; v_name text := trim(coalesce(p_full_name,'')); v_phone text := trim(coalesce(p_phone,''));
begin
  if length(v_name) < 3 then raise exception 'NAME_REQUIRED' using errcode='22023'; end if;
  if v_phone !~ '^01[0-9]{9}$' then raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode='22023'; end if;
  select count(*) into v_n from public.pro_references where user_id = v_uid;
  if v_n >= 2 then raise exception 'TOO_MANY_REFERENCES' using errcode='22023'; end if;
  insert into public.pro_references(user_id, full_name, phone) values (v_uid, v_name, v_phone) returning id into v_id;
  return v_id;
end $$;

create or replace function public.rpc_delete_pro_reference(p_id uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int;
begin
  delete from public.pro_references where id = p_id and user_id = v_uid;
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'REFERENCE_NOT_FOUND' using errcode='22023'; end if;
  return v_n;
end $$;

create or replace function public.rpc_my_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_out jsonb;
begin
  select jsonb_build_object(
    'status', pp.verification_status,
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id',w.id,'storage_path',w.storage_path,'caption',w.caption) order by w.created_at)
                        from public.pro_work_photos w where w.user_id = v_uid), '[]'::jsonb),
    'references', coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'full_name',r.full_name,'phone',r.phone) order by r.created_at)
                        from public.pro_references r where r.user_id = v_uid), '[]'::jsonb)
  ) into v_out
  from public.professional_profiles pp where pp.user_id = v_uid;
  return coalesce(v_out, '{}'::jsonb);
end $$;

create or replace function public.rpc_submit_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_photos int; v_refs int; v_status text;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = v_uid;
  select count(*) into v_refs from public.pro_references where user_id = v_uid;
  if v_photos < 3 then raise exception 'NEED_THREE_PHOTOS (% of 3)', v_photos using errcode='22023'; end if;
  if v_refs < 2 then raise exception 'NEED_TWO_REFERENCES (% of 2)', v_refs using errcode='22023'; end if;

  select verification_status::text into v_status from public.professional_profiles where user_id = v_uid;
  if v_status = 'verified' then raise exception 'ALREADY_VERIFIED' using errcode='22023'; end if;

  update public.professional_profiles set verification_status = 'under_review' where user_id = v_uid;
  return jsonb_build_object('verification_status','under_review','photos',v_photos,'references',v_refs);
end $$;

create or replace function public.rpc_staff_verification_detail(p_user_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
  if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode='42501'; end if;
  select jsonb_build_object(
    'user_id', p.id,
    'full_name', p.full_name,
    'phone', p.phone,
    'governorate', p.governorate,
    'district', p.district,
    'display_name', pp.display_name,
    'verification_status', pp.verification_status,
    'is_available', pp.is_available,
    'max_radius_km', pp.max_radius_km,
    'inspection_fee_default', pp.inspection_fee_default,
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id',w.id,'storage_path',w.storage_path,'caption',w.caption) order by w.created_at)
                        from public.pro_work_photos w where w.user_id = p.id), '[]'::jsonb),
    'references', coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'full_name',r.full_name,'phone',r.phone) order by r.created_at)
                        from public.pro_references r where r.user_id = p.id), '[]'::jsonb)
  ) into v_out
  from public.profiles p
  join public.professional_profiles pp on pp.user_id = p.id
  where p.id = p_user_id;
  if v_out is null then raise exception 'PRO_PROFILE_NOT_FOUND' using errcode='22023'; end if;
  return v_out;
end $$;

revoke execute on function public.rpc_add_pro_work_photo(text,text) from anon;
revoke execute on function public.rpc_add_pro_reference(text,text) from anon;
revoke execute on function public.rpc_submit_verification() from anon;
revoke execute on function public.rpc_my_verification() from anon;
revoke execute on function public.rpc_staff_verification_detail(uuid) from anon;
