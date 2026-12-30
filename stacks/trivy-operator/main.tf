# Trivy Operator: continuous vulnerability, secret, config and node scanning.
#
# Phase 2 of the software-currency design
# (docs/plans/2026-10-09-software-currency-design.md). Architecture, sizing
# and the alert/digest wiring: docs/architecture/trivy.md.
#
# What runs here:
#   - trivy-operator Deployment: watches workloads and writes report CRDs
#     (VulnerabilityReport, ExposedSecretReport, ConfigAuditReport,
#     RbacAssessmentReport, InfraAssessmentReport, ClusterComplianceReport).
#     It also serves trivy_* metrics on :8080, scraped by the
#     kubernetes-service-endpoints job (stacks/monitoring).
#   - trivy-server StatefulSet: holds the vulnerability DB and the per-layer
#     analysis cache, so scan jobs neither download the DB nor re-analyse
#     a layer the server has already seen.
#   - scan Jobs (at most 2 at a time) and one node-collector Job per node.
#
# Prerequisites in stacks/kyverno (security-policies.tf):
#   - mirror.gcr.io/aquasec/* on the require-trusted-registries list
#   - PolicyException trivy-node-collector-hostpid (hostPID for the
#     node-collector only)

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "trivy_system" {
  metadata {
    name = "trivy-system"
    labels = merge({
      # Aux tier: the aux ResourceQuota (2 CPU / 3Gi
      # requests, 20 pods), which fits the operator, server and 3 scan jobs.
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "trivy_operator" {
  namespace        = kubernetes_namespace.trivy_system.metadata[0].name
  create_namespace = false
  name             = "trivy-operator"
  repository       = "https://aquasecurity.github.io/helm-charts/"
  chart            = "trivy-operator"
  # Latest on 2026-10-10 (app v0.35.0, Trivy 0.75.0). Renovate owns this pin.
  # Helm installs the chart's CRDs on first install only, so a chart bump that
  # changes a report CRD needs the CRDs applied separately (see trivy.md).
  version = "0.39.0"

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = [yamlencode({
    # Report on every namespace except two whose pods live for minutes:
    # `verify` (verify-runner Jobs and probe pods) and `local-path-storage`
    # (a busybox helper pod per volume create/delete; the provisioner image
    # there goes unscanned with it). On 2026-10-10 these, with Woodpecker step
    # pods, made up most of the ~350 scan Jobs per hour; each scan of a pod
    # that is gone a minute later is wasted registry and etcd traffic. Other
    # bare pods (static control-plane pods) stay in scope.
    excludeNamespaces = "verify,local-path-storage"

    operator = {
      # One scan job at a time (3 until 2026-10-10, 2 until 2026-10-19). A
      # scan unpacks the image's layers onto its node's disk, and every node
      # disk lives in the same thin pool as etcd. On 2026-10-19 two parallel
      # scans wrote 16.7 MB/s (frigate:0.18.2-tensorrt, node5) and 30 MB/s
      # (calibre-web-automated, node2) while the thin pool sat at 100%
      # utilisation and etcd WAL fsync p99 was 3-8 s. One at a time also
      # means fewer first-time pulls through the registry cache and a lower
      # peak of report writes into etcd. Cost: a full pass takes longer, and
      # a deleted report can wait up to scanJobsRetryDelay for the slot.
      scanJobsConcurrentLimit = 1
      scanNodeCollectorLimit  = 1
      # The first scan of a large image downloads every layer; the 5m default
      # is too short for multi-GB images.
      scanJobTimeout = "10m"
      # A failed scan is retried after this delay (chart default 30s). One
      # image whose layer read kept failing was rescanned 59 times in 6 hours,
      # each attempt pulling the same multi-GB layer again.
      scanJobsRetryDelay = "15m"

      # All four scan types from the design: image vulnerabilities, secrets in
      # images, config audit including RBAC, and node/cluster components.
      vulnerabilityScannerEnabled   = true
      exposedSecretScannerEnabled   = true
      configAuditScannerEnabled     = true
      rbacAssessmentScannerEnabled  = true
      infraAssessmentScannerEnabled = true
      clusterComplianceEnabled      = true

      # SBOM reports are the largest report type and nothing here reads them.
      # Off to keep etcd lean (etcd was 264 MB on 2026-10-10 and has had
      # latency trouble from report volume before; see stacks/kyverno).
      sbomGenerationEnabled = false

      # Vulnerability and exposed-secret reports expire after 168h (24h until
      # 2026-10-10, 72h until 2026-12-29), which triggers a rescan against the
      # latest DB. Unchanged layers are cached on trivy-server, so a rescan
      # only fetches the manifest and config, but each is a pod start: at 72h
      # scan Jobs were 26% of the pod starts on the workers, about 800 HDD
      # writes each (docs/research/2026-12-29-r730-host-io/nodes.md). A new
      # workload revision is still scanned at once; a new CVE in an unchanged
      # image shows up within 7 days.
      scannerReportTTL = "168h"

      # Scan jobs talk to the built-in trivy-server (ClientServer mode) instead
      # of each downloading the vulnerability DB into an emptyDir.
      #
      # Image mode stays (trivy.command = "image"). Node filesystem mode
      # (trivy.command = "rootfs": the scan pod runs the workload's own image
      # as root on the workload's node, imagePullPolicy Never) was evaluated on
      # 2026-10-10 against operator v0.35.0 and not adopted:
      #   - CronJobs return ErrUnSupportedKind (pkg/kube/object.go GetNodeName),
      #     so the ~130 CronJob images would lose vulnerability and secret
      #     coverage; Sablier-parked workloads would go unscanned while parked.
      #   - a rootfs scan re-reads every file of the image on each rescan
      #     (the secret scanner reads all of them), from node disks that live
      #     on the same HDD as etcd. Image mode with the server's layer cache
      #     reads nothing again for an unchanged image.
      #   - scan pods are pinned with nodeName onto nodes whose memory
      #     requests sit at 82-99%.
      # The trivy-server cache is what stops repeat pulls: keep the server pod
      # running. A trivy-server restart empties it, and the following rescans
      # pull every layer once more through the registry cache.
      builtInTrivyServer = true

      # Per-CVE series (trivy_vulnerability_id), needed to tell fixable from
      # unfixable. Prometheus keeps only the fixable Critical/High ones and
      # drops the long text labels (metric_relabel_configs in
      # prometheus_chart_values.tpl).
      metricsVulnIdEnabled = true
    }

    trivyOperator = {
      # Woodpecker step pods (label woodpecker-ci.org/step) and their
      # Services (woodpecker-ci.org/task-uuid) live for one pipeline step.
      # Skipping them by label keeps the woodpecker server and agent
      # StatefulSets scanned. 199 step pods got scan Jobs in 12h on 2026-10-10.
      skipResourceByLabels = "woodpecker-ci.org/step,woodpecker-ci.org/task-uuid"
      # Scan and node-collector Job pods the operator creates.
      scanJobPodPriorityClassName = local.rg.class
    }

    service = {
      annotations = {
        "prometheus.io/scrape" = "true"
      }
    }

    trivy = {
      # Critical and High only. The alerts act on these two, and the weekly
      # digest counts them. Medium/Low/Unknown roughly triple the size of each
      # VulnerabilityReport in etcd for findings nobody acts on. Widening this
      # is a one-line change followed by a rescan.
      severity      = "CRITICAL,HIGH"
      ignoreUnfixed = false
      timeout       = "10m0s"

      # Chart default minus ResourceQuota, PersistentVolume and
      # PersistentVolumeClaim. A ResourceQuota report is keyed on a hash of
      # the whole object, status included, so every pod start or stop in a
      # namespace re-evaluated and rewrote its report: about 920 of the ~1300
      # ConfigAuditReport writes per hour on 2026-10-10, 400 of them for
      # trivy-system's own quota, which each scan Job changes. The 170
      # PersistentVolume and 159 PersistentVolumeClaim reports held no
      # Critical or High finding on 2026-10-19 and nothing reads them.
      supportedConfigAuditKinds = "Workload,Service,Role,ClusterRole,NetworkPolicy,Ingress,LimitRange"

      # Suppressed exposed-secret findings, written to .trivyignore.yaml and
      # mounted into every scan Job (TRIVY_IGNOREFILE). Each entry was
      # reviewed on 2026-10-19 as a key that ships inside a third-party image
      # and is not ours. Suppressing here keeps the finding out of the
      # ExposedSecretReport, so TrivyExposedSecretInImage and the weekly
      # digest stop counting it; a new secret at any other path still alerts.
      # Paths are doublestar globs matched against the report target, which
      # starts with "/". Changing this list takes effect at the next scan of
      # each image (scannerReportTTL, or delete its ExposedSecretReport).
      ignoreFileName = ".trivyignore.yaml"
      ignoreFile = {
        secrets = [
          {
            id = "private-key"
            paths = [
              "/etc/ssl/private/ssl-cert-snakeoil.key",
              "/etc/ssl/apache2/server.key",
            ]
            statement = "Self-signed key the Debian ssl-cert package (snakeoil) or the phpipam-www image generates at build time. Not used for any TLS we serve."
          },
          {
            id        = "private-key"
            paths     = ["/**/site-packages/slapdtest/certs/*.key"]
            statement = "python-ldap test fixtures (slapdtest), published in the python-ldap source tree."
          },
          {
            id        = "private-key"
            paths     = ["/usr/local/openresty/pod/**"]
            statement = "Example key in the lua-resty-rsa documentation shipped with OpenResty."
          },
          {
            id        = "azure-storage-account-key"
            paths     = ["/usr/src/nextcloud/3rdparty/microsoft/azure-storage-common/**"]
            statement = "Public Azurite emulator key (devstoreaccount1) in the Azure Storage SDK bundled with Nextcloud."
          },
          {
            id = "aws-access-key-id"
            # The .pyc is the compiled copy uv writes when an image sets
            # UV_COMPILE_BYTECODE=1 (reels-worker); it holds the same key.
            paths = [
              "/**/yt_dlp/extractor/shahid.py",
              "/**/yt_dlp/extractor/__pycache__/shahid.*.pyc",
            ]
            statement = "Public AWS key ID embedded by the yt-dlp Shahid extractor."
          },
          {
            id = "private-key"
            # pnpm store copies of happy-dom 21.0.4's
            # src/fetch/certificate/FetchHTTPSCertificate.ts and
            # lib/fetch/certificate/FetchHTTPSCertificate.js, byte-identical to
            # the npm tarball (checked 2026-12-08). The store names a file by
            # the SHA-512 of its content, so these exact paths survive image
            # bumps while the file is unchanged, and a changed file alerts
            # again for review. Trivy skips node_modules, so only the store
            # copies are reported.
            paths = [
              "/root/.local/share/pnpm/store/v11/files/1c/4b4cba4b152166979ba0a80bfaa5021af1a3370a2ca808a62191ed025abadc3bdbfba25bb10cb0475acb9196155b0884b90afcb8c520d429e8d43ea6302815",
              "/root/.local/share/pnpm/store/v11/files/a2/5328449d734287715498f1abf179a21980aec52e9021c85b837a0f70b75b0d20dfeb08e871878dee929f91995fdda07ba25365d4452d6addbc01d448541b9b",
            ]
            statement = "Public self-signed key that happy-dom ships for its own HTTPS fetches, in the pnpm store of the immich-cli image (camera-import)."
          },
          {
            id        = "azure-sas-token"
            paths     = ["/root/.npm/**"]
            statement = "Expired read-only Azure SAS URL in the npm cache of the Playwright base image used by chrome-service."
          },
          {
            id = "private-key"
            # Test fixture in the openid_connect gem's spec/ directory, which
            # the gem package ships. Byte-identical to the file in the public
            # nov/openid_connect repo at v2.5.0 (checked 2026-12-19, dawarich
            # 1.26.0). Pinned to that one file, any gem version.
            paths     = ["/**/gems/openid_connect-*/spec/mock_response/public_keys/private_key.pem"]
            statement = "Public test-fixture key in the openid_connect Ruby gem's specs, bundled in the dawarich image."
          },
          {
            id = "azure-storage-account-key"
            # Langfuse's compiled Next.js bundle (langfuse/langfuse 4.104.0 and
            # 4.105.0, checked 2026-12-26): the match is the Azurite emulator
            # connection string (AccountName=devstoreaccount1), a key Microsoft
            # publishes for local development. Langfuse uses it as the default
            # for its Azure blob-storage client in dev.
            paths     = ["/app/web/.next/**"]
            statement = "Public Azurite emulator key (devstoreaccount1) in Langfuse's Next.js bundle."
          },
          {
            id = "gcp-service-account"
            # Same bundle: the matches are the placeholder text of the
            # blob-storage and LLM-connection settings forms
            # (placeholder:'{"type": "service_account", ...}'), not a key.
            paths     = ["/app/web/.next/**"]
            statement = "GCP service-account JSON placeholder in Langfuse's settings forms (Next.js bundle)."
          },
        ]
      }

      # Vulnerability ignore policy for the frigate namespace only (operator
      # key trivy.ignorePolicy.<namespace>; Rego v0, input is one finding).
      # The frigate tensorrt image installs Debian 12 (bookworm) packages, but
      # Trivy reads its OS as Debian 13 and compares them with trixie's fixed
      # versions. The Debian security tracker lists each of these bookworm
      # versions as fixed (checked 2026-12-08): freetype DSA-5880-1 fixed in
      # 2.12.1+dfsg-5+deb12u4, nghttp2 DSA-5570-1 in 1.52.0-1+deb12u1, brotli
      # DLA-4855-1 in 1.0.9-2+deb12u1. Each entry pins the CVE, package and
      # installed version, so an older or newer build is reported again.
      "ignorePolicy.frigate" = <<-EOT
        package trivy

        default ignore = false

        fixed_in_bookworm := {
          ["CVE-2025-27363", "libfreetype6", "2.12.1+dfsg-5+deb12u4"],
          ["CVE-2023-44487", "libnghttp2-14", "1.52.0-1+deb12u3"],
          ["CVE-2026-111497", "libbrotli1", "1.0.9-2+deb12u1"],
        }

        ignore {
          fixed_in_bookworm[[input.VulnerabilityID, input.PkgName, input.InstalledVersion]]
        }
      EOT

      # trivy-server cache on emptyDir: the DB and layer cache rebuild on their
      # own after a restart, and a PVC would add a Proxmox LUN or pin the pod
      # to one node for data that needs no backup.
      storageClassEnabled = false
      # trivy-server StatefulSet: the class of the namespace's restart group.
      priorityClassName = local.rg.class
      server = {
        resources = {
          requests = { cpu = "100m", memory = "512Mi" }
          limits   = { memory = "2Gi" }
        }
      }

      # Scan job containers. Analysis of large images can exceed the 500M
      # chart default.
      resources = {
        requests = { cpu = "100m", memory = "128M" }
        limits   = { memory = "1Gi" }
      }

      # Pull image manifests and layers through the LAN pull-through caches
      # (registry VM 10.0.20.10, stacks/infra: 5000 Docker Hub, 5020 Quay,
      # 5030 registry.k8s.io, 5040 reg.kyverno.io) instead of the upstream
      # registries. Docker Hub rate-limits anonymous pulls, and the cache
      # pulls with an account. docker.n8n.io fronts Docker Hub's n8nio/n8n, so
      # it maps to the Docker Hub cache; the first scan hit Docker Hub's
      # anonymous pull limit there.
      # GHCR is not mirrored (removed 2026-10-10): GHCR images were about 20
      # GB of the 42 GB the first scan wrote into the cache VM's 61 GB disk,
      # which filled it. GHCR has no Docker Hub-style anonymous limit, so
      # scans read it directly and the cache holds only what nodes pull.
      # Trivy tries each mirror first and falls back to the original registry
      # on any error, and reports keep the original image name. The cache
      # speaks plain HTTP; go-containerregistry uses http for RFC 1918 hosts.
      # (The chart's trivy.registry.mirror option is not used: it rewrites the
      # image name outright, with no fallback, and breaks the mapping of
      # registry credentials for private ghcr.io images.)
      configFile = {
        registry = {
          mirrors = {
            "index.docker.io" = ["10.0.20.10:5000"]
            "quay.io"         = ["10.0.20.10:5020"]
            "registry.k8s.io" = ["10.0.20.10:5030"]
            "reg.kyverno.io"  = ["10.0.20.10:5040"]
            "docker.n8n.io"   = ["10.0.20.10:5000"]
          }
        }
      }
    }

    nodeCollector = {
      # One node-collector per node, including the control plane and the
      # GPU node, so every node gets an infra assessment.
      tolerations = [
        { key = "node-role.kubernetes.io/control-plane", operator = "Exists", effect = "NoSchedule" },
        { key = "nvidia.com/gpu", operator = "Exists", effect = "NoSchedule" },
      ]
    }

    # The operator caches every report and watched workload in memory.
    # Measured over 28 days to 2026-12-28: working set averages ~700 MiB,
    # daily peaks 750-1020 MiB, and it was memcg OOM-killed at the old 1Gi
    # limit on 2026-12-28 (KernelOOMKiller, anon-rss 1.0 GB). The request
    # follows the steady state; the limit leaves room for report growth.
    resources = {
      requests = { cpu = "50m", memory = "768Mi" }
      limits   = { memory = "2Gi" }
    }

    # Operator Deployment.
    priorityClassName = local.rg.class
  })]
}
