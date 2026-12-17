-- ============================================================================
-- SANAY3Y — Migration 013
-- Closing the "orphan account" hole in signup.
--
-- The app signs the user up with Supabase Auth first, then calls
-- rpc_register to create the profile. If rpc_register fails (a duplicate
-- phone, a bad name), the auth user already exists with no profile: the
-- person can never finish registering, and their email is now taken, so a
-- second attempt says "already registered". That is a dead end for a real
-- user.
--
-- This adds a function the app calls on that failure path: it deletes the
-- caller's own auth user, and only when that user has no profile. It can
-- never touch anyone else's account, and never an account that has data.
-- ============================================================================
begin;

create or replace function public.rpc_abandon_signup()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
    v_uid uuid := auth.uid();
begin
    if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;

    -- refuse if a profile exists: then this is a real account, not a half-signup
    if exists (select 1 from public.profiles where id = v_uid) then
        raise exception 'ACCOUNT_ALREADY_REGISTERED' using errcode = '42501';
    end if;

    delete from auth.users where id = v_uid;
    return jsonb_build_object('abandoned', true, 'user_id', v_uid);
end $$;

grant execute on function public.rpc_abandon_signup() to authenticated;

commit;
