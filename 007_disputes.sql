-- ============================================================================
-- SANAY3Y — Migration 007
-- Staff side: a dispute queue, and a resolution that records the decision and
-- the ledger intent. It does NOT move money: no PSP, no transfer, no reversal.
-- ============================================================================
begin;

-- 7.1 staff can read the operational tables (they had no policy at all)
drop policy if exists requests_staff_select on public.service_requests;
create policy requests_staff_select on public.service_requests
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

drop policy if exists bookings_staff_select on public.bookings;
create policy bookings_staff_select on public.bookings
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

drop policy if exists quotes_staff_select on public.quotes;
create policy quotes_staff_select on public.quotes
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

drop policy if exists payments_staff_select on public.payments;
create policy payments_staff_select on public.payments
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

drop policy if exists profiles_staff_select on public.profiles;
create policy profiles_staff_select on public.profiles
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- 7.2 the dispute case itself
create table if not exists public.disputes (
    id           uuid primary key default extensions.uuid_generate_v4(),
    booking_id   uuid not null references public.bookings(id),
    request_id   uuid not null references public.service_requests(id),
    opened_by    uuid not null references public.profiles(id),
    reason       text not null,
    status       varchar(20) not null default 'open' check (status in ('open','resolved_refund','resolved_closed')),
    outcome_note text,
    resolved_by  uuid references public.profiles(id),
    resolved_at  timestamptz,
    created_at   timestamptz not null default now()
);
alter table public.disputes enable row level security;

drop policy if exists disputes_parties_select on public.disputes;
create policy disputes_parties_select on public.disputes
  for select to authenticated using (
    exists (select 1 from public.bookings b
             where b.id = disputes.booking_id
               and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- 7.3 what a refund WOULD be. Intent only: nothing here moves money.
create table if not exists public.refund_intents (
    id          uuid primary key default extensions.uuid_generate_v4(),
    dispute_id  uuid not null references public.disputes(id),
    booking_id  uuid not null references public.bookings(id),
    amount_egp  numeric(12,2) not null check (amount_egp > 0),
    status      varchar(20) not null default 'pending_psp' check (status in ('pending_psp','executed','cancelled')),
    note        text,
    created_by  uuid not null references public.profiles(id),
    created_at  timestamptz not null default now()
);
alter table public.refund_intents enable row level security;

drop policy if exists refund_intents_staff_select on public.refund_intents;
create policy refund_intents_staff_select on public.refund_intents
  for select to authenticated using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'staff')
  );

