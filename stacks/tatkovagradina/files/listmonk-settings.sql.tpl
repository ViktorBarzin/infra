-- Listmonk settings for the tatkovagradina newsletter. The `settings` init
-- container of Deployment listmonk (stacks/tatkovagradina/listmonk.tf) runs
-- this on every start, after Listmonk's own install and upgrade. These keys
-- are code: a change made in Listmonk's settings UI is reverted at the next
-- restart. Change them here and apply. Which key serves which requirement:
-- specs/005-newsletter/contracts/infra-listmonk.md in the app repo.
\set ON_ERROR_STOP on
\getenv smtp_password SMTP_PASSWORD
\getenv oidc_client_secret OIDC_CLIENT_SECRET

BEGIN;

CREATE TEMP TABLE desired (key text PRIMARY KEY, value jsonb NOT NULL) ON COMMIT DROP;

INSERT INTO desired (key, value) VALUES
  ('app.root_url', to_jsonb('${root_url}'::text)),
  ('app.from_email', to_jsonb('${from_email}'::text)),
  ('app.lang', '"bg"'),
  ('app.enable_public_subscription_page', 'false'),
  ('app.send_optin_confirmation', 'false'),
  ('app.show_optin_page', 'false'),
  ('app.enable_public_archive', 'false'),
  ('app.check_updates', 'false'),
  ('app.concurrency', '1'),
  ('app.message_rate', '1'),
  ('app.batch_size', '100'),
  ('app.message_sliding_window', 'true'),
  ('app.message_sliding_window_duration', '"24h"'),
  ('app.message_sliding_window_rate', '${daily_limit}'),
  ('app.notify_emails', jsonb_build_array('${notify_email}'::text)),
  ('privacy.unsubscribe_header', 'true'),
  ('privacy.allow_blocklist', 'true'),
  ('privacy.allow_preferences', 'false'),
  ('privacy.individual_tracking', 'false'),
  ('privacy.record_optin_ip', 'false'),
  ('bounce.enabled', 'true'),
  ('bounce.webhooks_enabled', 'true'),
  ('bounce.actions', '{"soft": {"count": 2, "action": "none"}, "hard": {"count": 1, "action": "blocklist"}, "complaint": {"count": 1, "action": "blocklist"}}'),
  ('smtp', jsonb_build_array(jsonb_build_object(
    'enabled', true,
    'host', '${smtp_host}',
    'port', 587,
    'auth_protocol', 'login',
    'username', 'tatkovagradina@viktorbarzin.me',
    'password', :'smtp_password',
    'hello_hostname', '${hello_hostname}',
    'max_conns', 2,
    'idle_timeout', '15s',
    'wait_timeout', '5s',
    'max_msg_retries', 2,
    'msg_retry_delay', '10ms',
    'tls_type', 'STARTTLS',
    -- The certificate names *.viktorbarzin.me, not the in-cluster Service.
    'tls_skip_verify', true,
    'email_headers', '[{"X-Mailin-Tag": "tatkovagradina-newsletter"}]'::jsonb,
    'from_addresses', '[]'::jsonb
  ))),
  ('security.oidc', jsonb_build_object(
    'enabled', true,
    'provider_url', '${oidc_provider_url}',
    'provider_name', 'Authentik',
    'client_id', '${oidc_client_id}',
    'client_secret', :'oidc_client_secret',
    'auto_create_users', false,
    'default_user_role_id', NULL,
    'default_list_role_id', NULL
  ));

-- A key Listmonk does not have means a renamed setting after an upgrade:
-- stop the pod rather than start with a setting silently dropped.
DO $$
DECLARE missing text;
BEGIN
  SELECT string_agg(d.key, ', ') INTO missing
    FROM desired d LEFT JOIN settings s ON s.key = d.key
   WHERE s.key IS NULL;
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'Listmonk has no settings keys: %', missing;
  END IF;
END $$;

UPDATE settings s
   SET value = d.value, updated_at = now()
  FROM desired d
 WHERE s.key = d.key AND s.value IS DISTINCT FROM d.value;

COMMIT;
