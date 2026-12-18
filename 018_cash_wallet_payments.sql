-- 018_cash_wallet_payments.sql
-- Cash / wallet settlement without a payment gateway:
--   * the technician confirms he received the money (two-sided record)
--   * wallet transfers carry a reference number, never reused
--   * a receipt for the customer and a dues card for the technician
-- Additive only.

alter table public.payments add column if not exists pro_confirmed_at timestamptz;
alter table public.payments add column if not exists pro_confirmed_by uuid;
alter table public.professional_profiles add column if not exists wallet_number text;
alter table public.professional_profiles add column if not exists wallet_provider text;

create unique index if not exists payments_psp_ref_uniq on public.payments(psp_ref) where psp_ref is not null;

create or replace function public.rpc_pro_confirm_payment(p_payment_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_pay public.payments; v_pro uuid;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
  select * into v_pay from public.payments where id = p_payment_id;
  if v_pay.id is null then raise exception 'PAYMENT_NOT_FOUND' using errcode='P0002'; end if;
  select professional_id into v_pro from public.bookings where id = v_pay.booking_id;
  if v_pro is distinct from v_uid then raise exception 'NOT_YOUR_BOOKING' using errcode='42501'; end if;
  if v_pay.method::text not in ('cash','ewallet') then
    raise exception 'NOT_A_CASH_PAYMENT' using errcode='22023';
  end if;
  if v_pay.pro_confirmed_at is not null then
    raise exception 'PAYMENT_ALREADY_CONFIRMED' using errcode='22023';
  end if;

  update public.payments
     set pro_confirmed_at = now(), pro_confirmed_by = v_uid
   where id = p_payment_id and pro_confirmed_at is null
  returning * into v_pay;
  if v_pay.pro_confirmed_at is null then
    raise exception 'PAYMENT_ALREADY_CONFIRMED' using errcode='22023';
  end if;

  perform public._audit(v_uid, 'payment_confirmed_by_pro', 'payments', p_payment_id,
    jsonb_build_object('amount_egp', v_pay.amount_egp, 'method', v_pay.method));
  return jsonb_build_object('payment_id', v_pay.id, 'amount_egp', v_pay.amount_egp,
                            'method', v_pay.method, 'pro_confirmed_at', v_pay.pro_confirmed_at);
end $$;

create or replace function public.rpc_set_payment_reference(p_payment_id uuid, p_ref text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_pay public.payments; v_cust uuid; v_ref text := trim(coalesce(p_ref,''));
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
  if length(v_ref) < 4 then raise exception 'REFERENCE_REQUIRED' using errcode='22023'; end if;
  select * into v_pay from public.payments where id = p_payment_id;
  if v_pay.id is null then raise exception 'PAYMENT_NOT_FOUND' using errcode='P0002'; end if;
  select customer_id into v_cust from public.bookings where id = v_pay.booking_id;
  if v_cust is distinct from v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode='42501'; end if;
  if v_pay.method::text <> 'ewallet' then raise exception 'NOT_A_WALLET_PAYMENT' using errcode='22023'; end if;

  begin
    update public.payments set psp_ref = v_ref where id = p_payment_id;
  exception when unique_violation then
    raise exception 'PAYMENT_REFERENCE_USED' using errcode='23505';
  end;

  perform public._audit(v_uid, 'payment_reference_set', 'payments', p_payment_id, jsonb_build_object('psp_ref', v_ref));
  return jsonb_build_object('payment_id', p_payment_id, 'psp_ref', v_ref);
end $$;

create or replace function public.rpc_update_pro_wallet(p_number text, p_provider text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_num text := trim(coalesce(p_number,'')); v_prov text := coalesce(p_provider,'vodafone_cash');
begin
  if v_num !~ '^01[0-9]{9}$' then raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode='22023'; end if;
  if v_prov not in ('vodafone_cash','instapay','other') then raise exception 'INVALID_WALLET_PROVIDER' using errcode='22023'; end if;
  update public.professional_profiles set wallet_number = v_num, wallet_provider = v_prov where user_id = v_uid;
  perform public._audit(v_uid, 'pro_wallet_saved', 'professional_profiles', v_uid, jsonb_build_object('provider', v_prov));
  return jsonb_build_object('wallet_number', v_num, 'wallet_provider', v_prov);
end $$;

create or replace function public.rpc_booking_payments(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_cust uuid; v_pro uuid; v_out jsonb;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
  select customer_id, professional_id into v_cust, v_pro from public.bookings where id = p_booking_id;
  if v_cust is null then raise exception 'BOOKING_NOT_FOUND' using errcode='P0002'; end if;
  if v_uid not in (v_cust, v_pro) and not public.is_staff() then raise exception 'NOT_YOUR_BOOKING' using errcode='42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 'purpose', p.purpose, 'method', p.method, 'amount_egp', p.amount_egp,
           'status', p.status, 'psp_ref', p.psp_ref, 'created_at', p.created_at,
           'pro_confirmed_at', p.pro_confirmed_at,
           'confirmed_by_pro', p.pro_confirmed_at is not null
         ) order by p.created_at), '[]'::jsonb)
    into v_out from public.payments p where p.booking_id = p_booking_id;
  return jsonb_build_object('booking_id', p_booking_id, 'payments', v_out,
                            'viewer', case when v_uid = v_pro then 'professional' else 'customer' end);
end $$;

create or replace function public.rpc_pro_dues()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_out jsonb;
begin
  select jsonb_build_object(
    'payable_egp', coalesce((select sum(case when direction='credit' then amount_egp else -amount_egp end)
                             from public.ledger_entries where owner_user_id = v_uid and account_type = 'provider_payable'), 0),
    'commission_owed_egp', pp.cash_commission_balance,
    'commission_limit_egp', pp.cash_credit_limit,
    'wallet_number', pp.wallet_number,
    'wallet_provider', pp.wallet_provider
  ) into v_out from public.professional_profiles pp where pp.user_id = v_uid;
  return coalesce(v_out, '{}'::jsonb);
end $$;

revoke execute on function public.rpc_pro_confirm_payment(uuid) from anon;
revoke execute on function public.rpc_set_payment_reference(uuid,text) from anon;
revoke execute on function public.rpc_update_pro_wallet(text,text) from anon;
revoke execute on function public.rpc_booking_payments(uuid) from anon;
revoke execute on function public.rpc_pro_dues() from anon;
