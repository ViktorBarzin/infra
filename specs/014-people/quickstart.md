# Quickstart: check People and their Grants end to end

Run from an admin's devvm session with a Vault token.

1. Before the migration: `homelab person export --json` after `homelab person import --from-roster` reproduces `scripts/workstation/roster.yaml` and Vault `k8s_users`; the diff printed by the import is empty.
2. Each switched stack: `homelab tf plan <stack>` shows no changes (`vault`, `rbac`, `authentik`, `external-secrets`, `cloudflared`, `t3code`, `agent-pool`, `forgejo-acl`).
3. Provisioner: `sudo t3-provision-users --dry-run` prints the same actions before and after its switch.
4. `homelab person show anca` reports the items in spec User Story 1, scenario 1 (`outcome.show-matches-anca`) and exits 0.
5. A test Person (an Authentik account made for the test, no data): `homelab person grant <test> t3 --set t3_port=3777 --set t3_host=t3-test ...`, then their host answers after sign-in and `show` exits 0. `revoke` then grant again: the host refuses, then answers, and their T3 data is unchanged.
6. Authentik unreachable (block its address for the test run): `homelab person export` exits non-zero with no output, and a provisioner run changes nothing.
7. Search: `git grep -n 'k8s_users\|roster.yaml'` finds only history and docs that describe the move (`outcome.one-place`).
