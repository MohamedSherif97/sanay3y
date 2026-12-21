-- 031_cancel_policy_and_refunds.sql
-- Mohamed's decision, written into the app:
--   * cancelling is free before the technician arrives — the inspection fee goes back;
--   * once the technician has arrived, the fee is not refunded (the visit happened).
-- The money itself still cannot move (no gateway), so the refund is recorded as an intent the
-- admin executes and marks — the same honest pattern already used for disputes.

alter table public.refund_intents alter column dispute_id drop not null;
alter table public.refund_intents add column if not exists source varchar(20) not null default 'dispute';
alter table public.refund_intents add column if not exists request_id uuid references public.service_requests(id) on delete set null;
alter table public.refund_intents drop constraint if exists refund_intents_source_check;
alter table public.refund_intents add constraint refund_intents_source_check check (source in ('dispute','cancellation'));

create or replace function public.rpc_cancel_request(
    p_request_id uuid,
    p_reason text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid     uuid := auth.uid();
    v_owner   uuid;
    v_state   varchar;
    v_code    varchar;
    v_role    text;
    v_arrived integer;
    v_fee     numeric := 0;
    v_booking uuid;
    v_payment uuid;
    v_refund  uuid;
    v_reason  text;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;

    select customer_id, current_state, request_code into v_owner, v_state, v_code
      from public.service_requests where id = p_request_id;
    if v_owner is null then
        raise exception 'الطلب ده مش موجود.' using errcode = 'P0002';
    end if;

    v_role := case when v_owner = v_uid then 'customer' else 'staff' end;
    if v_owner <> v_uid and not public.is_staff() then
        raise exception 'الطلب ده مش بتاعك، مينفعش تلغيه.' using errcode = '42501';
    end if;

    if v_state in ('cancelled', 'refunded', 'closed', 'completed', 'dispute_open') then
        raise exception 'الطلب ده اتقفل خلاص (%), مينفعش يتلغي من هنا.', v_state using errcode = '22023';
    end if;

    if not exists (select 1 from public.state_transitions
                    where from_state = v_state and to_state = 'cancelled'
                      and v_role = any(allowed_actors)) then
        raise exception 'الإلغاء مش متاح في الحالة الحالية (%) — كلّم الإدارة.', v_state using errcode = '22023';
    end if;

    -- once the technician has physically arrived the visit has happened: the fee stays with him
    select count(*) into v_arrived
      from public.bookings b
     where b.request_id = p_request_id and b.arrival_confirmed_at is not null;
    if v_arrived > 0 then
        raise exception 'الصنايعي وصل الموقع بالفعل، فالإلغاء من هنا مش متاح ورسوم المعاينة مش بترجع. افتح نزاع والإدارة هتراجعه.'
          using errcode = '22023';
    end if;

    -- before arrival: a paid inspection fee is owed back to the customer
    select b.id, pay.id, pay.amount_egp
      into v_booking, v_payment, v_fee
      from public.bookings b
      join public.payments pay on pay.booking_id = b.id and pay.purpose = 'inspection' and pay.status = 'paid'
     where b.request_id = p_request_id
     order by pay.created_at desc
     limit 1;

    v_reason := coalesce(nullif(trim(coalesce(p_reason, '')), ''), 'بدون سبب');

    perform public._transition(p_request_id, 'cancelled', v_uid, v_role, v_reason);

    update public.service_requests set cancel_reason = v_reason where id = p_request_id;

    if v_booking is not null and coalesce(v_fee, 0) > 0 then
        insert into public.refund_intents (dispute_id, booking_id, request_id, amount_egp, status, note, created_by, source)
        values (null, v_booking, p_request_id, v_fee, 'pending_psp',
                'إلغاء قبل وصول الفني — رسوم المعاينة ترجع للعميل', v_uid, 'cancellation')
        returning id into v_refund;
        update public.payments set status = 'refund_pending' where id = v_payment;
    end if;

    perform public._audit(v_uid, 'request_cancelled', 'service_requests', p_request_id,
        jsonb_build_object('reason', p_reason, 'state_before', v_state, 'actor_role', v_role,
                           'refund_intent', v_refund, 'refund_egp', case when v_refund is null then 0 else v_fee end));

    return jsonb_build_object('request_id', p_request_id, 'request_code', v_code,
                              'current_state', 'cancelled', 'state_before', v_state,
                              'refund_egp', case when v_refund is null then 0 else v_fee end);
end $$;

-- what the admin sees: money owed back to customers
create or replace function public.rpc_staff_refund_queue()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
    if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', r.id, 'amount_egp', r.amount_egp, 'status', r.status, 'note', r.note,
             'source', r.source, 'created_at', r.created_at,
             'request_code', (select sr.request_code from public.service_requests sr where sr.id = r.request_id),
             'customer_name', (select p.full_name from public.bookings b join public.profiles p on p.id = b.customer_id where b.id = r.booking_id)
           ) order by r.created_at desc), '[]'::jsonb)
      into v_out
      from public.refund_intents r
     where r.status = 'pending_psp';
    return v_out;
end $$;

create or replace function public.rpc_staff_mark_refund(p_id uuid, p_status text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_row public.refund_intents;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    if p_status not in ('executed','cancelled') then raise exception 'INVALID_STATUS' using errcode = '22023'; end if;
    select * into v_row from public.refund_intents where id = p_id;
    if v_row.id is null then raise exception 'REFUND_NOT_FOUND' using errcode = 'P0002'; end if;
    update public.refund_intents set status = p_status where id = p_id;
    if p_status = 'executed' and v_row.booking_id is not null then
        update public.payments set status = 'refunded'
         where booking_id = v_row.booking_id and purpose = 'inspection' and status = 'refund_pending';
    end if;
    perform public._audit(v_uid, 'refund_marked', 'refund_intents', p_id,
                          jsonb_build_object('status', p_status, 'amount', v_row.amount_egp));
    return jsonb_build_object('id', p_id, 'status', p_status, 'amount_egp', v_row.amount_egp);
end $$;

grant execute on function public.rpc_staff_refund_queue() to authenticated;
grant execute on function public.rpc_staff_mark_refund(uuid, text) to authenticated;
revoke execute on function public.rpc_staff_refund_queue() from anon;
revoke execute on function public.rpc_staff_mark_refund(uuid, text) from anon;
