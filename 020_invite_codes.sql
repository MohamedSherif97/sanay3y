-- 020_invite_codes.sql
-- Every technician gets a short referral code; new technicians can say who sent them.
-- Reward is non-monetary: referred technicians go first in the staff review queue.

alter table public.professional_profiles add column if not exists invite_code text;
alter table public.professional_profiles add column if not exists referred_by uuid references public.profiles(id) on delete set null;
alter table public.professional_profiles add column if not exists priority_review boolean not null default false;
create unique index if not exists ux_professional_profiles_invite_code
  on public.professional_profiles (invite_code) where invite_code is not null;

create or replace function public._new_invite_code() returns text
language plpgsql set search_path = public as $$
declare v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; v_code text; i int; k int;
begin
  for i in 1..25 loop
    v_code := '';
    for k in 1..6 loop
      v_code := v_code || substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1);
    end loop;
    if not exists (select 1 from public.professional_profiles where invite_code = v_code) then
      return v_code;
    end if;
  end loop;
  raise exception 'INVITE_CODE_GENERATION_FAILED';
end $$;

create or replace function public._ensure_invite_code(p_uid uuid) returns text
language plpgsql set search_path = public as $$
declare v_code text;
begin
  select invite_code into v_code from public.professional_profiles where user_id = p_uid;
  if v_code is not null then return v_code; end if;
  v_code := public._new_invite_code();
  update public.professional_profiles set invite_code = v_code where user_id = p_uid;
  return v_code;
end $$;

update public.professional_profiles set invite_code = public._new_invite_code() where invite_code is null;

create or replace function public.rpc_check_invite_code(p_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_name text; v_uid uuid;
begin
  if coalesce(trim(p_code), '') = '' then return jsonb_build_object('valid', false); end if;
  select pp.user_id, pp.display_name into v_uid, v_name
    from public.professional_profiles pp
   where upper(pp.invite_code) = upper(trim(p_code)) limit 1;
  if v_uid is null then return jsonb_build_object('valid', false); end if;
  return jsonb_build_object('valid', true, 'name', v_name);
end $$;

create or replace function public.rpc_my_invite()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_code text; v_cnt int; v_ver int;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  if not exists (select 1 from public.professional_profiles where user_id = v_uid) then
    raise exception 'NOT_A_PROFESSIONAL' using errcode = '22023';
  end if;
  v_code := public._ensure_invite_code(v_uid);
  select count(*) into v_cnt from public.professional_profiles where referred_by = v_uid;
  select count(*) into v_ver from public.professional_profiles
   where referred_by = v_uid and verification_status = 'verified';
  return jsonb_build_object('code', v_code, 'invited', v_cnt, 'invited_verified', v_ver);
end $$;

drop function if exists public.rpc_register(character varying, character varying, public.user_role, character varying, character varying);

create or replace function public.rpc_register(
  p_full_name character varying, p_phone character varying, p_role public.user_role,
  p_governorate character varying default 'القاهرة'::character varying,
  p_district character varying default 'مدينة نصر'::character varying,
  p_invite_code text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_ref uuid; v_code text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if p_role = 'staff' then
        raise exception 'STAFF_ACCOUNTS_ARE_CREATED_INTERNALLY' using errcode = '42501';
    end if;
    if coalesce(length(trim(p_full_name)), 0) < 3 then
        raise exception 'NAME_REQUIRED' using errcode = '22023';
    end if;
    if p_phone !~ '^01[0125][0-9]{8}$' then
        raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode = '22023';
    end if;

    insert into public.profiles (id, phone, full_name, role, governorate, district)
    values (v_uid, p_phone, p_full_name, p_role, p_governorate, p_district)
    on conflict (id) do update set full_name = excluded.full_name;

    if p_role = 'professional' then
        if coalesce(trim(p_invite_code), '') <> '' then
            select pp.user_id into v_ref from public.professional_profiles pp
             where upper(pp.invite_code) = upper(trim(p_invite_code)) and pp.user_id <> v_uid
             limit 1;
        end if;
        insert into public.professional_profiles (user_id, display_name, verification_status, referred_by, priority_review)
        values (v_uid, p_full_name, 'under_review', v_ref, v_ref is not null)
        on conflict (user_id) do nothing;
        v_code := public._ensure_invite_code(v_uid);
    end if;

    perform public._audit(v_uid, 'registered', 'profiles', v_uid,
      jsonb_build_object('role', p_role, 'referred_by', v_ref));
    return jsonb_build_object('user_id', v_uid, 'role', p_role, 'invite_code', v_code);
end $$;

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
  perform public._ensure_invite_code(v_uid);

  select jsonb_build_object('role','professional','verification_status', pp.verification_status,
                            'display_name', pp.display_name, 'invite_code', pp.invite_code)
    into v_out from public.professional_profiles pp where pp.user_id = v_uid;

  perform public._audit(v_uid, 'role_switched_to_professional', 'profiles', v_uid, jsonb_build_object('from','customer'));
  return v_out;
end $$;

revoke execute on function public.rpc_become_professional() from anon;
