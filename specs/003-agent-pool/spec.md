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

### Edge Cases

- The **Pool** restarts during a long answer. The stream is cut. The **Pool** waits up to 60 seconds for running requests before it stops.
- Viktor adds an **Agent subscription** in the admin page, and the pod is then rebuilt on a new volume. The daily backup in Vault restores it.
- A client sends its own setup-token instead of a **Client key**. The **Pool** refuses it, so a setup-token can never be passed through.
- A session is bound to an **Agent subscription** that hits its limit mid-session. The **Pool** moves the session to another **Agent subscription** only on a quota refusal, and the prompt cache starts again there.
- The usage table is down. The collector keeps records in memory and retries. Records older than the **Pool**'s 1-hour retention can be lost, and the collector logs how many.
- The Meta Enterprise seat sets an org policy for Claude Code. Claude Code does not fetch org policy behind a custom base URL, so that policy stops applying to switched users.

## Requirements *(mandatory)*

### Functional Requirements

- **pool.single-entry**: Every devvm harness (Claude Code, T3, pi, Codex), the auto-learn judge, claude-agent-service, t3-afk and trading-bot MUST reach Anthropic and OpenAI models only through the **Pool** once switched.
- **pool.breakglass-direct**: claude-breakglass MUST NOT use the **Pool**. It keeps its own direct setup-token.
- **pool.client-key-required**: The **Pool** MUST refuse with 401 every model request that does not carry a known **Client key**.
- **pool.no-passthrough**: The **Pool** MUST send each request upstream with an **Agent subscription** it holds, never with a credential the client sent.
- **key.per-principal**: Each devvm user and each in-cluster agent MUST have its own **Client key**, stored in Vault at `secret/agent-pool`.
- **key.names-principal**: Each **Client key** MUST start with `pool-<name>-`, where name is the OS user or the agent.
- **key.delivery**: The provisioner MUST write each switched user's **Client key** to `~/.config/agent-pool/client-key`, mode 0600, and point that user's Claude Code and pi at the **Pool**. In-cluster agents MUST get their key through ESO.
- **switch.per-user**: The roster key `agent_pool` MUST switch one devvm user to the **Pool** or back. Turning it off MUST remove the **Pool** settings, so the user's own setup-token signs in again.
- **switch.no-restart**: A switch MUST NOT restart a running session or service. Claude Code reloads its settings while it runs, so a running session follows the switch on its next request, both ways.
- **sub.runtime**: **Agent subscriptions** MUST be added and removed in the **Pool**'s admin page, with no Terraform change and no client change.
- **sub.phase1-claude**: The **Pool** MUST start with one Claude **Agent subscription**: a setup-token minted only for it, read from Vault.
- **sub.phase1-codex**: The **Pool** MUST hold the **Shared Codex account** sign-in. The devvm copy in `/opt/codex-shared/auth.json` and its backup unit MUST be retired.
- **sub.backup**: A daily job MUST copy the **Pool**'s stored sign-ins to Vault, and a new volume MUST be filled from that copy.
- **route.affinity**: The **Pool** MUST keep a session on one **Agent subscription** for 1 hour after its last request. Subagents MUST use their parent's **Agent subscription**.
- **route.rebind-on-quota**: The **Pool** MUST move a session to another **Agent subscription** only after a quota or sign-in refusal.
- **route.fill-first**: New sessions MUST go to the first **Agent subscription** that has room.
- **admin.authentik**: The admin page MUST sit on its own host behind Authentik, and MUST also ask for the management key.
- **net.internal**: The **Pool**'s API MUST be reachable only from the home LANs, the VPN and the cluster.
- **usage.table**: A collector MUST copy every usage record from the **Pool** into the ClickHouse table `claude.pool_requests`, at least once a minute.
- **usage.no-secret**: The table MUST hold the client name parsed from the **Client key**, never the key. A record whose source is an upstream key MUST store only a hash of it.
- **ops.health-alert**: Uptime Kuma MUST alert when the **Pool**'s `/healthz` fails.
- **ops.drain**: The **Pool** MUST give running requests up to 60 seconds to finish when it stops.
- **ops.fenced**: Only Traefik, the in-cluster clients and the health monitor MUST reach the **Pool**'s port. The API host MUST serve only `/v1` and `/healthz`.
- **ops.no-open-relay**: The **Pool** MUST NOT start unless every **Client key** is in its config, because an empty key list lets every request through.
- **ops.no-transient-lockout**: One upstream 5xx MUST NOT cool an **Agent subscription** down for other clients.
- **codex.gate-kept**: The Codex budget gate MUST keep the rules in `specs/001-codex-budget/spec.md`. Its inputs change as that spec states.

### Key Entities

- **Agent subscription**: vendor, the sign-in or token the **Pool** holds, when it was added, and whether it is enabled.
- **Client key**: name (OS user or agent), the key, and where it is delivered.
- **Usage record**: time, client name, **Agent subscription**, vendor, model, input, output, reasoning and cached tokens, latency, and whether it failed.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.no-client-change**: Adding or removing an **Agent subscription** changes no file outside the **Pool**'s volume.
- **outcome.all-usage-visible**: Over a week, the sum of tokens in `claude.pool_requests` for switched clients is within 5% of what the session store records for the same clients.
- **outcome.added-latency**: The **Pool** adds at most 200 ms to the time to first token, at the median.
- **outcome.rollback-fast**: Turning a stage off puts its clients back on direct sign-in for new sessions within 10 minutes.
- **outcome.no-lockout**: No switch cuts the session that makes it. Each stage is tested on new sessions in each harness before it is called done.

## Assumptions

- Pooling breaks Anthropic's and OpenAI's consumer terms as written. Viktor accepts that risk. A hold shows up as `account_on_hold` when a sign-in renews.
- Behind a custom base URL, Claude Code does not fetch the Meta org's policy limits (`~/.claude/policy-limits.json`), and the **Pool** presents pi and trading-bot traffic as Claude Code on the Meta seat. Viktor accepts both.
- Each user's own setup-token stays on disk as the rollback path, so a user can still go direct by hand. `pool.single-entry` describes the configured path, not an enforced one.
- Phase 1 runs on Viktor's Meta Enterprise seat. More **Agent subscriptions** come later.
- The **Pool** leaves through the home WAN, the same address the devvm uses today.
- The **Pool** is CLIProxyAPI v8, image `docker.io/eceasy/cli-proxy-api`.
- Out of scope: the soonest-reset routing plugin, which waits until there are two **Agent subscriptions** per vendor; paid API fallback; per-client spend caps.
