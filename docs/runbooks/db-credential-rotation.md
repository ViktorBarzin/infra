# Runbook: Vault database credential rotation

How the weekly rotation of app database passwords works since 2026-10-30, how
to add a role, how to check a Tuesday went well, and what to do when an alert
fires.

Related: [docs/agents/secrets.md](../agents/secrets.md) (ESO, Reloader, the
file-mount pattern), post-mortem
[2026-07-03-woodpecker-pg-credential-rotation.md](../post-mortems/2026-07-03-woodpecker-pg-credential-rotation.md).

## How it works

Every app database login is a Vault **static role** (`database/static-roles/*`,
60 roles: 4 MySQL, 56 Postgres, counted in Vault on 2026-12-27). Vault changes the user's password in place.
Apps get it through an ExternalSecret on the `vault-database` store
(`remoteRef.key = static-creds/<role>`), and Reloader restarts the pod when the
Secret changes.

The gap this design closes: Postgres stops accepting the old password the
moment Vault rotates it, and External Secrets (ESO) polls every 15 minutes. On
2026-10-30 Vault rotated `pg-linkwarden` 25s after ESO's poll, and linkwarden
failed to log in until the next poll 15 minutes later. A 30-day Loki
measurement before the change found 11 of 31 roles with auth failures after
rotation, the longest being technitium at 232 minutes every week.

```mermaid
flowchart TD
    V["Vault rotates pg-X in its Tuesday slot"] --> W["db-rotation-watcher sees last_vault_rotation change (polls every 5s)"]
    W --> E["force-sync the role's ExternalSecrets"]
    E --> R["Secret updated, Reloader restarts the app"]
    W --> F["run follow-up CronJobs, push lag to the Pushgateway"]
```

Four pieces:

