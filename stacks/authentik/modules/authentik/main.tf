variable "tls_secret_name" {}
# The primary of the shared CNPG cluster: PgBouncer's server and the
# direct path for the sessions a transaction pool cannot carry.
variable "postgresql_host" { type = string }
variable "postgres_password" {
  type      = string
  sensitive = true
}
variable "tier" { type = string }
# More Helm values, applied over values.yaml in order. Maps merge with
# values.yaml; lists replace. The stack root adds the worker's Loop here
# (signup-passkey-sweep.tf).
variable "extra_values" {
  type    = list(string)
  default = []
}
# The namespace's entry of local.restart_groups (root terragrunt.hcl).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}


resource "kubernetes_namespace" "authentik" {
  metadata {
    name = "authentik"
    # The authentik version is the helm_release chart version below (the chart
    # sets the server image tag). Renovate proposes chart bumps one minor line
    # at a time through the CI rails (renovate.json5).
    labels = merge({
      tier                               = var.tier
      "resource-governance/custom-quota" = "true"
    }, var.restart_group.ns_labels)
    annotations = var.restart_group.ns_annotations
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_resource_quota" "authentik" {
  metadata {
    name      = "authentik-quota"
    namespace = kubernetes_namespace.authentik.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "16"
      "requests.memory" = "16Gi"
      "limits.memory"   = "96Gi"
      pods              = "50"
    }
  }
}

# The env Secret the chart reads through authentik.existingSecret (values.yaml).
# Chart 2025.10.3 created it and its helm keep policy left it behind; adopted
# into Terraform on 2026-12-06, and since 2026-12-07 written by ESO from Vault
# secret/platform, so no state holds it (ADR-0046). Server and worker read it
# only at start, so delete their pods after a change here.
resource "kubernetes_manifest" "goauthentik" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "goauthentik"
      namespace = kubernetes_namespace.authentik.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "goauthentik"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data = {
            AUTHENTIK_EMAIL__PORT                       = "587"
            AUTHENTIK_EMAIL__TIMEOUT                    = "30"
            AUTHENTIK_EMAIL__USE_SSL                    = "false"
            AUTHENTIK_EMAIL__USE_TLS                    = "false"
            AUTHENTIK_ENABLED                           = "true"
            AUTHENTIK_ERROR_REPORTING__ENABLED          = "false"
            AUTHENTIK_ERROR_REPORTING__ENVIRONMENT      = "k8s"
            AUTHENTIK_ERROR_REPORTING__SEND_PII         = "false"
            AUTHENTIK_EVENTS__CONTEXT_PROCESSORS__ASN   = "/geoip/GeoLite2-ASN.mmdb"
            AUTHENTIK_EVENTS__CONTEXT_PROCESSORS__GEOIP = "/geoip/GeoLite2-City.mmdb"
            AUTHENTIK_LOG_LEVEL                         = "warning"
            AUTHENTIK_OUTPOSTS__CONTAINER_IMAGE_BASE    = "ghcr.io/goauthentik/%(type)s:%(version)s"
            AUTHENTIK_POSTGRESQL__HOST                  = "pgbouncer.authentik"
            AUTHENTIK_POSTGRESQL__NAME                  = "authentik"
            AUTHENTIK_POSTGRESQL__PASSWORD              = "{{ .authentik_postgres_password }}"
            AUTHENTIK_POSTGRESQL__PORT                  = "6432"
            AUTHENTIK_POSTGRESQL__USER                  = "authentik"
            AUTHENTIK_SECRET_KEY                        = "{{ .authentik_secret_key }}"
            AUTHENTIK_WEB__PATH                         = "/"
          }
        }
      }
      data = [
        { secretKey = "authentik_postgres_password", remoteRef = { key = "platform", property = "authentik_postgres_password" } },
        { secretKey = "authentik_secret_key", remoteRef = { key = "platform", property = "authentik_secret_key" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.goauthentik
  lifecycle {
    destroy = false
  }
}

resource "helm_release" "authentik" {
  namespace        = kubernetes_namespace.authentik.metadata[0].name
  create_namespace = true
  name             = "goauthentik"

  repository = "oci://ghcr.io/goauthentik/helm-charts"
  chart      = "authentik"
  # version    = "2025.10.3"
  # version    = "2025.12.4"
  # version    = "2026.2.2"
  # version    = "2026.5.6"
  # version    = "2026.8.0"
  # version    = "2026.8.1"
  # version    = "2026.8.2"
  version         = "2026.11.1"
  atomic          = true
  cleanup_on_fail = true
  timeout         = 6000

  # templatefile() with one plain input. Never pass a sensitive value here:
  # templatefile() with the sensitive Vault inputs failed the 2026.8.5 apply
  # with "function returned an inconsistent result" (pipeline #2812).
  values = concat([templatefile("${path.module}/values.yaml", {
    postgresql_host     = var.postgresql_host
    priority_class_name = var.restart_group.class
  })], var.extra_values)
}


module "ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Authentik's own UI cannot be gated by Authentik forward-auth — that
  # creates a chicken-and-egg loop (users can't reach the login page).
  # auth = "none": Authentik UI cannot be gated by Authentik forward-auth (chicken-and-egg loop prevents login).
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.authentik.metadata[0].name
  name            = "authentik"
  service_name    = "goauthentik-server"
  tls_secret_name = var.tls_secret_name
  # No Turnstile gate: every SSO login and app OAuth flow (some in phone
  # webviews) passes through here (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile        = false
  anti_ai_scraping = false
  # Swap the shared 10/50 default limiter for a dedicated 100/1000 carve-out:
  # the login SPA + flow-executor API burst on a cold load otherwise 429s into
  # a blank screen (see traefik middleware "authentik-rate-limit").
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-authentik-rate-limit@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Authentik"
    "gethomepage.dev/description"  = "Identity provider"
    "gethomepage.dev/icon"         = "authentik.png"
    "gethomepage.dev/group"        = "Identity & Security"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "authentik"
    "gethomepage.dev/widget.url"   = "http://goauthentik-server.authentik.svc.cluster.local"
    # Homepage fills this from its env (stacks/homepage, widget_vars), so
    # the token is in no state (ADR-0046).
    "gethomepage.dev/widget.key" = "{{HOMEPAGE_VAR_AUTHENTIK_TOKEN}}"
  }
}

