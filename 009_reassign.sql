-- ============================================================================
-- SANAY3Y — Migration 009
-- Staff reassignment of a booked technician, allowed only before the
-- technician marks arrival. The inspection fee belongs to the booking until
-- then, so it moves with the booking; the old technician is owed nothing.
-- ============================================================================
begin;

create table if not exists public.booking_reassignments (
    id            uuid primary key default extensions.uuid_generate_v4(),
    booking_id    uuid not null references public.bookings(id),
    request_id    uuid not null references public.service_requests(id),
    from_professional uuid not null references public.profiles(id),
    to_professional   uuid not null references public.profiles(id),
    reason        text not null,
    fee_moved_egp numeric(12,2) not null default 0,
    reassigned_by uuid not null references public.profiles(id),
    created_at    timestamptz not null default now()
);
alter table public.booking_reassignments enable row level security;

drop policy if exists reassignments_read on public.booking_reassignments;
create policy reassignments_read on public.booking_reassignments
  for select to authenticated using (
    public.is_staff()
    or exists (select 1 from public.bookings b
                where b.id = booking_reassignments.booking_id
                  and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
  );

create or replace function public.rpc_staff_reassign(
    p_booking_id uuid, p_new_professional_id uuid, p_reason text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_req uuid; v_old uuid; v_state varchar; v_fee numeric; v_arrived timestamptz;
    v_offer uuid; v_otp varchar; v_paid numeric := 0; v_grp uuid; v_new_name text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    if coalesce(length(trim(p_reason)), 0) < 5 then
        raise exception 'REASON_REQUIRED' using errcode = '22023';
    end if;

    select b.request_id, b.professional_id, r.current_state, o.inspection_fee_egp, b.arrival_confirmed_at
      into v_req, v_old, v_state, v_fee, v_arrived
      from public.bookings b
      join public.service_requests r on r.id = b.request_id
      join public.offers o on o.id = b.offer_id
     where b.id = p_booking_id for update;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_arrived is not null or v_state not in ('professional_selected','booking_pending','inspection_scheduled') then
        raise exception 'REASSIGN_ONLY_BEFORE_ARRIVAL (state %, arrived %)', v_state, (v_arrived is not null)
          using errcode = '22023';
    end if;
    if p_new_professional_id = v_old then
        raise exception 'ALREADY_ASSIGNED_TO_THAT_TECHNICIAN' using errcode = '22023';
    end if;
    if not exists (select 1 from public.professional_profiles
                    where user_id = p_new_professional_id and verification_status = 'verified') then
        raise exception 'NEW_TECHNICIAN_NOT_VERIFIED' using errcode = '22023';
    end if;

    select display_name into v_new_name from public.professional_profiles where user_id = p_new_professional_id;

    -- an offer for the new technician, same visit fee, accepted on their behalf by staff
    select id into v_offer from public.offers
     where request_id = v_req and professional_id = p_new_professional_id;
    if v_offer is null then
        insert into public.offers (request_id, professional_id, inspection_fee_egp, notes, status)
        values (v_req, p_new_professional_id, coalesce(v_fee, 0), 'إعادة تعيين من الإدارة', 'accepted')
        returning id into v_offer;
    else
        update public.offers set status = 'accepted' where id = v_offer;
    end if;
    update public.offers set status = 'reassigned' where request_id = v_req and professional_id = v_old;

    v_otp := lpad((floor(random() * 1000000))::int::text, 6, '0');

    update public.bookings
       set professional_id = p_new_professional_id,
           offer_id = v_offer,
           arrival_otp = v_otp,
           arrival_confirmed_at = null,
           pii_unlocked = true
     where id = p_booking_id;

    -- the visit fee follows the booking: append-only compensating pair
    select coalesce(sum(amount_egp), 0) into v_paid
      from public.payments where booking_id = p_booking_id and purpose = 'inspection' and status = 'paid';
    if v_paid > 0 then
        v_grp := extensions.uuid_generate_v4();
        insert into public.ledger_entries (transaction_group_id, booking_id, account_type, owner_user_id,
                                           direction, amount_egp, description)
        values (v_grp, p_booking_id, 'provider_payable', v_old, 'debit', v_paid,
                'إلغاء استحقاق رسوم المعاينة بعد إعادة تعيين الصنايعي'),
               (v_grp, p_booking_id, 'provider_payable', p_new_professional_id, 'credit', v_paid,
                'رسوم المعاينة اتنقلت للصنايعي الجديد مع الحجز');
    end if;

    insert into public.booking_reassignments (booking_id, request_id, from_professional, to_professional,
                                              reason, fee_moved_egp, reassigned_by)
    values (p_booking_id, v_req, v_old, p_new_professional_id, p_reason, v_paid, v_uid);

    perform public._audit(v_uid, 'booking_reassigned', 'bookings', p_booking_id,
                          jsonb_build_object('from', v_old, 'to', p_new_professional_id,
                                             'reason', p_reason, 'fee_moved', v_paid));

    return jsonb_build_object('booking_id', p_booking_id, 'new_professional_id', p_new_professional_id,
                              'new_professional_name', v_new_name, 'arrival_otp', v_otp,
                              'fee_moved_egp', v_paid, 'current_state', v_state);
end $$;

-- what staff can reassign right now, with both names and the fee state
create or replace function public.rpc_staff_active_bookings()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_out jsonb;
begin
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]'::jsonb) into v_out from (
      select jsonb_build_object(
        'booking_id', b.id, 'request_code', r.request_code, 'category', r.category,
        'current_state', r.current_state, 'district', r.district, 'governorate', r.governorate,
        'customer_name', cp.full_name, 'customer_phone', cp.phone,
        'professional_id', b.professional_id, 'professional_name', pp.display_name,
        'arrived', (b.arrival_confirmed_at is not null),
        'reassignable', (b.arrival_confirmed_at is null
                         and r.current_state in ('professional_selected','booking_pending','inspection_scheduled')),
        'inspection_fee_egp', o.inspection_fee_egp,
        'inspection_fee_paid', exists (select 1 from public.payments pay
                                        where pay.booking_id = b.id and pay.purpose = 'inspection' and pay.status = 'paid'),
        'created_at', b.created_at) as x
        from public.bookings b
        join public.service_requests r on r.id = b.request_id
        join public.profiles cp on cp.id = b.customer_id
        join public.professional_profiles pp on pp.user_id = b.professional_id
        join public.offers o on o.id = b.offer_id
       where r.current_state not in ('completed','closed','cancelled','refunded')
    ) s;
    return v_out;
end $$;

grant execute on function public.rpc_staff_reassign(uuid, uuid, text),
                        public.rpc_staff_active_bookings()
  to authenticated;
commit;
