# Feature Specification: Agent pool

**Feature Branch**: `wizard/agent-pool`

**Created**: 2026-12-21

**Status**: Draft

**Input**: User description: "Set up CLIProxyAPI so that we decouple from my current plan and make it easy to switch later. We add subscriptions and all the agents share them, so people are decoupled from subscriptions, because subscriptions come and go. I don't want to change my setup based on the number of subscriptions. All clients including Codex. One place to track all usage and subscriptions."

Terms in bold are defined in `GLOSSARY.md`, under "The agent pool" and "Borrowing Anca's Codex account".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Every agent reaches its model through the Pool (Priority: P1)

Viktor, emo and Ivan start Claude Code, T3 or pi as before. The in-cluster agents run as before. Each request goes to the **Pool** with the caller's **Client key**, and the **Pool** sends it on with one of its **Agent subscriptions**. Nobody holds an **Agent subscription** of their own.

**Why this priority**: This is the decoupling. Everything else depends on it.

**Independent Test**: Start a new session in each harness as each user and send one prompt. The prompt is answered, and the **Pool**'s usage record names that user's **Client key**.

**Acceptance Scenarios**:

1. **Given** wizard is switched to the **Pool**, **When** a new Claude Code CLI session sends a prompt, **Then** the answer arrives, and the usage record names `wizard` and the **Agent subscription** that served it.
2. **Given** wizard is switched to the **Pool**, **When** a new T3 thread sends a prompt, **Then** the same holds.
3. **Given** wizard is switched to the **Pool**, **When** a new pi session sends a prompt to an Anthropic model, **Then** the same holds.
4. **Given** a request carries no **Client key** or a wrong one, **When** it reaches the **Pool**, **Then** the **Pool** refuses it with 401 and sends nothing upstream.
5. **Given** an in-cluster agent is switched to the **Pool**, **When** it runs a job, **Then** the usage record names that agent.

---

### User Story 2 - Viktor adds or removes an Agent subscription without touching any client (Priority: P1)

Viktor buys a new plan. He signs it in once in the **Pool**'s admin page. From the next request, the **Pool** may serve any client with it. When he cancels a plan, he removes it in the same page. No client config changes in either case.

**Why this priority**: The user asked for this outright: "I don't want to change my setup based on the number of subscriptions."

**Independent Test**: Add an **Agent subscription** in the admin page, then send prompts from an unchanged client until the usage records show the new **Agent subscription**. Remove it and check that prompts still work.

**Acceptance Scenarios**:

1. **Given** the **Pool** holds one Claude **Agent subscription**, **When** Viktor signs in a second one in the admin page, **Then** it shows in the page and can serve requests, with no client change.
2. **Given** an **Agent subscription** reaches its limit, **When** the next request comes from a new session, **Then** the **Pool** serves it with another **Agent subscription** of the same vendor, if one has room.
3. **Given** every **Agent subscription** of a vendor is at its limit, **When** a request arrives, **Then** the client gets a refusal that says when the earliest limit resets.

---

### User Story 3 - One place shows all usage (Priority: P2)

Viktor asks how much each person, agent and **Agent subscription** used, by model and by day. One ClickHouse table, next to the session store, answers it.

**Why this priority**: The user asked for one place to track all usage and subscriptions. The **Pool** keeps its records for at most 1 hour, so they must be copied out.

**Independent Test**: Send a known prompt through the **Pool**, then find its row in the table with the right client, **Agent subscription**, model and token counts.

**Acceptance Scenarios**:

1. **Given** a request went through the **Pool**, **When** Viktor queries the usage table a minute later, **Then** one row shows its time, client name, **Agent subscription**, vendor, model, token counts and whether it failed.
2. **Given** a usage record, **When** it is written to the table, **Then** the table holds the client's name and never the **Client key** itself.

---

### User Story 4 - A broken Pool is noticed and undone fast (Priority: P1)

The **Pool** is one pod. When it is down, every client fails at once. Viktor gets an alert, and one change per stage puts the clients back on their old direct sign-in.

**Why this priority**: The **Pool** sits in front of every agent, including the ones that repair it.

