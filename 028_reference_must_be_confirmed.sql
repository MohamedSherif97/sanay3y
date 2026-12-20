-- 028_reference_must_be_confirmed.sql
-- Mohamed's decision: nobody gets verified on self-declared data.
-- The reference a technician gives must be confirmed first — the admin calls or messages
-- that number, then ticks it — and only then does the account verify itself.
--   * photos (2) + at least one CONFIRMED reference = verified;
--   * a reference cannot be the technician's own number, and cannot be added twice;
--   * the admin queue shows every reference with a one-tap WhatsApp link and a confirm button;
--   * a rejected reference stays visible but never counts.

alter table public.pro_references add column if not exists confirmed_at timestamptz;
alter table public.pro_references add column if not exists confirmed_by uuid;
alter table public.pro_references add column if not exists confirm_note text;
alter table public.pro_references add column if not exists rejected_at timestamptz;
alter table public.pro_references add column if not exists rejected_reason text;

-- 1. the rule itself
create or replace function public._auto_verify_pro(p_uid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_photos int; v_refs int; v_status text;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = p_uid;
  select count(*) into v_refs   from public.pro_references
   where user_id = p_uid and confirmed_at is not null and rejected_at is null;
  select verification_status::text into v_status from public.professional_profiles where user_id = p_uid;
  if v_status is null or v_status = 'verified' then return; end if;
  if v_photos >= 2 and v_refs >= 1 then
    update public.professional_profiles set verification_status = 'verified' where user_id = p_uid;
    perform public._audit(p_uid, 'pro_auto_verified', 'professional_profiles', p_uid,
                          jsonb_build_object('photos', v_photos, 'confirmed_references', v_refs));
  end if;
end $$;
revoke execute on function public._auto_verify_pro(uuid) from public, anon;

-- 2. a reference has to be a different person, once
create or replace function public.rpc_add_pro_reference(p_full_name text, p_phone text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int; v_id uuid;
        v_name text := trim(coalesce(p_full_name,''));
        v_phone text := trim(coalesce(p_phone,''));
        v_own text;
begin
  if length(v_name) < 3 then raise exception 'NAME_REQUIRED' using errcode='22023'; end if;
  if v_phone !~ '^01[0-9]{9}$' then raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode='22023'; end if;
  select phone into v_own from public.profiles where id = v_uid;
  if v_own is not null and v_phone = v_own then
    raise exception 'REFERENCE_CANNOT_BE_YOUR_OWN_NUMBER' using errcode='22023';
  end if;
  if exists (select 1 from public.pro_references where user_id = v_uid and phone = v_phone) then
    raise exception 'REFERENCE_ALREADY_ADDED' using errcode='22023';
  end if;
  select count(*) into v_n from public.pro_references where user_id = v_uid;
  if v_n >= 2 then raise exception 'TOO_MANY_REFERENCES' using errcode='22023'; end if;
  insert into public.pro_references(user_id, full_name, phone) values (v_uid, v_name, v_phone) returning id into v_id;
  perform public._auto_verify_pro(v_uid);
  return v_id;
end $$;

-- 3. what the technician sees
create or replace function public.rpc_my_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_out jsonb;
begin
  select jsonb_build_object(
    'status', pp.verification_status,
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id',w.id,'storage_path',w.storage_path,'caption',w.caption) order by w.created_at)
                        from public.pro_work_photos w where w.user_id = v_uid), '[]'::jsonb),
    'references', coalesce((select jsonb_agg(jsonb_build_object(
                              'id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                              'confirmed', r.confirmed_at is not null and r.rejected_at is null,
                              'rejected', r.rejected_at is not null,
                              'rejected_reason', r.rejected_reason) order by r.created_at)
                        from public.pro_references r where r.user_id = v_uid), '[]'::jsonb),
    'reference_confirmed', exists (select 1 from public.pro_references r
                                    where r.user_id = v_uid and r.confirmed_at is not null and r.rejected_at is null)
  ) into v_out
  from public.professional_profiles pp where pp.user_id = v_uid;
  return coalesce(v_out, '{}'::jsonb);
end $$;

create or replace function public.rpc_submit_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_photos int; v_refs int; v_status text;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = v_uid;
  select count(*) into v_refs   from public.pro_references where user_id = v_uid and rejected_at is null;
  if v_photos < 2 then raise exception 'NEED_TWO_PHOTOS (% of 2)', v_photos using errcode='22023'; end if;
  if v_refs < 1 then raise exception 'NEED_ONE_REFERENCE (% of 1)', v_refs using errcode='22023'; end if;
  perform public._auto_verify_pro(v_uid);
  select verification_status::text into v_status from public.professional_profiles where user_id = v_uid;
  perform public._audit(v_uid, 'verification_submitted', 'professional_profiles', v_uid,
                        jsonb_build_object('photos', v_photos, 'references', v_refs, 'status', v_status));
  return jsonb_build_object('verification_status', v_status, 'photos', v_photos, 'references', v_refs,
    'reference_pending', v_status <> 'verified');
