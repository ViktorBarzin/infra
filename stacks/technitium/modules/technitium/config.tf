# Technitium configuration that neither AXFR nor the catalog carries.
#
# Replication is Technitium's catalog zone (RFC 9432): the primary keeps the
# Catalog zone local.catalog_zone, and every Primary and Forwarder zone is a
# member of it. Each replica holds a Secondary Catalog zone of the same name,
# which creates the copies by type (a Primary zone becomes a Secondary, a
# Forwarder such as Technitium's own ntp.org a SecondaryForwarder; infra#169),
# deletes them when the primary deletes the zone, and points them at the
# primary. Member zones take their zone transfer and NOTIFY settings from the
# Catalog zone, so one NOTIFY list reaches both replicas for every zone. The
# technitium-zone-sync CronJob did this every 30 minutes until 2026-12-28.
#
# A new zone replicates only as a catalog member: create it with the API's
# `catalog` parameter (or pick the catalog in the web UI). The Job below also
# adds every Primary and Forwarder zone it finds on the primary to the catalog.
#
# The rest is per-instance settings that live on each instance's config volume:
# TSIG keys, update policies, the replicas' notifyAllowedNetworks, the Secondary
# Catalog zone, the viktorbarzin.me SOA timers and apex NS, static records and
# empty reverse zones. The technitium-config Job sets them on all three
# instances (files/technitium-config/technitium_config.py, which reads first
# and writes only on a difference). Its name carries a hash of its inputs, so
# it runs during an apply only when one of them changed:
#   - the script or local.technitium_config (records, zones, keys, policies,
#     the Service ClusterIPs, the live Traefik LB IP);
#   - the external-dns TSIG key;
#   - the UID of an instance's config volume, so a rebuilt volume is set up
#     again in the same apply.
# Nothing runs on a timer. To run it again by hand (a Kea or internal-view key
# rotated in Vault, a zone restored by hand): delete the Job and apply the
# stack, docs/runbooks/technitium-apply.md. A failed run fails the apply.
# Until 2026-12-28 three CronJobs did this hourly: technitium-static-records,
# technitium-lan-anchor-sync and technitium-dynamic-updates.

locals {
  # Under .invalid (RFC 6761) so the name can never collide with a real zone.
  catalog_zone = "catalog.invalid"

  technitium_config = {
    catalog = local.catalog_zone
    primary = {
      name = "primary"
      url  = "http://technitium-primary.technitium.svc.cluster.local:5380"
      # The replicas transfer from this address. A literal IP: Technitium's
      # own resolver does not know svc.cluster.local.
      address = kubernetes_service.technitium_primary.spec[0].cluster_ip
    }
    replicas = [for r in ["secondary", "tertiary"] : {
      name = r
      url  = "http://technitium-${r}-web.technitium.svc.cluster.local:5380"
    }]
    # The two replica DNS Services (ha.tf), so a replica pod restart does not
    # change the NOTIFY target. Technitium takes only addresses here.
    notify_targets = [for s in kubernetes_service.technitium_replica_dns : s.spec[0].cluster_ip]
    pod_cidr       = local.pod_cidr
    kea_sources    = local.kea_update_sources
    tsig_keys = {
      "kea-ddns"      = "TSIG_KEA_DDNS"
      "external-dns"  = "TSIG_EXTERNAL_DNS"
      "internal-view" = "TSIG_INTERNAL_VIEW"
    }
    update_zones = local.dynamic_update_zones
    # viktorbarzin.me had refresh and retry at 1 day, so with NOTIFY broken a
    # replica could lag the primary by a day. refresh/retry are how often a
    # replica checks the primary when a NOTIFY is lost. minimum is the
    # negative-cache TTL, 7200 until 2026-11-14: a lookup made before a record
    # existed kept answering NXDOMAIN for up to 2 h (1 h at OPNsense Unbound,
    # whose default cache-max-negative-ttl is 3600 s). The other zones keep
    # Technitium's defaults (900/300/900).
    soa = { zone = "viktorbarzin.me", refresh = 300, retry = 60, minimum = 300 }
    # internal-view-sync reads viktorbarzin.me by AXFR, and dnspython rejects
    # a transferred zone without enabled NS records at its apex. They had been
    # disabled by hand from 2024-12-14 to 2026-10-14.
    apex_ns     = { zone = "viktorbarzin.me", names = ["ns1.viktorbarzin.me", "ns2.viktorbarzin.me"] }
    a_records   = [for name, ip in local.static_lan_a_records : { zone = "viktorbarzin.lan", name = name, ip = ip }]
    ptr_records = local.static_ptr_records
    empty_zones = local.empty_reverse_zones
  }
}

resource "kubernetes_config_map" "technitium_config" {
  metadata {
    name      = "technitium-config"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  data = {
    "technitium_config.py" = file("${path.module}/files/technitium-config/technitium_config.py")
    "config.json"          = jsonencode(local.technitium_config)
  }
}

resource "kubernetes_job" "technitium_config" {
  metadata {
    name = "technitium-config-${substr(sha256(join("\n", [
      kubernetes_config_map.technitium_config.data["technitium_config.py"],
      kubernetes_config_map.technitium_config.data["config.json"],
      random_id.external_dns_tsig.id,
      kubernetes_persistent_volume_claim.primary_config_encrypted.metadata[0].uid,
      kubernetes_persistent_volume_claim.secondary_config_encrypted.metadata[0].uid,
      kubernetes_persistent_volume_claim.tertiary_config_encrypted.metadata[0].uid,
    ])), 0, 10)}"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      app = "technitium-config"
    }
  }
  spec {
    backoff_limit = 1
    template {
      metadata {
        labels = {
          app = "technitium-config"
        }
      }
      spec {
        restart_policy = "Never"
        container {
          name    = "config"
          image   = "python:3.15-alpine"
          command = ["python3", "/config/technitium_config.py", "/config/config.json"]
          resources {
            requests = {
              cpu    = "10m"
              memory = "48Mi"
            }
            limits = {
              memory = "96Mi"
            }
          }
          dynamic "env" {
            for_each = {
              TECH_USER          = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "TECH_USER"]
              TECH_PASS          = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "TECH_PASS"]
              TSIG_KEA_DDNS      = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "KEA_TSIG"]
              TSIG_EXTERNAL_DNS  = [kubernetes_secret_v1.external_dns_tsig.metadata[0].name, "secret"]
              TSIG_INTERNAL_VIEW = [module.internal_view_tsig.secret_name, "secret"]
            }
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value[0]
                  key  = env.value[1]
                }
              }
            }
          }
          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.technitium_config.metadata[0].name
          }
        }
      }
    }
  }
  wait_for_completion = true
  timeouts {
    create = "10m"
    update = "10m"
  }
  # The instances must be up (the readiness gate waits for their rollout)
  # before the Job can configure them.
  depends_on = [
    kubernetes_deployment.technitium,
    kubernetes_deployment.technitium_secondary,
    kubernetes_deployment.technitium_tertiary,
    null_resource.technitium_readiness_gate,
  ]
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
    ]
  }
}
