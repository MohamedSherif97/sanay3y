-- ============================================================================
-- SANAY3Y — Migration 011
-- The technician's own profile, and the staff verification queue that
-- activates a new technician.
--
-- Why this exists: rpc_register creates every new technician with
-- verification_status = 'under_review', and rpc_submit_offer refuses anyone
-- who is not 'verified'. Until now nothing could move that status, so a real
-- technician who signed up was stuck forever and could never bid. There was
-- also no way for a technician to set their own name, area, radius, default
-- inspection fee or availability.
--
-- Money is untouched by this migration: no ledger table, no payment, no state
-- transition is written here.
-- ============================================================================
begin;

-- 011.1 the technician edits their own working profile
create or replace function public.rpc_update_pro_profile(
    p_display_name varchar,
    p_max_radius_km integer,
    p_inspection_fee_default numeric,
    p_is_available boolean,
    p_governorate varchar default null,
    p_district varchar default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid  uuid := auth.uid();
    v_role public.user_role;
    v_out  jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;

    select role into v_role from public.profiles where id = v_uid;
    if v_role is distinct from 'professional' then
        raise exception 'PROFESSIONAL_ONLY' using errcode = '42501';
    end if;

    if coalesce(length(trim(p_display_name)), 0) < 3 then
        raise exception 'NAME_REQUIRED' using errcode = '22023';
    end if;
    if p_max_radius_km is null or p_max_radius_km < 1 or p_max_radius_km > 60 then
        raise exception 'RADIUS_OUT_OF_RANGE' using errcode = '22023';
    end if;
    if p_inspection_fee_default is null or p_inspection_fee_default < 0 or p_inspection_fee_default > 1000 then
        raise exception 'INSPECTION_FEE_OUT_OF_RANGE' using errcode = '22023';
    end if;

    update public.professional_profiles
       set display_name           = trim(p_display_name),
           max_radius_km          = p_max_radius_km,
           inspection_fee_default = p_inspection_fee_default,
           is_available           = coalesce(p_is_available, is_available)
     where user_id = v_uid
    returning jsonb_build_object(
                 'display_name', display_name,
                 'max_radius_km', max_radius_km,
                 'inspection_fee_default', inspection_fee_default,
                 'is_available', is_available,
                 'verification_status', verification_status
              ) into v_out;

    if v_out is null then raise exception 'PRO_PROFILE_MISSING' using errcode = 'P0002'; end if;

    if p_governorate is not null and length(trim(p_governorate)) > 0 then
        update public.profiles
           set governorate = trim(p_governorate),
               district    = coalesce(nullif(trim(coalesce(p_district, '')), ''), district)
         where id = v_uid;
    end if;

    perform public._audit(v_uid, 'pro_profile_updated', 'professional_profiles', v_uid, v_out);
    return v_out;
end $$;

grant execute on function public.rpc_update_pro_profile(varchar, integer, numeric, boolean, varchar, varchar) to authenticated;

-- 011.2 the staff queue: every technician who is not verified yet
create or replace function public.rpc_staff_pro_queue()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_out jsonb;
begin
    if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;

    select coalesce(jsonb_agg(x order by x->>'registered_at' desc), '[]'::jsonb) into v_out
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
                 'registered_at',      p.created_at
               ) as x
          from public.professional_profiles pp
          join public.profiles p on p.id = pp.user_id
         where pp.verification_status <> 'verified'
      ) t;

    return v_out;
end $$;

grant execute on function public.rpc_staff_pro_queue() to authenticated;

-- 011.3 staff verifies, rejects, or sends a technician back for resubmission
create or replace function public.rpc_staff_set_verification(
    p_user_id uuid,
    p_status public.verification_status,
    p_note text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;

    if p_status::text not in ('verified', 'rejected', 'under_review', 'resubmission_required') then
        raise exception 'INVALID_VERIFICATION_STATUS (%)', p_status using errcode = '22023';
    end if;
    if p_status::text <> 'verified' and coalesce(length(trim(p_note)), 0) < 5 then
        raise exception 'NOTE_REQUIRED' using errcode = '22023';
    end if;

    update public.professional_profiles
       set verification_status = p_status
     where user_id = p_user_id
    returning jsonb_build_object(
                 'user_id', p_user_id,
                 'display_name', display_name,
                 'verification_status', verification_status
              ) into v_out;

    if v_out is null then raise exception 'PRO_PROFILE_NOT_FOUND' using errcode = 'P0002'; end if;

    perform public._audit(v_uid, 'pro_verification_' || p_status::text, 'professional_profiles', p_user_id,
                          jsonb_build_object('status', p_status::text, 'note', p_note));
    return v_out;
end $$;

grant execute on function public.rpc_staff_set_verification(uuid, public.verification_status, text) to authenticated;

commit;
