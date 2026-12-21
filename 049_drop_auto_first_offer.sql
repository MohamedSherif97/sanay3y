-- 049: العرض التلقائي «أول طلب في المنطقة» اتشال نهائيًا (قرار محمد، ٢٢ ديسمبر)
-- السبب: كان بيعمل عرض باسم فني من غير ما يطلبه، وممكن يختار فني بتخصص مختلف.

-- 1) الدالة نفسها بقت لا تعمل حاجة (بنفس التوقيع عشان أي نداء قديم ميكسرش)
create or replace function public._auto_first_offer(p_request_id uuid, p_gov varchar, p_dist varchar)
returns void language plpgsql security definer set search_path to 'public'
as $function$
begin
  return;
end $function$;

-- 2) النداء اتشال من rpc_submit_request (النسختين) — الطلب الجديد بيوصل offers_available من غير أي عرض.
--    (اتطبق على الداتابيز بـ create or replace من التعريف الحالي بعد حذف سطر النداء)
