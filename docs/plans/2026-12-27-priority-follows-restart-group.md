# Pod priority follows the restart group

**Status**: done 2026-12-28. Every step landed and is live (ADR-0066). Pods that were not restarted keep their old priority number until their next restart: the group 1 databases at 800k, which the kubelet ladder still drains for 90 s.

On 2026-12-27 tv.viktorbarzin.me answered 503 for about 80 minutes. k8s-node4 was cordoned and every other worker was at 99% memory requests. tv ran at tier-4-aux, which never preempts, so a CI step pod, a technitium job and trading-bot (a nice-to-have app at tier-3-edge) each evicted a tv Role. The evicted Roles could not come back. The cluster ranks services three ways (namespace tier, restart group and Island tier), and those rankings disagree in about 25 namespaces.

## Design

```
namespace label restart-group ──► Kyverno ──► pod priorityClassName
                              non-GPU pod                GPU pod
   1-critical       ──► critical      1,000,000   critical-gpu      1,050,000
   2-user-facing    ──► user-facing     600,000   user-facing-gpu     650,000
   woodpecker ns    ──► ci              300,000   (preempts nice-to-have and guest)
   3-nice-to-have   ──► nice-to-have    100,000   nice-to-have-gpu    150,000
                        (never preempts)          (preempts)
   p-* (Cloud)      ──► guest            50,000   (never preempts)
```
- The restart group is the only ranking. It sets pod priority, restart waves and Island Twin rank. Groups go from four to three: `2-must-have` is removed, and `3-user-facing` and `4-nice-to-have` become `2-user-facing` and `3-nice-to-have`. Island tier is removed.
- The namespace tier keeps LimitRange and quota defaults only. Retiring it is separate work.
- Kyverno fills in an empty class from the namespace's group. It rejects a pod that names a different class, except Kubernetes' `system-*` classes.
- The group decides first. A GPU pod outranks a non-GPU pod only in the same group, so a GPU pod never evicts a running pod of a higher group. k8s-node1 stays untainted, so it still takes pods during a drain (`stacks/nvidia/modules/nvidia/main.tf` records why both taints failed).
- The 15 current classes are deleted, including `gpu-workload*` and `maintenance-*`. Every pod in the `woodpecker` namespace gets `ci`. Renovate and wrongmove's workers take their namespace's class.
- An alert fires when groups 1 and 2 no longer fit in allocatable memory minus the largest node. On 2026-12-27 they request 89 GiB of 125 GiB.

## Membership changes

| To | Namespaces |
|---|---|
| 1-critical | reverse-proxy, claude-breakglass, garage, tang, kured, tetragon, pvc-autoresizer, descheduler |
| 2-user-facing | every current 3-user-facing namespace except matrix, website and jobs; also mailserver, monitoring, vaultwarden, notify, ntfy, frigate, aiostreams, terminal, t3code, forgejo |
| 3-nice-to-have | every current 4-nice-to-have namespace not listed above; also tuya-bridge, beads-server, matrix, website, jobs |

## Rollout

1. In one Kyverno change: create the eight classes. Add the fill rule, which maps both the old and the new label values and matches `p-*` by name. No reject rule yet: policy reporting has been off since 2026-06-28, so an Audit-mode rule would report nothing. The fill rule uses `failurePolicy: Ignore`, and `post-boot-reconcile` recycles every pod whose class is wrong or missing, so the cluster can boot while Kyverno is down. Remove `inject-priority-class-from-tier` and `inject-gpu-workload-priority`. Before this lands, widen Cloud's admission policy (`stacks/cloud/access_rules.tf`) to allow `guest`.
2. Relabel namespaces. `homelab restart`, `blast-radius.py` and spec 007 accept the three new values. No relabel runs during a restart hold.
3. Remove or rename hand-set classes in about 35 stacks, the Kyverno, Calico and MetalLB stacks included. Remove the leftover classes in live templates that have no source in the repo (authentik server and worker, grafana, homepage, nextcloud). Remove the maintenance-* classes from the `homelab` CLI.
4. Re-key the kubelet shutdown ladder (`playbooks/k8s-node-tuning.yml`) to the new values, giving critical 90 s. Change the alerts that exclude `tier-4-aux` to exclude `nice-to-have`. Add the capacity alert.
5. Do a rolling restart of groups 2 and 3.
6. Gate: a sweep of every live pod and pod template finds no class that differs from its namespace's group. Then add the reject rule in Enforce, with `failurePolicy: Ignore`.
7. Delete the old classes.
8. Write ADR 0066, and update GLOSSARY.md, docs/architecture/compute.md and the nvidia stack's comment.
