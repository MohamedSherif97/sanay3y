-- 034_commission_dues_payment.sql
-- Mohamed's correction: Sanay3y has no subscription and no plans. The only income is commission on
-- completed work, the rate is set by the admin (currently 0 — the signup copy promises no commission
-- today), and the technician pays his dues by transferring to Mohamed's own numbers and tapping
-- «حوّلت»; the admin confirms and the balance goes down. No online gateway.

create table if not exists public.platform_settings (
    key text primary key,
    value text not null,
    updated_at timestamptz not null default now(),
    updated_by uuid
);
insert into public.platform_settings (key, value) values ('commission_rate', '0')
on conflict (key) do nothing;
alter table public.platform_settings enable row level security;
drop policy if exists platform_settings_read on public.platform_settings;
create policy platform_settings_read on public.platform_settings for select using (true);

create or replace function public._commission_rate()
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select value::numeric from public.platform_settings where key = 'commission_rate'), 0);
$$;

-- the rate is the admin's, not the caller's: the client value is ignored
create or replace function public.rpc_submit_quote(
    p_booking_id uuid, p_labor numeric, p_materials numeric, p_commission_rate numeric default 0.15
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    return public.svc_submit_quote(p_booking_id, p_labor, p_materials, public._commission_rate(), v_uid);
end $$;

-- the technician says he transferred
create table if not exists public.settlement_claims (
    id uuid primary key default extensions.uuid_generate_v4(),
    pro_id uuid not null references public.profiles(id) on delete cascade,
    amount_egp numeric(12,2) not null check (amount_egp > 0),
    method varchar(20) not null check (method in ('vodafone_cash','instapay','other')),
    reference text not null,
    status varchar(20) not null default 'pending' check (status in ('pending','confirmed','rejected')),
    created_at timestamptz not null default now(),
    confirmed_by uuid,
    confirmed_at timestamptz,
    note text
);
alter table public.settlement_claims enable row level security;
drop policy if exists settlement_claims_own on public.settlement_claims;
create policy settlement_claims_own on public.settlement_claims for select using (auth.uid() = pro_id or public.is_staff());

create or replace function public.rpc_pro_claim_settlement(p_amount numeric, p_method text, p_reference text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
    v_uid uuid := public._require_pro();
    v_ref text := trim(coalesce(p_reference, ''));
    v_owed numeric;
    v_id uuid;
begin
    if p_amount is null or p_amount <= 0 then raise exception 'INVALID_AMOUNT' using errcode = '22023'; end if;
    if length(v_ref) < 4 then raise exception 'REFERENCE_REQUIRED' using errcode = '22023'; end if;
    if coalesce(p_method, '') not in ('vodafone_cash','instapay','other') then
        raise exception 'INVALID_METHOD' using errcode = '22023';
    end if;
    select cash_commission_balance into v_owed from public.professional_profiles where user_id = v_uid;
    if coalesce(v_owed, 0) <= 0 then raise exception 'NOTHING_OWED' using errcode = '22023'; end if;
    if p_amount > v_owed then
        raise exception 'AMOUNT_ABOVE_DUES: owed %', v_owed using errcode = '22023';
    end if;

    insert into public.settlement_claims (pro_id, amount_egp, method, reference)
    values (v_uid, p_amount, p_method, v_ref) returning id into v_id;

    perform public._audit(v_uid, 'settlement_claimed', 'settlement_claims', v_id,
                          jsonb_build_object('amount', p_amount, 'method', p_method));
    return jsonb_build_object('claim_id', v_id, 'amount_egp', p_amount, 'status', 'pending');
end $$;

create or replace function public.rpc_staff_settlement_claims()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
    if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', c.id, 'pro_id', c.pro_id,
             'pro_name', (select p.full_name from public.profiles p where p.id = c.pro_id),
             'pro_phone', (select p.phone from public.profiles p where p.id = c.pro_id),
             'amount_egp', c.amount_egp, 'method', c.method, 'reference', c.reference,
             'owed_egp', (select pp.cash_commission_balance from public.professional_profiles pp where pp.user_id = c.pro_id),
             'created_at', c.created_at) order by c.created_at desc), '[]'::jsonb)
      into v_out from public.settlement_claims c where c.status = 'pending';
    return v_out;
end $$;

