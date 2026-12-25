-- 054_visit_source.sql
-- Mohamed's request (Dec 25 2026): «اعمل الخطوه دي في الكود و ارفعها لايف» — سجّل مصدر كل زيارة.
-- السبب: 32 زيارة من 22 موبايل حقيقي فتحوا شاشة الدخول وقفلوها في نفس الدقيقة، ومفيش طريقة
-- نعرف بيها إذا كانوا جايين من تيك توك ولا من لينك متشير ولا من بحث جوجل.
--
-- اللي بيتسجل: مضيف الصفحة اللي جاب الزيارة بس (من غير المسار ولا الكويري)، ووسوم utm اللي
-- كانت في اللينك، ونوع الدخول (لينك من بره / من جوه التطبيق / التطبيق المثبّت / مباشر).
-- الخصوصية زي 033 بالظبط: مفيش IP، مفيش بصمة جهاز، مفيش سكربت تحليلات من طرف تالت،
-- ومفيش أي حاجة تعرّف الشخص. المصدر بس.
-- الكتابة زي ما هي: من التطبيق عن طريق rpc_log_visit() بس.

alter table public.app_visits
    add column if not exists referrer_host text,
    add column if not exists utm_source    text,
    add column if not exists utm_medium    text,
    add column if not exists utm_campaign  text,
    add column if not exists utm_content   text,
    add column if not exists utm_term      text,
    add column if not exists entry         text;

alter table public.app_visits drop constraint if exists app_visits_entry_chk;
alter table public.app_visits
    add constraint app_visits_entry_chk
    check (entry is null or entry in ('external','internal','app','direct'));

-- التوقيع القديم (خمس وسائط) بيتشال عشان يفضل rpc_log_visit واحد بس في القاعدة.
-- النسخ القديمة المتخزنة على أجهزة المستخدمين بتنادي بنفس الخمس أسماء، والوسائط الجديدة
-- كلها ليها default، فالنداءات القديمة تفضل شغالة زي ما هي.
drop function if exists public.rpc_log_visit(uuid, text, text, text, text);

create or replace function public.rpc_log_visit(
    p_visitor      uuid,
    p_device       text default null,
    p_os           text default null,
    p_browser      text default null,
    p_screen       text default null,
    p_referrer     text default null,
    p_utm_source   text default null,
    p_utm_medium   text default null,
    p_utm_campaign text default null,
    p_utm_content  text default null,
    p_utm_term     text default null,
    p_entry        text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid   uuid := auth.uid();
    v_role  text := 'guest';
    v_last  timestamptz;
    v_last_role text;
    v_last_sig  text;
    v_host  text := lower(regexp_replace(nullif(left(trim(coalesce(p_referrer, '')), 60), ''), '^www\.', ''));
    v_us    text := nullif(left(trim(coalesce(p_utm_source,   '')), 60), '');
    v_um    text := nullif(left(trim(coalesce(p_utm_medium,   '')), 60), '');
    v_uc    text := nullif(left(trim(coalesce(p_utm_campaign, '')), 60), '');
    v_uct   text := nullif(left(trim(coalesce(p_utm_content,  '')), 60), '');
    v_ut    text := nullif(left(trim(coalesce(p_utm_term,     '')), 60), '');
    v_entry text := case when p_entry in ('external','internal','app','direct') then p_entry end;
    v_sig   text;
    v_row   public.app_visits;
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

    v_sig := coalesce(v_host,'') || '|' || coalesce(v_us,'') || '|' || coalesce(v_uc,'');

    -- صف واحد لكل زائر كل ١٠ دقايق زي الأول، بس الرجوع من مصدر تاني بياخد صفه لوحده،
    -- وإلا المصدر التاني كان هيضيع لمدة ١٠ دقايق.
    select at, role,
           coalesce(referrer_host,'') || '|' || coalesce(utm_source,'') || '|' || coalesce(utm_campaign,'')
      into v_last, v_last_role, v_last_sig
      from public.app_visits
     where visitor_id = p_visitor
     order by at desc limit 1;

    if v_last is not null and v_last > now() - interval '10 minutes'
       and v_last_role = v_role and coalesce(v_last_sig,'') = v_sig then
        return jsonb_build_object('logged', false, 'role', v_role);
    end if;

    insert into public.app_visits
        (visitor_id, user_id, role, device, os, browser, screen,
         referrer_host, utm_source, utm_medium, utm_campaign, utm_content, utm_term, entry)
    values (p_visitor, v_uid, v_role,
            left(nullif(trim(coalesce(p_device,  '')), ''), 20),
            left(nullif(trim(coalesce(p_os,      '')), ''), 20),
            left(nullif(trim(coalesce(p_browser, '')), ''), 20),
            left(nullif(trim(coalesce(p_screen,  '')), ''), 24),
            v_host, v_us, v_um, v_uc, v_uct, v_ut, v_entry)
    returning * into v_row;

    -- بيرجّع اللي اتكتب فعلًا من الجدول، عشان الاختبار يثبت الصف مش بس إن النداء نجح
    return jsonb_build_object(
        'logged', true,
        'role',   v_role,
        'at',     v_row.at,
        'source', jsonb_build_object(
            'referrer_host', v_row.referrer_host,
            'utm_source',    v_row.utm_source,
            'utm_medium',    v_row.utm_medium,
            'utm_campaign',  v_row.utm_campaign,
            'utm_content',   v_row.utm_content,
            'utm_term',      v_row.utm_term,
            'entry',         v_row.entry
        )
    );
end $$;

grant execute on function public.rpc_log_visit(uuid, text, text, text, text, text, text, text, text, text, text, text)
    to anon, authenticated;

-- ---------- لوحة المراقبة: المصدر في سجل الدخول + تجميعة «جايين من فين» ----------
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
        -- جايين من فين: أعلى المصادر في المدة، بالزوار والدخول
        'sources', (
            select coalesce(jsonb_agg(jsonb_build_object('src', s.src, 'visits', s.visits, 'visitors', s.visitors)
                                      order by s.visits desc), '[]'::jsonb)
            from (
                select coalesce(nullif(lower(utm_source), ''), nullif(lower(referrer_host), ''),
                                coalesce(entry, 'direct')) as src,
                       count(*) as visits,
                       count(distinct visitor_id) as visitors
                  from public.app_visits
                 where at >= v_from
                 group by 1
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

-- ---------- الرجوع (لو لازم يتشال) ----------
-- 1) rpc_staff_monitor: شغّل نفس الدالة من 041_test_accounts_flag.sql زي ما هي.
-- 2) rpc_log_visit: drop function public.rpc_log_visit(uuid,text,text,text,text,text,text,text,text,text,text,text);
--    وبعدها شغّل التعريف الخمس-وسائط من 033_visit_monitor.sql.
-- 3) الأعمدة: alter table public.app_visits
--      drop column if exists referrer_host, drop column if exists utm_source,
--      drop column if exists utm_medium, drop column if exists utm_campaign,
--      drop column if exists utm_content, drop column if exists utm_term,
--      drop column if exists entry;
--    (مسح الأعمدة بيمسح المصدر المتسجل؛ الصفوف نفسها بتفضل.)
-- 4) التطبيق: ارجع نسخة index.html وsw.js من v0.9.70 (المرفوعة في /downloads/rollback-index-v0970.html).
