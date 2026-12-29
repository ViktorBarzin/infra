# Implementation Plan: Restart waves

**Branch**: `wizard/restart-waves` | **Date**: 2026-12-23 | **Spec**: [spec.md](./spec.md)

**Amended**: 2026-12-29, the CLI's `hold`, `release` and `auto`, the auto-release marker, the presence claim and the batch order are superseded by spec 014 (`specs/014-cold-start/plan.md`, ADR-0068). The operator settings, the provider setting, the label sweep and quiet mode stand.

## Summary

An open-source operator, GoKubeDownscaler 1.4.4, keeps the state: a namespace annotation holds its workloads at 0 until a time, and each workload it scales keeps its count in an annotation. `homelab restart check|hold|release|status` decides which namespaces to hold from a `restart-group` label set in each stack's Terraform, and releases them in batches that wait for Ready. Terraform ignores `downscaler/*` annotations.

## Technical Context

**Language/Version**: Go 1.26 in `cli/` (package `main`, one file per area, like `maintenance_*.go`), over the `kubectl` binary with the caller's kubeconfig and `ssh` to the nodes; HCL (OpenTofu via Terragrunt) for the operator stack, the provider setting and the label sweep.

**Primary Dependencies**: Helm chart `oci://ghcr.io/caas-team/charts/go-kube-downscaler` 1.4.4 (app 1.4.4); kubectl; `ssh -o BatchMode=yes wizard@<node InternalIP> sudo -n`.

**Storage**: none of its own. Namespace annotation `downscaler/force-downtime`, workload annotation `downscaler/original-replicas`, namespace label `restart-group`.

**Testing**: `cd cli && go test ./...`. Kubernetes and SSH are fakes behind small interfaces, in the style of `maintenance_fakes_test.go`. Each acceptance scenario's test names its ID in the test name or a comment. Live proof: the outcomes in spec.md, run against the cluster.

**Constraints**:

- `check` and `status` change nothing (check.read-only).
- `hold` never annotates group 1 or `p-*` (hold.annotate, cli.namespace).
- Writes are `kubectl annotate namespace` only. The operator does all scaling.
- The `fstrim` finder must not match its own shell: use `pgrep -x fstrim`, then `ps -o etimes=,args= -p <pid>` and `mountpoint -q <path>`.

## Design decisions

| Topic | Decision | Requirement |
|---|---|---|
| Operator flags | Chart values: `includedResources: [deployments, statefulsets, cronjobs]`; `excludedNamespaces: [kube-system, kube-downscaler, "^p-"]`; `arguments: ["--default-uptime=always", "--grace-period=0s"]`. Read from the v1.4.4 source: with no uptime set, removing `force-downtime` restores nothing (`ScalingNone`); an expired `until` makes the namespace scope return `ScalingIgnore` and the CLI-scope uptime then scales up. Upscale skips a workload without `original-replicas`, and downscale skips one already at 0 without it | operator.settings, operator.inert, hold.expiry |
| Sablier | Not excluded. The plan's `--exclude-deployments-selector` does not exist in 1.4.4; only name regexes do. The operator skips a parked app at 0, so it needs no exclusion | spec edge cases |
| Operator resources | Requests 20m CPU and 64Mi, limit 256Mi; namespace label `tier = local.tiers.cluster` and `restart-group = 1-critical`; the KYVERNO lifecycle markers as `docs/agents/kyverno-drift.md` requires | operator.settings |
| Provider | `ignore_annotations = ["^downscaler/"]` in the `provider "kubernetes"` block that `terragrunt.hcl` generates. A change there makes CI apply every platform stack, which must plan to no change | tf.ignore |
| Label sweep | Add `"restart-group" = "<group>"` to the `labels` of all 172 `kubernetes_namespace` resources, with the group from plan section "Groups". The Vault user namespaces (`for_each`) get `3-nice-to-have`. `tanstack_app` gets variable `restart_group`, default `3-nice-to-have`; `tatkovagradina` and `cloud` pass `2-user-facing`. Namespaces Terraform does not create (`kube-*`, `default`, `p-*`) are **group.implicit** | group.label, group.implicit, group.new-namespace |
| Gate targets | operator: `deploy/go-kube-downscaler` (chart default name, check after apply) in `kube-downscaler`; Vault: pod `-l vault-active=true` Ready in `vault`; CNPG: `cluster/pg-cluster-v18` in `dbaas` with phase `Cluster in healthy state`; MySQL: `sts/mysql-v26` in `dbaas`; `deploy/technitium` in `technitium`; `deploy/traefik` in `traefik`; `deploy/goauthentik-server` in `authentik` | release.gate |
| Batches | Count = Deployments + StatefulSets + CronJobs in the namespace. Greedy packing in name order, `forgejo` first in its group. `uptime-kuma` is pulled out of group 3 and released alone after it | release.order |
| Ready | A Deployment or StatefulSet is Ready when `status.readyReplicas >= spec.replicas`; one at 0 counts as Ready. Wait polls every 10 s, after the operator's 30 s interval has had a chance to act | release.wait |
| Output | One line per batch: group, namespaces, workloads, seconds to Ready. `--dry-run` prints the same plan without acting | cli.dry-run |
| Operator down | `hold` splits its targets by whether they carry `downscaler/force-downtime`. With the operator not Ready and no other refusal, it writes the new end time on the ones that do, names the others as refused, and returns no `errRsRefused` once it wrote one, so `restartHoldMain` still arms or disarms the marker. `rsNextMarker` then keeps the old marker and moves only its end time | hold.operator-down, hold.auto |
| Presence | Write verbs claim `infra:restart-waves` through their own small presence client: a 30 min TTL for `hold`, 6 h for `release`, a quiet re-claim every 5 min with one session id per run, because presence's Dolt (`beads-server`, group 2) is down during a hold and comes back with the first release batches | cli.presence |
| Quiet mode | `cli/restart_quiet.go` holds the record and the on, off and status logic over three small interfaces; `restart_quiet_hetrix.go` is the HetrixTools v3 client. The silence is `amtool silence add --end=<RFC 3339>` through `kubectl exec` in `prometheus-alertmanager-0`, the way the runbook did it; status reads `/api/v2/silence/<id>` there with `wget`. HetrixTools: `GET /v3/uptime-monitors?per_page=200`, then `POST /v3/schedule-maintenance` per monitor (`start`/`end` as `YYYY-MM-DD HH:MM`, `timezone: UTC`, `with_notifications: false`), `DELETE /v3/schedule-maintenance/{id}` and then `PUT /v3/uptime-monitors/{id}/maintenance` with `enabled: false` to lift, because a deleted window that has started leaves its monitor in maintenance. The token is `secret/hetrixtools` field `api_key` (scope: Ping, GET monitors, PUT monitor maintenance, GET/POST/DELETE schedule maintenance, GET API scope); the user limit was 20 calls a minute on 2026-12-26, so the client reads `ratelimit-remaining-user` and `ratelimit-reset-user`. Pi: one `ssh pi@192.168.1.10` per action running `sudo systemd-run --unit=homelab-quiet-resume --on-calendar='<UTC time> UTC' ... systemctl start home-uplink-watch.timer`, then `systemctl stop home-uplink-watch.timer`. `rsHoldOpts.BeforeAnnotate` runs quiet mode after the refusal checks; `restartReleaseMain` and `auto` lift it when a read after the release finds nothing held. The record is its own file beside the marker, because a hold without `--auto-release` removes the marker and `quiet on` has none | quiet.* |
| Docs | `cli/README.md` section and verb table; `docs/agents/homelab-cli.md`; `docs/runbooks/proxmox-host-restart.md` (runbook.steps); `docs/architecture/restart-waves.md` (short); `.claude/reference/service-catalog.md` row for kube-downscaler; `docs/agents/new-app.md`; ADR-0058 | runbook.steps |

