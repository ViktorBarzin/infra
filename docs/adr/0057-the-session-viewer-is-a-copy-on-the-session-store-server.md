# 57. The Session viewer is a copy on the Session store's server

Date: 2026-12-23

## Status

Accepted (Viktor, 2026-12-23)

## Context

Viktor reads past agent sessions through SQL or a terminal only, and asked for a web page built for AI sessions. Langfuse fits: it shows each session as a tree of model calls and tool calls with tokens and cost, signs in through Authentik, and is free to self-host. It keeps its analytics in ClickHouse. The **Session store** already runs a ClickHouse server, which also holds the netsec data, and it is the only lasting record of devvm sessions and the source of `homelab claude-sessions restore`. Langfuse cannot read the **Session store**'s tables; sessions reach it only through its own recorders.

## Decision

- Langfuse keeps its data in its own `langfuse` database on the **Session store**'s ClickHouse server, under a user that can reach only that database (spec 006: store.shared-server). No second ClickHouse server.
- Langfuse is a copy. The **Session store** stays the lasting record. Langfuse's ClickHouse data is not backed up and does not expire; it is rebuilt by replaying transcripts (store.no-backup, backfill.*).
- Langfuse does not replace the **Session store**, and the store is not retired: netsec, restore and `homelab reflect` depend on it.

## Consequences

- One server to run, back up and upgrade. Langfuse's load shares 6 Gi of memory with transcript queries and the netsec inserts; the memory cap rose from 3.4 GB to 5.2 GB.
- Losing the server loses the viewer and the store together; the store's backup restores the store, then a backfill restores the viewer.
- claude-agent-service sessions have no transcript in the **Session store**, so their copy in Langfuse is the only one and is not backed up.
- A Langfuse upgrade runs its migrations on this server. Read its release notes for ClickHouse changes before an upgrade.