**Independent Test**: Point the monitor at a stopped **Pool** and see the alert. Turn a stage's switch off and check that a new session in that harness works direct.

**Acceptance Scenarios**:

1. **Given** the **Pool**'s `/healthz` fails for 2 minutes, **When** Uptime Kuma checks it, **Then** an alert fires.
2. **Given** a user is switched to the **Pool**, **When** the switch is turned off for that user, **Then** their next new session signs in with their own setup-token, as before.
3. **Given** the **Pool** is down, **When** someone uses claude-breakglass, **Then** it still works, because it does not use the **Pool**.
4. **Given** a user is switched, **When** the switch is turned off, **Then** a running Claude Code session goes direct on its next request, with no restart.

---

### User Story 5 - The Owner's Codex reserve still holds (Priority: P2)

Codex on the devvm goes through the **Pool**, which holds the **Shared Codex account**'s sign-in. The Codex budget gate keeps its rules. Its **Readings** come from the **Pool**'s stored sign-in, and **Borrower** use comes from the **Pool**'s usage records.

**Why this priority**: The Codex sign-in rotates its refresh token, so only one place may hold it. That place becomes the **Pool**.

**Independent Test**: Take a **Reading** through the **Pool** and compare it with `homelab codex budget`. Send a Codex prompt as wizard and check that the gate counts it as **Borrower** use.

**Acceptance Scenarios**:

1. **Given** Codex is switched to the **Pool**, **When** wizard starts a new Codex session, **Then** the prompt is gated as before and answered through the **Pool**.
2. **Given** the **Pool** holds the **Shared Codex account**, **When** the reader takes a **Reading**, **Then** it uses the **Pool**'s stored sign-in and never renews it.
3. **Given** a Codex request from an in-cluster agent raised the account total, **When** the gate looks for **Owner** use, **Then** that rise counts as **Borrower** use, because the **Pool**'s usage records show it.

### User Story 6 - Simulated plan limits show who would be stopped and how many seats the Pool needs (Priority: P2)

Viktor wants to know, before buying anything, how many Pro, Max or Ultra seats the Pool's real traffic needs, and which person or agent would hit a 5-hour or weekly limit on a given plan. Every request is priced at Anthropic's list price; a plan is a list-price limit per rolling window. A Grafana dashboard compares each client with the plan picked in a dropdown, and an info alert says when a client passes the plan it is assigned. Nothing is blocked.

**Why this priority**: The user asked to simulate limits now and to enforce them later. The Meta Enterprise seat reports no 5h or weekly meter, so the limits are estimates until a real Pro, Max or Ultra seat serves through the Pool.

**Independent Test**: Send a known request through the Pool, then read its list price in the table and in `agent_pool_list_usd_total`, and see the client's share of the picked plan on the dashboard.

**Acceptance Scenarios**:

1. **Given** a request with cache reads and 5-minute and 1-hour cache writes, **When** the collector copies it, **Then** the row holds each kind of token on its own and its list price in USD.
2. **Given** plans in `stacks/agent-pool/main.tf`, **When** Viktor picks one in the dashboard's plan dropdown, **Then** every client's rolling 5h and 7d spend shows as a share of that plan's limits, with the seats the Pool would need.
3. **Given** requests from T3 and terminal sessions in several projects, **When** Viktor opens the dashboard, **Then** each user's spend shows per project and per program.
4. **Given** a client's rolling spend passes the limit of the plan it is assigned for 10 minutes, **When** Prometheus evaluates the rule, **Then** an info alert names the client, plan and window.
5. **Given** an upstream sends `anthropic-ratelimit-unified-*` headers, **When** the collector copies the record, **Then** the headers are stored with it, so the estimates can be checked against the real meter.
6. **Given** a user's Claude Code and pi sessions from before they joined the **Pool**, **When** Viktor opens the dashboard over a range before that day, **Then** that user's rolling 5h and 7d spend shows there, priced as Pool requests are.

---

### User Story 7 - A devvm harness keeps working when the Pool is unreachable (Priority: P1)

