# Infrastructure

Moved verbatim from the repo's agent instruction files (`AGENTS.md`, `.claude/CLAUDE.md`) on 2026-09-22, when the two merged into one root `AGENTS.md`. Related as-built docs: `docs/architecture/overview.md`, `docs/architecture/compute.md`.

## Infrastructure
- **Proxmox**: 192.168.1.127 (Dell R730, 22c/44t, 142GB RAM)
- **Nodes**: k8s-master (10.0.20.100), node1 (GPU, Tesla T4), node2-4
- **GPU**: `node_selector = { "nvidia.com/gpu.present" : "true" }` + toleration `nvidia.com/gpu`. The label is auto-applied by NFD/gpu-feature-discovery on any node with an NVIDIA PCI device — nothing is hostname-pinned, so the GPU card can move between nodes without Terraform edits. The GPU node has no taint since 2026-12-10 (PreferNoSchedule from 2026-11-02, NoSchedule from 2026-07-19), so the scheduler and descheduler use it as an ordinary worker. GPU tenants stay schedulable because each runs at its restart group's `-gpu` class (`critical-gpu`, `user-facing-gpu` or `nice-to-have-gpu`, PreemptLowerPriority, ADR-0066) and preempts the non-GPU pods of its own group and the groups below if node1 fills.
- **Pull-through cache**: 10.0.20.10 — docker.io (:5000), ghcr.io (:5010) only. Caches stale manifests for :latest tags — use versioned tags or pre-pull with `ctr --hosts-dir ''` to bypass.
- **pfSense**: 10.0.20.1 (gateway, firewall, DNS forwarding)
- **MySQL** (`mysql-v26` StatefulSet, MySQL 26.10.0, on 26.x since 2026-10-15; the 8.4.8 rollback copy `mysql-standalone` and its PVC were deleted on 2026-12-26, `docs/runbooks/mysql-major-upgrade.md`; InnoDB Cluster until 2026-04-16, its leftover CR, CRDs and PDB removed 2026-10-10): 1 instance on proxmox-lvm-encrypted, PriorityClass `critical` (dbaas is restart group 1-critical), no PDB, anti-affinity excludes any GPU node (`nvidia.com/gpu.present=true`) so MySQL moves off the GPU host automatically if the card is relocated
- **SMTP**: `var.mail_host` port 587 STARTTLS (not internal svc address — cert mismatch)
