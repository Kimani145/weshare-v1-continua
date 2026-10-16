begin;
select plan(39);

-- 1. Schema check
select has_column('public', 'notifications', 'event_key', 'Column event_key exists on notifications');
select has_column('public', 'notifications', 'push_sent_at', 'Column push_sent_at exists on notifications');
select has_column('public', 'notifications', 'push_attempts', 'Column push_attempts exists on notifications');

-- Verify no INSERT policies remain on public.notifications for anon, authenticated, or public
select is(
  (
    select count(*)
    from pg_policies
    where schemaname = 'public'
      and tablename = 'notifications'
      and cmd in ('INSERT', 'ALL')
      and ('anon' = any(roles) or 'authenticated' = any(roles) or 'public' = any(roles))
  ),
  0::bigint,
  'No INSERT policy remains for anon, authenticated, or public on public.notifications'
);

-- Setup test users
insert into auth.users (id, phone, phone_confirmed_at, role, aud)
values
  ('11111111-1111-1111-1111-111111111111', '+250788000001', now(), 'authenticated', 'authenticated'),
  ('22222222-2222-2222-2222-222222222222', '+250788000002', now(), 'authenticated', 'authenticated');

-- 2. Verify handle_user_phone_confirmed automatically created profiles
select is(
  (select count(*) from public.profiles where id in ('11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222')),
  2::bigint,
  'Phone confirmation trigger created profiles for confirmed users'
);

-- Setup a test ride (posted by driver 11111111-1111-1111-1111-111111111111)
insert into public.rides (
  id, posted_by, from_short, to_short, from_address, to_address,
  depart_at, seats, price_rwf, status
) values (
  '33333333-3333-3333-3333-333333333333',
  '11111111-1111-1111-1111-111111111111',
  'KGL', 'MUS', 'Kigali City Center', 'Musanze Bus Park',
  now() + interval '2 hours', 3, 3000, 'active'
);

-- 3. Server-side notification trigger on booking creation
insert into public.bookings (
  id, ride_id, passenger_id, seats, status
) values (
  '44444444-4444-4444-4444-444444444444',
  '33333333-3333-3333-3333-333333333333',
  '22222222-2222-2222-2222-222222222222',
  1, 'pending'
);

-- Verify two notifications were created: driver (new_booking) and passenger (booking_pending)
select is(
  (select count(*) from public.notifications where booking_id = '44444444-4444-4444-4444-444444444444'),
  2::bigint,
  'Booking trigger created notifications for driver and passenger'
);

-- 4. Idempotency test: Re-inserting the same event_key does not create duplicates
select lives_ok(
  $$
    insert into public.notifications (user_id, type, title, message, ride_id, booking_id, event_key)
    values (
      '11111111-1111-1111-1111-111111111111',
      'new_booking',
      'Duplicate attempt',
      'This should be ignored',
      '33333333-3333-3333-3333-333333333333',
      '44444444-4444-4444-4444-444444444444',
      'booking:44444444-4444-4444-4444-444444444444:new_booking'
    )
    on conflict (user_id, event_key) do nothing
  $$,
  'Replaying insert with existing event_key on conflict do nothing executes safely'
);

select is(
  (select count(*) from public.notifications where event_key = 'booking:44444444-4444-4444-4444-444444444444:new_booking'),
  1::bigint,
  'Idempotent event_key guarantees exactly one row exists'
);

-- 5. Security Lockdown: Spoofed notification insertion from authenticated role is rejected
set local role authenticated;
set local "request.jwt.claim.sub" = '22222222-2222-2222-2222-222222222222';
set local "request.jwt.claim.role" = 'authenticated';

select throws_ok(
  $$
    insert into public.notifications (user_id, type, title, message, event_key)
    values ('11111111-1111-1111-1111-111111111111', 'new_booking', 'Spoofed', 'Hacked', 'spoofed:key')
  $$,
  '42501',
  null,
  'Authenticated user cannot directly insert notification rows'
);

-- 6. Authenticated user cannot delete notifications
select throws_ok(
  $$
    delete from public.notifications where user_id = '22222222-2222-2222-2222-222222222222'
  $$,
  '42501',
  null,
  'Authenticated user cannot delete notification rows'
);

-- 7. Authenticated user cannot call insert_notification RPC
select ok(
  not has_function_privilege('authenticated', 'public.insert_notification(uuid, text, text, text, uuid, uuid, text)', 'EXECUTE'),
  'Authenticated user cannot execute insert_notification RPC'
);

-- 8. Authenticated user cannot modify non-read columns (title, event_key, etc.)
select throws_ok(
  $$
    update public.notifications
    set title = 'Tampered'
    where user_id = '22222222-2222-2222-2222-222222222222'
  $$,
  '42501',
  null,
  'Authenticated user cannot update title column (restricted column grant)'
);

-- 9. Authenticated user CAN mark their own notification as read
select lives_ok(
  $$
    update public.notifications
    set read = true
    where user_id = '22222222-2222-2222-2222-222222222222'
  $$,
  'Authenticated user can update read status on their own notifications'
);

