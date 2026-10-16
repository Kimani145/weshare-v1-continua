-- Migration: Scheduled pg_cron maintenance jobs, push delivery sweep, and safe unconfirmed user purge.

-- ── 1. Dry-Run View for Unconfirmed Auth User Purge Candidates ─────────────────
create or replace view public.unconfirmed_users_purge_candidates as
select
  u.id,
  u.phone,
  u.created_at,
  u.phone_confirmed_at
from auth.users u
where (u.phone_confirmed_at is null and u.email_confirmed_at is null and u.confirmed_at is null)
  and u.created_at < (pg_catalog.now() - interval '7 days')
  and not exists (select 1 from public.profiles p where p.id = u.id)
  and not exists (select 1 from public.bookings b where b.passenger_id = u.id)
  and not exists (select 1 from public.rides r where r.posted_by = u.id)
  and not exists (select 1 from public.payments py where py.passenger_id = u.id or py.driver_id = u.id)
  and not exists (select 1 from public.push_tokens pt where pt.user_id = u.id);

grant select on public.unconfirmed_users_purge_candidates to service_role;

-- ── 2. Safe Unconfirmed User Purge Function ───────────────────────────────────
-- Purges unconfirmed auth users in batches of at most 500.
-- If the deleted count exceeds 50, logs an alert in public.admin_site_alerts.
create or replace function public.purge_unconfirmed_auth_users()
returns integer
language plpgsql
security definer
set search_path = public, pg_catalog
as $$
declare
  v_deleted_count integer := 0;
begin
  with to_delete as (
    select id
    from public.unconfirmed_users_purge_candidates
    limit 500
  )
  delete from auth.users
  where id in (select id from to_delete);

  get diagnostics v_deleted_count = row_count;

  if v_deleted_count > 50 then
    begin
      perform public.record_admin_site_alert_hourly(
        'UNCONFIRMED_USER_PURGE_HIGH_VOLUME',
        'High volume unconfirmed user purge',
        'Purged ' || v_deleted_count || ' unconfirmed auth users in a single run.'
      );
    exception
      when others then null;
    end;
  end if;

  return v_deleted_count;
exception
  when others then
    raise warning 'purge_unconfirmed_auth_users failed: % (SQLSTATE %)', sqlerrm, sqlstate;
    begin
      perform public.record_admin_site_alert_hourly(
        'PURGE_UNCONFIRMED_USERS_ERROR',
        'Purge unconfirmed users error',
        'purge_unconfirmed_auth_users failed: ' || sqlerrm || ' (SQLSTATE ' || sqlstate || ')'
      );
    exception
      when others then null;
    end;
    return 0;
end;
$$;

revoke all on function public.purge_unconfirmed_auth_users() from public, anon, authenticated;
grant execute on function public.purge_unconfirmed_auth_users() to service_role;

-- ── 3. Push Delivery Retry Sweep Function (Direct pg_net) ─────────────────────
create or replace function public.sweep_pending_notification_pushes()
returns void
language plpgsql
security definer
set search_path = public, pg_catalog
as $$
declare
  v_rec record;
  v_url text;
  v_secret text;
begin
  -- Retrieve secret securely from Vault or current_setting
  begin
    select decrypted_secret into v_secret
    from vault.decrypted_secrets
    where name = 'send_push_secret'
    limit 1;
  exception
    when others then
      v_secret := null;
  end;

  if v_secret is null or v_secret = '' then
    v_secret := coalesce(
      nullif(current_setting('app.settings.send_push_secret', true), ''),
      'weshare-push-secret-local'
    );
  end if;

  v_url := coalesce(
    nullif(current_setting('app.settings.send_push_url', true), ''),
    'http://supabase_kong_weshare-v1:8000/functions/v1/send-push'
  );

  for v_rec in (
    select id, user_id, type, title, message, ride_id, booking_id, push_attempts
    from public.notifications
    where push_sent_at is null
      and push_attempts < 3
      and created_at < (pg_catalog.now() - interval '2 minutes')
    order by created_at asc
    limit 50
  ) loop
    if v_secret is not null and v_secret != '' then
      perform net.http_post(
        url := v_url,
        body := jsonb_build_object(
          'type', 'SWEEP',
          'table', 'notifications',
          'record', row_to_json(v_rec),
          'schema', 'public'
        ),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-webhook-secret', v_secret
        ),
        timeout_milliseconds := 5000
      );
    end if;
  end loop;
exception
  when others then
    raise warning 'sweep_pending_notification_pushes failed: % (SQLSTATE %)', sqlerrm, sqlstate;
    begin
      perform public.record_admin_site_alert_hourly(
        'SWEEP_PUSHES_ERROR',
        'Sweep pending pushes error',
        'sweep_pending_notification_pushes failed: ' || sqlerrm || ' (SQLSTATE ' || sqlstate || ')'
      );
    exception
      when others then null;
    end;
