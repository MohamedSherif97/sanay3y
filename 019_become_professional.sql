-- 019_become_professional.sql
-- A person who signed up as a customer by mistake can switch to a technician
-- account once, before any booking exists on the customer side.

create or replace function public.rpc_become_professional()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_role text; v_name text; v_bookings int; v_out jsonb;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;

  select role::text, full_name into v_role, v_name from public.profiles where id = v_uid;
  if v_role is null then raise exception 'PROFILE_NOT_FOUND' using errcode='P0002'; end if;
  if v_role = 'professional' then raise exception 'ALREADY_PROFESSIONAL' using errcode='22023'; end if;
  if v_role <> 'customer' then raise exception 'CANNOT_SWITCH_ROLE' using errcode='22023'; end if;

  select count(*) into v_bookings from public.bookings where customer_id = v_uid;
  if v_bookings > 0 then raise exception 'HAS_BOOKINGS (% bookings)', v_bookings using errcode='22023'; end if;

  insert into public.professional_profiles(user_id, display_name)
  values (v_uid, coalesce(nullif(trim(v_name), ''), 'صنايعي'))
  on conflict (user_id) do nothing;

  update public.profiles set role = 'professional' where id = v_uid;

  select jsonb_build_object('role','professional','verification_status', pp.verification_status,
                            'display_name', pp.display_name)
    into v_out from public.professional_profiles pp where pp.user_id = v_uid;

  perform public._audit(v_uid, 'role_switched_to_professional', 'profiles', v_uid, jsonb_build_object('from','customer'));
  return v_out;
end $$;

revoke execute on function public.rpc_become_professional() from anon;
