-- 059_rollback.sql
-- رجوع كامل لتضييق صلاحيات anon: نفس المنح اللي كانت موجودة قبل التنفيذ،
-- مسحوبة من القاعدة يوم ٢ يناير ٢٠٢٧ (٩٠ منحة على ٣٠ جدول).
-- نفّذ الملف ده لو أي مسار زائر اتكسر بعد 059.

-- رجّع الافتراضيات الأول:
alter default privileges in schema public grant insert, update, delete, truncate on tables to anon;

-- وبعدين المنح الأصلية:
grant delete, insert, truncate, update on public.app_visits to anon;
grant truncate on public.audit_logs to anon;
grant delete, insert, truncate, update on public.booking_reassignments to anon;
grant truncate on public.bookings to anon;
grant delete, insert, truncate, update on public.campaign_contacts to anon;
grant delete, insert, truncate, update on public.disputes to anon;
grant truncate on public.fraud_signals to anon;
grant delete, insert, truncate, update on public.job_photos to anon;
grant truncate on public.ledger_entries to anon;
grant truncate on public.messages to anon;
grant delete, insert, truncate, update on public.offer_declines to anon;
grant truncate on public.offers to anon;
grant truncate on public.payments to anon;
grant delete, insert, truncate, update on public.phone_code_log to anon;
grant delete, insert, truncate, update on public.platform_settings to anon;
grant delete, insert, truncate, update on public.pro_references to anon;
grant delete, insert, truncate, update on public.pro_work_photos to anon;
grant delete, insert, truncate, update on public.professional_profiles to anon;
grant truncate on public.profiles to anon;
grant delete, insert, truncate, update on public.push_deliveries to anon;
grant delete, insert, truncate, update on public.push_hook_log to anon;
grant delete, insert, truncate, update on public.push_subscriptions to anon;
grant truncate on public.quotes to anon;
grant delete, insert, truncate, update on public.referral_rewards to anon;
grant delete, insert, truncate, update on public.refund_intents to anon;
grant delete, insert, truncate, update on public.reviews to anon;
grant truncate on public.service_requests to anon;
grant delete, insert, truncate, update on public.settlement_claims to anon;
grant delete, insert, truncate, update on public.staff_alerts to anon;
grant delete, insert, truncate, update on public.state_transitions to anon;
