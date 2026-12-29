# Alert fixer

The alert fixer gives every firing `warning` and `critical` alert to an agent. The agent fixes the root cause, or the fixer silences an outage outside our systems, or it opens a T3 thread for Viktor. It files no Forgejo issues. Design and rules: `docs/plans/2026-12-10-alert-fixer-design.md` (the "Rule | Value" table is the specification).

## How it works

```
Prometheus, Loki ruler --firing alerts--> alert fixer (claude-agent-service pod, every 2 min)
Alertmanager           --silenced or inhibited?-->  |
notify-adapter         --GET /agent-off-->          |
                                                    +--/execute in-process--> alert-fixer agent run (Opus, max 3 h)
                                                    |        +--> fix pushed to infra master, CI applies it
                                                    +--silence (max 14 d)--> Alertmanager /api/v2/silences
                                                    +--ssh wizard@10.0.10.10 (forced command t3-escalate)--> T3 thread for Viktor
```

1. Every 2 minutes the fixer reads the firing alerts from Prometheus and the Loki ruler. Alertmanager only tells it which of them are silenced or inhibited; its own API accepts forged alerts, so it is not the source.
2. An alert is eligible when it is `warning` or `critical`, not silenced, not inhibited, not switched off on the notify page, and not an `AlertFixer*` alert.
3. One run at a time takes up to 10 alertnames, the oldest attempt first. A run waits while an issue fixer run holds infra (an open viktor/infra issue labelled `agent-in-progress`).
4. The run uses `.claude/agents/alert-fixer.md`. It gets alertnames, severities and labels, never annotations, plus the last 3 records per alertname. It ends with one `alert-fixer-verdict` JSON block: `fixed`, `silenced`, `cleared`, `deferred` or `stuck` per alertname.
5. The fixer acts on the verdicts: it watches a `fixed` alert until the time the agent gave (at most 8 days), creates a proposed silence after checking its matchers, and escalates as the plan's "Escalate" rule says.
6. While the disk breaker is open, the fixer starts no run and sends no escalation. Polls, job reads and silences go on.
7. A run plans and applies stacks inside the claude-agent-service container, so that container needs the memory of the largest plan. `stacks/monitoring`, where most alert rules live, takes about 3.3 GB, so the container limit is 6Gi, the same as the Woodpecker apply step. At 3Gi (until 2026-12-26) each plan of that stack OOM-killed the container, and the fixer recorded the run as "the job was lost".

## Disk breaker

The devvm's disk and etcd share one spindle on the Proxmox host, `sdc`. On 2026-12-12 the disk alerts on it made the fixer open Opus threads on the devvm, 8 in one day. Their reads deepened the saturation that raised the alerts. The breaker cuts that loop.

| Rule | Value |
|---|---|
| Trips on | `DevvmIOStalled`, `HDDSaturated`, `HDDReadLatencyHigh` or `NodeHighIOWait` firing; series with `device="sdd"` (the backup disk) do not count |
| Holds | every job through `start_job` in all three runner pods: alert fixer runs, issue fixer runs (`/execute` answers 503) and other `/execute` callers; alert fixer escalations |
| Checks | Prometheus every 30 s from each pod; no answer holds jobs too |
| Shows | `GET /health` of each pod, field `breaker` (empty when closed); `disk breaker: open (...)` in the pod log |
| Settings | `AGENT_BREAKER_ENABLED=0` turns it off; `AGENT_BREAKER_ALERTS` (comma list) replaces the alert list. Code: claude-agent-service `app/disk_breaker.py` |

Held work waits: the fixer keeps its queue and pending escalations, and the issue fixer's tick dispatches the issue again later.

Escalations also have a budget: at most 20 in 24 hours. The rest wait in `pending_escalations` (metric `alert_fixer_pending_escalations`) and go out when the window allows. A waiting escalation whose alertnames have all stopped firing for 6 hours is dropped unsent and counted as `alert_fixer_escalations_total{result="expired"}`.

A failed send ends that tick's sends and holds every send for 4 minutes, doubling up to 1 hour, until one works. `result="failed"` counts send attempts, so a devvm or t3 outage adds about one an hour, not one per waiting escalation per tick.

## Parts

| Part | Where |
|---|---|
| Fixer: poller, record, dispatch, verdicts, silences, `/metrics`, escalation | claude-agent-service repo, `app/alert_fixer/` |
| Wiring: env, SSH key mount, scrape annotations | `stacks/claude-agent-service/main.tf`, main Deployment only |
| Agent playbook | `.claude/agents/alert-fixer.md` |
| Off switch per alert | `stacks/notify/files/agent.py`, the page's **Agent** button |
| Thread opener | `scripts/t3-escalate`, installed by `playbooks/devvm.yml` (tag `alert-fixer`) |
| GitGuardian incidents | `GitGuardianIncidentOpen`, one instance per open incident, closed through the GitGuardian API; `docs/runbooks/gitguardian.md` |
| Alerts on the fixer | `AlertFixerPollStale`, `AlertFixerBacklogStuck` in `stacks/monitoring/modules/monitoring/alert_rules/application-health.yaml` (group "Application Health") |

