# Quickstart: check the Codex budget end to end

1. Run `cd cli && go test ./... -run CodexBudget`. Each test name cites its requirement ID.
2. Run the playbook in check mode first: `ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff`, then apply it.
3. Run `stat -c '%U:%G %a' /opt/codex-shared/auth.json`. It prints `…:codex-shared 660`.
4. Run `sudo systemctl start codex-budget-read`, then `homelab codex budget`. A fresh Reading shows, and its percentages match Codex's `/status` within 1 point (outcome.view-matches-codex).
5. Run `grep -c 'codex budget' /etc/codex/hooks.json`. It prints `0` (no-gate).

## Burndown acceptance check after implementation (proposed)

1. In T3, run `/usage-limits` and compare the reported windows to `homelab codex budget` at the same reading.
2. Select `$codex-pace` from the skill menu. Check the timestamp, both windows and advice at 390 and 728 px. Select the previous window and return to the current one.
3. Replay story 2 with saved inputs, including a stale reading and a reached limit.

## Automatic selection checks after implementation (proposed)

Use a fake clock, saved readings and a recording delegate in place of live launches. Run the story 3 examples through the council and standalone paths. Verify that every automatic launch has its own check. Change the reading between review and implementation and inspect the resulting file assignment. Replay the same question from another user's session and from the same model family. Confirm both leave the existing selection alone. Verify an explicit request is never blocked.
