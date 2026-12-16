-- ============================================================================
-- SANAY3Y — Migration 008
-- Two-sided ratings after the job closes.
-- ============================================================================
begin;

create table if not exists public.reviews (
    id         uuid primary key default extensions.uuid_generate_v4(),
    booking_id uuid not null references public.bookings(id) on delete cascade,
    rater_id   uuid not null references public.profiles(id),
    ratee_id   uuid not null references public.profiles(id),
    rating     smallint not null check (rating between 1 and 5),
    comment    text,
    created_at timestamptz not null default now(),
    unique (booking_id, rater_id)
);
alter table public.reviews enable row level security;

drop policy if exists reviews_parties_select on public.reviews;
create policy reviews_parties_select on public.reviews
  for select to authenticated using (
    exists (select 1 from public.bookings b
             where b.id = reviews.booking_id
               and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
    or public.is_staff()
  );

create or replace function public.rpc_submit_review(p_booking_id uuid, p_rating smallint, p_comment text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid(); v_req uuid; v_cust uuid; v_pro uuid; v_state varchar; v_ratee uuid; v_id uuid;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    if p_rating is null or p_rating < 1 or p_rating > 5 then
        raise exception 'RATING_OUT_OF_RANGE' using errcode = '22023';
    end if;
    select b.request_id, b.customer_id, b.professional_id, r.current_state
      into v_req, v_cust, v_pro, v_state
      from public.bookings b join public.service_requests r on r.id = b.request_id
     where b.id = p_booking_id;
    if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
    if v_uid not in (v_cust, v_pro) then raise exception 'NOT_A_PARTY_TO_THE_JOB' using errcode = '42501'; end if;
    if v_state not in ('completed', 'closed') then
        raise exception 'REVIEW_ONLY_AFTER_COMPLETION (%)', v_state using errcode = '22023';
    end if;
    v_ratee := case when v_uid = v_cust then v_pro else v_cust end;

    insert into public.reviews (booking_id, rater_id, ratee_id, rating, comment)
    values (p_booking_id, v_uid, v_ratee, p_rating, nullif(trim(coalesce(p_comment, '')), ''))
    on conflict (booking_id, rater_id) do update
        set rating = excluded.rating, comment = excluded.comment
    returning id into v_id;

    -- keep the technician's public average in step with the reviews
    if v_ratee = v_pro then
        update public.professional_profiles pp
           set rating_avg = coalesce((select round(avg(r.rating)::numeric, 2) from public.reviews r where r.ratee_id = v_pro), pp.rating_avg)
         where pp.user_id = v_pro;
    end if;

    perform public._audit(v_uid, 'review_submitted', 'reviews', v_id,
                          jsonb_build_object('booking_id', p_booking_id, 'rating', p_rating, 'ratee', v_ratee));
    return jsonb_build_object('review_id', v_id, 'rating', p_rating, 'ratee_id', v_ratee);
end $$;

-- what the caller still owes a rating for
create or replace function public.rpc_my_pending_reviews()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := auth.uid(); v_out jsonb;
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
    select coalesce(jsonb_agg(x), '[]'::jsonb) into v_out from (
      select jsonb_build_object('booking_id', b.id, 'request_code', r.request_code, 'category', r.category,
                                 'current_state', r.current_state) as x
        from public.bookings b
        join public.service_requests r on r.id = b.request_id
       where (b.customer_id = v_uid or b.professional_id = v_uid)
         and r.current_state in ('completed', 'closed')
         and not exists (select 1 from public.reviews rv where rv.booking_id = b.id and rv.rater_id = v_uid)
    ) s;
    return v_out;
end $$;

grant execute on function public.rpc_submit_review(uuid, smallint, text),
                        public.rpc_my_pending_reviews()
  to authenticated;
commit;
