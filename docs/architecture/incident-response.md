# Contributing to the Infrastructure

Welcome! This doc explains how to report issues, request features, and what happens behind the scenes.

## Quick Links

| What | Where |
|------|-------|
| Report an outage | [File an issue](https://forgejo.viktorbarzin.me/viktor/infra/issues/new) — label it `broken` |
| Request a feature | [File an issue](https://forgejo.viktorbarzin.me/viktor/infra/issues/new) — label it `change` |
| Check service status | [status.viktorbarzin.me](https://status.viktorbarzin.me) |
| View past incidents | [Post-mortems](https://viktorbarzin.github.io/infra/post-mortems/) |
| Uptime dashboard | [uptime.viktorbarzin.me](https://uptime.viktorbarzin.me) |
| Grafana dashboards | [grafana.viktorbarzin.me](https://grafana.viktorbarzin.me) |

---

## Reporting an Outage

If something is broken, [file an issue on Forgejo](https://forgejo.viktorbarzin.me/viktor/infra/issues/new) and add the `broken` label — that is what dispatches the fixer. Include:

- **Which service** is affected
- **What you see** (error message, behavior)
- **What kind of error** (502, timeout, auth, slow, etc.)
- **When it started**
- **Is it just you or others too?**

### What makes a good report

**Good:**
> Nextcloud at nextcloud.viktorbarzin.me returns 502 Bad Gateway since ~14:00 UTC.
> Other services seem fine. Tried incognito — same result.

**Also good (minimal):**
> Home Assistant not loading since this morning

**Not helpful:**
> Nothing works

### What happens after you report

```mermaid
flowchart TD
    A["You file a Forgejo Issue<br/>+ label it 'broken'"] --> B["Forgejo webhook fires<br/>POST /hooks/forgejo<br/>(within seconds)"]
    B --> C{Is the issue<br/>labelled 'paused'?}
    C -->|Yes| D["Fixer skips it<br/>Viktor handles manually"]
    C -->|No| F["Fixer run<br/>starts investigating"]
    F --> G{Is the service<br/>actually down?}
    G -->|"Healthy"| H["Agent posts findings<br/>+ closes issue"]
    G -->|"Down"| I["Agent classifies severity<br/>(SEV1 / SEV2 / SEV3)"]
    I --> J{Can the agent<br/>fix it?}
    J -->|"Yes (confident)"| K["Agent applies fix<br/>+ posts resolution"]
    J -->|"No (complex)"| L["Agent escalates<br/>to Viktor"]
    K --> M["Post-mortem written<br/>+ published"]
    L --> N["Viktor investigates<br/>+ fixes manually"]
    N --> M
    M --> O["Status page updated<br/>at status.viktorbarzin.me"]

    style A fill:#6366f1,color:#fff
    style F fill:#22c55e,color:#fff
    style K fill:#22c55e,color:#fff
    style L fill:#f59e0b,color:#000
    style M fill:#3b82f6,color:#fff
```

### What to expect

| Scenario | Response time | Who handles it |
|----------|--------------|----------------|
| Service is actually healthy | ~5 minutes | Automated agent checks and closes |
| Simple fix (pod restart, config) | ~10 minutes | Automated agent fixes and reports |
| Complex issue (data, architecture) | ~30 min to acknowledge | Fixer investigates, escalates to Viktor |
| Issue labelled `paused` | Manual | Fixer skips it; Viktor handles it directly |

### After resolution

For SEV1 and SEV2 incidents, a **post-mortem** is automatically written documenting:
- What happened and the timeline
- Root cause analysis
- What was done to prevent recurrence

Post-mortems are published at [viktorbarzin.github.io/infra/post-mortems](https://viktorbarzin.github.io/infra/post-mortems/).

---

## Requesting a Feature

Want a new service deployed, a config change, or a new monitor? [File an issue on Forgejo](https://forgejo.viktorbarzin.me/viktor/infra/issues/new) and add the `change` label — it is filed for review rather than dispatching the fixer.

Just describe what you need — be specific.

### What happens after you request

```mermaid
flowchart TD
    A["You file a Forgejo Issue<br/>+ label it 'change'"] --> B["Filed for review<br/>(does not dispatch the fixer)"]
    B --> C["Viktor triages it"]
    C --> F{Is it<br/>straightforward?}
    F -->|"Yes"| G["Implemented<br/>(Terraform + apply)"]
    G --> H["Change commented<br/>on the issue"]
    H --> I["Issue closed"]
    F -->|"No (complex)"| J["Assessment posted:<br/>what's needed, risks, effort"]
    J --> K["Scheduled / discussed<br/>with Viktor"]

    style A fill:#6366f1,color:#fff
    style G fill:#22c55e,color:#fff
    style K fill:#f59e0b,color:#000
```

### Examples of what the agent can do automatically

- Add an Uptime Kuma monitor for a service
- Deploy a known service (Helm chart or standard Terraform stack)
- Change resource limits, replica counts
- Add a DNS record
- Configure an ingress route

### Examples of what gets escalated

- Deploy a completely new/unknown service
- Architecture changes (HA, storage migration)
- Changes to core platform (auth, DNS, ingress, databases)
- Anything involving data migration or secrets

---

## Before Reporting — Self-Service Checks

| Symptom | Quick check |
|---------|-------------|
| Service returns 502/503 | Check [status page](https://status.viktorbarzin.me) — is the service shown as down? |
| Can't login (SSO) | Try incognito window — might be cached auth cookie |
| Slow performance | Check [Grafana](https://grafana.viktorbarzin.me) for node memory/CPU pressure |
| DNS not resolving | Try `nslookup <domain> 10.0.20.201` — if that works, flush your DNS cache |
| VPN not connecting | Check [Headscale admin](https://vpn.viktorbarzin.me) for your device status |

---

## Severity Levels

| Level | Definition | Examples | Response |
|-------|-----------|----------|----------|
| **SEV1** | Critical — multiple services down, data at risk, core infra outage | DNS down, auth broken, cluster node unreachable | Immediate automated investigation + escalation |
| **SEV2** | Major — single important service down or significantly degraded | Nextcloud 502, Immich not loading, mail not sending | Automated investigation, fix if possible |
| **SEV3** | Minor — limited impact, workaround available, cosmetic | Slow dashboard, one monitor flapping, non-critical CronJob failed | Noted, fixed when convenient |

---

## Status Page

The status page at [status.viktorbarzin.me](https://status.viktorbarzin.me) is
served from **mx2**, the offsite OCI VM (ADR-0020): gatus probes the public
services every 60s from outside the homelab, so the page shows live up/down
state and stays reachable even when the cluster, its WAN, or the Cloudflare
tunnel are down. During such an outage the `outage-failover` Cloudflare Worker
covers every public ingress host. A visitor gets the **Saved page** of the URL
if one exists, or else that site's outage page, which links here. The Worker
no longer fetches anything from mx2: the page is inlined in the script. Heavy
sync, API and asset paths have routes with no script and show the raw error.
Details: ADR-0020 (update of 2026-12-21) and `specs/004-saved-pages/spec.md`.

(The previous GitHub-Pages implementation — Uptime-Kuma snapshots pushed every
5 minutes by the status-page CronJob — was disabled 2026-05-26 and superseded
by ADR-0020; its incident and report-intake sections went with it. Incident history
lives in the issue tracker and `docs/post-mortems/`.)

---

## Architecture (Technical Details)

For contributors who want to understand how the automation works.

### End-to-End Flow

```mermaid
flowchart LR
    subgraph "Forgejo (viktor/infra)"
        A0["tv daily source probe<br/>(dormant site answers again)"] --> A
        W0["tv Watcher<br/>(Tier 1 or F1 Channel down 10 min,<br/>F1 Live with no Feed at T-30,<br/>or thin 24 h)"] --> A
        N0["notify adapter<br/>(a critical alert an admin<br/>turned Issue on for)"] --> A
        A["Issue labelled<br/>'broken'"] --> B[Webhook fires]
    end

    subgraph "claude-agent-service (K8s)"
        B --> C["POST /hooks/forgejo<br/>HMAC-verified + gated"]
        C -->|repo free| G[Dispatch fixer run]
        C -->|repo busy| T["fixer tick in the service<br/>drains the queue when the run ends"]
        T --> G
        G --> H[issue-responder agent]
        H --> I[Investigate / Implement]
        I --> J[Comment on Issue]
        I --> K[Terraform Apply / push + CI]
        I --> L[Post-Mortem Pipeline]
        H -->|"also labelled<br/>'channel-source'<br/>(or the retired 'f1-source')"| R[source-fixer agent]
        R --> S["push viktor/tv<br/>watch deploy, verify,<br/>close the issue"]
        H -->|"also labelled<br/>'viewer-stalls'"| P[playback-fixer agent]
        P --> Q["push viktor/tv<br/>release, check the<br/>stall rate falls"]
    end

    subgraph "Post-Mortem Pipeline"
        L --> M[sev-triage<br/>haiku, ~60s]
        M --> N[Specialists<br/>3-5 agents parallel]
        N --> O[sev-historian<br/>cross-ref past incidents]
        O --> P[sev-report-writer<br/>write report + action items]
        P --> Q[postmortem-todo-resolver<br/>implement safe fixes]
    end

    style B fill:#2088ff,color:#fff
    style G fill:#4c9e47,color:#fff
    style H fill:#6366f1,color:#fff
    style Q fill:#6366f1,color:#fff
```

### Components

| Component | Location | Purpose |
|-----------|----------|---------|
| Forgejo webhook | `viktor/infra` -> `POST /hooks/forgejo` | Fires on the `broken` label; signature-verified, gated, dispatches a fixer run |
| Fixer ticks | `stacks/claude-agent-service` (`app/fixer/loop.py`, `FIXER_LOOP_ENABLED=1`) | Drains queued `broken` issues and follows pushed commits through CI. A tick runs in the service when a fixer run ends, when the webhook dispatches and when ConfigMap `woodpecker/infra-last-applied` changes (an infra apply), plus a sweep every 10 min while a run is in flight and every 60 min otherwise. `FixerLoopStale` fires after 3 h without a tick that worked. The `fixer-tick` CronJob did this every 10 min until 2026-12-28 |
| Issue Responder | `.claude/agents/issue-responder.md` | Reads issue, classifies, investigates, fixes or escalates |
| tv Watcher | `stacks/tv/watcher.tf` | `ROLE=watcher` pod (tv ADR-0044). Watches every Feed of the Tier 1 TV Channels through the Edges: the hand-picked ones, the curated F1-group Channels all the time, and F1 Live from 60 minutes before an F1 session to 30 minutes after it (a calendar gate, tv plan 2026-11-01-f1-channels-build). When one has had no smooth Feed for 10 minutes it posts one line to `#alerts` and files `broken` + `channel-source`, one open issue per Channel (`[channel-source: <slug>]`); F1 Live with no Feed 30 minutes before a session gets the same. When one has had fewer than 2 clean Feeds for 24 hours (thin) it files a `thin:` issue on the same labels with no Slack line, asking for more sources. Health card at `https://tv.viktorbarzin.me/admin/channels` |
| tv daily source probe | `stacks/tv/main.tf` (Worker env) | Worker job `source_probe`, 06:00 UTC. Asks each switched-off extractor's upstream whether it answers in the shape the extractor reads, and files `broken` + `channel-source` titled `<site> answers again [source-site: <site>]` when one starts to; one open issue per site, none again within 7 days of a close. Replaced, with the Watcher's calendar gate, the hourly tv source guard CronJob (retired 2026-11) |
| Source Fixer | `.claude/agents/source-fixer.md` | Repairs a tv source from a `channel-source` issue (or a still-open `f1-source` one): a Channel's Feeds, an extractor, a resolver or catalogue aliases. For a probe issue it runs a real extraction of the site and switches it on only if it plays. Ships to `viktor/tv`, verifies recovery, closes the issue or reverts. Replaced `channel-source-fixer` and `f1-source-fixer` in 2026-11 |
| Alert fixer | `stacks/claude-agent-service` (`app/alert_fixer/`), `.claude/agents/alert-fixer.md` | Since 2026-12-10. Polls Prometheus and the Loki ruler every 2 minutes and gives every firing warning and critical alert that is not silenced, inhibited or switched off to the `alert-fixer` agent, one run at a time. The agent fixes the root cause, or the fixer silences an outside cause, or it opens a T3 thread for Viktor. Files no Forgejo issues. Off switch per alert at `https://notify.viktorbarzin.me`. Replaced the notify adapter's issue Channel. `docs/architecture/alert-fixer.md` |
| tv viewer-stall check | tv `server/roles/control/src/viewer-stalls/` | Control job, every 5 minutes. Files a `broken` + `viewer-stalls` issue when a household viewer played 20+ minutes in an hour and stalled 2%+ of it or 10+ times an hour while the Watcher read the same Feeds cleanly (tv ADR 2026-12-09-viewer-stalls-file-a-broken-issue) |
| Playback Fixer | `.claude/agents/playback-fixer.md` | Repairs tv playback from a `viewer-stalls` issue: finds whether the sources, the server, the line or a client change caused it, fixes it in `viktor/tv`, releases it and checks the stall rate falls |
| TV Feedback Fixer | `.claude/agents/tv-feedback-fixer.md` | Works a User report issue on `viktor/tv` once Viktor adds `approved` (tv ADR-0047): fixes a problem or plans and builds an idea, pushes to master, watches the deploy, re-checks live, closes or asks on the issue with `needs-human`. A reply comment from `viktor` starts the next run |
| Post-Mortem Orchestrator | `.claude/agents/post-mortem.md` | 4-stage investigation pipeline |
| SEV Triage | `.claude/agents/sev-triage.md` | Fast cluster scan + severity classification |
| SEV Historian | `.claude/agents/sev-historian.md` | Cross-references past incidents |
| SEV Report Writer | `.claude/agents/sev-report-writer.md` | Writes final postmortem + links to issue |
| TODO Resolver | `.claude/agents/postmortem-todo-resolver.md` | Implements safe follow-up fixes |
| Post-Mortem Template | `.claude/templates/post-mortem.md` | The report layout the SEV Report Writer fills in |
| Cluster Health | `.agents/skills/cluster-health/` | Health check with auto-filing for SEV1/SEV2 |
| Status Page CronJob | `stacks/status-page/main.tf` | RETIRED (disabled 2026-05-26) — status page is now gatus on mx2 (ADR-0020) |
| paused label | `viktor/infra` issue label | Per-issue brake — the fixer will not pick up an issue while it carries `paused` |

### claude-agent-service credentials

`claude-agent-service` (`stacks/claude-agent-service`) runs the agents above in the cluster. These notes moved here from `docs/architecture/automated-upgrades.md` when the DIUN upgrade agent, its first consumer, was retired (2026-10-11).

| Secret | Vault Path | Purpose |
|--------|-----------|---------|
| Agent API bearer tokens | `secret/claude-agent-service` → `admin_api_token`, `api_bearer_token` | `admin_api_token` is the bearer for the main pod `claude-agent-service` `/execute`, held only by Viktor-tier callers (the fixer, nextcloud-todos, `scripts/postmortem-pipeline.sh`). `api_bearer_token` reaches only `claude-agent-restricted`, the pod with no Vault token, keys or RBAC, for callers that read untrusted input (2026-11-15, `stacks/claude-agent-service/restricted.tf`). Synced into the `claude-agent` ns via ESO. n8n no longer receives it: none of its workflows called the service after the DIUN upgrade workflow was retired, so its `claude-agent-token` ExternalSecret and `CLAUDE_AGENT_API_TOKEN` env var were removed on 2026-10-19. |
| Agent pool Client key | `secret/agent-pool` → `client_key_claude_agent_service` | `ANTHROPIC_AUTH_TOKEN`, with `ANTHROPIC_BASE_URL` naming the Pool, in all three pods' Secrets. Claude Code prefers it over the OAuth token below, so the agents run on the Pool's Agent subscriptions (`docs/architecture/agent-pool.md`). Rollback: remove both from the ExternalSecrets and restart the pods; the OAuth token then signs in again. |
| Claude OAuth (primary) | `secret/claude-agent-service` → `claude_oauth_token` | Long-lived 1-year token from `claude setup-token`. Consumed by the CLI via `CLAUDE_CODE_OAUTH_TOKEN` env var (set on the container via `envFrom`). Preferred over the short-lived `.credentials.json` — CLI skips the refresh dance entirely. Rotate yearly; alert fires 30d out. |
| Claude OAuth (spares) | `secret/claude-agent-service-spare-{1,2}` → `claude_oauth_token` | Failover tokens. Minted alongside primary (verified Anthropic does NOT revoke earlier sessions on new mint). Swap into primary if revocation or compromise. |

#### OAuth token lifecycle

The CLI supports two auth modes. We use the second — long-lived.

| Mode | How minted | TTL | Needs refresh? | When to use |
|------|-----------|-----|----------------|-------------|
| `claude login` → `.credentials.json` | Interactive browser OAuth | Access ~6h + refresh token | Yes — CLI auto-refreshes on startup if refresh token valid | Human dev machines |
| `claude setup-token` → opaque `sk-ant-oat01-*` | Interactive browser OAuth | **1 year** | No — expires hard | **Headless / service accounts (us)** |

When both are present on disk, `CLAUDE_CODE_OAUTH_TOKEN` env var wins.

**Harvesting headless**: `setup-token` uses Ink (React for terminals) and needs a real PTY with **≥300-column width**. At 80-col, Ink wraps and DROPS one character at the wrap boundary (107-char invalid instead of 108-char valid). Python wrapper pattern documented in memory; we harvested 2 spare tokens into Vault on 2026-04-18 using a temporary harvester pod.

**Monitoring**: recording rules in `stacks/monitoring/modules/monitoring/alert_rules/claude-oauth-expiry.yaml` hold each path's mint time and make `claude_oauth_token_expiry_timestamp{path="..."}` (mint + 365 days). Alerts: `ClaudeOAuthTokenExpiringSoon` (30d, warn), `ClaudeOAuthTokenCritical` (7d, crit). Until 2026-12-30 a CronJob pushed the same value every 6 h.

**Rotation**: on alert, harvest a new token, `vault kv patch secret/claude-agent-service claude_oauth_token=<new>`, set that path's mint time (Unix seconds) in `alert_rules/claude-oauth-expiry.yaml` and land it; the monitoring apply reloads the rules and the alert clears.

### Safety Guardrails

The automated agent follows strict rules:

- **All changes go through Terraform** — never `kubectl apply` as final state
- **`scripts/tg plan` before every apply** — aborts if any resources would be destroyed
- **Platform stacks are hands-off** — vault, dbaas, traefik, authentik, kyverno always escalate
- **No data deletion** — never deletes PVCs, PVs, or user data
- **One run at a time** — a per-repo lock serialises fixer runs; burn rate is bounded by that lock rather than a per-run budget or timeout ceiling
- **Complex = escalate** — if the agent isn't confident, it assigns to Viktor with findings

### Labels

| Label | Purpose |
|-------|---------|
| `broken` | Something is not working right now — **dispatches the fixer** |
| `change` | A proposal; nothing is currently failing — filed for review only |
| `agent-in-progress` | A fixer run holds this issue |
| `paused` | Human brake — the fixer will not pick this up |
| `incident` | Confirmed incident (applied by the fixer) |
| `sev1` / `sev2` / `sev3` | Severity classification |
| `postmortem-required` | SEV1/SEV2 — the post-mortem pipeline owes a writeup |
| `needs-human` | Escalated — handed back to a human |
| `channel-source` | A tv source needs repair: a Tier 1 or F1-group Channel has had no smooth Feed for 10 minutes, F1 Live has no Feed 30 minutes before a session, a Channel has been thin (fewer than 2 clean Feeds for 24 hours), or a switched-off site answers again (`[source-site: <site>]`) — **routes the issue to `source-fixer`** |
| `viewer-stalls` | A household tv viewer stalls while the sources are clean. Filed by tv's viewer-stall check; **routes to `playback-fixer`** |
| `f1-source` | No longer filed (the tv source guard that filed it was retired in 2026-11). A still-open issue carrying it **routes to `source-fixer`** like `channel-source` |

#### Recreating a label

These labels are live objects on `viktor/infra`, created by hand. Nothing in
this repo declares them, so a repo restored from a backup that predates one, or
a label someone deletes, comes back only by being recreated. Current ids on
`viktor/infra`: `broken` 12, `change` 13, `agent-in-progress` 14, `paused` 15,
`needs-human` 16, `f1-source` 22, `channel-source` 39, `viewer-stalls` 54. Ids are assigned by Forgejo and are not worth
matching — every consumer resolves by name.

Idempotent recreate, for `channel-source` or any other name in the table:

```bash
FJ=https://forgejo.viktorbarzin.me/api/v1
AUTH="Authorization: token $(vault kv get -field=forgejo_repo_token secret/ci/global)"
NAME=channel-source

curl -s -H "$AUTH" "$FJ/repos/viktor/infra/labels?limit=100" \
  | python3 -c 'import json,sys; ls=json.load(sys.stdin); n=sys.argv[1];
print(next((l["id"] for l in ls if l["name"]==n), "missing"))' "$NAME"

# only if that printed "missing"
curl -s -X POST -H "$AUTH" -H "Content-Type: application/json" \
  "$FJ/repos/viktor/infra/labels" \
  -d '{"name":"channel-source","color":"#0e8a16","description":"tv Tier 1 TV Channel has no smooth Feed"}'
```

`channel-source` was created on 2026-10-16. `f1-source` (created for the tv
source guard, `{"name":"f1-source","color":"#1d76db","description":"tv upstream F1 source is not producing playable streams"}`)
is no longer filed; it stays on `viktor/infra` for the issues that carry it,
and nothing breaks if it goes.

What breaks while `channel-source` is missing: the tv filers (the Watcher and
the daily source probe) resolve label names to ids before they file and refuse
to file when one is absent (`tv/forgejo_labels.py`, `resolve_label_ids`), on
the reasoning that an unlabelled issue would look handled while dispatching
nothing. So the Watcher posts its `#alerts` line and no issue is opened: the
fault is visible but nothing repairs it. `broken` missing has the same effect
for every filer.

### Commit Conventions

| Pattern | Used by |
|---------|---------|
| `feat: <desc> (fixes #N)` | Issue responder (feature implementations) |
| `fix: <desc> (fixes #N)` | Issue responder (incident fixes) |
| `fix(post-mortem): <action> [PM-YYYY-MM-DD]` | Post-mortem TODO resolver |
| `docs: post-mortem for <date> <title> [ci skip]` | Post-mortem writer |
