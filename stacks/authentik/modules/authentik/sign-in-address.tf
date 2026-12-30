# -----------------------------------------------------------------------------
# Authentik's own in-cluster address (Cloud spec 002-app-sign-in, infra item 6,
# build decision BD2).
#
# Each Cloud App signs people in itself against its own Authentik client, so
# App, oauth2-proxy, migrate and one-off job pods in p-* namespaces must reach
# https://authentik.viktorbarzin.me at the public issuer. They cannot use
# Traefik's address: Calico matches addresses and ports, not host names, so an
# Allow to Traefik on 443 would open every LAN-only route Traefik serves
# (stacks/cloud access_rules.tf). They cannot use goauthentik-server either:
# Authentik builds `iss` from the URL that redeemed a code, so an in-cluster
# URL gives tokens an issuer the browser and device-code tokens never carry.
#
# So this is a TLS terminator that serves exactly one host. Cloud's pods map
# authentik.viktorbarzin.me to Service authentik-sign-in's fixed cluster IP
# with one hostAliases entry, and Cloud's Project policy allows egress to the
# terminator's pods and target port (Calico checks egress after kube-proxy has
# rewritten the destination, so it sees the pod and 8443, never the cluster
# IP). The terminator:
#   - completes a TLS handshake only for the server name
#     authentik.viktorbarzin.me, with the wildcard certificate (tls-secret,
#     which Kyverno copies into this namespace, stacks/kyverno
#     tls-secret-sync.tf). Any other server name, or none, fails the
#     handshake: the JSON config has one connection policy and no catch-all.
#   - answers 421 to a request whose Host differs from the server name
#     (strict_sni_host) and drops any request no route matches.
#   - forwards only what sign-in and app-kit's approver need, and answers 404
#     to every other path and method:
#       GET, HEAD, POST  /application/o/*   discovery, JWKS, token, userinfo,
#                                           revoke, introspect
#       GET, HEAD        /api/v3/core/users/ and /api/v3/core/groups/ (the
#                        approver's lookups; their query strings pass)
#       POST             /api/v3/core/groups/<pk>/add_user/ (its approve)
#     A path with a %, "..", a backslash, "//" or a "." segment is a 404
#     before that list, so nothing reaches Authentik that only normalises
#     into an allowed path. That check reads the raw request target
#     ({http.request.orig_uri}, up to the "?"), because Caddy's path matcher
#     decodes and cleans the path before it matches while reverse_proxy
#     forwards the raw one: /x/..%2f..%2fapplication/o/token/ cleans into
#     the list (review round 8). Query strings may hold escapes.
#     Why: these pods skip the public Ingress's traefik-authentik-rate-limit
#     middleware and CrowdSec (main.tf), and every request arrives from the
#     terminator's pod address. So the flow executor (passwords, passkeys,
#     invite codes), the rest of /api/v3, /if/, /static/, /ws/ and the
#     outpost paths stay reachable only through the public Ingress. Nothing
#     left takes a user's password: the token endpoint and the API take
#     client credentials and tokens only. The pinned Caddy has no rate-limit
#     module, so the allow list is the whole guard (Cloud spec
#     002-app-sign-in, review round 1). test_sign_in_address.py runs this
#     config in the pinned image.
#   - proxies to goauthentik-server on port 80 (the server's 9000), setting
#     X-Forwarded-Proto https and X-Forwarded-Port 443, so Authentik builds
#     the same https issuer it gives browsers. Caddy trusts no incoming
#     X-Forwarded-* header, so a client cannot change them.
#   - serves h1 and h2 only, so it opens no UDP port.
# test_sign_in_address.py checks this with the pinned image, a self-signed
# wildcard certificate and a stand-in upstream: the allowed paths pass with
# proto https and port 443 (also when the client sends X-Forwarded-Proto
# http), every other path is a 404, another server name fails the handshake
# and another Host gets 421. Checked by hand on 2026-12-23: a missing server
# name fails the handshake, plain HTTP gets 400.
#
# Rejected (BD2): a dedicated Traefik entry point on its own address (an
# IngressRoute or Ingress that names no entry point binds to every entry
# point, so LAN-only routes would answer there too), and a Service in front
# of the server's own 9443 (its only certificate is Authentik's self-signed
# one, and 9443 also serves the embedded outpost).
#
# Namespace authentik has no NetworkPolicy and tier 1-cluster has no Calico
# egress policy (stacks/calico applies one to tiers 3-edge and 4-aux only),
# so the terminator needs no rule to reach goauthentik-server. Cloud's own
# Project policy and egress floor decide which Cloud pods reach it
# (stacks/cloud).
#
# The certificate renews in Vault secret/tls; Kyverno updates tls-secret
# here and Reloader rolls the pods, since Caddy reads the files at start.
#
# Every App's sign-in hangs on this Deployment, and Authentik's own probes
# stay green while it is down, so it has its own alert:
# AuthentikSignInAddressDown (stacks/monitoring
# alert_rules/critical-services.yaml; no available pod for 5 minutes). Its usual causes are a missing tls-secret
# (the pods cannot mount it) and a bad config after a Caddy bump. Runbook:
# docs/runbooks/cloud.md, "An App's sign-in". test_sign_in_address.py checks
# the alert exists.
#
# cluster_ip is PINNED, like the outpost Service next door
# (outpost-service.tf): every Cloud App pod carries the address in a
# hostAliases entry that the reconciler renders and Cloud's admission pins,
# so a Service that came back with another address would cut every App off
# from sign-in until each Project was applied again. 10.101.169.237 was free
# in a read-only `kubectl get svc -A` on 2026-12-23 (10.101.169.236 is the
# outpost's). It is Cloud's default AUTHENTIK_ADDRESS too.
#
# tests/cloud-deploy.test.sh and tests/cloud-access.test.sh read host,
# cluster_ip, container_port and the two pod labels below by regex and
# compare them with stacks/cloud's local.cloud_authentik_sign_in. Keep each
# a one-line name = "value" (or bare number) literal, and the two labels as
# quoted keys, name first, each with a quoted value on one line. Do not quote
# those keys in a comment above them: the tests take the first match.
# -----------------------------------------------------------------------------

