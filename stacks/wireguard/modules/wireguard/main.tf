variable "tls_secret_name" {}
variable "tier" { type = string }

resource "kubernetes_namespace" "wireguard" {
  metadata {
    name = "wireguard"
    labels = {
      tier = var.tier
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# The interface config and the firewall script carry the private key and the
# peer preshared keys, so ESO copies them from Vault into a Secret.
#
# wg0.conf and setup-firewall.sh both come from Vault (secret/platform), so
# their contents are invisible here. Two constraints live in that blob and are
# easy to undo by accident:
#
#   MTU  — wg0 must stay at or below 1390. Calico runs VXLAN CrossSubnet, so
#          the pod eth0 is 1450, and WireGuard adds 60 bytes of its own. At
#          the old value of 1500 a full-size packet became 1560 on a 1450
#          link, so handshakes and pings worked while bulk transfers stalled.
#   MSS  — setup-firewall.sh clamps TCP MSS to the path MTU for the same
#          reason, covering clients that pick their own oversized MTU.
#   Keepalive — every peer carries PersistentKeepalive = 25. Roaming peers
#          sit behind carrier NAT that rebinds its mapping within a couple
#          of minutes of silence, after which replies land on a dead port.
#          This narrows that window; it does not close it, because the
#          server can only refresh a mapping that still exists. Clients
#          behind NAT still want their own keepalive.
#
# Peer AllowedIPs must also stay unique. Two peers claiming one address is
# accepted silently and the last one loaded wins, which strands the other.
resource "kubernetes_manifest" "wg_0_conf" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wg0-conf"
      namespace = kubernetes_namespace.wireguard.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "wg0-conf"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          metadata = {
            labels = {
              app = "wireguard"
            }
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            "setup-firewall.sh" = "{{ .firewall_sh }}"
            # extra/clients.conf holds static peers kept in git (empty today).
            "wg0.conf" = "{{ .wg0_conf }}${file("${path.module}/extra/clients.conf")}"
          }
        }
      }
      data = [
        { secretKey = "wg0_conf", remoteRef = { key = "platform", property = "wireguard_wg_0_conf" } },
        { secretKey = "firewall_sh", remoteRef = { key = "platform", property = "wireguard_firewall_sh" } },
      ]
    }
  }
}

# The interface private key, from Vault (secret/platform wireguard_wg_0_key).
# If the private key changes, the public key in wg-ui-config must be updated
# by hand.
resource "kubernetes_manifest" "wg_0_key" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wg0-key"
      namespace = kubernetes_namespace.wireguard.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "wg0-key"
        creationPolicy = "Owner"
        template = {
          # The type of a Secret cannot change, and the Secret that
          # Terraform created has the type "generic".
          type          = "generic"
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            "wg0.key"      = "{{ .key }}"
            "wg-ui-config" = "{\"PrivateKey\": \"{{ .key }}\",\"PublicKey\": \"3OeDa6Z3Z6vPVxn/WKJujYL7DoDYPPpI5W+2glUYLHU=\",\"Users\": {}}"
          }
        }
      }
      data = [
        { secretKey = "key", remoteRef = { key = "platform", property = "wireguard_wg_0_key" } },
      ]
    }
  }
}


