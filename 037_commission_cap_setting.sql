-- 037: the admin sets both numbers from the panel: the rate and the per-job cap.
create or replace function public.rpc_staff_set_commission_cap(p_cap numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    if p_cap is null or p_cap < 0 or p_cap > 5000 then
        raise exception 'INVALID_COMMISSION_CAP' using errcode = '22023';
    end if;
    insert into public.platform_settings (key, value, updated_at, updated_by)
    values ('commission_cap_egp', p_cap::text, now(), v_uid)
    on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = v_uid;
    perform public._audit(v_uid, 'commission_cap_set', 'platform_settings', null, jsonb_build_object('cap', p_cap));
    return jsonb_build_object('commission_cap_egp', p_cap);
end $$;
grant execute on function public.rpc_staff_set_commission_cap(numeric) to authenticated;
revoke execute on function public.rpc_staff_set_commission_cap(numeric) from anon;
