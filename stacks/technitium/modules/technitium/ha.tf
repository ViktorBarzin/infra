# =============================================================================
# Technitium DNS — High Availability (Primary-Secondary)
# =============================================================================
#
# Secondary DNS instance replicates zones from primary via AXFR.
# Both pods share the `dns-server=true` label so the DNS LoadBalancer
# in main.tf routes queries to whichever pod is healthy.

resource "kubernetes_persistent_volume_claim" "secondary_config_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "technitium-secondary-config-encrypted"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

# Primary-only service for zone transfers (AXFR) and API access
resource "kubernetes_service" "technitium_primary" {
  metadata {
    name      = "technitium-primary"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium"
    }
  }

  spec {
    selector = {
      app = "technitium"
    }
    port {
      name     = "dns-tcp"
      port     = 53
      protocol = "TCP"
    }
    port {
      name     = "dns-udp"
      port     = 53
      protocol = "UDP"
    }
    port {
      name     = "api"
      port     = 5380
      protocol = "TCP"
    }
  }
}

# Secondary DNS deployment — zone-transfer replica
resource "kubernetes_deployment" "technitium_secondary" {
  metadata {
    name      = "technitium-secondary"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      app  = "technitium-secondary"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "technitium-secondary"
      }
    }
    template {
      metadata {
        labels = {
          app          = "technitium-secondary"
          "dns-server" = "true"
        }
      }
      spec {
        affinity {
          pod_anti_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "dns-server"
                  operator = "In"
                  values   = ["true"]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }
        container {
          image = "technitium/dns-server:15.6.2"
          name  = "technitium"
          env {
            name = "DNS_SERVER_ADMIN_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                key  = "TECH_PASS"
              }
            }
          }
          env {
            name  = "DNS_SERVER_ENABLE_BLOCKING"
            value = "true"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "512Mi"
            }
            limits = {
              memory = "1Gi" # 512Mi until 2026-11-04; block lists (blocking_sync.tf) take the primary to ~420 MB
            }
          }
          port {
            container_port = 5380
          }
          port {
            container_port = 53
          }
          port {
            container_port = 80
          }
          liveness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
          readiness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 5
            period_seconds        = 5
          }
          volume_mount {
            mount_path = "/etc/dns"
            name       = "nfs-config"
          }
        }
        volume {
          name = "nfs-config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.secondary_config_encrypted.metadata[0].name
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
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

# Secondary web service — internal only, used by setup Job
resource "kubernetes_service" "technitium_secondary_web" {
  metadata {
    name      = "technitium-secondary-web"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium-secondary"
    }
  }

  spec {
    selector = {
      app = "technitium-secondary"
    }
    port {
      name     = "api"
      port     = 5380
      protocol = "TCP"
    }
  }
}

# Tertiary DNS deployment — another zone-transfer replica for ETP=Local coverage
resource "kubernetes_persistent_volume_claim" "tertiary_config_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "technitium-tertiary-config-encrypted"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "technitium_tertiary" {
  metadata {
    name      = "technitium-tertiary"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      app  = "technitium-tertiary"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "technitium-tertiary"
      }
    }
    template {
      metadata {
        labels = {
          app          = "technitium-tertiary"
          "dns-server" = "true"
        }
      }
      spec {
        affinity {
          pod_anti_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "dns-server"
                  operator = "In"
                  values   = ["true"]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }
        container {
          image = "technitium/dns-server:15.6.2"
          name  = "technitium"
          env {
            name = "DNS_SERVER_ADMIN_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                key  = "TECH_PASS"
              }
            }
          }
          env {
            name  = "DNS_SERVER_ENABLE_BLOCKING"
            value = "true"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "512Mi"
            }
            limits = {
              memory = "1Gi" # 512Mi until 2026-11-04; block lists (blocking_sync.tf) take the primary to ~420 MB
            }
          }
          port {
            container_port = 5380
          }
          port {
            container_port = 53
          }
          port {
            container_port = 80
          }
          liveness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
          readiness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 5
            period_seconds        = 5
          }
          volume_mount {
            mount_path = "/etc/dns"
            name       = "config"
          }
        }
        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.tertiary_config_encrypted.metadata[0].name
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
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

