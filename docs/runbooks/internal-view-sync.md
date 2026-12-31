# internal-view-sync

`internal-view-sync` is a task of the technitium **Loop** (ADR-0069): it runs
hourly at :20 in the `loop` container of the Technitium primary's pod
(`stacks/technitium/modules/technitium/loop.tf`). It writes the
**Internal view** of `viktorbarzin.me` (the Technitium zone that the LAN, the
VLANs, pods, the devvm and the tailnet use) from the **Public view** (the
Cloudflare zone). Design: [ADR-0047](../adr/0047-internal-view-is-derived-from-public-view.md),
`docs/architecture/dns.md` "Internal view of viktorbarzin.me". Code:
`stacks/technitium/modules/technitium/internal_view.tf` and
`files/internal-view/`.

## Change a LAN answer

| You want | Do this |
|---|---|
| A new public name on the LAN | Nothing. Apply the stack that adds the Cloudflare record; `scripts/tg` asks the Loop for a run when the apply created, changed or removed a record (`scripts/tg-after-apply`), and task `internal-view-sync-requested` starts it 120 s after the last such apply. A proxied app needs no record on either side. |
| A different LAN address for a name | Add an Override to `local.internal_view_overrides` and apply `technitium`. |
| A name only the LAN can resolve | Use `viktorbarzin.lan`, not `viktorbarzin.me`. |

Do not edit the `viktorbarzin.me` zone in the Technitium UI: the next run
reverts it.

## Run it now

```sh
kubectl -n technitium exec deploy/technitium -c loop -- sh -c 'LOOP_TASK=internal-view-sync sh /scripts/run.sh'
```

It prints the plan, then `run done: N changes`. It waits while a scheduled run
holds the job's lock. The output of the scheduled runs:
`kubectl -n technitium logs deploy/technitium -c loop | grep 'LOOP_TASK=internal-view-sync'`.

## InternalViewSyncRefused: review and force a large plan

octoDNS refuses a plan that updates or deletes more than 30% of the zone. A
refused run changes nothing. A big Cloudflare cleanup, or a broken read of the
Public view, causes it.

1. Print the plan without applying it (`DOIT=0`):

   ```sh
   kubectl -n technitium exec deploy/technitium -c loop -- sh -c 'DOIT=0 LOOP_TASK=internal-view-sync sh /scripts/run.sh'
   ```

2. Read every Delete. Each must be a name that the Public view no longer has.
   If the Public view looks empty or truncated, stop: fix the read, do not
   force.
3. Apply it once with `FORCE=1`:

   ```sh
   kubectl -n technitium exec deploy/technitium -c loop -- sh -c 'FORCE=1 LOOP_TASK=internal-view-sync sh /scripts/run.sh'
   ```

4. Check a few names from a LAN client:
   `dig +short @10.0.20.201 immich.viktorbarzin.me` gives `10.0.20.203`.

These are one-off runs of the declared task with one variable changed; they
leave no state outside Terraform.

## InternalViewSyncStale

No successful run in 2h15m. Read the last run's output (the `grep` under
"Run it now"). A run retries any failure except an unsafe plan every 30s for
15 min (`RETRY_SECONDS`, `RETRY_DELAY` in `run.py`), so a run that failed met
the same error for 15 minutes: `attempt N failed` lines before it are the retries. Causes:

| Log says | Cause | Fix |
|---|---|---|
| `401` or `403` from `api.cloudflare.com` | The read-only token is gone or lost a permission | Taint `cloudflare_api_token.internal_view` in `stacks/technitium`, bump `data_json_wo_version`, apply |
| `429` | Cloudflare rate limit | Wait for the next run; the job retries every 30s for 15 min, then gives up |
| `NOTAUTH` or `REFUSED` from the primary | The `internal-view` TSIG key or the zone policy is missing on the primary | Run the `technitium-config` Job again (`docs/runbooks/technitium-apply.md`, "The technitium-config Job") |
| `REFUSED`, and the primary's log (`/etc/dns/logs/<date>.log` in container `technitium`) says "the request IP address is not allowed by the zone" from a node address (10.0.20.x) | The task sent to the `technitium-primary` ClusterIP: from inside the primary's own pod that hairpins and is SNATed to the node's address, outside the pod-network update ACL | The provider's `host` must be `env/TECHNITIUM_PRIMARY_IP`, the pod's own IP that `run.sh` exports (`internal_view.tf`, `loop.tf`) |
| `The DNS zone has no NS RRset at its origin` | The apex NS records on the primary are disabled or gone; AXFR then carries none | The `technitium-config` Job re-enables them; run it again as above |
| `no public A answer for off-cluster name` | A Worker route or another-tunnel name does not resolve publicly | Fix or remove the route or record in Cloudflare |
| `the apex is not a proxied CNAME to a tunnel` | The public apex changed shape | The Address rule finds the cluster tunnel through the apex; update `internal_view.py` |
