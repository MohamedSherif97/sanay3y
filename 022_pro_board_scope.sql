-- 022_pro_board_scope.sql
-- The technician board now respects his own scope.
-- Before: every technician saw every open request in Egypt and the district/radius in his profile did nothing.
-- Now: he sees requests in his own governorate (so an Alexandria technician never sees Cairo work),
--       his own district first, and his own booked jobs always.

create or replace function public.get_masked_requests_for_pro()
returns table (
    id uuid, request_code varchar, category varchar, governorate varchar, district varchar,
    masked_address text, urgency varchar, problem_description text, current_state varchar, created_at timestamptz
) language sql security definer set search_path = public, extensions as $$
    with me as (
        select p.governorate, p.district
        from public.profiles p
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
      and (
        exists (select 1 from public.bookings b2 where b2.request_id = r.id and b2.professional_id = auth.uid())
        or (me.governorate is not null and r.governorate = me.governorate)
      )
    order by (r.district = me.district) desc nulls last, r.created_at desc;
$$;

grant execute on function public.get_masked_requests_for_pro() to authenticated;

commit;
