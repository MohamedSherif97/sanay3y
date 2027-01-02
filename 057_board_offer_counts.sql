-- 057_board_offer_counts.sql
-- قرار الرئيس التنفيذي (٢ يناير ٢٠٢٧): الفني لازم يعرف الطلب عليه عروض ولا لسه،
-- بدل شارة «عروض متاحة» اللي كانت بتلبس عليه.
--
-- اللي بيتغير: عمود واحد جديد (offers_count) في get_masked_requests_for_pro،
-- وهو عدد العروض المعلّقة على الطلب (status = 'pending').
-- تغيير نوع الإرجاع مش بيقبل create or replace، فالدالة بتتشال وتتعاد بنفس الجسم
-- ونفس الشروط ونفس الترتيب — مفيش أي تغيير تاني في السلوك.
--
-- بعد التنفيذ: الواجهة بتقرا offers_count لو موجود، ولو مش موجود بتفضل على
-- «متاح للعرض» المحايدة (يعني مفيش ادعاء غلط قبل الترحيل).
--
-- ده ملف كتابة على القاعدة. مفيش تنفيذ من هنا — وكيل عنده صلاحية القاعدة ينفذه.

drop function if exists public.get_masked_requests_for_pro();

create function public.get_masked_requests_for_pro()
returns table(id uuid, request_code character varying, category character varying, governorate character varying,
              district character varying, masked_address text, urgency character varying,
              problem_description text, current_state character varying, created_at timestamp with time zone,
              offers_count integer)
language sql security definer set search_path = 'public', 'extensions'
as $function$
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
        r.urgency, r.problem_description, r.current_state, r.created_at,
        (select count(*)::int from public.offers o
          where o.request_id = r.id and o.status = 'pending') as offers_count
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
$function$;

-- الصلاحية بتترجع زي ما كانت: المسجل بس
revoke all on function public.get_masked_requests_for_pro() from public, anon;
grant execute on function public.get_masked_requests_for_pro() to authenticated, service_role;