-- 7.4 customer opens a case: confirmation pending -> dispute_open
create or replace function public.rpc_open_dispute(p_booking_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_req uuid; v_cust uuid; v_state varchar; v_id uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if coalesce(length(trim(p_reason)), 0) < 5 then
        raise exception 'DISPUTE_REASON_REQUIRED' using errcode = '22023';
    end if;
    select b.request_id, b.customer_id, r.current_state into v_req, v_cust, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_cust <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;

    insert into public.disputes (booking_id, request_id, opened_by, reason)
    values (p_booking_id, v_req, v_uid, p_reason) returning id into v_id;

    perform public._transition(v_req, 'dispute_open', v_uid, 'customer', p_reason);
    perform public._audit(v_uid, 'dispute_opened', 'disputes', v_id, jsonb_build_object('reason', p_reason));
    return jsonb_build_object('dispute_id', v_id, 'current_state', 'dispute_open');
end $$;

-- 7.5 staff resolves: record the decision, and for a refund record the intent
create or replace function public.rpc_resolve_dispute(p_dispute_id uuid, p_outcome text, p_note text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid(); v_role text; v_req uuid; v_booking uuid; v_amount numeric; v_intent uuid;
    v_target text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select role::text into v_role from public.profiles where id = v_uid;
    if v_role is distinct from 'staff' then
        raise exception 'STAFF_ONLY' using errcode = '42501';
    end if;
    if p_outcome not in ('refund','closed') then
        raise exception 'INVALID_OUTCOME' using errcode = '22023';
    end if;
    if coalesce(length(trim(p_note)), 0) < 5 then
        raise exception 'RESOLUTION_NOTE_REQUIRED' using errcode = '22023';
    end if;

    select request_id, booking_id into v_req, v_booking
      from public.disputes where id = p_dispute_id and status = 'open';
    if v_req is null then raise exception 'DISPUTE_NOT_OPEN' using errcode = '22023'; end if;

    if p_outcome = 'refund' then
        select coalesce(sum(amount_egp), 0) into v_amount
          from public.payments where booking_id = v_booking and status = 'paid';
        if v_amount <= 0 then
            raise exception 'NOTHING_TO_REFUND' using errcode = '22023';
        end if;
        insert into public.refund_intents (dispute_id, booking_id, amount_egp, note, created_by)
        values (p_dispute_id, v_booking, v_amount, p_note, v_uid)
        returning id into v_intent;
        update public.disputes set status = 'resolved_refund', outcome_note = p_note,
               resolved_by = v_uid, resolved_at = now() where id = p_dispute_id;
        v_target := 'refunded';
    else
        update public.disputes set status = 'resolved_closed', outcome_note = p_note,
               resolved_by = v_uid, resolved_at = now() where id = p_dispute_id;
        v_target := 'closed';
    end if;

    perform public._transition(v_req, v_target, v_uid, 'staff', p_note);
    perform public._audit(v_uid, 'dispute_resolved:' || p_outcome, 'disputes', p_dispute_id,
                          jsonb_build_object('note', p_note, 'refund_intent_id', v_intent, 'amount', v_amount));
    return jsonb_build_object('dispute_id', p_dispute_id, 'outcome', p_outcome,
                              'current_state', v_target, 'refund_intent_id', v_intent,
                              'refund_amount_egp', v_amount, 'money_moved', false);
end $$;

-- 7.6 one call that gives staff everything about a case
create or replace function public.rpc_staff_dispute_queue()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_role text; v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select role::text into v_role from public.profiles where id = v_uid;
    if v_role is distinct from 'staff' then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;

    select coalesce(jsonb_agg(c order by c->>'created_at' desc), '[]'::jsonb) into v_out from (
      select jsonb_build_object(
        'dispute_id', d.id, 'status', d.status, 'reason', d.reason,
        'outcome_note', d.outcome_note, 'created_at', d.created_at,
        'request_code', r.request_code, 'category', r.category, 'current_state', r.current_state,
        'district', r.district, 'governorate', r.governorate, 'problem', r.problem_description,
        'customer_name', cp.full_name, 'customer_phone', cp.phone,
        'professional_name', pp.display_name,
        'quote_total', q.grand_total_egp, 'quote_commission', q.commission_egp,
        'payments', coalesce((select jsonb_agg(jsonb_build_object('purpose', pay.purpose, 'amount', pay.amount_egp,
                                                    'method', pay.method, 'at', pay.created_at))
                                from public.payments pay where pay.booking_id = d.booking_id), '[]'::jsonb),
        'ledger', coalesce((select jsonb_agg(jsonb_build_object('account', l.account_type, 'direction', l.direction,
                                                  'amount', l.amount_egp))
                              from public.ledger_entries l where l.booking_id = d.booking_id), '[]'::jsonb),
        'refund', (select jsonb_build_object('amount', ri.amount_egp, 'status', ri.status)
                     from public.refund_intents ri where ri.dispute_id = d.id order by ri.created_at desc limit 1)
      ) as c
      from public.disputes d
      join public.bookings b on b.id = d.booking_id
      join public.service_requests r on r.id = d.request_id
      join public.profiles cp on cp.id = b.customer_id
      join public.professional_profiles pp on pp.user_id = b.professional_id
      left join lateral (select grand_total_egp, commission_egp from public.quotes
                          where booking_id = d.booking_id order by version_num desc limit 1) q on true
    ) s;
    return v_out;
end $$;

grant execute on function public.rpc_open_dispute(uuid, text),
                        public.rpc_resolve_dispute(uuid, text, text),
                        public.rpc_staff_dispute_queue()
  to authenticated;

commit;
