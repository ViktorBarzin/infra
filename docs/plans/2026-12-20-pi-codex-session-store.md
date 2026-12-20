---
status: built
plan: true
---

# Pi and Codex sessions in the session store

Today `homelab claude-sessions` can search Claude sessions only. After this plan, admins can search Pi and Codex sessions too, and a rebuilt devvm gets Pi's history back.

<p class="swatches"><span style="--c:#a5d8ff">users</span> <span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#d3f9d8">new part</span></p>

## The whole system

The hourly ingest reads three homes and writes one table set per harness.

```excalidraw
[
  {"type": "rectangle", "id": "homes", "x": -30, "y": -60, "width": 300, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": -16, "y": -50, "text": "Each user's home", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "claude", "x": 0, "y": 0, "width": 240, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "~/.claude/projects", "fontSize": 16}},
  {"type": "rectangle", "id": "codex", "x": 0, "y": 110, "width": 240, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "~/.codex/sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "pi", "x": 0, "y": 220, "width": 240, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "~/.pi/agent/sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "ingest", "x": 360, "y": 100, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "claude-sessions ingest\n(hourly, root)", "fontSize": 16}},
  {"type": "rectangle", "id": "db", "x": 650, "y": -60, "width": 340, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 664, "y": -50, "text": "ClickHouse, database claude", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "tc", "x": 690, "y": 0, "width": 260, "height": 60, "backgroundColor": "#b2f2bb", "label": {"text": "lines, blocks, sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "tx", "x": 690, "y": 90, "width": 260, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "codex_lines, _blocks, _sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "tp", "x": 690, "y": 180, "width": 260, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "pi_lines, _blocks, _sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "all", "x": 690, "y": 270, "width": 260, "height": 50, "backgroundColor": "#d3f9d8", "label": {"text": "view all_sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "admins", "x": 360, "y": 380, "width": 220, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "admins: claude-sessions sql", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "claude"}, "end": {"id": "ingest"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "codex"}, "end": {"id": "ingest"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "pi"}, "end": {"id": "ingest"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "ingest"}, "end": {"id": "tc"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "ingest"}, "end": {"id": "tx"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "ingest"}, "end": {"id": "tp"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "admins"}, "end": {"id": "all"}, "strokeColor": "#6741d9", "label": {"text": "SELECT", "fontSize": 16}}
]
```

| Source file | Table | Derived by ClickHouse |
|---|---|---|
| `~/.claude/projects/**/*.jsonl` | `lines` | `blocks`, `sessions` (unchanged) |
| `~/.codex/sessions/**/rollout-*.jsonl` | `codex_lines` (was `home_lines`) | `codex_blocks` from `response_item`; tokens from `token_count` |
| `~/.pi/agent/sessions/**/*.jsonl`, subagent runs included | `pi_lines` | `pi_blocks` from `message`; cost from `usage.cost.total` |
| every other file under the three homes | `home_files`, `home_lines` | none |

Each new table stores every line, abandoned branches included, as `lines` does. `all_sessions` joins the three session views with a `harness` column. The Claude tables and their queries stay as they are. The `ingest` user gets INSERT on the two new tables.

## Rebuild

`restore --rebuild` writes each home back before the ingest starts for that user.

| Under `~/.pi/agent` | On a rebuild |
|---|---|
| `sessions/` | restored |
| `settings.json`, `fabric.json`, `trust.json`, `extensions/` | restored |
| `missions/`, `fabric/`, `skills/`, `pi-subagents/`, `pi-web-access/` | restored: extension state |
| `auth.json`, `mcp-auth.json`, `models.json`, `models-store.json`, `mcp.json`, `web-search.json` | never stored: credentials |
| `npm/`, `git/` | never stored: Pi installs packages at start |
| `pi-blackhole/` | never stored: runtime queue state |

`subagent-artifacts/` transcripts are kept in `home_lines`, and the rest of its files in `home_files`.

Codex rollouts are restored from `codex_lines`. `safeRel` accepts `.pi/agent/` paths.

## Usage report

`homelab claude-usage` also reads `~/.pi/agent/sessions` and shows a harness column. Pi records the cost of each reply, so the report adds that cost and does not compute it.

## Steps

| # | Step | Done when |
|---|---|---|
| 1 | ADR-0051 extends ADR-0039 to Pi and Codex | merged |
| 2 | Schema: `pi_*` and `codex_*` tables, views, grants | `homelab tf apply claude-sessions`; `homelab claude-sessions schema` lists them |
| 3 | Ingest: Pi and Codex parsers, routing, tests from saved session files | `go test ./...` passes |
| 4 | Backfill: copy Codex rows from `home_lines` into `codex_lines`, then drop them from `home_lines` | the row counts match |
| 5 | Restore: `.pi/` paths and exclusions, Codex from `codex_lines` | a rebuild drill restores one Pi and one Codex session |
| 6 | `claude-usage` harness column | Pi cost for 2026-12-18 matches the session files |
| 7 | Docs: `claude-session-store.md`, `homelab-cli.md` | merged |

## Commands

```sh
homelab tf apply claude-sessions
sudo systemctl start claude-sessions-ingest.service
homelab claude-sessions sql "SELECT 'pi' AS harness, count() FROM claude.pi_sessions UNION ALL SELECT 'codex', count() FROM claude.codex_sessions"
homelab claude-usage --user wizard
```