resource "kubernetes_service" "technitium_tertiary_web" {
  metadata {
    name      = "technitium-tertiary-web"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium-tertiary"
    }
  }

  spec {
    selector = {
      app = "technitium-tertiary"
    }
    port {
      name     = "api"
      port     = 5380
      protocol = "TCP"
    }
  }
}

# One DNS ClusterIP per replica. The primary sends NOTIFY to these two
# addresses (technitium-zone-sync sets them as each zone's notifyNameServers),
# so a change reaches the replicas in seconds and a replica pod restart does
# not change the target. The blackbox SOA probe (stacks/monitoring, job
# technitium-soa) also queries each instance through them.
resource "kubernetes_service" "technitium_replica_dns" {
  for_each = toset(["secondary", "tertiary"])
  metadata {
    name      = "technitium-${each.key}-dns"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium-${each.key}"
    }
  }

  spec {
    selector = {
      app = "technitium-${each.key}"
    }
    port {
      name     = "dns-tcp"
      port     = 53
      protocol = "TCP"
    }
    port {
      name     = "dns-udp"
      port     = 53
      protocol = "UDP"
    }
  }
}

# PodDisruptionBudget — keep at least 2 DNS pods running during voluntary disruptions
resource "kubernetes_pod_disruption_budget_v1" "technitium_dns" {
  metadata {
    name      = "technitium-dns"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    min_available = "2"
    selector {
      match_labels = {
        "dns-server" = "true"
      }
    }
  }
}

# SOA timers technitium-zone-sync keeps on viktorbarzin.me (seconds). The other
# zones already run Technitium's defaults (900/300/900). viktorbarzin.me had
# refresh and retry at 1 day, so with NOTIFY broken a replica could lag the
# primary by a day; the */30 resync below hid most of that.
locals {
  zone_sync_soa = {
    SOA_ZONE    = "viktorbarzin.me"
    SOA_REFRESH = "300"
    SOA_RETRY   = "60"
    # Negative-cache TTL, 7200 until 2026-11-14: a lookup made before a record
    # existed kept answering NXDOMAIN for up to 2 h (1 h at OPNsense Unbound,
    # whose default cache-max-negative-ttl is 3600 s). CoreDNS caps at 300 s.
    SOA_MINIMUM = "300"
  }
}