end $$;

-- 4. what the admin sees and does
create or replace function public.rpc_staff_pro_queue()
returns jsonb language plpgsql security definer set search_path = 'public', 'extensions' as $$
declare v_out jsonb;
begin
    if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;

    select coalesce(jsonb_agg(x order by (x->>'priority_review')::boolean desc, x->>'registered_at' desc), '[]'::jsonb)
      into v_out
      from (
        select jsonb_build_object(
                 'user_id',            pp.user_id,
                 'display_name',       pp.display_name,
                 'verification_status', pp.verification_status,
                 'phone',              p.phone,
                 'governorate',        p.governorate,
                 'district',           p.district,
                 'is_available',       pp.is_available,
                 'inspection_fee_default', pp.inspection_fee_default,
                 'max_radius_km',      pp.max_radius_km,
                 'rating_avg',         pp.rating_avg,
                 'jobs_count',         (select count(*) from public.bookings b where b.professional_id = pp.user_id),
                 'registered_at',      p.created_at,
                 'priority_review',    pp.priority_review,
                 'referred_by_name',   (select r.display_name from public.professional_profiles r where r.user_id = pp.referred_by),
                 'referred_by_code',   (select r.invite_code from public.professional_profiles r where r.user_id = pp.referred_by),
                 'photos_count',       (select count(*) from public.pro_work_photos w where w.user_id = pp.user_id),
                 'references',         coalesce((select jsonb_agg(jsonb_build_object(
                                          'id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                                          'confirmed', r.confirmed_at is not null and r.rejected_at is null,
                                          'rejected', r.rejected_at is not null,
                                          'rejected_reason', r.rejected_reason) order by r.created_at)
                                        from public.pro_references r where r.user_id = pp.user_id), '[]'::jsonb)
               ) as x
          from public.professional_profiles pp
          join public.profiles p on p.id = pp.user_id
         where pp.verification_status <> 'verified'
      ) t;

    return v_out;
end $$;

create or replace function public.rpc_staff_confirm_reference(p_reference_id uuid, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_pro uuid; v_name text; v_status text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode='42501'; end if;
    select user_id, full_name into v_pro, v_name from public.pro_references where id = p_reference_id;
    if v_pro is null then raise exception 'REFERENCE_NOT_FOUND' using errcode='P0002'; end if;

    update public.pro_references
       set confirmed_at = now(), confirmed_by = v_uid,
           confirm_note = nullif(trim(coalesce(p_note,'')), ''), rejected_at = null, rejected_reason = null
     where id = p_reference_id;

    perform public._auto_verify_pro(v_pro);
    select verification_status::text into v_status from public.professional_profiles where user_id = v_pro;
    perform public._audit(v_uid, 'reference_confirmed', 'pro_references', p_reference_id,
                          jsonb_build_object('professional', v_pro, 'reference_name', v_name, 'verification_status', v_status));
    return jsonb_build_object('reference_id', p_reference_id, 'professional', v_pro,
                              'reference_name', v_name, 'verification_status', v_status);
end $$;

create or replace function public.rpc_staff_reject_reference(p_reference_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_pro uuid; v_reason text := trim(coalesce(p_reason,''));
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode='42501'; end if;
    if length(v_reason) < 3 then raise exception 'REASON_REQUIRED' using errcode='22023'; end if;
    select user_id into v_pro from public.pro_references where id = p_reference_id;
    if v_pro is null then raise exception 'REFERENCE_NOT_FOUND' using errcode='P0002'; end if;
    update public.pro_references
       set rejected_at = now(), rejected_reason = v_reason, confirmed_at = null, confirmed_by = null
     where id = p_reference_id;
    perform public._audit(v_uid, 'reference_rejected', 'pro_references', p_reference_id,
                          jsonb_build_object('professional', v_pro, 'reason', v_reason));
    return jsonb_build_object('reference_id', p_reference_id, 'rejected', true);
end $$;

grant execute on function public.rpc_staff_confirm_reference(uuid, text) to authenticated;
grant execute on function public.rpc_staff_reject_reference(uuid, text) to authenticated;
revoke execute on function public.rpc_staff_confirm_reference(uuid, text) from anon;
revoke execute on function public.rpc_staff_reject_reference(uuid, text) from anon;
revoke execute on function public.rpc_staff_pro_queue() from anon;
