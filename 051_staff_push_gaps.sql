-- 051: للإدارة — قايمة الفنيين اللي مالهمش اشتراك إشعارات (مش هيوصلهم شغل)
create or replace function public.rpc_staff_push_gaps()
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare v_rows jsonb;
begin
  if not public._is_staff() then raise exception 'STAFF_ONLY' using errcode='42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', p.full_name, 'phone', p.phone, 'specialty', pp.specialty,
           'status', pp.verification_status::text, 'created_at', p.created_at) order by p.created_at desc), '[]'::jsonb)
    into v_rows
  from public.professional_profiles pp
  join public.profiles p on p.id = pp.user_id
  where coalesce(pp.is_test,false) = false
    and not exists (select 1 from public.push_subscriptions s where s.user_id = pp.user_id and s.active);
  return v_rows;
end $f$;
