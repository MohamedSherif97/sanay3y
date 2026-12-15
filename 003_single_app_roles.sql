-- ============================================================================
-- SANAY3Y — Migration 003
-- Single-app support: self-service registration with a role, and the
-- technician's own jobs read model (technicians cannot read raw request rows).
-- ============================================================================
begin;

-- 3.1 registration: one signup, the role decides what the person sees
create or replace function public.rpc_register(
    p_full_name varchar, p_phone varchar, p_role public.user_role,
    p_governorate varchar default 'القاهرة', p_district varchar default 'مدينة نصر'
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if p_role = 'staff' then
        raise exception 'STAFF_ACCOUNTS_ARE_CREATED_INTERNALLY' using errcode = '42501';
    end if;
    if coalesce(length(trim(p_full_name)), 0) < 3 then
        raise exception 'NAME_REQUIRED' using errcode = '22023';
    end if;
    if p_phone !~ '^01[0125][0-9]{8}$' then
        raise exception 'INVALID_EGYPTIAN_MOBILE' using errcode = '22023';
    end if;

    insert into public.profiles (id, phone, full_name, role, governorate, district)
    values (v_uid, p_phone, p_full_name, p_role, p_governorate, p_district)
    on conflict (id) do update set full_name = excluded.full_name;

    if p_role = 'professional' then
        insert into public.professional_profiles (user_id, display_name, verification_status)
        values (v_uid, p_full_name, 'under_review')
        on conflict (user_id) do nothing;
    end if;

    perform public._audit(v_uid, 'registered', 'profiles', v_uid, jsonb_build_object('role', p_role));
    return jsonb_build_object('user_id', v_uid, 'role', p_role);
end $$;

-- 3.2 the technician's job list: only jobs where they are the assigned professional
create or replace function public.rpc_pro_my_jobs()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select coalesce(jsonb_agg(j order by j->>'created_at' desc), '[]'::jsonb) into v_out
      from (
        select jsonb_build_object(
                 'booking_id', b.id,
                 'request_id', r.id,
                 'request_code', r.request_code,
                 'category', r.category,
                 'governorate', r.governorate,
                 'district', r.district,
                 'full_address', case when b.pii_unlocked then r.full_address else null end,
                 'customer_name', case when b.pii_unlocked then p.full_name else null end,
                 'customer_phone', case when b.pii_unlocked then p.phone else null end,
                 'urgency', r.urgency,
                 'payment_method', r.payment_method,
                 'problem_description', r.problem_description,
                 'current_state', r.current_state,
                 'arrival_otp_required', (r.current_state = 'inspection_scheduled'),
                 'inspection_fee_egp', o.inspection_fee_egp,
                 'quote_id', q.id,
                 'quote_total_egp', q.grand_total_egp,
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

-- 3.3 the technician's earnings read model (their own payable only)
create or replace function public.rpc_pro_earnings()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_payable numeric; v_cash numeric; v_limit numeric; v_count int;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select coalesce(sum(amount_egp), 0) into v_payable
      from public.ledger_entries
     where owner_user_id = v_uid and account_type = 'provider_payable' and direction = 'credit';
    select cash_commission_balance, cash_credit_limit into v_cash, v_limit
      from public.professional_profiles where user_id = v_uid;
    select count(*) into v_count from public.bookings
     where professional_id = v_uid;
    return jsonb_build_object('payable_egp', coalesce(v_payable, 0),
                              'cash_commission_balance_egp', coalesce(v_cash, 0),
                              'cash_credit_limit_egp', coalesce(v_limit, 0),
                              'jobs_count', coalesce(v_count, 0));
end $$;

grant execute on function
  public.rpc_register(varchar, varchar, public.user_role, varchar, varchar),
  public.rpc_pro_my_jobs(),
  public.rpc_pro_earnings()
  to authenticated;

commit;