Viktor asked on 2026-12-24 that harnesses skip the **Pool** when it is unavailable and use their usual upstream. Each switched devvm user runs a **Fallback proxy** as themselves. Claude Code, T3, the lobby, agentmd and pi send to it; it sends each request to the **Pool**, and only when the **Pool** cannot be reached does it send the request to Anthropic with the user's own setup-token.

**Why this priority**: The **Pool** is one pod. A restart, a rollout or a restart-waves hold leaves Traefik with no server, and every switched session failed with `503 no available server` (24 times on 2026-12-24, 14 on 2026-12-22).

**Independent Test**: Run a **Fallback proxy** whose **Pool** URL refuses connections and send it one request from a new Claude Code session and one from pi. Run one against the live **Pool** and see the row in `claude.pool_requests`.

**Acceptance Scenarios**:

1. **Given** the **Pool** answers, **When** a switched user's harness sends a request, **Then** the **Pool** answers it and the usage row names the user, as before.
2. **Given** the **Pool** host refuses the connection, does not connect in 5 s, or Traefik answers 502, 503 or 504 with a body that is not JSON, **When** a request arrives, **Then** the **Fallback proxy** sends it to Anthropic with the user's own setup-token and streams that answer back.
3. **Given** the **Pool** answers with its own JSON error, such as 429 `model_cooldown` or 503 `auth_unavailable`, **When** a request arrives, **Then** the client gets that answer unchanged.
4. **Given** a request went direct and Anthropic answered with a status other than 400, 401 or 403, **When** the next requests arrive within 60 s, **Then** they go direct without trying the **Pool**, and the first request after that tries the **Pool** again. A held request that Anthropic refuses with 400, 401 or 403, or that cannot reach Anthropic, ends the hold and goes to the **Pool**.
5. **Given** a request carries a key that is not this user's **Client key**, **When** it reaches the **Fallback proxy**, **Then** it gets 401 and nothing is sent upstream.
6. **Given** a running Claude Code session, **When** the provisioner moves its base URL from the **Pool** to the **Fallback proxy**, **Then** its next send goes through, because the recorded route (`customEndpoint`, `key`) does not change.

---

### Edge Cases

- The **Pool** restarts during a long answer. The stream is cut. The **Pool** waits up to 60 seconds for running requests before it stops.
- Viktor adds an **Agent subscription** in the admin page, and the pod is then rebuilt on a new volume. The daily backup in Vault restores it.
- A client sends its own setup-token instead of a **Client key**. The **Pool** refuses it, so a setup-token can never be passed through.
- A session is bound to an **Agent subscription** that hits its limit mid-session. The **Pool** moves the session to another **Agent subscription** only on a quota refusal, and the prompt cache starts again there.
- The usage table is down. The collector keeps records in memory and retries. Records older than the **Pool**'s 1-hour retention can be lost, and the collector logs how many.
- A running terminal session whose sign-in changes refuses its next send once ("This session belongs to another account, so nothing was sent"), because Claude Code records each session's route. A new process resuming the same conversation is not refused. T3 sessions moved without it.
- The Meta Enterprise seat sends no 5h or weekly meter (only `anthropic-ratelimit-unified-representative-claim: overage`), so the simulated limits cannot be calibrated on it.
- A model with no list price (a Codex model) is counted in tokens and priced at 0.
- A **Fallback proxy** request that goes direct is not in `claude.pool_requests`; it counts against the user's own plan, and the journal line is its record.
- The **Pool** fails after it has started an answer. The **Fallback proxy** never retries a request once a byte of the answer reached the client, so the stream is cut as before.
- A user's **Fallback proxy** stops. systemd restarts it within 1 s; until it is back, that user's harnesses fail to connect. The provisioner points a user at the **Pool** directly while the unit is not active.
- The Meta Enterprise seat sets an org policy for Claude Code. Claude Code does not fetch org policy behind a custom base URL, so that policy stops applying to switched users.

## Requirements *(mandatory)*

### Functional Requirements