locals {
  sign_in = {
    name       = "authentik-sign-in"
    host       = "authentik.viktorbarzin.me"
    cluster_ip = "10.101.169.237"
    # The Service port and the container port. Cloud's Calico Allow names
    # the container port (BD2: AUTHENTIK_SIGN_IN_PORT).
    service_port   = 443
    container_port = 8443
    upstream       = "goauthentik-server.authentik.svc.cluster.local:80"
    # The image stacks/cloud pins for every App's edge (access_rules.tf,
    # local.cloud_edge.image). Bump both together.
    image = "docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
    # Any uid without a passwd entry; Caddy needs none.
    uid = 65532
    pod_labels = {
      "app.kubernetes.io/name"      = "authentik-sign-in"
      "app.kubernetes.io/component" = "sign-in-address"
    }
  }

  sign_in_config = templatefile("${path.module}/sign-in.caddy.json.tftpl", {
    host     = local.sign_in.host
    port     = local.sign_in.container_port
    upstream = local.sign_in.upstream
  })
}

resource "kubernetes_config_map_v1" "sign_in" {
  metadata {
    name      = local.sign_in.name
    namespace = kubernetes_namespace.authentik.metadata[0].name
  }
  data = {
    "caddy.json" = local.sign_in_config
  }
}

resource "kubernetes_deployment_v1" "sign_in" {
  metadata {
    name      = local.sign_in.name
    namespace = kubernetes_namespace.authentik.metadata[0].name
    labels    = merge(local.sign_in.pod_labels, { tier = var.tier })
    annotations = {
      # A renewed certificate reaches tls-secret; Caddy reads it only at start.
      "secret.reloader.stakater.com/reload" = "tls-secret"
    }
  }

  spec {
    # Every Cloud App's sign-in goes through here; two pods keep it up
    # through a node drain (the budget below).
    replicas = 2

    selector {
      match_labels = local.sign_in.pod_labels
    }

    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 1
        max_unavailable = 0
      }
    }

    template {
      metadata {
        labels = local.sign_in.pod_labels
        annotations = {
          "checksum/config" = sha1(local.sign_in_config)
        }
      }

      spec {
        priority_class_name             = var.restart_group.class
        automount_service_account_token = false
        enable_service_links            = false

        security_context {
          run_as_non_root = true
          run_as_user     = local.sign_in.uid
          run_as_group    = local.sign_in.uid
          fs_group        = local.sign_in.uid
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        affinity {
          pod_anti_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 100
              pod_affinity_term {
                label_selector {
                  match_labels = local.sign_in.pod_labels
                }
                topology_key = "kubernetes.io/hostname"
              }
            }
          }
        }

        container {
          name              = "caddy"
          image             = local.sign_in.image
          image_pull_policy = "IfNotPresent"
          args              = ["caddy", "run", "--config", "/etc/caddy/caddy.json"]

          env {
            name  = "XDG_CONFIG_HOME"
            value = "/run/caddy/config"
          }
          env {
            name  = "XDG_DATA_HOME"
            value = "/run/caddy/data"
          }

          port {
            name           = "https"
            container_port = local.sign_in.container_port
            protocol       = "TCP"
          }

          # TCP only: an HTTP probe would come in by pod IP, which the
          # terminator refuses at the handshake.
          readiness_probe {
            tcp_socket {
              port = local.sign_in.container_port
            }
            period_seconds    = 5
            failure_threshold = 2
          }
          liveness_probe {
            tcp_socket {
              port = local.sign_in.container_port
            }
            initial_delay_seconds = 10
            period_seconds        = 20
            failure_threshold     = 3
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/caddy"
            read_only  = true
          }
          volume_mount {
            name       = "tls"
            mount_path = "/tls"
            read_only  = true
          }
          volume_mount {
            name       = "run"
            mount_path = "/run/caddy"
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.sign_in.metadata[0].name
          }
        }
        volume {
          name = "tls"
          secret {
            secret_name = var.tls_secret_name
            items {
              key  = "tls.crt"
              path = "tls.crt"
            }
            items {
              key  = "tls.key"
              path = "tls.key"
            }
          }
        }
        volume {
          name = "run"
          empty_dir {
            size_limit = "16Mi"
          }
        }

        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }

  # Sign-ins wait for Authentik itself, not for the terminator's rollout.
  wait_for_rollout = false

  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_pod_disruption_budget_v1" "sign_in" {
  metadata {
    name      = local.sign_in.name
    namespace = kubernetes_namespace.authentik.metadata[0].name
  }
  spec {
    min_available = 1
    selector {
      match_labels = local.sign_in.pod_labels
    }
  }
}

resource "kubernetes_service_v1" "sign_in" {
  metadata {
    name      = local.sign_in.name
    namespace = kubernetes_namespace.authentik.metadata[0].name
    labels    = local.sign_in.pod_labels
  }

  spec {
    type       = "ClusterIP"
    cluster_ip = local.sign_in.cluster_ip
    selector   = local.sign_in.pod_labels

    port {
      name        = "https"
      port        = local.sign_in.service_port
      target_port = local.sign_in.container_port
      protocol    = "TCP"
    }
  }
}
