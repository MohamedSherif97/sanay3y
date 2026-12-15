-- ============================================================================
-- SANAY3Y — Migration 002
-- Completes the order state machine, wires payments into it, closes the RLS
-- holes, and moves all money math server-side.
-- Postgres is the single source of truth (see README_DEPLOY.md).
-- ============================================================================

begin;

-- ---------------------------------------------------------------------------
-- 1. STATE MACHINE AS DATA (25 states, every declared state reachable)
-- ---------------------------------------------------------------------------
create table if not exists public.state_transitions (
    from_state     varchar(50) not null,
    to_state       varchar(50) not null,
    allowed_actors text[]      not null,
    primary key (from_state, to_state)
);

delete from public.state_transitions;
insert into public.state_transitions (from_state, to_state, allowed_actors) values
  ('draft','submitted',                                   array['customer']),
  ('submitted','matching',                                array['system']),
  ('matching','offers_available',                         array['system']),
  ('offers_available','professional_selected',            array['customer']),
  ('professional_selected','booking_pending',             array['system']),
  ('booking_pending','inspection_scheduled',              array['system']),
  ('inspection_scheduled','inspection_confirmed',         array['professional']),
  ('inspection_confirmed','inspection_completed',         array['professional']),
  ('inspection_completed','quotation_submitted',          array['professional']),
  ('quotation_submitted','quotation_revision_requested',  array['customer']),
  ('quotation_revision_requested','quotation_submitted',  array['professional']),
  ('quotation_submitted','quotation_approved',            array['customer']),
  ('quotation_approved','payment_pending',                array['system']),
  ('payment_pending','payment_confirmed',                 array['system']),
  ('payment_confirmed','work_scheduled',                  array['system']),
  ('work_scheduled','work_started',                       array['professional']),
  ('work_started','work_in_progress',                     array['professional']),
  ('work_in_progress','additional_approval_pending',      array['professional']),
  ('additional_approval_pending','work_in_progress',      array['customer']),
  ('work_in_progress','work_completed_by_professional',   array['professional']),
  ('work_completed_by_professional','customer_confirmation_pending', array['system']),
  ('customer_confirmation_pending','completed',           array['customer']),
  ('customer_confirmation_pending','dispute_open',        array['customer']),
  ('completed','closed',                                  array['system','staff']),
  ('dispute_open','refunded',                             array['staff']),
  ('dispute_open','closed',                               array['staff']),
  -- cancellation spine (was missing entirely: no state could reach 'cancelled')
  ('draft','cancelled',                                   array['customer','staff']),
  ('submitted','cancelled',                               array['customer','staff']),
  ('matching','cancelled',                                array['customer','staff']),
  ('offers_available','cancelled',                        array['customer','staff']),
  ('professional_selected','cancelled',                   array['customer','staff']),
  ('booking_pending','cancelled',                         array['customer','staff']),
  ('inspection_scheduled','cancelled',                    array['customer','professional','staff']),
  ('inspection_confirmed','cancelled',                    array['customer','staff']),
  ('inspection_completed','cancelled',                    array['customer','staff']),
  ('quotation_submitted','cancelled',                     array['customer','staff']),
  ('payment_pending','cancelled',                         array['customer','staff']),
  ('work_scheduled','cancelled',                          array['customer','staff']),
  ('work_started','cancelled',                            array['staff']);

alter table public.state_transitions enable row level security;
drop policy if exists state_transitions_read on public.state_transitions;
create policy state_transitions_read on public.state_transitions
  for select to authenticated using (true);

-- ---------------------------------------------------------------------------
-- 2. AUDIT HELPER
-- ---------------------------------------------------------------------------
create or replace function public._audit(
    p_actor uuid, p_action text, p_table text, p_target uuid, p_details jsonb default '{}'::jsonb
) returns void language sql security definer set search_path = public, extensions as $$
    insert into public.audit_logs (actor_id, action, target_table, target_id, details)
    values (p_actor, p_action, p_table, p_target, coalesce(p_details, '{}'::jsonb));
$$;

-- ---------------------------------------------------------------------------
-- 3. INTERNAL TRANSITION ENGINE
--    * 'system' moves are only reachable from other SECURITY DEFINER functions
--    * every move is validated against state_transitions
-- ---------------------------------------------------------------------------
create or replace function public._transition(
    p_request_id uuid, p_target_state varchar, p_actor uuid, p_actor_role text, p_reason text default null
) returns varchar language plpgsql security definer set search_path = public, extensions as $$
declare
    v_cur     varchar;
    v_actors  text[];
