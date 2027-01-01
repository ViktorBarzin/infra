# Tailscale subnet-router connectivity probe — every 6 hours, as the Loop task
# `probe` (ADR-0069, docs/agents/loops.md). Script:
# files/subnet-router-probe.sh.
#
# WHY: the pfSense subnet router sat `Logged out` from ~2026-07-18 to 2026-08-03
# and nothing noticed, because nothing was watching. Headscale's own metrics
# cannot answer the question that matters ("can a client actually reach the
# LAN?") — a node can be online with routes approved while the data path is
# broken. So this probe joins the tailnet as a real client each run and pulls
# HTTP through the subnet routes.
#
# WHY NOT just query the Headscale API: an in-cluster pod can reach 192.168.1.x
# and 10.0.20.x DIRECTLY over ordinary cluster routing, so "can I reach the LAN"
# is NOT a tailnet test from here. Traffic is therefore sent through
# tailscaled's own outbound HTTP proxy (userspace netstack), and the probe
# refuses to report success unless it first confirms it holds a tailnet
# address. The proxy uses the tunnel only for an address that a peer's route
# covers; any other address it dials from the pod, over cluster routing
# (checked on v1.106.4: with no route, a request to 1.1.1.1 came straight
# back). So a route check counts only when that route is in the probe's
# netmap as a peer's primary route (route_in_netmap below). The mgmt check
# (10.0.10.0/24) is not gated yet: it is a direct dial, so mgmt=1 proves
# nothing about the tunnel.
#
# Identity: a reusable + EPHEMERAL pre-auth key tagged tag:probe. The node
# stays joined: tailscaled runs all the time in its own container and keeps
# its state on an emptyDir, so the 6-hourly runs reuse one node instead of
# registering one each. Ephemeral means Headscale deletes the node 30 min
# after it goes offline (node.ephemeral.inactivity_timeout), so a pod that is
# replaced leaves nothing behind; the next run's `tailscale up` registers the
# new pod with the same key. tag:probe's ACL grant is deliberately just two
# HTTP endpoints (ha-sofia:8123 and traefik-lb:80 in acl.hujson), so a leaked
# probe key buys almost nothing — that is why a long-lived key is acceptable
# here.
#
# WHY A DEPLOYMENT of its own and not a sidecar in the headscale pod: the
# headscale pod's one Loop belongs to headscale-backup, which needs the
# database volume; the probe needs a second long-running process
# (tailscaled) next to supercronic; and the probe measures the tailnet from
# a client's side, so it should not restart with, or share a fate with, the
# coordination server it is checking. It stays in the headscale namespace,
# which the devvm's ttyd policy admits (stacks/terminal/devvm_lobby_anp.tf).
#
# Negative check: the probe must NOT reach the k8s API server
# (k8s-master 10.0.20.100:6443). tag:probe is a role-less node whose only
# grant opens 10.0.20.203, which makes OPNsense its peer for 10.0.20.0/24, so
# the request travels the tunnel and OPNsense's tailnet filter has to drop
# it. Since the device registry pushes role grants into the live policy
# (ADR-0059 phase 2), a 1 here means a grant leaked to a node without that
# role: TailscaleProbeReachesApiServer pages. When 10.0.20.0/24 is not in the
# netmap (the router is offline or its route is not primary) the request
# would leave from the pod and reach the API server directly, so the check
# does not run, the log says apiserver=unknown, and the series is absent from
# that run's push.
#
# Design: docs/plans/2026-08-03-pfsense-tailscale-subnet-router-design.md

