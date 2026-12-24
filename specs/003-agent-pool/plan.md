# Implementation Plan: Agent pool

**Branch**: `wizard/agent-pool` | **Date**: 2026-12-21 | **Spec**: [spec.md](./spec.md)

## Summary

CLIProxyAPI runs in the cluster as the **Pool** and holds the **Agent subscriptions**. Devvm users are switched one at a time by a roster flag, which points Claude Code and pi at the Pool with a per-user **Client key**. In-cluster agents get their key through ESO. A sidecar copies every usage record into ClickHouse, prices it at list price and serves Prometheus counters; recording rules and an info alert simulate Pro, Max and Ultra limits, and a Grafana dashboard with a plan dropdown reads the priced rows from ClickHouse, which also hold each user's pre-Pool usage from the session store (limits.*).

## Technical Context

**Language/Version**: HCL (OpenTofu via Terragrunt), Python 3 stdlib (collector, backup, client helper), bash (provisioner)

**Primary Dependencies**: CLIProxyAPI v8 (`docker.io/eceasy/cli-proxy-api`), ESO, ClickHouse (stacks/claude-sessions), Prometheus and Grafana (stacks/monitoring)

**Storage**: PVC `agent-pool-data-encrypted` for stored sign-ins; Vault `secret/agent-pool` (keys, setup-token), `secret/agent-pool-auths` (backup); ClickHouse `claude.pool_requests`

**Testing**: `python3 -m unittest stacks/agent-pool/files/*_test.py`; `cd scripts/workstation && python3 -m pytest test_agent_pool_client.py test_roster_engine.py`; `bash scripts/test-t3-provision-agent-pool.sh`. Live checks per stage on new sessions in each harness.

**Constraints**: A switch never makes a user re-send: idle terminal sessions are restarted on the same conversation (switch.no-notice). The management API is never reachable without Authentik or from outside the fence (ops.fenced). No secret reaches the usage table (usage.no-secret).

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| Terraform only | The stack, the Vault role and the ClickHouse user are Terraform. Agent subscriptions are runtime state by decision (ADR-0052), backed up to Vault. |
| devvm through Ansible or the provisioner | Per-user settings are written by `t3-provision-users` from the roster. |
| No secrets in commits | Keys and tokens live in Vault; the stack renders them through ESO. |
| Docs change with the system | `docs/architecture/agent-pool.md`, ADR-0052, `multi-tenancy.md`, the auth runbook, the backup docs and the service catalog change in the same commits. |
| Test first | The collector, the backup helper, the client helper, the roster flag and the provisioner step each got tests before their code. |

## Stages

| # | Stage | Done when |
|---|---|---|
| 1 | `stacks/agent-pool`, Vault role, `claude.pool_requests`, `pool_writer` | 401 without a key, an answer with one, the row in ClickHouse, the fence refuses an unlisted namespace |
| 2 | wizard: roster `agent_pool: true` | new Claude Code CLI, T3 and pi sessions answer through the Pool and show as `wizard` |
| 3 | emo, ivanpetrov | the same, as each user |
| 4 | claude-agent-service, t3-afk, trading-bot | a job of each shows in `claude.pool_requests` under its name |
| 5 | Codex | held for Viktor's decision: both challengers found the Codex move risky (rotating refresh token, the management key on the devvm, no rollback) |
| 6 | Simulated plan limits: cache split, list price and rate-limit headers in `claude.pool_requests`; collector `/metrics`; `Agent pool` rule group; `agent-pool-limits` dashboard | a live request's row carries its list price, `agent_pool_list_usd_total` matches the table's sum, the dashboard plan dropdown lists every configured plan, the alert rule evaluates |
| 7 | Attribution: session id, User-Agent and program per row; spend per user and project; `os.user` kept in lobby restarts and T3 | the dashboard shows emo's and wizard's spend per project and program; `claude_code_*` series from a restarted lobby session carry `os_user` |
| 8 | **Fallback proxy** (story 7): `scripts/workstation/agent_pool_fallback.py` with tests, `scripts/agent-pool-fallback@.service` installed by `playbooks/devvm.yml`, the provisioner enables it and points clients at it (fallback.clients), the alert rules (fallback.alert, fallback.canary) and the daily canary timer | outcome.fallback-works on a proxy pointed at a refused **Pool** URL, then outcome.fallback-overhead against the live **Pool**, for wizard, then emo and ivanpetrov |

## Project Structure

```text
stacks/agent-pool/main.tf                 the Pool, collector sidecar, backup CronJob, ingresses, NetworkPolicy
stacks/agent-pool/files/collector.py      usage queue -> ClickHouse, list price, /metrics
stacks/agent-pool/files/pool_auths.py     sign-in backup and restore
stacks/vault/agent_pool.tf                backup job's Vault role
stacks/claude-sessions/files/schema.sql   claude.pool_requests
scripts/workstation/agent_pool_client.py  per-user Claude Code and pi settings
scripts/t3-provision-users.sh             install_agent_pool
scripts/workstation/agent_pool_fallback.py  per-user Fallback proxy (story 7)
scripts/agent-pool-fallback@.service      its unit, installed by playbooks/devvm.yml
stacks/monitoring/.../prometheus_chart_values.tpl   Agent pool recording rules, AgentPoolPlanLimit
stacks/monitoring/.../dashboards/agent-pool-limits.json   the plan dropdown dashboard
```
