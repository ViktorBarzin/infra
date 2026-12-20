# ADR-0051: Pi and Codex sessions are kept in the session store

- Status: accepted
- Date: 2026-12-20
- Extends: ADR-0039
- Related: `docs/plans/2026-12-20-pi-codex-session-store.md`, `docs/architecture/claude-session-store.md`, `cli/claude_sessions_agents.go`, `cli/claude_sessions_restore.go`, `cli/cmd_claude_usage.go`

## Context

Pi and Codex are in daily use on the devvm beside Claude Code. ADR-0039 made every Claude session searchable in ClickHouse. Pi and Codex sessions are not. Codex rollouts reach the store only as opaque lines in `claude.home_lines`, with no session id, blocks or tokens. Pi is not read at all, so a devvm rebuild loses `~/.pi`: its session history, settings and extension state.

## Decision

1. **One table set per harness.** Pi lines go to `claude.pi_lines`, Codex rollout lines to `claude.codex_lines`. Each has its own blocks table, filled by a materialized view, and a session view: `pi_blocks` and `pi_sessions`, `codex_blocks` and `codex_sessions`. As in `claude.lines`, the ingester sends where a line came from and the line, and ClickHouse computes the other columns from `raw`.
2. **One view across harnesses.** `claude.all_sessions` joins `sessions`, `pi_sessions` and `codex_sessions` with a `harness` column (`claude`, `pi`, `codex`).
3. **The Claude tables do not change.** `lines`, `blocks`, `sessions`, `requests`, `model_costs`, `files`, `home_files` and `home_lines` keep their columns, and every existing query keeps working.
4. **The names stay.** The store, the stack, the ClickHouse database `claude` and the verb `homelab claude-sessions` keep their names.
5. **Pi history is restored.** The ingest reads `~/.pi/agent`, and `homelab claude-sessions restore` writes it back on a rebuild, except credentials and package caches.
6. **Pi cost is summed, never computed.** Pi records `usage.cost.total` on each assistant reply, `usage` entry, compaction and branch summary. `pi_sessions.cost_usd` and `homelab claude-usage` add those numbers. A tool result's `usage` is the cost of a child run that its own file already holds, so it is never counted.
7. **Codex has no cost.** Codex records tokens only, so `codex_sessions.cost_usd` is NULL. `homelab claude-usage` counts Claude and Pi, not Codex.

## Considered options

- **One shared table for all harnesses.** We rejected it. The three line formats share no fields beyond a timestamp, so each column would need a branch per harness, and the existing Claude queries would have to filter by harness.
- **Rename the store and the verb to something harness-neutral.** We rejected it. A rename touches docs, systemd units, Vault paths, alerts and the habits of everyone who uses the verb, and it adds no capability.

## Consequences

- A Pi fork copies its parent's lines byte for byte and then adds its own, so those lines are stored twice. That holds for an oracle fork under the session directory and for a `/fork` or `/clone`, which is a new main file with a new session id. `pi_sessions` and `claude-usage` count each line once per user (by a hash of `raw`), in the session that started first, so the inherited cost stays with the parent. A query over `pi_lines` has to do the same, or sum from `pi_sessions`.
- A forked Codex rollout repeats its parent's events and goes on from the parent's running totals. `codex_sessions` counts only the rollout's own part, from its first own `task_started`, and subtracts the totals it inherited.
- The `ingest` user gets `INSERT` on `claude.pi_lines` and `claude.codex_lines`. The views run as `default`, as `blocks_mv` does. The `reader` grant `SELECT ON claude.*` covers the new objects.
- On 2026-12-20 the Codex rollout rows were copied from `home_lines` into `codex_lines` with their generations, then deleted from `home_lines`. The ingest goes on appending to the same generations, so there is no gap. The sequence is in `docs/runbooks/restore-claude-sessions.md`.
- `homelab claude-usage` reads `~/.pi/agent/sessions` from disk and shows one block per user and harness. Pi subagent runs and forks count toward the parent session's tokens and cost, not as sessions.
