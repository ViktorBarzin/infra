# Infra CI is red (InfraCIRed, InfraCIScheduledRunMissing)

Infra applies in an hourly **Scheduled run** (ADR-0064). `InfraCIRed` fires when those runs fail or a stack stays pending; `InfraCIScheduledRunMissing` fires when no run finishes at all. While either fires, master is not fully applied to the cluster.

## How it works

```
cron ci-scheduled (Woodpecker repo 1, 0 * * * *) --> .woodpecker/default.yml
  --after the marker save: PUT /metrics/job/infra-ci-pending--> Pushgateway
  --end of the apply step, or a skip: PUT /metrics/job/infra-ci-status (green)--> Pushgateway
  --notify-failure step: POST /metrics/job/infra-ci-status (red)--> Pushgateway
Pushgateway --> Prometheus group "Infra CI"
```

- Woodpecker repo 1 is the GitHub registration of this repo, where the cron lives (`docs/architecture/ci-cd.md`, "Scheduled runs and Run now"). The cron is kept by the `vault-woodpecker-sync` job (`local.woodpecker_crons`, `stacks/woodpecker/main.tf`).
- Each Scheduled run reports its own outcome with `scripts/ci-run status green|red` (job `infra-ci-status`). A Run now reports nothing. Until 2026-12-28 the CronJob `infra-ci-status` (namespace `ci-pipeline-health`) read the same facts from the Woodpecker API every 30 minutes, 48 pods a day.

| Metric | Meaning |
|---|---|
| `infra_ci_red_streak` | Scheduled runs in a row that ended red. A green run (the end of its apply step) sets 0; a red one (its `notify-failure` step) adds 1 to the value it reads back from the Pushgateway. A run that skipped (apply lock held, Maintenance window) is green. |
| `infra_ci_last_success_timestamp_seconds` | When the newest green run finished. A red run leaves it. |
| `infra_ci_newest_red_pipeline` | Number of the newest red run, 0 after a green one. |
| `infra_ci_last_finished_timestamp_seconds` | When the newest run reported, green or red. |

- A run that is killed (the 120-minute timeout, a server restart, a person) or fails at lint time runs no step that reports, so its last finish ages and `InfraCIScheduledRunMissing` fires after 2 h. Before 2026-12-28 a killed run counted as red.
- Each run pushes, from the marker `woodpecker/infra-last-applied` (`scripts/ci-apply-marker metrics`): `ci_pending_stacks` and `ci_oldest_pending_seconds`, the age of the oldest stack still pending since it first failed.
- `InfraCIRed` (critical): streak >= 2, or a stack pending for over 2 h, for 5m.
- `InfraCIScheduledRunMissing` (critical): no run reported a finish for 2 h, or the series is missing, for 10m. It is also the dead-man of the reports.
- Tests: `scripts/ci-run.test.sh` ("status": the reports), `tests/infra-ci-status.test.sh` (`promtool` on the rule group, shellcheck on the daily sweep).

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
| `.errors` is not empty, no workflows | Lint or config error. Nothing ran. | Fix the `.woodpecker/*.yml` file or the repo setting named in the message. Woodpecker lints every file in `.woodpecker/` on every pipeline. Repo settings are not in Terraform: `docs/architecture/ci-cd.md`, "Minutes gate and homelab runner". |
| `could not load config from forge` | The config fetch from GitHub failed (repo 1 reads its config there). | The next hour retries; a GitHub outage clears by itself. Start one now with `homelab ci run`. |
| A step failed, `=== FAILED STACKS` in the log | A stack apply failed. It stays in `pending` and every later run applies it again; Slack named it once, in the run where it first failed. | Read the step log: `GET /api/repos/1/logs/<n>/<step id>`, where the step id is `.workflows[].children[].id`. Fix the stack and land the fix; the next run applies it. |
| Green runs, but `pending` keeps a stack and `ci_oldest_pending_seconds` grows | Same as above: the run is red only while that stack fails. | As above. |
| `killed` (seen through `InfraCIScheduledRunMissing`, since a killed run reports nothing) | It ran out the 120-minute timeout, the Woodpecker server restarted, or someone stopped it. Nothing is lost: the marker moves only at the end, so the next run applies the range again. | Read the step log for the stack that hung. |

3. While CI is red, apply by hand from the main checkout (`homelab tf apply <stack>`) for anything urgent, and commit as usual. A manual apply does not move the marker; the next run repeats it, which changes nothing.

## When InfraCIScheduledRunMissing fires

1. Is the cron there and enabled? `curl -s -H "Authorization: Bearer $(vault kv get -field=woodpecker_api_token secret/ci/global)" https://ci.viktorbarzin.me/api/repos/1/cron` must list `ci-scheduled` with `enabled: true` and a `next_exec` in the next hour. If not, run the sync now: `kubectl -n woodpecker create job --from=cronjob/vault-woodpecker-sync vws-now`.
2. Was the cron patched just before its slot? A `PATCH` to the cron resets `next_exec` to the next slot after now, so a slot whose run never appeared, right after something changed the cron, was skipped by that change. The sync patches only a cron that differs from `local.woodpecker_crons`.
3. Is a run stuck? The newest repo-1 pipelines with `event: cron`. A run holding the apply lock makes every later one skip: `kubectl -n woodpecker get cm infra-apply-lock -o yaml` names the holder's pod. A lock whose pod is gone is taken over by the next run.
4. Is a Maintenance window open? The runs skip green while one is and still report, so this alert does not fire for a window.
5. Did the runs finish but not report? The apply step log ends with `[ci-run] status: green`, or `[ci-run] WARN: could not report this run to the Pushgateway`. Read what the Pushgateway holds: `curl -s http://<any node>:30091/metrics | grep '^infra_ci_'`.

## Who hears about it

Like every alert, it reaches the people who chose it at https://notify.viktorbarzin.me/a/InfraCIRed (`docs/runbooks/notify-pipe.md`). A critical alert that reaches nobody still posts one line to #alerts.
