# Trivy Operator runbook

Architecture: `docs/architecture/trivy.md`. Stack: `stacks/trivy-operator`.

## Read the findings

```sh
# Vulnerability summary per workload container (Critical/High only are stored)
kubectl get vulnerabilityreports -A -o wide

# Fixable Critical/High CVEs in one namespace, with the fixed version
kubectl get vulnerabilityreports -n <ns> -o json | jq -r '
  .items[] | .metadata.labels["trivy-operator.resource.name"] as $w
  | .report.vulnerabilities[] | select(.fixedVersion != "")
  | [$w, .severity, .vulnerabilityID, .resource, .installedVersion, .fixedVersion] | @tsv'

# Secrets found in images
kubectl get exposedsecretreports -A -o wide

# Config audit, RBAC, node assessment, compliance
kubectl get configauditreports -A -o wide
kubectl get rbacassessmentreports,clusterrbacassessmentreports -A -o wide
kubectl get clusterinfraassessmentreports        # one per node
kubectl get infraassessmentreports -A -o wide    # control-plane static pods
kubectl get clustercompliancereports
```

## Alerts

| Alert | First look |
|---|---|
| `TrivyKnownExploitedCVE` | A CVE on CISA's exploited list is in an image an internet-reachable namespace runs, and Renovate offers a newer version of that image or chart. The alert's command lists the images; `renovate_cve_fix_available_since_seconds{namespace="<ns>"}` gives the current and new version. Bump it now: tick its box on the Renovate dashboard issue, viktor/infra #111, and start a run by hand (`docs/runbooks/renovate.md`). The alert clears when the update lands and Trivy scans the new image clean. If the new version still carries the CVE, the alert stops once the update lands, and the CVE stays in the weekly digest until upstream ships a fix. |
| `UpgradeFixNotLanded` | A newer version of an image or chart that runs with fixable CVEs has been available for 7 days. `renovate_cve_fix_available_since_seconds{namespace="<ns>"}` in Prometheus gives the current and new version. Then find why Renovate has not landed it: an entry in `renovate/ignored-versions.json` (the rails revert a failed bump and ignore its version; fix the cause, delete the entry), a `schedule` or non-major `HELD:` rule (Woodpecker) in `renovate.json5`, or a long queue (`renovate_last_run_exit_code`, the dashboard issue). The new version may not clear every CVE; Trivy shows that after its scan. |
| `CisaKevFeedStale` | `kubectl -n monitoring get jobs \| grep cisa-kev`, then the latest job's log. The download is `https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json`; a catalogue under 1,000 CVEs is refused on purpose. |
| `RenovateCveFixSignalStale` | The latest `kubectl -n renovate` job's log, lines starting `cve-fix-pending` or `WARN`. No successful Renovate run in 2 days also stops it; `RenovateNotSucceeding` covers that. |
| `TrivyExposedSecretInImage` | `kubectl get exposedsecretreports -n <ns> -o json \| jq '.items[].report.secrets[] \| {ruleID, target, title}'`. A key inside a third-party library (for example yt-dlp's `extractor/*.py`) is usually a public value; add it to `trivy.ignoreFile` in `stacks/trivy-operator/main.tf` (see below), not an Alertmanager silence. A credential of ours means rotating it and rebuilding the image. Only a Deployment's current ReplicaSet counts (since 2026-12-26): the reports of ReplicaSets left at 0 by a rollout are never rescanned, so they would keep a suppressed finding alive. An ignoreFile entry clears a current ReplicaSet at its next rescan, when its VulnerabilityReport's 168h TTL ends. |
| `TrivyMetricsAbsent` | `kubectl -n trivy-system get pods`; then check that `trivy_.+` is still on the keep allowlist in `prometheus_chart_values.tpl`. |

The finding alerts post at most once a day per alert (own Alertmanager routes, `group_interval 24h`); `TrivyKnownExploitedCVE` posts as critical. The weekly digest section on Mondays covers everything that does not alert.

## Force a rescan

Reports expire after 168h (7 days) and are rescanned automatically. To rescan one workload now, delete its report; the operator queues a new scan job. It starts within a minute when no scan Job is running; otherwise the operator retries after `scanJobsRetryDelay` (15 minutes):

```sh
kubectl -n <ns> delete vulnerabilityreport <report-name>
```

Deleting a report is a transient action on operator-owned output, not configuration. Do not bulk-delete every report: each rescan queues behind the 1-job concurrency limit and the first pass over the whole cluster takes hours.

## Suppress a false-positive secret

Image secrets that are confirmed not ours go in the `secrets` list of `trivy.ignoreFile` in `stacks/trivy-operator/main.tf`. The chart renders it into the `trivy-operator-trivy-config` ConfigMap as `.trivyignore.yaml`, and every scan Job mounts it at `/etc/trivy/.trivyignore.yaml` (`TRIVY_IGNOREFILE`). One entry:

```hcl
{
  id        = "aws-access-key-id"              # ruleID from the report
  paths     = ["/**/yt_dlp/extractor/shahid.py"] # doublestar glob on the report target
  statement = "Public AWS key ID embedded by the yt-dlp Shahid extractor."
}
```

Report targets start with `/`, so patterns need a leading `/` (or `/**/`). Keep the path as narrow as the finding allows, so the same rule elsewhere in the image still reports. After the apply, check the ConfigMap and rescan one affected workload:

```sh
kubectl -n trivy-system get cm trivy-operator-trivy-config -o jsonpath='{.data.trivy\.ignoreFile}'
kubectl -n <ns> delete exposedsecretreport <report-name>
# a minute or two later the new report has no entry for that path
kubectl -n <ns> get exposedsecretreports -o json | jq '.items[].report.secrets[] | {ruleID, target}'
```

Reports of other workloads pick up the change at their next scan (168h TTL at the latest).

Two places where the same file shows up under a second path:

- **Compiled Python.** An image built with `UV_COMPILE_BYTECODE=1` (reels-worker) also ships `__pycache__/<module>.cpython-3xx.pyc`, which holds the same string as the `.py`. An entry for `shahid.py` does not cover `__pycache__/shahid.cpython-314.pyc`; list both paths.
- **pnpm store.** Trivy skips `node_modules`, but a pnpm image keeps a second copy of each package file in `/root/.local/share/pnpm/store/v11/files/<xx>/<sha512>`, named by the SHA-512 of its content. To find the package, fetch the layer that holds the store and run `find usr/src/app -samefile <store path>` on the unpacked tree (the store files are hard links into `node_modules/.pnpm/<pkg>@<version>/`), or compare `sha512sum` of the file from the npm tarball. List the exact store path: it stays the same while the file is unchanged.

## Suppress a CVE that does not apply

Vulnerability suppressions go in a Rego ignore policy, scoped to one namespace with the operator key `trivy.ignorePolicy.<namespace>` (in `stacks/trivy-operator/main.tf` as `"ignorePolicy.<namespace>"` under `trivy`). The operator mounts it at `/etc/trivy/policy.rego` (`TRIVY_IGNORE_POLICY`) only in scan Jobs for that namespace. Trivy evaluates it in Rego v0 syntax; `input` is one finding (`VulnerabilityID`, `PkgName`, `InstalledVersion`). Pin the CVE, package and installed version together, so a different build reports again. A ConfigMap key cannot hold `*`, so the per-workload form `trivy.ignorePolicy.<ns>.<workload>` needs the exact workload name, which for a Deployment is the ReplicaSet name with its hash.

Use it only after the Debian (or other distro) security tracker shows the installed version as fixed. Do not use it to accept a real CVE that waits on upstream: `TrivyKnownExploitedCVE` already stays quiet until upstream has a newer version, and a suppressed finding would keep it quiet after that too. The known case is a **mixed-Debian image**: `frigate:*-tensorrt` installs Debian 12 (bookworm) packages, but Trivy reads its OS as Debian 13 and compares `+deb12uN` versions with trixie's fixed versions, so fixed packages are reported as vulnerable. Check the report's `.report.os` against the `+debNN` suffix of the installed versions.

## Completed one-shot Jobs stay scanned

Standalone Jobs (db-init, migrations, one-off exports) keep their reports for as long as the Job object exists, and the operator rescans them at every 168h TTL, even after they completed. Operator v0.35.0 skips only CronJob-owned Jobs; there is no setting for completed ones. Deleting the report does not help: the operator sees the missing report and scans the Job again at the next free scan slot (seen on 2026-10-19: a deleted report for the completed `broker-sync/imap-retry` Job came back 16 minutes later). Most of these Jobs are Terraform `kubernetes_job` resources, and adding `ttl_seconds_after_finished` to one would let Kubernetes delete it, after which the next apply recreates it and runs the job again. So they are left in place; the reports go when the Job object is deleted.

## Scan jobs fail

```sh
kubectl -n trivy-system get jobs,pods
kubectl -n trivy-system logs deploy/trivy-operator --since=30m | grep -i error
homelab logs query '{namespace="trivy-system"} |= "error"' --since 6h
```

| Symptom | Likely cause | What to do |
|---|---|---|
| Job pods rejected at admission | Kyverno: an image outside `mirror.gcr.io/aquasec/*`, or a node-collector name the PolicyException does not match | Check the operator's events (`kubectl -n trivy-system get events`). Fix the allowlist or exception in `stacks/kyverno/modules/kyverno/security-policies.tf`. |
| `OOMKilled` scan pods | A very large image | Raise `trivy.resources.limits.memory` in `stacks/trivy-operator/main.tf`. |
| `DeadlineExceeded` on first scans | Layer download from the cache took longer than `scanJobTimeout` | Raise `operator.scanJobTimeout` and `trivy.timeout` together. |
| `toomanyrequests` in scan logs | A Docker Hub image the pull-through cache could not serve, so Trivy fell back to Docker Hub | Check the cache (`docs/architecture/networking.md`, registry VM 10.0.20.10). |
| `failed to connect to trivy server` | trivy-server not Ready (DB download on start) | `kubectl -n trivy-system logs sts/trivy-server`. It retries; the operator retries a failed scan after 15 minutes (`scanJobsRetryDelay`). |

## Node-collector

One Job per node, named `node-collector-<hash>`, at most one running at a time. It needs hostPID, granted only by PolicyException `kyverno/trivy-node-collector-hostpid`. If node assessments stop appearing, check that the exception still exists and that `--enablePolicyException=true` is set on the Kyverno admission controller.

## Pause scanning

Set `operator.vulnerabilityScannerEnabled` (and the other scanner flags) to `false` in `stacks/trivy-operator/main.tf` and land it. Existing reports stay until their TTL expires.