begin
    select current_state into v_cur
      from public.service_requests where id = p_request_id for update;
    if v_cur is null then
        raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
    end if;

    select allowed_actors into v_actors
      from public.state_transitions
     where from_state = v_cur and to_state = p_target_state;
    if v_actors is null then
        raise exception 'ILLEGAL_TRANSITION: % -> %', v_cur, p_target_state using errcode = '22023';
    end if;
    if not (p_actor_role = any (v_actors)) then
        raise exception 'ACTOR_ROLE % NOT PERMITTED for % -> %', p_actor_role, v_cur, p_target_state
          using errcode = '42501';
    end if;

    -- participant checks for human actors
    if p_actor_role = 'customer' and not exists (
        select 1 from public.service_requests r where r.id = p_request_id and r.customer_id = p_actor
    ) then
        raise exception 'NOT_REQUEST_OWNER' using errcode = '42501';
    end if;
    if p_actor_role = 'professional' and not exists (
        select 1 from public.bookings b where b.request_id = p_request_id and b.professional_id = p_actor
    ) then
        raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501';
    end if;

    update public.service_requests set current_state = p_target_state where id = p_request_id;

    -- side effects
    if p_target_state = 'inspection_scheduled' then
        update public.bookings set pii_unlocked = true where request_id = p_request_id;
    end if;

    perform public._audit(p_actor, 'state_transition:' || v_cur || '->' || p_target_state,
                          'service_requests', p_request_id,
                          jsonb_build_object('from', v_cur, 'to', p_target_state,
                                             'actor_role', p_actor_role, 'reason', p_reason));
    return p_target_state;
end $$;

revoke all on function public._transition(uuid, varchar, uuid, text, text) from public, anon, authenticated;

-- internal: run a chain of system moves
create or replace function public._system_chain(p_request_id uuid, p_targets text[])
returns varchar language plpgsql security definer set search_path = public, extensions as $$
declare t text; last varchar;
begin
    foreach t in array p_targets loop
        last := public._transition(p_request_id, t, null, 'system', 'auto');
    end loop;
    return last;
end $$;

revoke all on function public._system_chain(uuid, text[]) from public, anon, authenticated;

