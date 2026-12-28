# ADR-0065: The service dependency graph comes from drift-detection and reaches agents unasked

- Status: accepted (2026-12-28; the hook part stays off, see Rollout)
- Date: 2026-12-27
- Related: ADR-0014 (Goldmane edges), ADR-0058 (restart groups), `.woodpecker/drift-detection.yml`, `stacks/goldmane-edge-aggregator`, `scripts/workstation/agent-hooks/`, `GLOSSARY.md` (Service dependency graph)

## Context

Agents answer "what breaks if X goes down" by reading prose in `.claude/reference/service-catalog.md` or by guessing. `homelab edges` already holds every Observed Edge since the Goldmane aggregator started, but no agent definition mentions it, so agents do not use it. Dependencies that never show up as traffic between pods, such as NFS volumes, Authentik forward-auth, Vault secrets and database roles, are recorded nowhere as data. The 300 Terragrunt `dependency` blocks set apply order only (all `skip_outputs = true`) and say nothing about runtime dependencies.

## Decision

- **A Service is a namespace**, the key Goldmane edges already use, so every edge kind joins on one key. A dependency outside the cluster is `<kind>:<address>`, such as `nfs:192.168.1.127`.
- **Three edge kinds.** Observed Edges come from Goldmane as today. Declared Edges come from plan and state JSON that CI produces, so no HCL parser is needed. CI sends them to the aggregator, which is the only writer of the graph tables; the CI image has no Postgres client. Live Edges come from the cluster's configuration. Both are refreshed by CI: the master apply pipeline for the stacks it applied, and the nightly drift-detection run for every stack. Infra changes rarely, so nothing polls.
- **Edge Drift is drift.** A Declared Edge with no Live Edge, or the reverse, goes into the nightly drift report and alerts through the existing `DriftUnaddressed` path. Observed Edges never count as Edge Drift.
- **Storage** is a second table in the `goldmane_edges` database. `homelab edges --dependents <service>` merges the three kinds, and the aggregator serves the merged graph as JSON on an internal-only endpoint.
- **Delivery needs no action from the agent.** A PreToolUse hook on mutating commands (tg/homelab tf apply|destroy, kubectl delete|rollout restart|scale|drain|cordon, helm, homelab restart/maintenance) adds the target's direct Dependents with their edge kind, a count of second-hop Dependents and the graph's age. It informs and never blocks. It fetches the graph on demand with a conditional request and keeps the last copy, so it costs nothing while the graph is unchanged and still answers when pg-cluster or the endpoint is down. No timer runs on the devvm. claude-agent-service adds one hop in both directions to the alert-fixer prompt; issue-responder and post-mortem get the graph through their agent definitions and the hook. Pi gets no hook: its PreToolUse path can only block.
- **Rollout is gated by an eval.** 20 blast-radius questions from past post-mortems, a blind agent with and without the graph. The hook ships only if the graph answers at least 4 more correctly; otherwise only `homelab edges --dependents` stays. The 2026-12-28 run scored 4 correct with the graph and 6 without, and 4 against 4 after the graph fix (`docs/benchmarks/service-graph-eval/verdict.md`), so the hook is off and the CLI and the alert-fixer prompt section ship.

## Considered options

- **A hand-written dependency list per service.** Rejected: nothing checks it, so it drifts from the cluster.
- **Parsing HCL per module pattern.** Rejected: every module shape (ingress_factory, nfs_volume, tanstack_app) needs its own parser. The plan JSON already has resolved values and resource addresses.
- **Polling: live extraction every 15 minutes, or a devvm timer every 5.** Rejected: infra changes rarely and every change goes through CI, so CI is the refresh trigger. The hook shows the graph's age.
- **CI bakes the graph into an image.** Rejected: ADR-0002 forbids image builds in the cluster, so it would take a GitHub Actions hop for one JSON file. The aggregator already has the database.
- **A blocking or confirming hook.** Rejected: it would stop unattended agents, and agents learn to work around hooks that block.
- **A knowledge graph for agent memory.** Rejected on evidence: in claude-memory-mcp the concept graph added nothing over dense recall at any weight.
