-- 059_revoke_anon_writes.sql
-- تضييق صلاحيات دور anon (المفتاح العام اللي في كل صفحة) على قاعدة صنايعي.
--
-- ليه: فحص ٢ يناير ٢٠٢٧ لقى إن anon عنده INSERT/UPDATE/DELETE على ٢٠+ جدول في
-- public، وTRUNCATE على ٣٠ جدول (٩٠ منحة إجمالًا). الحماية الفعلية عليهم هي RLS
-- بس، والـTRUNCATE أصلًا مش خاضع لـRLS.
--
-- ليه آمن: مفيش أي مسار في التطبيق بيكتب كـanon.
--   • كل الكتابة بتحصل جوه دوال SECURITY DEFINER.
--   • الزائر بيدخل بحساب حقيقي، والدخول المجهول مقفول في إعدادات المشروع
--     (external_anonymous_users_enabled = false).
--   • الدوال الوحيدة اللي anon ينفذها خمسة، وكلها SECURITY DEFINER:
--     rpc_abandon_signup, rpc_check_invite_code, rpc_log_visit,
--     rpc_reference_decide, rpc_reference_lookup.
-- القراءة (SELECT) مش بتتلمس خالص.
--
-- الترتيب: (١) اختبار جاف في ترانزاكشن (آخر الملف) → (٢) تنفيذ حقيقي →
-- (٣) قراءة تحقق → (٤) اختبار مسارات الزائر في التطبيق (تصفح، بحث، تسجيل، إرسال طلب).

begin;

revoke insert, update, delete, truncate on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;

-- أي جدول جديد بعد كده لازم ياخد نفس السحب، وإلا المنح الافتراضي هيرجع لـanon.
alter default privileges in schema public revoke insert, update, delete, truncate on tables from anon;

commit;

-- ===== قراءة تحقق بعد التنفيذ — لازم ترجع صفر صفوف =====
-- select table_name, privilege_type
--   from information_schema.role_table_grants
--  where grantee = 'anon' and table_schema = 'public'
--    and privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE');

-- ===== اختبار جاف قبل التنفيذ الحقيقي (جوه ترانزاكشن وبيترجع، مفيش أي أثر) =====
-- begin;
--   revoke insert, update, delete, truncate on all tables in schema public from anon;
--   set local role anon;
--   select count(*) from public.professional_profiles;   -- لازم يشتغل (قراءة)
--   select count(*) from public.service_requests;        -- لازم يشتغل (قراءة)
--   -- السطر اللي تحت لازم يترفض بصلاحية: حطه من غير تعليق لو عايز تتأكد
--   -- insert into public.reviews (booking_id, rater_id, ratee_id, rating)
--   --   values (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 5);
-- reset role;
-- rollback;
