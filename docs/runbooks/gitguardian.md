# GitGuardian incidents

GitGuardian scans Viktor's GitHub repos for committed secrets. The alert fixer closes each new incident. Viktor sees only live secrets, as a T3 thread.

## How it works

```
GitGuardian API --hourly, :23--> gitguardian task, Loop in the Pushgateway pod (monitoring) --PUT localhost--> Pushgateway
Prometheus: gitguardian_incident_open{incident_id} > 0 --> GitGuardianIncidentOpen, one instance per incident
alert fixer --> alert-fixer agent run --> ignore or resolve through the API, or stuck --> T3 thread
```

| Part | Where |
|---|---|
| Poller and tests | `stacks/monitoring/modules/monitoring/gitguardian.py`, `gitguardian_test.py` |
| Loop task, ConfigMap | `stacks/monitoring/modules/monitoring/gitguardian.tf`: the `gitguardian` task of the Loop in the `prometheus-prometheus-pushgateway` pod (`docs/agents/loops.md`) |
| Token | Vault `secret/gitguardian` property `api_token`, ExternalSecret `gitguardian` in `monitoring` |
| Alerts | `GitGuardianIncidentOpen`, `GitGuardianPollStale`, group `GitGuardian` in `stacks/monitoring/modules/monitoring/alert_rules/gitguardian.yaml` |
| Agent rules | `.claude/agents/alert-fixer.md`, section "GitGuardian incidents" |

The token is a personal access token on the free plan, with scopes `incidents:read` and `incidents:write`. The free plan has no service accounts. The limit is 50 requests a minute. A poll makes one request per status and one more per 100 open incidents. The token cannot read `/v1/sources` (403), because it has no `sources:read` scope.

The poller makes one attempt per run. A 401, 403 or 429 fails the run, and the next run starts an hour later. It ran every 15 minutes until 2026-12-28; GitGuardian's own e-mail tells Viktor about a new incident, so the hourly poll only feeds the alert fixer. `GitGuardianPollStale` fires after 3 hours without a successful run. It reads at most 20 pages of 100 incidents per status. A larger backlog fails the run, and `GitGuardianPollStale` fires.

## What the agent does with an incident

| Incident | API call |
|---|---|
| Test fixture, placeholder, doc example, upstream code in a fork | `POST /v1/incidents/secrets/<id>/ignore`, `ignore_reason` `test_credential` or `false_positive` |
| Real credential that is no longer live | `POST /v1/incidents/secrets/<id>/resolve`, `{"secret_revoked": true}` |
| Live credential | none: verdict `stuck`, T3 thread for Viktor |

A `stuck` verdict escalates the alertname. The alert fixer does not queue an escalated alertname again, so new incidents wait until the escalated one is closed.

## Alerts

| Alert | Check |
|---|---|
| `GitGuardianIncidentOpen` | `homelab metrics query 'gitguardian_incident_open'`, then the incident at `https://dashboard.gitguardian.com` |
| `GitGuardianPollStale` | `kubectl -n monitoring logs deploy/prometheus-prometheus-pushgateway -c loop \| grep -A5 'LOOP_TASK=gitguardian '`. To run it now: `kubectl -n monitoring exec deploy/prometheus-prometheus-pushgateway -c loop -- python3 /scripts/gitguardian.py`. A 401 or 403: create a new token with both scopes and replace `secret/gitguardian` `api_token`. ESO copies it within an hour. |

## Reopen something the agent closed

`POST /v1/incidents/secrets/<id>/reopen` with the token, or **Reopen** on the incident in the dashboard. The incident fires again at the next poll.