resource "kubernetes_deployment" "wireguard" {
  metadata {
    name      = "wireguard"
    namespace = kubernetes_namespace.wireguard.metadata[0].name
    labels = {
      app  = "wireguard"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      rolling_update {
        max_surge       = "2"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = {
        app = "wireguard"
      }
    }
    template {
      metadata {
        labels = {
          app = "wireguard"
        }
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9586"
        }
      }
      spec {
        init_container {
          name    = "sysctl-setup"
          image   = "busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
          command = ["/bin/sh", "-c", "echo 1 > /proc/sys/net/ipv4/ip_forward"]

          security_context {
            privileged = true
          }
        }
        container {
          # sclevine/wg publishes only :latest, so both containers pin
          # latest@digest: immutable, and Renovate bumps the digest.
          image = "sclevine/wg:latest@sha256:52af4627e6cd0fb11ee47ad3a8e3e35a5909391d872594371561abfad51364c4"
          name  = "wireguard"
          lifecycle {
            post_start {
              # Switch the container's `iptables` symlink to iptables-nft
              # before running wg-quick. The Debian-based sclevine/wg image
              # defaults to iptables-legacy, which talks to the kernel's
              # xt-tables interface. K8s nodes initialize their nat table
              # via nftables (kernel `nf_tables`), so iptables-legacy in the
              # container fails the wg0.conf PostUp MASQUERADE with:
              #     can't initialize iptables table `nat': Table does not
              #     exist (do you need to insmod?)
              # Reproduced inside the live pod's namespaces 2026-05-17. The
              # `update-alternatives` call points iptables/ip6tables at the
              # `-nft` binaries so the same wg0.conf PostUp/PostDown writes
              # to the nftables-backed nat table calico already set up.
              exec {
                command = ["sh", "-c", "update-alternatives --set iptables /usr/sbin/iptables-nft >/dev/null && update-alternatives --set ip6tables /usr/sbin/ip6tables-nft >/dev/null && exec wg-quick up wg0"]
              }
            }
            pre_stop {
              exec {
                command = ["wg-quick", "down", "wg0"]
              }
            }
          }
          command = ["tail", "-f", "/dev/null"]
          port {
            container_port = 51820
            protocol       = "UDP"
          }
          volume_mount {
            name       = "wg0-key"
            mount_path = "/etc/wireguard/wg0.key"
            sub_path   = "wg0.key"
          }
          volume_mount {
            name       = "wg0-conf"
            mount_path = "/etc/wireguard/wg0.conf"
            sub_path   = "wg0.conf"
          }
          volume_mount {
            name       = "wg0-conf"
            mount_path = "/etc/wireguard/setup-firewall.sh"
            sub_path   = "setup-firewall.sh"
          }
          security_context {
            capabilities {
              add = ["NET_ADMIN", "SYS_MODULE"]
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        # Reconciles portal-registered roaming peers onto the live wg0. The
        # vpn-portal (secret/vpn-portal wg_peers) registers only client PUBLIC
        # keys (client-side keygen) plus a server-minted preshared key; the
        # ExternalSecret renders them to peers.txt ("<pubkey> <ip/32> [psk]"
        # per line). This loop `wg set`s each (add/update) and removes peers it
        # previously managed but that are no longer desired (rotate/revoke).
        #
        # The PSK (post-quantum review, 2026-12) goes to `wg set` as a file on
        # the wg-psk tmpfs, mode 600, deleted straight after. It never appears
        # in argv or in a log line: wg quotes a key it cannot parse, so a
        # malformed one is skipped before wg sees it, and wg's own error text
        # is filtered. A peer with no PSK gets `preshared-key /dev/null`, which
        # clears any key, so the live peer always matches peers.txt. A device
        # registered before PSKs keeps working until its owner downloads a new
        # config.
        #
        # It only ever REMOVES pubkeys it added itself, so a static peer in
        # wg0.conf is never deleted. That invariant is about pubkeys and says
        # nothing about ADDRESSES, which is how 2026-08-30 happened: `wg set
        # <pk> allowed-ips <ip>` TRANSFERS a prefix off whoever holds it, rc=0
        # and silent, and removing the thief afterwards frees the prefix rather
        # than returning it. Two static peers were stripped that way, a month
        # apart, and nothing reported either. The portal now allocates from its
        # own 10.3.5.0/24, and the ownership check below is the backstop.
        container {
          name  = "wg-peer-sync"
          image = "sclevine/wg:latest@sha256:52af4627e6cd0fb11ee47ad3a8e3e35a5909391d872594371561abfad51364c4"
          command = ["/bin/sh", "-c", <<-EOT
            set -u
            umask 077
            STATE=/run/wg-managed/managed.list
            DESIRED=/etc/wg-peers/peers.txt
            PSK_DIR=/run/wg-psk
            # The emptyDir outlives a container restart, so keep what we
            # managed. Truncating discarded it and orphaned any peer revoked
            # while the container was down - it would never be removed.
            mkdir -p /run/wg-managed; [ -f "$STATE" ] || : > "$STATE"
            while true; do
              if wg show wg0 >/dev/null 2>&1; then
                # Absent secret means "no portal peers", not "skip the loop".
                # Gating removals on the file existing froze revocation.
                [ -f "$DESIRED" ] || : > /tmp/empty-desired
                src="$DESIRED"; [ -f "$DESIRED" ] || src=/tmp/empty-desired
                while read -r pk ip psk; do
                  [ -z "$pk" ] && continue
                  # A blank address would wipe that peer's allowed-ips.
                  [ -z "$ip" ] && echo "SKIP $pk: no address" && continue
                  # Refuse to take a prefix from a peer we do not manage. wg
                  # show puts every prefix of a peer on one line, so scan all
                  # fields - today each peer has exactly one, and wg0.conf
                  # already carries a commented-out second prefix waiting to
                  # break a $2-only check.
                  owner=$(wg show wg0 allowed-ips | awk -v a="$ip" '{for(i=2;i<=NF;i++) if($i==a) print $1}')
                  if [ -n "$owner" ] && [ "$owner" != "$pk" ] && ! grep -qxF "$owner" "$STATE"; then
                    echo "REFUSING $ip for $pk: held by unmanaged peer $owner"
                    continue
                  fi
                  pskf=/dev/null
                  if [ -n "$psk" ]; then
                    if ! printf '%s' "$psk" | grep -qxE '[A-Za-z0-9+/]{43}='; then
                      echo "SKIP $pk: malformed preshared key"
                      continue
                    fi
                    pskf=$(mktemp "$PSK_DIR/psk.XXXXXX")
                    printf '%s\n' "$psk" > "$pskf"
                  fi
                  if ! err=$(wg set wg0 peer "$pk" preshared-key "$pskf" allowed-ips "$ip" 2>&1); then
                    [ -n "$psk" ] && err=$(printf '%s\n' "$err" | grep -vF -- "$psk")
                    echo "wg set failed for $pk $ip: $err"
                  fi
                  [ "$pskf" = /dev/null ] || rm -f "$pskf"
                done < "$src"
                desired=$(awk '{print $1}' "$src" | sort -u)
                while read -r ppk; do
                  [ -z "$ppk" ] && continue
                  if ! echo "$desired" | grep -qx "$ppk"; then
                    echo "REMOVING $ppk (no longer desired)"
                    wg set wg0 peer "$ppk" remove || echo "wg remove failed: $ppk"
                  fi
                done < "$STATE"
                awk '{print $1}' "$src" | sort -u > "$STATE"
              fi
              # 5s: half the pickup latency for a new device. The loop is a
              # handful of wg calls over a few peers, so the cost is noise.
              sleep 5
            done
          EOT
          ]
          volume_mount {
            name       = "wg-peers"
            mount_path = "/etc/wg-peers"
            read_only  = true
          }
          volume_mount {
            name       = "wg-managed"
            mount_path = "/run/wg-managed"
          }
          volume_mount {
            name       = "wg-psk"
            mount_path = "/run/wg-psk"
          }
          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
        }

        container {
          name  = "prometheus-exporter"
          image = "mindflavor/prometheus-wireguard-exporter:3.6.6"
          # No -v. Verbose mode logs the raw `wg show all dump`, which holds
          # the interface private key and every peer's preshared key, and Loki
          # keeps container logs for 26 weeks.
          command = ["prometheus_wireguard_exporter", "-a", "true", "-n", "/etc/wireguard/wg0.conf"]
          volume_mount {
            name       = "wg0-conf"
            mount_path = "/etc/wireguard/wg0.conf"
            sub_path   = "wg0.conf"
          }
          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }
          port {
            container_port = 9586
            protocol       = "TCP"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
        }
        volume {
          name = "wg0-key"
          secret {
            secret_name = kubernetes_manifest.wg_0_key.manifest.spec.target.name
          }
        }
        volume {
          name = "wg0-conf"
          secret {
            secret_name = kubernetes_manifest.wg_0_conf.manifest.spec.target.name
          }
        }
        volume {
          name = "wg-peers"
          secret {
            secret_name = "vpn-portal-wg-peers"
            optional    = true
          }
        }
        volume {
          name = "wg-managed"
          empty_dir {}
        }
        # tmpfs, so a PSK written for `wg set` never reaches a node disk.
        volume {
          name = "wg-psk"
          empty_dir {
            medium     = "Memory"
            size_limit = "1Mi"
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
  lifecycle {
    # dns_config is declared explicitly above (ndots=2), so it already matches
    # what Kyverno injects — no KYVERNO_LIFECYCLE_V1 line needed here.
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# Renders the vpn-portal WireGuard peer list (secret/vpn-portal field wg_peers,
# a JSON array of {publicKey,label,address,identity,presharedKey?}) into a K8s
# secret keyed `peers.txt` = "<publicKey> <address> [presharedKey]" per line,
# consumed by the wg-peer-sync sidecar. `get` returns "" for a peer registered
# before PSKs, so its line keeps two fields. `optional`/no-peers → empty file
# → sidecar no-op.
resource "kubernetes_manifest" "wg_peers_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "vpn-portal-wg-peers"
      namespace = kubernetes_namespace.wireguard.metadata[0].name
    }
    spec = {
      # 10s, not 1m. A newly registered device is unusable until its key
      # reaches the interface, and the wait was the ExternalSecret poll plus a
      # reconcile tick - up to 90 seconds during which the portal has handed
      # out a config that cannot work and says nothing. People re-import,
      # re-register, or edit a stale file instead of waiting. One Vault read
      # every 10s for a secret with a handful of lines is not worth the
      # confusion it buys. Worst case is now ~15s.
      refreshInterval = "10s"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "vpn-portal-wg-peers"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          data = {
            "peers.txt" = "{{ range ( .wg_peers | fromJson ) }}{{ .publicKey }} {{ .address }}{{ with get . \"presharedKey\" }} {{ . }}{{ end }}\n{{ end }}"
          }
        }
      }
      data = [{
        secretKey = "wg_peers"
        remoteRef = {
          key      = "vpn-portal"
          property = "wg_peers"
        }
      }]
    }
  }
}

resource "kubernetes_service" "wireguard" {
  metadata {
    name      = "wireguard"
    namespace = kubernetes_namespace.wireguard.metadata[0].name
    annotations = {
      # Dedicated IP with ETP=Local, mirroring traefik (.203) and coturn (.205).
      # On the shared .200 the Service had to be ETP=Cluster, so kube-proxy
      # SNATed every client packet at whichever node announced .200 (node3)
      # while the pod ran elsewhere. The server then saw 10.0.20.103:<random
      # port> instead of the peer, and each reply depended on a UDP conntrack
      # entry on that other node. Idle longer than nf_conntrack_udp_timeout_
      # stream (120s) and the entry went, replies hit a dead port, and the
      # tunnel stalled until the client forced a new handshake.
      "metallb.io/loadBalancerIPs" = "10.0.20.207"
    }
    labels = {
      "app" = "wireguard"
    }
  }

  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Local"
    selector = {
      app = "wireguard"
    }
    port {
      port     = "51820"
      protocol = "UDP"
    }
  }
}


resource "kubernetes_service" "wireguard_exporter" {
  metadata {
    name      = "wireguard-exporter"
    namespace = kubernetes_namespace.wireguard.metadata[0].name
    labels = {
      "app" = "wireguard-exporter"
    }
  }

  spec {
    selector = {
      app = "wireguard"
    }
    port {
      port        = "9102"
      target_port = "9586"
    }
  }
}
