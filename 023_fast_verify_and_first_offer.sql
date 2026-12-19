-- 023_fast_verify_and_first_offer.sql
-- 1) Lighter verification: 2 work photos + 1 reference, and the account verifies itself
--    as soon as both are there (no manual staff review).
-- 2) The first request ever raised in a district gets an automatic offer from the
--    first verified technician of that district, so the promise "first request in
--    your area is yours" is server logic, not manual work.

create or replace function public._auto_verify_pro(p_uid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_photos int; v_refs int; v_status text;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = p_uid;
  select count(*) into v_refs   from public.pro_references   where user_id = p_uid;
  select verification_status::text into v_status from public.professional_profiles where user_id = p_uid;
  if v_status = 'verified' then return; end if;
  if v_photos >= 2 and v_refs >= 1 then
    update public.professional_profiles set verification_status = 'verified' where user_id = p_uid;
    perform public._audit(p_uid, 'pro_auto_verified', 'professional_profiles', p_uid,
                          jsonb_build_object('photos', v_photos, 'references', v_refs));
  end if;
end $$;
revoke execute on function public._auto_verify_pro(uuid) from public, anon;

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
  perform public._auto_verify_pro(v_uid);
  return v_id;
end $$;

create or replace function public.rpc_add_pro_reference(p_full_name text, p_phone text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_n int; v_id uuid;
        v_name text := trim(coalesce(p_full_name,'')); v_phone text := trim(coalesce(p_phone,''));
begin
  if length(v_name) < 3 then raise exception 'NAME_REQUIRED' using errcode='22023'; end if;
  if v_phone !~ '^01[0-9]{9}$' then raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode='22023'; end if;
  select count(*) into v_n from public.pro_references where user_id = v_uid;
  if v_n >= 2 then raise exception 'TOO_MANY_REFERENCES' using errcode='22023'; end if;
  insert into public.pro_references(user_id, full_name, phone) values (v_uid, v_name, v_phone) returning id into v_id;
  perform public._auto_verify_pro(v_uid);
  return v_id;
end $$;

create or replace function public.rpc_submit_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_photos int; v_refs int;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = v_uid;
  select count(*) into v_refs   from public.pro_references   where user_id = v_uid;
  if v_photos < 2 then raise exception 'NEED_TWO_PHOTOS (% of 2)', v_photos using errcode='22023'; end if;
  if v_refs < 1 then raise exception 'NEED_ONE_REFERENCE (% of 1)', v_refs using errcode='22023'; end if;
  perform public._auto_verify_pro(v_uid);
  return jsonb_build_object('verification_status','verified','photos',v_photos,'references',v_refs);
end $$;

create or replace function public._auto_first_offer(p_request_id uuid, p_gov varchar, p_dist varchar)
returns void language plpgsql security definer set search_path = public as $$
declare v_first uuid; v_fee numeric; v_prior int; v_offer uuid;
begin
  select count(*) into v_prior from public.service_requests
   where governorate = p_gov and district = p_dist and id <> p_request_id;
  if v_prior > 0 then return; end if;

  select pp.user_id, coalesce(pp.inspection_fee_default, 100)
    into v_first, v_fee
    from public.professional_profiles pp
    join public.profiles p on p.id = pp.user_id
   where pp.verification_status = 'verified'
     and p.governorate = p_gov and p.district = p_dist and p.is_active
   order by pp.created_at asc nulls last
   limit 1;
  if v_first is null then return; end if;

  insert into public.offers (request_id, professional_id, inspection_fee_egp, notes, status)
  values (p_request_id, v_first, v_fee, 'أول طلب في المنطقة — عرض تلقائي', 'pending')
  on conflict (request_id, professional_id) do nothing
  returning id into v_offer;

  if v_offer is not null then
    perform public._audit(v_first, 'first_offer_in_district', 'offers', v_offer,
                          jsonb_build_object('request_id', p_request_id, 'district', p_dist, 'fee', v_fee));
  end if;
end $$;
revoke execute on function public._auto_first_offer(uuid, varchar, varchar) from public, anon;

create or replace function public.rpc_submit_request(
    p_category varchar, p_governorate varchar, p_district varchar, p_full_address text,
    p_urgency varchar, p_payment_method public.payment_method, p_description text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_id  uuid;
    v_code varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.profiles where id = v_uid and role = 'customer') then
        raise exception 'ONLY_CUSTOMERS_CAN_REQUEST' using errcode = '42501';
    end if;
    if coalesce(length(trim(p_description)), 0) < 10 then
        raise exception 'DESCRIPTION_TOO_SHORT' using errcode = '22023';
    end if;

    insert into public.service_requests
        (customer_id, category, governorate, district, full_address, urgency,
         payment_method, problem_description, current_state)
    values
        (v_uid, p_category, p_governorate, p_district, p_full_address, coalesce(p_urgency, 'عادي'),
         coalesce(p_payment_method, 'card'), p_description, 'draft')
    returning id, request_code into v_id, v_code;

    perform public._transition(v_id, 'submitted', v_uid, 'customer', 'customer submitted the request');
    perform public._system_chain(v_id, array['matching', 'offers_available']);
    perform public._auto_first_offer(v_id, p_governorate, p_district);

    return jsonb_build_object('request_id', v_id, 'request_code', v_code, 'current_state', 'offers_available');
end $$;

commit;