# Zone sync CronJob — replicates all primary zones to secondary/tertiary
# Runs every 30 minutes. Idempotent: skips zones that already exist on replicas.
# It also keeps NOTIFY working (primary zones notify the two replica DNS
# Services, replicas accept NOTIFY from the pod network) and the SOA timers
# in local.zone_sync_soa, so a change reaches the replicas in seconds and the
# resync here is only a backstop.
# Type-aware: Primary -> Secondary, Forwarder -> SecondaryForwarder (infra#169);
# a replica zone of the wrong type is deleted and recreated.
resource "kubernetes_cron_job_v1" "technitium_zone_sync" {
  metadata {
    name      = "technitium-zone-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "*/30 * * * *"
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
            restart_policy = "OnFailure"
            container {
              name  = "zone-sync"
              image = "curlimages/curl:latest"
              command = ["/bin/sh", "-c", <<-SCRIPT
                set -e
                PRIMARY="http://technitium-primary.technitium.svc.cluster.local:5380"
                REPLICAS="http://technitium-secondary-web.technitium.svc.cluster.local:5380 http://technitium-tertiary-web.technitium.svc.cluster.local:5380"
                PUSHGW="http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/technitium-zone-sync"

                # Track overall status — non-zero if any zone fails to create
                OVERALL_STATUS=0
                FAIL_COUNT=0
                SYNCED=0

                # Login to primary
                P_TOKEN=$(curl -sf "$PRIMARY/api/user/login?user=$TECH_USER&pass=$TECH_PASS" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
                if [ -z "$P_TOKEN" ]; then echo "ERROR: Cannot login to primary"; OVERALL_STATUS=1; fi

                if [ "$OVERALL_STATUS" -eq 0 ]; then
                  # Get zones from primary (excluding default zones that don't need replication)
                  # "<zone> <type>" per line. The zone's type decides what the replica
                  # holds (the case statement below), so it is read alongside the name.
                  zones_with_types() {
                    tr ',' '\n' | awk -F'"' '/"name":"/ { for (i = 1; i < NF; i++) if ($i == "name") n = $(i + 2) } /"type":"/ { for (i = 1; i < NF; i++) if ($i == "type") print n, $(i + 2) }'
                  }
                  curl -sf "$PRIMARY/api/zones/list?token=$P_TOKEN" | zones_with_types | \
                    grep -v -E '^(localhost|0\.in-addr\.arpa|127\.in-addr\.arpa|255\.in-addr\.arpa|1\.0\.0.*ip6\.arpa) ' > /tmp/primary_zone_types.txt
                  cut -d' ' -f1 /tmp/primary_zone_types.txt > /tmp/primary_zones.txt
                  PRIMARY_COUNT=$(wc -l < /tmp/primary_zones.txt)
                  echo "Primary has $PRIMARY_COUNT zones to replicate"

                  # Enable zone transfers on primary for all zones, and make it
                  # NOTIFY both replicas on every change. Before 2026-11-14 no
                  # NOTIFY reached a replica: viktorbarzin.me had notify=None,
                  # and the other zones notified their NS hosts (the primary
                  # pod's first-start name), which resolve to nothing. Replicas
                  # then caught up only on the resync below or the SOA refresh
                  # (1 day for viktorbarzin.me).
                  while read -r zone ptype; do
                    case "$ptype" in
                      Primary|Forwarder) NOTIFY_OPTS="&notify=SpecifiedNameServers&notifyNameServers=$NOTIFY_TARGETS" ;;
                      *) NOTIFY_OPTS="" ;;
                    esac
                    RESP=$(curl -sf "$PRIMARY/api/zones/options/set?token=$P_TOKEN&zone=$zone&zoneTransfer=Allow$NOTIFY_OPTS" || echo '{"status":"error"}')
                    echo "$RESP" | grep -q '"status":"ok"' || { echo "ERROR: zone options on primary for $zone: $RESP"; OVERALL_STATUS=1; }
                  done < /tmp/primary_zone_types.txt

                  # SOA timers for $SOA_ZONE. refresh/retry are how often a
                  # replica checks the primary when a NOTIFY is lost; minimum
                  # is how long a resolver caches a NXDOMAIN. Updated only when
                  # they differ: an SOA write bumps the serial, which Technitium
                  # does itself (serial+1, or the date scheme if it is on), so
                  # the serial never goes backwards.
                  SOA_JSON=$(curl -sf "$PRIMARY/api/zones/records/get?token=$P_TOKEN&zone=$SOA_ZONE&domain=$SOA_ZONE" | tr -d ' \n' | grep -o '"type":"SOA","ttl":[0-9]*,[^}]*}' || true)
                  soa_field() { echo "$SOA_JSON" | sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p"; }
                  if [ -z "$SOA_JSON" ]; then
                    echo "ERROR: cannot read the SOA of $SOA_ZONE"; OVERALL_STATUS=1
                  elif [ "$(soa_field refresh)" = "$SOA_REFRESH" ] && [ "$(soa_field retry)" = "$SOA_RETRY" ] && [ "$(soa_field minimum)" = "$SOA_MINIMUM" ]; then
                    echo "SOA timers of $SOA_ZONE ok ($SOA_REFRESH/$SOA_RETRY/$SOA_MINIMUM)"
                  else
                    RESP=$(curl -sf -G "$PRIMARY/api/zones/records/update" --data-urlencode "token=$P_TOKEN" \
                      --data-urlencode "zone=$SOA_ZONE" --data-urlencode "domain=$SOA_ZONE" --data-urlencode "type=SOA" \
                      --data-urlencode "ttl=$(soa_field ttl)" \
                      --data-urlencode "primaryNameServer=$(soa_field primaryNameServer)" \
                      --data-urlencode "responsiblePerson=$(soa_field responsiblePerson)" \
                      --data-urlencode "serial=$(soa_field serial)" \
                      --data-urlencode "refresh=$SOA_REFRESH" --data-urlencode "retry=$SOA_RETRY" \
                      --data-urlencode "expire=$(soa_field expire)" --data-urlencode "minimum=$SOA_MINIMUM" \
                      --data-urlencode "useSerialDateScheme=$(soa_field useSerialDateScheme)" || echo '{"status":"error"}')
                    if echo "$RESP" | grep -q '"status":"ok"'; then
                      echo "SET: SOA timers of $SOA_ZONE to $SOA_REFRESH/$SOA_RETRY/$SOA_MINIMUM"
                    else
                      echo "ERROR: SOA update of $SOA_ZONE: $RESP"; OVERALL_STATUS=1
                    fi
                  fi

                  # Sync to each replica
                  for REPLICA in $REPLICAS; do
                    R_NAME=$(echo "$REPLICA" | sed 's|http://||; s|-web.*||')
                    R_TOKEN=$(curl -sf "$REPLICA/api/user/login?user=$TECH_USER&pass=$TECH_PASS" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
                    if [ -z "$R_TOKEN" ]; then
                      echo "ERROR: Cannot login to $REPLICA"
                      OVERALL_STATUS=1
                      FAIL_COUNT=$((FAIL_COUNT + 1))
                      # Push replica zone_count=0 so divergence alert fires
                      printf 'technitium_zone_count{instance="%s"} 0\n' "$R_NAME" | \
                        curl -sf --data-binary @- "$PUSHGW/instance/$R_NAME" || true
                      continue
                    fi

                    # Accept NOTIFY from the primary pod. A replica checks a
                    # NOTIFY's source address against the zone's primary
                    # addresses (the technitium-primary ClusterIP), but the
                    # primary sends from its pod IP, so without this network
                    # the replica refuses every NOTIFY. Written only on change.
                    CUR_NOTIFY=$(curl -sf "$REPLICA/api/settings/get?token=$R_TOKEN" | tr -d ' \n' | sed -n 's/.*"notifyAllowedNetworks":\[\([^]]*\)\].*/\1/p')
                    if [ "$CUR_NOTIFY" != "\"$NOTIFY_ALLOWED\"" ]; then
                      RESP=$(curl -sf "$REPLICA/api/settings/set?token=$R_TOKEN&notifyAllowedNetworks=$NOTIFY_ALLOWED" || echo '{"status":"error"}')
                      if echo "$RESP" | grep -q '"status":"ok"'; then
                        echo "SET: notifyAllowedNetworks=$NOTIFY_ALLOWED on $REPLICA (was [$CUR_NOTIFY])"
                      else
                        echo "ERROR: notifyAllowedNetworks on $REPLICA: $RESP"; OVERALL_STATUS=1
                      fi
                    fi

                    # Get existing zones on this replica
                    curl -sf "$REPLICA/api/zones/list?token=$R_TOKEN" | zones_with_types > /tmp/replica_zone_types.txt
                    cut -d' ' -f1 /tmp/replica_zone_types.txt > /tmp/replica_zones.txt
                    REPLICA_COUNT=$(wc -l < /tmp/replica_zones.txt)

                    while read -r zone ptype; do
                      # What the replica holds for a zone of this type on the primary.
                      # A Forwarder zone MUST become SecondaryForwarder: as a plain
                      # Secondary the replica is authoritative for a zone that has
                      # only SOA + FWD records, so it answers NXDOMAIN for every
                      # name under it. That took out all of *.ntp.org (the zone
                      # Technitium auto-creates to skip DNSSEC for NTP) on both
                      # replicas, infra#169.
                      case "$ptype" in
                        Primary|Secondary) want=Secondary ;;
                        Forwarder|SecondaryForwarder) want=SecondaryForwarder ;;
                        *) echo "SKIP: $zone has type $ptype on the primary, not replicated"; continue ;;
                      esac
                      have=$(awk -v z="$zone" '$1 == z { print $2 }' /tmp/replica_zone_types.txt)
                      if [ -n "$have" ] && [ "$have" != "$want" ]; then
                        # Wrong type from an earlier sync: drop it so it is recreated below.
                        echo "FIX: $zone is $have on $REPLICA, recreating as $want"
                        curl -sf "$REPLICA/api/zones/delete?token=$R_TOKEN&zone=$zone" > /dev/null || true
                        have=""
                      fi
                      if [ -n "$have" ]; then
                        # Zone exists — reconcile primaryNameServerAddresses to the
                        # stable FQDN before resync. Without this, a zone created
                        # against an old pod IP (pre-service-ClusterIP era) stays
                        # pinned to that dead IP forever and zone transfers fail
                        # silently. Idempotent — Technitium accepts identical values.
                        curl -sf "$REPLICA/api/zones/options/set?token=$R_TOKEN&zone=$zone&primaryNameServerAddresses=$PRIMARY_HOST" > /dev/null || true
                        curl -sf "$REPLICA/api/zones/resync?token=$R_TOKEN&zone=$zone" > /dev/null || true
                      else
                        # New zone — create as $want and validate response
                        echo "NEW: Creating $zone ($want) on $REPLICA"
                        RESP=$(curl -sf "$REPLICA/api/zones/create?token=$R_TOKEN&zone=$zone&type=$want&primaryNameServerAddresses=$PRIMARY_HOST" || echo '{"status":"error"}')
                        if echo "$RESP" | grep -q '"status":"ok"'; then
                          SYNCED=$((SYNCED + 1))
                        else
                          echo "ERROR: Failed to create $zone on $REPLICA: $RESP"
                          OVERALL_STATUS=1
                          FAIL_COUNT=$((FAIL_COUNT + 1))
                        fi
                      fi
                    done < /tmp/primary_zone_types.txt

                    # Push per-replica zone count
                    printf 'technitium_zone_count{instance="%s"} %s\n' "$R_NAME" "$REPLICA_COUNT" | \
                      curl -sf --data-binary @- "$PUSHGW/instance/$R_NAME" || true
                  done

                  # Push primary zone count
                  printf 'technitium_zone_count{instance="primary"} %s\n' "$PRIMARY_COUNT" | \
                    curl -sf --data-binary @- "$PUSHGW/instance/primary" || true
                fi

                # Push overall status (0=ok, 1=fail) + last-run timestamp
                cat <<METRICS | curl -sf --data-binary @- "$PUSHGW" || true
                # HELP technitium_zone_sync_status Zone sync job status (0=ok, 1=a zone, NOTIFY or SOA step failed)
                # TYPE technitium_zone_sync_status gauge
                technitium_zone_sync_status $OVERALL_STATUS
                # HELP technitium_zone_sync_failures Zones that failed to create this run
                # TYPE technitium_zone_sync_failures gauge
                technitium_zone_sync_failures $FAIL_COUNT
                # HELP technitium_zone_sync_last_run Timestamp of last zone-sync run
                # TYPE technitium_zone_sync_last_run gauge
                technitium_zone_sync_last_run $(date +%s)
                METRICS

                echo "Zone sync complete. $SYNCED new zone(s) created. $FAIL_COUNT failures. status=$OVERALL_STATUS"
                exit $OVERALL_STATUS
              SCRIPT
              ]
              env {
                name = "TECH_USER"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_USER"
                  }
                }
              }
              env {
                name = "TECH_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_PASS"
                  }
                }
              }
              env {
                # Service ClusterIP — Terraform tracks it on every apply, and the
                # reconcile loop below re-applies it to every existing zone on
                # every run (*/30m), so any drift (e.g. service recreate → new
                # ClusterIP, or historical pod-IP values still pinned on replicas)
                # self-heals within a sync cycle. Hostname form was tried but
                # Technitium's own resolver doesn't forward svc.cluster.local,
                # so `primaryNameServerAddresses` must be a literal IP.
                name  = "PRIMARY_HOST"
                value = kubernetes_service.technitium_primary.spec[0].cluster_ip
              }
              env {
                # Literal IPs for the same reason: Technitium takes only
                # addresses in notifyNameServers.
                name  = "NOTIFY_TARGETS"
                value = join(",", [for s in kubernetes_service.technitium_replica_dns : s.spec[0].cluster_ip])
              }
              env {
                # The pod network (dynamic_updates.tf): the primary's NOTIFY
                # comes from its pod IP.
                name  = "NOTIFY_ALLOWED"
                value = local.pod_cidr
              }
              dynamic "env" {
                for_each = local.zone_sync_soa
                content {
                  name  = env.key
                  value = env.value
                }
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
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}
