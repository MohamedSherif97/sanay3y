-- 033_visit_monitor.sql
-- Mohamed's request (Dec 21 2026): an admin/monitoring page in the app that shows, at a glance,
-- whether anybody opened the app today, how many did, how many technicians signed up, how many
-- requests came in, and when the last visit was — plus a log of every visit: who (guest /
-- technician / customer / staff), when, and from which device and browser.
--
-- Privacy: nothing sensitive is stored. No IP address, no raw user-agent string, no email, no
-- phone. Only a random visitor id the device keeps in its own localStorage, the role, and the
-- parsed device / os / browser labels the page sends.
--
-- Access: rows are readable by staff only (RLS + is_staff()). Rows are written only through
-- rpc_log_visit(), which sets the role itself from profiles — the client cannot claim a role.

create table if not exists public.app_visits (
    id          bigserial primary key,
    at          timestamptz not null default now(),
    visitor_id  uuid        not null,
    user_id     uuid        references auth.users(id) on delete set null,
    role        text        not null default 'guest'
                check (role in ('guest','customer','professional','staff')),
    device      text,
    os          text,
    browser     text,
    screen      text
);

create index if not exists app_visits_at_idx      on public.app_visits (at desc);
create index if not exists app_visits_visitor_idx on public.app_visits (visitor_id, at desc);

alter table public.app_visits enable row level security;

drop policy if exists app_visits_staff_select on public.app_visits;
create policy app_visits_staff_select on public.app_visits
    for select to authenticated using (public.is_staff());

-- ---------- write one visit ----------
create or replace function public.rpc_log_visit(
    p_visitor uuid,
    p_device  text default null,
    p_os      text default null,
    p_browser text default null,
    p_screen  text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid  uuid := auth.uid();
    v_role text := 'guest';
    v_last timestamptz;
    v_last_role text;
begin
    if p_visitor is null then
        raise exception 'VISITOR_REQUIRED' using errcode = '22023';
    end if;

    if v_uid is not null then
        select role into v_role from public.profiles where id = v_uid;
        if v_role is null or v_role not in ('customer','professional','staff') then
            v_role := 'guest';
        end if;
    end if;

    -- one row per visitor per 10 minutes: a refresh is not a new visit, but a real
    -- return later in the day is. A change of role always gets its own row, so a guest
    -- who signs in is recorded as the customer / technician / staff he actually is.
    select at, role into v_last, v_last_role
      from public.app_visits where visitor_id = p_visitor
     order by at desc limit 1;
    if v_last is not null and v_last > now() - interval '10 minutes' and v_last_role = v_role then
        return jsonb_build_object('logged', false, 'role', v_role);
    end if;

    insert into public.app_visits (visitor_id, user_id, role, device, os, browser, screen)
    values (p_visitor, v_uid, v_role,
            left(nullif(trim(coalesce(p_device,  '')), ''), 20),
            left(nullif(trim(coalesce(p_os,      '')), ''), 20),
            left(nullif(trim(coalesce(p_browser, '')), ''), 20),
            left(nullif(trim(coalesce(p_screen,  '')), ''), 24));

    return jsonb_build_object('logged', true, 'role', v_role);
end $$;

grant execute on function public.rpc_log_visit(uuid, text, text, text, text) to anon, authenticated;

-- ---------- read the whole picture (staff only) ----------
create or replace function public.rpc_staff_monitor(p_days integer default 7)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
    v_today timestamptz := (date_trunc('day', now() at time zone 'Africa/Cairo')) at time zone 'Africa/Cairo';
    v_days  integer := greatest(1, least(coalesce(p_days, 7), 30));
begin
    if not public.is_staff() then
        raise exception 'STAFF_ONLY' using errcode = '42501';
    end if;

    return jsonb_build_object(
        'generated_at', now(),
        'today_start',  v_today,
        'today', (
            select jsonb_build_object(
                'visitors',  count(distinct visitor_id),
                'visits',    count(*),
                'guests',    count(distinct visitor_id) filter (where role = 'guest'),
                'customers', count(distinct visitor_id) filter (where role = 'customer'),
                'pros',      count(distinct visitor_id) filter (where role = 'professional'),
                'staff',     count(distinct visitor_id) filter (where role = 'staff')
            ) from public.app_visits where at >= v_today
        ),
        'totals', jsonb_build_object(
            'visitors',        (select count(distinct visitor_id) from public.app_visits),
            'visits',          (select count(*) from public.app_visits),
            'last_visit_at',   (select max(at) from public.app_visits),
            'last_visit_role', (select role from public.app_visits order by at desc limit 1)
        ),
        'accounts', jsonb_build_object(
            'pros',             (select count(*) from public.profiles where role = 'professional'),
            'customers',        (select count(*) from public.profiles where role = 'customer'),
            'pros_today',       (select count(*) from public.profiles where role = 'professional' and created_at >= v_today),
            'customers_today',  (select count(*) from public.profiles where role = 'customer' and created_at >= v_today)
        ),
        'requests', jsonb_build_object(
            'total', (select count(*) from public.service_requests),
            'today', (select count(*) from public.service_requests where created_at >= v_today)
        ),
        'days', (
            select coalesce(jsonb_agg(jsonb_build_object('day', d, 'visitors', v, 'visits', c) order by d desc), '[]'::jsonb)
            from (
                select gs::date as d,
                       (select count(distinct visitor_id) from public.app_visits a
                         where (a.at at time zone 'Africa/Cairo')::date = gs::date) as v,
                       (select count(*) from public.app_visits a
                         where (a.at at time zone 'Africa/Cairo')::date = gs::date) as c
                from generate_series((now() at time zone 'Africa/Cairo')::date - (v_days - 1),
                                     (now() at time zone 'Africa/Cairo')::date, interval '1 day') gs
            ) s
        ),
        'recent', (
            select coalesce(jsonb_agg(to_jsonb(r) order by r.at desc), '[]'::jsonb)
            from (
                select at, role, device, os, browser, screen, (user_id is not null) as signed_in
                from public.app_visits
                order by at desc
                limit 60
            ) r
        )
    );
end $$;

grant execute on function public.rpc_staff_monitor(integer) to authenticated;

notify pgrst, 'reload schema';
