# ADR-0058: After a host restart, apps come back in waves, held by GoKubeDownscaler

- Status: accepted; superseded in part by ADR-0068 (2026-12-29)
- Date: 2026-12-23
- Related: `specs/007-restart-waves/spec.md` (group.label, hold.annotate, hold.expiry, release.gate, release.order, operator.settings, tf.ignore), `docs/plans/2026-12-23-restart-boot-waves.md`

## Context

On 2026-12-23 the Proxmox host restarted after a cleaning. All VM disks sit on one HDD RAID-1. The VMs started within 2 min and were nearly idle for 12 min; then about 460 pods started together. The mirror ran about 87% busy with 130 ms waits, Vault needed 43 min to get a leader, and the cluster needed 96 min in all. Viktor declined moving the busy volumes to SSD because of write wear.

## Decision

- **Stagger pods, not VMs.** The storm was the pods.
- **Four groups as a namespace label, `restart-group`, set in each stack's Terraform.** Group 1 is what the rest needs: networking, DNS, Traefik, Authentik, Vault and the databases. Then must-have apps, then user-facing apps, then the rest. A label on the namespace keeps the choice next to the app.
- **GoKubeDownscaler keeps the state.** Viktor wanted a native or open-source mechanism, not state in our own tool. A namespace annotation `downscaler/force-downtime: until <time>` holds its workloads at 0, and the operator records each workload's count on the workload. `homelab restart` only adds and removes namespace annotations.
- **A hold ends by itself.** The `until` time, 6 h by default, means a forgotten release still brings every app back. This needs `--default-uptime=always`: in 1.4.4, removing the annotation with no uptime set restores nothing.
- **Terraform ignores `downscaler/*` annotations** through the provider's `ignore_annotations`, so applies during a hold do not remove the records. This is the one runtime state on Terraform-managed objects that Terraform is told to ignore.
- **Release waits for named group 1 checks, then goes in batches** of at most 20 workloads that each wait for Ready, up to 10 min.

## Considered options

- **Stagger VM start in Proxmox.** Rejected: the VMs were idle for the first 12 min.
- **Our own scale-and-record code in the CLI**, as `homelab maintenance` does. Rejected for state: a crash between scale and record loses counts, and Viktor asked for an operator.
- **One central file of groups.** Rejected for the label: a new app's group is decided where the app is written.
- **Hold Cloud `p-*` namespaces too.** Rejected: Cloud owns them and its admission policy refuses an edge Deployment at 0.

## Amendment, 2026-12-29: the devvm orchestration is superseded by ADR-0068

The restart groups, the `restart-group` label, GoKubeDownscaler as the keeper of the state, the end time on every hold and the Terraform ignore stand. These parts are superseded by ADR-0068 and spec 014:

- `homelab restart hold`, `release` and `auto`, the auto-release marker and the devvm timer are gone. The Cold-start controller in the cluster applies the hold after the boot of every Cold start, planned or not.
- The end time is 90 min after the Cold start, not 6 h after `hold`.
- The release no longer waits for named group 1 checks or goes in fixed batches. It waits for every Deployment and StatefulSet of group 1, then releases namespaces in dependency order at the pace the disk allows.
- The controller scales workloads to 0 itself when it applies a hold, so "our own scale-and-record code" is back in a narrow form. The reason for rejecting it no longer holds: one patch per workload sets the 0 and writes the operator's own record together, so a crash cannot lose a count, and the namespace annotation is written first, so the operator holds and restores the namespace whatever happens to the controller.