resource "kubernetes_manifest" "probe_preauthkey_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "headscale-probe-preauthkey"
      namespace = "headscale"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = { name = "headscale-probe-preauthkey" }
      data = [
        {
          secretKey = "TS_AUTHKEY"
          remoteRef = { key = "platform", property = "headscale_probe_preauthkey" }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "subnet_router_probe" {
  metadata {
    name      = "tailscale-subnet-router-probe"
    namespace = "headscale"
  }
  data = {
    "probe.sh" = file("${path.module}/files/subnet-router-probe.sh")
  }
}

module "probe_loop" {
  source = "../../modules/kubernetes/loop"
  tasks = {
    # Every 6 hours, per Viktor's ask.
    probe = {
      schedule = "7 */6 * * *"
      command  = "sh /scripts/probe.sh"
    }
  }
}

locals {
  tailscale_image = "ghcr.io/tailscale/tailscale:v1.106.4"
}

resource "kubernetes_deployment" "subnet_router_probe" {
  metadata {
    name      = "tailscale-subnet-router-probe"
    namespace = "headscale"
    labels    = { app = "tailscale-subnet-router-probe", tier = local.tiers.core }
  }
  spec {
    replicas = 1
    # One tailnet node at a time.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = { app = "tailscale-subnet-router-probe" }
    }
    template {
      metadata {
        labels = { app = "tailscale-subnet-router-probe" }
      }
      spec {
        priority_class_name = local.rg.class
        init_container {
          name  = module.probe_loop.init.name
          image = module.probe_loop.init.image
          args  = module.probe_loop.init.args
          volume_mount {
            name       = module.probe_loop.volume
            mount_path = module.probe_loop.mount_path
          }
        }
        # The tailscale CLI is one static binary; the probe runs it from the
        # curl image, which pushes the result.
        init_container {
          name    = "tailscale-cli"
          image   = local.tailscale_image
          command = ["cp", "/usr/local/bin/tailscale", "/tsbin/tailscale"]
          volume_mount {
            name       = "tsbin"
            mount_path = "/tsbin"
          }
          # cp writes the ~35 MB binary into the emptyDir, and on cgroup v2
          # the dirty page cache is charged to this container's memcg. At
          # 32Mi the copy was OOMKilled on the 2027-01-01 cold start, when
          # the busy disk flushed slowly (KernelOOMKiller proc=cp on
          # k8s-node5). The same fix as woodpecker-log-purge's cli init
          # container; the pod's containers already request more than 64Mi,
          # so the request costs nothing.
          resources {
            requests = { cpu = "10m", memory = "64Mi" }
            limits   = { memory = "128Mi" }
          }
        }
        container {
          name  = "tailscaled"
          image = local.tailscale_image
          command = [
            "tailscaled", "--tun=userspace-networking",
            "--outbound-http-proxy-listen=127.0.0.1:1055",
            "--statedir=/var/lib/tailscale",
            "--socket=/var/run/tailscale/tailscaled.sock",
          ]
          volume_mount {
            name       = "tailscale-state"
            mount_path = "/var/lib/tailscale"
          }
          volume_mount {
            name       = "tailscale-run"
            mount_path = "/var/run/tailscale"
          }
          resources {
            requests = { cpu = "10m", memory = "64Mi" }
            limits   = { memory = "128Mi" }
          }
        }
        container {
          name    = module.probe_loop.container_name
          image   = "docker.io/curlimages/curl:8.24.0"
          command = module.probe_loop.command
          # `tailscale up` changes prefs, which tailscaled allows only to root.
          security_context {
            run_as_user = 0
          }
          port {
            name           = module.probe_loop.port.name
            container_port = module.probe_loop.port.number
          }
          env {
            name = "TS_AUTHKEY"
            value_from {
              secret_key_ref {
                name = "headscale-probe-preauthkey"
                key  = "TS_AUTHKEY"
              }
            }
          }
          volume_mount {
            name       = module.probe_loop.volume
            mount_path = module.probe_loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "tsbin"
            mount_path = "/tsbin"
            read_only  = true
          }
          volume_mount {
            name       = "tailscale-run"
            mount_path = "/var/run/tailscale"
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "48Mi" }
            limits   = { memory = "96Mi" }
          }
        }
        volume {
          name = module.probe_loop.volume
          empty_dir {}
        }
        volume {
          name = "tsbin"
          empty_dir {}
        }
        volume {
          name = "tailscale-state"
          empty_dir {}
        }
        volume {
          name = "tailscale-run"
          empty_dir {}
        }
        volume {
          name = "scripts"
          config_map {
            name = kubernetes_config_map.subnet_router_probe.metadata[0].name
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
  depends_on = [kubernetes_manifest.probe_preauthkey_secret]
}