1. **Tuesday slots.** Every role has `rotation_schedule = "<m> 10 * * TUE"` and
   `rotation_window = 3600`. Roles that one app reads share a minute, so the
   app restarts once (Grafana's own `pg-grafana` and the seven Postgres roles behind its datasources at 10:02). The
   slot table is in `stacks/vault/main.tf`, "Static role rotation slots".
   `pg-tasks` lives in `stacks/vault/app_db_roles.tf`.
2. **MySQL dual password.** The four MySQL roles rotate with
   `ALTER USER ... RETAIN CURRENT PASSWORD`, so the previous password keeps
   working until the following rotation. MySQL apps see no window at all.
   Postgres has no equivalent.
3. **The watcher.** CronJob `vault/db-rotation-watcher`
   (`stacks/vault/db_rotation_watcher.tf`, script and tests in
   `stacks/vault/files/`), described below.
4. **Alerts**, in the table below.

The watcher reads role metadata with its own Vault role, whose policy grants
`database/static-roles/*` only, never `static-creds`. When a role's
`last_vault_rotation` changes, it:

- sets the `force-sync` annotation on every ExternalSecret whose remoteRef key
  normalises to `static-creds/<role>`, and repeats every 15s until that
  ExternalSecret is Ready with a `refreshTime` more than 1s after the rotation;
- runs each CronJob named in the ExternalSecret's
  `rotation.viktorbarzin.me/after-sync-cronjobs` annotation, as
  `kubectl create job --from` would (job name `<cronjob>-rot-<epoch>`);
- pushes `db_rotation_sync_lag_seconds{role}` and
  `db_rotation_last_seen_timestamp{role}` to the Pushgateway.

If the watcher fails, the 15-minute ESO poll still applies, the same behaviour
as before it existed.

| alert | source | fires when |
|---|---|---|
| `DbAuthFailuresAfterRotation` | Loki ruler | a Postgres user fails password auth in two 2-minute windows 5 minutes apart (failing for 3+ minutes) |
| `DbRotationSyncLagHigh` | Prometheus | a role's ExternalSecrets took more than 120s to refresh after rotation |
| `DbRotationWatcherSilent` | Prometheus | Tuesday from 11:00 UTC with no rotation reported today |
| `DbRotationWatcherFailed` | Prometheus | a watcher Job failed |

Measured on 2026-10-30 with manual rotations: the watcher saw each rotation
0.2-4.7s after it happened, the ExternalSecrets refreshed 3.8-4.8s after it,
and linkwarden was unreachable for 13s while Reloader restarted it.

What remains: a Postgres app is down for its own restart time after rotation
(11-96s measured, paperless about 100s). Apps that read the password from a
mounted file on each new connection (tv, ADR-0001 apps) skip the restart.

## Adding a role

1. Create the static role in `stacks/vault` with a free Tuesday slot from the
   table (or a `pg_app_roles` entry in `app_db_roles.tf`), with
   `rotation_window = 3600`. MySQL roles also set
   `rotation_statements = local.mysql_dual_password_rotation`.
2. Point the app's ExternalSecret at `static-creds/<role>` on the
   `vault-database` store. Nothing else is needed for the watcher to find it.
3. If something has to run after the Secret changes (technitium pushes the
   password into its app config), prefer a Loop task that watches the mounted
   Secret file and runs when its hash changes: task `password-sync-on-rotation`
   in `stacks/technitium/modules/technitium/loop.tf` is the example, and it
   needs no RBAC. The alternative is the annotation
   `rotation.viktorbarzin.me/after-sync-cronjobs: <cronjob>[,<cronjob>]` on the
   ExternalSecret, with a Role in that namespace granting the
   `vault/db-rotation-watcher` ServiceAccount `get` on that CronJob and `create`
   on jobs.
4. Make sure the workload restarts on the Secret change (Reloader opt-in on the
   pod template), or reads the password from a mounted file per connection.

A role switched to a schedule outside its window does not rotate at apply. Do
not apply a schedule change during Tuesday 10:00-11:45 UTC.

## Checking a Tuesday

```sh
# what the watcher did
kubectl -n vault get jobs | grep db-rotation-watcher
kubectl -n vault logs job/<job> | grep -E 'rotated|synced|done|ERROR'

# per-role lag and when it was seen
homelab metrics query 'db_rotation_sync_lag_seconds'
homelab metrics query 'time() - db_rotation_last_seen_timestamp'

# the outcome: any app still failing to log in
homelab logs query 'sum by (user) (count_over_time({namespace="dbaas"} |= "password authentication failed" | json user="record.user_name" [2h]))' --since 3h
```

A healthy run logs, per role, `rotated at ...`, `force-sync ...`, `synced Ns
after rotation` and `done, lag N.Ns`, with lags in single-digit seconds.

## Testing without waiting for Tuesday

A manual rotation does not move a role's Tuesday slot. Start a watcher run
with a shorter duration, then rotate a role:

```sh
kubectl -n vault create job --from=cronjob/db-rotation-watcher db-rotation-watcher-manual-$(date +%s) \
  --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].env |= map(if .name == "RUN_SECONDS" then .value = "1200" else . end)
        | .spec.activeDeadlineSeconds = 1320' \
  | kubectl create -f -
# wait for the "watching N roles" log line, then
vault write -f database/rotate-role/pg-verify-probe
```

`pg-verify-probe` and `mysql-verify-probe` exist for this: only the verify
Jobs use them.

## When an alert fires

- **`DbAuthFailuresAfterRotation` for user X.** Find the role (`pg-<x>` with
  `_` turned into `-`) and compare `vault read database/static-roles/<role>`
  (`last_vault_rotation`) with `kubectl -n <ns> get externalsecret <es> -o
  jsonpath='{.status.refreshTime}'`. If the ExternalSecret is older, force it:
  `kubectl -n <ns> annotate externalsecret <es> force-sync=$(date +%s) --overwrite`.
  If the Secret is current but the app still fails, the pod has not restarted:
  check its Reloader opt-in, then `kubectl -n <ns> rollout restart`.
  On 2026-10-23 woodpecker-server, a StatefulSet, kept its old pod for 10
  minutes after Reloader patched it; see the post-mortem's follow-up note.
- **`DbRotationSyncLagHigh`.** The watcher log names the ExternalSecret that
  did not refresh. Usually ESO itself is unhealthy:
  `kubectl -n external-secrets get pods`, and the ExternalSecret's `Ready`
  condition message.
- **`DbRotationWatcherSilent` or `DbRotationWatcherFailed`.** Read the Job
  log. `vault login: HTTP 403` means the Kubernetes auth role or its binding
  changed; `HTTP 403` on externalsecrets means the ClusterRole did. Rotations
  that day fell back to the 15-minute poll, so check
  `DbAuthFailuresAfterRotation` history for anything that stayed broken.

## Rotating the admin passwords by hand

Vault rotates only the static roles. The admin logins below change only when
someone rotates them, and each lives in more places than its name suggests.
Find every copy by value before you start: walk Vault KV and the cluster
Secrets with a containment check, and never print the value.

- **Postgres `postgres` superuser** (`secret/vault#dbaas_postgresql_root_password`).
  CNPG sets this password from the Secret `dbaas/pg-superuser`. A dbaas
  provisioner creates that Secret once and Terraform does not manage it.
  Put the new value in its `password` key. The Secret carries the label
  `cnpg.io/reload=true`, so CNPG applies the change at once; without the
  label CNPG applies it at some later reconcile, and Vault breaks then.
  Next, write the value to Vault and apply only the connection:
  `scripts/tg apply -target=vault_database_secret_backend_connection.postgresql`
  in `stacks/vault`. Vault checks the connection when it writes it.
- **Postgres `root` role** (`secret/platform#dbaas_postgresql_root_password`,
  with copies in `secret/viktor`, `claude-memory`, `goldmane-edge-aggregator`,
  `trading-bot` and `woodpecker` as `dbaas_root_password`). Run `ALTER ROLE
  root PASSWORD '<SCRAM verifier>'` as `postgres`, write every copy, then
  apply claude-memory, goldmane-edge-aggregator, linkwarden, monitoring,
  technitium and uptime-kuma. The db-init Jobs in three of them log in as root.
- **MySQL `root`** (`secret/vault#dbaas_root_password`, with copies in
  `secret/platform`, `secret/viktor` and `secret/broker-sync#finance_db_password`).
  Use MySQL's dual passwords so that no client breaks: `ALTER USER
  'root'@'%' IDENTIFIED BY '<new>' RETAIN CURRENT PASSWORD` (and the same for
  `'root'@'localhost'`), write every copy, apply `dbaas` and the
  `vault_database_secret_backend_connection.mysql` target, then `ALTER USER
  ... DISCARD OLD PASSWORD`. The dbaas provisioners log in with the pod's
  `MYSQL_ROOT_PASSWORD` environment value, which changes only when
  `mysql-v26-0` restarts. Until that restart, a provisioner run fails.
