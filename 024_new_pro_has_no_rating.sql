-- 024_new_pro_has_no_rating.sql
-- A technician with zero reviews was showing "★ 5" to customers, because rating_avg
-- defaulted to 5.00. A new technician now starts at 0, and 0 means "no rating yet"
-- (the app shows «جديد» instead of stars).

alter table public.professional_profiles alter column rating_avg set default 0;

update public.professional_profiles pp
   set rating_avg = 0
 where not exists (select 1 from public.reviews r where r.ratee_id = pp.user_id);

commit;