- **pool.single-entry**: Every devvm harness (Claude Code, T3, pi, Codex), the auto-learn judge, claude-agent-service, t3-afk and trading-bot MUST reach Anthropic and OpenAI models only through the **Pool** once switched.
- **pool.breakglass-direct**: claude-breakglass MUST NOT use the **Pool**. It keeps its own direct setup-token.
- **pool.client-key-required**: The **Pool** MUST refuse with 401 every model request that does not carry a known **Client key**.
- **pool.client-speed**: The **Pool** MUST pass a client's fast-mode choice upstream unchanged. Each user turns fast mode on or off in their own client.
- **pool.no-passthrough**: The **Pool** MUST send each request upstream with an **Agent subscription** it holds, never with a credential the client sent.
- **key.per-principal**: Each devvm user and each in-cluster agent MUST have its own **Client key**, stored in Vault at `secret/agent-pool`.
- **key.names-principal**: Each **Client key** MUST start with `pool-<name>-`, where name is the OS user or the agent.
- **key.delivery**: The provisioner MUST write each switched user's **Client key** to `~/.config/agent-pool/client-key`, mode 0600, and point that user's Claude Code and pi at the **Pool**. In-cluster agents MUST get their key through ESO.
- **switch.per-user**: The roster key `agent_pool` MUST switch one devvm user to the **Pool** or back. Turning it off MUST remove the **Pool** settings, so the user's own setup-token signs in again.
- **switch.no-notice**: A switch MUST NOT make a user re-send a prompt or answer a question. Claude Code refuses the first send of a running session whose sign-in changed, so a switch MUST restart each of the user's idle terminal sessions on the same conversation (Terminal Lobby's Restart). Sessions started while a user is switched MUST NOT be given the user's setup-token.
- **switch.telemetry-user**: Claude Code telemetry from a switched user MUST still name the OS user, in terminal sessions the lobby restarts or resumes and in T3 sessions. Through the **Pool**, Claude Code sends no account email or organization.
- **fallback.unit**: Each devvm user with `agent_pool: true` MUST run a **Fallback proxy** as the systemd unit `agent-pool-fallback@<user>`, as that user, listening on `127.0.0.1` port 27000 plus the user's uid. systemd MUST restart it 1 s after it stops.
- **fallback.clients**: While a user's unit is active, the provisioner MUST point their Claude Code (`env.ANTHROPIC_BASE_URL`) and pi (`baseUrl`) at the **Fallback proxy**; while it is not active, at the **Pool**. The Client key settings stay as **key.delivery** has them. Turning `agent_pool` off MUST also stop and disable the unit.
- **fallback.own-key**: The **Fallback proxy** MUST answer 401, and send nothing upstream, to a request whose `x-api-key` or bearer token is not the user's **Client key**.
- **fallback.pool-first**: The **Fallback proxy** MUST send each request to the **Pool** with its method, path, query, headers and body unchanged, except **fallback.hold-direct**.
- **fallback.trigger**: The **Fallback proxy** MUST go direct only when the **Pool** cannot be reached: a DNS, connect or TLS failure, no connection in 5 s, or a 502, 503 or 504 whose `Content-Type` is not JSON. Every other answer from the **Pool** MUST reach the client unchanged.
- **fallback.direct**: A direct request MUST go to `https://api.anthropic.com` with the same method, path, query and body, `Authorization: Bearer` with the user's setup-token read from `~/.config/claude-auth-sync/claude-oauth.env` at that moment, no `x-api-key`, and `anthropic-beta` with `oauth-2025-04-20` and `claude-code-20250219` added. When the first system block is not Claude Code's identity line, the proxy MUST put that line first.
- **fallback.no-token**: When the setup-token cannot be read, the **Fallback proxy** MUST give the client the **Pool**'s answer, or a JSON 502 that says the **Pool** is unreachable and no setup-token was found.
- **fallback.hold-direct**: After a direct answer other than 400, 401 or 403, the **Fallback proxy** MUST send every request direct for 60 s, then try the **Pool** again. A held request that Anthropic refuses with 400, 401 or 403, or that cannot reach Anthropic, MUST end the hold and go to the **Pool**. When both paths fail, the client MUST get the **Pool**'s answer, or a JSON 502 that names both failures.
- **fallback.stream**: The **Fallback proxy** MUST pass each answer to the client as it arrives and MUST NOT retry once any byte of an answer reached the client.
- **fallback.log**: Each direct request MUST write one journal line with the path, model, reason and Anthropic's status, and no key or token.
- **fallback.alert**: An info alert MUST fire when an `agent-pool-fallback@` unit fails to start 3 times in 10 minutes.
- **fallback.canary**: Once a day, a timer MUST send one request per switched user through that user's **Fallback proxy** direct path, on Haiku with `max_tokens` 1, and log the result. A canary that does not get 200 MUST raise an info alert, so a change on Anthropic's side to what a setup-token needs is found before the **Pool** next fails.
- **fallback.home**: The **Fallback proxy** MUST be Python 3 standard library only, in `scripts/workstation/` with its tests, next to `agent_pool_client.py`. It MUST NOT change CLIProxyAPI, which runs unmodified (ADR-0052).
- **fallback.scope**: In-cluster agents, trading-bot and Codex MUST keep sending to the **Pool** without a **Fallback proxy**.
- **sub.runtime**: **Agent subscriptions** MUST be added and removed in the **Pool**'s admin page, with no Terraform change and no client change.
- **sub.phase1-claude**: The **Pool** MUST start with one Claude **Agent subscription**: a setup-token minted only for it, read from Vault.
- **sub.phase1-codex**: The **Pool** MUST hold the **Shared Codex account** sign-in. The devvm copy in `/opt/codex-shared/auth.json` and its backup unit MUST be retired.
- **sub.backup**: A daily job MUST copy the **Pool**'s stored sign-ins to Vault, and a new volume MUST be filled from that copy.
- **route.affinity**: The **Pool** MUST keep a session on one **Agent subscription** for 1 hour after its last request. Subagents MUST use their parent's **Agent subscription**.
- **route.rebind-on-quota**: The **Pool** MUST move a session to another **Agent subscription** only after a quota or sign-in refusal.
- **route.fill-first**: New sessions MUST go to the first **Agent subscription** that has room.
- **admin.sso**: The admin page MUST be behind Authentik, and MUST also ask for the management key. The model API paths MUST NOT need Authentik.
- **net.one-host**: The model API and the admin page MUST share one host, `ai.viktorbarzin.me`. Its root MUST open the admin page.
- **net.internal**: The **Pool**'s API MUST be reachable only from the home LANs, the VPN and the cluster.
- **usage.table**: A collector MUST copy every usage record from the **Pool** into the ClickHouse table `claude.pool_requests`, at least once a minute.
- **usage.no-secret**: The table MUST hold the client name parsed from the **Client key**, never the key. A record whose source is an upstream key MUST store only a hash of it.
- **usage.cache-split**: Each row MUST hold cache reads, 5-minute cache writes and 1-hour cache writes in their own columns. Writes the upstream does not split count as 5-minute writes.
- **usage.list-price**: Each row MUST hold the request's price at Anthropic's list price in USD, with fast mode at twice the rate and Haiku 5.5 prompts over 100k tokens at five times. A model without a list price MUST be priced at 0.
- **usage.ratelimit-headers**: Each row MUST hold the upstream's `anthropic-ratelimit-unified-*` and `x-codex-*` response headers, and no other header.
- **usage.by-project**: Each row MUST hold the client's session id and User-Agent, and the program it names (t3, claude-code, claude-sdk, pi, codex). The collector MUST serve each client's rolling 5h and 7d list-price spend per project, the project taken from the session's transcript folder (a T3 worktree counts as its repo), and spend per client and program.
- **limits.plans-config**: Plans and their list-price limits per rolling window, and the plan each client is held to, MUST be set in `stacks/agent-pool/main.tf`. A client with no plan named MUST be held to Max.
- **limits.metrics**: The collector MUST serve Prometheus counters of list-price USD, tokens and requests per client and model, the plan limits, each client's plan, and the last utilization each upstream sent.
- **limits.dashboard**: A Grafana dashboard MUST show each client's rolling 5h and 7d spend as a share of the plan picked in a dropdown of every configured plan, and the seats of that plan the **Pool** would need.
- **limits.history**: `claude.pool_requests` MUST also hold each user's Claude Code and pi requests from before that user's first **Pool** request, priced the same way and marked `source = 'transcript'`, and the dashboard MUST read its spend from that table, so its rolling windows reach back to the start of the session store.
- **limits.alert**: An info-severity alert MUST fire when a client's rolling 5h or 7d spend has been over its plan's limit for 10 minutes. It MUST NOT block any request.
- **ops.health-alert**: Uptime Kuma MUST alert when the **Pool**'s `/healthz` fails.
- **ops.drain**: The **Pool** MUST give running requests up to 60 seconds to finish when it stops.
- **ops.fenced**: Only Traefik, the in-cluster clients and the health monitor MUST reach the **Pool**'s port. The API host MUST serve only `/v1` and `/healthz`.
- **ops.no-open-relay**: The **Pool** MUST NOT start unless every **Client key** is in its config, because an empty key list lets every request through.
- **ops.no-transient-lockout**: One upstream 5xx MUST NOT cool an **Agent subscription** down for other clients.
- **codex.gate-kept**: The Codex budget gate MUST keep the rules in `specs/001-codex-budget/spec.md`. Its inputs change as that spec states.