## Groups

| Group | Namespaces |
|---|---|
| `1-critical` | kube-system, kube-public, kube-node-lease, default, calico-system, tigera-operator, metallb-system, kyverno, kube-downscaler, traefik, cloudflared, technitium, vault, authentik, external-secrets, sealed-secrets, cnpg-system, dbaas, redis, proxmox-csi, nfs-csi, local-path-storage, metrics-server, crowdsec, sablier, turnstile-gate, headscale, xray, nvidia, agent-pool |
| `2-user-facing` | tatkovagradina, cloud, immich, nextcloud, coturn, tv, chrome-service, stremio, url, pages-publish, claude-memory, mailserver, vaultwarden, monitoring, ntfy, notify, frigate, beads-server, aiostreams, terminal, t3code, forgejo |
| `3-nice-to-have` | every other namespace |

Since 2026-12-27 (group.label): reverse-proxy, garage, tang, claude-breakglass, kured, tetragon, pvc-autoresizer and descheduler are in `1-critical`; tuya-bridge, matrix, website and jobs in `3-nice-to-have`. The group also sets pod priority (group.priority).

## Build order and checks

| Step | Change | Check |
|---|---|---|
| 1 | `stacks/kube-downscaler` | apply; pod Ready; logs show scans; no workload changes replicas for 10 min (outcome.inert) |
| 2 | `ignore_annotations` in `terragrunt.hcl` | annotate one namespace by hand with a test `downscaler/` key, plan its stack, see no change, remove it |
| 3 | Label sweep | plan every changed stack: only the label changes; then `check` is clean (outcome.check-clean) |
| 4 | CLI verbs with tests | `go test ./...` green; built binary run against the live cluster |
| 5 | Live tests | outcome.echo, then outcome.rehearsal at night |
| 6 | Docs and runbook | render the runbook |
| 7 | Quiet mode (infra#330) | `go test ./...` with fakes and saved HetrixTools answers; live `quiet on --for 10m`, `quiet status`, `quiet off` (outcome.quiet) |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| Declared state only | The operator, the provider setting and the labels are Terraform. The hold annotations are runtime state that Terraform ignores by design (ADR-0058), written only by `homelab restart` and removed by `release` or by expiry. |
| Public repo | No secret is in the repo. The HetrixTools token stays in Vault and is read at run time. |
