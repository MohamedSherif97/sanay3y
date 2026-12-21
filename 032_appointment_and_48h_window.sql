-- 032_appointment_and_48h_window.sql
-- Mohamed's decisions:
--   4) a request carries a visit day and a time slot, shown to the customer and the technician;
--   5) if the customer does not confirm completion within 48 hours, the request closes itself
--      and the admin gets an alert — the technician never waits forever for his money.
-- The 48-hour sweep runs inside the database (pg_cron), so it works with nobody opening the app.

alter table public.service_requests add column if not exists visit_date date;
alter table public.service_requests add column if not exists visit_slot varchar(30);

-- the system may now close a confirmed-but-silent job
insert into public.state_transitions (from_state, to_state, allowed_actors)
values ('customer_confirmation_pending','completed', array['customer','system'])
on conflict (from_state, to_state) do update set allowed_actors = excluded.allowed_actors;

create or replace function public.rpc_submit_request(
    p_category varchar, p_governorate varchar, p_district varchar, p_full_address text,
    p_urgency varchar, p_payment_method public.payment_method, p_description text,
    p_visit_date date default null, p_visit_slot varchar default null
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
    if p_visit_date is not null and p_visit_date < current_date then
        raise exception 'VISIT_DATE_IN_PAST' using errcode = '22023';
    end if;

    insert into public.service_requests
        (customer_id, category, governorate, district, full_address, urgency,
         payment_method, problem_description, current_state, visit_date, visit_slot)
    values
        (v_uid, p_category, p_governorate, p_district, p_full_address, coalesce(p_urgency, 'عادي'),
         coalesce(p_payment_method, 'card'), p_description, 'draft',
         p_visit_date, nullif(trim(coalesce(p_visit_slot, '')), ''))
    returning id, request_code into v_id, v_code;

    perform public._transition(v_id, 'submitted', v_uid, 'customer', 'customer submitted the request');
    perform public._system_chain(v_id, array['matching', 'offers_available']);
    perform public._auto_first_offer(v_id, p_governorate, p_district);

    return jsonb_build_object('request_id', v_id, 'request_code', v_code, 'current_state', 'offers_available');
end $$;

-- what the admin must see: things that happened without a human
create table if not exists public.staff_alerts (
    id uuid primary key default extensions.uuid_generate_v4(),
    kind varchar(40) not null,
    title text not null,
    body text,
    request_id uuid references public.service_requests(id) on delete set null,
    created_at timestamptz not null default now(),
    acked_at timestamptz
);
alter table public.staff_alerts enable row level security;
drop policy if exists staff_alerts_read on public.staff_alerts;
create policy staff_alerts_read on public.staff_alerts for select using (public.is_staff());

create or replace function public._auto_close_stale_confirmations()
returns int language plpgsql security definer set search_path = public, extensions as $$
declare
    v_count int := 0;
    r record;
begin
    for r in
        select sr.id,
               (select max(al.created_at) from public.audit_logs al
                 where al.target_id = sr.id
                   and al.action like 'state_transition:%->customer_confirmation_pending') as entered_at
          from public.service_requests sr
         where sr.current_state = 'customer_confirmation_pending'
    loop
        if r.entered_at is not null and r.entered_at < now() - interval '48 hours' then
            begin
                perform public._transition(r.id, 'completed', null, 'system',
                                           'auto-closed: customer did not confirm within 48 hours');
                insert into public.staff_alerts (kind, title, body, request_id)
                values ('auto_closed',
                        'طلب اتقفل تلقائيًا بعد ٤٨ ساعة',
                        'العميل مردش على تأكيد إتمام الشغل خلال ٤٨ ساعة، فالطلب اتقفل تلقائيًا. راجعه لو محتاج.',
                        r.id);
                v_count := v_count + 1;
            exception when others then
                null;
            end;
        end if;
    end loop;
    return v_count;
end $$;

create or replace function public.rpc_staff_alerts()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
    if auth.uid() is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', a.id, 'kind', a.kind, 'title', a.title, 'body', a.body,
             'request_code', (select sr.request_code from public.service_requests sr where sr.id = a.request_id),
             'created_at', a.created_at) order by a.created_at desc), '[]'::jsonb)
      into v_out from public.staff_alerts a where a.acked_at is null;
    return v_out;
end $$;

create or replace function public.rpc_staff_ack_alert(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    update public.staff_alerts set acked_at = now() where id = p_id;
    perform public._audit(v_uid, 'staff_alert_ack', 'staff_alerts', p_id, '{}'::jsonb);
    return jsonb_build_object('id', p_id, 'acked', true);
end $$;

grant execute on function public.rpc_staff_alerts() to authenticated;
grant execute on function public.rpc_staff_ack_alert(uuid) to authenticated;
revoke execute on function public.rpc_staff_alerts() from anon;
revoke execute on function public.rpc_staff_ack_alert(uuid) from anon;
revoke execute on function public._auto_close_stale_confirmations() from public, anon, authenticated;

-- run it every 15 minutes, inside the database
do $$
begin
    if exists (select 1 from pg_extension where extname = 'pg_cron') then
        perform cron.unschedule('sanay3y-auto-close-48h') where exists (select 1 from cron.job where jobname = 'sanay3y-auto-close-48h');
        perform cron.schedule('sanay3y-auto-close-48h', '*/15 * * * *', 'select public._auto_close_stale_confirmations();');
    end if;
end $$;

-- the technician sees the visit day and slot on his job card
create or replace function public.rpc_pro_my_jobs()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select coalesce(jsonb_agg(j order by j->>'created_at' desc), '[]'::jsonb) into v_out
      from (
        select jsonb_build_object(
                 'booking_id', b.id, 'request_id', r.id, 'request_code', r.request_code,
                 'category', r.category, 'governorate', r.governorate, 'district', r.district,
                 'full_address', case when b.pii_unlocked then r.full_address else null end,
                 'customer_name', case when b.pii_unlocked then p.full_name else null end,
                 'customer_phone', case when b.pii_unlocked then p.phone else null end,
                 'urgency', r.urgency, 'payment_method', r.payment_method,
                 'visit_date', r.visit_date, 'visit_slot', r.visit_slot,
                 'problem_description', r.problem_description, 'current_state', r.current_state,
                 'arrival_otp_required', (r.current_state = 'inspection_scheduled'),
                 'inspection_fee_egp', o.inspection_fee_egp,
                 'inspection_fee_paid', exists (select 1 from public.payments pay
                                                 where pay.booking_id = b.id and pay.purpose = 'inspection' and pay.status = 'paid'),
                 'quote_id', q.id, 'quote_total_egp', q.grand_total_egp,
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
