-- 030_phone_verify_code.sql
-- Mohamed's decision: a technician's mobile number must be confirmed by a code before he can
-- advertise (submit offers).
-- Delivery today: the app shows the code and opens WhatsApp to the platform number with the code
-- ready to send; the code arrives from the technician's own number, and the admin confirms it with
-- one tap. No SMS gateway is configured, so this is the working path — swapping in a paid sender
-- later only changes who confirms, not the data model.

alter table public.profiles add column if not exists phone_verified_at timestamptz;
alter table public.profiles add column if not exists phone_verified_by uuid;
alter table public.profiles add column if not exists phone_verify_code text;
alter table public.profiles add column if not exists phone_code_at timestamptz;

create or replace function public._new_phone_code() returns text
language sql volatile set search_path = public as $$
  select lpad((floor(random() * 1000000))::int::text, 6, '0');
$$;

create or replace function public._ensure_phone_code(p_uid uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v_code text;
begin
  select phone_verify_code into v_code from public.profiles where id = p_uid;
  if v_code is not null then return v_code; end if;
  v_code := public._new_phone_code();
  update public.profiles set phone_verify_code = v_code, phone_code_at = now() where id = p_uid;
  return v_code;
end $$;

-- the technician's screen
create or replace function public.rpc_my_phone_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_phone text; v_verified timestamptz; v_code text; v_at timestamptz;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  select phone, phone_verified_at into v_phone, v_verified from public.profiles where id = v_uid;
  if v_phone is null then raise exception 'PROFILE_NOT_FOUND' using errcode = 'P0002'; end if;
  v_code := public._ensure_phone_code(v_uid);
  select phone_code_at into v_at from public.profiles where id = v_uid;
  return jsonb_build_object('phone', v_phone, 'verified', v_verified is not null,
                            'code', case when v_verified is null then v_code else null end,
                            'code_at', v_at, 'verified_at', v_verified);
end $$;

create or replace function public.rpc_regenerate_phone_code()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_at timestamptz; v_code text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  select phone_code_at into v_at from public.profiles where id = v_uid;
  if v_at is not null and v_at > now() - interval '2 minutes' then
    raise exception 'WAIT_BEFORE_NEW_CODE' using errcode = '22023';
  end if;
  v_code := public._new_phone_code();
  update public.profiles set phone_verify_code = v_code, phone_code_at = now() where id = v_uid;
  perform public._audit(v_uid, 'phone_code_regenerated', 'profiles', v_uid, '{}'::jsonb);
  return jsonb_build_object('code', v_code);
end $$;

-- the admin's one tap
create or replace function public.rpc_staff_confirm_phone(p_user_id uuid, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_phone text; v_name text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
  select phone, full_name into v_phone, v_name from public.profiles where id = p_user_id;
  if v_phone is null then raise exception 'PROFILE_NOT_FOUND' using errcode = 'P0002'; end if;
  update public.profiles
     set phone_verified_at = now(), phone_verified_by = v_uid, phone_verify_code = null
   where id = p_user_id;
  perform public._audit(v_uid, 'phone_confirmed', 'profiles', p_user_id,
                        jsonb_build_object('phone', v_phone, 'note', nullif(trim(coalesce(p_note,'')), '')));
  return jsonb_build_object('user_id', p_user_id, 'phone', v_phone, 'name', v_name, 'verified', true);
end $$;

-- the gate: no offers until the number is confirmed
create or replace function public.rpc_submit_offer(
    p_request_id uuid, p_inspection_fee numeric, p_notes text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_offer_id uuid;
    v_state varchar;
    v_debt numeric; v_limit numeric;
    v_phone_ok timestamptz;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles
                    where user_id = v_uid and verification_status = 'verified') then
        raise exception 'PROFESSIONAL_NOT_VERIFIED' using errcode = '42501';
    end if;
    select phone_verified_at into v_phone_ok from public.profiles where id = v_uid;
    if v_phone_ok is null then
        raise exception 'PHONE_NOT_VERIFIED' using errcode = '42501';
    end if;
    if p_inspection_fee is null or p_inspection_fee < 0 then
        raise exception 'INVALID_INSPECTION_FEE' using errcode = '22023';
    end if;

    select cash_commission_balance, cash_credit_limit into v_debt, v_limit
      from public.professional_profiles where user_id = v_uid;
    if coalesce(v_limit, 0) > 0 and coalesce(v_debt, 0) >= v_limit then
        raise exception 'CASH_COMMISSION_CAP_REACHED: owed % of %', coalesce(v_debt,0), v_limit
            using errcode = '22023';
    end if;

    select current_state into v_state from public.service_requests where id = p_request_id;
    if v_state is null then raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_state not in ('matching', 'offers_available') then
        raise exception 'REQUEST_NOT_OPEN_FOR_OFFERS (%)', v_state using errcode = '22023';
    end if;

    insert into public.offers (request_id, professional_id, inspection_fee_egp, notes, status)
    values (p_request_id, v_uid, p_inspection_fee, p_notes, 'pending')
    on conflict (request_id, professional_id) do update
        set inspection_fee_egp = excluded.inspection_fee_egp,
            notes = excluded.notes
    returning id into v_offer_id;

    perform public._audit(v_uid, 'offer_submitted', 'offers', v_offer_id,
                          jsonb_build_object('request_id', p_request_id, 'fee', p_inspection_fee));
    return jsonb_build_object('offer_id', v_offer_id, 'request_id', p_request_id);
end $$;

-- the admin queue shows which technicians still have an unconfirmed number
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
                 'phone_verified',     p.phone_verified_at is not null,
                 'phone_code',         p.phone_verify_code,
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
            or p.phone_verified_at is null
      ) t;

    return v_out;
end $$;

grant execute on function public.rpc_my_phone_verification() to authenticated;
grant execute on function public.rpc_regenerate_phone_code() to authenticated;
grant execute on function public.rpc_staff_confirm_phone(uuid, text) to authenticated;
revoke execute on function public.rpc_my_phone_verification() from anon;
revoke execute on function public.rpc_regenerate_phone_code() from anon;
revoke execute on function public.rpc_staff_confirm_phone(uuid, text) from anon;
revoke execute on function public._ensure_phone_code(uuid) from public, anon, authenticated;
revoke execute on function public._new_phone_code() from public, anon, authenticated;
