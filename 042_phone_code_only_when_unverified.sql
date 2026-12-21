-- 042: a verified pro's app load must not mint a new verification code.
-- rpc_staff_confirm_phone clears phone_verify_code, so every later page load
-- created a fresh code and pushed a «كود تحقق» notice to staff for a number
-- that was already confirmed.

create or replace function public.rpc_my_phone_verification()
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_uid uuid := auth.uid(); v_phone text; v_verified timestamptz; v_code text; v_at timestamptz;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  select phone, phone_verified_at into v_phone, v_verified from public.profiles where id = v_uid;
  if v_phone is null then raise exception 'PROFILE_NOT_FOUND' using errcode = 'P0002'; end if;
  if v_verified is null then
    v_code := public._ensure_phone_code(v_uid);
  end if;
  select phone_code_at into v_at from public.profiles where id = v_uid;
  return jsonb_build_object('phone', v_phone, 'verified', v_verified is not null,
                            'code', v_code, 'code_at', v_at, 'verified_at', v_verified);
end $function$;
