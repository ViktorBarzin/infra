# Plan: cut agent token spend

Status: approved by Viktor 2026-12-30 (grilling session). Terms: GLOSSARY.md, "The agent pool" (**Main thread**, **Background agent**, **Speed**).

Wizard and emo spent $73k at list price in 90 days, and T3 spend went from $380 to $3,400 a day after fast mode reached T3 on 2026-12-21. Most of that money buys speed that no person waits for, and context that agents carry but do not need.

## Where the money goes and what each change stops

| # | Change | Where | Est. saving per 90 days |
|---|---|---|---|
| 1 | A **Background agent** runs at standard **Speed**. The Fallback proxy removes fast from each request that has the `x-claude-code-agent-id` header. A **Main thread** keeps its fast choice. | `scripts/workstation/agent_pool_fallback.py` | ~$43k |
| 2 | Each repo's AGENTS.md is 40k characters or less. History moves to `docs/`. One pass, no check. | realestate-crawler (474k), cloud (192k), others over 40k | $6-9k |
| 3 | Agents compact at 300k tokens of context. | managed settings `autoCompactWindow` | ~$3k |
| 4 | A **Background agent** can wait up to 9 minutes in one Bash call. sleep-guard stops blocking Monitor. | sleep-guard hook | ~$3k |
| 5 | Build-pool dispatch and land run as code. An agent runs only on a conflict or a failed check. | `homelab work` | $2-3k |
| 6 | `homelab memory recall` gives short results by default. `homelab <group> --help` lists the group's verbs. | `cli/` | ~$0.6k |
| 7 | pstack skills with no use in 90 days are off. | pstack config | up to $2k |
| 8 | Research: are devvm test, e2e and terraform jobs slow because of disk contention? | `docs/research/` | decides build placement later |

## Facts the plan rests on

- Fast is 2.1-2.6x faster per model call for 2x the price (p50 1.9 s against 4.0 s, 10 days, 176k requests).
- A **Background agent** spends about 18% of its wall time in model calls. It spends 60% polling its own background jobs and 21% in builds and tests.
- Claude Code has no per-subagent speed setting. A subagent request carries `x-claude-code-agent-id`; a main-thread request does not (tested 2026-12-30, Claude Code 2.1.358).
- emo keeps fast mode on his main threads (Viktor, 2026-12-30).

## Order and check

Build in the table's order, one landing per change. Before and after each change, run `homelab reflect` and read the fast share in `claude.pool_requests`.
