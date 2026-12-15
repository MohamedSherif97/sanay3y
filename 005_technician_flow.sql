-- ============================================================================
-- SANAY3Y — Migration 005
-- Technician flow: decline a request, and before/after photos of the job.
-- ============================================================================
begin;

-- 5.1 declining a job offer, so the board does not keep showing it
create table if not exists public.offer_declines (
    request_id      uuid not null references public.service_requests(id) on delete cascade,
    professional_id uuid not null references public.professional_profiles(user_id) on delete cascade,
    reason          text,
    created_at      timestamptz not null default now(),
    primary key (request_id, professional_id)
);
alter table public.offer_declines enable row level security;

drop policy if exists declines_self_select on public.offer_declines;
create policy declines_self_select on public.offer_declines
  for select to authenticated using (professional_id = auth.uid());

create or replace function public.rpc_decline_request(p_request_id uuid, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if not exists (select 1 from public.professional_profiles where user_id = v_uid) then
        raise exception 'NOT_A_PROFESSIONAL' using errcode = '42501';
    end if;
    insert into public.offer_declines (request_id, professional_id, reason)
    values (p_request_id, v_uid, p_reason)
    on conflict (request_id, professional_id) do update set reason = excluded.reason;
    perform public._audit(v_uid, 'request_declined', 'service_requests', p_request_id,
                          jsonb_build_object('reason', p_reason));
    return jsonb_build_object('request_id', p_request_id, 'declined', true);
end $$;

-- the board no longer shows requests this technician declined
create or replace function public.get_masked_requests_for_pro()
returns table (
    id uuid, request_code varchar, category varchar, governorate varchar, district varchar,
    masked_address text, urgency varchar, problem_description text, current_state varchar, created_at timestamptz
) language sql security definer set search_path = public, extensions as $$
    select
        r.id, r.request_code, r.category, r.governorate, r.district,
        case
            when exists (select 1 from public.bookings b
                          where b.request_id = r.id and b.professional_id = auth.uid() and b.pii_unlocked = true)
            then r.full_address
            else r.governorate || ' - ' || r.district || ' (يُكشف العنوان التفصيلي بعد الحجز)'
        end as masked_address,
        r.urgency, r.problem_description, r.current_state, r.created_at
    from public.service_requests r
    where (r.current_state in ('matching', 'offers_available')
           or exists (select 1 from public.bookings b where b.request_id = r.id and b.professional_id = auth.uid()))
      and not exists (select 1 from public.offer_declines d
                       where d.request_id = r.id and d.professional_id = auth.uid());
$$;

-- 5.2 before/after photos, kept in the private request-media bucket
create table if not exists public.job_photos (
    id           uuid primary key default extensions.uuid_generate_v4(),
    booking_id   uuid not null references public.bookings(id) on delete cascade,
    phase        varchar(10) not null check (phase in ('before', 'after')),
    storage_path text not null,
    uploaded_by  uuid not null references public.profiles(id),
    created_at   timestamptz not null default now(),
    unique (booking_id, phase, storage_path)
);
alter table public.job_photos enable row level security;

drop policy if exists job_photos_parties_select on public.job_photos;
create policy job_photos_parties_select on public.job_photos
  for select to authenticated using (
    exists (select 1 from public.bookings b
             where b.id = job_photos.booking_id
               and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
  );

create or replace function public.rpc_add_job_photo(p_booking_id uuid, p_phase varchar, p_storage_path text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_pro uuid; v_state varchar; v_id uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if p_phase not in ('before', 'after') then
        raise exception 'INVALID_PHASE' using errcode = '22023';
    end if;
    if coalesce(length(trim(p_storage_path)), 0) < 5 then
        raise exception 'STORAGE_PATH_REQUIRED' using errcode = '22023';
    end if;
    select b.professional_id, r.current_state into v_pro, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_pro is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
    if v_state not in ('inspection_scheduled','inspection_confirmed','inspection_completed',
                       'quotation_submitted','quotation_revision_requested','quotation_approved',
                       'payment_pending','payment_confirmed','work_scheduled','work_started',
                       'work_in_progress','work_completed_by_professional','customer_confirmation_pending','completed') then
        raise exception 'PHOTOS_NOT_ALLOWED_IN_STATE (%)', v_state using errcode = '22023';
    end if;

    insert into public.job_photos (booking_id, phase, storage_path, uploaded_by)
    values (p_booking_id, p_phase, p_storage_path, v_uid)
    on conflict (booking_id, phase, storage_path) do nothing
    returning id into v_id;

    perform public._audit(v_uid, 'job_photo_added', 'job_photos', coalesce(v_id, p_booking_id),
                          jsonb_build_object('phase', p_phase, 'path', p_storage_path));
    return jsonb_build_object('photo_id', v_id, 'booking_id', p_booking_id, 'phase', p_phase);
end $$;

-- 5.3 storage policies: technicians write into their own booking folder,
--     the two parties of a booking read it, nobody else.
drop policy if exists sanay3y_media_insert on storage.objects;
create policy sanay3y_media_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'sanay3y-request-media'
    and exists (
      select 1 from public.bookings b
       where b.professional_id = auth.uid()
         and (storage.foldername(storage.objects.name))[1] = b.id::text
    )
  );

drop policy if exists sanay3y_media_select on storage.objects;
create policy sanay3y_media_select on storage.objects
  for select to authenticated using (
    bucket_id = 'sanay3y-request-media'
    and exists (
      select 1 from public.bookings b
       where (b.customer_id = auth.uid() or b.professional_id = auth.uid())
         and (storage.foldername(storage.objects.name))[1] = b.id::text
    )
  );

grant execute on function public.rpc_decline_request(uuid, text),
                        public.rpc_add_job_photo(uuid, varchar, text),
                        public.get_masked_requests_for_pro()
  to authenticated;

commit;
