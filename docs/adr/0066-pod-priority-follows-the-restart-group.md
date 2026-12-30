# ADR-0066: Pod priority follows the restart group

- Status: accepted
- Date: 2026-12-27
- Related: ADR-0058 (restart groups), ADR-0055 (maintenance moves everything that fits by tier), ADR-0016 (GPU VRAM budget), spec `specs/007-restart-waves` (group.label, group.priority), plan `docs/plans/2026-12-27-priority-follows-restart-group.md`

## Context

On 2026-12-27 tv.viktorbarzin.me answered 503 for about 80 minutes. k8s-node4 was cordoned and the other workers were at 99% memory requests. tv ran at tier-4-aux (200,000, preemption Never), so a CI step pod, a technitium job and trading-bot, a nice-to-have app at tier-3-edge, each evicted a tv Role, and the evicted Roles could not come back.

The cluster ranked services in three places. The namespace tier label set pod priority through Kyverno. The restart-group label (ADR-0058) set the restart order. Island tier (ADR-0055) set the rank of maintenance Twins. In about 25 namespaces these disagreed. Per-workload overrides (beads-server, the claude-agent main pod, the chrome-service broker, tv) had been added after each preemption. Fifteen PriorityClasses existed, five of them with no pods.

## Decision

- **The restart-group label is the only ranking of a service.** It sets pod priority, restart waves and Island Twin rank. There are three groups: `1-critical`, `2-user-facing` and `3-nice-to-have`. `2-must-have` was removed; Viktor moved each of its namespaces to one of the three.
- **Eight PriorityClasses**, named after what they hold: critical 1,000,000; user-facing 600,000; nice-to-have 100,000 (never preempts); a `-gpu` twin for each group at 1,050,000, 650,000 and 150,000; ci 300,000 for the `woodpecker` namespace; guest 50,000 for Cloud's `p-*` namespaces (never preempts).
- **The group decides first.** A GPU pod outranks only non-GPU pods of its own group. Each `-gpu` twin sits below the next group up, so a GPU pod never evicts a running pod of a higher group. k8s-node1 stays untainted: the comment in `stacks/nvidia/modules/nvidia/main.tf` records why both a hard and a soft taint failed.
- **Kyverno fills the class and no workload sets its own.** One MutatingPolicy (`inject-priority-class-from-restart-group`) fills an empty class from the namespace's group. A ValidatingPolicy rejects any other class except `system-*` once no live template names an old class. Both use `failurePolicy: Ignore`, so pods still start while Kyverno is down, and `post-boot-reconcile` recycles every pod that came up with no class.
- **Capacity is the guarantee, priority the mechanism.** Groups 1 and 2 must fit on the workers with the largest non-GPU worker gone; `ClusterCannotTolerateNonGpuNodeLoss` checks it. On 2026-12-27 they requested 89 GiB of 125 GiB.

## Considered options

- **Fix the tier labels by hand and keep two labels.** Rejected: the two labels had already drifted apart in about 25 namespaces, and nothing would stop them drifting again.
- **Per-workload overrides.** Rejected: this was the state before, and each override was added only after an outage.
- **A gpu class above user-facing, or tv above every other app.** Rejected by Viktor: a GPU pod should win only against pods of its own group, and tv ranks with the other user-facing apps.
- **Re-taint k8s-node1.** Rejected: the hard taint took about 25 GiB away from drains (about 100 pods Pending in the 2026-11-01 upgrade), and the soft taint left nodes 2 to 5 at 92-97% requests.
- **Reject the class in Audit mode first.** Not possible: policy reporting has been off since 2026-06-28, so an audit rule reports nothing. A sweep of live pods and templates is the gate instead.
- **`failurePolicy: Fail`.** Rejected: no pod in any namespace, group 1 included, could start while Kyverno is down.

## Consequences

- Only critical and user-facing pods, and their `-gpu` twins, can push others out. A nice-to-have pod waits for capacity when the cluster is full.
- CI can evict nice-to-have and guest pods, never a user-facing one.
- The kubelet shutdown ladder keys on these numbers; 800,000 to 1,199,999 is one 90 s rung, so every database gets its grace whichever class it carries (`playbooks/k8s-node-tuning.yml`).
- The namespace tier label still sets LimitRange and quota defaults. Retiring it is separate work.

## Amendment, 2026-12-29: a ninth class, `critical-hub`

ADR-0068 (spec 014 priority.hub) adds `critical-hub`, 1,100,000, preemption PreemptLowerPriority. The Cold-start controller sets the namespace annotation `cold-start.viktorbarzin.me/hub: "true"` on a critical namespace with 20 or more transitive dependents in the service graph, and removes it below 20. Both Kyverno priority policies give the pods of such a namespace `critical-hub` before any `-gpu` twin; 1,100,000 is above `critical-gpu` (1,050,000). On 2026-12-29 these were vault, authentik and dbaas. The rest of the decision stands: the group still decides first, and no workload sets its own class. 1,100,000 sits in the same 800,000 to 1,199,999 rung of the kubelet shutdown ladder as `critical`, so hub pods get the same grace.

## Amendment, 2026-12-30: pod templates name their class in Terraform

On the 2026-12-30 cold-start test, pods created while Kyverno was down came up with no class, so they ran at priority 0 until `post-boot-reconcile` recycled them. Viktor chose to write the class into the workload specs in Terraform, and to keep Kyverno where Terraform cannot reach.

- The root `terragrunt.hcl` generates `local.restart_groups` into every stack's `tiers.tf`. Its entries are `critical_hub`, `critical`, `user_facing`, `nice_to_have` and `ci`. Each entry holds the group, the class, the `-gpu` twin, the namespace labels and the namespace annotations.
- A stack picks one entry for each namespace it creates. The namespace takes its `restart-group` label from `ns_labels`. Every Deployment, StatefulSet, DaemonSet and CronJob template in that namespace sets `priority_class_name` from `class`, or from `gpu_class` when the pod requests a GPU. `modules/kubernetes/tanstack_app` takes the entry as `restart_group`.
- `scripts/check-restart-group.sh` enforces this on every push that touches `.tf` files (GitHub workflow `lint-restart-group`). It fails on a group or class written as a literal, except `system-*` classes, and on a workload template with no class outside `kube-system`.
- Kyverno's `inject-priority-class-from-restart-group` stays as the fallback. It covers Jobs, whose template is immutable, so a change would re-run the Job. It also covers charts with no priority value, Cloud's `p-*` pods, and pods made at runtime, such as Woodpecker pipeline pods and operator pods. The validator is unchanged.
- The hubs are declared in Terraform. The namespaces authentik, dbaas and vault take `local.restart_groups.critical_hub`, which sets the annotation `cold-start.viktorbarzin.me/hub: "true"` and the class `critical-hub`. The Cold-start controller no longer writes the annotation; it alerts when the service graph and the declared hubs disagree (ADR-0068).

This replaces "no workload sets its own" in the decision: a workload names its class, but only from `local.restart_groups`, so the namespace's group still decides it. The rest of the decision stands.