-- 10. SMS Rate Limiting & Delivery RPC privilege checks
select ok(
  not has_function_privilege('authenticated', 'public.auth_sms_reserve'::regproc, 'EXECUTE'),
  'Authenticated user cannot execute auth_sms_reserve RPC'
);

select ok(
  not has_function_privilege('authenticated', 'public.auth_sms_mark'::regproc, 'EXECUTE'),
  'Authenticated user cannot execute auth_sms_mark RPC'
);

select ok(
  not has_table_privilege('authenticated', 'public.sms_delivery_rates', 'SELECT'),
  'Authenticated user cannot query sms_delivery_rates view'
);

-- Reset back to postgres superuser
reset role;

-- 11. Trigger rollback verification in savepoint
savepoint sp_rollback_test;
insert into public.bookings (
  id, ride_id, passenger_id, seats, status
) values (
  '55555555-5555-5555-5555-555555555555',
  '33333333-3333-3333-3333-333333333333',
  '22222222-2222-2222-2222-222222222222',
  1, 'pending'
);
rollback to savepoint sp_rollback_test;

select is(
  (select count(*) from public.notifications where booking_id = '55555555-5555-5555-5555-555555555555'),
  0::bigint,
  'Trigger rollback on aborted transaction leaves no orphaned notification rows'
);

-- 12. Fault Isolation: Payment UPDATE commits even when payment notification trigger throws error
insert into public.payments (
  id, booking_id, ride_id, passenger_id, driver_id, deposit_id,
  gross_amount, service_fee, net_amount, currency, passenger_phone, driver_phone,
  network, escrow_status, deposit_status, payout_status
) values (
  '99999999-9999-9999-9999-999999999991',
  '44444444-4444-4444-4444-444444444444',
  '33333333-3333-3333-3333-333333333333',
  '22222222-2222-2222-2222-222222222222',
  '11111111-1111-1111-1111-111111111111',
  'dep-fault-test-1',
  3000, 300, 2700, 'RWF', '+250788000002', '+250788000001',
  'MTN_MOMO_RWA', 'holding', 'pending', 'pending'
);

-- Simulate trigger failure
set test.simulate_payment_trigger_error = 'true';

select lives_ok(
  $$
    update public.payments
    set deposit_status = 'completed'
    where id = '99999999-9999-9999-9999-999999999991'
  $$,
  'Payment UPDATE succeeds and commits even when payment notification trigger raises error'
);

select is(
  (select deposit_status from public.payments where id = '99999999-9999-9999-9999-999999999991'),
  'completed',
  'Payment deposit_status successfully committed as completed despite notification trigger failure'
);

select is(
  (select count(*) from public.admin_site_alerts where kind = 'TRIGGER_FAILURE_PAYMENT'),
  1::bigint,
  'Payment trigger failure recorded an alert in public.admin_site_alerts'
);

-- Deduplication: another failure within 1 hour does not create a second alert
set test.simulate_payment_trigger_error = 'true';
update public.payments
set payout_status = 'completed'
where id = '99999999-9999-9999-9999-999999999991';
reset test.simulate_payment_trigger_error;

select is(
  (select count(*) from public.admin_site_alerts where kind = 'TRIGGER_FAILURE_PAYMENT'),
  1::bigint,
  'Payment trigger failure alert is deduplicated (hourly limit)'
);

-- 13. Fault Isolation: auth.users phone_confirmed_at commits even when handle_user_phone_confirmed raises error
insert into auth.users (id, phone, role, aud)
values ('77777777-7777-7777-7777-777777777777', '+250788999888', 'authenticated', 'authenticated');

set test.simulate_phone_confirmed_trigger_error = 'true';

select lives_ok(
  $$
    update auth.users
    set phone_confirmed_at = now()
    where id = '77777777-7777-7777-7777-777777777777'
  $$,
  'auth.users phone confirmation succeeds and commits even when phone_confirmed trigger raises error'
);

select ok(
  (select phone_confirmed_at is not null from auth.users where id = '77777777-7777-7777-7777-777777777777'),
  'phone_confirmed_at was committed successfully despite trigger error'
);

select is(
  (select count(*) from public.admin_site_alerts where kind = 'TRIGGER_FAILURE_PHONE_CONFIRMED'),
  1::bigint,
  'Phone confirmation trigger failure recorded an alert in public.admin_site_alerts'
);

reset test.simulate_phone_confirmed_trigger_error;



-- 15. Legacy insert_notification path without p_event_key never inserts duplicate
select lives_ok(
  $$
    select public.insert_notification(
      '11111111-1111-1111-1111-111111111111'::uuid,
      'ride_started',
      'Test Ride Started',
      'Your ride is now starting',
      '33333333-3333-3333-3333-333333333333'::uuid,
      null
    );
    -- Second invocation with exact same parameters (missing p_event_key)
    select public.insert_notification(
      '11111111-1111-1111-1111-111111111111'::uuid,
      'ride_started',
      'Test Ride Started',
      'Your ride is now starting',
      '33333333-3333-3333-3333-333333333333'::uuid,
      null
    );
  $$,
  'Legacy insert_notification call without p_event_key executes idempotently'
);

