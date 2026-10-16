-- Migration: 20261015170000_lockdown_grants.sql
-- Hardens public schema execution and view permissions.
-- Revokes privileges on background, trigger, and maintenance routines from public, anon, and authenticated.
-- Grants execution and access exclusively to service_role.

-- ── 1. Function Execution Permissions Lockdown ────────────────────────────────
do $$
declare
  r record;
begin
  for r in (
    select p.oid, p.proname, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
    join pg_namespace n on p.pronamespace = n.oid
    where n.nspname = 'public'
  ) loop
    if r.proname in ('get_public_driver_summaries') then
      -- Public / Anon Allowlist
      execute format('revoke all on function public.%I(%s) from public', r.proname, r.args);
      execute format('grant execute on function public.%I(%s) to anon, authenticated, service_role', r.proname, r.args);
    elsif r.proname in (
      'get_driver_booking_details',
      'register_push_token',
      'auth_is_super_admin',
      'driver_has_passenger_on_ride',
      'passenger_has_active_booking_with_driver',
      'passenger_has_booking_on_ride',
      'is_dev_test_phone',
      'normalize_phone_e164'
    ) then
      -- Authenticated-Only Allowlist
      execute format('revoke all on function public.%I(%s) from public, anon', r.proname, r.args);
      execute format('grant execute on function public.%I(%s) to authenticated, service_role', r.proname, r.args);
    else
      -- Internal / Maintenance / Background / Triggers: Service Role Only
      execute format('revoke all on function public.%I(%s) from public, anon, authenticated', r.proname, r.args);
      execute format('grant execute on function public.%I(%s) to service_role', r.proname, r.args);
    end if;
  end loop;
end;
$$;

-- ── 2. View Selection Permissions Lockdown ────────────────────────────────────
do $$
declare
  v record;
begin
  for v in (
    select table_name from information_schema.views where table_schema = 'public'
  ) loop
    execute format('revoke all on public.%I from public, anon, authenticated', v.table_name);
    execute format('grant select on public.%I to service_role', v.table_name);
  end loop;
end;
$$;

-- ── 3. Default Privileges Lockdown ───────────────────────────────────────────
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
