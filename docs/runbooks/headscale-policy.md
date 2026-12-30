# Runbook: Headscale policy

Headscale keeps its tailnet policy in its own database (policy mode
`database`). The **Device registry** (the wifi app, `stacks/wifi`) is the only
writer of the live policy: it pushes the base policy plus the Device roles
(ADR-0059 phase 2, spec Forgejo `viktor/wifi` `specs/001-device-registry/`,
`role.tailnet`; contract `contracts/consumers.md`, "Headscale policy push").

## How the live policy is built

```mermaid
flowchart LR
  acl["stacks/headscale/acl.hujson<br/>(base, git-crypt)"] -->|apply| cm["ConfigMap headscale-acl"]
  acl -->|apply, canonical JSON| vault["Vault secret/headscale<br/>base_policy"]
  cm -->|"policy-seed init container:<br/>only into an empty database"| db[("headscale database")]
  vault -->|"ExternalSecret headscale-base-policy<br/>(5 min)"| app["Device registry<br/>(stacks/wifi)"]
  reg["known_devices:<br/>role, tailnet_node_id"] --> app
  app -->|"every 60 s: GET, check, PUT<br/>/api/v1/policy"| db
```

- **Base.** `stacks/headscale/acl.hujson`: groups, per-user rules, hosts,
  `autoApprovers`, `tagOwners` and `tests`. Per-user rules stay the floor; a
  role only adds to them.
- **Roles.** For each Known device with a role and a linked tailnet node, the
  registry adds a host `kd-<name>` (`kd-<uuid>` when unnamed) with the node's
  IPv4 as `/32`, and for each role one grant per row of `ROLE_GRANTS` (wifi
  `src/lib/roles.ts`, the same table the routers get). The admin role's
  `0.0.0.0/0` becomes `0.0.0.0/1` and `128.0.0.0/1`, because Headscale grants
  reject `0.0.0.0/0` (`acls` accept it, which the base uses for
  `group:admin`).
- **Push.** Every minute the registry reads the live policy. If it differs
  from the policy it wants, it calls `POST /api/v1/policy/check`, then
  `PUT /api/v1/policy`. A refused check or a failed call keeps the last good
  policy in force and records the error. Headscale checks the whole policy,
  base `tests` included, so one role grant that breaks a base test refuses
  the push for every device: the base tests outrank roles. `/admin` then
  shows "The tailnet push failed at ..." with Headscale's reason, and
  `HeadscalePolicyPushFailing` fires after 10 minutes. Fix it by changing
  that device's role or link, or the base test. A role or link change is live
  within about a minute; a base change within about 6 minutes (ESO refresh,
  Reloader restart, first tick).
- **Kill switch.** `TAILNET_PUSH` in `stacks/wifi` (`on` or `off`). With
  `off` the registry neither pushes nor exports the tailnet metrics, and the
  live policy stays as it is.
- **API key.** Vault `secret/wifi` `headscale_api_key`, minted with
  `headscale apikeys create --expiration 365d`. Headscale 0.29 API keys can do
  everything, so the key lives only in the registry's Secret. Infra token:
  Vault only, not Vaultwarden.

The database mode comes from the env var `HEADSCALE_POLICY_MODE=database` on
the headscale container (`stacks/headscale/modules/headscale/main.tf`). It
overrides `policy.mode: file` in the Vault config (`secret/platform`
`headscale_config`), so that config is unchanged. In database mode
`policy.path` is not read.

### The policy-seed init container

In database mode an empty database means no policy, and Headscale then
allows all traffic. The init container `policy-seed`
(`headscale/headscale:<version>-debug`, the same pin as the server) runs
before the server:

- `policy get` with the bypass CLI succeeds: it logs
  `policy stored; nothing to seed` and exits 0.
- `policy get` fails with `acl policy not found`: it logs
  `no stored policy; loading the base policy`, loads
  `/etc/headscale/acl.yaml` (the ConfigMap), and prints `Policy updated.`.
- Any other error (an unreadable or corrupt database): it prints the error
  and exits 1, so the server does not start without a policy.

The bypass CLI must not run while a server has the database open. The
Deployment's strategy `Recreate` makes sure the old pod is gone first; do not
change it.

Seed behaviour on 0.29.9, checked offline on a scratch database:

- The seeded policy keeps the HuJSON layout, but Headscale stores each
  comment as spaces. `headscale policy get` therefore prints blank lines
  where `acl.hujson` has its header. The registry's first push replaces it
  with canonical JSON.
- On an empty database the `tests` block cannot resolve its users, and
  Headscale logs `policy tests failed at boot; server starting anyway`. The
  seed still succeeds. On the live database the tests pass.

## First switch to database mode

The first apply that sets `HEADSCALE_POLICY_MODE=database` must start from the
base. If the database already holds a policy row (from an earlier
database-mode run or a bypass `policy set`), the seed keeps it, and Headscale
serves that old policy until the registry's first push. Two hard gates, right
after `kubectl -n headscale rollout status deploy/headscale`:

