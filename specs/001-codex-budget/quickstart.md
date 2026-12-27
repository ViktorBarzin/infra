# Quickstart: check the Codex budget end to end

1. Run `cd cli && go test ./... -run CodexBudget`. Every acceptance scenario passes. Each test name cites its requirement ID.
2. Run the playbook in check mode first: `ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff`. The diff shows only the codex-budget units, the state directory and the perms unit. Then apply it.
3. Run `stat -c '%U:%G %a' /opt/codex-shared/auth.json`. It prints `…:codex-shared 660`.
4. Run `sudo systemctl start codex-budget-read`, then `homelab codex budget`. A fresh Reading shows, and its percentages match Codex's `/status` within 1 point (outcome.view-matches-codex).
5. As wizard, send a prompt in T3 Codex. It runs, and `turns.jsonl` gets a start and an end record.
6. Write a test Reading over the Allowance into a copy of the state directory, then point the gate at it with `CODEX_BUDGET_DIR`. A T3 prompt now shows the "Codex budget: ..." stop reason.
7. Run `sudo -u ancamilea -H bash -lc 'echo {} | homelab codex budget gate'`. It prints `{}` (gate.owner-exempt).

## Burndown acceptance check after implementation

1. In T3, run `/usage-limits` and compare the reported windows to `homelab codex budget` at the same reading.
2. Select `$codex-pace` from the skill menu. Check the timestamp, both windows, reserve and advice at 390 and 728 px. Select the previous window and return to the current one.
3. Run `cd cli && go test ./...` from the repo root. Replay story 7 with saved inputs, including a stale reading and a closed gate. Check the refusal text without consuming a live allowance.

## Automatic selection checks after implementation

Use a fake clock, saved readings and a recording delegate in place of live launches. Run the story 8 examples through the council and standalone paths. Verify that every automatic launch has its own check. Change the reading between review and implementation and inspect the resulting file assignment. Replay the same question from another user's session and from the same model family. Confirm both leave the existing selection alone. Verify an explicit request remains subject to the ordinary gate.
