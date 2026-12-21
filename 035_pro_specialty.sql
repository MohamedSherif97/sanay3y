-- 035: a technician has a trade, and the request board respects it.
alter table public.professional_profiles add column if not exists specialty text;

create or replace function public.rpc_pro_set_specialty(p_specialty text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_role public.user_role; v_s text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select role into v_role from public.profiles where id = v_uid;
    if v_role is distinct from 'professional' then
        raise exception 'PROFESSIONAL_ONLY' using errcode = '42501';
    end if;
    v_s := nullif(trim(coalesce(p_specialty, '')), '');
    if v_s is not null and v_s not in ('سباكة','كهرباء','تكييف','أجهزة منزلية','نجارة','ألوميتال') then
        raise exception 'INVALID_SPECIALTY' using errcode = '22023';
    end if;
    update public.professional_profiles set specialty = v_s where user_id = v_uid;
    return jsonb_build_object('specialty', v_s);
end $$;
grant execute on function public.rpc_pro_set_specialty(text) to authenticated;
revoke execute on function public.rpc_pro_set_specialty(text) from anon;

-- the board: same governorate, and only his own trade (a technician with no trade set keeps seeing everything)
create or replace function public.get_masked_requests_for_pro()
returns table(id uuid, request_code character varying, category character varying, governorate character varying, district character varying, masked_address text, urgency character varying, problem_description text, current_state character varying, created_at timestamp with time zone)
language sql security definer set search_path = 'public', 'extensions'
as $function$
    with me as (
        select p.governorate, p.district, pp.specialty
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
      and (
        exists (select 1 from public.bookings b2 where b2.request_id = r.id and b2.professional_id = auth.uid())
        or (me.governorate is not null and r.governorate = me.governorate)
      )
      and (me.specialty is null or r.category is null or r.category = me.specialty)
    order by (r.district = me.district) desc nulls last, r.created_at desc;
$function$;
