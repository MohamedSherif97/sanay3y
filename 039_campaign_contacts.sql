-- 039: numbers that wrote to the campaign WhatsApp line. A new account whose phone
--      matches one of them is shown to the admin with a one-tap confirm — no code needed.
create table if not exists public.campaign_contacts (
    phone text primary key,
    note text,
    added_at timestamptz not null default now()
);
alter table public.campaign_contacts enable row level security;
drop policy if exists campaign_contacts_staff on public.campaign_contacts;
create policy campaign_contacts_staff on public.campaign_contacts
    for select using (public.is_staff());

create or replace function public._phone_norm(p text)
returns text language sql immutable as $$
    select right(regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g'), 10);
$$;

create or replace function public.rpc_staff_new_accounts(p_limit int default 25)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
    if not public.is_staff() then raise exception 'STAFF_ONLY' using errcode = '42501'; end if;
    select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb) into v_out
      from (
        select p.id, p.full_name, p.phone, p.role, p.governorate, p.district, p.created_at,
               p.phone_verified_at is not null as phone_verified,
               (c.phone is not null) as whatsapp_match,
               pp.specialty, pp.verification_status,
               (select count(*) from public.pro_work_photos w where w.user_id = p.id) as photos,
               (select count(*) from public.pro_references r where r.user_id = p.id) as refs
          from public.profiles p
          left join public.campaign_contacts c on public._phone_norm(c.phone) = public._phone_norm(p.phone)
          left join public.professional_profiles pp on pp.user_id = p.id
         where p.role <> 'staff'
         order by p.created_at desc
         limit greatest(1, least(coalesce(p_limit, 25), 100))
      ) t;
    return v_out;
end $$;
grant execute on function public.rpc_staff_new_accounts(int) to authenticated;
revoke execute on function public.rpc_staff_new_accounts(int) from anon;
