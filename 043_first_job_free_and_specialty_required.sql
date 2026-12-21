-- 043: two of Mohamed's priority decisions.
--  1) A technician's first job is commission-free for his first month on the platform.
--     The waiver is decided where the money math lives (the quote), stored on the quote,
--     and the ledger simply carries no commission lines for that job, so it stays balanced.
--  2) A technician without a specialty no longer receives requests until he picks one,
--     so the app cannot look "empty" without telling him why.
insert into public.platform_settings (key, value, updated_at)
values ('first_job_free_enabled', '1', now()), ('first_job_free_days', '30', now())
on conflict (key) do nothing;

alter table public.quotes add column if not exists commission_waived_egp numeric not null default 0;

create or replace function public._pro_first_job_free(p_pro uuid)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare v_on text; v_days int; v_created timestamptz;
begin
    if p_pro is null then return false; end if;
    select value into v_on from public.platform_settings where key = 'first_job_free_enabled';
    if coalesce(v_on, '0') <> '1' then return false; end if;
    select coalesce(value::int, 30) into v_days from public.platform_settings where key = 'first_job_free_days';
    select created_at into v_created from public.profiles where id = p_pro;
    if v_created is null then return false; end if;
    if now() > v_created + ((coalesce(v_days, 30)) || ' days')::interval then return false; end if;
    if exists (select 1 from public.bookings b
                 join public.service_requests r on r.id = b.request_id
                where b.professional_id = p_pro
                  and r.current_state in ('completed','closed')) then
        return false;
    end if;
    return true;
end $$;

create or replace function public._quote_math_for_pro(
    p_pro uuid, p_labor numeric, p_materials numeric, p_inspection_fee numeric, p_commission_rate numeric
) returns jsonb language sql stable security definer set search_path = public as $$
    with t as (
        select greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2)) as total
    ), m as (
        select total,
               least(round(total * coalesce(p_commission_rate, public._commission_rate()), 2), public._commission_cap()) as base
        from t
    )
    select jsonb_build_object(
        'grand_total_egp', m.total,
        'commission_egp', case when f.free then 0 else m.base end,
        'commission_waived_egp', case when f.free then m.base else 0 end,
        'provider_net_egp', case when f.free then m.total else round(m.total - m.base, 2) end,
        'first_job_free', f.free
    )
    from m, (select public._pro_first_job_free(p_pro) as free) f;
$$;

create or replace function public.get_masked_requests_for_pro()
returns table(id uuid, request_code character varying, category character varying, governorate character varying, district character varying, masked_address text, urgency character varying, problem_description text, current_state character varying, created_at timestamp with time zone)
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
        r.urgency, r.problem_description, r.current_state, r.created_at
    from public.service_requests r
    left join me on true
    where (r.current_state in ('matching', 'offers_available')
           or exists (select 1 from public.bookings b where b.request_id = r.id and b.professional_id = auth.uid()))
      and not exists (select 1 from public.offer_declines d
                       where d.request_id = r.id and d.professional_id = auth.uid())
      and not coalesce(me.hold_active, false)
      and me.specialty is not null
      and (
        exists (select 1 from public.bookings b2 where b2.request_id = r.id and b2.professional_id = auth.uid())
        or (me.governorate is not null and r.governorate = me.governorate)
      )
      and public._specialty_matches(me.specialty, r.category)
    order by (r.district = me.district) desc nulls last, r.created_at desc;
$function$;

