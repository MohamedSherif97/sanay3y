-- 016_push_hook_once.sql
-- The request row can be written more than once while the system chain moves it,
-- so the push hook fired twice for one request. Fire at most once per (kind, row).

create table if not exists public.push_hook_log (
  kind varchar not null,
  ref_id uuid not null,
  created_at timestamptz not null default now(),
  primary key (kind, ref_id)
);
alter table public.push_hook_log enable row level security;

create or replace function public._push_hook_once(p_kind text, p_ref uuid, p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.push_hook_log(kind, ref_id) values (p_kind, p_ref)
  on conflict (kind, ref_id) do nothing;
  if found then
    perform public._push_hook(p_kind, p_payload);
  end if;
end $$;
revoke execute on function public._push_hook_once(text, uuid, jsonb) from public, anon, authenticated;

create or replace function public._push_on_request_open()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.current_state = 'offers_available' then
    perform public._push_hook_once('new_request', new.id, jsonb_build_object('request_id', new.id));
  end if;
  return new;
end $$;
revoke execute on function public._push_on_request_open() from public, anon, authenticated;

create or replace function public._push_on_offer_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.status,'pending') = 'pending' then
    perform public._push_hook_once('new_offer', new.id,
      jsonb_build_object('offer_id', new.id, 'request_id', new.request_id));
  end if;
  return new;
end $$;
revoke execute on function public._push_on_offer_insert() from public, anon, authenticated;
