-- 047: the detailed address is no longer required to post a request.
-- A customer can write it after she accepts an offer; the technician still sees it
-- only after the booking unlocks the PII.
alter table public.service_requests alter column full_address drop not null;

create or replace function public.rpc_submit_request(p_category character varying, p_governorate character varying, p_district character varying, p_full_address text, p_urgency character varying, p_payment_method payment_method, p_description text)
returns jsonb language plpgsql security definer set search_path to 'public', 'extensions' as $function$
declare v_uid uuid := auth.uid(); v_id uuid; v_code varchar;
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
        (v_uid, p_category, p_governorate, p_district, nullif(trim(coalesce(p_full_address, '')), ''), coalesce(p_urgency, 'عادي'),
         coalesce(p_payment_method, 'cash'), p_description, 'draft')
    returning id, request_code into v_id, v_code;
    perform public._transition(v_id, 'submitted', v_uid, 'customer', 'customer submitted the request');
    perform public._system_chain(v_id, array['matching', 'offers_available']);
    perform public._auto_first_offer(v_id, p_governorate, p_district);
    return jsonb_build_object('request_id', v_id, 'request_code', v_code, 'current_state', 'offers_available');
end $function$;

create or replace function public.rpc_submit_request(p_category character varying, p_governorate character varying, p_district character varying, p_full_address text, p_urgency character varying, p_payment_method payment_method, p_description text, p_visit_date date default null, p_visit_slot character varying default null)
returns jsonb language plpgsql security definer set search_path to 'public', 'extensions' as $function$
declare v_uid uuid := auth.uid(); v_id uuid; v_code varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.profiles where id = v_uid and role = 'customer') then
        raise exception 'ONLY_CUSTOMERS_CAN_REQUEST' using errcode = '42501';
    end if;
    if coalesce(length(trim(p_description)), 0) < 10 then
        raise exception 'DESCRIPTION_TOO_SHORT' using errcode = '22023';
    end if;
    if p_visit_date is not null and p_visit_date < current_date then
        raise exception 'VISIT_DATE_IN_PAST' using errcode = '22023';
    end if;
    insert into public.service_requests
        (customer_id, category, governorate, district, full_address, urgency,
         payment_method, problem_description, current_state, visit_date, visit_slot)
    values
        (v_uid, p_category, p_governorate, p_district, nullif(trim(coalesce(p_full_address, '')), ''), coalesce(p_urgency, 'عادي'),
         coalesce(p_payment_method, 'cash'), p_description, 'draft',
         p_visit_date, nullif(trim(coalesce(p_visit_slot, '')), ''))
    returning id, request_code into v_id, v_code;
    perform public._transition(v_id, 'submitted', v_uid, 'customer', 'customer submitted the request');
    perform public._system_chain(v_id, array['matching', 'offers_available']);
    perform public._auto_first_offer(v_id, p_governorate, p_district);
    return jsonb_build_object('request_id', v_id, 'request_code', v_code, 'current_state', 'offers_available');
end $function$;

create or replace function public.rpc_set_request_address(p_request_id uuid, p_address text)
returns jsonb language plpgsql security definer set search_path = 'public', 'extensions' as $function$
declare v_uid uuid := auth.uid(); v_owner uuid; v_state varchar;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select customer_id, current_state into v_owner, v_state from public.service_requests where id = p_request_id;
    if v_owner is null then raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_owner <> v_uid then raise exception 'NOT_REQUEST_OWNER' using errcode = '42501'; end if;
    if v_state in ('cancelled', 'closed', 'refunded', 'completed') then
        raise exception 'REQUEST_CLOSED (%)', v_state using errcode = '22023';
    end if;
    if coalesce(length(trim(p_address)), 0) < 8 then
        raise exception 'ADDRESS_TOO_SHORT' using errcode = '22023';
    end if;
    update public.service_requests set full_address = trim(p_address) where id = p_request_id;
    perform public._audit(v_uid, 'request_address_set', 'service_requests', p_request_id,
                          jsonb_build_object('length', length(trim(p_address))));
    return jsonb_build_object('request_id', p_request_id, 'saved', true);
end $function$;

grant execute on function public.rpc_set_request_address(uuid, text) to authenticated;
revoke all on function public.rpc_set_request_address(uuid, text) from anon;
