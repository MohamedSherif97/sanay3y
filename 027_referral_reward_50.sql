-- 027_referral_reward_50.sql
-- Mohamed's decision: bringing another technician pays 50 EGP.
-- Shape of the reward (kept deliberately narrow so it cannot be farmed):
--   * only a technician who is already on the platform can earn it (he needs an invite code);
--   * the referred technician must be verified AND must have finished at least one job
--     (request state completed/closed) — signing up pays nothing;
--   * one reward per referred technician, ever (unique on referred_id);
--   * the 50 lands first against whatever cash commission the referrer still owes,
--     and the remainder becomes money the platform owes him (provider_payable),
--     paid through the normal staff settlement.
-- The ledger group balances: debit platform_referral_expense = credits to the referrer.

create table if not exists public.referral_rewards (
  id uuid primary key default extensions.uuid_generate_v4(),
  referrer_id uuid not null references public.profiles(id) on delete cascade,
  referred_id uuid not null references public.profiles(id) on delete cascade,
  amount_egp numeric not null default 50 check (amount_egp > 0),
  status text not null default 'granted' check (status in ('granted','void')),
  applied_to_commission_egp numeric not null default 0,
  paid_as_dues_egp numeric not null default 0,
  ledger_group_id uuid,
  granted_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (referred_id)
);

create index if not exists referral_rewards_referrer_idx on public.referral_rewards (referrer_id);

alter table public.referral_rewards enable row level security;

drop policy if exists referral_rewards_own on public.referral_rewards;
create policy referral_rewards_own on public.referral_rewards
  for select using (auth.uid() = referrer_id or public.is_staff());

create or replace function public._maybe_grant_referral_reward(p_referred uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_referrer uuid; v_amount numeric := 50; v_bal numeric;
    v_apply numeric; v_rest numeric; v_grp uuid; v_id uuid;
begin
    if p_referred is null then return jsonb_build_object('granted', false); end if;

    select referred_by into v_referrer from public.professional_profiles where user_id = p_referred;
    if v_referrer is null or v_referrer = p_referred then
        return jsonb_build_object('granted', false, 'reason', 'NO_REFERRER');
    end if;

    if not exists (select 1 from public.professional_profiles
                    where user_id = p_referred and verification_status = 'verified') then
        return jsonb_build_object('granted', false, 'reason', 'REFERRED_NOT_VERIFIED');
    end if;

    if not exists (select 1 from public.bookings b
                     join public.service_requests r on r.id = b.request_id
                    where b.professional_id = p_referred
                      and r.current_state in ('completed','closed')) then
        return jsonb_build_object('granted', false, 'reason', 'NO_COMPLETED_JOB');
    end if;

    if exists (select 1 from public.referral_rewards where referred_id = p_referred) then
        return jsonb_build_object('granted', false, 'reason', 'ALREADY_GRANTED');
    end if;

    select cash_commission_balance into v_bal
      from public.professional_profiles where user_id = v_referrer for update;
    if v_bal is null then
        return jsonb_build_object('granted', false, 'reason', 'REFERRER_NOT_A_PRO');
    end if;

    v_apply := least(greatest(coalesce(v_bal, 0), 0), v_amount);
    v_rest  := v_amount - v_apply;
    v_grp   := extensions.uuid_generate_v4();

    insert into public.referral_rewards (referrer_id, referred_id, amount_egp, status,
                                         applied_to_commission_egp, paid_as_dues_egp, ledger_group_id)
    values (v_referrer, p_referred, v_amount, 'granted', v_apply, v_rest, v_grp)
    returning id into v_id;

    insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                       direction, amount_egp, description)
    values (v_grp, null, 'platform_referral_expense', null, 'debit', v_amount,
            'مكافأة دعوة فني جديد');

    if v_apply > 0 then
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, null, 'cash_commission_receivable', v_referrer, 'credit', v_apply,
                'مكافأة دعوة اتخصمت من عمولة الكاش');
        update public.professional_profiles
           set cash_commission_balance = cash_commission_balance - v_apply
         where user_id = v_referrer;
    end if;

    if v_rest > 0 then
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, null, 'provider_payable', v_referrer, 'credit', v_rest,
                'مكافأة دعوة مستحقة للصرف');
    end if;

    perform public._audit(v_referrer, 'referral_reward_granted', 'referral_rewards', v_id,
        jsonb_build_object('referred', p_referred, 'amount', v_amount,
                           'applied_to_commission', v_apply, 'as_dues', v_rest));

    return jsonb_build_object('granted', true, 'reward_id', v_id, 'amount_egp', v_amount,
                              'applied_to_commission_egp', v_apply, 'paid_as_dues_egp', v_rest);
end $$;

-- the reward is triggered the moment the referred technician's first job is confirmed complete
create or replace function public.rpc_confirm_completion(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_cust uuid; v_pro uuid;
begin
    select request_id, customer_id, professional_id into v_req, v_cust, v_pro
      from public.bookings where id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;
    perform public._transition(v_req, 'completed', v_uid, 'customer', 'customer confirmed completion');
    begin
        perform public._maybe_grant_referral_reward(v_pro);
    exception when others then
        -- a reward must never block a customer from closing his job
        null;
    end;
    return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'completed');
end $$;

-- the technician's invite card now shows what he has earned
create or replace function public.rpc_my_invite()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
    v_uid uuid := auth.uid(); v_code text; v_cnt int; v_ver int;
    v_earned numeric; v_rewards int; v_waiting int; v_reward numeric := 50;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles where user_id = v_uid) then
        raise exception 'NOT_A_PROFESSIONAL' using errcode = '22023';
    end if;
    v_code := public._ensure_invite_code(v_uid);
    select count(*) into v_cnt from public.professional_profiles where referred_by = v_uid;
    select count(*) into v_ver from public.professional_profiles
     where referred_by = v_uid and verification_status = 'verified';
    select coalesce(sum(amount_egp), 0), count(*) into v_earned, v_rewards
      from public.referral_rewards where referrer_id = v_uid and status = 'granted';
    select count(*) into v_waiting from public.professional_profiles pp
     where pp.referred_by = v_uid and pp.verification_status = 'verified'
       and not exists (select 1 from public.referral_rewards r where r.referred_id = pp.user_id);
    return jsonb_build_object('code', v_code, 'invited', v_cnt, 'invited_verified', v_ver,
                              'reward_egp', v_reward, 'earned_egp', v_earned,
                              'rewards_count', v_rewards, 'waiting_count', v_waiting);
end $$;

grant execute on function public.rpc_my_invite() to authenticated;
revoke execute on function public.rpc_my_invite() from anon;
revoke execute on function public._maybe_grant_referral_reward(uuid) from public, anon, authenticated;