### Key Entities

- **Agent subscription**: vendor, the sign-in or token the **Pool** holds, when it was added, and whether it is enabled.
- **Client key**: name (OS user or agent), the key, and where it is delivered.
- **Usage record**: time, client name, **Agent subscription**, vendor, model, input, output, reasoning and cached tokens, cache reads and writes, speed, list price, rate-limit headers, latency, and whether it failed.
- **Fallback proxy**: the user, its port, and whether it is sending direct and until when.
- **Plan**: name, and a list-price limit in USD per rolling window (5h, 7d). A plan may lack a window.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.no-client-change**: Adding or removing an **Agent subscription** changes no file outside the **Pool**'s volume.
- **outcome.all-usage-visible**: Over a week, the sum of tokens in `claude.pool_requests` for switched clients is within 5% of what the session store records for the same clients.
- **outcome.added-latency**: The **Pool** adds at most 200 ms to the time to first token, at the median.
- **outcome.rollback-fast**: Turning a stage off puts its clients back on direct sign-in for new sessions within 10 minutes.
- **outcome.fallback-works**: With the **Pool** unreachable, a new Claude Code session, a running one, a T3 turn and a pi prompt each get an answer, and the journal shows one fallback line for each.
- **outcome.fallback-overhead**: With the **Pool** up, the **Fallback proxy** adds at most 20 ms to the time to first token, at the median.
- **outcome.no-lockout**: No switch cuts the session that makes it. Each stage is tested on new sessions in each harness before it is called done.

