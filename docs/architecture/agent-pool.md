# Agent pool

The **Pool** is one CLIProxyAPI pod that holds the **Agent subscriptions** (paid AI plan logins). People and agents reach Anthropic and OpenAI through it with their own **Client key**, so adding or cancelling a plan changes nothing on any client. Spec: `specs/003-agent-pool/spec.md`. Decision: ADR-0052. Terms: `GLOSSARY.md`, "The agent pool".

```
devvm Claude Code, T3, pi ──HTTPS, LAN/VPN──> ai.viktorbarzin.me/v1 ───────┐
in-cluster agents ──────────HTTP───────────> agent-pool.agent-pool.svc:8317 ─┤
                                                                               ├─> CLIProxyAPI ──> Anthropic, OpenAI
Viktor ──Authentik + management key──> ai.viktorbarzin.me (panel) ───────────┘      │
                                                                usage queue ─> collector sidecar ─> claude.pool_requests
                                                                                       └─ :9108/metrics ─> Prometheus ─> "Agent pool limits" dashboard, AgentPoolPlanLimit
                                                                credentials ─> hourly CronJob ─> Vault secret/agent-pool-auths
```

## Where things are

| What | Where |
|---|---|
| Stack | `stacks/agent-pool` (namespace `agent-pool`), image `docker.io/eceasy/cli-proxy-api`, 1 replica, Recreate |
| Config | Rendered by ESO from Vault `secret/agent-pool` into Secret `agent-pool-config`, copied to `/data/config.yaml` by the `prepare` init container at every start. Terraform owns it: a config edit in the panel is lost at the next restart. |
| Sign-ins added in the panel | `/data/auths` on PVC `agent-pool-data-encrypted` (`proxmox-lvm-encrypted`). Runtime state, like Cloud's invite codes: not in Terraform. |
| Backup | CronJob `agent-pool-auths-backup`, hourly at :17, writes every stored sign-in to Vault `secret/agent-pool-auths#auths_json_b64` (Vault role `agent-pool-backup`, `stacks/vault/agent_pool.tf`). An empty volume is refilled from it at start. A run with no stored sign-ins keeps the last backup. The Pool is one Recreate replica that Reloader rolls on every config change, so the job waits up to 5 minutes (`POOL_WAIT_SECONDS`) for the management API to answer before it fails. `daily-backup` skips the volume, so no plaintext copy of a refresh token lands on sda or the Synology. |
| Phase-1 Claude subscription | A setup-token minted for the Pool only on 2026-12-21 (Meta Enterprise seat), `secret/agent-pool#claude_setup_token`, held as `api-keys.claude` in config. Revoke at claude.ai/settings/claude-code. |
| Client keys | `secret/agent-pool#client_key_<name>`, value `pool-<name>-<40 hex>`, one per OS user (wizard, emo, ivanpetrov) and per agent (claude-agent-service, t3-afk, trading-bot, orchestrator-sandbox). Listed in `local.clients`; the init container refuses to start unless all are in the config, because CLIProxyAPI lets every request through when its key list is empty. |
| Management key | `secret/agent-pool#management_key`, also in Viktor's Vaultwarden as `agent-pool-admin.viktorbarzin.me` |
| Hosts | `ai.viktorbarzin.me`: `/v1` and `/healthz` are the model API with no SSO; every other path is the admin panel behind Authentik, and `/` redirects to `/management.html`. The old names `agent-pool.viktorbarzin.me` (API) and `agent-pool-admin.viktorbarzin.me` (panel) still route, for clients started before 2026-12-21. |
| Claude models | `local.claude_models`, the `models` list of the config-held Claude key. Such a list replaces CLIProxyAPI's built-in Claude catalogue for that key, so it names every catalogue model plus the ones the image does not know yet (`claude-opus-5-6` and `claude-sonnet-5-6`, each with its own `thinking` block). Sign-ins added in the panel still use the built-in catalogue. An upstream 404 for a model parks that model on that sign-in for 12 hours; a pod restart clears it. The Agent subscriptions signed in on 2026-12-22 answer `not_found_error` for both 5.6 models, so requests for them fail upstream until a subscription that includes them is added. |
| Fast mode | The client's choice (pool.client-speed): the Pool passes `speed` through, and each user turns it on or off with `/fast`. Fast requests cost twice the list price, so they fill the simulated plan limits twice as fast. The provisioner does not turn it on for new users. |
| Usage | ClickHouse `claude.pool_requests` in the session store, written by the `usage-collector` sidecar as `pool_writer` (INSERT only). `client` is the name in the Client key; `account` is the sign-in's email, or `key-<sha256 prefix>` for a config-held key (CLIProxyAPI reports such a key as its own source). Query with `homelab claude-sessions sql`. Cache reads and 5m and 1h writes have their own columns; `list_usd` is the request at Anthropic's list price (the table in `collector.py`, `PRICES`); `ratelimit` keeps the upstream's `anthropic-ratelimit-unified-*` and `x-codex-*` headers. `session_id`, `user_agent` and `harness` (t3, claude-code for a terminal or Terminal Lobby session, claude-sdk for other SDK hosts, pi, codex) say which session and program sent it. `source` is `pool` for these rows and `transcript` for the history below. |
| History | On 2026-12-21 each user's Claude Code and pi requests from before their first Pool request were loaded once from `claude.lines` and `claude.pi_lines` (from 2026-08-06), priced with `collector.py`'s `PRICES`, with `source = 'transcript'`, `request_id` = Anthropic's `requestId` (pi: `pi-<entry id>`), and `harness` from the transcript's entrypoint (limits.history). In-cluster agents have no transcripts, so their history starts when they joined. |
| Spend per project | Every 5 minutes the collector joins `pool_requests.session_id` to `claude.files` (granted only `session_id` and `project` there) and serves `agent_pool_project_usd{client,project,window}`. A T3 worktree counts as its repo, `~/code/<repo>` as `<repo>`, the home dir as `~`. A session shows as `unknown` until its transcript is ingested (up to an hour), and pi always does. |
| Simulated plan limits | `local.plans` (USD per rolling 5h and 7d window) and `local.client_plans` (default Max) in `stacks/agent-pool/main.tf`, served by the collector on `:9108/metrics` with `agent_pool_list_usd_total`. Rule group `Agent pool` in the monitoring stack records `agent_pool:list_usd:window` and `agent_pool:plan_used:ratio`; `AgentPoolPlanLimit` (info) fires past 100% for 10 minutes. Grafana "Agent pool limits" (Applications) opens with a plans table (each plan's monthly price in the UK and Bulgaria with VAT, and its 5h and weekly limit read from Prometheus) and a note on the names, then has a plan dropdown, a User dropdown that filters every panel (CPAMC shows one Claude token for everyone, because its view is per Agent subscription), then a top row of spend, fast-mode share, the week at standard speed and the seats the Pool would need, a per-user table (7-day spend, fast-mode share, busiest 5h and week, seats of the chosen plan), and two graphs: seats over time and spend per hour. Its spend panels query ClickHouse through the datasource `claude-sessions-ch` (plugin `grafana-clickhouse-datasource`, user `grafana_reader`: SELECT on `claude.pool_requests` and two columns of `claude.files`), so they include the history; the plan limits reach the SQL through hidden variables `limit_5h` and `limit_7d` read from Prometheus. The alert itself stays on Prometheus. Nothing is enforced. |

## Routing

Fill-first: new sessions go to the first Agent subscription with room. Session affinity is on for 1 hour (the prompt-cache TTL), keyed on Claude Code's `X-Claude-Code-Session-Id`, and subagents follow their parent. A session moves to another Agent subscription only after a quota or sign-in refusal (`rebind-on: quota`). One upstream 5xx does not cool a subscription down (`transient-error-cooldown-seconds: -1`); a quota 429 cools it until the reset it names. When every subscription of a vendor is cooling, the client gets 429 `model_cooldown` with the reset time.

## Who goes through it

| Client | How it is pointed at the Pool | Switch |
|---|---|---|
| Claude Code CLI, T3, agentmd, the lobby's agent-api (as each devvm user) | `~/.claude/settings.json`: `env.ANTHROPIC_BASE_URL` and `apiKeyHelper: cat ~/.config/agent-pool/client-key`. The helper outranks the `CLAUDE_CODE_OAUTH_TOKEN` setup-token that stays in the environment. An API-key sign-in gets a 5-minute prompt cache by default, so the managed settings set `promptCacheTtl` and `subagentPromptCacheTtl` to `1h`. | roster `agent_pool: true`, applied by `install_agent_pool` in `t3-provision-users` |
| pi, and the auto-learn judge (which runs pi) | `~/.pi/agent/models.json` `providers.anthropic.baseUrl`, `auth.json` `anthropic` key `!cat ~/.config/agent-pool/client-key`. pi's stored key outranks the `ANTHROPIC_OAUTH_TOKEN` the judge injects. The entry's `env` sets `PI_CACHE_RETENTION=long` for the 1-hour cache. | same |
| claude-agent-service (main pod and its fixer jobs, `claude-agent-restricted`, `claude-agent-error-runner`), t3-afk | Their ExternalSecrets add `ANTHROPIC_AUTH_TOKEN` from `secret/agent-pool#client_key_<agent>` and `ANTHROPIC_BASE_URL` (template merge). Claude Code prefers the key over the `CLAUDE_CODE_OAUTH_TOKEN` that stays beside it. The intake, reels and datenight agents start Claude with a scrubbed environment that passes both on. A pod reads them at start, so the deployments carry an `agent-pool/client` annotation that rolled them once. | remove the `ANTHROPIC_AUTH_TOKEN` entry and the template, then restart the pods |
| trading-bot (meet-kevin-watcher, Anthropic Python SDK) | `TRADING_ANTHROPIC_OAUTH_TOKEN` holds its Client key and `ANTHROPIC_BASE_URL` the Pool; the SDK sends the key as a bearer token. Reloader restarts the pod when the Secret changes. | point the template back at `secret/trading-bot#anthropic_oauth_token` and drop `ANTHROPIC_BASE_URL` |
| orchestrator-sandbox (Scion agent pods) | not switched: Scion has been idle since the 2026-09 bake-off, and its pods read only `CLAUDE_CODE_OAUTH_TOKEN`. Its Client key exists for when it runs again. | – |
| claude-breakglass | never: it keeps its own direct setup-token, so a broken Pool can still be repaired with Claude | – |

Claude Code reloads `settings.json` while it runs, so a running session follows a switch on its next request. But it records each session's route (`api-request-route` in the transcript, `anthropic/login` before, `customEndpoint/key` after), and a terminal session whose route changes refuses that one send: "This session belongs to another account, so nothing was sent". emo lost a prompt to it on 2026-12-21. A new process resuming the same conversation is not refused, so a switch is finished by restarting each idle terminal session through Terminal Lobby's Restart (below). T3 sessions moved without the refusal. The prompt cache starts again when the Pool's Agent subscription is on another Anthropic org than the user's setup-token.

Through the Pool, Claude Code's telemetry carries no `user_email` or organization, so the Claude usage dashboards rely on `os.user` in `OTEL_RESOURCE_ATTRIBUTES`. `26-claude-otel-attrs.sh` sets it in a lobby pane's shell and copies it into the tmux session, which Terminal Lobby's restarts and resumes (`respawn-pane`, no shell) pass on. T3 gets it from the drop-in `t3-serve@.service.d/50-otel.conf`, at each T3 server's next start.

While the key file exists, `/etc/profile.d/25-claude-oauth-token.sh` and `~/start-claude.sh` leave the user's setup-token out of new sessions; with both set, Claude Code warns at every start that `CLAUDE_CODE_OAUTH_TOKEN` and `apiKeyHelper` are both set. T3 and agentmd still load it through their units; the helper outranks it there.

The Client key file is written only by a provisioner run with an admin Vault token (`docs/runbooks/devvm-credentials.md`), and only when missing. The scheduled 04:30 run applies and removes settings but never reads Vault.

## Operate

- **Add an Agent subscription**: open `https://ai.viktorbarzin.me`, sign in with Authentik, enter the management key, and use the OAuth login for the vendor. It serves from the next request. The next hourly backup copies it to Vault.
- **Remove one**: delete it in the same page. Run the backup job by hand (`kubectl -n agent-pool create job --from=cronjob/agent-pool-auths-backup <name>`) so a restore does not bring it back.
- **Switch a user**: set `agent_pool: true` on their roster row and run the provisioner (`sudo systemctl start t3-provision-users.service`). Then restart each of their idle terminal sessions whose transcript's last `api-request-route` is `anthropic/login`, skipping any that is running, waiting on a question or open on screen: `POST http://127.0.0.1:7684/sessions/<name>/restart?as=<user>` with `X-Authentik-Username: vbarzin` and `X-TL-Proxy-Secret` from `/etc/terminal-lobby.local.conf`, the same call as the lobby menu's Restart. Leave the rest for the user's next idle moment.
- **Roll a user back to direct**: set `agent_pool: false` on their roster row and run the provisioner, or by hand remove `apiKeyHelper` and `env.ANTHROPIC_BASE_URL` from their `~/.claude/settings.json`. Their own setup-token signs in on the next request.
- **Pool down**: Uptime Kuma `[Internal] agent-pool` checks `/healthz`. It only proves the process is up: an expired or held sign-in shows as 401/403 or `account_on_hold` in the pod log and as `failed` rows in `claude.pool_requests`.
- **Latency is not alerted on.** The `IngressTTFB*` rules and `HighServiceLatency` exclude `agent-pool-*` (2026-12-21): a request lasts as long as the model's answer (p50 4.3s), so its p95 is generation time. A total outage still raises `IngressUpstreamDown`.
- **Upgrade**: Renovate bumps the image once a week, Monday 03:00-05:00, because each bump restarts the one pod in front of every agent. The pod drains running requests for 60 s.

## Fence

Port 8317 serves the model API, the management API and the usage queue alike, and the management key opens every stored sign-in. The NetworkPolicy `agent-pool-ingress` admits only Traefik, Uptime Kuma, the namespace itself and the client namespaces. On `ai.viktorbarzin.me` only `/v1` and `/healthz` skip Authentik; every other path, the management API included, is behind it. The old API host routes only `/v1` and `/healthz`, and the old admin host only the management paths, behind Authentik. Five wrong management keys from one address ban it for 30 minutes, and through Traefik that address is Traefik's, so a mistyped key in the panel can lock the panel for everyone until the ban ends.

## Simulated plan limits

Anthropic's plans are not dollar limits, but at one model mix a plan's 5h and weekly meters fill at a steady list-price rate. The limits in `local.plans` are community estimates for Opus 5.5, plus or minus 50%: Pro $35 per 5h and $280 per week, Max $175 and $1,300, Ultra $2,500 per week with no 5h window. The Meta Enterprise seat sends no meter, so they cannot be checked on it. To calibrate once a real seat serves through the Pool: its rows carry `ratelimit['anthropic-ratelimit-unified-7d-utilization']`, and the list price spent between two readings divided by the change in utilization is that seat's weekly limit in USD. Put the measured figure in `local.plans`; the dropdown and the alert follow.

## Known limits

- One replica: a restart or a node loss stops every switched client until the pod is back.
- Claude Code does not fetch the Meta org's policy limits behind a custom base URL.
- CLIProxyAPI treats Claude Code as native only within the minor version line it was measured on. A Claude Code minor release that CLIProxyAPI has not measured yet is handled as a foreign client, which rewrites its betas and system prompt, until the image catches up.
- The admin panel's JavaScript is downloaded from GitHub on first use (`disable-auto-update-panel: true` stops later updates).
