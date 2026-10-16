-- ==============================================================================
-- WeShare Post-Deploy Verification Script
-- Run via: psql $DATABASE_URL -f docs/runbooks/post-deploy-verification.sql
-- ==============================================================================

\set ON_ERROR_STOP on

\echo '======================================================'
\echo '1. Verifying Extensions: pg_net and pg_cron'
\echo '======================================================'

do $$
declare
  v_net_version text;
  v_cron_version text;
begin
  select extversion into v_net_version from pg_extension where extname = 'pg_net';
  if v_net_version is null then
    raise exception 'FAIL: pg_net extension is NOT installed in database!';
  end if;
  raise notice 'PASS: pg_net extension is installed (version: %)', v_net_version;

  select extversion into v_cron_version from pg_extension where extname = 'pg_cron';
  if v_cron_version is null then
    raise exception 'FAIL: pg_cron extension is NOT installed in database!';
  end if;
  raise notice 'PASS: pg_cron extension is installed (version: %)', v_cron_version;
end;
$$;

\echo ''
\echo '======================================================'
\echo '2. Verifying Vault Secrets (Names Only, Never Values)'
\echo '======================================================'

-- Inspect secret names without exposing decrypted values
select
  id,
  name,
  created_at,
  updated_at
from vault.secrets
order by name;

do $$
declare
  v_url text;
begin
  if not exists (select 1 from vault.secrets where name = 'send_push_secret') then
    raise exception 'FAIL: Vault secret "send_push_secret" is missing from vault.secrets table!';
  else
    raise notice 'PASS: Vault secret "send_push_secret" is present in vault.secrets.';
  end if;

  v_url := nullif(current_setting('app.settings.send_push_url', true), '');
  if v_url is null or v_url = '' then
    raise exception 'FAIL: Database setting "app.settings.send_push_url" is not configured!';
  else
    raise notice 'PASS: Database setting "app.settings.send_push_url" is configured (%).', v_url;
  end if;
end;
$$;

\echo ''
\echo '======================================================'
\echo '3. Verifying Scheduled pg_cron Maintenance Jobs'
\echo '======================================================'

-- Query active status and schedule of expected cron jobs
select
  jobid,
  jobname,
  schedule,
  active
from cron.job
order by jobid;

do $$
declare
  v_count integer;
  v_inactive integer;
begin
  -- Check that all 4 expected jobs exist
  select count(*) into v_count
  from cron.job
  where jobname in (
    'purge_sms_send_log_30d',
    'sweep_pending_notification_pushes',
    'purge_unconfirmed_auth_users_7d',
    'backfill_orphan_confirmed_profiles_hourly'
  );

  if v_count < 4 then
    raise exception 'FAIL: Expected 4 scheduled cron jobs, found only %!', v_count;
  end if;

  -- Check that none of the required jobs are disabled (active = false)
  select count(*) into v_inactive
  from cron.job
  where jobname in (
    'purge_sms_send_log_30d',
    'sweep_pending_notification_pushes',
    'purge_unconfirmed_auth_users_7d',
    'backfill_orphan_confirmed_profiles_hourly'
  ) and active = false;

  if v_inactive > 0 then
    raise exception 'FAIL: % cron job(s) are marked INACTIVE!', v_inactive;
  end if;

  raise notice 'PASS: All 4 cron maintenance jobs are registered and ACTIVE.';
end;
$$;

\echo ''
\echo '======================================================'
\echo '4. Canary Verification: Trigger -> pg_net -> send-push'
\echo '======================================================'

do $$
declare
  v_canary_user_id uuid := 'c0000000-0000-0000-0000-000000000099';
  v_notif_id uuid := gen_random_uuid();
  v_event_key text := 'canary:' || gen_random_uuid();
  v_status integer;
  v_content text;
  v_push_sent_at timestamptz;
  v_attempts integer := 0;
begin
  -- Ensure canary recipient exists in auth.users
  insert into auth.users (id, phone, role, aud)
  values (v_canary_user_id, '+250788000099', 'authenticated', 'authenticated')
  on conflict (id) do nothing;

  -- Insert canary notification row to fire trg_notification_push_dispatch
  insert into public.notifications (
    id, user_id, type, title, message, event_key
  ) values (
    v_notif_id,
    v_canary_user_id,
    'system',
    'Canary Verification',
    'Post-deploy automated verification canary message',
    v_event_key
  );

  raise notice 'Canary notification inserted (id: %). Waiting for asynchronous pg_net dispatch...', v_notif_id;

  -- Poll for pg_net response (up to 5 seconds)
  loop
    perform pg_sleep(0.5);
    v_attempts := v_attempts + 1;

    select status_code, content into v_status, v_content
    from net._http_response
    order by created desc
    limit 1;

    select push_sent_at into v_push_sent_at
    from public.notifications
    where id = v_notif_id;

    if v_status is not null and v_status >= 200 and v_status < 300 then
      exit;
    end if;

    if v_attempts >= 10 then
      exit;
    end if;
  end loop;

  -- Cleanup canary records
  delete from public.notifications where id = v_notif_id;
  delete from auth.users where id = v_canary_user_id;

  if v_status is null or v_status < 200 or v_status >= 300 then
    raise exception 'FAIL: Canary push webhook failed or timed out! Latest status: %, response: %', v_status, v_content;
  end if;

  raise notice 'PASS: Canary push webhook delivered successfully with HTTP % (response: %)', v_status, v_content;
end;
$$;

\echo ''
\echo '======================================================'
\echo 'POST-DEPLOY VERIFICATION COMPLETED SUCCESSFULLY!'
\echo '======================================================'
