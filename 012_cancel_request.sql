-- ============================================================================
-- SANAY3Y — Migration 012
-- The customer can cancel a request, but only while nothing has been spent on
-- it. After a payment (inspection fee or execution) or after the technician
-- has actually arrived, cancelling from the app would strand money or a visit
-- that already happened, so it is refused with a message pointing to a dispute.
-- ============================================================================
begin;

alter table public.service_requests add column if not exists cancel_reason text;

create or replace function public.rpc_cancel_request(
    p_request_id uuid,
    p_reason text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid    uuid := auth.uid();
    v_owner  uuid;
    v_state  varchar;
    v_code   varchar;
    v_role   text;
    v_paid   integer;
    v_arrived integer;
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

    select count(*) into v_paid
      from public.payments p join public.bookings b on b.id = p.booking_id
     where b.request_id = p_request_id and p.status = 'paid';
    -- payments carry status 'paid' in this schema; the ledger is the other
    -- authoritative record of money having moved on this request
    if v_paid > 0 then
        raise exception 'مينفعش تلغي الطلب بعد ما اتدفع فيه. افتح نزاع من نفس الطلب والإدارة هتراجعه.'
          using errcode = '22023';
    end if;

    select count(*) into v_arrived
      from public.bookings b
     where b.request_id = p_request_id and b.arrival_confirmed_at is not null;
    if v_arrived > 0 then
        raise exception 'الصنايعي وصل الموقع بالفعل، فالإلغاء من هنا مش متاح. افتح نزاع والإدارة هتراجعه.'
          using errcode = '22023';
    end if;

    perform public._transition(p_request_id, 'cancelled', v_uid, v_role,
                               coalesce(nullif(trim(coalesce(p_reason, '')), ''), 'بدون سبب'));

    update public.service_requests
       set cancel_reason = coalesce(nullif(trim(coalesce(p_reason, '')), ''), 'بدون سبب')
     where id = p_request_id;

    perform public._audit(v_uid, 'request_cancelled', 'service_requests', p_request_id,
                          jsonb_build_object('reason', p_reason, 'state_before', v_state, 'actor_role', v_role));

    return jsonb_build_object('request_id', p_request_id, 'request_code', v_code,
                              'current_state', 'cancelled', 'state_before', v_state);
end $$;

grant execute on function public.rpc_cancel_request(uuid, text) to authenticated;

commit;
