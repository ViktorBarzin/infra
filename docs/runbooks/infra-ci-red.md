# Infra CI is red (InfraCIRed, InfraCIScheduledRunMissing)

Infra applies in an hourly **Scheduled run** (ADR-0064). `InfraCIRed` fires when those runs fail or a stack stays pending; `InfraCIScheduledRunMissing` fires when no run finishes at all. While either fires, master is not fully applied to the cluster.

## How it works

```
cron ci-scheduled (Woodpecker repo 1, 7 * * * *) --> .woodpecker/default.yml
  --after the marker save: PUT /metrics/job/infra-ci-pending--> Pushgateway
CronJob infra-ci-status (ns ci-pipeline-health, */30)
  --GET /api/repos/1/pipelines?branch=master&event=cron--> woodpecker-server (in-cluster)
  --PUT /metrics/job/infra-ci-status--> Pushgateway --> Prometheus group "Infra CI"
```

- Woodpecker repo 1 is the GitHub registration of this repo, where the cron lives (`docs/architecture/ci-cd.md`, "Scheduled runs and Run now"). The cron is kept by the `vault-woodpecker-sync` job (`local.woodpecker_crons`, `stacks/woodpecker/main.tf`).
- The poller is `stacks/ci-pipeline-health/files/infra_ci_status.py`. It reads the newest runs of the cron `ci-scheduled` and pushes:

| Metric | Meaning |
|---|---|
| `infra_ci_red_streak` | Newest finished runs in a row that ended `error`, `failure` or `killed`. `running` and `pending` count neither way. A run that skipped (apply lock held, Maintenance window) is green. |
| `infra_ci_last_success_timestamp_seconds` | When the newest successful run finished. 0 when none is in the window. |
| `infra_ci_newest_red_pipeline` | Number of the newest red run, 0 when the streak is 0. |
| `infra_ci_last_finished_timestamp_seconds` | When the newest run finished, any status. 0 when none is in the window. |
| `infra_ci_status_last_run_timestamp_seconds` | Heartbeat: the poller read Woodpecker and pushed. |

- Each run pushes, from the marker `woodpecker/infra-last-applied` (`scripts/ci-apply-marker metrics`): `ci_pending_stacks` and `ci_oldest_pending_seconds`, the age of the oldest stack still pending since it first failed.
- `InfraCIRed` (critical): streak >= 2, or a stack pending for over 2 h, for 5m.
- `InfraCIScheduledRunMissing` (critical): no run finished for 2 h, for 10m.
- `InfraCIStatusStale` (warning): no heartbeat for 90m, for 10m, or no series at all. The other two are blind while it fires.
- Tests: `tests/infra-ci-status.test.sh` (the poller, `promtool` on the rule group, shellcheck on the daily sweep).

Why it exists: from 2026-11-26 12:08, every infra pipeline ended `error` at lint time ("Insufficient trust level to use privileged mode", infra#226). A lint error creates no steps, so `default.yml`'s `notify-failure` step never ran, and nothing applied for a day before anyone noticed.

## When InfraCIRed fires

1. See what is pending and read the newest red run. The alert names its number.

   ```sh
   kubectl -n woodpecker get cm infra-last-applied -o yaml
   curl -s https://ci.viktorbarzin.me/api/repos/1/pipelines/<n> | python3 -c 'import json,sys; d=json.loads(sys.stdin.read(), strict=False); print(d["status"], d["errors"]); print([s["name"]+":"+s["state"] for w in d.get("workflows") or [] for s in w.get("children") or []])'
   ```

   GETs need no token. The JSON can hold raw control characters, so parse it with `strict=False`.

2. Match what you see:

| What `.errors`, the steps and the marker show | Meaning | Next step |
|---|---|---|
| `.errors` is not empty, no workflows | Lint or config error. Nothing ran. | Fix the `.woodpecker/*.yml` file or the repo setting named in the message. Woodpecker lints every file in `.woodpecker/` on every pipeline. Repo settings are not in Terraform: `docs/architecture/ci-cd.md`, "Routing builds through Woodpecker". |
| `could not load config from forge` | The config fetch from GitHub failed (repo 1 reads its config there). | The next hour retries; a GitHub outage clears by itself. Start one now with `homelab ci run`. |
| A step failed, `=== FAILED STACKS` in the log | A stack apply failed. It stays in `pending` and every later run applies it again; Slack named it once, in the run where it first failed. | Read the step log: `GET /api/repos/1/logs/<n>/<step id>`, where the step id is `.workflows[].children[].id`. Fix the stack and land the fix; the next run applies it. |
| Green runs, but `pending` keeps a stack and `ci_oldest_pending_seconds` grows | Same as above: the run is red only while that stack fails. | As above. |
| `killed` | It ran out the 120-minute timeout, the Woodpecker server restarted, or someone stopped it. Nothing is lost: the marker moves only at the end, so the next run applies the range again. | Read the step log for the stack that hung. |

3. While CI is red, apply by hand from the main checkout (`homelab tf apply <stack>`) for anything urgent, and commit as usual. A manual apply does not move the marker; the next run repeats it, which changes nothing.

## When InfraCIScheduledRunMissing fires

1. Is the cron there and enabled? `curl -s -H "Authorization: Bearer $(vault kv get -field=woodpecker_api_token secret/ci/global)" https://ci.viktorbarzin.me/api/repos/1/cron` must list `ci-scheduled` with `enabled: true` and a `next_exec` in the next hour. If not, run the sync now: `kubectl -n woodpecker create job --from=cronjob/vault-woodpecker-sync vws-now`.
2. Is a run stuck? The newest repo-1 pipelines with `event: cron`. A run holding the apply lock makes every later one skip: `kubectl -n woodpecker get cm infra-apply-lock -o yaml` names the holder's pod. A lock whose pod is gone is taken over by the next run.
3. Is a Maintenance window open? The runs skip green while one is, but the poller still sees them finish, so this alert does not fire for a window.

## When InfraCIStatusStale fires

```sh
kubectl -n ci-pipeline-health get jobs -l app=infra-ci-status
kubectl -n ci-pipeline-health logs job/<latest>
```

A failed run prints one line naming the error and pushes nothing. It reads `http://woodpecker-server.woodpecker.svc.cluster.local/api`, so `WoodpeckerDown` is the first thing to check. The Woodpecker token comes from Vault `secret/ci/global` `woodpecker_api_token` through the ExternalSecret `ci-pipeline-health-creds`.

## Who hears about it

Like every alert, it reaches the people who chose it at https://notify.viktorbarzin.me/a/InfraCIRed (`docs/runbooks/notify-pipe.md`). A critical alert that reaches nobody still posts one line to #alerts.