CREATE OR REPLACE FUNCTION public.svc_submit_quote(p_booking_id uuid, p_labor numeric, p_materials numeric, p_commission_rate numeric, p_actor uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
    v_req uuid; v_pro uuid; v_state varchar; v_fee numeric; v_ver smallint;
    v_grand numeric; v_comm numeric; v_net numeric; v_quote uuid; v_math jsonb; v_waived numeric := 0;
begin
    if p_labor is null or p_materials is null or p_labor < 0 or p_materials < 0 then
        raise exception 'INVALID_AMOUNTS' using errcode = '22023';
    end if;
    if p_commission_rate is null or p_commission_rate < 0 or p_commission_rate > 0.5 then
        raise exception 'INVALID_COMMISSION_RATE' using errcode = '22023';
    end if;

    select b.request_id, b.professional_id, r.current_state, o.inspection_fee_egp
      into v_req, v_pro, v_state, v_fee
      from public.bookings b
      join public.service_requests r on r.id = b.request_id
      join public.offers o on o.id = b.offer_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if p_actor is not null and v_pro <> p_actor then
        raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501';
    end if;
    if v_state not in ('inspection_confirmed', 'inspection_completed', 'quotation_revision_requested') then
        raise exception 'QUOTE_NOT_ALLOWED_IN_STATE (%)', v_state using errcode = '22023';
    end if;

    v_math  := public._quote_math_for_pro(v_pro, p_labor, p_materials, v_fee, p_commission_rate);
    v_grand := (v_math->>'grand_total_egp')::numeric;
    v_comm  := (v_math->>'commission_egp')::numeric;
    v_net   := (v_math->>'provider_net_egp')::numeric;
    v_waived := (v_math->>'commission_waived_egp')::numeric;

    select coalesce(max(version_num), 0) + 1 into v_ver from public.quotes where booking_id = p_booking_id;

    insert into public.quotes (booking_id, version_num, labor_egp, materials_egp, inspection_deduction_egp,
                               commission_rate, commission_egp, commission_waived_egp, grand_total_egp, status)
    values (p_booking_id, v_ver, p_labor, p_materials, coalesce(v_fee, 0),
            p_commission_rate, v_comm, v_waived, v_grand, 'submitted')
    returning id into v_quote;

    if v_state = 'inspection_confirmed' then
        perform public._transition(v_req, 'inspection_completed', p_actor, 'professional', 'inspection report filed');
    end if;
    perform public._transition(v_req, 'quotation_submitted', p_actor, 'professional', 'quote v' || v_ver);

    return jsonb_build_object('quote_id', v_quote, 'version_num', v_ver, 'grand_total_egp', v_grand,
                              'commission_egp', v_comm, 'commission_waived_egp', v_waived,
                              'provider_net_egp', v_net, 'first_job_free', (v_waived > 0),
                              'current_state', 'quotation_submitted');
end $function$;

CREATE OR REPLACE FUNCTION public.svc_record_payment(p_booking_id uuid, p_method payment_method, p_idempotency_key character varying, p_actor uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
    v_req uuid; v_cust uuid; v_pro uuid; v_state varchar;
    v_amount numeric; v_comm numeric; v_net numeric; v_pay uuid; v_grp uuid; v_existing uuid;
begin
    if coalesce(length(trim(p_idempotency_key)), 0) < 6 then
        raise exception 'IDEMPOTENCY_KEY_REQUIRED' using errcode = '22023';
    end if;

    select b.request_id, b.customer_id, b.professional_id, r.current_state
      into v_req, v_cust, v_pro, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if p_actor is not null and v_cust <> p_actor then
        raise exception 'NOT_REQUEST_OWNER' using errcode = '42501';
    end if;

    select id into v_existing from public.payments where idempotency_key = p_idempotency_key;
    if v_existing is not null then
        return jsonb_build_object('payment_id', v_existing, 'idempotent_replay', true, 'current_state', v_state);
    end if;
    if v_state <> 'payment_pending' then
        raise exception 'PAYMENT_NOT_ALLOWED_IN_STATE (%)', v_state using errcode = '22023';
    end if;

    select grand_total_egp, commission_egp into v_amount, v_comm
      from public.quotes where booking_id = p_booking_id and status = 'approved'
     order by version_num desc limit 1;
    if v_amount is null then raise exception 'NO_APPROVED_QUOTE' using errcode = '22023'; end if;
    v_net := round(v_amount - v_comm, 2);

    v_grp := extensions.uuid_generate_v4();
    v_pay := extensions.uuid_generate_v4();

    if p_method = 'cash' then
        declare v_limit numeric; v_debt numeric;
        begin
            -- the cash cap is enforced when the technician takes NEW work (rpc_submit_offer).
            -- Recording the money he already collected must never be refused, or a job that is
            -- done can never be closed.
            update public.professional_profiles
               set cash_commission_balance = cash_commission_balance + v_comm
             where user_id = v_pro;
        end;
        if v_comm > 0 then
            insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                               direction, amount_egp, description)
            values (v_grp, p_booking_id, 'cash_commission_receivable', v_pro, 'debit', v_comm,
                    'عمولة مستحقة على تحصيل نقدي'),
                   (v_grp, p_booking_id, 'platform_commission_revenue', null, 'credit', v_comm,
                    'إيراد عمولة المنصة (نقدي)');
        end if;
    else
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'customer_clearing', null, 'debit', v_amount,
                'تحصيل إلكتروني (وضع تجريبي — لا بوابة دفع حقيقية)'),
               (v_grp, p_booking_id, 'provider_payable', v_pro, 'credit', v_net,
                'صافي مستحق الصنايعي للتسوية');
        if v_comm > 0 then
            insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                               direction, amount_egp, description)
            values (v_grp, p_booking_id, 'platform_commission_revenue', null, 'credit', v_comm,
                    'إيراد عمولة المنصة (إلكتروني)');
        end if;
    end if;

    if v_comm = 0 then
        perform public._audit(coalesce(p_actor, v_cust), 'commission_waived_first_job', 'payments', v_pay,
                              jsonb_build_object('booking_id', p_booking_id, 'pro_id', v_pro,
                                                 'waived_egp', coalesce((select commission_waived_egp from public.quotes
                                                                          where booking_id = p_booking_id and status = 'approved'
                                                                          order by version_num desc limit 1), 0)));
    end if;

    insert into public.payments (id, booking_id, method, amount_egp, status, idempotency_key)
    values (v_pay, p_booking_id, p_method, v_amount, 'paid', p_idempotency_key);

    perform public._transition(v_req, 'payment_confirmed', p_actor, 'system', 'payment ' || v_pay);
    perform public._system_chain(v_req, array['work_scheduled']);

    return jsonb_build_object('payment_id', v_pay, 'idempotent_replay', false,
                              'amount_egp', v_amount, 'commission_egp', v_comm,
                              'provider_net_egp', v_net, 'method', p_method,
                              'current_state', 'work_scheduled');
end $function$;
