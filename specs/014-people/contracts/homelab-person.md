# Contract: `homelab person`

```text
homelab person show <person> [--json]
homelab person grant <person> <property> [--set key=value]... [--dry-run]
homelab person revoke <person> <property> [--dry-run]
homelab person export --json          # read only; used by the provisioner and the playbook
homelab person import --from-roster   # one-off migration (R7), removed with roster.yaml
```

`<property>` is `t3`, `cloud`, `k8s-tier:<admin|power-user|namespace-owner>`, `namespace:<ns>` or `app:<group name>`.

## Behaviour

- `show`: one line per Property: name, state (`granted`, `granted, not working: ...`, `not granted`) and settings. `--json` prints the same as one object. Exit 0 when every Grant works, 1 when one does not, 2 on an error (Authentik or Cloud unreachable, ambiguous Person).
- `grant` / `revoke`: validate, then print each step as `<step>: done | already | failed: <reason>`, then the `show` line for that Property. Exit 0 when every step is `done` or `already`. `--dry-run` prints the steps and changes nothing. Admins only (Vault read of `secret/authentik#tf_api_token`).
- `export --json`: `{"persons": {"<os_user or k8s_user>": {...}}}` in the shape `roster_engine.load_roster` and the stacks expect. Exit non-zero, printing nothing on stdout, on any API error or when `T3 Users` has no member (`provision.no-empty-read`).

## Steps per Property

| Property | grant | revoke |
|---|---|---|
| `t3` | add to `T3 Users`; write `homelab.t3`; start a provisioning run; apply `t3code`, `authentik`, `cloudflared`, `agent-pool` when their inputs changed; move returning T3 data first (`t3.returning-data-moved`) | remove from `T3 Users`; start a provisioning run (stops the T3 server; data stays) |
| `cloud` | Cloud `POST /api/v1/users` with the Person's own email as the vouch | Cloud's revoke for that User |
| `k8s-tier:*`, `namespace:*` | group membership; write `homelab.k8s`; apply `vault`, `rbac`, `external-secrets`, `cloudflared` | group membership removed; the same applies |
| `app:*` | group membership only | group membership removed |
