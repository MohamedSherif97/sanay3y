-- ============================================================================
-- SANAY3Y — Migration 004
-- One implementation of the money math and the payment ledger, callable from
-- both the app (auth.uid() actor) and the Python service (explicit actor).
-- Postgres is the single source of truth; the Python core is a client of it.
-- ============================================================================
begin;

-- 4.1 the quote arithmetic, in one place
create or replace function public.sanay3y_quote_math(
    p_labor numeric, p_materials numeric, p_inspection_fee numeric, p_commission_rate numeric
) returns jsonb language sql immutable as $$
    select jsonb_build_object(
        'grand_total_egp',  greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2)),
        'commission_egp',   round(greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2)) * p_commission_rate, 2),
        'provider_net_egp', round(greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2))
                                  - round(greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2)) * p_commission_rate, 2), 2)
    );
$$;

-- 4.2 service-side payment writer: same body as the app RPC, explicit actor
create or replace function public.svc_record_payment(
    p_booking_id uuid, p_method public.payment_method, p_idempotency_key varchar, p_actor uuid
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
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
            select cash_credit_limit, cash_commission_balance into v_limit, v_debt
              from public.professional_profiles where user_id = v_pro;
            if v_debt + v_comm > v_limit then
                raise exception 'CASH_CREDIT_LIMIT_EXCEEDED: balance % + commission % > limit %',
                    v_debt, v_comm, v_limit using errcode = '22023';
            end if;
            update public.professional_profiles
               set cash_commission_balance = cash_commission_balance + v_comm
             where user_id = v_pro;
        end;
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'cash_commission_receivable', v_pro, 'debit', v_comm,
                'عمولة مستحقة على تحصيل نقدي'),
               (v_grp, p_booking_id, 'platform_commission_revenue', null, 'credit', v_comm,
                'إيراد عمولة المنصة (نقدي)');
    else
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'customer_clearing', null, 'debit', v_amount,
                'تحصيل إلكتروني (وضع تجريبي — لا بوابة دفع حقيقية)'),
               (v_grp, p_booking_id, 'provider_payable', v_pro, 'credit', v_net,
                'صافي مستحق الصنايعي للتسوية'),
               (v_grp, p_booking_id, 'platform_commission_revenue', null, 'credit', v_comm,
                'إيراد عمولة المنصة (إلكتروني)');
    end if;

    insert into public.payments (id, booking_id, method, amount_egp, status, idempotency_key)
    values (v_pay, p_booking_id, p_method, v_amount, 'paid', p_idempotency_key);

    perform public._transition(v_req, 'payment_confirmed', p_actor, 'system', 'payment ' || v_pay);
    perform public._system_chain(v_req, array['work_scheduled']);

    return jsonb_build_object('payment_id', v_pay, 'idempotent_replay', false,
                              'amount_egp', v_amount, 'commission_egp', v_comm,
                              'provider_net_egp', v_net, 'method', p_method,
                              'current_state', 'work_scheduled');
end $$;

revoke all on function public.svc_record_payment(uuid, public.payment_method, varchar, uuid)
  from public, anon, authenticated;

-- 4.3 the app RPC now delegates, so there is one implementation
create or replace function public.rpc_record_payment(
    p_booking_id uuid, p_method public.payment_method, p_idempotency_key varchar
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    return public.svc_record_payment(p_booking_id, p_method, p_idempotency_key, v_uid);
end $$;

-- 4.4 quote submission delegates to the same math for the service path
create or replace function public.svc_submit_quote(
    p_booking_id uuid, p_labor numeric, p_materials numeric, p_commission_rate numeric, p_actor uuid
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_req uuid; v_pro uuid; v_state varchar; v_fee numeric; v_ver smallint;
    v_grand numeric; v_comm numeric; v_net numeric; v_quote uuid; v_math jsonb;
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

    v_math  := public.sanay3y_quote_math(p_labor, p_materials, v_fee, p_commission_rate);
    v_grand := (v_math->>'grand_total_egp')::numeric;
    v_comm  := (v_math->>'commission_egp')::numeric;
    v_net   := (v_math->>'provider_net_egp')::numeric;

    select coalesce(max(version_num), 0) + 1 into v_ver from public.quotes where booking_id = p_booking_id;

    insert into public.quotes (booking_id, version_num, labor_egp, materials_egp, inspection_deduction_egp,
                               commission_rate, commission_egp, grand_total_egp, status)
    values (p_booking_id, v_ver, p_labor, p_materials, coalesce(v_fee, 0),
            p_commission_rate, v_comm, v_grand, 'submitted')
    returning id into v_quote;

    if v_state = 'inspection_confirmed' then
        perform public._transition(v_req, 'inspection_completed', p_actor, 'professional', 'inspection report filed');
    end if;
    perform public._transition(v_req, 'quotation_submitted', p_actor, 'professional', 'quote v' || v_ver);

    return jsonb_build_object('quote_id', v_quote, 'version_num', v_ver, 'grand_total_egp', v_grand,
                              'commission_egp', v_comm, 'provider_net_egp', v_net,
                              'current_state', 'quotation_submitted');
end $$;

revoke all on function public.svc_submit_quote(uuid, numeric, numeric, numeric, uuid)
  from public, anon, authenticated;

create or replace function public.rpc_submit_quote(
    p_booking_id uuid, p_labor numeric, p_materials numeric, p_commission_rate numeric default 0.15
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    return public.svc_submit_quote(p_booking_id, p_labor, p_materials, p_commission_rate, v_uid);
end $$;

grant execute on function public.sanay3y_quote_math(numeric, numeric, numeric, numeric) to authenticated;

commit;
