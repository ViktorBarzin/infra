variable "tls_secret_name" {
  type      = string
  sensitive = true
}

variable "nfs_server" {
  type = string
}
resource "kubernetes_namespace" "vault" {
  metadata {
    name = "vault"
    labels = {
      tier            = local.tiers.core
      "restart-group" = "1-critical"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

locals {
  # One pin for the server, the auto-unseal sidecar and the raft-backup
  # CronJob, so the three cannot drift apart. Chart 0.34.1 defaults
  # server.image.tag to 2.0.4, so the tag must always be set explicitly.
  # Upgrade path: docs/plans/2026-10-09-software-currency-design.md (Phase 1).
  vault_version = "2.2.0"
}

resource "helm_release" "vault" {
  name             = "vault"
  namespace        = kubernetes_namespace.vault.metadata[0].name
  create_namespace = false
  repository       = "https://helm.releases.hashicorp.com"
  chart            = "vault"
  version          = "0.35.0"
  atomic           = false # HA pods start sealed — readiness probes fail until unsealed
  timeout          = 600

  values = [yamlencode({
    global = { enabled = true }

    server = {
      enabled = true

      image = {
        repository = "hashicorp/vault"
        tag        = local.vault_version
      }

      # Explicit, not left to Kyverno's inject-priority-class-from-tier: that
      # webhook has failurePolicy Ignore, so a pod created while Kyverno is
      # unreachable starts with no priority class. vault-1 was created that way
      # on 2026-09-27 and ran without one, preemptible by any tiered pod.
      # tier-0-core matches the vault namespace's tier label. The StatefulSet is
      # OnDelete, so this reaches each pod only when that pod is recreated.
      priorityClassName = "tier-0-core"

      resources = {
        requests = { memory = "384Mi", cpu = "100m" }
        limits   = { memory = "384Mi" }
      }

      # Allow scheduling on GPU node (node1)
      tolerations = [{
        key      = "nvidia.com/gpu"
        operator = "Exists"
        effect   = "NoSchedule"
      }]

      dataStorage = {
        enabled      = true
        size         = "2Gi"
        storageClass = "proxmox-lvm-encrypted" # Migrated 2026-04-25 from nfs-proxmox; raft fsync is NFS-hostile (post-mortems/2026-04-22-vault-raft-leader-deadlock.md)
      }

      auditStorage = {
        enabled      = true
        size         = "2Gi"
        storageClass = "proxmox-lvm-encrypted" # Migrated 2026-04-25 from nfs-proxmox
        # Note: pvc-autoresizer annotations on audit-vault-{0,1,2} are
        # NOT declared here. The chart maps `annotations` into the
        # StatefulSet's volumeClaimTemplates, which is immutable
        # post-creation — every helm upgrade with this block set fails
        # with "StatefulSet spec: Forbidden" (rev 16-19 on 2026-05-10).
        # Instead, the annotations are applied directly to the live
        # PVCs via the kubernetes_annotations resources below.
      }

      standalone = { enabled = false }

      ha = {
        enabled  = true
        replicas = 3

        # Editing `config` below does NOT restart anything. The chart renders
        # it into the vault-config ConfigMap, the pod template carries no
        # checksum annotation, and the StatefulSet is updateStrategy: OnDelete
        # (deliberate for HA Vault — the operator, not the controller, decides
        # when a leader election happens). So an apply is non-disruptive and the
        # running pods keep the old config until deleted one at a time,
        # standbys first and the leader last, verifying unseal and raft health
        # between each. See docs/runbooks/vault-raft-leader-deadlock.md.
        raft = {
          enabled   = true
          setNodeId = true
          config    = <<-EOT
            ui = true

            listener "tcp" {
              tls_disable     = 1
              address         = "[::]:8200"
              cluster_address = "[::]:8201"

              # Trust X-Forwarded-For from in-cluster sources only (Traefik runs in pod CIDR).
              # Without this, every audit log entry shows Traefik's pod IP instead of the
              # real client IP — V7 (Viktor identity from non-allowlist source IP) needs the
              # real client IP to work. Pod CIDR = 10.10.0.0/16 per kubeadm-config.
              # See docs/architecture/security.md "Audit Logging & Anomaly Detection".
              x_forwarded_for_authorized_addrs      = "10.10.0.0/16"
              x_forwarded_for_reject_not_authorized = false
              x_forwarded_for_reject_not_present    = false
            }

            storage "raft" {
              path = "/vault/data"
              retry_join {
                leader_api_addr = "http://vault-0.vault-internal:8200"
              }
              retry_join {
                leader_api_addr = "http://vault-1.vault-internal:8200"
              }
              retry_join {
                leader_api_addr = "http://vault-2.vault-internal:8200"
              }
            }

            # Metrics-only listener, separate from the public one on 8200.
            #
            # `unauthenticated_metrics_access` cannot go on the 8200 listener:
            # that one is what https://vault.viktorbarzin.me serves (ingress ->
            # vault-active:8200, auth = "none" because Vault does its own auth),
            # so enabling it there would publish /v1/sys/metrics to the internet.
            # Vault telemetry carries every mount path and policy name as label
            # values (vault_route_*{mount_point}, vault_token_count_by_policy),
            # which is a map of the secret store for anyone who asks.
            # Verified 2026-09-03: vault.viktorbarzin.me resolves to Cloudflare
            # (104.21.3.16) publicly and /v1/sys/health already answers 200
            # through the edge, so the path is genuinely reachable.
            #
            # Port 8202 is already declared as a containerPort on the
            # StatefulSet (name http-rep, the Enterprise replication port).
            # This is OSS Vault with no Enterprise license, so nothing binds it
            # and nothing will; reusing it keeps the port visible in the pod
            # spec instead of listening on an undeclared one. No Service maps
            # 8202, and the vault namespace has no NetworkPolicy, so Prometheus
            # reaches it directly on the pod IP and nothing else can.
            #
            # A second listener also opens a cluster port at address+1, so the
            # pods now listen on 8203 as well. It is inert: VAULT_CLUSTER_ADDR
            # still advertises 8201, nothing dials 8203, and no Service maps it
            # either. Noted because it is visible in netstat and otherwise
            # looks unexplained.
            listener "tcp" {
              tls_disable = 1
              address     = "[::]:8202"

              telemetry {
                unauthenticated_metrics_access = true
              }
            }

            # Without this stanza the metrics endpoint answers but holds almost
            # nothing. disable_hostname strips the pod hostname from every
            # metric NAME (Vault prepends it otherwise), which would make
            # vault_core_active unqueryable as a single series.
            telemetry {
              prometheus_retention_time = "24h"
              disable_hostname          = true
            }

            service_registration "kubernetes" {}
          EOT
        }
      }

      # fsGroupChangePolicy=OnRootMismatch skips recursive chown on restart.
      # Without this, kubelet walks every file over NFS each restart; during
      # 2026-04-22 outage this looped for 10m+ and blocked quorum recovery.
      # The other four fields restore the chart defaults — providing pod{}
      # replaces them, and missing fsGroup left vault unable to write to
      # the freshly-formatted ext4 PVC during the 2026-04-25 migration.
      statefulSet = {
        securityContext = {
          pod = {
            fsGroupChangePolicy = "OnRootMismatch"
            fsGroup             = 1000
            runAsGroup          = 1000
            runAsUser           = 100
            runAsNonRoot        = true
          }
        }
      }

      # Mount unseal key secret
      extraVolumes = [{
        type = "secret"
        name = "vault-unseal-key"
      }]

      # Sidecars:
      #   1. auto-unseal — polls every 10s, unseals if sealed
      #   2. audit-tail — tails /vault/audit/vault-audit.log to stdout so Alloy
      #      (the DaemonSet log shipper) picks it up via kubelet log path and
      #      forwards to Loki with job=vault-audit. Without this sidecar the
      #      audit log sits on the audit PVC and never reaches Loki — meaning
      #      V1-V7 alert rules can't fire. See docs/architecture/security.md
      #      "Audit Logging & Anomaly Detection".
      extraContainers = [
        {
          name    = "auto-unseal"
          image   = "hashicorp/vault:${local.vault_version}"
          command = ["/bin/sh", "-c"]
          args = [join("", [
            "while true; do ",
            "sealed=$(VAULT_ADDR=http://127.0.0.1:8200 vault status -format=json 2>/dev/null | grep '\"sealed\"' | grep -o 'true\\|false'); ",
            "if [ \"$sealed\" = \"true\" ]; then ",
            "echo \"$(date): Vault is sealed, unsealing...\"; ",
            "VAULT_ADDR=http://127.0.0.1:8200 vault operator unseal $(cat /vault/unseal-key/unseal-key); ",
            "fi; ",
            "sleep 10; ",
            "done"
          ])]
          volumeMounts = [{
            name      = "userconfig-vault-unseal-key" # Helm chart prefixes extraVolumes with "userconfig-"
            mountPath = "/vault/unseal-key"
            readOnly  = true
          }]
          resources = {
            requests = { cpu = "10m", memory = "128Mi" }
            limits   = { memory = "128Mi" }
          }
        },
        {
          name    = "audit-tail"
          image   = "busybox:1.38"
          command = ["/bin/sh", "-c"]
          # `tail -F` follows the file across rotations. Until the file exists
          # (first audit write) we wait without spinning. Output flushed line
          # by line so Alloy gets timely log lines.
          args = [
            "set -e; mkdir -p /vault/audit; while [ ! -f /vault/audit/vault-audit.log ]; do sleep 5; done; exec tail -F /vault/audit/vault-audit.log"
          ]
          volumeMounts = [{
            name      = "audit"
            mountPath = "/vault/audit"
            readOnly  = true
          }]
          resources = {
            requests = { cpu = "5m", memory = "16Mi" }
            limits   = { memory = "32Mi" }
          }
        }
      ]
    }

    ui       = { enabled = true }
    injector = { enabled = false }
    csi      = { enabled = false }
  })]
}

# pvc-autoresizer annotations on the audit PVCs. Applied here (not via
# the chart's `server.auditStorage.annotations`) because StatefulSet
# volumeClaimTemplates are immutable post-creation — the chart-mediated
# path fails the helm upgrade with "spec: Forbidden". Audit logs grow
# unbounded per request; allow the volume to expand to 10Gi rather
# than ride a stuck-Pending vault-N the moment the PVC fills.
resource "kubernetes_annotations" "audit_vault_autoresizer" {
  for_each    = toset(["0", "1", "2"])
  api_version = "v1"
  kind        = "PersistentVolumeClaim"
  metadata {
    name      = "audit-vault-${each.key}"
    namespace = "vault"
  }
  annotations = {
    "resize.topolvm.io/threshold"     = "10%"
    "resize.topolvm.io/increase"      = "100%"
    "resize.topolvm.io/storage_limit" = "10Gi"
  }
  force      = true
  depends_on = [helm_release.vault]
}

# --- Self-read: Vault's own OIDC credentials from KV ---

# Ephemeral, and read only by write-only arguments, so neither secret/vault nor
# the secrets it holds are saved in this stack's state (docs/agents/terraform.md,
# "Provider credentials"). Write-only arguments are sent only when their
# *_wo_version changes: after changing authentik_client_secret,
# dbaas_root_password or dbaas_postgresql_root_password in secret/vault, bump the
# matching version below and apply.
#
# No depends_on on helm_release.vault, for the same reason as
# data.vault_kv_secret_v2.platform below: with it, a pending change to the
# release defers this read to apply time.
ephemeral "vault_kv_secret_v2" "vault" {
  mount = "secret"
  name  = "vault"
}

# --- OIDC Authentication via Authentik ---

resource "vault_jwt_auth_backend" "oidc" {
  path               = "oidc"
  type               = "oidc"
  oidc_discovery_url = "https://authentik.viktorbarzin.me/application/o/vault/"
  # The client ID is public (every login redirect carries it); it matches
  # secret/vault authentik_client_id. A normal argument cannot take an
  # ephemeral value, so it is written here.
  oidc_client_id                = "cwvzwynkmitTTGSBvIfnFzbSG2btJJ62b6T0uA5M"
  oidc_client_secret_wo         = ephemeral.vault_kv_secret_v2.vault.data["authentik_client_secret"]
  oidc_client_secret_wo_version = 1
  default_role                  = "default"
  # Every tune field spelled out with its live value. Declaring only
  # listing_visibility left a permanent plan diff (the provider plans the
  # undeclared fields away every time) that sat unapplied and was mistaken for
  # pending work (2026-10-02). These are Vault's own defaults (768h = the
  # system TTL); OIDC login tokens get their 7d TTL from the role below.
  tune {
    listing_visibility           = "hidden"
    default_lease_ttl            = "768h"
    max_lease_ttl                = "768h"
    token_type                   = "default-service"
    allowed_response_headers     = []
    audit_non_hmac_request_keys  = []
    audit_non_hmac_response_keys = []
    passthrough_request_headers  = []
  }
  depends_on = [helm_release.vault]
}

resource "vault_jwt_auth_backend_role" "default" {
  backend        = vault_jwt_auth_backend.oidc.path
  role_name      = "default"
  token_policies = ["default"]
  token_ttl      = 604800
  token_max_ttl  = 604800
  user_claim     = "email"
  groups_claim   = "groups"
  role_type      = "oidc"
  allowed_redirect_uris = [
    "https://vault.viktorbarzin.me/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback",
  ]
  oidc_scopes = ["openid", "email", "profile"]
}

# An agent session logs in through this role (enforced-identity plan, step 8):
# `vault login -method=oidc role=agent`. Same person, same groups and so the
# same policies as `default`, but the token carries role=agent in its
# metadata and in every audit entry, so Vault's audit log tells a person's
# agent from the person. A shorter TTL, because the token sits in an agent's
# environment.
resource "vault_jwt_auth_backend_role" "agent" {
  backend        = vault_jwt_auth_backend.oidc.path
  role_name      = "agent"
  token_policies = ["default"]
  token_ttl      = 86400
  token_max_ttl  = 604800
  user_claim     = "email"
  groups_claim   = "groups"
  role_type      = "oidc"
  claim_mappings = { email = "agent_of" }
  allowed_redirect_uris = [
    "https://vault.viktorbarzin.me/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback",
  ]
  oidc_scopes = ["openid", "email", "profile"]
}

resource "vault_policy" "admin" {
  name   = "vault-admin"
  policy = <<-EOT
    path "*" {
      capabilities = ["create", "read", "update", "delete", "list", "sudo"]
    }
  EOT
}

resource "vault_policy" "sops_admin" {
  name   = "sops-admin"
  policy = <<-EOT
    path "transit/encrypt/sops-state-*" { capabilities = ["update"] }
    path "transit/decrypt/sops-state-*" { capabilities = ["update"] }
    path "transit/keys/sops-state-*"    { capabilities = ["create", "read", "update"] }
  EOT
}

resource "vault_identity_group" "admins" {
  name     = "authentik-admins"
  type     = "external"
  policies = [vault_policy.admin.name, vault_policy.sops_admin.name]
}

# vault-admins is a rights group with no Authentik superuser flag
# (stacks/authentik/rights-groups.tf). Until 2026-11-15 this mapped
# "authentik Admins", which is superuser, so anything that needed Vault admin
# had to be an Authentik admin as well (enforced-identity plan, step 7).
resource "vault_identity_group_alias" "admins" {
  name           = "vault-admins"
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_group.admins.id
}

# Deal Watchers (stacks/authentik/deal-watchers.tf): read the changedetection
# API key that `homelab deals` uses (docs/runbooks/deal-watches.md). This
# reaches OIDC logins; devvm periodic tokens carry no group, so each member's
# token policy names the path as well (projects-emo).
resource "vault_policy" "deal_watchers" {
  name   = "deal-watchers"
  policy = <<-EOT
    path "secret/data/workstation/shared/deal-watches" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_identity_group" "deal_watchers" {
  name     = "deal-watchers"
  type     = "external"
  policies = [vault_policy.deal_watchers.name]
}

resource "vault_identity_group_alias" "deal_watchers" {
  name           = "Deal Watchers"
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_group.deal_watchers.id
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Vault has its own auth (OIDC, K8s, tokens). External CLI clients,
  # `vault login -method=oidc`, the OIDC callback URL, and Terraform providers
  # all hit https://vault.viktorbarzin.me — forward-auth would block every
  # non-browser client and break the OIDC redirect flow itself.
  # auth = "none": Vault has its own auth (OIDC, K8s, tokens); external CLI clients + OIDC callbacks would break with forward-auth.
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.vault.metadata[0].name
  name            = "vault"
  service_name    = "vault-active"
  tls_secret_name = var.tls_secret_name
  port            = 8200
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Vault"
    "gethomepage.dev/description"  = "HashiCorp Vault - Secrets Management"
    "gethomepage.dev/icon"         = "vault.png"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}

# The devvm (10.0.10.10) reaches Vault without the shared traefik-rate-limit
# (10 req/s per client, burst 50, per Traefik pod). A terragrunt plan or apply
# from the devvm reads many Vault paths in a burst, and the vault router
# answered 1,233 requests with 429 in the 7 days to 2026-10-19. This route
# matches only that client address, which Traefik reads from the TCP peer
# (PROXY protocol from pfSense), not from a header, and has a higher priority
# than the Ingress above. It carries no middlewares: Vault's own auth gates
# every request, and its API clients read Vault's status codes directly.
# Everyone else still goes through the Ingress and its rate limit.
resource "kubernetes_manifest" "vault_devvm_ingressroute" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "vault-devvm"
      namespace = kubernetes_namespace.vault.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match    = "Host(`vault.viktorbarzin.me`) && ClientIP(`10.0.10.10/32`)"
        kind     = "Rule"
        priority = 1000
        services = [{
          name = "vault-active"
          port = 8200
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# --- Audit Logging ---

resource "vault_audit" "file" {
  type = "file"
  options = {
    file_path = "/vault/audit/vault-audit.log"
  }
  depends_on = [helm_release.vault]
}

# --- Raft Snapshot Backups ---
#
# The backup job logs in through Kubernetes auth as its own ServiceAccount and
# gets a 15-minute token that can only read a raft snapshot. It used the root
# token from the hand-made vault-root-token Secret until 2026-12-06; that token
# was revoked because a copy of it sat in the public repo's history under
# classical encryption (docs/plans/2026-12-06-post-quantum-hardening.md, 4c).

resource "vault_policy" "raft_backup" {
  name   = "raft-backup"
  policy = <<-EOT
    path "sys/storage/raft/snapshot" {
      capabilities = ["read"]
    }
  EOT
}

resource "kubernetes_service_account" "raft_backup" {
  metadata {
    name      = "vault-raft-backup"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
}

resource "vault_kubernetes_auth_backend_role" "raft_backup" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vault-raft-backup"
  bound_service_account_names      = [kubernetes_service_account.raft_backup.metadata[0].name]
  bound_service_account_namespaces = [kubernetes_namespace.vault.metadata[0].name]
  token_policies                   = [vault_policy.raft_backup.name]
  token_ttl                        = 900
  token_max_ttl                    = 900
}

module "vault_backup_nfs_host" {
  source     = "../../modules/kubernetes/nfs_volume"
  name       = "vault-backup-host"
  namespace  = kubernetes_namespace.vault.metadata[0].name
  nfs_server = "192.168.1.127"
  nfs_path   = "/srv/nfs/vault-backup"
  storage    = "5Gi"
}

resource "kubernetes_cron_job_v1" "vault_backup" {
  metadata {
    name      = "vault-raft-backup"
    namespace = kubernetes_namespace.vault.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    schedule = "0 2 * * 0"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    job_template {
      metadata {}
      spec {
        backoff_limit = 6
        template {
          metadata {}
          spec {
            container {
              name    = "backup"
              image   = "hashicorp/vault:${local.vault_version}"
              command = ["/bin/sh", "-c"]
              args = [join("", [
                "set -eu; ",
                "_t0=$(date +%s); ",
                "_rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0); ",
                "_wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0); ",
                "export VAULT_ADDR=http://vault-active.vault.svc.cluster.local:8200 && ",
                "export VAULT_TOKEN=$(vault write -field=token auth/kubernetes/login role=${vault_kubernetes_auth_backend_role.raft_backup.role_name} jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token) && ",
                "TIMESTAMP=$(date +%Y%m%d-%H%M%S) && ",
                "vault operator raft snapshot save /backup/vault-raft-$TIMESTAMP.db && ",
                "find /backup -name '*.db' -mtime +30 -delete && ",
                "echo \"Backup done: vault-raft-$TIMESTAMP.db\" && ls -lh /backup/ && ",
                "_dur=$(( $(date +%s) - _t0 )); ",
                "_rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0); ",
                "_wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0); ",
                "echo '=== Backup IO Stats ==='; ",
                "echo \"duration: $${_dur}s\"; ",
                "echo \"read:    $(( (_rb1 - _rb0) / 1048576 )) MiB\"; ",
                "echo \"written: $(( (_wb1 - _wb0) / 1048576 )) MiB\"; ",
                "echo \"output:  $(ls -lh /backup/vault-raft-$TIMESTAMP.db | awk '{print $5}')\"; ",
                "_out_bytes=$(stat -c%s /backup/vault-raft-$TIMESTAMP.db); ",
                "wget -qO- --post-data \"backup_duration_seconds $${_dur}\nbackup_read_bytes $((_rb1 - _rb0))\nbackup_written_bytes $((_wb1 - _wb0))\nbackup_output_bytes $${_out_bytes}\nbackup_last_success_timestamp $(date +%s)\n\" ",
                "\"http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/vault-raft-backup\" || true"
              ])]
              volume_mount {
                mount_path = "/backup"
                name       = "backup-storage"
              }
            }
            service_account_name = kubernetes_service_account.raft_backup.metadata[0].name
            restart_policy       = "OnFailure"
            volume {
              name = "backup-storage"
              persistent_volume_claim {
                claim_name = module.vault_backup_nfs_host.claim_name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}


# --- Audit Log Rotation ---
#
# The file audit device appends to /vault/audit/vault-audit.log forever; Vault
# never rotates it. When the volume fills, Vault FAILS CLOSED — every audited
# request returns HTTP 500 while sys/health keeps answering 200, so the cluster
# looks healthy while nothing works. That is the 2026-08-23 outage: the audit
# volume on the active leader hit its pvc-autoresizer storage_limit of 10Gi and
# all 132 ExternalSecrets stopped syncing for ~28h.
# Runbook: docs/runbooks/vault-audit-device-full.md
#
# pvc-autoresizer is not the fix here — it grew audit-vault-1 4Gi -> 8Gi -> 10Gi
# and then correctly stopped at its configured ceiling. Growing a volume only
# chooses when unbounded growth hits the wall; rotation is what bounds it.
#
# audit-vault-N is RWO and already mounted by vault-N, so a job pod cannot mount
# it. Rotation therefore goes through `kubectl exec`, which is why this needs a
# ServiceAccount with pods/exec rather than a volume mount.
#
# The archive is verified with `gzip -t` BEFORE the live log is truncated. If the
# stream is short (the exec is killed, the NFS write fails), the partial archive
# is deleted and the log is left untouched — the job retries tomorrow rather than
# destroying audit history it failed to copy.

resource "kubernetes_service_account" "audit_rotate" {
  metadata {
    name      = "vault-audit-rotate"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
}

resource "kubernetes_role" "audit_rotate" {
  metadata {
    name      = "vault-audit-rotate"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  # Scoped to the three Vault pods by name. RBAC resourceNames matches on a
  # subresource create because the pod name is in the request path, so this SA
  # cannot exec into anything else in the namespace even if its token leaks.
  # `list` above stays unscoped: resourceNames does not apply to list.
  rule {
    api_groups     = [""]
    resources      = ["pods/exec"]
    verbs          = ["create"]
    resource_names = ["vault-0", "vault-1", "vault-2"]
  }
}

resource "kubernetes_role_binding" "audit_rotate" {
  metadata {
    name      = "vault-audit-rotate"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.audit_rotate.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.audit_rotate.metadata[0].name
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "vault_audit_rotate" {
  metadata {
    name      = "vault-audit-rotate"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
  spec {
    # Daily, offset from the Sunday 02:00 raft snapshot so the two never share
    # the same NFS target at the same moment.
    schedule                      = "30 3 * * *"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    job_template {
      metadata {}
      spec {
        backoff_limit = 2
        template {
          metadata {}
          spec {
            service_account_name = kubernetes_service_account.audit_rotate.metadata[0].name
            container {
              name    = "rotate"
              image   = "bitnami/kubectl:latest"
              command = ["/bin/sh", "-c"]
              args = [join("", [
                "set -eu; ",
                # 500 MiB. At the observed ~150 MiB/day on the active leader the
                # live log stays well under 1 GiB between runs, and the 10Gi
                # volume keeps ~15x headroom as a backstop.
                "THRESHOLD=524288000; ",
                "ARCHIVE=/backup/audit; ",
                "mkdir -p \"$ARCHIVE\"; ",
                "ROTATED=0; FAILED=0; SKIPPED=0; BYTES=0; ",
                "for POD in vault-0 vault-1 vault-2; do ",
                "  SIZE=$(kubectl exec -n vault \"$POD\" -c vault -- stat -c%s /vault/audit/vault-audit.log 2>/dev/null || echo 0); ",
                "  if [ \"$SIZE\" -le \"$THRESHOLD\" ]; then ",
                "    echo \"$POD: $SIZE bytes, under threshold, skipping\"; SKIPPED=$((SKIPPED+1)); continue; ",
                "  fi; ",
                "  TS=$(date +%Y%m%d-%H%M%S); ",
                "  OUT=\"$ARCHIVE/vault-audit-$POD-$TS.log.gz\"; ",
                "  echo \"$POD: $SIZE bytes, rotating -> $OUT\"; ",
                # Verify the archive is complete and readable BEFORE truncating.
                # A killed exec or a short NFS write leaves a truncated .gz that
                # gzip -t rejects, and the live log is then left alone.
                "  if kubectl exec -n vault \"$POD\" -c vault -- gzip -c /vault/audit/vault-audit.log > \"$OUT\" && gzip -t \"$OUT\"; then ",
                "    kubectl exec -n vault \"$POD\" -c vault -- truncate -s 0 /vault/audit/vault-audit.log; ",
                "    GZSIZE=$(stat -c%s \"$OUT\"); BYTES=$((BYTES+GZSIZE)); ROTATED=$((ROTATED+1)); ",
                "    echo \"$POD: rotated ok, archive $GZSIZE bytes\"; ",
                "  else ",
                "    echo \"$POD: ARCHIVE FAILED verification, leaving log intact\"; rm -f \"$OUT\"; FAILED=$((FAILED+1)); ",
                "  fi; ",
                "done; ",
                "find \"$ARCHIVE\" -name '*.log.gz' -mtime +30 -delete || true; ",
                "KEPT=$(find \"$ARCHIVE\" -name '*.log.gz' | wc -l); ",
                "echo \"=== rotated=$ROTATED failed=$FAILED skipped=$SKIPPED archives_kept=$KEPT ===\"; ",
                # curl, not wget: bitnami/kubectl ships curl and has NO wget, so a
                # wget push would silently no-op and the staleness alert below
                # would never see a heartbeat. Verified against the live image.
                "curl -sf --max-time 15 --data-binary \"audit_rotate_rotated $${ROTATED}\naudit_rotate_failed $${FAILED}\naudit_rotate_skipped $${SKIPPED}\naudit_rotate_archive_bytes $${BYTES}\naudit_rotate_archives_kept $${KEPT}\naudit_rotate_last_success_timestamp $(date +%s)\n\" ",
                "\"http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/vault-audit-rotate\" || true; ",
                # Surface a verification failure as a job failure so the CronJob
                # shows up as failed rather than quietly succeeding.
                "[ \"$FAILED\" -eq 0 ]"
              ])]
              volume_mount {
                mount_path = "/backup"
                name       = "backup-storage"
              }
            }
            restart_policy = "OnFailure"
            volume {
              name = "backup-storage"
              persistent_volume_claim {
                claim_name = module.vault_backup_nfs_host.claim_name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# =============================================================================
# Kubernetes Auth Method
# =============================================================================
# Used by ESO, Woodpecker CI, and OpenClaw to authenticate to Vault.

resource "vault_auth_backend" "kubernetes" {
  type       = "kubernetes"
  depends_on = [helm_release.vault]
}

resource "vault_kubernetes_auth_backend_config" "k8s" {
  backend         = vault_auth_backend.kubernetes.path
  kubernetes_host = "https://kubernetes.default.svc"
}

# --- CI Policy & Role (Woodpecker) ---

resource "vault_policy" "ci" {
  name   = "ci"
  policy = <<-EOT
    path "secret/data/*" {
      capabilities = ["read", "list"]
    }
    # read (not only list): the vault_kv_secret_v2 data source also reads
    # the secret's metadata. Before 2026-10-10 this came from the
    # terraform-state policy, which the CI role no longer carries.
    path "secret/metadata/*" {
      capabilities = ["read", "list"]
    }
    # Allow CI to write k8s_users during automated user provisioning
    path "secret/data/platform" {
      capabilities = ["create", "read", "update"]
    }
    # stacks/authentik writes the shared Cloud Apps client here
    # (cloud-apps.tf). Only this one path; the rest of secret/cloud/*
    # belongs to Cloud's reconciler.
    path "secret/data/cloud/system" {
      capabilities = ["create", "read", "update"]
    }
    # stacks/authentik writes the cloud-inviter token here
    # (cloud-inviter.tf); of the workloads, only Cloud's console reads it.
    path "secret/data/cloud/inviter" {
      capabilities = ["create", "read", "update"]
    }
    # modules/kubernetes/tanstack_app (errors.tf) writes an app's GlitchTip
    # DSNs here, dsn_<app> and dsn_<app>_server, with `vault kv patch`, once
    # per app.
    path "secret/data/glitchtip" {
      capabilities = ["create", "read", "update"]
    }
    # The vault_kv_secret_v2 resource writes the secret's metadata after its
    # data, so the two paths above need metadata write too. Without it every
    # CI apply of stacks/authentik that touched cloud/system wrote the data,
    # then failed 403 on secret/metadata/cloud/system (infra#197).
    path "secret/metadata/cloud/system" {
      capabilities = ["create", "read", "update", "list"]
    }
    path "secret/metadata/cloud/inviter" {
      capabilities = ["create", "read", "update", "list"]
    }
    path "secret/metadata/glitchtip" {
      capabilities = ["create", "read", "update", "list"]
    }
    # .woodpecker/renew-tls.yml writes the renewed *.viktorbarzin.me
    # certificate and key here (keys fullchain and privkey). The ExternalSecret
    # tls-secret in the kyverno namespace reads it, and Kyverno clones that
    # Secret into every namespace. No stack state holds the key (ADR-0046).
    path "secret/data/tls" {
      capabilities = ["create", "read", "update"]
    }
    path "secret/metadata/tls" {
      capabilities = ["create", "read", "update", "list"]
    }
    # stacks/redis writes the shared Redis's ACL user passwords here
    # (modules/redis/acl.tf, B40). Data and metadata, for the same reason
    # as the two paths above, and delete, so reverting that change can
    # destroy the secret instead of failing every later redis apply on 403.
    path "secret/data/redis/users" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/redis/users" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/garage writes Garage's own credentials (secret/garage) and the
    # admin token copy Cloud's reconciler reads (secret/cloud/garage), from
    # random values (cloud B25). Same shape as redis/users above.
    path "secret/data/garage" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/garage" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/data/cloud/garage" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/cloud/garage" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/cloudflared writes the reconciler's Cloudflare DNS token here
    # (cloud_domains, Cloud spec 001-grants I12) once cloud_zones holds a
    # zone, and deletes it when the list empties. Exact paths only: the rest
    # of secret/cloud/* belongs to Cloud's reconciler.
    path "secret/data/cloud/cloudflare-dns" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/cloud/cloudflare-dns" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/garage also writes the S3 settings of each bucket it makes for
    # an app outside Cloud (local.app_buckets) under secret/garage-apps/.
    path "secret/data/garage-apps/*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/garage-apps/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/ha-fleet-backups writes the HA fleet backup store's url, master
    # and admin password here, once (data_json_wo). Outside secret/ha-fleet/,
    # which CI cannot write. Same shape as garage above.
    path "secret/data/ha-fleet-backups" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/ha-fleet-backups" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # Generated secrets (modules/vault/generated_secret, ADR-0046): a stack
    # writes ephemeral random values here with data_json_wo, so no state
    # holds them. One module call owns one path below this prefix. Delete,
    # so removing a call can destroy its secret instead of failing on 403.
    path "secret/data/generated/*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/generated/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/plotting-book copies its telemetry write key and DSN here with
    # data_json_wo (ADR-0046). plotting-book is a tenant namespace, so its
    # ExternalSecret reads only secret/plotting-book and secret/plotting-book/*.
    path "secret/data/plotting-book/telemetry" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/plotting-book/telemetry" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/authentik writes the passwords of Wrongmove's persona accounts
    # here (wrongmove-personas.tf). Same shape as redis/users above.
    path "secret/data/wrongmove-personas" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/wrongmove-personas" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/devvm: the bootstrap handoff (scripts/devvm-drill-handoff) mints
    # one wrapped token per new devvm through this role, nothing wider.
    path "auth/token/create/devvm-bootstrap" {
      capabilities = ["update"]
    }
    # Allow CI to get dynamic K8s deploy tokens for user namespaces
    path "kubernetes/creds/*-deployer" {
      capabilities = ["read"]
    }
    # scripts/tg reads database/static-creds/pg-terraform-state for the
    # Tier-1 PG backend; stacks read app DB passwords at plan time. Moved
    # here from the terraform-state policy on 2026-10-10 (see the role).
    path "database/static-creds/*" {
      capabilities = ["read"]
    }
    path "database/creds/*" {
      capabilities = ["read"]
    }
    # Rotate the state login on demand, after a suspected leak, instead of
    # waiting for its Tuesday rotation (ADR-0046). Only this one role.
    path "database/rotate-role/pg-terraform-state" {
      capabilities = ["update"]
    }
    # The breakglass SSH key stays out of CI's reach, as it was while the
    # role carried terraform-state (which denies it).
    path "secret/data/claude-breakglass/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/claude-breakglass/*" {
      capabilities = ["deny"]
    }
    # A devvm user's hand-made credential files and loose secrets
    # (docs/runbooks/devvm-credentials.md): SSH and GPG private keys, the
    # cluster-admin kubeconfig, Git PATs. Only an admin restores them on a
    # rebuilt box; no workload reads them, so the secret/data/* grant above
    # stops short of them (2026-11-11).
    path "secret/data/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/data/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    # MCP server secrets of ~/.claude.json and ~/.codex/config.toml (the
    # session store keeps those files redacted), restored the same way.
    path "secret/data/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    # The devvm's own SSH host keys, installed only on the box that replaces
    # it (devvm-host-identity below).
    path "secret/data/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    # Cloud's OpenTofu state key (cloud repo backlog B09): only the
    # cloud-reconciler policy reads it (cloud_policies.tf), so the
    # secret/data/* grant above stops short of it.
    path "secret/data/cloud/state-key" {
      capabilities = ["deny"]
    }
    path "secret/metadata/cloud/state-key" {
      capabilities = ["deny"]
    }
    # Recovery keys: the Tier-0 SOPS age identity and the infra git-crypt
    # key. Only admins read them (ADR-0046, 2026-12-06); the secret/data/*
    # grant above stops short of them.
    path "secret/data/recovery/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/recovery/*" {
      capabilities = ["deny"]
    }
    # OpenTofu state keys (ADR-0046): Tier-1 states take a data key from the
    # transit key tofu-state (scripts/tofu-transit-key). The Tier-0
    # passphrase at secret/tofu-state comes through the secret/data/* grant.
    path "transit/datakey/plaintext/tofu-state" {
      capabilities = ["update"]
    }
    path "transit/encrypt/tofu-state" {
      capabilities = ["update"]
    }
    path "transit/decrypt/tofu-state" {
      capabilities = ["update"]
    }
    # The SOPS grants on sops-state-* went with SOPS (ADR-0046 Finish,
    # 2026-12-07); the six Tier-0 sops-state-<stack> keys were deleted then.
  EOT
}

# --- CI Vault-admin policy: what applying THIS stack needs ---
#
# Lets the Woodpecker apply loop apply stacks/vault, so Vault chart bumps
# land through the same pipeline as every other stack (ADR-0030 decision 11,
# docs/plans/2026-10-09-software-currency-design.md "Groundwork"). Each block
# maps to resource types in this file; paths were checked against the Vault
# audit log of a full plan on 2026-10-10. Accepted risk (design "Accepted
# risks"): write access to sys/policies/acl lets a compromised CI job grant
# itself anything, so this is admin in effect. The scoping keeps an honest
# mistake inside the paths this stack manages. The apply loop in
# .woodpecker/default.yml and the nightly drift-detection plan include this
# stack since 2026-10-10; adding a new resource type here may need a path
# added below, or the CI apply fails with a 403.
resource "vault_policy" "ci_vault_admin" {
  name   = "ci-vault-admin"
  policy = <<-EOT
    # vault_policy
    path "sys/policies/acl/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # vault_mount (database, transit), vault_kubernetes_secret_backend,
    # vault_auth_backend / vault_jwt_auth_backend (sys/mounts/auth/<path>/tune)
    path "sys/mounts" {
      capabilities = ["read"]
    }
    path "sys/mounts/*" {
      capabilities = ["create", "read", "update", "delete", "sudo"]
    }
    path "sys/auth" {
      capabilities = ["read"]
    }
    path "sys/auth/*" {
      capabilities = ["create", "read", "update", "delete", "sudo"]
    }
    # vault_audit
    path "sys/audit" {
      capabilities = ["read", "sudo"]
    }
    path "sys/audit/*" {
      capabilities = ["create", "read", "update", "delete", "sudo"]
    }
    # vault_jwt_auth_backend(_role), vault_kubernetes_auth_backend_config/role
    path "auth/oidc/config" {
      capabilities = ["create", "read", "update"]
    }
    path "auth/oidc/role/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "auth/kubernetes/config" {
      capabilities = ["create", "read", "update"]
    }
    path "auth/kubernetes/role/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # vault_identity_group(_alias), vault_identity_entity(_alias)
    path "identity/group" {
      capabilities = ["create", "update"]
    }
    path "identity/group/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "identity/group-alias" {
      capabilities = ["create", "update"]
    }
    path "identity/group-alias/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "identity/entity" {
      capabilities = ["create", "update"]
    }
    path "identity/entity/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "identity/entity-alias" {
      capabilities = ["create", "update"]
    }
    path "identity/entity-alias/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "identity/lookup/*" {
      capabilities = ["create", "update"]
    }
    # vault_database_secret_backend_connection / _static_role
    path "database/config/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "database/static-roles/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # vault_kubernetes_secret_backend (config) / _role
    path "kubernetes/config" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "kubernetes/roles/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # vault_token_auth_backend_role.devvm_bootstrap
    path "auth/token/roles/devvm-bootstrap" {
      capabilities = ["create", "read", "update", "delete"]
    }
    # vault_transit_secret_backend_key (sops-state-<namespace>, incl. /config)
    path "transit/keys/sops-state-*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    # ephemeral.vault_kv_secret_v2.vault: OIDC client and DB root passwords this
    # stack configures Vault with.
    path "secret/data/vault" {
      capabilities = ["read"]
    }
    path "secret/metadata/vault" {
      capabilities = ["read"]
    }
    # vault_transit_secret_backend_key.tofu_state, incl. /config. No delete:
    # the key opens every Tier-1 state (ADR-0046).
    path "transit/keys/tofu-state" {
      capabilities = ["create", "read", "update"]
    }
    path "transit/keys/tofu-state/config" {
      capabilities = ["create", "read", "update"]
    }
    # vault_kv_secret_v2.tofu_tier0_passphrase(_recovery): the Tier-0 state
    # passphrase. An exact path outranks the ci policy's globs, so read is
    # listed again for secret/tofu-state. The recovery copy is write-only
    # for CI: secret/recovery/* stays admin-read (ADR-0046).
    path "secret/data/tofu-state" {
      capabilities = ["create", "read", "update"]
    }
    path "secret/metadata/tofu-state" {
      capabilities = ["create", "read", "update"]
    }
    path "secret/data/recovery/tofu-tier0-passphrase" {
      capabilities = ["create", "update"]
    }
    path "secret/metadata/recovery/tofu-tier0-passphrase" {
      capabilities = ["create", "read", "update"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "ci" {
  backend   = vault_auth_backend.kubernetes.path
  role_name = "ci"
  # ci-infra is the account of ViktorBarzin/infra pipelines alone
  # (stacks/woodpecker/repo-accounts.tf). Until 2026-11-15 this trusted
  # `default`, which every repo's pipelines ran as, so any of them got
  # ci-vault-admin.
  bound_service_account_names      = ["ci-infra"]
  bound_service_account_namespaces = ["woodpecker"]
  # No terraform-state policy here (dropped 2026-10-10). It denies
  # secret/data/vault for the shared claude-agent pod, and a deny in any
  # attached policy overrides a grant in another, so CI could not read what
  # this stack needs. The grants CI used from it (DB static creds, including
  # pg-terraform-state for scripts/tg, and KV metadata reads) now live in the
  # ci policy above, together with its claude-breakglass deny.
  token_policies = [vault_policy.ci.name, vault_policy.ci_vault_admin.name]
  token_ttl      = 604800 # 7d
  token_period   = 604800 # periodic: auto-renews indefinitely
}

# --- devvm bootstrap (stacks/devvm, docs/runbooks/devvm-drill.md) ---
#
# A Terraform-built devvm runs playbooks/devvm.yml on itself at first boot
# (scripts/devvm-bootstrap). The playbook's Vault reads need a token there, so
# the applier mints one through this role and hands it over response-wrapped
# through the guest agent (scripts/devvm-drill-handoff). Read-only on exactly
# the paths the playbook reads; orphan so it outlives the applier's own token;
# 4h hard limit, and the bootstrap revokes it when it finishes. A path the
# playbook starts reading must be added here, or a fresh build fails at that
# task with a 403. Exercised by every devvm drill (stacks/devvm local.drills).
resource "vault_policy" "devvm_bootstrap" {
  name   = "devvm-bootstrap"
  policy = <<-EOT
    path "secret/data/claude-sessions" {
      capabilities = ["read"]
    }
    path "secret/data/terminal-lobby" {
      capabilities = ["read"]
    }
    path "secret/data/terminal-lobby/vapid" {
      capabilities = ["read"]
    }
    path "secret/data/devvm-authorized-keys" {
      capabilities = ["read"]
    }
    path "secret/data/rybbit" {
      capabilities = ["read"]
    }
    path "secret/data/glitchtip" {
      capabilities = ["read"]
    }
    path "secret/data/agentmd" {
      capabilities = ["read"]
    }
    # Not a playbook read: scripts/devvm-bootstrap step 4c copies the users'
    # T3 snapshots from the PVE host with this key (read-only rrsync there).
    path "secret/data/devvm-t3-seed" {
      capabilities = ["read"]
    }
  EOT
}

# Only for the box that replaces the live devvm (stacks/devvm
# allow_live_identity): its bootstrap puts the live devvm's SSH host keys back
# in place of the first-boot ones, so ssh clients and the Proxmox host's
# t3-state-pull still trust 10.0.10.10. scripts/devvm-drill-handoff adds this
# policy to the token only with HOST_KEYS=true; drill tokens never carry it.
# Written by an admin from the live box (docs/runbooks/devvm-drill.md,
# "Building the real replacement"); every broad secret/data/* reader denies it.
resource "vault_policy" "devvm_host_identity" {
  name   = "devvm-host-identity"
  policy = <<-EOT
    path "secret/data/workstation/devvm/ssh-host-keys" {
      capabilities = ["read"]
    }
  EOT
}

# The caller names the policies (scripts/devvm-drill-handoff); Vault refuses
# any outside allowed_policies, whatever the caller's own policies are.
resource "vault_token_auth_backend_role" "devvm_bootstrap" {
  role_name               = "devvm-bootstrap"
  allowed_policies        = [vault_policy.devvm_bootstrap.name, vault_policy.devvm_host_identity.name]
  orphan                  = true
  renewable               = false
  token_type              = "service"
  token_explicit_max_ttl  = 14400
  token_no_default_policy = false

  # CI applies this stack with ci-vault-admin, which gains the role path in
  # the same apply.
  depends_on = [vault_policy.ci_vault_admin]
}

# --- ESO Policy & Role ---

resource "vault_policy" "eso_reader" {
  name   = "eso-reader"
  policy = <<-EOT
    # KV secrets
    path "secret/data/*" {
      capabilities = ["read", "list"]
    }
    # Deny access to vault's administrative secrets
    path "secret/data/vault" {
      capabilities = ["deny"]
    }
    # A devvm user's hand-made credential files and loose secrets
    # (docs/runbooks/devvm-credentials.md): SSH and GPG private keys, the
    # cluster-admin kubeconfig, Git PATs. Only an admin restores them on a
    # rebuilt box; no workload reads them, so the secret/data/* grant above
    # stops short of them (2026-11-11).
    path "secret/data/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/data/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    # MCP server secrets of ~/.claude.json and ~/.codex/config.toml (the
    # session store keeps those files redacted), restored the same way.
    path "secret/data/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    # The devvm's own SSH host keys, installed only on the box that replaces
    # it (devvm-host-identity below).
    path "secret/data/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    # Cloud's OpenTofu state key (cloud repo backlog B09): only the
    # cloud-reconciler policy reads it (cloud_policies.tf), so the
    # secret/data/* grant above stops short of it.
    path "secret/data/cloud/state-key" {
      capabilities = ["deny"]
    }
    path "secret/metadata/cloud/state-key" {
      capabilities = ["deny"]
    }
    # Recovery keys: the Tier-0 SOPS age identity and the infra git-crypt
    # key. Only admins read them (ADR-0046, 2026-12-06); the secret/data/*
    # grant above stops short of them.
    path "secret/data/recovery/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/recovery/*" {
      capabilities = ["deny"]
    }
    # The Tier-0 OpenTofu state passphrase (ADR-0046): only admins, CI and
    # the agent apply role read it, so the secret/data/* grant above stops
    # short of it.
    path "secret/data/tofu-state" {
      capabilities = ["deny"]
    }
    path "secret/metadata/tofu-state" {
      capabilities = ["deny"]
    }
    # The Tier-1 state login can read and rewrite every stack's state, so
    # only admins, CI and the agent apply role hold it (ADR-0046,
    # 2026-12-06). No ExternalSecret uses it.
    path "database/static-creds/pg-terraform-state" {
      capabilities = ["deny"]
    }
    path "database/static-creds/*" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "eso" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "eso"
  bound_service_account_names      = ["external-secrets"]
  bound_service_account_namespaces = ["external-secrets"]
  token_policies                   = [vault_policy.eso_reader.name]
  token_ttl                        = 864000 # 10d (staggered from ci/openclaw)
  token_period                     = 864000 # periodic: auto-renews indefinitely
}

# --- Redis ACL sync Policy & Role (B40, stacks/redis/modules/redis/acl.tf) ---
#
# The redis-acl-sync CronJob reads the users' passwords, hashes them and
# keeps the shared Redis's ACL users in step. Read on that one secret only.

resource "vault_policy" "redis_acl_sync" {
  name   = "redis-acl-sync"
  policy = <<-EOT
    path "secret/data/redis/users" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "redis_acl_sync" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "redis-acl-sync"
  bound_service_account_names      = ["redis-acl-sync"]
  bound_service_account_namespaces = ["redis"]
  token_policies                   = [vault_policy.redis_acl_sync.name]
  # One run lasts under a minute and logs in again on the next.
  token_ttl     = 300
  token_max_ttl = 300
}

# --- Woodpecker Secret Sync Policy & Role ---

resource "vault_policy" "woodpecker_sync" {
  name   = "woodpecker-sync"
  policy = <<-EOT
    path "secret/data/ci/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "woodpecker_sync" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "woodpecker-sync"
  bound_service_account_names      = ["woodpecker-sync"]
  bound_service_account_namespaces = ["woodpecker"]
  token_policies                   = [vault_policy.woodpecker_sync.name]
  token_ttl                        = 691200 # 8d (staggered from others)
  token_period                     = 691200 # periodic: auto-renews indefinitely
}

# --- OpenClaw Policy & Role ---

resource "vault_policy" "openclaw_k8s" {
  name   = "openclaw-k8s"
  policy = <<-EOT
    path "kubernetes/creds/openclaw" {
      capabilities = ["read"]
    }
    path "secret/data/*" {
      capabilities = ["read", "list"]
    }
    # A devvm user's hand-made credential files and loose secrets
    # (docs/runbooks/devvm-credentials.md): SSH and GPG private keys, the
    # cluster-admin kubeconfig, Git PATs. Only an admin restores them on a
    # rebuilt box; no workload reads them, so the secret/data/* grant above
    # stops short of them (2026-11-11).
    path "secret/data/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/data/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    # MCP server secrets of ~/.claude.json and ~/.codex/config.toml (the
    # session store keeps those files redacted), restored the same way.
    path "secret/data/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    # The devvm's own SSH host keys, installed only on the box that replaces
    # it (devvm-host-identity below).
    path "secret/data/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    # Cloud's OpenTofu state key (cloud repo backlog B09): only the
    # cloud-reconciler policy reads it (cloud_policies.tf), so the
    # secret/data/* grant above stops short of it.
    path "secret/data/cloud/state-key" {
      capabilities = ["deny"]
    }
    path "secret/metadata/cloud/state-key" {
      capabilities = ["deny"]
    }
    # Recovery keys: the Tier-0 SOPS age identity and the infra git-crypt
    # key. Only admins read them (ADR-0046, 2026-12-06); the secret/data/*
    # grant above stops short of them.
    path "secret/data/recovery/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/recovery/*" {
      capabilities = ["deny"]
    }
    # The Tier-0 OpenTofu state passphrase (ADR-0046): only admins, CI and
    # the agent apply role read it, so the secret/data/* grant above stops
    # short of it.
    path "secret/data/tofu-state" {
      capabilities = ["deny"]
    }
    path "secret/metadata/tofu-state" {
      capabilities = ["deny"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "openclaw" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "openclaw"
  bound_service_account_names      = ["openclaw"]
  bound_service_account_namespaces = ["openclaw"]
  token_policies                   = [vault_policy.openclaw_k8s.name]
  token_ttl                        = 777600 # 9d (staggered from others)
  token_period                     = 777600 # periodic: auto-renews indefinitely
}

# --- Terraform State Policy & Role (Claude Agent) ---

resource "vault_policy" "terraform_state" {
  name = "terraform-state"
  # Broadened 2026-06-04 for the claude-agent-service executor elevation
  # (nextcloud-todos-exec). `scripts/tg apply` of an arbitrary stack needs
  # to read whatever that stack reads at plan/apply time:
  #   - database/static-creds/pg-terraform-state — the Tier-1 PG backend
  #     password (was the only grant before; scripts/tg reads it directly).
  #   - database/static-creds/* + database/creds/* — app DB passwords that
  #     stacks pull via `data "vault_kv_secret_v2"` / DB engine.
  #   - secret/data/* + secret/metadata/* — KV v2 app secrets that the ~14
  #     hybrid stacks still read at plan time (job commands, Helm
  #     templatefile, module inputs).
  # SECURITY: this grants the SHARED claude-agent pod broad Vault READ —
  # effectively every app secret under secret/ and every rotating DB
  # credential. Every agent that runs on this pod inherits it. Vault's own
  # admin/root secrets are under secret/data/vault — now explicitly DENIED
  # below (2026-06-04, Viktor's choice) so they stay out of the pod's reach.
  # No write/delete on secret/ or database/, except secret/generated/*
  # (2026-12-07, ADR-0046), where generated secrets live.
  policy = <<-EOT
    path "database/static-creds/*" {
      capabilities = ["read"]
    }
    path "database/creds/*" {
      capabilities = ["read"]
    }
    path "secret/data/*" {
      capabilities = ["read"]
    }
    path "secret/metadata/*" {
      capabilities = ["read", "list"]
    }
    # Explicit deny on Vault's own admin/root creds (Viktor's choice 2026-06-04).
    # An explicit deny overrides the secret/data/* read grant above, so the
    # shared claude-agent pod cannot read Vault's bootstrap/admin secrets even
    # though it can read every other app secret.
    path "secret/data/vault" {
      capabilities = ["deny"]
    }
    path "secret/metadata/vault" {
      capabilities = ["deny"]
    }
    # Explicit deny on the breakglass SSH key (added with the claude-breakglass
    # stack, 2026-06-12). That key grants root-on-devvm + PVE VM-102 power
    # verbs; it must NOT be readable by the shared claude-agent pod, whose
    # agents (recruiter-triage, nextcloud-todos-exec) ingest untrusted input
    # with Bash. The breakglass pod runs in its own namespace with NO Vault
    # role and gets the key via ESO only. See
    # claude-agent-service/docs/adr/0001-breakglass-security-architecture.md.
    path "secret/data/claude-breakglass/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/claude-breakglass/*" {
      capabilities = ["deny"]
    }
    # A devvm user's hand-made credential files and loose secrets
    # (docs/runbooks/devvm-credentials.md): SSH and GPG private keys, the
    # cluster-admin kubeconfig, Git PATs. Only an admin restores them on a
    # rebuilt box; no workload reads them, so the secret/data/* grant above
    # stops short of them (2026-11-11).
    path "secret/data/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/files/*" {
      capabilities = ["deny"]
    }
    path "secret/data/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/loose/*" {
      capabilities = ["deny"]
    }
    # MCP server secrets of ~/.claude.json and ~/.codex/config.toml (the
    # session store keeps those files redacted), restored the same way.
    path "secret/data/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/+/mcp" {
      capabilities = ["deny"]
    }
    # The devvm's own SSH host keys, installed only on the box that replaces
    # it (devvm-host-identity below).
    path "secret/data/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/workstation/devvm/*" {
      capabilities = ["deny"]
    }
    # Cloud's OpenTofu state key (cloud repo backlog B09): only the
    # cloud-reconciler policy reads it (cloud_policies.tf), so the
    # secret/data/* grant above stops short of it.
    path "secret/data/cloud/state-key" {
      capabilities = ["deny"]
    }
    path "secret/metadata/cloud/state-key" {
      capabilities = ["deny"]
    }
    # Recovery keys: the Tier-0 SOPS age identity and the infra git-crypt
    # key. Only admins read them (ADR-0046, 2026-12-06); the secret/data/*
    # grant above stops short of them.
    path "secret/data/recovery/*" {
      capabilities = ["deny"]
    }
    path "secret/metadata/recovery/*" {
      capabilities = ["deny"]
    }
    # OpenTofu state keys (ADR-0046): Tier-1 states take a data key from the
    # transit key tofu-state (scripts/tofu-transit-key). The Tier-0
    # passphrase at secret/tofu-state comes through the secret/data/* grant.
    path "transit/datakey/plaintext/tofu-state" {
      capabilities = ["update"]
    }
    path "transit/encrypt/tofu-state" {
      capabilities = ["update"]
    }
    path "transit/decrypt/tofu-state" {
      capabilities = ["update"]
    }
    # Generated secrets (modules/vault/generated_secret, ADR-0046): a stack
    # writes ephemeral random values here with data_json_wo, so no state
    # holds them. One module call owns one path below this prefix. This and
    # plotting-book/telemetry below are the only KV writes the policy grants;
    # delete, so removing a call can destroy its secret instead of failing on
    # 403.
    path "secret/data/generated/*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/generated/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    # stacks/plotting-book copies its telemetry write key and DSN here with
    # data_json_wo. plotting-book is a tenant namespace, so its ExternalSecret
    # reads only secret/plotting-book and secret/plotting-book/*.
    path "secret/data/plotting-book/telemetry" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/plotting-book/telemetry" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "terraform_state" {
  backend   = vault_auth_backend.kubernetes.path
  role_name = "terraform-state"
  # The claude-agent-service pod runs as SA `claude-agent` (see
  # stacks/claude-agent-service/main.tf), NOT `default`. The original
  # binding listed only `default`, so the pod's own SA token could not
  # log in to this role — `scripts/tg apply` died fetching the Tier-1 PG
  # backend password. `claude-agent` added 2026-06-04 to close that gap
  # (nextcloud-todos-exec executor elevation). `default` kept for any
  # legacy/manual SA-token logins from the namespace.
  bound_service_account_names      = ["claude-agent", "default"]
  bound_service_account_namespaces = ["claude-agent"]
  token_policies                   = [vault_policy.terraform_state.name]
  token_ttl                        = 518400 # 6d (staggered from others: ci=7d, eso=10d, woodpecker=8d, openclaw=9d)
  token_period                     = 518400 # periodic: auto-renews indefinitely
}

resource "vault_policy" "vpn_portal" {
  name = "vpn-portal"
  # stacks/vpn-portal — the VPN config portal at vpn.viktorbarzin.me reads its
  # own config AND writes the WireGuard peer list (client-side keygen registers
  # only public keys). Least-privilege: create+read+update on its ONE KV path.
  # (Created live via the Vault API on 2026-07-13 while this stack had an
  # in-flight provider-floor edit; this HCL adopts the existing role/policy.)
  policy = <<-EOT
    path "secret/data/vpn-portal" {
      capabilities = ["create", "read", "update"]
    }
    path "secret/metadata/vpn-portal" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "vpn_portal" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vpn-portal"
  bound_service_account_names      = ["vpn-portal"]
  bound_service_account_namespaces = ["vpn-portal"]
  token_policies                   = [vault_policy.vpn_portal.name]
  token_ttl                        = 345600 # 4d (staggered from ci=7d, eso=10d, woodpecker=8d, openclaw=9d, terraform-state=6d, hermes=5d)
  token_period                     = 345600 # periodic: auto-renews indefinitely
}

# =============================================================================
# Database Secrets Engine — Static Password Rotation
# =============================================================================
# Rotates app-level DB passwords automatically. Root/operator passwords excluded.

resource "vault_mount" "database" {
  path       = "database"
  type       = "database"
  depends_on = [helm_release.vault]
}

# MySQL connection — app user rotation only
resource "vault_database_secret_backend_connection" "mysql" {
  backend = vault_mount.database.path
  name    = "mysql"
  allowed_roles = [
    "mysql-speedtest", "mysql-wrongmove", "mysql-codimd",
    "mysql-nextcloud", "mysql-shlink", "mysql-grafana",
    "mysql-technitium", "mysql-phpipam",
    "mysql-verify-probe", "mysql-uptimekuma",
    "mysql-phpipam-read",
  ]

  mysql {
    connection_url      = "{{username}}:{{password}}@tcp(mysql.dbaas.svc.cluster.local:3306)/"
    username            = "root"
    password_wo         = ephemeral.vault_kv_secret_v2.vault.data["dbaas_root_password"]
    password_wo_version = 1
  }
  depends_on = [vault_mount.database]
}

# PostgreSQL connection — CNPG superuser
resource "vault_database_secret_backend_connection" "postgresql" {
  backend = vault_mount.database.path
  name    = "postgresql"
  # A list in vault provider 5.13, so order is part of the plan.
  allowed_roles = distinct(concat([
    "pg-trading",
    "pg-health", "pg-linkwarden",
    "pg-affine", "pg-woodpecker", "pg-claude-memory",
    "pg-terraform-state", "pg-payslip-ingest", "pg-job-hunter",
    "pg-wealthfolio-sync",
    "pg-instagram-poster",
    "pg-recruiter-responder", "pg-tripit",
    "pg-nextcloud-todos",
    "pg-technitium",
    "pg-goldmane-edges",
    "pg-goldmane-edges-read",
    "pg-wealth-grafana",
    "pg-tasks",
    "pg-goodreads-sync",
    "pg-paperless-ngx",
    "pg-tv",
    "pg-verify-probe",
    # Cloud's reconciler (cloud.tf).
    "pg-cloud-provisioner", "pg-cloud-state",
    ], [
    # App databases from app_db_roles.tf. distinct() keeps the first
    # occurrence, so roles already listed above keep their place and a new
    # app's role is appended at the end.
    for k in sort(keys(var.pg_app_roles)) : "pg-${k}"
  ]))

  postgresql {
    connection_url      = "postgresql://{{username}}:{{password}}@postgresql.dbaas.svc.cluster.local:5432/postgres?sslmode=disable"
    username            = "postgres"
    password_wo         = ephemeral.vault_kv_secret_v2.vault.data["dbaas_postgresql_root_password"]
    password_wo_version = 1
  }
  depends_on = [vault_mount.database]
}

# --- Static role rotation slots ---
#
# Every static role rotates on Tuesday between 10:00 and 10:45 UTC, one slot per
# consumer, so an app that reads several roles restarts once. The
# db-rotation-watcher CronJob below runs through that hour and force-syncs each
# role's ExternalSecrets seconds after Vault rotates it
# (docs/runbooks/db-credential-rotation.md).
#
#   10:00 pg-tv, pg-tv-readonly   10:20 mysql-phpipam          10:35 pg-instagram-poster
#   10:02 Grafana and its sources 10:22 mysql-codimd
#         (mysql-grafana,         10:24 mysql-shlink           10:37 pg-nextcloud-todos
#                                 10:26 pg-tripit              10:38 pg-recruiter-responder
#         pg-wealthfolio-sync,    10:28 pg-affine              10:39 pg-tasks (app_db_roles.tf)
#         pg-goldmane-edges,      10:30 pg-claude-memory       10:40 pg-trading
#         pg-wealth-grafana,                                   10:41 pg-alexa-assistant (app_db_roles.tf)
#                                                              10:42 pg-glitchtip (app_db_roles.tf)
#                                                              10:43 pg-learning (app_db_roles.tf)
#                                                              10:44 pg-ntfy (app_db_roles.tf)
#         pg-job-hunter,          10:32 pg-goodreads-sync      10:45 pg-terraform-state, away
#         pg-payslip-ingest,      10:34 pg-health                    from the CI-heavy slots
#         both technitium roles)
#   10:01 pg-bite-to-watch (app_db_roles.tf)
#   10:03 tatkovagradina: pg-tatkovagradina and pg-listmonk-tatkovagradina
#         (app_db_roles.tf)
#   10:04 both verify-probe roles
#   10:05 pg-basket (app_db_roles.tf; the app and its worker)
#   10:06 pg-woodpecker   10:07 pg-langfuse (app_db_roles.tf; web and worker)
#   10:08 pg-paperless-ngx   10:10 pg-linkwarden
#   10:12 mysql-uptimekuma   10:13 pg-prowlarr (app_db_roles.tf; owns prowlarr and prowlarr_log)
#   10:14 mysql-nextcloud   10:15 pg-reels (app_db_roles.tf)   10:16 mysql-speedtest
#   10:17 Cloud: pg-cloud (app_db_roles.tf), pg-cloud-provisioner and
#         pg-cloud-state (cloud.tf)
#   10:18 Wrongmove: mysql-wrongmove, pg-wrongmove and pg-wrongmove-readonly
#         (app_db_roles.tf)
#   10:19 pg-vermont-access (app_db_roles.tf)
#   10:21 Infra: pg-infra-map (app_db_roles.tf), pg-goldmane-edges-read and
#         mysql-phpipam-read
#   10:23 pg-datenight (app_db_roles.tf)
#   10:25 pg-bambuddy (app_db_roles.tf)
#   10:27 pg-wifi (app_db_roles.tf)
#   10:29 pg-wealth (app_db_roles.tf)
#   10:31 pg-homebox (app_db_roles.tf)
#   10:33 pg-ha-fleet (app_db_roles.tf; the fleet manager web app and worker)
#
# rotation_window = 3600 lets Vault retry a failed slot for an hour, and means a
# role switched to a schedule outside its window does not rotate at apply.

locals {
  # MySQL keeps the previous password valid alongside the new one (dual
  # password, MySQL 8.0.14+), so a pod still holding it keeps logging in until
  # it restarts. The next rotation replaces the retained password, so an old
  # one lives at most one week. Applies to users at host '%', which all ten are.
  mysql_dual_password_rotation = [
    "ALTER USER '{{name}}'@'%' IDENTIFIED BY '{{password}}' RETAIN CURRENT PASSWORD",
  ]
}

# --- MySQL Static Roles ---

resource "vault_database_secret_backend_static_role" "mysql_speedtest" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-speedtest"
  username            = "speedtest"
  rotation_schedule   = "16 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_wrongmove" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-wrongmove"
  username            = "wrongmove"
  rotation_schedule   = "18 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_codimd" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-codimd"
  username            = "codimd"
  rotation_schedule   = "22 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_nextcloud" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-nextcloud"
  username            = "nextcloud"
  rotation_schedule   = "14 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_shlink" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-shlink"
  username            = "shlink"
  rotation_schedule   = "24 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_grafana" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-grafana"
  username            = "grafana"
  rotation_schedule   = "2 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_technitium" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-technitium"
  username            = "technitium"
  rotation_schedule   = "2 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

# Uptime Kuma 2.x keeps its monitors in this MySQL database. Before
# 2026-11-09 the password was recorded only in db-config.json on the app's
# block volume; the role makes it declarative so that volume could go.
resource "vault_database_secret_backend_static_role" "mysql_uptimekuma" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-uptimekuma"
  username            = "uptimekuma"
  rotation_schedule   = "12 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

resource "vault_database_secret_backend_static_role" "mysql_phpipam" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-phpipam"
  username            = "phpipam"
  rotation_schedule   = "20 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

# A SELECT-only login on phpipam (stacks/dbaas, mysql_phpipam_read_user), for
# Infra's Network view (stacks/infra-map), which must not hold phpIPAM's own
# password. Same slot as pg-infra-map, so Infra restarts once.
resource "vault_database_secret_backend_static_role" "mysql_phpipam_read" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-phpipam-read"
  username            = "phpipam_read"
  rotation_schedule   = "21 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

# --- PostgreSQL Static Roles ---

resource "vault_database_secret_backend_static_role" "pg_paperless_ngx" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-paperless-ngx"
  username          = "paperless_ngx"
  rotation_schedule = "8 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_trading" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-trading"
  username          = "trading"
  rotation_schedule = "40 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_health" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-health"
  username          = "health"
  rotation_schedule = "34 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_linkwarden" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-linkwarden"
  username          = "linkwarden"
  rotation_schedule = "10 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_affine" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-affine"
  username          = "affine"
  rotation_schedule = "28 10 * * TUE"
  rotation_window   = 3600
}

# woodpecker-server reads its datasource once at boot and exits on a
# store-setup failure, so a rotation costs an outage until the pod restarts with
# the new password (infra#45). It was pinned to Fri 09:00 with its own
# force-sync CronJob in stacks/woodpecker; since 2026-10-30 it shares the
# Tuesday slots and the db-rotation-watcher below.
resource "vault_database_secret_backend_static_role" "pg_woodpecker" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-woodpecker"
  username          = "woodpecker"
  rotation_schedule = "6 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_claude_memory" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-claude-memory"
  username          = "claude_memory"
  rotation_schedule = "30 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_terraform_state" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-terraform-state"
  username          = "terraform_state"
  rotation_schedule = "45 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_payslip_ingest" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-payslip-ingest"
  username          = "payslip_ingest"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_job_hunter" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-job-hunter"
  username          = "job_hunter"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_wealthfolio_sync" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-wealthfolio-sync"
  username          = "wealthfolio_sync"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_instagram_poster" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-instagram-poster"
  username          = "instagram_poster"
  rotation_schedule = "35 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_recruiter_responder" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-recruiter-responder"
  username          = "recruiter_responder"
  rotation_schedule = "38 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_nextcloud_todos" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-nextcloud-todos"
  username          = "nextcloud_todos"
  rotation_schedule = "37 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_tripit" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-tripit"
  username          = "tripit"
  rotation_schedule = "26 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "pg_technitium" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-technitium"
  username          = "technitium"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

# goldmane-edge-aggregator (ADR-0014 / infra #58) — weekly rotation for the
# goldmane_edges CNPG role. Consumed by stacks/goldmane-edge-aggregator via a
# vault-database ExternalSecret -> DATABASE_URL (remoteRef static-creds/pg-goldmane-edges).
resource "vault_database_secret_backend_static_role" "pg_goldmane_edges" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-goldmane-edges"
  username          = "goldmane_edges"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

# A SELECT-only login on goldmane_edges (stacks/dbaas, pg_goldmane_edges_read),
# for Infra (stacks/infra-map), which reads service Flows and must not hold
# the owner's password. Same slot as pg-infra-map, so Infra restarts once.
resource "vault_database_secret_backend_static_role" "pg_goldmane_edges_read" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-goldmane-edges-read"
  username          = "goldmane_edges_read"
  rotation_schedule = "21 10 * * TUE"
  rotation_window   = 3600
}

# Grafana's SELECT-only login on the wealth database (stacks/dbaas,
# pg_wealth_grafana): the views in schema grafana, datasource wealth-app-pg
# (stacks/monitoring wealth_app_datasource.tf). In Grafana's slot, so Grafana
# restarts once for all its sources.
resource "vault_database_secret_backend_static_role" "pg_wealth_grafana" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-wealth-grafana"
  username          = "wealth_grafana"
  rotation_schedule = "2 10 * * TUE"
  rotation_window   = 3600
}

# State for the Goodreads -> Calibre pipeline: one row per shelf item recording
# what happened to it, so a book is attempted once and misses stay explainable.
resource "vault_database_secret_backend_static_role" "pg_goodreads_sync" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-goodreads-sync"
  username          = "goodreads_sync"
  rotation_schedule = "32 10 * * TUE"
  rotation_window   = 3600
}

# The tv site's visitor and viewing record (tv ADR-0014). Was pg-f1-stream
# with username f1_stream until the tv rename (f1-stream plan
# 2026-11-01-tv-rebrand), when the database and role were renamed to tv by
# hand (ALTER ... RENAME keeps the SCRAM password) before this role was
# created, since Vault rotates the role's password as it creates it.
# Consumed by stacks/tv through a vault-database ExternalSecret whose
# Secret is MOUNTED AS A FILE and marked reloader.stakater.com/ignore, and the
# app reads the password from that file on every new connection. So a rotation
# never restarts the pod, which matters because the Deployment carries
# reloader.stakater.com/auto and a restart mid-race drops every viewer.
#
# Pinned to Tuesday for the gap that remains: new connections fail from the
# rotation until the file is refreshed (seconds, via db-rotation-watcher, or
# ESO's 15m poll if the watcher is down), while connections the pool already
# holds keep working. Tuesday is never a race day, so that window cannot land
# in a session.
resource "vault_database_secret_backend_static_role" "pg_tv" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-tv"
  username          = "tv"
  rotation_schedule = "0 10 * * TUE"
  rotation_window   = 3600
}

# verify_probe on pg-cluster and MySQL: the logins the verify Jobs use
# (stacks/verify, docs/runbooks/verify-jobs.md). The users and their scratch
# databases are created in stacks/dbaas; ESO hands the passwords to the
# verify namespace (secret verify-db-creds).
resource "vault_database_secret_backend_static_role" "pg_verify_probe" {
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-verify-probe"
  username          = "verify_probe"
  rotation_schedule = "4 10 * * TUE"
  rotation_window   = 3600
}

resource "vault_database_secret_backend_static_role" "mysql_verify_probe" {
  backend             = vault_mount.database.path
  db_name             = vault_database_secret_backend_connection.mysql.name
  name                = "mysql-verify-probe"
  username            = "verify_probe"
  rotation_schedule   = "4 10 * * TUE"
  rotation_window     = 3600
  rotation_statements = local.mysql_dual_password_rotation
}

# =============================================================================
# Kubernetes Secrets Engine — Dynamic K8s Credentials
# =============================================================================

resource "vault_kubernetes_secret_backend" "k8s" {
  path                 = "kubernetes"
  kubernetes_host      = "https://kubernetes.default.svc"
  disable_local_ca_jwt = false
  depends_on           = [helm_release.vault]
}

# RBAC for Vault to manage K8s tokens/SAs
resource "kubernetes_cluster_role" "vault_k8s_engine" {
  metadata { name = "vault-k8s-engine" }
  rule {
    api_groups = [""]
    resources  = ["serviceaccounts/token"]
    verbs      = ["create"]
  }
  rule {
    api_groups = [""]
    resources  = ["serviceaccounts"]
    verbs      = ["get", "create", "update", "delete"]
  }
  rule {
    api_groups = ["rbac.authorization.k8s.io"]
    resources  = ["rolebindings", "clusterrolebindings"]
    verbs      = ["create", "update", "delete"]
  }
  rule {
    api_groups = ["rbac.authorization.k8s.io"]
    resources  = ["roles", "clusterroles"]
    verbs      = ["bind", "escalate"]
  }
}

resource "kubernetes_cluster_role_binding" "vault_k8s_engine" {
  metadata { name = "vault-k8s-engine" }
  subject {
    kind      = "ServiceAccount"
    name      = "vault"
    namespace = kubernetes_namespace.vault.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.vault_k8s_engine.metadata[0].name
  }
}

# --- K8s Dashboard — short-lived admin tokens ---

resource "vault_kubernetes_secret_backend_role" "dashboard_admin" {
  backend                       = vault_kubernetes_secret_backend.k8s.path
  name                          = "dashboard-admin"
  allowed_kubernetes_namespaces = ["kubernetes-dashboard"]
  token_default_ttl             = 3600
  token_max_ttl                 = 86400
  service_account_name          = "kubernetes-dashboard"
}

# --- CI Deployer — scoped pipeline credentials ---

resource "kubernetes_cluster_role" "ci_deployer" {
  metadata { name = "ci-deployer" }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "patch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
}

resource "vault_kubernetes_secret_backend_role" "ci_deployer" {
  backend                       = vault_kubernetes_secret_backend.k8s.path
  name                          = "ci-deployer"
  allowed_kubernetes_namespaces = ["*"]
  token_default_ttl             = 1800
  token_max_ttl                 = 3600
  kubernetes_role_type          = "ClusterRole"
  kubernetes_role_name          = kubernetes_cluster_role.ci_deployer.metadata[0].name
}

# --- OpenClaw — short-lived tokens for existing SA ---

resource "vault_kubernetes_secret_backend_role" "openclaw" {
  backend                       = vault_kubernetes_secret_backend.k8s.path
  name                          = "openclaw"
  allowed_kubernetes_namespaces = ["*"]
  token_default_ttl             = 3600
  token_max_ttl                 = 86400
  service_account_name          = "openclaw"
}

# --- Local Admin — dynamic kubeconfig tokens ---

resource "vault_kubernetes_secret_backend_role" "local_admin" {
  backend                       = vault_kubernetes_secret_backend.k8s.path
  name                          = "local-admin"
  allowed_kubernetes_namespaces = ["*"]
  token_default_ttl             = 3600
  token_max_ttl                 = 86400
  kubernetes_role_type          = "ClusterRole"
  kubernetes_role_name          = "cluster-admin"
}

# =============================================================================
# Multi-User Namespace Onboarding
# =============================================================================
# All resources below are auto-generated from the k8s_users map in Vault KV.
# Adding a new user requires only a JSON entry in secret/platform → k8s_users.

# Only the k8s_users field of secret/platform, so the state holds no other
# key of the path (ADR-0046). It drives for_each, which an ephemeral read
# cannot. No depends_on on helm_release.vault: with it, any pending change to
# the release (an image bump in its values, say) defers this read to apply
# time, every for_each over local.user_namespaces becomes unknown, and the
# plan fails with "Invalid for_each argument" (pipeline #2284, busybox 1.37 ->
# 1.38). The provider already needs a running Vault to plan this stack, so the
# read can happen at plan time. A from-scratch bootstrap applies
# helm_release.vault first and seeds secret/platform by hand anyway.
module "k8s_users" {
  source = "../../modules/vault/kv_field"
  path   = "platform"
  field  = "k8s_users"
}

locals {
  k8s_users = jsondecode(module.k8s_users.value)

  # Workstation roster is the source of truth for Claude credential isolation.
  # Each user's renewal agent receives a periodic Vault token carrying exactly
  # one of these policies; no user can read another user's OAuth state.
  workstation_users = yamldecode(file("${path.module}/../../scripts/workstation/roster.yaml")).users

  # Flatten user -> namespace pairs for namespace-owners
  namespace_owner_namespaces = flatten([
    for name, user in local.k8s_users : [
      for ns in user.namespaces : {
        user_key  = name
        namespace = ns
        email     = user.email
      }
    ] if user.role == "namespace-owner"
  ])

  # Database logins a namespace-owner may read (database/static-creds/<role>),
  # appended to their namespace-owner policy. Ivan owns the Tatkova Gradina
  # shop, so he reads the shop app's own login, which owns the tatkovagradina
  # database: full read and write, schema included (Viktor, 2026-12-23, after
  # his agent tried `kubectl exec` psql into dbaas four times and tripped
  # K8sExecIntoSensitiveNamespace). The nightly pg_dump is the only backup.
  namespace_owner_db_creds = {
    ivanpetrov = ["pg-tatkovagradina"]
  }

  # Unique namespaces across all namespace-owners
  user_namespaces = toset(flatten([
    for name, user in local.k8s_users : user.namespaces
    if user.role == "namespace-owner"
  ]))
}

resource "vault_policy" "workstation_claude" {
  for_each = local.workstation_users

  name   = "workstation-claude-${each.key}"
  policy = <<-EOT
    path "secret/data/workstation/claude-users/${each.key}" {
      capabilities = ["create", "read", "update"]
    }
    path "secret/metadata/workstation/claude-users/${each.key}" {
      capabilities = ["read"]
    }
    path "auth/token/lookup-self" {
      capabilities = ["read"]
    }
    path "auth/token/renew-self" {
      capabilities = ["update"]
    }
  EOT
}

resource "kubernetes_namespace" "user_namespace" {
  for_each = nonsensitive(local.user_namespaces)

  metadata {
    name = each.value
    labels = {
      tier                               = "4-aux"
      "resource-governance/custom-quota" = "true"
      "managed-by"                       = "vault-user-onboarding"
      "restart-group"                    = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "vault_policy" "namespace_owner" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name   = "namespace-owner-${each.key}"
  policy = <<-EOT
    # Read/write own secrets
    path "secret/data/${each.key}" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/data/${each.key}/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/metadata/${each.key}" {
      capabilities = ["list", "read", "delete"]
    }
    path "secret/metadata/${each.key}/*" {
      capabilities = ["list", "read", "delete"]
    }
    %{for ns in each.value.namespaces}
    # Dynamic K8s credentials for ${ns} namespace
    path "kubernetes/creds/${ns}-deployer" {
      capabilities = ["read"]
    }
    %{endfor}${join("", [for role in lookup(local.namespace_owner_db_creds, each.key, []) : "\n# Database login (local.namespace_owner_db_creds)\npath \"database/static-creds/${role}\" {\n  capabilities = [\"read\"]\n}"])}
  EOT
}

# =============================================================================
# Transit Secrets Engine — SOPS State Encryption
# =============================================================================

resource "vault_mount" "transit" {
  path       = "transit"
  type       = "transit"
  depends_on = [helm_release.vault]
}

# --- OpenTofu state keys (ADR-0046, docs/architecture/secrets.md) ---
#
# Tier-1 states: scripts/tofu-transit-key asks this key for a new data key on
# every write and keeps only the wrapped copy in the state. One shared key,
# never rotated, never exported. Losing it loses every Tier-1 state, so it
# cannot be deleted from Vault or from this stack. Readers: vault-admin, ci,
# terraform-state.
resource "vault_transit_secret_backend_key" "tofu_state" {
  backend          = vault_mount.transit.path
  name             = "tofu-state"
  type             = "aes256-gcm96"
  exportable       = false
  deletion_allowed = false
  # CI applies this stack; its ci-vault-admin grant on this key must exist first.
  depends_on = [vault_policy.ci_vault_admin]
  lifecycle {
    prevent_destroy = true
  }
}

# Tier-0 states (pbkdf2 key provider): a passphrase that opens them while
# Vault is down. Generated once, written to Vault without a copy in state
# (write-only argument, disable_read). Copies: secret/tofu-state (CI and the
# apply role), secret/recovery/tofu-tier0-passphrase (admins), Vaultwarden
# "homelab tofu Tier-0 state passphrase" and the emergency kit. Bumping
# *_wo_version writes a NEW passphrase, which no longer opens the states that
# the old one encrypted: re-encrypt them with the old passphrase as fallback.
ephemeral "random_password" "tofu_tier0_passphrase" {
  length  = 64
  special = false
}

resource "vault_kv_secret_v2" "tofu_tier0_passphrase" {
  mount                = "secret"
  name                 = "tofu-state"
  data_json_wo         = jsonencode({ tier0_passphrase = ephemeral.random_password.tofu_tier0_passphrase.result })
  data_json_wo_version = 1
  disable_read         = true
  depends_on           = [vault_policy.ci_vault_admin]
  lifecycle {
    prevent_destroy = true
  }
}

resource "vault_kv_secret_v2" "tofu_tier0_passphrase_recovery" {
  mount                = "secret"
  name                 = "recovery/tofu-tier0-passphrase"
  data_json_wo         = jsonencode({ tier0_passphrase = ephemeral.random_password.tofu_tier0_passphrase.result })
  data_json_wo_version = 1
  disable_read         = true
  depends_on           = [vault_policy.ci_vault_admin]
  lifecycle {
    prevent_destroy = true
  }
}

# --- SOPS State Encryption — Per-Stack Transit Keys ---
# Namespace-owners get Transit keys for their stacks only.
# Admin gets a wildcard policy via vault-admin.

resource "vault_transit_secret_backend_key" "sops_user_stack" {
  for_each = nonsensitive(local.user_namespaces)

  backend    = vault_mount.transit.path
  name       = "sops-state-${each.value}"
  depends_on = [vault_mount.transit]
}

resource "vault_policy" "sops_user" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name = "sops-user-${each.key}"
  policy = join("\n", [
    for ns in each.value.namespaces : <<-EOT
    path "transit/encrypt/sops-state-${ns}" { capabilities = ["update"] }
    path "transit/decrypt/sops-state-${ns}" { capabilities = ["update"] }
    path "transit/keys/sops-state-${ns}"    { capabilities = ["read"] }
    EOT
  ])
}

resource "vault_identity_group" "sops_user" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name     = "sops-${each.key}"
  type     = "external"
  policies = [vault_policy.sops_user[each.key].name]
}

resource "vault_identity_group_alias" "sops_user" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name           = "sops-${each.key}"
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_group.sops_user[each.key].id
}

resource "vault_identity_entity" "namespace_owner" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name     = each.key
  policies = [vault_policy.namespace_owner[each.key].name, vault_policy.sops_user[each.key].name]
}

resource "vault_identity_entity_alias" "namespace_owner" {
  for_each = nonsensitive({
    for name, user in local.k8s_users : name => user
    if user.role == "namespace-owner"
  })

  name           = each.value.email
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_entity.namespace_owner[each.key].id
}

resource "kubernetes_role" "user_deployer" {
  for_each = nonsensitive(local.user_namespaces)

  metadata {
    name      = "${each.value}-deployer"
    namespace = each.value
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "patch", "update"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }

  depends_on = [kubernetes_namespace.user_namespace]
}

resource "vault_kubernetes_secret_backend_role" "user_deployer" {
  for_each = nonsensitive(local.user_namespaces)

  backend                       = vault_kubernetes_secret_backend.k8s.path
  name                          = "${each.value}-deployer"
  allowed_kubernetes_namespaces = [each.value]
  token_default_ttl             = 1800
  token_max_ttl                 = 3600
  kubernetes_role_type          = "Role"
  kubernetes_role_name          = kubernetes_role.user_deployer[each.key].metadata[0].name
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z

# =============================================================================
# Per-user personal secret — emo (deliberate power-user exception)
# =============================================================================
# emo is tier `power-user`, which by default carries NO Vault secret access
# (only the workstation-claude-emo OAuth-state policy). The block below is a
# NARROW, explicit exception (approved by Viktor 2026-06-27; widened to
# read/write on 2026-06-28): it lets emo fully manage his own personal secret
# tree `secret/emo` (laptop creds + ssh key) through his OIDC identity — FULL
# ACCESS (create/read/update/delete/list), so he can edit his own secrets. It
# does NOT widen the power-user tier in general; it names emo specifically. To
# extend this to other power-users, generalise via the roster rather than
# copy-pasting.
#
# Mechanism mirrors the namespace-owner personal-secret pattern (read/write
# variant — same capabilities a namespace-owner has over their own tree). emo
# had already logged in via OIDC, so Vault auto-created his
# entity + alias; those were ADOPTED into Terraform via one-shot `import`
# blocks (since removed) on 2026-06-27, rather than colliding on the
# (oidc-mount, email) alias-uniqueness constraint. Entity canonical id
# 222f097e-…, alias id fa7162d1-… .

resource "vault_policy" "personal_emo" {
  name   = "personal-emo"
  policy = <<-EOT
    # Full read/write access to emo's own personal secret tree
    path "secret/data/emo" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/data/emo/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/metadata/emo" {
      capabilities = ["list", "read", "delete"]
    }
    path "secret/metadata/emo/*" {
      capabilities = ["list", "read", "delete"]
    }
  EOT
}

# emo project/service secrets — tuya-bridge (Viktor-approved 2026-07-07), shared maps key (2026-10-08), tv release credential (2026-10-30)
# ----------------------------------------------------------------------------------
# emo authors + maintains the tuya-bridge "Саксии" (planters) HA-Sofia feature
# (shipped in infra master bf604dbf, the emo/saksii-live-poller PR). To manage its
# runtime secret without relaying one-line `vault kv patch` commands through Viktor,
# emo gets full read/write on the SINGLE service secret `secret/tuya-bridge` — and
# only that. Viktor explicitly chose least-privilege (just tuya-bridge) on 2026-07-07
# after the Polivane session hit `vault token capabilities secret/data/tuya-bridge ->
# deny`. KV v2 can't scope to one field, so this necessarily lets emo read that
# secret's existing Tuya API keys — accepted, since emo develops the bridge.
#
# This is a NAMED, growable "projects" policy: to grant emo another service secret
# later, add a path here — no token re-mint needed, since emo's periodic devvm token
# carries the policy NAME (policy content is evaluated live). Attached to emo's OIDC
# entity (below, for `vault login` parity) AND minted into emo's periodic devvm token
# (vtr_resolve_config in scripts/vault-token-renew.sh).
resource "vault_policy" "projects_emo" {
  name   = "projects-emo"
  policy = <<-EOT
    # Full read/write on the tuya-bridge service secret emo maintains
    path "secret/data/tuya-bridge" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "secret/metadata/tuya-bridge" {
      capabilities = ["list", "read"]
    }
    # Read the shared Geoapify key for `homelab map` (ADR-0028, 2026-10-08)
    path "secret/data/workstation/shared/maps" {
      capabilities = ["read"]
    }
    # Read the changedetection API key for `homelab deals` (2026-11-17): emo
    # is in the Authentik group "Deal Watchers", but his devvm periodic token
    # carries no group, so the deal-watchers policy below does not reach it.
    path "secret/data/workstation/shared/deal-watches" {
      capabilities = ["read"]
    }
    # Read the tv release credential for `homelab deploy tv` (infra#153,
    # 2026-10-30; secret/ci/f1-stream-release until the tv rename on
    # 2026-11-01): a ghcr push token and a Woodpecker token, so
    # emo can put his landed tv changes live while GitHub Actions
    # cannot build them (infra#152). Viktor chose a shared release command
    # over per-user credentials; both tokens are copies of Viktor's own, so
    # they act as his on ghcr and Woodpecker.
    path "secret/data/ci/tv-release" {
      capabilities = ["read"]
    }
    # Read the app onboarding credential for scripts/offinfra-onboard
    # (2026-11-11): copies of Viktor's GitHub PAT, the Woodpecker API token
    # and the CI Slack webhook, so emo's agent can create the GitHub mirror
    # and wire CI for a new app he owns. Viktor chose to hand emo the tokens
    # over running the step for him; the GitHub PAT acts as Viktor on every
    # repo of his GitHub account. Seeded by hand outside secret/ci/, which
    # woodpecker-sync copies into Woodpecker. Re-seed it when either source
    # rotates (docs/agents/new-app.md, "An app owned by a non-admin").
    path "secret/data/workstation/shared/app-onboarding" {
      capabilities = ["read"]
    }
    # Read the vermont_access database password (infra#176, 2026-11-11), so
    # emo's agent can answer "who came in when" from the two-year archive of
    # the Vermont complex access events. Viktor decided the role is readable
    # only through emo's Vault access; cluster admins keep theirs.
    path "database/static-creds/pg-vermont-access" {
      capabilities = ["read"]
    }
    # Read the tv_readonly database password (2026-12-10, Viktor), so emo's
    # agent reads live tv data through postgresql-lb instead of exec-ing psql
    # into the primary. SELECT only, but on every tv table, including other
    # members' emails, IPs and viewing history; Viktor accepted that.
    path "database/static-creds/pg-tv-readonly" {
      capabilities = ["read"]
    }
    # Read the Bambuddy agent API key (2026-11-22, Viktor), so emo's agent can
    # publish designed parts into Bambuddy with `homelab print`. The key
    # belongs to Bambuddy's local `agent` user: library and projects only, no
    # printer control.
    path "secret/data/bambuddy-agent" {
      capabilities = ["read"]
    }
    # Everything the fleet manager worker has (ha_fleet.tf), so emo
    # administers the ha-fleet boxes with Viktor and every `homelab fleet`
    # verb runs from his shell (infra#293, 2026-12-12, Viktor). It includes
    # the Tier-1 state login and the tofu-state transit key, which open every
    # Tier-1 state, and secret/ha-fleet/_cf_seed, Viktor's Cloudflare token;
    # Viktor accepted both. Taken by reference so the two never differ.
    ${vault_policy.ha_fleet_ops.policy}
  EOT
}

resource "vault_identity_entity" "emo" {
  name     = "emo"
  policies = [vault_policy.personal_emo.name, vault_policy.projects_emo.name]
}

resource "vault_identity_entity_alias" "emo" {
  name           = "emil.barzin@gmail.com"
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_entity.emo.id
}