create or replace function public.rpc_staff_confirm_claim(p_claim_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_claim public.settlement_claims;
    v_bal numeric;
    v_amt numeric;
    v_grp uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select * into v_claim from public.settlement_claims where id = p_claim_id for update;
    if v_claim.id is null then raise exception 'CLAIM_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_claim.status <> 'pending' then raise exception 'CLAIM_ALREADY_HANDLED' using errcode = '22023'; end if;

    select cash_commission_balance into v_bal from public.professional_profiles where user_id = v_claim.pro_id for update;
    v_amt := least(coalesce(v_bal, 0), v_claim.amount_egp);
    if v_amt > 0 then
        update public.professional_profiles set cash_commission_balance = cash_commission_balance - v_amt
         where user_id = v_claim.pro_id;
        v_grp := extensions.uuid_generate_v4();
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, null, 'cash_commission_settled', null, 'debit', v_amt, 'عمولة كاش محصلة من الصنايعي'),
               (v_grp, null, 'cash_commission_receivable', v_claim.pro_id, 'credit', v_amt, 'تسوية عمولة كاش');
    end if;

    update public.settlement_claims
       set status = 'confirmed', confirmed_by = v_uid, confirmed_at = now()
     where id = p_claim_id;

    perform public._audit(v_uid, 'settlement_confirmed', 'settlement_claims', p_claim_id,
                          jsonb_build_object('amount', v_amt, 'reference', v_claim.reference));
    return jsonb_build_object('claim_id', p_claim_id, 'settled_egp', v_amt,
                              'remaining_egp', coalesce(v_bal, 0) - v_amt);
end $$;

create or replace function public.rpc_staff_reject_claim(p_claim_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_reason text := trim(coalesce(p_reason, ''));
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    if length(v_reason) < 3 then raise exception 'REASON_REQUIRED' using errcode = '22023'; end if;
    update public.settlement_claims set status = 'rejected', note = v_reason, confirmed_by = v_uid, confirmed_at = now()
     where id = p_claim_id and status = 'pending';
    perform public._audit(v_uid, 'settlement_rejected', 'settlement_claims', p_claim_id, jsonb_build_object('reason', v_reason));
    return jsonb_build_object('claim_id', p_claim_id, 'status', 'rejected');
end $$;

-- settings changes are not row-scoped, so an audit row may carry no target uuid
alter table public.audit_logs alter column target_id drop not null;

create or replace function public.rpc_staff_set_commission_rate(p_rate numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    if p_rate is null or p_rate < 0 or p_rate > 0.5 then
        raise exception 'INVALID_COMMISSION_RATE' using errcode = '22023';
    end if;
    insert into public.platform_settings (key, value, updated_at, updated_by)
    values ('commission_rate', p_rate::text, now(), v_uid)
    on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = v_uid;
    perform public._audit(v_uid, 'commission_rate_set', 'platform_settings', null,
                          jsonb_build_object('rate', p_rate));
    return jsonb_build_object('commission_rate', p_rate);
end $$;

-- the technician's own screen shows the current rate next to his dues
create or replace function public.rpc_pro_dues()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_out jsonb;
begin
  select jsonb_build_object(
    'payable_egp', coalesce((select sum(case when direction='credit' then amount_egp else -amount_egp end)
                             from public.ledger_entries where owner_user_id = v_uid and account_type = 'provider_payable'), 0),
    'commission_owed_egp', pp.cash_commission_balance,
    'commission_limit_egp', pp.cash_credit_limit,
    'commission_rate', public._commission_rate(),
    'wallet_number', pp.wallet_number,
    'wallet_provider', pp.wallet_provider,
    'pending_claims', coalesce((select count(*) from public.settlement_claims c
                                 where c.pro_id = v_uid and c.status = 'pending'), 0)
  ) into v_out from public.professional_profiles pp where pp.user_id = v_uid;
  return coalesce(v_out, '{}'::jsonb);
end $$;

grant execute on function public.rpc_pro_claim_settlement(numeric, text, text) to authenticated;
grant execute on function public.rpc_staff_settlement_claims() to authenticated;
grant execute on function public.rpc_staff_confirm_claim(uuid) to authenticated;
grant execute on function public.rpc_staff_reject_claim(uuid, text) to authenticated;
grant execute on function public.rpc_staff_set_commission_rate(numeric) to authenticated;
revoke execute on function public.rpc_pro_claim_settlement(numeric, text, text) from anon;
revoke execute on function public.rpc_staff_settlement_claims() from anon;
revoke execute on function public.rpc_staff_confirm_claim(uuid) from anon;
revoke execute on function public.rpc_staff_reject_claim(uuid, text) from anon;
revoke execute on function public.rpc_staff_set_commission_rate(numeric) from anon;
revoke execute on function public._commission_rate() from public, anon;