select is(
  (
    select count(*)
    from public.notifications
    where user_id = '11111111-1111-1111-1111-111111111111'
      and type = 'ride_started'
      and event_key like 'legacy:%'
  ),
  1::bigint,
  'Legacy insert_notification path never creates duplicate notification rows'
);

-- 16. Purge safety: Dry-run view and safe unconfirmed user purge
-- Insert an unconfirmed user older than 8 days with no related rows
insert into auth.users (id, phone, created_at, role, aud)
values ('88888888-8888-8888-8888-888888888888', '+250788000888', now() - interval '8 days', 'authenticated', 'authenticated');

-- Candidate should appear in dry-run view
select is(
  (select count(*) from public.unconfirmed_users_purge_candidates where id = '88888888-8888-8888-8888-888888888888'),
  1::bigint,
  'unconfirmed_users_purge_candidates dry-run view correctly identifies orphan unconfirmed user'
);

-- Execute safe batch purge
select is(
  (select public.purge_unconfirmed_auth_users()),
  1,
  'purge_unconfirmed_auth_users successfully deleted 1 orphan user'
);

-- 17. SMS Provider Latency Stats view
select has_view('public', 'sms_provider_latency_stats', 'View sms_provider_latency_stats exists');

insert into public.sms_send_log (
  phone_e164, status, provider, latency_ms, send_outcome
) values (
  '+250788111222', 'sent', 'pindo', 230, 'success'
);

select ok(
  (select count(*) >= 1 from public.sms_provider_latency_stats where provider = 'pindo'),
  'sms_provider_latency_stats computes provider latency aggregations'
);

-- 18. Terminal Payments Missing Notifications View
select has_view('public', 'terminal_payments_missing_notifications', 'View terminal_payments_missing_notifications exists');

select is(
  (select count(*) from public.terminal_payments_missing_notifications where payment_id = '99999999-9999-9999-9999-999999999991'),
  1::bigint,
  'Terminal payment with failed notification trigger is flagged in terminal_payments_missing_notifications'
);

-- 19. Backfill Orphan Confirmed Profiles
-- User 77777777-7777-7777-7777-777777777777 was confirmed in test 13 when the trigger failed,
-- so it is an unbackfilled confirmed user without a profile.
select is(
  (select count(*) from public.profiles where id = '77777777-7777-7777-7777-777777777777'),
  0::bigint,
  'Confirmed user 77777777-7777-7777-7777-777777777777 currently has no profile due to trigger failure'
);

select is(
  (select public.backfill_orphan_confirmed_profiles()),
  1,
  'backfill_orphan_confirmed_profiles backfilled exactly 1 profile'
);

select is(
  (select count(*) from public.profiles where id = '77777777-7777-7777-7777-777777777777'),
  1::bigint,
  'Orphan profile exists in public.profiles after backfill'
);

select is(
  (select count(*) from public.admin_site_alerts where kind = 'BACKFILLED_ORPHAN_PROFILES'),
  1::bigint,
  'Backfill function emitted BACKFILLED_ORPHAN_PROFILES alert'
);

-- 20. Permissions Lockdown: Functions executable by anon and authenticated
select is(
  (
    select count(*)
    from pg_proc p
    join pg_namespace n on p.pronamespace = n.oid
    where n.nspname = 'public'
      and has_function_privilege('anon', p.oid, 'EXECUTE')
      and p.proname not in ('get_public_driver_summaries')
  ),
  0::bigint,
  'No unauthorized public functions are executable by anon'
);

select is(
  (
    select count(*)
    from pg_proc p
    join pg_namespace n on p.pronamespace = n.oid
    where n.nspname = 'public'
      and has_function_privilege('authenticated', p.oid, 'EXECUTE')
      and p.proname not in (
        'get_public_driver_summaries',
        'get_driver_booking_details',
        'register_push_token',
        'auth_is_super_admin',
        'driver_has_passenger_on_ride',
        'passenger_has_active_booking_with_driver',
        'passenger_has_booking_on_ride',
        'is_dev_test_phone',
        'normalize_phone_e164'
      )
  ),
  0::bigint,
  'No unauthorized public functions are executable by authenticated'
);

-- 21. Permissions Lockdown: No public views selectable by anon or authenticated
select is(
  (
    select count(*)
    from information_schema.views v
    where v.table_schema = 'public'
      and (
        has_table_privilege('anon', quote_ident(v.table_schema) || '.' || quote_ident(v.table_name), 'SELECT')
        or has_table_privilege('authenticated', quote_ident(v.table_schema) || '.' || quote_ident(v.table_name), 'SELECT')
      )
  ),
  0::bigint,
  'No public views are selectable by anon or authenticated'
);

select * from finish();
rollback;
