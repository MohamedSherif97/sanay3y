-- ============================================================================
-- SANAY3Y — Migration 006
-- The inspection fee as its own captured payment, so the technician is paid
-- for the visit even if the customer walks away (no-show protection).
-- ============================================================================
begin;

-- 6.1 a payment now says what it is for
alter table public.payments
  add column if not exists purpose varchar(20) not null default 'execution'
  check (purpose in ('inspection', 'execution'));

create index if not exists idx_payments_booking_purpose on public.payments (booking_id, purpose);

-- 6.2 record the inspection fee: the amount comes from the accepted offer,
--     the fee is owed to the technician who made the trip, in full.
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
        -- the technician takes the fee in hand; the platform books no revenue on it
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'inspection_fee_cash', v_pro, 'debit', v_fee,
                'رسوم معاينة محصلة نقدًا بواسطة الصنايعي');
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

create or replace function public.rpc_pay_inspection_fee(
    p_booking_id uuid, p_method public.payment_method, p_idempotency_key varchar
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    return public.svc_pay_inspection_fee(p_booking_id, p_method, p_idempotency_key, v_uid);
end $$;

grant execute on function public.rpc_pay_inspection_fee(uuid, public.payment_method, varchar) to authenticated;

-- 6.3 the technician's job view shows whether the visit fee is secured
create or replace function public.rpc_pro_my_jobs()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select coalesce(jsonb_agg(j order by j->>'created_at' desc), '[]'::jsonb) into v_out
      from (
        select jsonb_build_object(
                 'booking_id', b.id, 'request_id', r.id, 'request_code', r.request_code,
                 'category', r.category, 'governorate', r.governorate, 'district', r.district,
                 'full_address', case when b.pii_unlocked then r.full_address else null end,
                 'customer_name', case when b.pii_unlocked then p.full_name else null end,
                 'customer_phone', case when b.pii_unlocked then p.phone else null end,
                 'urgency', r.urgency, 'payment_method', r.payment_method,
                 'problem_description', r.problem_description, 'current_state', r.current_state,
                 'arrival_otp_required', (r.current_state = 'inspection_scheduled'),
                 'inspection_fee_egp', o.inspection_fee_egp,
                 'inspection_fee_paid', exists (select 1 from public.payments pay
                                                 where pay.booking_id = b.id and pay.purpose = 'inspection' and pay.status = 'paid'),
                 'quote_id', q.id, 'quote_total_egp', q.grand_total_egp,
                 'quote_commission_egp', q.commission_egp,
                 'quote_net_egp', round(q.grand_total_egp - q.commission_egp, 2),
                 'quote_version', q.version_num,
                 'created_at', b.created_at
               ) as j
          from public.bookings b
          join public.service_requests r on r.id = b.request_id
          join public.profiles p on p.id = b.customer_id
          join public.offers o on o.id = b.offer_id
          left join lateral (
             select id, grand_total_egp, commission_egp, version_num
               from public.quotes where booking_id = b.id
              order by version_num desc limit 1
          ) q on true
         where b.professional_id = v_uid
      ) s;
    return v_out;
end $$;

commit;
