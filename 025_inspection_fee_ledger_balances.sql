-- 025_inspection_fee_ledger_balances.sql
-- The cash inspection fee was written as a single debit: the technician holds the cash
-- and nothing balanced it, so every cash inspection left the ledger 100 EGP off.
-- Now the group balances with the technician's own earnings account:
--   debit  inspection_fee_cash   (owner = the technician) — the cash he collected
--   credit inspection_fee_earned (owner = the technician) — what he earned for the visit
-- The platform books no revenue on the fee and owes him nothing: the money is already his.
-- Nothing on the technician's screen changes.

create or replace function public.svc_pay_inspection_fee(
    p_booking_id uuid, p_method public.payment_method, p_idempotency_key varchar, p_actor uuid
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_req uuid; v_cust uuid; v_pro uuid; v_state varchar; v_fee numeric;
    v_pay uuid; v_grp uuid; v_existing uuid; v_limit numeric; v_debt numeric;
begin
    if coalesce(length(trim(p_idempotency_key)), 0) < 6 then
        raise exception 'IDEMPOTENCY_KEY_REQUIRED' using errcode = '22023';
    end if;

    select b.request_id, b.customer_id, b.professional_id, r.current_state, o.inspection_fee_egp
      into v_req, v_cust, v_pro, v_state, v_fee
      from public.bookings b
      join public.service_requests r on r.id = b.request_id
      join public.offers o on o.id = b.offer_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if p_actor is not null and v_cust <> p_actor then
        raise exception 'NOT_REQUEST_OWNER' using errcode = '42501';
    end if;
    if v_state not in ('inspection_scheduled','inspection_confirmed','inspection_completed',
                       'quotation_submitted','quotation_revision_requested','quotation_approved',
                       'payment_pending') then
        raise exception 'INSPECTION_FEE_NOT_ALLOWED_IN_STATE (%)', v_state using errcode = '22023';
    end if;
    if coalesce(v_fee, 0) <= 0 then
        raise exception 'NO_INSPECTION_FEE' using errcode = '22023';
    end if;

    select id into v_existing from public.payments where idempotency_key = p_idempotency_key;
    if v_existing is not null then
        return jsonb_build_object('payment_id', v_existing, 'idempotent_replay', true);
    end if;
    if exists (select 1 from public.payments where booking_id = p_booking_id and purpose = 'inspection' and status = 'paid') then
        raise exception 'INSPECTION_FEE_ALREADY_PAID' using errcode = '23505';
    end if;

    v_grp := extensions.uuid_generate_v4();
    v_pay := extensions.uuid_generate_v4();

    if p_method = 'cash' then
        -- he collected the fee in hand; the matching credit is his own earnings,
        -- so the transaction group balances and the platform books nothing on it
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'inspection_fee_cash', v_pro, 'debit', v_fee,
                'رسوم معاينة محصلة نقدًا بواسطة الصنايعي'),
               (v_grp, p_booking_id, 'inspection_fee_earned', v_pro, 'credit', v_fee,
                'إيراد الصنايعي من رسوم المعاينة (المبلغ في إيده — المنصة مش طرف)');
    else
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'customer_clearing', null, 'debit', v_fee,
                'رسوم معاينة مدفوعة إلكترونيًا (وضع تجريبي — لا بوابة دفع حقيقية)'),
               (v_grp, p_booking_id, 'provider_payable', v_pro, 'credit', v_fee,
                'رسوم معاينة مستحقة للصنايعي عن زيارة الموقع');
    end if;

    insert into public.payments (id, booking_id, method, amount_egp, status, idempotency_key, purpose)
    values (v_pay, p_booking_id, p_method, v_fee, 'paid', p_idempotency_key, 'inspection');

    perform public._audit(p_actor, 'inspection_fee_paid', 'payments', v_pay,
                          jsonb_build_object('booking_id', p_booking_id, 'amount', v_fee, 'method', p_method));
    return jsonb_build_object('payment_id', v_pay, 'amount_egp', v_fee, 'method', p_method,
                              'purpose', 'inspection', 'idempotent_replay', false);
end $$;

revoke all on function public.svc_pay_inspection_fee(uuid, public.payment_method, varchar, uuid)
  from public, anon, authenticated;

-- backfill the credit side for inspection fees already recorded
insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                   direction, amount_egp, description)
select g.transaction_group_id, g.booking_id, 'inspection_fee_earned', g.owner_user_id, 'credit', g.amount,
       'قيد تسوية: إيراد الصنايعي من رسوم المعاينة النقدية'
  from (select transaction_group_id, booking_id, owner_user_id, sum(amount_egp) as amount
          from public.ledger_entries
         where account_type = 'inspection_fee_cash'
         group by 1, 2, 3) g
 where not exists (select 1 from public.ledger_entries e
                    where e.transaction_group_id = g.transaction_group_id
                      and e.account_type = 'inspection_fee_earned');

commit;
