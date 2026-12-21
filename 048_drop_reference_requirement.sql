-- 048: شهادة العميل (المرجع) اتشالت من مسار الفني نهائيًا (قرار محمد، ٢٢ ديسمبر)
-- التوثيق بقى: صورتين شغل + تأكيد الموبايل.

create or replace function public._auto_verify_pro(p_uid uuid)
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare v_photos int; v_status text; v_phone timestamptz;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = p_uid;
  select verification_status::text into v_status from public.professional_profiles where user_id = p_uid;
  select phone_verified_at into v_phone from public.profiles where id = p_uid;
  if v_status is null or v_status = 'verified' then return; end if;
  if v_photos >= 2 and v_phone is not null then
    update public.professional_profiles set verification_status = 'verified' where user_id = p_uid;
    perform public._audit(p_uid, 'pro_auto_verified', 'professional_profiles', p_uid,
                          jsonb_build_object('photos', v_photos, 'phone_verified', true));
  end if;
end $function$;

create or replace function public.rpc_submit_verification()
returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare v_uid uuid := public._require_pro(); v_photos int; v_status text;
begin
  select count(*) into v_photos from public.pro_work_photos where user_id = v_uid;
  if v_photos < 2 then raise exception 'NEED_TWO_PHOTOS (% of 2)', v_photos using errcode='22023'; end if;
  perform public._auto_verify_pro(v_uid);
  select verification_status::text into v_status from public.professional_profiles where user_id = v_uid;
  perform public._audit(v_uid, 'verification_submitted', 'professional_profiles', v_uid,
                        jsonb_build_object('photos', v_photos, 'status', v_status));
  return jsonb_build_object('verification_status', v_status, 'photos', v_photos);
end $function$;
