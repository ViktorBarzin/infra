# Implementation Plan: Session viewer

**Branch**: `wizard/langfuse` | **Date**: 2026-12-23 | **Spec**: [spec.md](./spec.md)

## Summary

Langfuse v4 runs in a new stack `stacks/langfuse` from the official Helm chart with every store external. It uses a `langfuse` database and user on the **Session store**'s ClickHouse server (store.shared-server), a `langfuse` database on the shared Postgres, a Garage bucket for its event queue, and a small Redis of its own, because the shared Redis evicts keys. The UI is public behind Authentik with Langfuse's own Authentik sign-in; `/api/public` is denied on the public host and served on a second, LAN-only host (access.*). Claude Code runs the Langfuse plugin's hook script from a managed Stop and SessionEnd hook, through a wrapper that reads the user's key file and hands the keys to that process alone; Codex gets a managed Stop hook, and pi installs its Langfuse package per user. A roster flag `session_viewer` writes each user's project keys to 0600 files, never to the `settings.json` env, so a user with no keys sends nothing (sources.per-user-switch). claude-agent-service gets the plugin through mounted managed settings and the Agents organisation's keys (sources.agents). A backfill, also the rebuild path when the viewer's data is lost (US4), replays the last 30 days of Claude Code and Codex transcripts through the same plugins, under the ingest's disk limit (backfill.*).

## Technical Context

**Language/Version**: HCL (OpenTofu via Terragrunt), Ansible YAML, bash (provisioner), Python 3 stdlib (per-user client helper, backfill driver)

**Primary Dependencies**: Langfuse v4.104 (chart `langfuse/langfuse` 2.4.x), langfuse/Claude-Observability-Plugin 1.2.x, langfuse/codex-observability-plugin 0.4.x, @langfuse/pi-observability-plugin 0.1.x, Valkey 8 or Redis 8, existing ClickHouse 26.11, CNPG Postgres 18.6, Garage 2.6, Authentik

**Storage**: ClickHouse `langfuse` database (in the session store's nightly snapshot, store.backed-up); Postgres `langfuse` (CNPG backups); Garage bucket `langfuse` (event queue); Vault `secret/langfuse` (salt, encryption key, init keys, per-organisation project keys), `secret/claude-sessions#langfuse_password`, `secret/generated/langfuse/oidc`, `secret/garage-apps/langfuse`

**Testing**: `python3 -m pytest scripts/workstation/test_session_viewer_client.py test_roster_engine.py`; `bash scripts/test-t3-provision-session-viewer.sh`; backfill driver unit test on fixtures. Live checks per stage below.

**Constraints**: Shared ClickHouse memory: limit 4 Gi to 6 Gi, `max_server_memory_usage` 3.4 GB to 5.2 GB; node5 has 5.6 GiB of request headroom. Disk reads on the devvm stay under `IOReadIOPSMax 60` (backfill.disk-limit). No enterprise licence (cost.zero-spend): organisations, their keys and invitations are made in the UI once.

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| Declared state only | The stack, ClickHouse user, Postgres database, Garage bucket, Authentik app, ingresses, alert and the devvm plugin settings are Terraform or Ansible. Organisations, memberships and project keys are Langfuse runtime state made once in its UI, recorded in Vault and the runbook, like the **Pool**'s **Agent subscriptions** (ADR-0052). |
| Public repo | Keys and passwords live in Vault; the commit names the paths. |
| Docs move with the system | `docs/architecture/session-viewer.md` (new), `claude-session-store.md`, `databases.md`, the service catalog, `agent-pool.md` (Grafana scope) and a runbook for organisations and the backfill change in the same commits. ADR-0057 records why Langfuse shares the server and is a copy. |
| Test first | The per-user client helper, the roster flag, the provisioner step and the backfill driver get tests first. |
| Budget outside calls | The backfill counts sessions before it sends and stops at the first 401, 403 or 429. |

## Stages

| # | Stage | Done when |
|---|---|---|
| 1 | Stores: ClickHouse `langfuse` database and user, memory raise; Postgres database and rotating role; Garage bucket; Valkey in `langfuse` | the `langfuse` user can create a table in `langfuse` and cannot read `claude.lines`; hourly ingest and `homelab netsec sql` still work |
| 2 | `stacks/langfuse`: chart, Authentik app (groups Home Server Admins and T3 Users), public UI host with `/api/public` denied, LAN-only intake host, internal monitor, down alert | Viktor signs in through Authentik; `/api/public/health` answers on the intake host and is refused on the public host from outside |
| 3 | Organisations: wizard (headless init), emo, ivanpetrov, Agents; project keys into Vault; invitations for emo and ivanpetrov | each organisation has one project and keys in Vault |
| 4 | devvm: plugin checkout at a pinned commit, managed Claude Code hooks running `/usr/local/libexec/langfuse/claude-hook` (keys from `~/.claude/langfuse.json`, the plugin run on a pre-built Python environment), Codex managed hook run from `$HOME`, roster flag `session_viewer`, provisioner step writing each user's key files and pi package | a new Claude Code, pi and Codex session of wizard appears within 2 minutes; emo's appears only in his organisation |
| 5 | claude-agent-service: managed settings ConfigMap, keys from Vault, uv in the image | a fixer job's session appears in Agents |
| 6 | Backfill: driver reads `(os_user, session_id, file)` for the last 30 days from the **Session store**, replays each file through the plugin as its user under `systemd-run -p IOReadIOPSMax=...` | session counts match within 2% (outcome.complete-30-days); a second run adds nothing |

## Project Structure

```text
stacks/langfuse/main.tf                     namespace, chart, Valkey, ingresses, deny route, ExternalSecrets
stacks/langfuse/authentik.tf                OAuth2 provider, application, group bindings
stacks/claude-sessions/files/users.xml      langfuse user and profile
stacks/claude-sessions/files/config.xml     max_server_memory_usage
stacks/claude-sessions/main.tf              memory limit, LANGFUSE_PASSWORD env
stacks/dbaas/modules/dbaas/app_databases.tf langfuse database
stacks/vault/app_db_roles.tf                langfuse rotating role
stacks/garage/main.tf                       langfuse bucket
stacks/claude-agent-service/                managed settings ConfigMap, Langfuse env
stacks/monitoring/.../prometheus_chart_values.tpl   LangfuseDown
scripts/workstation/agent-hooks/hooks.json  managed Claude Code Stop and SessionEnd hooks, Codex Stop hook
playbooks/files/devvm/langfuse-claude-hook  Claude Code hook wrapper: key file, clean env, pre-built environment
playbooks/devvm.yml                         uv, plugin checkouts, the hook environment, the wrapper at /usr/local/libexec/langfuse/claude-hook
scripts/workstation/roster.yaml, roster_engine.py   session_viewer flag
scripts/workstation/session_viewer_client.py         per-user keys for Claude Code, pi, Codex
scripts/t3-provision-users.sh               install_session_viewer
scripts/session-viewer/backfill.py          replay of the last N days; the rebuild path
```
