-- 036: commission = 10% of the job, capped at 100 EGP, both editable from admin.
--      A technician who owes money on cash commission goes on hold: no new requests
--      reach him (board + push) until the transfer is confirmed.
insert into public.platform_settings (key, value, updated_at)
values ('commission_rate', '0.1', now()), ('commission_cap_egp', '100', now())
on conflict (key) do update set value = excluded.value, updated_at = now();

create or replace function public._commission_rate()
returns numeric language sql stable security definer set search_path = public as $$
    select coalesce((select value::numeric from public.platform_settings where key = 'commission_rate'), 0.1);
$$;

create or replace function public._commission_cap()
returns numeric language sql stable security definer set search_path = public as $$
    select coalesce((select value::numeric from public.platform_settings where key = 'commission_cap_egp'), 100);
$$;

-- the one place the money math lives: rate on the job value, never above the cap
create or replace function public.sanay3y_quote_math(
    p_labor numeric, p_materials numeric, p_inspection_fee numeric, p_commission_rate numeric
) returns jsonb language sql stable as $$
    with t as (
        select greatest(0, round(p_labor + p_materials - coalesce(p_inspection_fee, 0), 2)) as total
    )
    select jsonb_build_object(
        'grand_total_egp',  total,
        'commission_egp',   least(round(total * coalesce(p_commission_rate, public._commission_rate()), 2), public._commission_cap()),
        'provider_net_egp', round(total - least(round(total * coalesce(p_commission_rate, public._commission_rate()), 2), public._commission_cap()), 2)
    ) from t;
$$;

alter table public.professional_profiles add column if not exists hold_active boolean not null default false;
alter table public.professional_profiles add column if not exists hold_since timestamptz;

-- he is on hold while he owes commission on cash he collected
create or replace function public._refresh_pro_hold(p_pro uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_bal numeric; v_hold boolean;
begin
    select cash_commission_balance into v_bal from public.professional_profiles where user_id = p_pro;
    if v_bal is null then return false; end if;
    v_hold := v_bal > 0;
    update public.professional_profiles
       set hold_active = v_hold,
           hold_since = case when v_hold then coalesce(hold_since, now()) else null end
     where user_id = p_pro;
    return v_hold;
end $$;

create or replace function public._refresh_all_holds()
returns void language sql security definer set search_path = public as $$
    update public.professional_profiles
       set hold_active = cash_commission_balance > 0,
           hold_since = case when cash_commission_balance > 0 then coalesce(hold_since, now()) else null end;
$$;

-- the board: no requests for a technician on hold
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
      and (
        exists (select 1 from public.bookings b2 where b2.request_id = r.id and b2.professional_id = auth.uid())
        or (me.governorate is not null and r.governorate = me.governorate)
      )
      and (me.specialty is null or r.category is null or r.category = me.specialty)
    order by (r.district = me.district) desc nulls last, r.created_at desc;
$function$;

-- the dues screen says why the requests stopped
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
    'commission_cap_egp', public._commission_cap(),
    'hold_active', coalesce(pp.hold_active, false),
    'hold_since', pp.hold_since,
    'wallet_number', pp.wallet_number,
    'wallet_provider', pp.wallet_provider,
    'pending_claims', coalesce((select count(*) from public.settlement_claims c
                                 where c.pro_id = v_uid and c.status = 'pending'), 0)
  ) into v_out
  from public.professional_profiles pp where pp.user_id = v_uid;
  return v_out;
end $$;

-- keeping the hold honest: after any settlement confirmation, and hourly as a safety net
create or replace function public._settlement_after_confirm()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public._refresh_pro_hold(new.pro_id);
  return new;
end $$;

drop trigger if exists trg_settlement_hold on public.settlement_claims;
create trigger trg_settlement_hold after update of status on public.settlement_claims
for each row when (new.status = 'confirmed') execute function public._settlement_after_confirm();

select public._refresh_all_holds();

grant execute on function public._commission_cap() to authenticated;
