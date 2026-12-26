# Jobs

Jobs answers recruiter mail, collects roles from job boards and pools pay data into Market Buckets. It replaces job-hunter and recruiter-responder. People use it at `https://jobs.viktorbarzin.me`. Code: Forgejo `viktor/jobs` (public), with the spec and plan in `specs/001-jobs` there; the infra steps are its plan's "Infra checklist". Stack: `stacks/jobs`, a `modules/kubernetes/tanstack_app` call plus a worker.

Both Deployments run 1 replica since go-live on 2026-12-26. Gmail connect is off (`GMAIL_CONNECT=off`) until the Google OAuth client exists and `secret/jobs` `google_client_id` and `google_client_secret` hold it.

| Piece | Value |
|---|---|
| Image | `ghcr.io/viktorbarzin/jobs` (web, migrate init container, worker), a public package built by GitHub Actions on the mirror `ViktorBarzin/jobs` |
| Web | Deployment `jobs`, `Recreate`. `auth = "app"`, open sign-up: an account that enrols through Jobs joins Jobs Users at once. A homelab account in none of Jobs's groups is added to Jobs Users by an Admin in Authentik. Groups Jobs Users and Jobs Admins |
| Worker | Deployment `jobs-worker`, `Recreate`, `entrypoints/worker.js` from the app image. pg-boss schedules in the app's database poll Mailboxes and Job Sources, so turning a Source off is a row change in the app. Claude calls of up to 15 minutes and PDF parsing run here, not in the web pod. Memory limit 768Mi. The legacy import runs in this pod with `kubectl exec` (plan research R8) |
| Database | `jobs` on the shared CNPG cluster, `connection_limit = 10` (`stacks/dbaas` `app_databases`). Peak 9: web 5, migrate 1, worker 3 (`JOB_POOL_MAX`). Password from Vault static role `pg-jobs`, rotated Tuesdays at 10:36 UTC |
| Claude | claude-agent-service's restricted pod, `http://claude-agent-restricted.claude-agent.svc.cluster.local:8080`. No new spend |
| Mail | Sends as `noreply@viktorbarzin.me` through `mailserver.mailserver.svc.cluster.local:587`, TLS name `mail.viktorbarzin.me`. A Mailbox on `mail.viktorbarzin.me` is read through the same Service (`MAILBOX_HOST_ALIASES`) |
| changedetection | Jobs calls `http://changedetection.changedetection.svc.cluster.local` with `cdio_api_key`; changedetection posts to `/api/webhooks/changedetection` with `cdio_webhook_token`. The NetworkPolicy admits namespace `changedetection` beside `traefik` |

## Secrets

| Vault path | Keys | Read by |
|---|---|---|
| `secret/jobs` | `better_auth_secret`, `oidc_client_id` | the module's ExternalSecret `jobs-auth` |
| `secret/jobs` | `app_encryption_key`, `google_client_id`, `google_client_secret`, `claude_agent_token`, `smtp_password`, `cdio_webhook_token`, `cdio_api_key` | ExternalSecret `jobs-secrets`, read by the web pod and the worker |
| `secret/generated/jobs/oidc` | `client_secret` | written by the module from Authentik |
| `database/static-creds/pg-jobs` | password | ExternalSecret `jobs-db-creds` |
| `secret/rybbit` | `write_keys`, key `jobs` | ExternalSecret `jobs-telemetry` |

`better_auth_secret`, `app_encryption_key` and `cdio_webhook_token` were generated for Jobs. `google_client_id` and `google_client_secret` belong to the Google Cloud OAuth client "jobs" (Gmail). Three keys are copies; after the source rotates, copy it again:

| Key | Copy of |
|---|---|
| `claude_agent_token` | `secret/claude-agent-service` `api_bearer_token` |
| `smtp_password` | the `noreply@viktorbarzin.me` entry of `secret/platform` `mailserver_accounts` |
| `cdio_api_key` | `secret/job-hunter` `cdio_api_key` |

```sh
vault kv patch secret/jobs claude_agent_token="$(vault kv get -field=api_bearer_token secret/claude-agent-service)"
```