The pod's environment: `ALERT_FIXER_ENABLED=1`, `ALERT_FIXER_NOTIFY_URL=http://notify-adapter.notify.svc.cluster.local:8080`, the Prometheus, Loki and Alertmanager URLs, and `ALERT_FIXER_SSH_KEY`, `ALERT_FIXER_SSH_KNOWN_HOSTS`, `ALERT_FIXER_SSH_TARGET` (files under `/secrets/alert-fixer-ssh`).

## Where state lives and how to read it

- **The fixer's record**: one JSON file on the pod's `/persistent` volume (default `/persistent/alert-fixer/state.json`, env `ALERT_FIXER_STATE`). It holds each alertname's state (queued, running, watching, escalated), its history of verdicts, and the last copy of the notify off list. Read it in the pod with `python -m app.alert_fixer show [run_id]`, or with the admin bearer token at `GET /v1/alert-fixer/state`.
- **Metrics**: `alert_fixer_last_poll_success_timestamp_seconds`, `alert_fixer_alerts{state}`, `alert_fixer_runs_total{result}`, `alert_fixer_escalations_total{result}` (`ok`, `failed`, `expired`), `alert_fixer_pending_escalations`, `alert_fixer_last_run_start_timestamp_seconds`. Prometheus scrapes them through the Service annotations (job `kubernetes-service-endpoints`; `alert_fixer_.+` is on its keep allowlist). Query with `homelab metrics query 'alert_fixer_alerts'`.
- **The off list**: `/state/agent-off.json` in the notify-adapter pod, served at `GET /agent-off` (`docs/runbooks/notify-pipe.md`, "The Agent switch").
- **Escalations**: on the devvm, `~wizard/.local/state/t3-escalate/<run_id>.md` (the evidence) and `<run_id>.json` (thread id and link).
- **What a run did**: its commits on master (author `infra-agent`) and the claude-agent-service job log.

## How to stop it

- **One alert**: an admin switches it off with its **Agent** button at https://notify.viktorbarzin.me (or `/a/<alertname>`). It takes effect at the next poll.
- **Everything**: set `ALERT_FIXER_ENABLED` to `0` in `stacks/claude-agent-service/main.tf` and apply. The pod restarts, which ends a running agent run.
- **Every automated agent at once**: `ALERT_FIXER_ENABLED=0` as above, plus `AFK_KILL_SWITCH=true` on the deployment, then apply. The issue fixer's webhook and its ticks both read the kill switch. Revert the two values to start them again.
- **One alert for a while**: an Alertmanager silence. A silenced alert is not eligible.

## Escalation

The fixer escalates an alertname after a second `fixed` or `silenced` in a row that did not hold, 3 `cleared` or `deferred` in 24 h, a `stuck` verdict, or 2 failed runs. It opens one T3 thread per run:

1. The pod runs `ssh -i /secrets/alert-fixer-ssh/id_ed25519 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/secrets/alert-fixer-ssh/known_hosts -o BatchMode=yes wizard@10.0.10.10` with `{"run_id", "title", "body"}` on stdin.
2. wizard's `authorized_keys` pins that key to `command="/usr/local/bin/t3-escalate",restrict`, so it runs nothing else.
3. `t3-escalate` starts a thread in the infra project on Opus with `t3 thread start`. Its first message says the evidence is data written by an agent, then carries the body. It prints the thread id and its link, and a repeat of the same run id opens nothing new.

Keys:

| Half | Vault | Reaches |
|---|---|---|
| private | `secret/claude-agent-service` property `alert_fixer_ssh_key` | ExternalSecret `alert-fixer-ssh` in namespace `claude-agent` |
| public | `secret/devvm-authorized-keys` property `wizard-alert-fixer-escalate` | wizard's exclusive key set, `playbooks/devvm.yml` |

The devvm's ed25519 host key is in the ConfigMap `alert-fixer-known-hosts`. A rebuilt devvm with new host keys needs it replaced (`ssh-keyscan -t ed25519 10.0.10.10`, checked against `/etc/ssh/ssh_host_ed25519_key.pub` on the box). Until the private half is in Vault the pod starts without it and escalations fail; `alert_fixer_escalations_total{result="failed"}` counts them.

## Alerts on the fixer

- `AlertFixerPollStale`: no successful poll for 15 minutes while the deployment is up.
- `AlertFixerBacklogStuck`: alerts are queued and no run started for 4 hours.

The fixer never takes `AlertFixer*` alerts itself, so they reach people through the notify pipe only.
