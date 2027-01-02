-- 057_rollback.sql
-- رول باك للترحيل 057. بيرجّع get_masked_requests_for_pro بالظبط زي ما كانت
-- قبل التنفيذ (نسخة 044، ١٠ أعمدة، من غير offers_count).
-- الباك أب الحرفي اللي اتسحب من القاعدة قبل التغيير: 057_backup_before.sql
-- الترتيب: drop (لأن نوع الإرجاع بيتغير) ثم create ثم الصلاحيات.

drop function if exists public.get_masked_requests_for_pro();

CREATE FUNCTION public.get_masked_requests_for_pro()
 RETURNS TABLE(id uuid, request_code character varying, category character varying, governorate character varying, district character varying, masked_address text, urgency character varying, problem_description text, current_state character varying, created_at timestamp with time zone)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
    with me as (
        select p.governorate, p.district, pp.specialty, coalesce(pp.hold_active, false) as hold_active
        from public.profiles p
        left join public.professional_profiles pp on pp.user_id = p.id
        where p.id = auth.uid()
    )
    select
        r.id, r.request_code, r.category, r.governorate, r.district,
        case
            when exists (select 1 from public.bookings b
                          where b.request_id = r.id and b.professional_id = auth.uid() and b.pii_unlocked = true)
            then r.full_address
            else r.governorate || ' - ' || r.district || ' (يُكشف العنوان التفصيلي بعد الحجز)'
        end as masked_address,
        r.urgency, r.problem_description, r.current_state, r.created_at
    from public.service_requests r
    left join me on true
    where (r.current_state in ('matching', 'offers_available')
           or exists (select 1 from public.bookings b where b.request_id = r.id and b.professional_id = auth.uid()))
      and not exists (select 1 from public.offer_declines d
                       where d.request_id = r.id and d.professional_id = auth.uid())
      and not coalesce(me.hold_active, false)
      and (
        exists (select 1 from public.bookings b2 where b2.request_id = r.id and b2.professional_id = auth.uid())
        or (me.governorate is not null and r.governorate = me.governorate)
      )
      and public._specialty_matches(me.specialty, r.category)
    order by (r.district = me.district) desc nulls last, r.created_at desc;
$function$


revoke all on function public.get_masked_requests_for_pro() from public, anon;
grant execute on function public.get_masked_requests_for_pro() to authenticated, service_role;