end;
$$;

revoke all on function public.sweep_pending_notification_pushes() from public, anon, authenticated;
grant execute on function public.sweep_pending_notification_pushes() to service_role;

-- ── 4. Hourly Backfill Function for Confirmed Users Lacking Profiles ───────────
create or replace function public.backfill_orphan_confirmed_profiles()
returns integer
language plpgsql
security definer
set search_path = public, auth, pg_catalog
as $$
declare
  v_count integer := 0;
begin
  with inserted as (
    insert into public.profiles (
      id,
      phone,
      full_name,
      created_at,
      updated_at
    )
    select
      u.id,
      public.normalize_phone_e164(u.phone),
      coalesce(u.raw_user_meta_data->>'full_name', ''),
      coalesce(u.created_at, now()),
      now()
    from auth.users u
    where u.phone_confirmed_at is not null
      and not exists (
        select 1 from public.profiles p where p.id = u.id
      )
    on conflict (id) do nothing
    returning id
  )
  select count(*) into v_count from inserted;

  if v_count > 0 then
    begin
      perform public.record_admin_site_alert_hourly(
        'BACKFILLED_ORPHAN_PROFILES',
        'Orphan confirmed profiles backfilled',
        'Backfilled ' || v_count || ' confirmed auth user(s) lacking profiles.'
      );
    exception
      when others then null;
    end;
  end if;

  return v_count;
exception
  when others then
    raise warning 'backfill_orphan_confirmed_profiles failed: % (SQLSTATE %)', sqlerrm, sqlstate;
    begin
      perform public.record_admin_site_alert_hourly(
        'BACKFILL_ORPHAN_PROFILES_ERROR',
        'Backfill orphan profiles error',
        'backfill_orphan_confirmed_profiles failed: ' || sqlerrm || ' (SQLSTATE ' || sqlstate || ')'
      );
    exception
      when others then null;
    end;
    return 0;
end;
$$;

revoke all on function public.backfill_orphan_confirmed_profiles() from public, anon, authenticated;
grant execute on function public.backfill_orphan_confirmed_profiles() to service_role;

-- ── 5. Terminal Payments Missing Notifications View ───────────────────────────
create or replace view public.terminal_payments_missing_notifications as
select
  p.id as payment_id,
  p.booking_id,
  p.ride_id,
  p.passenger_id,
  p.driver_id,
  p.deposit_status,
  p.payout_status,
  p.escrow_status,
  p.gross_amount,
  p.net_amount,
  p.released_at,
  p.created_at
from public.payments p
where (
  p.deposit_status in ('completed', 'failed')
  or p.payout_status in ('completed', 'failed')
  or p.escrow_status = 'refunded'
)
and not exists (
  select 1
  from public.notifications n
  where n.event_key like 'payment:' || p.id || ':%'
);

revoke all on public.terminal_payments_missing_notifications from public, anon, authenticated;
grant select on public.terminal_payments_missing_notifications to service_role;

-- ── 6. pg_cron Maintenance Schedules (Hard Requirement) ───────────────────────
create extension if not exists pg_cron with schema extensions;

do $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise exception 'Hard requirement missing: pg_cron extension is required but not installed.';
  end if;
end;
$$;

do $$
begin
  -- Unschedule existing jobs with same names to guarantee clean idempotent updates
  perform cron.unschedule(jobid) from cron.job where jobname in (
    'purge_sms_send_log_30d',
    'sweep_pending_notification_pushes',
    'purge_unconfirmed_auth_users_7d',
    'backfill_orphan_confirmed_profiles_hourly'
  );

  -- 1. Purge sms_send_log older than 30 days daily at 03:00 UTC
  perform cron.schedule(
    'purge_sms_send_log_30d',
    '0 3 * * *',
    $cmd$delete from public.sms_send_log where created_at < now() - interval '30 days'$cmd$
  );

  -- 2. Push retry sweep every 5 minutes
  perform cron.schedule(
    'sweep_pending_notification_pushes',
    '*/5 * * * *',
    $cmd$select public.sweep_pending_notification_pushes()$cmd$
  );

  -- 3. Purge unconfirmed auth users daily at 04:00 UTC
  perform cron.schedule(
    'purge_unconfirmed_auth_users_7d',
    '0 4 * * *',
    $cmd$select public.purge_unconfirmed_auth_users()$cmd$
  );

  -- 4. Hourly backfill of orphan confirmed profiles
  perform cron.schedule(
    'backfill_orphan_confirmed_profiles_hourly',
    '0 * * * *',
    $cmd$select public.backfill_orphan_confirmed_profiles()$cmd$
  );
end;
$$;
