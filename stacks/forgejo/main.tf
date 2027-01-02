variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }

locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "forgejo" {
  metadata {
    name = "forgejo"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.edge
      # Opt out of the auto-generated tier-3-edge ResourceQuota (caps
      # requests.memory at 4Gi). Forgejo's own pod requests 4Gi (the
      # git + OCI-registry backbone, Guaranteed QoS), which pegged that
      # tier quota at 100% and fired KubeQuotaAlmostFull. The
      # forgejo-specific quota below gives headroom. Same pattern as dbaas.
      "resource-governance/custom-quota" = "true"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Custom ResourceQuota — replaces the tier-3-edge auto quota (opted out via the
# resource-governance/custom-quota label above). requests.memory is 8Gi; the
# Forgejo pod requests 1.5Gi (right-sized 2026-07-06 from 4Gi — 7-day peak was
# ~0.97Gi) so it sits at ~19%, with ample room for a transient migration/sidecar
# pod. To raise Forgejo's memory request later, bump this quota if needed too.
resource "kubernetes_resource_quota" "forgejo" {
  metadata {
    name      = "forgejo-quota"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "4"
      "requests.memory" = "8Gi"
      "limits.memory"   = "32Gi"
      pods              = "30"
    }
  }
}

resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "forgejo-data-encrypted"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "50%"
      "resize.topolvm.io/storage_limit" = "50Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "30Gi"
      }
    }
  }
  lifecycle {
    # pvc-autoresizer expands this PVC up to storage_limit; ignore drift on
    # requests.storage. To bump the floor manually: temporarily remove this
    # block, apply the new size, re-add the block, apply again.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "forgejo" {
  metadata {
    name      = "forgejo"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
    labels = {
      app  = "forgejo"
      tier = local.tiers.edge
    }
    annotations = {
      # The image tag is Terraform-owned and Renovate bumps it. Forgejo DB
      # migrations are one-way: take a forgejo dump and a pg_dump first.
      # Roll the pod when the signup secrets (forgejo-email password from Vault,
      # forgejo-turnstile secret) change — env vars are read at boot, not
      # hot-reloaded. Stakater Reloader watches all referenced secrets/CMs.
      "reloader.stakater.com/auto" = "true"
    }
  }
  # The forgejo-email Secret is materialised by the External Secrets operator
  # from the forgejo-email ExternalSecret (email-secret.tf); ensure the CR
  # exists before this deployment references it on a from-scratch apply.
  depends_on = [kubernetes_manifest.forgejo_email_secret, kubernetes_manifest.forgejo_pg_db]
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "forgejo"
      }
    }
    template {
      metadata {
        labels = {
          app = "forgejo"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # fsGroup chowns the mounted PVC to GID 1000 (the forgejo user) on
        # mount. Without this, /data is owned by root and the
        # `[packages].CHUNKED_UPLOAD_PATH` default at /data/tmp is not
        # writable, crashlooping the pod when packages is enabled. Pre-23-day
        # Forgejo ran without packages on so this never surfaced.
        #
        # fs_group_change_policy = OnRootMismatch: without it the kubelet
        # re-chowns every file on the volume at each mount. That is ~23,000
        # files, and on 2026-11-02 after the k8s upgrade drain it took about
        # an hour on the contended HDD, keeping Forgejo down the whole time.
        # With OnRootMismatch the kubelet only walks the tree when the volume
        # root's group/permissions are wrong, which they are not after the
        # first mount.
        security_context {
          fs_group               = 1000
          fs_group_change_policy = "OnRootMismatch"
        }
        container {
          name = "forgejo"
          # Pinned to 11.0.14 (latest 11.x as of 2026-05-12) — was on
          # floating `:11`. On 2026-05-24T15:35:37Z Keel force-policy
          # rewrote the tag from `11.0.14 → 1.18` (Gitea-era Forgejo
          # v1.18), exact replay of the 2026-05-16 force-policy
          # tag-rewriting incident (memory id=1933). The pod crashlooped
          # because the DB had already been migrated to schema 305 by
          # 11.0.14 and v1.18 only knows up to migration 231.
          # 17.0.0 since 2026-10-15 (16.0.6 -> 17.0.0, one major hop; a
          # forgejo dump, an LVM snapshot and a mysqldump were taken first,
          # under /mnt/backup/manual-upgrade-20261015/forgejo on the PVE host).
          image = "codeberg.org/forgejo/forgejo:17.0.3"
          env {
            name  = "USER_UID"
            value = 1000
          }
          env {
            name  = "USER_GID"
            value = 1000
          }
          # Forgejo 17 renamed the default cookies to brand-neutral names
          # ("session", "persistent"), which logs every user out once. Keeping
          # the pre-17 names keeps existing browser sessions and remember-me
          # cookies valid across the upgrade.
          env {
            name  = "FORGEJO__session__COOKIE_NAME"
            value = "i_like_gitea"
          }
          env {
            name  = "FORGEJO__security__COOKIE_REMEMBER_NAME"
            value = "gitea_incredible"
          }
          # Root URL for OAuth2 redirect callbacks
          env {
            name  = "FORGEJO__server__ROOT_URL"
            value = "https://forgejo.viktorbarzin.me"
          }
          # Built-in SSH server, added 2026-09-06 so git stops travelling over
          # HTTPS. That matters because forgejo.viktorbarzin.me is moving behind
          # Cloudflare for crawler protection, and Cloudflare caps request
          # bodies at 100 MB on our plan while a full push of infra.git is
          # 183 MB. SSH does not pass through Cloudflare at all, so neither the
          # body cap nor the 100 s first-byte timeout applies to git.
          #
          # The container runs as uid 1000 and cannot bind a privileged port, so
          # it listens on 2222 and the LoadBalancer Service maps 22 onto it.
          # SSH_PORT is what Forgejo prints in clone URLs, hence 22.
          #
          # SSH_DOMAIN is deliberately NOT forgejo.viktorbarzin.me: once that
          # name is proxied it resolves to Cloudflare addresses, which carry no
          # SSH. git.viktorbarzin.me is an A record straight to the WAN IP.
          #
          # Authentication is public-key only. Forgejo's built-in server
          # registers a PublicKeyHandler and no password or
          # keyboard-interactive handler (modules/ssh/ssh.go), so there is no
          # credential to brute force. CrowdSec's nftables bouncer covers the
          # address reputation side on non-HTTP traffic.
          # DISABLE_SSH was baked into app.ini on the PVC at install time and
          # silently overrides START_SSH_SERVER, so the built-in server stayed
          # down and nothing listened on 2222. It appears in no Terraform file;
          # the only way to find it was reading /data/gitea/conf/app.ini inside
          # the running pod (2026-09-06). Declared here so it is never a
          # surprise again.
          env {
            name  = "FORGEJO__server__DISABLE_SSH"
            value = "false"
          }
          env {
            name  = "FORGEJO__server__START_SSH_SERVER"
            value = "true"
          }
          env {
            name  = "FORGEJO__server__SSH_DOMAIN"
            value = "git.viktorbarzin.me"
          }
          env {
            name  = "FORGEJO__server__SSH_PORT"
            value = "22"
          }
          env {
            name  = "FORGEJO__server__SSH_LISTEN_PORT"
            value = "2222"
          }
          # Open self-service registration. Native local sign-up is allowed
          # (ALLOW_ONLY_EXTERNAL_REGISTRATION=false) alongside the existing
          # Authentik OAuth2 login. Bot abuse is gated by Cloudflare Turnstile
          # (ENABLE_CAPTCHA below) + mandatory email confirmation
          # (REGISTER_EMAIL_CONFIRM below). To re-close signups: set
          # DISABLE_REGISTRATION=true, or flip ALLOW_ONLY_EXTERNAL_REGISTRATION
          # back to "true" for OAuth-only. Runbook:
          # docs/runbooks/forgejo-open-signups.md
          env {
            name  = "FORGEJO__service__DISABLE_REGISTRATION"
            value = "false"
          }
          env {
            name  = "FORGEJO__service__ALLOW_ONLY_EXTERNAL_REGISTRATION"
            value = "false"
          }
          env {
            name  = "FORGEJO__openid__ENABLE_OPENID_SIGNIN"
            value = "false"
          }
          # Allow webhook delivery to internal k8s services AND to the public
          # ingress hostnames Forgejo's own webhooks point to (ci.viktorbarzin.me
          # for Woodpecker pipelines).
          env {
            name  = "FORGEJO__webhook__ALLOWED_HOST_LIST"
            value = "*.svc.cluster.local,ci.viktorbarzin.me,*.viktorbarzin.me"
          }
          # Default DELIVER_TIMEOUT is 5s — too tight for the Cloudflare-tunnel
          # round-trip on first request after pod restart (cold TLS handshake
          # can hit 6-8s). 30s comfortably covers retries.
          env {
            name  = "FORGEJO__webhook__DELIVER_TIMEOUT"
            value = "30"
          }
          # OCI registry (container packages). Default-on in Forgejo v11 but
          # explicit so it can't be silently disabled by an upstream config
          # change. CHUNKED_UPLOAD_PATH defaults to `data/tmp/package-upload`
          # under Forgejo's AppDataPath (resolves to a writable subdir of
          # /data/gitea/) — overriding to /data/tmp directly hits a perms
          # issue because /data is the volume mount root and is not chowned
          # to the forgejo user.
          env {
            name  = "FORGEJO__packages__ENABLED"
            value = "true"
          }
          # Disable source archive ZIP/TAR generation. Bots crawling
          # /<owner>/<repo>/archive/<sha>.zip on dot_files (and similar
          # vim-plugin trees) caused 9.9s 500s and chewed ~440m sustained
          # CPU. Git clone / OCI registry / API are unaffected — only
          # /archive/* URLs return 404 now. Toggle back to "false" if a
          # legitimate consumer needs source ZIPs.
          env {
            name  = "FORGEJO__repository__DISABLE_DOWNLOAD_SOURCE_ARCHIVES"
            value = "true"
          }
          # --- Mirror / git-op resilience (2026-06-19 incident). The tripit
          # push-mirror to GitHub silently stopped: `git cat-file --batch-all-objects`
          # over the NFS-backed repo blew the default git-op deadline (~360s) once
          # loose objects piled up (~4500). Forgejo's git_gc_repos cron only runs
          # `gc --auto`, whose 6700-loose threshold hadn't fired, so the repo stayed
          # unpacked and enumeration kept slowing until the mirror aborted with
          # "context deadline exceeded". Two-part durable fix:
          #   1) raise git-op timeouts so a slow enumeration never aborts a
          #      mirror/gc ([git.timeout], seconds);
          #   2) lower gc.auto so post-push autogc + the cron keep repos PACKED —
          #      the real fix ([git.config] gc.auto).
          # Dotted section/key names use the _0X2E_ env-to-ini escape.
          # (Re-applied 2026-06-19: the original commit's CI apply skipped this
          # stack via the changed-stack-diff race, so this touch re-triggers it.)
          env {
            name  = "FORGEJO__git_0X2E_timeout__DEFAULT"
            value = "3600"
          }
          env {
            name  = "FORGEJO__git_0X2E_timeout__MIRROR"
            value = "3600"
          }
          env {
            name  = "FORGEJO__git_0X2E_timeout__GC"
            value = "1800"
          }
          # 100 since 2026-12-28 (was 1000): 119 repos held 14.8k loose
          # objects, about 125 each, below the old threshold, so they were
          # never packed. They were a third of the 41k files the nightly
          # daily-backup walks on this volume. A post-push gc --auto at 100
          # packs them into one small new pack (git repack -d -l) and leaves
          # the big pack alone until gc.autoPackLimit (50 packs) is reached.
          env {
            name  = "FORGEJO__git_0X2E_config__gc_0X2E_auto"
            value = "100"
          }
          # repo_health_check runs `git fsck` over every repository (~5.3 GB,
          # vs a 2Gi limit). On its default @midnight schedule it met the
          # nightly-chain dumps on the R730 HDDs every night: usage jumped
          # from ~0.82 to 1.0 of the limit at 00:00 (all page cache, anon
          # ~150 MiB) and IO stall sat at 0.25-0.40 from 00:01 to 00:15 on
          # 12-29 .. 01-02 (0.5-0.8 for an hour on 12-28), which fired
          # ContainerMemoryThrashing for forgejo/forgejo each night. sdc
          # averages 54% busy at 00 UTC and 6-13% at 05-07 UTC (7 days to
          # 2027-01-02), so the check now runs weekly, Sunday 06:00 UTC.
          env {
            name  = "FORGEJO__cron_0X2E_repo_health_check__SCHEDULE"
            value = "0 6 * * 0"
          }
          # --- MySQL connection-pool cap (2026-09-01 incident, infra#83).
          # Forgejo shared `mysql.dbaas` (max_connections=80) with 7 other apps
          # at the time. On Postgres its role has CONNECTION LIMIT 30.
          # Forgejo's app.ini set NO MAX_OPEN_CONNS, and forgejo's default is 0
          # (unlimited). A distributed AI-crawler storm on /commit/<sha> +
          # /src/commit/<sha> links opened enough connections to exhaust all 80,
          # so EVERY DB-touching route 500'd cluster-wide with
          # `Error 1040 (08004): Too many connections` at context.RepoAssignment
          # (repo.go:487) — not a commit-render bug, a shared-pool exhaustion
          # that also broke the other seven apps. The same storm OOMKilled the
          # pod at 07:02Z, and while it was down Woodpecker lost a real
          # terraform apply (could not read the pipeline definition).
          # Capping forgejo at 25 open connections means forgejo can never
          # monopolise the pool: under a future storm its requests QUEUE for a
          # free connection (Go database/sql blocks up to the request context
          # deadline) instead of erroring 1040, and >=55 connections stay
          # reserved for the other apps. Raise together if forgejo's steady-state
          # concurrency grows, but keep the sum of all mysql.dbaas apps' caps
          # comfortably under 80.
          # --- Database connection (database.tf, local.forgejo_db). ---
          env {
            name  = "FORGEJO__database__DB_TYPE"
            value = local.forgejo_db.type
          }
          env {
            name  = "FORGEJO__database__HOST"
            value = local.forgejo_db.host
          }
          env {
            name  = "FORGEJO__database__NAME"
            value = "forgejo"
          }
          env {
            name  = "FORGEJO__database__USER"
            value = "forgejo"
          }
          env {
            name  = "FORGEJO__database__SSL_MODE"
            value = "disable"
          }
          env {
            name = "FORGEJO__database__PASSWD"
            value_from {
              secret_key_ref {
                name = local.forgejo_db.secret
                key  = "PASSWD"
              }
            }
          }
          env {
            name  = "FORGEJO__database__MAX_OPEN_CONNS"
            value = "25"
          }
          # Idle connections: keep 2 and close any idle for 60 s, so a quiet
          # Forgejo gives the shared Postgres its connections back (each costs
          # the primary a few MiB). A burst still opens up to MAX_OPEN_CONNS.
          env {
            name  = "FORGEJO__database__MAX_IDLE_CONNS"
            value = "2"
          }
          env {
            name  = "FORGEJO__database__CONN_MAX_IDLETIME"
            value = "60s"
          }
          env {
            name  = "FORGEJO__database__CONN_MAX_LIFETIME"
            value = "3600s"
          }
          # --- Open-signup bot prevention + mailer (appended so the diff vs the
          # pre-signup deployment stays purely additive). ---
          # Cloudflare Turnstile captcha on the registration form (widget
          # managed in turnstile.tf). Sitekey is public (rendered in the page);
          # the secret is injected from the forgejo-turnstile Secret. Guards
          # registration only — not every login (REQUIRE_CAPTCHA_FOR_LOGIN left
          # at the default false).
          env {
            name  = "FORGEJO__service__ENABLE_CAPTCHA"
            value = "true"
          }
          env {
            name  = "FORGEJO__service__CAPTCHA_TYPE"
            value = "cfturnstile"
          }
          env {
            name  = "FORGEJO__service__CF_TURNSTILE_SITEKEY"
            value = cloudflare_turnstile_widget.forgejo_signup.id
          }
          env {
            name = "FORGEJO__service__CF_TURNSTILE_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.forgejo_turnstile.metadata[0].name
                key  = "cf-turnstile-secret"
              }
            }
          }
          # Mandatory email confirmation: new accounts stay inactive until the
          # user clicks an emailed activation link (kills throwaway-email bots).
          env {
            name  = "FORGEJO__service__REGISTER_EMAIL_CONFIRM"
            value = "true"
          }
          # New accounts get email only when @-mentioned. Bot accounts are
          # made by hand and used to start on "enabled", so every issue and PR
          # they took part in mailed their @viktorbarzin.me address, which the
          # catch-all delivers to spam@ (about 96 a month in 2026-12). The API
          # cannot change this per user; people can turn it on in Settings.
          env {
            name  = "FORGEJO__service__DEFAULT_EMAIL_NOTIFICATIONS"
            value = "onmention"
          }
          # Mailer: reuse the noreply@viktorbarzin.me mailserver SASL account
          # (same as Authentik). MUST use the public host mail.viktorbarzin.me,
          # NOT mailserver.mailserver.svc — the mailserver serves the
          # *.viktorbarzin.me wildcard cert which does not cover the svc DNS
          # name, so STARTTLS verification would fail. mail.viktorbarzin.me
          # resolves in-cluster (10.0.20.1) and matches the cert. Password from
          # the forgejo-email ESO Secret (Vault secret/authentik ->
          # smtp_password; see email-secret.tf).
          env {
            name  = "FORGEJO__mailer__ENABLED"
            value = "true"
          }
          env {
            name  = "FORGEJO__mailer__PROTOCOL"
            value = "smtp+starttls"
          }
          env {
            name  = "FORGEJO__mailer__SMTP_ADDR"
            value = "mail.viktorbarzin.me"
          }
          env {
            name  = "FORGEJO__mailer__SMTP_PORT"
            value = "587"
          }
          env {
            name  = "FORGEJO__mailer__FROM"
            value = "Forgejo <noreply@viktorbarzin.me>"
          }
          env {
            name  = "FORGEJO__mailer__USER"
            value = "noreply@viktorbarzin.me"
          }
          env {
            name = "FORGEJO__mailer__PASSWD"
            value_from {
              secret_key_ref {
                name = "forgejo-email"
                key  = "PASSWD"
              }
            }
          }
          # Zero-click sign-up for GitHub (OAuth2): auto-create the local
          # account on first login (GitHub's username claim is valid). This is a
          # GLOBAL [oauth2_client] setting, so it covers the Authentik source too.
          # That source was off 2026-06-19..2026-12-16 because Authentik sent the
          # email as the username; stacks/authentik/forgejo-oidc.tf now sends its
          # local part. docs/runbooks/forgejo-open-signups.md
          env {
            name  = "FORGEJO__oauth2_client__ENABLE_AUTO_REGISTRATION"
            value = "true"
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          # Bumped 1Gi -> 3Gi 2026-06-09, then 3Gi -> 4Gi 2026-06-13.
          # OOMKilled again (exit 137) at the 3Gi cap on 2026-06-13 (2
          # restarts; briefly took the git remote + OCI registry down and
          # spiked ingress TTFB/4xx). Steady-state ~2.2Gi but it spiked past
          # the 3Gi cap. 4Gi is the CEILING here: the forgejo namespace
          # tier-quota caps requests.memory at 4Gi and Guaranteed QoS means
          # request == limit, so a pod can request at most 4Gi. A first
          # attempt at 6Gi was REJECTED (FailedCreate: exceeded quota) and
          # left forgejo with 0 pods until reverted -- do NOT raise memory
          # past 4Gi without ALSO raising the tier-quota. The 6/9 OOM driver
          # (tripit buildkit registry pushes) is gone now that the Forgejo
          # registry was frozen + emptied 2026-06-13 (ADR-0002, ghcr), so the
          # remaining spike is git ops / integrity-probe catalog walk / a
          # possible leak; 4Gi should suffice. If it still OOMs, raise the
          # tier-quota and this limit together.
          # requests=limits (Guaranteed QoS) per the repo memory convention.
          resources {
            requests = {
              cpu = "15m"
              # 7-day peak ~0.97Gi; was 4Gi (heavily over-reserved). Right-sized
              # 2026-07-06 to relieve ClusterCannotTolerateNonGpuNodeLoss.
              # 1.5Gi -> 1088Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 914Mi,
              # p95 861Mi. Limit stays 2Gi.
              memory = "1088Mi"
            }
            limits = {
              memory = "2Gi"
            }
          }
          port {
            name           = "http"
            container_port = 3000
            protocol       = "TCP"
          }
          port {
            name           = "ssh"
            container_port = 2222
            protocol       = "TCP"
          }
          # Readiness: GET /api/healthz is the Forgejo health endpoint (checks the database and cache), no login.
          readiness_probe {
            http_get {
              path = "/api/healthz"
              port = 3000
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "forgejo" {
  metadata {
    name      = "forgejo"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
    labels = {
      "app" = "forgejo"
    }
  }

  spec {
    selector = {
      app = "forgejo"
    }
    port {
      port        = 80
      target_port = 3000
    }
  }
}
# SSH endpoint for git, added 2026-09-06. Shares the 10.0.20.200 MetalLB
# address with the other non-HTTP services (xray-reality, dolt, postgresql-lb,
# shadowsocks and friends) via the allow-shared-ip annotation.
#
# Reachability mirrors the vlmcs pattern in stacks/kms:
#   external: git.viktorbarzin.me -> 176.12.22.76 -> pfSense WAN NAT :22 -> 10.0.20.200:22
#   internal: git.viktorbarzin.me -> 10.0.20.200 direct (Technitium split-horizon)
# The pfSense forward is a manual out-of-band step; it is not managed here.
resource "kubernetes_service" "forgejo_ssh" {
  metadata {
    name      = "forgejo-ssh"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
    labels = {
      "app" = "forgejo"
    }
    annotations = {
      "metallb.universe.tf/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip"          = "shared"
    }
  }
  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type = "LoadBalancer"
    selector = {
      app = "forgejo"
    }
    port {
      name        = "ssh"
      port        = 22
      target_port = 2222
      protocol    = "TCP"
    }
  }
}

# A-only, non-proxied. Cloudflare's proxy carries HTTP(S) only, and this name
# exists precisely so git bypasses it. No AAAA: the IPv6 tunnel does not
# forward 22, and an AAAA would send v6-preferring clients somewhere that
# cannot answer. Same shape as cloudflare_dns_record.vlmcs in stacks/kms.
resource "cloudflare_dns_record" "git" {
  name    = "git"
  content = "176.12.22.76" # public_ip (mirrors config.tfvars / ingress_factory default)
  proxied = false
  ttl     = 1
  type    = "A"
  zone_id = "fd2c5dd4efe8fe38958944e74d0ced6d" # cloudflare_zone_id
}

# The per-site Anubis instance was folded into the shared one in
# stacks/turnstile-gate on 2026-10-16; see docs/plans/2026-10-16-turnstile-sitewide-design.md.

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Git + OCI registry (/v2/) — native clients (git, docker/podman) use HTTP
  # basic-auth / bearer tokens, NOT browser sessions. Forward-auth would 302
  # them into a redirect they can't follow.
  # auth = "none": Git + OCI registry clients use HTTP Basic auth / bearer tokens; native CLI tools cannot follow forward-auth redirects.
  auth = "none"
  # NON-PROXIED, and the experiment that confirmed it is recorded here so nobody
  # re-runs it: forgejo was proxied on 2026-09-03 to test whether Cloudflare's
  # ai_bots_protection would stop Meta's crawler. IT DOES NOT.
  #
  # Measured: of 73 residual Meta requests in 20 minutes, 66 arrived THROUGH the
  # cloudflare tunnel (peers 10.10.107.222 / .195.220 / .169.165 are cloudflared
  # pods) and only 5 still came direct from expiring DNS. So the requests reach
  # Cloudflare's edge, pass straight through the AI-bot block, and are stopped by
  # our own CrowdSec bouncer behind it. The reason is that Cloudflare identifies
  # bots by verified identity (ASN + reverse DNS), and Meta was not claiming to
  # be a bot at all — it sent spoofed desktop Chrome user-agents.
  #
  # The 95% traffic drop during the test was NOT caused by proxying: the decline
  # began at 04:57 and the change landed at 05:34, ~40 minutes later. That was
  # Meta's own wind-down.
  #
  # Reverted because with no bot-blocking benefit, only the costs remain — chiefly
  # Cloudflare's 100MB request-body cap, which would reject a fresh full push of
  # infra.git (183 MB on disk; terminal-lobby 81, website 74) from outside the
  # house. Not worth an accidental breakage for nothing.
  #
  # RE-PROXIED 2026-09-06. The cap objection is gone: git now runs over SSH on
  # git.viktorbarzin.me (see cloudflare_dns_record.git and kubernetes_service
  # .forgejo_ssh above), and SSH does not pass through Cloudflare at all, so
  # neither the 100MB body cap nor the 100s first-byte timeout touches git. All
  # 40 forgejo remotes on the devvm were moved to SSH and verified before this
  # flip. Two further facts settled it:
  #
  #   - This is where the crawlers are. 22,115 of 22,189 Meta requests and 460
  #     of 464 OpenAI requests in one 24h window landed on this host, and it was
  #     the only public HTTP host not behind the edge.
  #   - Woodpecker is unaffected. It reaches https://forgejo.viktorbarzin.me,
  #     which resolves to the in-cluster service address 10.111.111.95 from
  #     every pod, so its API calls and clones never leave for Cloudflare.
  #     Verified from the woodpecker namespace before flipping.
  #
  # Known cost, accepted: Bot Fight Mode is on zone-wide and CANNOT be excepted
  # on the free plan (Cloudflare documents that no WAF or Page Rule can skip
  # it). Any EXTERNAL non-browser client still using forgejo.viktorbarzin.me
  # over HTTPS may be challenged with no way to exempt it. Internal clients are
  # insulated by split-horizon DNS. If an external integration breaks after
  # this, that is the first thing to suspect, and the revert is this one word.
  #
  # Regained by proxying: Cloudflare's managed robots.txt, which makes
  # /robots.txt serve 200 instead of 404.
  #
  # REVERTED 2026-09-06 (infra#91). The re-proxy did break an external
  # integration exactly as the note above warned: terminal-lobby's release
  # runs on GitHub Actions (off-infra per ADR-0002) and its final step PUTs the
  # built .deb to https://forgejo.viktorbarzin.me/api/packages/viktor/debian/...
  # from a runner IP. Once forgejo went behind the edge, Cloudflare Bot Fight
  # Mode 403'd that PUT (56 ms, edge, never reached Forgejo) and nothing
  # deployed to the devvm. Bot Fight Mode cannot be excepted on the free plan,
  # so there is no proxied-and-working middle ground for this hostname.
  #
  # The crawler argument for proxying does not actually hold: the 2026-09-03
  # measurement recorded above found Cloudflare passes the Meta crawlers
  # straight through (they spoof Chrome UAs; CF gates on ASN/rDNS), and the real
  # block is our CrowdSec static Meta blocklist, which is unaffected by this
  # flag. So non-proxied keeps the crawler defence and un-breaks external CI;
  # the only thing given up is Cloudflare's managed /robots.txt.
  #
  # To re-proxy later WITHOUT breaking CI, give the off-infra publish step an
  # origin-direct path (curl --resolve forgejo.viktorbarzin.me:443:176.12.22.76,
  # or a dedicated non-proxied packages hostname) so it skips the edge. That is
  # a terminal-lobby-repo change; do it there first, then flip this back.
  #
  # 2026-09-06 (ref #91, fix-forward): the revert above was committed in
  # 02b97919 but its CI apply (pipeline #1589) was SIGKILLed by a cancel-on-
  # new-push before the forgejo stack applied, and the follow-up docs commit
  # touched no stack — so the forge stayed proxied and external CI kept 403ing.
  # This re-touches the stack so CI re-applies the non-proxied record.
  dns_type = "non-proxied"
  # Routed through Anubis since 2026-09-09 (module "anubis" above). Setting
  # service_name to anubis-* also makes ingress_factory auto-attach the shared
  # real-ip middleware first, which Anubis needs for its cookie and its
  # trusted-local-networks bypass, and which the shared rate-limit chain now
  # needs for its bucket key.
  namespace = kubernetes_namespace.forgejo.metadata[0].name
  name      = "forgejo"
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  service_name     = kubernetes_service.forgejo.metadata[0].name
  port             = 80
  turnstile_strict = true
  # Forgejo's site rules in the gate (ADR-0040): a filtered issue or PR list
  # opened cold, without a Referer from our sites, is refused before any
  # challenge. Code, issues and PRs stay public; only that entry is refused.
  turnstile_site  = "forgejo"
  tls_secret_name = var.tls_secret_name
  # OCI registry pushes ship full image layer blobs in one request; default
  # Traefik buffering chokes on anything past a few hundred MB.
  max_body_size = "5g"
  # Turnstile in front of Anubis (stacks/turnstile-gate). An Anubis backend
  # gets the strict gate variant: only a solved Turnstile skips Anubis.
  turnstile = true
  # Keep repos, commits and files out of search results (Viktor, 2026-11-02).
  # Verified search engines pass the gate and Anubis, and Forgejo's default
  # robots.txt allows commit pages, so Google was able to index them. Leave
  # robots.txt open: Google has to fetch a page to see its noindex.
  search_noindex = true
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Forgejo"
    "gethomepage.dev/description"  = "Git hosting"
    "gethomepage.dev/icon"         = "forgejo.png"
    "gethomepage.dev/group"        = "Development & CI"
    "gethomepage.dev/pod-selector" = ""
  }
}
