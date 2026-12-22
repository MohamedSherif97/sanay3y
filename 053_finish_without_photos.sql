-- 053: الفني يقدر يقفل الشغل من غير صور لو الكاميرا مش شغالة — بشرط يكتب سبب، والطلب يتعلّم للمراجعة
create or replace function public.rpc_finish_work_no_photos(p_booking_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path to 'public'
as $f$
declare v_uid uuid := auth.uid(); v_req uuid; v_pro uuid; v_photos int;
begin
  select request_id, professional_id into v_req, v_pro from public.bookings where id = p_booking_id;
  if v_req is null then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
  if v_pro <> v_uid then raise exception 'NOT_ASSIGNED_PROFESSIONAL' using errcode = '42501'; end if;
  if coalesce(length(trim(p_reason)), 0) < 10 then
    raise exception 'REASON_TOO_SHORT' using errcode = '22023';
  end if;
  select count(*) into v_photos from public.job_photos where booking_id = p_booking_id;
  perform public._transition(v_req, 'work_completed_by_professional', v_uid, 'professional', 'work finished without photos: ' || trim(p_reason));
  perform public._system_chain(v_req, array['customer_confirmation_pending']);
  insert into public.staff_alerts(kind, title, body, request_id)
  values ('photos_missing', 'شغل اتقفل من غير صور',
          'السبب من الفني: ' || trim(p_reason) || ' — صور مرفوعة: ' || v_photos, v_req);
  return jsonb_build_object('booking_id', p_booking_id, 'current_state', 'customer_confirmation_pending', 'photos', v_photos);
end $f$;
