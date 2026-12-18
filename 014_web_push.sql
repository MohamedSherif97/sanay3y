-- 014_web_push.sql — Web Push (VAPID) notifications.
-- Purely additive: new tables, new functions, new triggers. No existing row is changed.
-- The DB calls the `notify` Edge Function through pg_net; the URL and the shared
-- secret live in Supabase Vault (push_hook_url / push_hook_secret), never in the app.

create extension if not exists pg_net with schema extensions;

create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  endpoint text not null,
  p256dh text not null,
  auth text not null,
  user_agent text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  active boolean not null default true,
  constraint push_subscriptions_endpoint_key unique (endpoint)
);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions(user_id) where active;

create table if not exists public.push_deliveries (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  kind varchar not null,
  user_id uuid,
  endpoint text,
  status varchar not null,
  http_status int,
  error text,
  payload jsonb
);
create index if not exists push_deliveries_created_idx on public.push_deliveries(created_at desc);

alter table public.push_subscriptions enable row level security;
alter table public.push_deliveries enable row level security;

drop policy if exists push_sub_own_select on public.push_subscriptions;
create policy push_sub_own_select on public.push_subscriptions for select using (auth.uid() = user_id);
drop policy if exists push_sub_own_insert on public.push_subscriptions;
create policy push_sub_own_insert on public.push_subscriptions for insert with check (auth.uid() = user_id);
drop policy if exists push_sub_own_update on public.push_subscriptions;
create policy push_sub_own_update on public.push_subscriptions for update using (auth.uid() = user_id) with check (auth.uid() = user_id);
drop policy if exists push_sub_own_delete on public.push_subscriptions;
create policy push_sub_own_delete on public.push_subscriptions for delete using (auth.uid() = user_id);

drop policy if exists push_deliveries_staff_select on public.push_deliveries;
create policy push_deliveries_staff_select on public.push_deliveries for select using (public.is_staff());

create or replace function public.rpc_save_push_subscription(
  p_endpoint text, p_p256dh text, p_auth text, p_user_agent text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_id uuid;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if coalesce(length(p_endpoint),0) < 10 or coalesce(length(p_p256dh),0) < 10
     or coalesce(length(p_auth),0) < 5 then
    raise exception 'PUSH_SUBSCRIPTION_INVALID';
  end if;
  insert into public.push_subscriptions(user_id, endpoint, p256dh, auth, user_agent)
  values (v_uid, p_endpoint, p_p256dh, p_auth, left(coalesce(p_user_agent,''),300))
  on conflict (endpoint) do update
    set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth,
        user_agent = excluded.user_agent, last_seen_at = now(), active = true
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.rpc_delete_push_subscription(p_endpoint text)
returns integer language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_n int;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  update public.push_subscriptions set active = false, last_seen_at = now()
   where user_id = v_uid and endpoint = p_endpoint;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

create or replace function public.rpc_my_push_subscriptions()
returns table (endpoint text, active boolean, created_at timestamptz, last_seen_at timestamptz)
language sql security definer set search_path = public as $$
  select s.endpoint, s.active, s.created_at, s.last_seen_at
  from public.push_subscriptions s where s.user_id = auth.uid()
  order by s.created_at desc;
$$;

-- internal hook: never callable from the app
create or replace function public._push_hook(p_kind text, p_payload jsonb)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare v_url text; v_secret text;
begin
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'push_hook_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'push_hook_secret';
  if v_url is null or v_secret is null then return; end if;
  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type','application/json','x-hook-secret',v_secret),
    body := jsonb_build_object('kind', p_kind, 'payload', p_payload),
    timeout_milliseconds := 5000);
end $$;
revoke execute on function public._push_hook(text, jsonb) from public, anon, authenticated;

create or replace function public._push_on_request_open()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.current_state in ('matching','offers_available')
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

create or replace function public._push_on_offer_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.status,'pending') = 'pending' then
    perform public._push_hook('new_offer',
      jsonb_build_object('offer_id', new.id, 'request_id', new.request_id));
  end if;
  return new;
end $$;
revoke execute on function public._push_on_offer_insert() from public, anon, authenticated;

drop trigger if exists trg_push_offer_insert on public.offers;
create trigger trg_push_offer_insert
after insert on public.offers
for each row execute function public._push_on_offer_insert();
