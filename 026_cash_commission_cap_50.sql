-- 026_cash_commission_cap_50.sql
-- Mohamed's decision: the cash commission cap is 50 EGP instead of 500.
-- Behaviour change:
--   * the cap is a running balance per technician (cumulative until he settles) — not monthly,
--     not per job;
--   * the block moves to the moment he takes NEW work: at or over the cap he cannot submit new
--     offers. Before this the block sat on recording a cash payment, so a customer could not close
--     a job that was already done — with a 50 cap any job over ~333 EGP would deadlock;
--   * staff can record a settlement, which lowers the balance and lifts the block.

alter table public.professional_profiles alter column cash_credit_limit set default 50;
update public.professional_profiles set cash_credit_limit = 50;

-- 1. recording money already collected is never refused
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
end $function$


;

revoke all on function public.svc_record_payment(uuid, public.payment_method, varchar, uuid)
  from public, anon, authenticated;

-- 2. the cap blocks taking new work
create or replace function public.rpc_submit_offer(
    p_request_id uuid, p_inspection_fee numeric, p_notes text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_offer_id uuid;
    v_state varchar;
    v_debt numeric; v_limit numeric;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles
                    where user_id = v_uid and verification_status = 'verified') then
        raise exception 'PROFESSIONAL_NOT_VERIFIED' using errcode = '42501';
    end if;
    if p_inspection_fee is null or p_inspection_fee < 0 then
        raise exception 'INVALID_INSPECTION_FEE' using errcode = '22023';
    end if;

    select cash_commission_balance, cash_credit_limit into v_debt, v_limit
      from public.professional_profiles where user_id = v_uid;
    if coalesce(v_limit, 0) > 0 and coalesce(v_debt, 0) >= v_limit then
        raise exception 'CASH_COMMISSION_CAP_REACHED: owed % of %', coalesce(v_debt,0), v_limit
            using errcode = '22023';
    end if;

    select current_state into v_state from public.service_requests where id = p_request_id;
    if v_state is null then raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_state not in ('matching', 'offers_available') then
        raise exception 'REQUEST_NOT_OPEN_FOR_OFFERS (%)', v_state using errcode = '22023';
    end if;

    insert into public.offers (request_id, professional_id, inspection_fee_egp, notes, status)
    values (p_request_id, v_uid, p_inspection_fee, p_notes, 'pending')
    on conflict (request_id, professional_id) do update
        set inspection_fee_egp = excluded.inspection_fee_egp,
            notes = excluded.notes
    returning id into v_offer_id;

    perform public._audit(v_uid, 'offer_submitted', 'offers', v_offer_id,
                          jsonb_build_object('request_id', p_request_id, 'fee', p_inspection_fee));
    return jsonb_build_object('offer_id', v_offer_id, 'request_id', p_request_id);
end $$;

-- 3. staff settlement: the only way the balance comes down
create or replace function public.rpc_staff_commission_dues()
returns table (user_id uuid, display_name text, owed_egp numeric, limit_egp numeric, wallet_number text, wallet_provider text)
language sql security definer set search_path = public as $$
    select pp.user_id, pp.display_name::text, pp.cash_commission_balance, pp.cash_credit_limit,
           pp.wallet_number, pp.wallet_provider
      from public.professional_profiles pp
     where public.is_staff() and pp.cash_commission_balance > 0
     order by pp.cash_commission_balance desc;
$$;

create or replace function public.rpc_staff_settle_commission(p_pro uuid, p_amount numeric default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_bal numeric; v_amt numeric; v_grp uuid;
begin
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select cash_commission_balance into v_bal from public.professional_profiles where user_id = p_pro for update;
    if v_bal is null then raise exception 'PROFILE_NOT_FOUND' using errcode = 'P0002'; end if;
    v_amt := coalesce(p_amount, v_bal);
    if v_amt <= 0 or v_amt > v_bal then
        raise exception 'INVALID_SETTLEMENT_AMOUNT (%)', v_amt using errcode = '22023';
    end if;
    update public.professional_profiles set cash_commission_balance = cash_commission_balance - v_amt
     where user_id = p_pro;
    v_grp := extensions.uuid_generate_v4();
    insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                       direction, amount_egp, description)
    values (v_grp, null, 'cash_commission_settled', null, 'debit', v_amt, 'عمولة كاش محصلة من الصنايعي'),
           (v_grp, null, 'cash_commission_receivable', p_pro, 'credit', v_amt, 'تسوية عمولة كاش');
    perform public._audit(v_uid, 'commission_settled', 'professional_profiles', p_pro,
                          jsonb_build_object('amount', v_amt));
    return jsonb_build_object('settled_egp', v_amt, 'remaining_egp', v_bal - v_amt);
end $$;

grant execute on function public.rpc_staff_commission_dues() to authenticated;
grant execute on function public.rpc_staff_settle_commission(uuid, numeric) to authenticated;
revoke execute on function public.rpc_staff_settle_commission(uuid, numeric) from anon;

commit;

-- a settlement is not tied to a single booking, so the ledger must allow it
alter table public.ledger_entries alter column booking_id drop not null;
