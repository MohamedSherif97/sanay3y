-- 050: علم «حساب تجربة» على ملف الفني نفسه، عشان أي قايمة عامة تقدر تشيله
alter table public.professional_profiles add column if not exists is_test boolean not null default false;
update public.professional_profiles pp set is_test = p.is_test from public.profiles p where p.id = pp.user_id and pp.is_test is distinct from p.is_test;
create or replace function public._sync_pro_is_test() returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  update public.professional_profiles set is_test = new.is_test where user_id = new.id and is_test is distinct from new.is_test;
  return new;
end $f$;
drop trigger if exists trg_sync_pro_is_test on public.profiles;
create trigger trg_sync_pro_is_test after update of is_test on public.profiles for each row execute function public._sync_pro_is_test();
