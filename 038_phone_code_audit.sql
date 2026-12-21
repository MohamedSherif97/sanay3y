-- 038: every phone-verification code is also recorded for the admin panel and
--      pushed to the staff device, so Mohamed sees each code as it is generated.
create table if not exists public.phone_code_log (
    id uuid primary key default extensions.uuid_generate_v4(),
    user_id uuid not null references public.profiles(id) on delete cascade,
    full_name text,
    phone text,
    code text,
    created_at timestamptz not null default now()
);
create index if not exists idx_phone_code_log_created on public.phone_code_log(created_at desc);

alter table public.phone_code_log enable row level security;
drop policy if exists phone_code_log_staff_read on public.phone_code_log;
create policy phone_code_log_staff_read on public.phone_code_log
    for select using (public.is_staff());

create or replace function public._log_phone_code()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    if new.phone_verify_code is not null
       and (old.phone_verify_code is distinct from new.phone_verify_code) then
        insert into public.phone_code_log (user_id, full_name, phone, code)
        values (new.id, new.full_name, new.phone, new.phone_verify_code);
        perform public._push_hook_once('phone_code', new.id,
            jsonb_build_object('user_id', new.id, 'name', new.full_name,
                               'phone', new.phone, 'code', new.phone_verify_code));
    end if;
    return new;
end $$;

drop trigger if exists trg_log_phone_code on public.profiles;
create trigger trg_log_phone_code after insert or update of phone_verify_code on public.profiles
for each row execute function public._log_phone_code();

-- the admin card reads this
create or replace function public.rpc_staff_phone_codes(p_limit int default 20)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb) into v_out
      from (select l.id, l.full_name, l.phone, l.code, l.created_at,
                   (select p.phone_verified_at is not null from public.profiles p where p.id = l.user_id) as verified
              from public.phone_code_log l
             order by l.created_at desc limit greatest(1, least(coalesce(p_limit, 20), 100))) t;
    return v_out;
end $$;
grant execute on function public.rpc_staff_phone_codes(int) to authenticated;
revoke execute on function public.rpc_staff_phone_codes(int) from anon;
