# Quickstart checks: Session viewer

Run after each stage of [plan.md](./plan.md). Each check names the requirement it proves.

1. **store.shared-server**: `homelab claude-sessions sql` as admin: the `langfuse` user lists only `langfuse.*` tables; `SELECT count() FROM claude.lines` as `langfuse` is refused.
2. **store.archive-unharmed**: `systemctl status claude-sessions-ingest.service` shows the last run succeeded; `homelab netsec sql "SELECT count() FROM netsec.flows WHERE ts > now() - INTERVAL 10 MINUTE"` returns rows; Grafana "Agent pool limits" loads.
3. **access.ui-public**, **access.home-login-only**: open `https://langfuse.viktorbarzin.me` from outside the LAN; Authentik asks for sign-in; Langfuse shows only the Authentik button.
4. **access.intake-inside-only**: from outside, `curl -s -o /dev/null -w '%{http_code}' https://langfuse.viktorbarzin.me/api/public/health` is 403; from the devvm, `https://langfuse-ingest.viktorbarzin.me/api/public/health` is 200.
5. **sources.devvm-claude**, **viewer.session-tree**, **viewer.usage-per-call**: run a Claude Code session that calls a tool and a subagent; within 2 minutes it is in wizard's organisation with the tool call, the subagent, tokens by kind and cost.
6. **sources.devvm-pi**, **sources.devvm-codex**, **viewer.program-label**: one prompt each in pi and Codex; both appear, tagged `pi` and `codex`.
7. **access.org-per-person**, **outcome.private**: sign in as emo (`homelab browser as`); only his organisation is listed.
8. **sources.agents**: run a claude-agent-service job; it appears in Agents.
9. **sources.never-blocks**: with the Langfuse web pods scaled to 0, a Claude Code turn ends without an error, at most 5 s later than usual.
10. **backfill.last-30-days**, **backfill.no-duplicates**, **outcome.complete-30-days**: compare session counts for the last 30 days in `claude.lines` and in Langfuse; run the backfill again; counts do not change.
11. **store.no-backup**: the next nightly backup log lists only `claude` and the netsec rollups.
