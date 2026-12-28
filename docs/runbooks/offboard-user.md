# Runbook: Offboard a User

Removing a user can span two surfaces — the **in-cluster** namespace-owner model
(Vault `k8s_users` / RBAC / namespace) and the **devvm Workstation** (roster /
OS account / t3 instance). Both are **staged**: a *reversible cut* (revoke access,
delete nothing) first, then an explicit, gated *destructive removal*. Do the
reversible cut immediately; only do the destructive step once you're sure.

> Architecture: `../architecture/multi-tenancy.md`. Workstation design:
> `../plans/2026-06-07-multi-user-workstation-design.md`.

---

## Part A — DevVM Workstation offboarding

Driven by removing the user's entry from `infra/scripts/workstation/roster.yaml`.
`roster_engine.py offboard_plan` computes the staged actions (reversible cut vs the
gated `userdel_archive`, which is **never** auto-applied).

### A1. Reversible cut (revoke access; delete nothing)

**As of 2026-08-17 this is one action: remove them from the Authentik `T3 Users`
group.** Membership is the source of truth for who has devvm access, and the rest
follows on its own. Design:
`../plans/2026-08-17-t3-membership-driven-provisioning-design.md`.

1. **Remove them from `T3 Users`** in Authentik (UI or API). Nothing else is
   needed for the cut. While you are there, check their other groups
   (`GET /api/v3/core/users/?search=<login>` → `groups_obj`): `T3 Users` is
   normally the only devvm door, but `Home Server Admins` reaches the web terminal
   at `terminal.viktorbarzin.me` and is not managed in this repo.

Then, without you:

- **within 15 minutes** — `t3-membership-sync` (Woodpecker cron; also runnable by
  hand for an immediate landing) comments their row out of `roster.yaml`, commits
  it, and posts what it did to `#alerts`.
- **within the hour** — the devvm reconcile reads that committed roster,
  regenerates `/etc/ttyd-user-map` + `/etc/t3-serve/dispatch.json` without them
  (`t3-dispatch` then answers **403** on their T3 host, `t3-<user>.viktorbarzin.me`), uninstalls their T3 user service (`t3 service uninstall`; `~/.t3` is kept), disables `playwright-mcp@`,
  `playwright-snapshot-refresh@`, `claude-auth-sync@` and `tl-t3-sync@`, and locks
  the login. Their account, home, clones, sticky ports and Vault backups are all
  left in place.

`sudo /usr/local/bin/t3-provision-users` runs that second half immediately if you
do not want to wait. Two things to expect while watching: `t3-dispatch` re-reads
its table on a **60-second tick**, so for up to a minute a removed user gets a
**500** (their entry is still cached and the session mint fails) rather than a 403
— verified 2026-08-17 while cutting `ancamilea`. And the reconcile now acts on the
**committed** roster, so a working tree that is behind no longer matters.

Their T3 host stays defined until someone removes it: the commented-out row no
longer has `t3_host`, so the next `stacks/t3code` apply drops the host, and their
`{"users": [...]}` entry comes out of `stacks/authentik/forward-auth-apps.json` by
hand (then apply `stacks/authentik`). CI does not apply `stacks/t3code` for a
roster-only commit. Until then nothing answers on the host: the dispatch has no
entry for them and their T3 user service is uninstalled.

An admin (`tier: admin`) is never cut by a membership diff: group membership is
exactly what it would revoke, and an admin locked out cannot undo it. They are
reported as `protected` in the sync's output instead.

2. **Revoke git + group access** *(still manual — Forgejo is not part of the sync)*:
   ```bash
   # legacy secret-bearing group, if they were ever in it
   sudo gpasswd -d <os_user> code-shared
   # the shared ChatGPT login in /opt/codex-shared (admins and power users)
   sudo gpasswd -d <os_user> codex-shared
   # drop write access to the infra repo
   curl -X DELETE -H "Authorization: token <admin_pat>" \
     https://forgejo.viktorbarzin.me/api/v1/repos/viktor/infra/collaborators/<forgejo_login>
   # if they were whitelisted for direct master push, remove them from the
   # branch-protection whitelists (PATCH with the remaining usernames)
   curl -X PATCH -H "Authorization: token <admin_pat>" -H 'Content-Type: application/json' \
     https://forgejo.viktorbarzin.me/api/v1/repos/viktor/infra/branch_protections/master \
     -d '{"push_whitelist_usernames":["viktor"],"merge_whitelist_usernames":["viktor"]}'
   # revoke their devvm git PAT (token name devvm-git; devvm-infra-git or
   # devvm-fixer-issues for tokens minted before 2026-11-15; admin PAT may
   # manage other users' tokens, verified 2026-06-10; the CLI has no delete.
   # If the API refuses, delete the row: `homelab k8s db forgejo --mysql --
   # "DELETE t FROM access_token t JOIN user u ON u.id=t.uid WHERE
   # u.lower_name='<forgejo_login>' AND t.name='<token name>'"`, as done for
   # emo's devvm-fixer-issues on 2026-11-15)
   curl -X DELETE -H "Authorization: token <admin_pat>" \
     https://forgejo.viktorbarzin.me/api/v1/users/<forgejo_login>/tokens/devvm-git
   ```
   Note: their already-running sessions keep dropped groups until cycled — restart
   their T3 (`sudo systemctl --user -M <os_user>@ restart t3code`) to enforce immediately.
5. **Verify:** their T3 host `t3-<user>.viktorbarzin.me` answers 403 from
   `t3-dispatch` (or Authentik denies them once the host's entry is gone) and
   they cannot log in. Nothing
   is deleted; re-adding the roster entry + reconcile fully restores them.

### A2. Destructive removal (explicit, gated — NEVER automatic)

Only after the reversible cut and a deliberate decision:
```bash
sudo tar czf /mnt/backup/offboard/<os_user>-$(date +%Y%m%d).tar.gz /home/<os_user>
sudo userdel -r <os_user>          # removes home + mail spool — IRREVERSIBLE
```
Rollback before this step: re-add the roster entry + reconcile. After it: restore
from the archive.

---

## Part B — In-cluster (namespace-owner) offboarding

1. **Reversible cut:** remove the user's Authentik group membership (edge/RBAC blocked)
   and their entry from the Vault `k8s_users` map (`secret/platform`).
2. **Apply:** `scripts/tg apply` the `vault` → `platform` → `woodpecker` stacks (drops the
   RBAC binding, Vault identity/policy, and per-user CI). Their OIDC kubeconfig stops
   authorizing immediately.
3. **Destructive (gated):** deleting their namespace(s) removes all their workloads +
   data — back up first (PVCs, DBs), then delete only on explicit decision.

---

## Part C — Authentik (both surfaces)

Remove the user from the relevant Authentik group(s) — `kubernetes-namespace-owners`
(cluster) and/or `T3 Users` (workstation edge gate). This is the edge revocation; do
it as part of the reversible cut so they're locked out at the front door.

---

## Order of operations

Reversible cut on **all** relevant surfaces first (Authentik group → roster removal +
reconcile → `k8s_users` removal + apply) → verify access is gone → only then the gated
destructive steps (`userdel -r`, namespace deletion), each after its own archive.