module "ingress-outpost" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Authentik forward-auth outpost callback path — protecting this with
  # forward-auth would loop the outpost back onto itself.
  # auth = "none": Authentik outpost callback path for forward-auth flow; protecting with forward-auth creates circular dependency.
  auth      = "none"
  namespace = kubernetes_namespace.authentik.metadata[0].name
  name      = "authentik-outpost"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  host             = "authentik"
  service_name     = "ak-outpost-authentik-embedded-outpost"
  port             = 9000
  ingress_path     = ["/outpost.goauthentik.io"]
  # authfix catches a 400 from this path and self-heals the client. A 400 here
  # means the outpost said "invalid state": the state JWT was minted by one
  # proxy-outpost implementation and presented to the other, which cannot read
  # it. The OAuth code is single use, so the browser retries forever and only a
  # manual cookie clear fixes it, which is not something every user of this
  # estate can do. authfix deletes the stale cookie and bounces the browser to
  # the redirect carried in the state. See stacks/traefik/.../authfix.tf.
  #
  # This is now the ONLY Ingress serving this path. The outpost controller used
  # to write a second one, Traefik took both because it runs with no
  # ingressClass filter, and a middleware here would have fired on only some
  # requests. That copy was deleted on 2026-09-19 after adding "ingress" to the
  # outpost's kubernetes_disabled_components.
  extra_middlewares = ["traefik-authfix@kubernetescrd"]
  tls_secret_name   = var.tls_secret_name
  anti_ai_scraping  = false
}

# Immutable caching for the flow-executor static assets. Authentik serves
# /static/dist/* with version-fingerprinted filenames (e.g. poly-2026.2.4.js)
# but no max-age, so browsers re-validate the login JS bundle on every signin
# — and split-horizon internal users (direct to Traefik, no Cloudflare) get no
# edge cache at all. Long-lived immutable caching is safe for the SPA:
# entry points carry the version and chunks/ carry a content hash. The two
# sfe/ files do not, so ingress-static-sfe below serves them with no-cache.
resource "kubernetes_manifest" "static_cache_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "static-cache-headers"
      namespace = kubernetes_namespace.authentik.metadata[0].name
    }
    spec = {
      headers = {
        customResponseHeaders = {
          "Cache-Control" = "public, max-age=31536000, immutable"
        }
      }
    }
  }
}

module "ingress-static" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Same-host path carve-out of the public authentik UI ingress above, only
  # adding the cache-headers middleware for the static asset prefix.
  # auth = "none": versioned static assets of the (already public) Authentik login UI.
  auth             = "none"
  namespace        = kubernetes_namespace.authentik.metadata[0].name
  name             = "authentik-static"
  host             = "authentik"
  service_name     = "goauthentik-server"
  ingress_path     = ["/static"]
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false
  homepage_enabled = false
  # /static serves ALL the SPA JS/CSS chunks; the default 10/50 limiter 429s the
  # cold-load fan-out → blank screen. Dedicated 100/1000 carve-out (note the two
  # namespaces: cache-headers is in ns authentik, rate-limit is in ns traefik).
  skip_default_rate_limit = true
  extra_middlewares = [
    "authentik-static-cache-headers@kubernetescrd",
    "traefik-authentik-rate-limit@kubernetescrd",
  ]
}

# The simple login page for old browsers loads /static/dist/sfe/index.js and
# bootstrap.min.css. Those two names carry no version, so the immutable rule
# above froze them in browsers across upgrades. After 2026.11.0, emo's
# iPadOS 15.8 kept the 2026.8 script, which reads a window.authentik global
# the new page no longer sets, and the login stayed on its spinner. no-cache
# makes the browser revalidate by ETag on every load, which costs a 304.
resource "kubernetes_manifest" "sfe_revalidate_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "sfe-revalidate-headers"
      namespace = kubernetes_namespace.authentik.metadata[0].name
    }
    spec = {
      headers = {
        customResponseHeaders = {
          "Cache-Control" = "no-cache"
        }
      }
    }
  }
}

module "ingress-static-sfe" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Longer prefix than authentik-static, so Traefik routes the unversioned
  # SFE files here instead of to the immutable rule.
  # auth = "none": static files of the (already public) Authentik login UI.
  auth                    = "none"
  namespace               = kubernetes_namespace.authentik.metadata[0].name
  name                    = "authentik-static-sfe"
  host                    = "authentik"
  service_name            = "goauthentik-server"
  ingress_path            = ["/static/dist/sfe"]
  tls_secret_name         = var.tls_secret_name
  anti_ai_scraping        = false
  homepage_enabled        = false
  skip_default_rate_limit = true
  extra_middlewares = [
    "authentik-sfe-revalidate-headers@kubernetescrd",
    "traefik-authentik-rate-limit@kubernetescrd",
  ]
}
