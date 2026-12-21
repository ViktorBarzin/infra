# =============================================================================
# ghcr.io pull credentials — synced ONLY to namespaces running PRIVATE ghcr
# images (ADR-0002 off-infra builds)
# =============================================================================
# The credential is Viktor's admin PAT (Vault secret/viktor/ghcr_pull_token —
# an alias of github_pat: GitHub has no API to mint tokens, so a UI-minted
# read:packages token can replace the alias value later with no TF change).
# ESO renders the source Secret from Vault, so the PAT stays out of state
# (ADR-0046).
# Because the PAT is broad, this is a positive allowlist, NOT cluster-wide
# like registry-credentials: any workload in a listed namespace can read the
# secret, so every entry widens the blast radius. Public-image namespaces
# need no credentials — keep this list to private-image consumers only.

locals {
  ghcr_private_namespaces = [
    # browser-bridge: PRIVATE ghcr.io/viktorbarzin/browser-bridge, built by
    # GHA and rolled by Woodpecker (ADR-0002). A private package cannot use
    # the node-side pull-through cache, which cannot authenticate, so the
    # Deployment references the cloned secret.
    "browser-bridge",
    "tripit",
    # wa-bot: PRIVATE ghcr.io/viktorbarzin/wa-bot (WhatsApp bot, 2026-10-21).
    "wa-bot",
    # tuya-bridge runs a PUBLIC-decision image, but new ghcr packages default
    # PRIVATE until their visibility is flipped (UI) — safety net so pulls
    # work from the first deploy; prune once the package is public.
    "tuya-bridge",
    # alexa-assistant: PRIVATE ghcr.io/viktorbarzin/alexa-assistant (the London
    # Echo skill, 2026-11-01); its docs name the household.
    "alexa-assistant",
    # bite-to-watch: PRIVATE ghcr.io/viktorbarzin/bite-to-watch (Meal mode, 2026-12-13).
    "bite-to-watch",
    # tatkovagradina: PRIVATE ghcr.io/viktorbarzin/tatkovagradina (shop demo, 2026-12-15).
    "tatkovagradina",
    "f1-stream",
    # tv: the f1-stream project renamed (f1-stream plan 2026-11-01-tv-rebrand).
    # Both names stay until the f1-stream namespace is gone after the cutover.
    "tv",
    "job-hunter",
    "lesson-harvester",
    "payslip-ingest",
    "wealthfolio",
    # broker-sync pulls the same PRIVATE ghcr.io/viktorbarzin/wealthfolio-sync
    # image; the ADR-0002 migration only allowlisted the wealthfolio namespace,
    # so broker-sync silently kept running the frozen pre-migration DockerHub
    # image (its CronJobs lacked pull auth for ghcr).
    "broker-sync",
    "recruiter-responder",
    # openclaw's install-recruiter-plugin init container pulls the PRIVATE
    # ghcr.io/viktorbarzin/recruiter-responder:latest image (infra#27).
    "openclaw",
    # k8s-portal: last in-cluster image build, migrated to GHA→ghcr (ADR-0002,
    # "no local builds"). ghcr.io/viktorbarzin/k8s-portal:latest is PRIVATE
    # (infra repo default); the deployment references the cloned secret.
    "k8s-portal",
    # goldmane-edge-aggregator: PRIVATE ghcr image pulled by the aggregate
    # Deployment + digest CronJob (ADR-0014, infra#58).
    "goldmane-edge-aggregator",
    # health: migrated off DockerHub to PRIVATE ghcr.io/viktorbarzin/health
    # (ADR-0002) when the repo became Forgejo-canonical with a private GitHub
    # mirror, 2026-09-19. Private packages cannot use the node-side
    # pull-through cache, which cannot authenticate, so the Deployment needs
    # the cloned secret.
    "health",
    # plotting-book: image migrated from public DockerHub to PRIVATE
    # ghcr.io/passionprojectsanca/book-plotter (built by GHA in Anca's repo,
    # under her own org's ghcr). The deployment references the cloned secret.
    "plotting-book",
    # excalidraw: infra-owned image migrated from manual DockerHub pushes to
    # PRIVATE ghcr.io/viktorbarzin/excalidraw-library (ADR-0002, built by
    # .github/workflows/build-excalidraw.yml). The deployment references the
    # cloned secret.
    "excalidraw",
    # trading-bot: migrated off public DockerHub onto PRIVATE
    # ghcr.io/viktorbarzin/trading-bot-{service,dashboard} (ADR-0002). The repo
    # had no build path at all between the in-cluster pipeline's retirement in
    # June 2026 and this migration. Both Deployments and the migrations Job
    # reference the cloned secret.
    "trading-bot",
    # vpn-portal: PRIVATE ghcr.io/viktorbarzin/vpn-portal (VPN config portal at
    # vpn.viktorbarzin.me, spec infra#76). Deployment references the cloned
    # secret; package default-private (GitHub has no visibility API).
    "vpn-portal",
    # cloud: PRIVATE ghcr.io/viktorbarzin/cloud and cloud-reconciler (Cloud's
    # console and reconciler, stacks/cloud, 2026-11-13). Not the Project
    # namespaces (p-*): Cloud makes their pull secret from its own
    # read:packages token.
    "cloud",
    # viber: PRIVATE ghcr.io/viktorbarzin/viber-session (Viber messaging,
    # specs/003-viber). The StatefulSet references the cloned secret.
    "viber",
    # stremio: PRIVATE ghcr.io/viktorbarzin/stremio-nvenc (NVENC Stremio server,
    # infra#80). Deployment references the cloned ghcr-credentials secret.
    "stremio",
    # proxy: the per-session browser pods pull the PRIVATE
    # ghcr.io/viktorbarzin/chrome-service-browser image (broker-created Pods
    # reference the cloned ghcr-credentials secret). The gluetun + noVNC images
    # are public. Design: docs/plans/2026-07-24-geo-browser-nordvpn-design.md
    "proxy",
    # interview-prep-app: PRIVATE ghcr.io/viktorbarzin/interview-prep-app
    # (static SvelteKit interview-prep PWA). Deployment references the cloned secret.
    "interview-prep-app",
    # learning: PRIVATE ghcr.io/viktorbarzin/learning (Learn PWA — the /teach
    # skill's app; the image bakes personal content, so it stays private).
    "learning",
    # pages-publish: PRIVATE ghcr.io/viktorbarzin/pages-publish (markdown →
    # pages.viktorbarzin.me publish service). Deployment references the cloned secret.
    "pages-publish",
    # chesscom-streak: PRIVATE ghcr.io/viktorbarzin/chesscom-streak (daily
    # Chess.com streak CronJob). Kept private deliberately — a public package
    # under this name would advertise the automation to the site it runs against.
    "chesscom-streak",
    # orchestrator-sandbox: TEMPORARY, for the orchestrator bake-off. Scion's
    # agent pods pull the PRIVATE ghcr.io/viktorbarzin/scion-* images, and
    # Scion's pod spec has no imagePullSecrets, so the namespace's default
    # ServiceAccount references the cloned secret (stacks/orchestrator-sandbox).
    # Remove with that stack after the sprint.
    "orchestrator-sandbox",
    # reels: PRIVATE ghcr.io/viktorbarzin/reels and reels-worker (trip reels
    # web app + Python worker, Forgejo viktor/trip-reel, private GitHub
    # mirror). Both Deployments reference the cloned secret.
    "reels",
    # infra-map: PRIVATE ghcr.io/viktorbarzin/infra-map (Infra, the 3D map of
    # the homelab; Forgejo viktor/infra-map, private GitHub mirror). The
    # Deployment references the cloned secret.
    "infra-map",
    # wealth: PRIVATE ghcr.io/viktorbarzin/wealth (Wealth, the household
    # finance planner; Forgejo viktor/wealth, private GitHub mirror). The
    # Deployment and its job pods reference the cloned secret.
    "wealth",
    # wrongmove: PRIVATE ghcr.io/immovika/wrongmove (the TypeScript rebuild of
    # Wrongmove, immovika/realestate-crawler web/; stacks/real-estate-crawler
    # wrongmove.tf). The Deployment references the cloned secret. The PAT
    # reads the immovika package (skopeo inspect, 2026-12-01).
    "wrongmove",
  ]
}

