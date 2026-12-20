-- 029_reference_confirms_by_link.sql
-- Mohamed's decision: the admin does not call references. The reference gets a WhatsApp
-- link, taps «أيوة أعرفه», and the technician verifies immediately.
--   * every reference carries a single-use random token and a 30-day expiry;
--   * the technician sends the link himself from his own WhatsApp (the app opens the chat
--     with the message ready) — no gateway, no cost, and the reference sees a familiar number;
--   * the confirmation page needs no login and shows only the technician's name;
--   * the admin's «أكدته بنفسي» button stays as an override when the reference never answers.

create or replace function public._new_ref_token() returns text
language plpgsql set search_path = public as $$
declare v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; v_t text; i int; k int;
begin
  for i in 1..25 loop
    v_t := '';
    for k in 1..14 loop
      v_t := v_t || substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1);
    end loop;
    if not exists (select 1 from public.pro_references where confirm_token = v_t) then
      return v_t;
    end if;
  end loop;
  raise exception 'TOKEN_GENERATION_FAILED';
end $$;

alter table public.pro_references add column if not exists confirm_token text;
alter table public.pro_references add column if not exists token_expires_at timestamptz;
alter table public.pro_references add column if not exists confirm_via text;

update public.pro_references set confirm_token = public._new_ref_token() where confirm_token is null;
update public.pro_references set token_expires_at = now() + interval '30 days' where token_expires_at is null;

alter table public.pro_references alter column confirm_token set default public._new_ref_token();
alter table public.pro_references alter column token_expires_at set default (now() + interval '30 days');

create unique index if not exists ux_pro_references_token on public.pro_references (confirm_token) where confirm_token is not null;

-- 1. the public page asks: who is this about?
create or replace function public.rpc_reference_lookup(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_row record;
begin
  select r.user_id, r.full_name, r.confirmed_at, r.rejected_at, r.token_expires_at,
         pp.display_name, pp.verification_status
    into v_row
    from public.pro_references r
    join public.professional_profiles pp on pp.user_id = r.user_id
   where r.confirm_token = trim(coalesce(p_token, ''))
   limit 1;

  if v_row.user_id is null then
    return jsonb_build_object('valid', false, 'reason', 'NOT_FOUND');
  end if;
  if v_row.token_expires_at is not null and v_row.token_expires_at < now() then
    return jsonb_build_object('valid', false, 'reason', 'EXPIRED');
  end if;
  return jsonb_build_object(
    'valid', true,
    'professional_name', v_row.display_name,
    'decided', (v_row.confirmed_at is not null or v_row.rejected_at is not null),
    'accepted', v_row.confirmed_at is not null,
    'technician_verified', v_row.verification_status = 'verified'
  );
end $$;

-- 2. the reference answers
create or replace function public.rpc_reference_decide(p_token text, p_accept boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row record; v_status text;
begin
  select r.id, r.user_id, r.confirmed_at, r.rejected_at, r.token_expires_at, pp.display_name
    into v_row
    from public.pro_references r
    join public.professional_profiles pp on pp.user_id = r.user_id
   where r.confirm_token = trim(coalesce(p_token, ''))
   limit 1;

  if v_row.id is null then raise exception 'REFERENCE_NOT_FOUND' using errcode='P0002'; end if;
  if v_row.token_expires_at is not null and v_row.token_expires_at < now() then
    raise exception 'LINK_EXPIRED' using errcode='22023';
  end if;
  if v_row.confirmed_at is not null then
    return jsonb_build_object('ok', true, 'already', true, 'accepted', true,
                              'professional_name', v_row.display_name);
  end if;
  if v_row.rejected_at is not null then
    return jsonb_build_object('ok', true, 'already', true, 'accepted', false,
                              'professional_name', v_row.display_name);
  end if;

  if p_accept then
    update public.pro_references
       set confirmed_at = now(), confirmed_by = null, confirm_via = 'reference_link'
     where id = v_row.id;
    perform public._auto_verify_pro(v_row.user_id);
  else
    update public.pro_references
       set rejected_at = now(), rejected_reason = 'المرجع قال إنه مش عارفه', confirm_via = 'reference_link'
     where id = v_row.id;
  end if;

  select verification_status::text into v_status from public.professional_profiles where user_id = v_row.user_id;
  perform public._audit(v_row.user_id, case when p_accept then 'reference_confirmed_by_reference'
                                            else 'reference_rejected_by_reference' end,
                        'pro_references', v_row.id, jsonb_build_object('verification_status', v_status));
  return jsonb_build_object('ok', true, 'accepted', p_accept,
                            'professional_name', v_row.display_name,
                            'technician_verified', v_status = 'verified');
end $$;

grant execute on function public.rpc_reference_lookup(text) to anon, authenticated;
grant execute on function public.rpc_reference_decide(text, boolean) to anon, authenticated;

-- 3. the technician needs the token to build the link, and the admin button is now an override
create or replace function public.rpc_my_verification()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._require_pro(); v_out jsonb;
begin
  select jsonb_build_object(
    'status', pp.verification_status,
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id',w.id,'storage_path',w.storage_path,'caption',w.caption) order by w.created_at)
                        from public.pro_work_photos w where w.user_id = v_uid), '[]'::jsonb),
    'references', coalesce((select jsonb_agg(jsonb_build_object(
                              'id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                              'token', r.confirm_token,
                              'confirmed', r.confirmed_at is not null and r.rejected_at is null,
                              'rejected', r.rejected_at is not null,
                              'rejected_reason', r.rejected_reason) order by r.created_at)
                        from public.pro_references r where r.user_id = v_uid), '[]'::jsonb),
    'reference_confirmed', exists (select 1 from public.pro_references r
                                    where r.user_id = v_uid and r.confirmed_at is not null and r.rejected_at is null)
  ) into v_out
  from public.professional_profiles pp where pp.user_id = v_uid;
  return coalesce(v_out, '{}'::jsonb);
end $$;