-- public wrapper used by the app: the actor is taken from the JWT, never a parameter
create or replace function public.rpc_transition_request(
    p_request_id uuid, p_target_state varchar, p_reason text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid  uuid := auth.uid();
    v_role text;
    v_prev varchar;
    v_new  varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select role::text into v_role from public.profiles where id = v_uid;
    if v_role is null then raise exception 'PROFILE_MISSING' using errcode = '42501'; end if;

    select current_state into v_prev from public.service_requests where id = p_request_id;
    v_new := public._transition(p_request_id, p_target_state, v_uid, v_role, p_reason);
    return jsonb_build_object('request_id', p_request_id, 'previous_state', v_prev,
                              'current_state', v_new, 'actor_role', v_role);
end $$;

-- ---------------------------------------------------------------------------
-- 4. BUSINESS RPCs — the only write path the app uses
-- ---------------------------------------------------------------------------

-- 4.1 customer creates a request; system drives it to the offer board
create or replace function public.rpc_submit_request(
    p_category varchar, p_governorate varchar, p_district varchar, p_full_address text,
    p_urgency varchar, p_payment_method public.payment_method, p_description text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_id  uuid;
    v_code varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.profiles where id = v_uid and role = 'customer') then
        raise exception 'ONLY_CUSTOMERS_CAN_REQUEST' using errcode = '42501';
    end if;
    if coalesce(length(trim(p_description)), 0) < 10 then
        raise exception 'DESCRIPTION_TOO_SHORT' using errcode = '22023';
    end if;

    insert into public.service_requests
        (customer_id, category, governorate, district, full_address, urgency,
         payment_method, problem_description, current_state)
    values
        (v_uid, p_category, p_governorate, p_district, p_full_address, coalesce(p_urgency, 'عادي'),
         coalesce(p_payment_method, 'card'), p_description, 'draft')
    returning id, request_code into v_id, v_code;

    perform public._transition(v_id, 'submitted', v_uid, 'customer', 'customer submitted the request');
    perform public._system_chain(v_id, array['matching', 'offers_available']);

    return jsonb_build_object('request_id', v_id, 'request_code', v_code, 'current_state', 'offers_available');
end $$;

-- 4.2 professional bids on an open request
create or replace function public.rpc_submit_offer(
    p_request_id uuid, p_inspection_fee numeric, p_notes text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_offer_id uuid;
    v_state varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles
                    where user_id = v_uid and verification_status = 'verified') then
        raise exception 'PROFESSIONAL_NOT_VERIFIED' using errcode = '42501';
    end if;
    if p_inspection_fee is null or p_inspection_fee < 0 then
        raise exception 'INVALID_INSPECTION_FEE' using errcode = '22023';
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

-- 4.3 customer accepts one offer -> booking with arrival OTP, address unmasked
create or replace function public.rpc_accept_offer(p_offer_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_req uuid; v_pro uuid; v_state varchar; v_booking uuid; v_otp varchar; v_cust uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;

    select o.request_id, o.professional_id, r.current_state, r.customer_id
      into v_req, v_pro, v_state, v_cust
      from public.offers o join public.service_requests r on r.id = o.request_id
     where o.id = p_offer_id;
    if v_req is null then raise exception 'OFFER_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;
    if v_state <> 'offers_available' then
        raise exception 'REQUEST_NOT_IN_OFFER_STATE (%)', v_state using errcode = '22023';
    end if;

    update public.offers set status = 'accepted' where id = p_offer_id;
    update public.offers set status = 'rejected'
     where request_id = v_req and id <> p_offer_id and status = 'pending';

    v_otp := lpad((floor(random() * 1000000))::int::text, 6, '0');

    insert into public.bookings (request_id, offer_id, customer_id, professional_id, arrival_otp, pii_unlocked)
    values (v_req, p_offer_id, v_uid, v_pro, v_otp, false)
    returning id into v_booking;

    perform public._transition(v_req, 'professional_selected', v_uid, 'customer', 'offer accepted');
    perform public._system_chain(v_req, array['booking_pending', 'inspection_scheduled']);

    perform public._audit(v_uid, 'offer_accepted', 'bookings', v_booking,
                          jsonb_build_object('offer_id', p_offer_id, 'request_id', v_req));
    return jsonb_build_object('booking_id', v_booking, 'request_id', v_req,
                              'arrival_otp', v_otp, 'current_state', 'inspection_scheduled');
end $$;

-- 4.4 professional confirms arrival with the OTP shown to the customer
create or replace function public.rpc_confirm_arrival(p_booking_id uuid, p_otp varchar)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid(); v_req uuid; v_pro uuid; v_db_otp varchar; v_state varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select b.request_id, b.professional_id, b.arrival_otp, r.current_state
      into v_req, v_pro, v_db_otp, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
    if v_state <> 'inspection_scheduled' then
        raise exception 'BOOKING_NOT_AWAITING_ARRIVAL (%)', v_state using errcode = '22023';
    end if;
    if p_otp is null or p_otp <> v_db_otp then
        raise exception 'ARRIVAL_OTP_INVALID' using errcode = '22023';
    end if;

    update public.bookings set arrival_confirmed_at = now() where id = p_booking_id;
    perform public._transition(v_req, 'inspection_confirmed', v_uid, 'professional', 'otp verified');
    return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'inspection_confirmed');
end $$;

-- 4.5 professional closes the inspection and submits the priced quote
create or replace function public.rpc_submit_quote(
    p_booking_id uuid, p_labor numeric, p_materials numeric, p_commission_rate numeric default 0.15
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_req uuid; v_pro uuid; v_state varchar; v_fee numeric; v_ver smallint;
    v_grand numeric; v_comm numeric; v_net numeric; v_quote uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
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
    if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
    if v_state not in ('inspection_confirmed', 'inspection_completed', 'quotation_revision_requested') then
        raise exception 'QUOTE_NOT_ALLOWED_IN_STATE (%)', v_state using errcode = '22023';
    end if;

    -- inspection fee already paid by the customer is deducted from the execution price
    v_grand := greatest(0, round(p_labor + p_materials - coalesce(v_fee, 0), 2));
    v_comm  := round(v_grand * p_commission_rate, 2);
    v_net   := round(v_grand - v_comm, 2);

    select coalesce(max(version_num), 0) + 1 into v_ver from public.quotes where booking_id = p_booking_id;

    insert into public.quotes (booking_id, version_num, labor_egp, materials_egp, inspection_deduction_egp,
                               commission_rate, commission_egp, grand_total_egp, status)
    values (p_booking_id, v_ver, p_labor, p_materials, coalesce(v_fee, 0),
            p_commission_rate, v_comm, v_grand, 'submitted')
    returning id into v_quote;

    if v_state = 'inspection_confirmed' then
        perform public._transition(v_req, 'inspection_completed', v_uid, 'professional', 'inspection report filed');
    end if;
    perform public._transition(v_req, 'quotation_submitted', v_uid, 'professional', 'quote v' || v_ver);

    return jsonb_build_object('quote_id', v_quote, 'version_num', v_ver, 'grand_total_egp', v_grand,
                              'commission_egp', v_comm, 'provider_net_egp', v_net,
                              'current_state', 'quotation_submitted');
end $$;

-- 4.6 customer asks for a revision
create or replace function public.rpc_request_quote_revision(p_quote_id uuid, p_notes text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_state varchar; v_cust uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if coalesce(length(trim(p_notes)), 0) < 3 then
        raise exception 'REVISION_NOTES_REQUIRED' using errcode = '22023';
    end if;
    select b.request_id, r.current_state, r.customer_id into v_req, v_state, v_cust
      from public.quotes q join public.bookings b on b.id = q.booking_id
      join public.service_requests r on r.id = b.request_id
     where q.id = p_quote_id;
    if v_req is null then raise exception 'QUOTE_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;

    update public.quotes set status = 'revision_requested' where id = p_quote_id;
    perform public._transition(v_req, 'quotation_revision_requested', v_uid, 'customer', p_notes);
    return jsonb_build_object('quote_id', p_quote_id, 'current_state', 'quotation_revision_requested');
end $$;

-- 4.7 customer approves the quote -> payment_pending
create or replace function public.rpc_approve_quote(p_quote_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_cust uuid; v_total numeric;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select b.request_id, r.customer_id, q.grand_total_egp into v_req, v_cust, v_total
      from public.quotes q join public.bookings b on b.id = q.booking_id
      join public.service_requests r on r.id = b.request_id
     where q.id = p_quote_id;
    if v_req is null then raise exception 'QUOTE_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;

    update public.quotes set status = 'approved', approved_at = now() where id = p_quote_id;
    perform public._transition(v_req, 'quotation_approved', v_uid, 'customer', 'quote approved');
    perform public._system_chain(v_req, array['payment_pending']);
    return jsonb_build_object('quote_id', p_quote_id, 'current_state', 'payment_pending',
                              'amount_due_egp', v_total);
end $$;

-- 4.8 payment: amounts come from the approved quote, never from the client.
--     Writes the double-entry ledger, then moves payment_pending -> payment_confirmed -> work_scheduled
create or replace function public.rpc_record_payment(
    p_booking_id uuid, p_method public.payment_method, p_idempotency_key varchar
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_req uuid; v_cust uuid; v_pro uuid; v_state varchar;
    v_amount numeric; v_comm numeric; v_net numeric; v_pay uuid; v_grp uuid; v_existing uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if coalesce(length(trim(p_idempotency_key)), 0) < 6 then
        raise exception 'IDEMPOTENCY_KEY_REQUIRED' using errcode = '22023';
    end if;

    select b.request_id, b.customer_id, b.professional_id, r.current_state
      into v_req, v_cust, v_pro, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;

    select id into v_existing from public.payments where idempotency_key = p_idempotency_key;
    if v_existing is not null then
        return jsonb_build_object('payment_id', v_existing, 'idempotent_replay', true,
                                  'current_state', v_state);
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

    perform public._transition(v_req, 'payment_confirmed', null, 'system', 'payment ' || v_pay);
    perform public._system_chain(v_req, array['work_scheduled']);

    return jsonb_build_object('payment_id', v_pay, 'idempotent_replay', false,
                              'amount_egp', v_amount, 'commission_egp', v_comm,
                              'provider_net_egp', v_net, 'method', p_method,
                              'current_state', 'work_scheduled');
end $$;

-- 4.9 execution spine
create or replace function public.rpc_start_work(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_pro uuid;
begin
    select request_id, professional_id into v_req, v_pro from public.bookings where id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
    perform public._transition(v_req, 'work_started', v_uid, 'professional', 'on site');
    perform public._transition(v_req, 'work_in_progress', v_uid, 'professional', 'work started');
    return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'work_in_progress');
end $$;

create or replace function public.rpc_finish_work(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_pro uuid;
begin
    select request_id, professional_id into v_req, v_pro from public.bookings where id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
    perform public._transition(v_req, 'work_completed_by_professional', v_uid, 'professional', 'work finished');
    perform public._system_chain(v_req, array['customer_confirmation_pending']);
    return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'customer_confirmation_pending');
end $$;

create or replace function public.rpc_confirm_completion(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_cust uuid;
begin
    select request_id, customer_id into v_req, v_cust from public.bookings where id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;
    perform public._transition(v_req, 'completed', v_uid, 'customer', 'customer confirmed completion');
    return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'completed');
end $$;

-- 4.10 legacy function kept for compatibility, but no longer callable by clients:
--     it accepted the amount and commission from the caller.
revoke all on function public.record_payment_and_ledger_rpc(uuid, uuid, public.payment_method, numeric, numeric, varchar, varchar)
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 5. RLS — close the tables that had none, keep money tables write-closed
-- ---------------------------------------------------------------------------

-- offers: customer sees bids on own requests, professional sees own bids
drop policy if exists offers_customer_select on public.offers;
create policy offers_customer_select on public.offers
  for select to authenticated using (
    exists (select 1 from public.service_requests r where r.id = offers.request_id and r.customer_id = auth.uid())
  );

drop policy if exists offers_pro_select on public.offers;
create policy offers_pro_select on public.offers
  for select to authenticated using (professional_id = auth.uid());

-- payments: readable by the two parties of the booking; writes only via rpc_record_payment
drop policy if exists payments_parties_select on public.payments;
create policy payments_parties_select on public.payments
  for select to authenticated using (
    exists (select 1 from public.bookings b
             where b.id = payments.booking_id
               and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
  );

-- fraud_signals: staff only, never the subject of the signal
drop policy if exists fraud_staff_select on public.fraud_signals;
create policy fraud_staff_select on public.fraud_signals
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- audit_logs: staff read only
drop policy if exists audit_staff_select on public.audit_logs;
create policy audit_staff_select on public.audit_logs
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- professional_profiles: marketplace directory (display name / rating only, no PII columns exist here)
drop policy if exists pro_directory_select on public.professional_profiles;
create policy pro_directory_select on public.professional_profiles
  for select to authenticated using (true);

drop policy if exists pro_self_update on public.professional_profiles;
create policy pro_self_update on public.professional_profiles
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- profiles: own row, plus the counterparty of a booking (name/phone only after a booking exists)
drop policy if exists profiles_counterparty_select on public.profiles;
create policy profiles_counterparty_select on public.profiles
  for select to authenticated using (
    exists (select 1 from public.bookings b
             where (b.customer_id = auth.uid() and b.professional_id = profiles.id)
                or (b.professional_id = auth.uid() and b.customer_id = profiles.id))
  );

-- ledger: finance staff read all; owner already covered by ledger_owner_select
drop policy if exists ledger_staff_select on public.ledger_entries;
create policy ledger_staff_select on public.ledger_entries
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- ---------------------------------------------------------------------------
-- 6. GRANTS — state and money columns are not writable by clients
-- ---------------------------------------------------------------------------
grant usage on schema public to anon, authenticated;
grant select on all tables in schema public to authenticated;

revoke insert, update, delete on public.service_requests from anon, authenticated;
grant update (problem_description, urgency, payment_method) on public.service_requests to authenticated;

revoke insert, update, delete on public.bookings, public.quotes, public.payments,
       public.ledger_entries, public.fraud_signals, public.audit_logs, public.offers
  from anon, authenticated;

revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (full_name, governorate, district) on public.profiles to authenticated;

grant execute on function
  public.rpc_transition_request(uuid, varchar, text),
  public.rpc_submit_request(varchar, varchar, varchar, text, varchar, public.payment_method, text),
  public.rpc_submit_offer(uuid, numeric, text),
  public.rpc_accept_offer(uuid),
  public.rpc_confirm_arrival(uuid, varchar),
  public.rpc_submit_quote(uuid, numeric, numeric, numeric),
  public.rpc_request_quote_revision(uuid, text),
  public.rpc_approve_quote(uuid),
  public.rpc_record_payment(uuid, public.payment_method, varchar),
  public.rpc_start_work(uuid),
  public.rpc_finish_work(uuid),
  public.rpc_confirm_completion(uuid),
  public.get_masked_requests_for_pro()
  to authenticated;

commit;