1. **Seed log.** `kubectl -n headscale logs deploy/headscale -c policy-seed`
   must print `no stored policy; loading the base policy`, then
   `Policy updated.`. If it prints `policy stored; nothing to seed`, the
   database held an old row: load the base at once and run gate 2.

   ```sh
   kubectl -n headscale exec deploy/headscale -c headscale -- headscale policy set -f /etc/headscale/acl.yaml
   ```

2. **Stored policy equals the base** (empty diff). Headscale stores each
   comment as spaces, so `headscale policy get` shows blank lines where
   `acl.hujson` has comments; compare content, not text.

   ```sh
   diff <(kubectl -n headscale exec deploy/headscale -c headscale -- headscale policy get \
            | sed 's,^[[:space:]]*//.*,,' | jq -S .) \
        <(vault kv get -field=base_policy secret/headscale | jq -S .)
   ```

   A non-empty diff: load the base as in gate 1 and diff again. Do not turn
   `TAILNET_PUSH` on until the diff is empty.

## Change the base

1. Edit `stacks/headscale/acl.hujson` where it is plaintext
   (`head -c 9 config.tfvars` does not print `GITCRYPT`). Use full-line `//`
   comments only: an inline comment or a trailing comma fails the plan.
2. `homelab tf plan headscale`: expect `vault_kv_secret_v2.base_policy` and
   the ConfigMap `headscale-acl` to change, nothing else.
3. `homelab tf apply headscale`, then commit and push.
4. Within about 6 minutes the registry pushes base plus roles. Check with
   "Base equality" below.

## Change a role or a link

- **Link a device to a node**: the registry's `/admin` page. The live policy
  has the `kd-` host and the role's grants within about a minute.
- **A role's destinations**: `ROLE_GRANTS` in the wifi app, deployed like any
  app change. The routers and the tailnet get the same table.
- **A node that re-registered** gets a new node id. The admin row shows
  `tailnet node N (not in Headscale)`; link the new node. Until then the
  device has no `kd-` host and no role grants on the tailnet.

## Checks

Run these after a base change, a link, or a rollout.

```sh
LIVE=$(kubectl -n headscale exec deploy/headscale -c headscale -- headscale policy get)
```

