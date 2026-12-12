# Quickstart: check the Codex budget end to end

1. Run `cd cli && go test ./... -run CodexBudget`. Every acceptance scenario passes. Each test name cites its requirement ID.
2. Run the playbook in check mode first: `ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff`. The diff shows only the codex-budget units, the state directory and the perms unit. Then apply it.
3. Run `stat -c '%U:%G %a' /opt/codex-shared/auth.json`. It prints `…:codex-shared 660`.
4. Run `sudo systemctl start codex-budget-read`, then `homelab codex budget`. A fresh Reading shows, and its percentages match Codex's `/status` within 1 point (outcome.view-matches-codex).
5. As wizard, send a prompt in T3 Codex. It runs, and `turns.jsonl` gets a start and an end record.
6. Write a test Reading over the Allowance into a copy of the state directory, then point the gate at it with `CODEX_BUDGET_DIR`. A T3 prompt now shows the "Codex budget: ..." stop reason.
7. Run `sudo -u ancamilea -H bash -lc 'echo {} | homelab codex budget gate'`. It prints `{}` (gate.owner-exempt).
