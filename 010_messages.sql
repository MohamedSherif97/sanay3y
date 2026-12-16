-- ============================================================================
-- SANAY3Y — Migration 010
-- Per-booking message thread, readable only by the two parties of that booking
-- and by staff. Anti-bypass runs on what gets sent.
-- ============================================================================
begin;

create table if not exists public.messages (
    id          uuid primary key default extensions.uuid_generate_v4(),
    booking_id  uuid not null references public.bookings(id) on delete cascade,
    sender_id   uuid not null references public.profiles(id),
    sender_role varchar(20) not null check (sender_role in ('customer','professional','staff')),
    body        text not null check (length(trim(body)) > 0),
    flagged     boolean not null default false,
    flag_reason varchar(60),
    created_at  timestamptz not null default now()
);
create index if not exists idx_messages_booking on public.messages (booking_id, created_at);
alter table public.messages enable row level security;

-- read: the two parties of that booking, plus staff. Nobody else, ever.
drop policy if exists messages_read on public.messages;
create policy messages_read on public.messages
  for select to authenticated using (
    public.is_staff()
    or exists (select 1 from public.bookings b
                where b.id = messages.booking_id
                  and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
  );

-- no insert/update/delete policy: writes only through rpc_send_message
revoke insert, update, delete on public.messages from anon, authenticated;

create or replace function public.sanay3y_phone_in(p_text text)
returns boolean language plpgsql immutable as $$
declare v_digits text;
begin
    v_digits := regexp_replace(coalesce(p_text, ''), '[^0-9]', '', 'g');
    -- any run of 8+ digits that looks like an Egyptian mobile, with or without the country code
    if v_digits ~ '(20|0020)?01[0125][0-9]{8}' then return true; end if;
    if v_digits ~ '1[0125][0-9]{8}' then return true; end if;
    return false;
end $$;

create or replace function public.rpc_send_message(p_booking_id uuid, p_body text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_role text; v_cust uuid; v_pro uuid; v_sender_role varchar;
    v_flagged boolean := false; v_reason varchar := null; v_id uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if coalesce(length(trim(p_body)), 0) = 0 then
        raise exception 'EMPTY_MESSAGE' using errcode = '22023';
    end if;
    if length(p_body) > 2000 then
        raise exception 'MESSAGE_TOO_LONG' using errcode = '22023';
    end if;

    select b.customer_id, b.professional_id into v_cust, v_pro
      from public.bookings b where b.id = p_booking_id;
    if v_cust is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;

    select role::text into v_role from public.profiles where id = v_uid;
    if v_uid = v_cust then v_sender_role := 'customer';
    elsif v_uid = v_pro then v_sender_role := 'professional';
    elsif v_role = 'staff' then v_sender_role := 'staff';
    else raise exception 'NOT_A_PARTY_TO_THE_JOB' using errcode = '42501';
    end if;

    -- anti-bypass: only for the two parties, and only while the address is still hidden
    if v_sender_role <> 'staff' and public.sanay3y_phone_in(p_body) then
        v_flagged := true;
        v_reason := 'pii_in_chat';
    end if;

    insert into public.messages (booking_id, sender_id, sender_role, body, flagged, flag_reason)
    values (p_booking_id, v_uid, v_sender_role, trim(p_body), v_flagged, v_reason)
    returning id into v_id;

    if v_flagged then
        perform public._audit(v_uid, 'message_flagged', 'messages', v_id, jsonb_build_object('reason', v_reason));
    end if;

    return jsonb_build_object('message_id', v_id, 'flagged', v_flagged,
        'warning', case when v_flagged then 'تنبيه: لحماية حقك وضمان الخدمة، يرجى إتمام الحجز داخل المنصة قبل تبادل أرقام الهاتف.' else null end);
end $$;

create or replace function public.rpc_thread(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_cust uuid; v_pro uuid; v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select customer_id, professional_id into v_cust, v_pro from public.bookings where id = p_booking_id;
    if v_cust is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if not (v_uid in (v_cust, v_pro) or public.is_staff()) then
        raise exception 'NOT_A_PARTY_TO_THE_JOB' using errcode = '42501';
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'role', m.sender_role, 'body', m.body,
                                                 'flagged', m.flagged, 'at', m.created_at)
                              order by m.created_at), '[]'::jsonb) into v_out
      from public.messages m where m.booking_id = p_booking_id;
    return v_out;
end $$;

grant execute on function public.rpc_send_message(uuid, text), public.rpc_thread(uuid) to authenticated;
commit;
