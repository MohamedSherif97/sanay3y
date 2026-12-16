-- fix: a policy on profiles must not query profiles (infinite recursion)
begin;
create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public, extensions as $$
    select exists (select 1 from public.profiles where id = auth.uid() and role = 'staff');
$$;
grant execute on function public.is_staff() to authenticated;

drop policy if exists profiles_staff_select on public.profiles;
create policy profiles_staff_select on public.profiles
  for select to authenticated using (public.is_staff());

-- same shape for the other staff policies so none of them recurse either
drop policy if exists requests_staff_select on public.service_requests;
create policy requests_staff_select on public.service_requests
  for select to authenticated using (public.is_staff());

drop policy if exists bookings_staff_select on public.bookings;
create policy bookings_staff_select on public.bookings
  for select to authenticated using (public.is_staff());

drop policy if exists quotes_staff_select on public.quotes;
create policy quotes_staff_select on public.quotes
  for select to authenticated using (public.is_staff());

drop policy if exists payments_staff_select on public.payments;
create policy payments_staff_select on public.payments
  for select to authenticated using (public.is_staff());

drop policy if exists ledger_staff_select on public.ledger_entries;
create policy ledger_staff_select on public.ledger_entries
  for select to authenticated using (public.is_staff());

drop policy if exists fraud_staff_select on public.fraud_signals;
create policy fraud_staff_select on public.fraud_signals
  for select to authenticated using (public.is_staff());

drop policy if exists audit_staff_select on public.audit_logs;
create policy audit_staff_select on public.audit_logs
  for select to authenticated using (public.is_staff());

drop policy if exists disputes_parties_select on public.disputes;
create policy disputes_parties_select on public.disputes
  for select to authenticated using (
    public.is_staff()
    or exists (select 1 from public.bookings b
                where b.id = disputes.booking_id
                  and (b.customer_id = auth.uid() or b.professional_id = auth.uid()))
  );

drop policy if exists refund_intents_staff_select on public.refund_intents;
create policy refund_intents_staff_select on public.refund_intents
  for select to authenticated using (public.is_staff());
commit;