## Assumptions

- Pooling breaks Anthropic's and OpenAI's consumer terms as written. Viktor accepts that risk. A hold shows up as `account_on_hold` when a sign-in renews.
- Behind a custom base URL, Claude Code does not fetch the Meta org's policy limits (`~/.claude/policy-limits.json`), and the **Pool** presents pi and trading-bot traffic as Claude Code on the Meta seat. Viktor accepts both.
- Each user's own setup-token stays on disk as the rollback path, so a user can still go direct by hand. `pool.single-entry` describes the configured path, not an enforced one.
- Phase 1 runs on Viktor's Meta Enterprise seat. More **Agent subscriptions** come later.
- The **Pool** leaves through the home WAN, the same address the devvm uses today.
- The **Pool** is CLIProxyAPI v8, image `docker.io/eceasy/cli-proxy-api`.
- The plan limits are community estimates for Opus 5.5 at list price, plus or minus 50%: Pro about $35 per 5h and $280 per week, Max about $175 per 5h and $1,300 per week, Ultra about $2,500 per week with no 5h window. They are replaced by measured values once a real seat sends its meters.
- Out of scope: the soonest-reset routing plugin, which waits until there are two **Agent subscriptions** per vendor; paid API fallback; enforcing per-client spend caps (the limits are simulated only).
