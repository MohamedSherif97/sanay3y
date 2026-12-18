-- 015_push_single_fire.sql
-- 014 fired the push hook twice per request: once on insert and once when the
-- system chain moved it to offers_available. Fire only when the request actually
-- becomes visible to technicians (offers_available), and only on that transition.

create or replace function public._push_on_request_open()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.current_state = 'offers_available'
     and (tg_op = 'INSERT' or old.current_state is distinct from new.current_state) then
    perform public._push_hook('new_request', jsonb_build_object('request_id', new.id));
  end if;
  return new;
end $$;
revoke execute on function public._push_on_request_open() from public, anon, authenticated;

drop trigger if exists trg_push_request_open on public.service_requests;
create trigger trg_push_request_open
after insert or update of current_state on public.service_requests
for each row execute function public._push_on_request_open();