- **Base equality** (empty diff; the base has no `grants` today, so the
  `del(.grants)` removes only the registry's):

  ```sh
  diff <(vault kv get -field=base_policy secret/headscale | jq -S .) \
       <(echo "$LIVE" | jq -S 'del(.grants) | .hosts |= with_entries(select(.key|startswith("kd-")|not))')
  ```

- **Roles**: `echo "$LIVE" | jq -c '.hosts|with_entries(select(.key|startswith("kd-")))'`
  matches the linked devices,
  `homelab k8s db wifi -- "select name, role, tailnet_node_id from known_devices where tailnet_node_id is not null and role is not null order by name"`,
  mapped through
  `kubectl -n headscale exec deploy/headscale -c headscale -- headscale nodes list -o json | jq -c '.[]|{id,ip:.ip_addresses[0]}'`.
  `echo "$LIVE" | jq -c '.grants[]'` is `ROLE_GRANTS` for those roles.
- **One role's grants alone**: the check endpoint with the base `acls`
  removed, so only the role grants count. It returns `{}` with 200. Drop the
  6443 deny for the admin and infra-ha roles.

  ```sh
  KEY=$(vault kv get -field=headscale_api_key secret/wifi)
  echo "$LIVE" | jq '.acls=[] | .tests=[{src:"kd-<linked>",accept:["<role dst ip>:<port>"],deny:["10.0.20.100:6443"]}]' \
    | jq -Rs '{policy:.}' \
    | curl -s -w ' %{http_code}\n' -H "Authorization: Bearer $KEY" \
        -X POST https://headscale.viktorbarzin.me/api/v1/policy/check -d @-
  ```

- **Negative probe**: the ephemeral `tag:probe` node `tailnet-probe` of the
  CronJob `tailscale-subnet-router-probe` (`stacks/headscale/subnet-router-probe.tf`)
  requests `http://10.0.20.100:6443/` through tailscaled's userspace proxy.
  The proxy uses the tunnel only for an address that a peer's route covers,
  and dials any other address from the pod, where cluster routing reaches the
  API server. So the probe runs this check only when `10.0.20.0/24` is a
  peer's primary route in its netmap; otherwise it logs `apiserver=unknown`
  and pushes no `tailscale_probe_apiserver_reachable` series. Through the
  tunnel the request must not get an answer.

  ```sh
  J=probe-manual-$(date +%s)
  kubectl -n headscale create job $J --from=cronjob/tailscale-subnet-router-probe
  kubectl -n headscale wait --for=condition=complete job/$J --timeout=420s
  kubectl -n headscale logs job/$J -c probe | tail -1
  ```

  Expect `enrolled=1 ... k8s=1 ... apiserver=0`; `apiserver=unknown` proves
  nothing, so check the subnet router first. In Prometheus,
  `tailscale_probe_apiserver_reachable{job="tailscale-subnet-router-probe"}`
  is 0 and `tailscale_subnet_route_reachable{route="10.0.20.0/24"}` is 1, which
  shows the route was there and the policy dropped the request.
- **Seed evidence**: `kubectl -n headscale logs deploy/headscale -c policy-seed`.
  After any restart past the first it says `policy stored; nothing to seed`.
- **Alerts**: `ALERTS{alertname=~"HeadscalePolicy.*|HeadscaleApiKeyExpiring|TailscaleProbeReachesApiServer"}`
  is empty, and `count(wifi_tailnet_policy_last_in_sync_timestamp_seconds)` is 1.

## Alerts

Rules: `stacks/monitoring/modules/monitoring/alert_rules/device-registry-tailnet.yaml`
and `tailscale-subnet-router.yaml`, one file per group. Tests:
`bash tests/device-registry-tailnet-alerts.test.sh`.

| alert | fires when | first step |
|---|---|---|
| `HeadscalePolicyPushStale` | `wifi_tailnet_policy_last_in_sync_timestamp_seconds` older than 1 h for 5 min. The gauge is 0 before the first sync, so a registry that never synced fires too. Held back by `HeadscaleDown` | `homelab logs query '{namespace="wifi"} \|= "tailnet"'` and `wifi_tailnet_sync_ok`. Unauthorized: the key is wrong or expired (rotate it, below). Refused: Headscale's check rejected the policy; the message names the rule. `update is disabled`: Headscale is back in file mode, so turn the push off |
| `HeadscalePolicyPushFailing` | `wifi_tailnet_sync_ok` is 0 for 10 min: every pass failed. Held back by `HeadscaleDown` | The reason is on `/admin` and in the app log. Refused: a role grant breaks a base `tests` entry (the message names it); change that device's role or link, or the base test. Unauthorized: rotate the key, below |
| `HeadscalePolicyDrift` | `wifi_tailnet_policy_drift_count` stepped in the last hour | Something else wrote the policy and the registry put its own back. Find the writer: `kubectl -n headscale logs deploy/headscale -c headscale \| grep -i policy`, headscale-ui, other API keys (`headscale apikeys list`) |
| `HeadscaleApiKeyExpiring` | the registry's key expires within 14 days | Rotate it, below |
| `TailscaleProbeReachesApiServer` | the negative probe reached `10.0.20.100:6443` through the tunnel, for 10 min (critical). The check runs only when `10.0.20.0/24` is in the probe's netmap, so a router outage cannot fire it | Undo a bad push, below, then compare the live policy with the base and `ROLE_GRANTS` |

## Undo a bad push

1. Stop the registry's push: set `TAILNET_PUSH` to `off` in `stacks/wifi`
   (`extra_env`), apply, commit and push. In an outage, mitigate first with
   `kubectl -n wifi set env deploy/wifi TAILNET_PUSH=off`, then commit the
   same change in Terraform.
2. Load the base from Vault (verified on 0.29.9):

   ```sh
   vault kv get -field=base_policy secret/headscale \
     | kubectl -n headscale exec -i deploy/headscale -c headscale -- headscale policy set -f /dev/stdin
   ```

3. Run "Base equality" and the negative probe.

## Leave database mode

1. Turn `TAILNET_PUSH` off first ("Undo a bad push", step 1). Otherwise the
   registry gets 400 `update is disabled` and `HeadscalePolicyPushStale`
   fires.
2. In `stacks/headscale/modules/headscale/main.tf`, remove the
   `HEADSCALE_POLICY_MODE` env var and the `policy-seed` init container, then
   apply. Headscale reads `acl.yaml` from the ConfigMap again, which holds the
   base. Without the registry, roles no longer reach the tailnet.

## Rotate the API key

1. Mint a key and store it:

   ```sh
   KEY=$(kubectl -n headscale exec deploy/headscale -c headscale -- headscale apikeys create --expiration 365d 2>/dev/null | tail -1)
   printf %s "$KEY" | vault kv patch secret/wifi headscale_api_key=-
   ```

2. Force the sync, which restarts the app:
   `kubectl -n wifi annotate externalsecret wifi-secrets force-sync=$(date +%s) --overwrite`.
3. After a push succeeds (`wifi_tailnet_sync_ok == 1`, and
   `wifi_headscale_api_key_expiry_timestamp_seconds` about 365 days out),
   expire the old key: `headscale apikeys list`, then
   `headscale apikeys expire --prefix <old prefix>`.

The key format is `hskey-api-<12-character prefix>-<secret>`. The prefix can
contain `-`, so the registry matches its key in `GET /api/v1/apikey` by the
first 22 characters.

## Restored or new database

- **Restore from backup** (the headscale-backup task of the pod's Loop, `db.sqlite.bak` on NFS `/srv/nfs/headscale`): the restored database
  holds a policy, so the seed does nothing. Within a minute the registry
  replaces it with base plus roles. If roles or links changed after the
  backup, the restored policy matches neither what the registry wants nor
  what it last pushed, so the registry counts it as drift and
  `HeadscalePolicyDrift` fires once. That is expected after a restore.
- **New, empty database**: the seed loads the base. Users and nodes come back
  as they register; links to old node ids show as missing in `/admin`.