resource "kubernetes_manifest" "ghcr_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ghcr-credentials"
      namespace = kubernetes_namespace.kyverno.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ghcr-credentials"
        # No ownerReference: deleting the ExternalSecret keeps the clone source.
        creationPolicy = "CreateOrMerge"
        template = {
          type = "kubernetes.io/dockerconfigjson"
          data = {
            ".dockerconfigjson" = "{\"auths\":{\"ghcr.io\":{\"auth\":\"{{ printf \"ViktorBarzin:%s\" .token | b64enc }}\",\"password\":\"{{ .token }}\",\"username\":\"ViktorBarzin\"}}}"
          }
        }
      }
      data = [{
        secretKey = "token"
        remoteRef = { key = "viktor", property = "ghcr_pull_token" }
      }]
    }
  }
}

resource "kubectl_manifest" "sync_ghcr_credentials" {
  # Kyverno's validate-policy webhook denied in-place changes to a ClusterPolicy
  # generate rule ("changes of immutable fields ... is disallowed"), so every
  # allowlist edit deletes and recreates the policy. Kept for the
  # GeneratingPolicy: orphanDownstreamOnPolicyDelete keeps the copies, and
  # generateExisting re-adopts them on recreate. No create_before_destroy here,
  # because the replacement has the same name and kind.
  force_new = true
  yaml_body = templatefile("${path.module}/policies/generate-clone-secret.yaml", { name = "sync-ghcr-credentials", secret = "ghcr-credentials", condition = "object.metadata.name in ${jsonencode(local.ghcr_private_namespaces)}" })

  depends_on = [
    helm_release.kyverno,
    kubernetes_manifest.ghcr_credentials,
    kubernetes_cluster_role_binding.kyverno_admission_secret_manager,
    kubernetes_cluster_role_binding.kyverno_background_secret_manager,
  ]
}

# re-fire 2026-07-25: ensure the interview-prep-app allowlist entry is applied
# (prior pipeline superseded before apply).
