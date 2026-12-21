# ADR-0052: Agents reach models through one Pool

- Status: accepted
- Date: 2026-12-21
- Supersedes: the per-user Claude identity rule of 2026-06-20 (`docs/architecture/multi-tenancy.md`)
- Related: `specs/003-agent-pool/spec.md`, `docs/architecture/agent-pool.md`, `stacks/agent-pool`

## Context

On 2026-06-20 we decided that every devvm user signs in to Claude with their own Enterprise identity, and we removed the shared `CLAUDE_CODE_OAUTH_TOKEN`. By December every active user ran on a setup-token minted from Viktor's one Meta seat, so the identity at Anthropic was already shared. Only the OS user still told users apart.

Viktor plans to move from the Meta seat to paid subscriptions, whose number will change over time. He does not want any client's setup to depend on how many subscriptions exist or whose they are. He also wants one place that shows all usage.

## Decision

1. **One Pool.** CLIProxyAPI runs in the cluster and holds every Agent subscription. Every devvm harness and in-cluster agent reaches Anthropic and OpenAI through it, except claude-breakglass, which stays direct so that a broken Pool can be repaired.
2. **Clients hold Client keys, not sign-ins.** Each OS user and each agent has its own key. The key names who made a request. Which Agent subscription served it is the Pool's choice.
3. **Agent subscriptions are runtime state.** They are added and removed in the Pool's admin page and backed up to Vault hourly, like Cloud's invite codes. Terraform owns the rest: config, Client keys, routing, and the phase-1 setup-token.
4. **Attribution comes from the OS user and the Client key**, both in the session store and in `claude.pool_requests`.
5. **Each user's setup-token stays** as the rollback path. Switching a user off the Pool puts their own token back in charge on the next request.

## Considered options

- **Keep per-user sign-ins.** Rejected: every new subscription would mean changing someone's setup, and usage would stay split across accounts.
- **LiteLLM in watch-only mode** (memory of 2026-09-25). Rejected for this goal: each client keeps its own sign-in, so subscriptions stay tied to people.
- **Put the Client key in a per-user env file** read by systemd units. Rejected: T3 reads it only when `t3-serve@<user>` starts, so switching T3 would cut its running sessions. `~/.claude/settings.json` is read at each request instead.

## Consequences

- Pooling breaks Anthropic's and OpenAI's consumer terms as written. A hold would stop every client at once.
- Behind a custom base URL, Claude Code does not fetch the Meta org's policy limits, and the Pool presents pi and trading-bot traffic as Claude Code.
- The Pool is a single pod in front of every agent. Its health check, drain budget and weekly upgrade window are in the architecture doc.
- `multi-tenancy.md` and `docs/runbooks/claude-auth-renew-workstation.md` no longer describe the whole sign-in path: a user on the Pool signs in with a Client key, and their own setup-token is only the rollback path.
