-- 045: the referral reward is a setting, not a constant.
--     Mohamed's decision (21 Dec): 50 EGP now, raised to 100 once we reach 10 technicians.
insert into public.platform_settings (key, value, updated_at)
values ('referral_reward_egp', '50', now())
on conflict (key) do nothing;

create or replace function public._referral_reward()
returns numeric language sql stable security definer set search_path = public as $$
    select coalesce((select value::numeric from public.platform_settings where key = 'referral_reward_egp'), 50);
$$;

CREATE OR REPLACE FUNCTION public._maybe_grant_referral_reward(p_referred uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
    v_referrer uuid; v_amount numeric := public._referral_reward(); v_bal numeric;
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
end $function$
