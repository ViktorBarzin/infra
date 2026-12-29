# Runbook: Applying the Technitium Terraform stack

Last updated: 2026-12-28

The `stacks/technitium/` apply has a **post-apply readiness gate** that asserts all three DNS instances are healthy before the apply is allowed to finish. This runbook explains what it checks, how to interpret failures, and how to override it for emergency maintenance.

## What the gate checks

`stacks/technitium/modules/technitium/readiness.tf` defines `null_resource.technitium_readiness_gate`. It runs after the three Technitium deployments, the DNS LoadBalancer service, and the PDB are applied, and performs:

1. **Rollout status** — `kubectl rollout status deploy/<name> --timeout=180s` for `technitium`, `technitium-secondary`, `technitium-tertiary`. Fails if any deployment has not reached its desired pod count within 180s.
2. **Per-pod DNS answer** — for every pod with label `dns-server=true`, runs `dig +short +time=5 +tries=2 @127.0.0.1 idrac.viktorbarzin.lan A` inside the pod and requires an A record back. Retries up to 6 times with a 10s backoff first, because zone load can take tens of seconds after a memory-bump rollout. Fails if a pod never answers. The check is DNS rather than HTTP because the Technitium image ships `dig` and no HTTP client.
3. **Content parity** — the A records collected in step 2 must be identical across all three pods (`sort -u` must yield one value). Catches a zone that failed to load on one instance, and divergence between primary and replicas, which the AXFR chain should have converged.

The gate re-runs when a deployment's container spec or the CoreDNS Corefile changes (the `triggers` in `readiness.tf` are sha256 digests of exactly those).

It deliberately does **not** re-run on every apply. It carried an `always = timestamp()` trigger until 2026-09-03, which made `terraform plan` non-empty by construction, so nightly drift-detection counted this stack as drifting every night. The per-apply run was redundant: Prometheus asserts the same properties continuously, whereas the gate only ever ran during an apply. `TechnitiumDNSDown` covers deployment availability, `TechnitiumSOAProbeFailed` and `TechnitiumReplicaSerialBehind` cover each instance serving `viktorbarzin.me` and `viktorbarzin.lan` at the primary's serial, and `DNSQueryRateDropped` covers the pods actually answering. What the gate uniquely provides is failing an apply that breaks DNS, and an apply that changes nothing cannot break it.

## Emergency override

Set `skip_readiness=true` via terragrunt inputs or pass it directly to the Terraform apply:

```bash
cd infra/stacks/technitium
scripts/tg apply -var skip_readiness=true
```

Only use this when you need to land a Terraform change while one Technitium instance is intentionally offline (e.g., you are replacing its PVC, migrating storage, or recovering a corrupted config DB). Re-apply without the flag once the instance is back.

You can also target around the gate during emergency work:

```bash
scripts/tg apply -target=kubernetes_config_map.coredns
```

`-target` bypasses the `depends_on` chain feeding the gate, so a single-resource push does not need the gate to pass.

## Failure modes and responses

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| `rollout status` times out on one deployment | Pod stuck `Pending` (node pressure / anti-affinity with other dns-server pods) or `ImagePullBackOff` | `kubectl describe pod` for events. If anti-affinity is blocking, confirm 3 nodes are Ready. |
| API check fails on a pod but readiness probe passes | Technitium process hung but port 53 still accepting TCP (liveness probe is `tcp_socket` on :53) | `kubectl delete pod <name>` — deployment will recreate it. |
| A replica lacks a zone, or answers at an old serial | The zone is not a member of `catalog.invalid` on the primary, or NOTIFY or AXFR is blocked | `docs/architecture/dns.md`, "Zone Not Replicating to Secondary/Tertiary" |
| `kubernetes_job.technitium_config` fails or times out | The Job's script could not log in to an instance or a step failed | `kubectl -n technitium logs -l app=technitium-config`: each `FAILED` line names the instance and the step. Fix the cause, then run it again (below) |
| Apply fails `Provider produced inconsistent final plan` on `technitium_readiness_gate` `.triggers["<x>_digest"]`; every other resource applied | The provider fills defaults into the changed container after the update (seen 2026-12-07 when an `env` value became `value_from`), so the digest differs from the one planned | Apply again. The second plan creates only the gate, which then runs its checks. |
| Gate passes but external clients still cannot resolve | Gate only checks in-pod API and intra-cluster zone parity — external path (LoadBalancer → Technitium pod) is not tested | Run the LAN-client drill in `docs/architecture/dns.md` troubleshooting section. |

## The technitium-config Job

`config.tf` defines `kubernetes_job.technitium_config`, named `technitium-config-<hash>`. It sets what neither AXFR nor the catalog zone carries on all three instances: the catalog zone itself, catalog membership of every zone, TSIG keys, update policies, the `viktorbarzin.me` SOA timers and apex NS, static records and empty reverse zones (`docs/architecture/dns.md`, "High Availability"). The hash covers the script, the rendered settings, the external-dns key and the UIDs of the three config volumes, so the Job runs only in an apply where one of them changed, and Terraform waits for it to finish. It runs after the readiness gate. Each step reads first and writes only on a difference, so a run with nothing to change writes nothing.

Run it again when something it set was lost outside Terraform, or a secret it reads changed outside Terraform:

- the `kea-ddns` key rotated in Vault, or the `internal-view` key was rotated by bumping `wo_version`: wait until the ExternalSecret has synced the new value into its Secret, then run the Job;
- a zone was restored or recreated by hand on the primary, or a replica's settings were reset.

```bash
cd ~/code/infra/stacks/technitium
../../scripts/tg apply -replace=module.technitium.kubernetes_job.technitium_config
```

`-replace` is needed because the name hash has not changed. A rebuilt config volume needs nothing: its new UID changes the hash.

## What the gate does NOT check

- External reachability through the LoadBalancer IP `10.0.20.201` (that would require a LAN-side probe).
- CoreDNS health (CoreDNS is patched by `coredns.tf`, not this module's deployments — alerts `CoreDNSErrors` / `CoreDNSForwardFailureRate` catch regressions post-apply). CoreDNS placement is checked by `coredns.tf` itself: each time it patches the Deployment, it fails the apply unless the 3 pods run on 3 different nodes, and the alert `CoreDNSOnOneNode` fires when Ready CoreDNS pods sit on fewer than 2 nodes for 10 minutes. It patches whenever a plan finds the live replicas or anti-affinity changed.
- Upstream resolver health (covered by `CoreDNSForwardFailureRate`).

For broader end-to-end verification, see `docs/architecture/dns.md` → "Verification" section, or run the Uptime Kuma external DNS probe.
