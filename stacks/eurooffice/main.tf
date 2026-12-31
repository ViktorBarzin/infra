locals {
  # One place for the image, so its digest also names the editor's cache tag
  # (env HASH below). Our build of the official release with early authorization,
  # prepared editors, font loading and list symbol mapping (images/eurooffice).
  # Renovate moves the digest after each build and BASE_IMAGE for a new release.
  image = "ghcr.io/viktorbarzin/eurooffice:latest@sha256:49048e7a0e33975613e124eca18b0bf67af9a91f6e3e67a0cbf651d6ac2b7493"
}

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Euro-Office Document Server: the in-browser editor behind Nextcloud's
# "Open in Euro-Office" for docx/xlsx/pptx (Viktor, 2026-10-12). Euro-Office
# is the OnlyOffice fork Nextcloud ships as its default office suite since
# Hub 26 Spring; it replaced the onlyoffice stack decommissioned 2026-07-01.
#
# The standalone image runs its own Postgres, Redis and RabbitMQ inside the
# container, and nothing here is persisted. Documents live in Nextcloud: the
# editor fetches a file over the StorageUrl and posts the saved version back
# through the connector's callback, so a restart only drops sessions that are
# open at that moment.
#
# Nextcloud side: the `eurooffice` connector app, built from
# images/eurooffice-nextcloud (upstream release plus our patches) and mounted
# read-only by stacks/nextcloud (local.connector_image). Its app config is in
# the Nextcloud DB, set with occ, not managed here:
#   DocumentServerUrl         = https://eurooffice.viktorbarzin.me/
#   DocumentServerInternalUrl = http://eurooffice.eurooffice.svc.cluster.local/
#   StorageUrl                = https://nextcloud.viktorbarzin.me/
#   jwt_secret                = the jwt_secret key of the eurooffice-jwt Secret
#   jwt_header                = Authorization
# Check the link with `php occ eurooffice:documentserver --check` in the
# nextcloud pod.

locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "eurooffice" {
  metadata {
    name = "eurooffice"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.edge
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Shared secret between the Document Server and the Nextcloud connector. Every
# request in either direction carries a JWT signed with it, and it is the only
# gate on the public ingress below. Generated into Vault
# (secret/generated/eurooffice/jwt) with a write-only argument, so no state
# holds it; ESO copies it into the Secret eurooffice-jwt. Nextcloud holds a
# copy set with occ (see above): after bumping wo_version, set the new value
# there too.
module "jwt_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/eurooffice/jwt"
  keys       = { jwt_secret = { length = 48 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.eurooffice.metadata[0].name
    name      = "eurooffice-jwt"
  }
}

# Migrated to module.jwt_secret on 2026-12-07 without a new value: the old
# random_password seeded Vault first. ESO adopted the Secret.
removed {
  from = random_password.jwt_secret
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.jwt
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_deployment" "eurooffice" {
  metadata {
    name      = "eurooffice"
    namespace = kubernetes_namespace.eurooffice.metadata[0].name
    labels = {
      app  = "eurooffice"
      tier = local.tiers.edge
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "eurooffice"
      }
    }
    template {
      metadata {
        labels = {
          app = "eurooffice"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "eurooffice"
          image = local.image
          # Docservice, converter, nginx and the bundled Postgres, Redis and
          # RabbitMQ share this one container. OnlyOffice with an external
          # database fitted in 1.5Gi; the limit leaves room for converting
          # large documents.
          resources {
            requests = {
              cpu    = "200m"
              memory = "1536Mi"
            }
            limits = {
              memory = "3Gi"
            }
          }
          port {
            name           = "http"
            container_port = 80
            protocol       = "TCP"
          }
          env {
            name = "JWT_SECRET"
            value_from {
              secret_key_ref {
                name = module.jwt_secret.secret_name
                key  = "jwt_secret"
              }
            }
          }
          # The editor downloads documents from the StorageUrl,
          # nextcloud.viktorbarzin.me, which resolves to the internal Traefik
          # address inside the cluster. The server refuses private addresses
          # unless this is set.
          env {
            name  = "ALLOW_PRIVATE_IP_ADDRESS"
            value = "true"
          }
          # A cache tag fixed per image build. On every start the entrypoint
          # regenerates AllFonts.js (the image does not ship one) and then
          # documentserver-flush-cache.sh, which takes its tag from $HASH and
          # otherwise from the clock. A clock tag changed every versioned
          # editor asset URL on each pod start, so browsers re-downloaded
          # ~4 MB gzip and Cloudflare missed until it refilled. The tag
          # allows letters, digits and '_' only.
          env {
            name  = "HASH"
            value = substr(split("@sha256:", local.image)[1], 0, 16)
          }
          # First boot initialises the bundled Postgres and RabbitMQ, which
          # takes a minute or two.
          startup_probe {
            http_get {
              path = "/healthcheck"
              port = 80
            }
            # About 10 min: a cold start took 267 s (PostgreSQL 96 s, then
            # RabbitMQ) and the old 320 s budget killed it on 2026-12-26 and 30.
            initial_delay_seconds = 20
            period_seconds        = 5
            failure_threshold     = 120
            timeout_seconds       = 3
          }
          readiness_probe {
            http_get {
              path = "/healthcheck"
              port = 80
            }
            period_seconds    = 10
            timeout_seconds   = 3
            failure_threshold = 3
          }
          liveness_probe {
            http_get {
              path = "/healthcheck"
              port = 80
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 5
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
    ]
  }
  # A node without the 2.5 GB image takes about 7.5 min to pull it, and the
  # bundled Postgres can time out once on a cold first boot and restart. The
  # provider's default 10 min rollout wait ran out on the first apply.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "kubernetes_service" "eurooffice" {
  metadata {
    name      = "eurooffice"
    namespace = kubernetes_namespace.eurooffice.metadata[0].name
    labels = {
      app = "eurooffice"
    }
  }
  spec {
    selector = {
      app = "eurooffice"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": Nextcloud loads the editor in an iframe and every request
  # carries a JWT signed with the shared secret, which the Document Server
  # verifies. Authentik forward-auth would redirect the iframe load for a
  # browser without an Authentik cookie.
  auth      = "none"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.eurooffice.metadata[0].name
  name      = "eurooffice"
  # No Turnstile gate: its editor loads in an iframe inside Nextcloud (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  tls_secret_name = var.tls_secret_name
  # Matches the Document Server's own 100 MB upload cap.
  max_body_size = "100m"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Euro-Office"
    "gethomepage.dev/description"  = "Document editor for Nextcloud"
    "gethomepage.dev/icon"         = "onlyoffice.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
  }
}
