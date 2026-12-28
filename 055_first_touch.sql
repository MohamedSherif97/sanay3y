-- 055_visit_source_first_touch.sql
-- Mohamed (Dec 28 2026, 04:02 EET): «اعمل و ارفع لايف علي طول» — بعد إصلاح عرض المصدر في
-- index.html. التغيير هنا في دالة واحدة بس: rpc_staff_monitor.
-- السبب: التجميع القديم كان بيحسب كل تحميل صفحة زيارة لوحده، فإعادة تحميل التطبيق بعد الدخول
-- كانت بتتسجل «internal» وتغرق المصدر الحقيقي. دلوقتي كل زائر بيتحسب على أول مصدر ليه في المدة.
-- مفيش أي تغيير في الأعمدة ولا في rpc_log_visit، ومفيش مسح لأي بيانات.
-- الرجوع: شغّل تعريف rpc_staff_monitor من 054_visit_source.sql زي ما هو.

create or replace function public.rpc_staff_monitor(p_days integer default 7)
returns jsonb
language plpgsql
stable security definer
set search_path to 'public', 'extensions'
as $function$
declare
    v_today timestamptz := (date_trunc('day', now() at time zone 'Africa/Cairo')) at time zone 'Africa/Cairo';
    v_days  integer := greatest(1, least(coalesce(p_days, 7), 30));
    v_from  timestamptz := v_today - ((v_days - 1) * interval '1 day');
    v_test_visitors uuid[];
begin
    if not public.is_staff() then
        raise exception 'STAFF_ONLY' using errcode = '42501';
    end if;

    select coalesce(array_agg(distinct a.visitor_id), '{}'::uuid[]) into v_test_visitors
      from public.app_visits a
      join public.profiles p on p.id = a.user_id
     where p.is_test;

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
                'staff',     count(distinct visitor_id) filter (where role = 'staff'),
                'test_visitors', count(distinct visitor_id) filter (where visitor_id = any(v_test_visitors)),
                'test_visits',   count(*) filter (where visitor_id = any(v_test_visitors))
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
            'customers_today',  (select count(*) from public.profiles where role = 'customer' and created_at >= v_today),
            'test_pros',        (select count(*) from public.profiles where role = 'professional' and is_test),
            'test_customers',   (select count(*) from public.profiles where role = 'customer' and is_test)
        ),
        'requests', jsonb_build_object(
            'total', (select count(*) from public.service_requests),
            'today', (select count(*) from public.service_requests where created_at >= v_today),
            'test_total', (select count(*) from public.service_requests r
                             join public.profiles p on p.id = r.customer_id
                            where p.is_test)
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
        -- جايين من فين: أول مصدر لكل زائر في المدة (first touch)، وكل دخول بعده بيتحسب
        -- على نفس المصدر. كده إعادة تحميل الصفحة مش بتتحسب زيارة جديدة من غير مصدر.
        'sources', (
            with first_touch as (
                select distinct on (a.visitor_id) a.visitor_id,
                       coalesce(nullif(lower(a.utm_source), ''), nullif(lower(a.referrer_host), ''),
                                coalesce(a.entry, 'direct')) as src
                  from public.app_visits a
                 where a.at >= v_from
                 order by a.visitor_id, a.at asc
            )
            select coalesce(jsonb_agg(jsonb_build_object('src', s.src, 'visitors', s.visitors, 'visits', s.visits)
                                      order by s.visitors desc, s.visits desc), '[]'::jsonb)
            from (
                select f.src,
                       count(distinct a.visitor_id) as visitors,
                       count(*) as visits
                  from first_touch f
                  join public.app_visits a on a.visitor_id = f.visitor_id
                 where a.at >= v_from
                 group by f.src
            ) s
        ),
        'recent', (
            select coalesce(jsonb_agg(to_jsonb(r) order by r.at desc), '[]'::jsonb)
            from (
                select at, role, device, os, browser, screen, (user_id is not null) as signed_in,
                       referrer_host, utm_source, utm_medium, utm_campaign, utm_content, utm_term, entry
                from public.app_visits
                order by at desc
                limit 60
            ) r
        )
    );
end $function$;

grant execute on function public.rpc_staff_monitor(integer) to authenticated;
