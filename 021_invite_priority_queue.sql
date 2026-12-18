-- 021_invite_priority_queue.sql
-- Technicians who arrived on someone's invite code go first in the staff review queue,
-- and the queue shows who invited them.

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
                 'referred_by_code',   (select r.invite_code from public.professional_profiles r where r.user_id = pp.referred_by)
               ) as x
          from public.professional_profiles pp
          join public.profiles p on p.id = pp.user_id
         where pp.verification_status <> 'verified'
      ) t;

    return v_out;
end $$;
