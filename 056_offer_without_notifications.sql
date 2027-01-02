-- 056_offer_without_notifications.sql
-- قرار الرئيس التنفيذي (٢ يناير ٢٠٢٧): الإشعارات مش شرط لتقديم العرض.
-- السبب: من ١١ فني مسجل، ٥ وقفوا عند حاجز التفعيل؛ والإشعارات كانت شرط على
-- دخول التطبيق (اتشال من الواجهة) وشرط على تقديم العرض (بيتشال هنا).
--
-- اللي اتغير: بلوك واحد بس اتشال من جسم الدالة:
--     if not exists (select 1 from public.push_subscriptions s
--                     where s.user_id = v_uid and s.active) then
--         raise exception 'NOTIFICATIONS_OFF' using errcode = '42501';
--     end if;
--
-- اللي ما اتلمسش (شروط مشروعة وسايبينها زي ما هي):
--   AUTH_REQUIRED · PROFESSIONAL_NOT_VERIFIED · PHONE_NOT_VERIFIED ·
--   INVALID_INSPECTION_FEE · CASH_COMMISSION_CAP_REACHED ·
--   REQUEST_NOT_FOUND · REQUEST_NOT_OPEN_FOR_OFFERS
--
-- المصدر: جسم الدالة من الترحيل 030 (آخر تعريف مكتوب في المستودع)، وهو نفس
-- التعريف اللي اتضاف عليه شرط 052. التوقيع والسلوك زي ما هما، مفيش أي تغيير تاني.
-- قبل التنفيذ: قارن الملف ده بـ
--     select pg_get_functiondef('public.rpc_submit_offer'::regproc);
-- لو فيه أي فرق غير البلوك اللي فوق، التنفيذ يوقف.
--
-- ملاحظة: ده ملف كتابة على القاعدة. مفيش تنفيذ من هنا — وكيل تاني عنده صلاحية
-- القاعدة هو اللي ينفذه. وترجمة الخطأ NOTIFICATIONS_OFF في index.html سايبينها
-- (كود ميت، مش ضار).

create or replace function public.rpc_submit_offer(
    p_request_id uuid, p_inspection_fee numeric, p_notes text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
    v_offer_id uuid;
    v_state varchar;
    v_debt numeric; v_limit numeric;
    v_phone_ok timestamptz;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles
                    where user_id = v_uid and verification_status = 'verified') then
        raise exception 'PROFESSIONAL_NOT_VERIFIED' using errcode = '42501';
    end if;
    select phone_verified_at into v_phone_ok from public.profiles where id = v_uid;
    if v_phone_ok is null then
        raise exception 'PHONE_NOT_VERIFIED' using errcode = '42501';
    end if;
    if p_inspection_fee is null or p_inspection_fee < 0 then
        raise exception 'INVALID_INSPECTION_FEE' using errcode = '22023';
    end if;

    select cash_commission_balance, cash_credit_limit into v_debt, v_limit
      from public.professional_profiles where user_id = v_uid;
    if coalesce(v_limit, 0) > 0 and coalesce(v_debt, 0) >= v_limit then
        raise exception 'CASH_COMMISSION_CAP_REACHED: owed % of %', coalesce(v_debt,0), v_limit
            using errcode = '22023';
    end if;

    select current_state into v_state from public.service_requests where id = p_request_id;
    if v_state is null then raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_state not in ('matching', 'offers_available') then
        raise exception 'REQUEST_NOT_OPEN_FOR_OFFERS (%)', v_state using errcode = '22023';
    end if;

    insert into public.offers (request_id, professional_id, inspection_fee_egp, notes, status)
    values (p_request_id, v_uid, p_inspection_fee, p_notes, 'pending')
    on conflict (request_id, professional_id) do update
        set inspection_fee_egp = excluded.inspection_fee_egp,
            notes = excluded.notes
    returning id into v_offer_id;

    perform public._audit(v_uid, 'offer_submitted', 'offers', v_offer_id,
                          jsonb_build_object('request_id', p_request_id, 'fee', p_inspection_fee));
    return jsonb_build_object('offer_id', v_offer_id, 'request_id', p_request_id);
end $$;

-- التحقق بعد التنفيذ: مفيش أي إشارة لـ push_subscriptions أو NOTIFICATIONS_OFF
-- select prosrc from pg_proc where proname = 'rpc_submit_offer';
