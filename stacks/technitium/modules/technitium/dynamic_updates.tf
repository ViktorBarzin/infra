# RFC 2136 dynamic updates for viktorbarzin.lan, the Kea reverse zones and
# viktorbarzin.me.
#
# Three writers are allowed, each with its own TSIG key:
#   - external-dns (external_dns.tf) creates and deletes the A + TXT records
#     for *.viktorbarzin.lan Ingress hosts. It talks to the primary directly.
#   - internal-view-sync (internal_view.tf) writes the whole viktorbarzin.me
#     zone from the Public view (ADR-0047). It talks to the primary directly,
#     and its key may write any record type there.
#   - Kea DHCP-DDNS on pfSense registers DHCP leases. It sends to the LB
#     10.0.20.201, so its updates can land on a replica, which checks the
#     signature with its own copy of the key and forwards to the primary.
#
# Zone options and TSIG keys are per-instance settings that AXFR does not
# carry, and a replica zone recreated by technitium-zone-sync starts at
# update=Deny. Until 2026-10-14 they were set by hand, and by then every
# instance had drifted back to Deny. This CronJob sets them on all three
# instances every hour so a rebuild converges on its own.
#
# The full TSIG key list is built here: settings/set replaces the whole list,
# so a read-modify-write that misparsed the live list could drop kea-ddns.

# 32 random bytes, base64: the shared secret external-dns signs with.
resource "random_id" "external_dns_tsig" {
  byte_length = 32
}

locals {
  # pfSense addresses Kea's updates come from (ETP Local on the LB keeps them).
  kea_update_sources = "10.0.20.1,10.0.10.1,192.168.1.2"
  # Pod network: external-dns, and replicas forwarding Kea updates to the primary.
  pod_cidr = "10.10.0.0/16"
  # "<zone> <updateSecurityPolicies>" per line; set on the primary only, since
  # Technitium accepts policies on primary zones only.
  dynamic_update_zones = join("\n", [
    "viktorbarzin.lan kea-ddns|*.viktorbarzin.lan|ANY|external-dns|*.viktorbarzin.lan|A,AAAA,CNAME,TXT",
    "10.0.10.in-addr.arpa kea-ddns|*.10.0.10.in-addr.arpa|ANY",
    "20.0.10.in-addr.arpa kea-ddns|*.20.0.10.in-addr.arpa|ANY",
    "1.168.192.in-addr.arpa kea-ddns|*.1.168.192.in-addr.arpa|ANY",
    "viktorbarzin.me internal-view|viktorbarzin.me|ANY|internal-view|*.viktorbarzin.me|ANY",
  ])
}

# The admin login and the Kea key, from Vault. The external-dns key is read
# from its own Secret (external_dns.tf), the internal-view key from the Secret
# its generated_secret module writes (internal_view.tf).
resource "kubernetes_manifest" "dynamic_updates" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "technitium-dynamic-updates"
      namespace = kubernetes_namespace.technitium.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "technitium-dynamic-updates"
        creationPolicy = "Owner"
      }
      data = [
        { secretKey = "TECH_USER", remoteRef = { key = "platform", property = "technitium_username" } },
        { secretKey = "TECH_PASS", remoteRef = { key = "platform", property = "technitium_password" } },
        { secretKey = "KEA_TSIG", remoteRef = { key = "viktor", property = "kea_ddns_tsig_secret" } },
      ]
    }
  }
}

resource "kubernetes_cron_job_v1" "technitium_dynamic_updates" {
  metadata {
    name      = "technitium-dynamic-updates"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "40 * * * *"
    successful_jobs_history_limit = 1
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
              name  = "dynamic-updates"
              image = "curlimages/curl:latest"
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "32Mi"
                }
              }
              dynamic "env" {
                for_each = {
                  TECH_USER          = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "TECH_USER"]
                  TECH_PASS          = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "TECH_PASS"]
                  KEA_TSIG           = [kubernetes_manifest.dynamic_updates.manifest.spec.target.name, "KEA_TSIG"]
                  EDNS_TSIG          = [kubernetes_secret_v1.external_dns_tsig.metadata[0].name, "secret"]
                  INTERNAL_VIEW_TSIG = ["internal-view-tsig", "secret"]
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
              env {
                name  = "ZONES"
                value = local.dynamic_update_zones
              }
              env {
                name  = "KEA_SOURCES"
                value = local.kea_update_sources
              }
              env {
                name  = "POD_CIDR"
                value = local.pod_cidr
              }
              env {
                name  = "APEX_NS"
                value = "ns1.viktorbarzin.me ns2.viktorbarzin.me"
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -u
                PUSHGW="http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/technitium-dynamic-updates"
                RC=0
                printf '%s\n' "$$ZONES" > /tmp/zones
                KEYS="kea-ddns|$$KEA_TSIG|hmac-sha256|external-dns|$$EDNS_TSIG|hmac-sha256|internal-view|$$INTERNAL_VIEW_TSIG|hmac-sha256"

                for INST in primary secondary tertiary; do
                  case "$$INST" in
                    primary) URL="http://technitium-primary.technitium.svc.cluster.local:5380" ;;
                    *)       URL="http://technitium-$$INST-web.technitium.svc.cluster.local:5380" ;;
                  esac
                  TOKEN=$$(curl -sf "$$URL/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                  if [ -z "$$TOKEN" ]; then echo "$$INST: login FAILED"; RC=1; continue; fi

                  # TSIG keys: write only when the live list differs from the
                  # three declared keys (compared without printing secrets).
                  LIVE=$$(curl -sf -G "$$URL/api/settings/get" --data-urlencode "token=$$TOKEN" | tr -d ' \n' | sed -n 's/.*"tsigKeys":\[\([^]]*\)\].*/\1/p')
                  N=$$(printf '%s' "$$LIVE" | grep -o '"keyName"' | wc -l)
                  if [ "$$N" -eq 3 ] \
                    && printf '%s' "$$LIVE" | grep -qF "\"keyName\":\"kea-ddns\",\"sharedSecret\":\"$$KEA_TSIG\"" \
                    && printf '%s' "$$LIVE" | grep -qF "\"keyName\":\"external-dns\",\"sharedSecret\":\"$$EDNS_TSIG\"" \
                    && printf '%s' "$$LIVE" | grep -qF "\"keyName\":\"internal-view\",\"sharedSecret\":\"$$INTERNAL_VIEW_TSIG\""; then
                    echo "$$INST: tsig keys ok"
                  else
                    R=$$(curl -sf -X POST "$$URL/api/settings/set" --data-urlencode "token=$$TOKEN" --data-urlencode "tsigKeys=$$KEYS")
                    if printf '%s' "$$R" | grep -q '"status":"ok"'; then echo "$$INST: tsig keys set"; else echo "$$INST: tsig keys FAILED"; RC=1; fi
                  fi

                  while read -r ZONE POLICIES; do
                    [ -z "$$ZONE" ] && continue
                    if [ "$$INST" = primary ]; then
                      R=$$(curl -sf -X POST "$$URL/api/zones/options/set" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" \
                        --data-urlencode "update=UseSpecifiedNetworkACL" --data-urlencode "updateNetworkACL=$$KEA_SOURCES,$$POD_CIDR" \
                        --data-urlencode "updateSecurityPolicies=$$POLICIES")
                    else
                      # Replicas take updates only from Kea, which sends to the
                      # LB. A zone Kea does not write (viktorbarzin.me) stays
                      # at the replica default, update=Deny.
                      case "$$POLICIES" in
                        *kea-ddns*) ;;
                        *) echo "$$INST: $$ZONE takes updates on the primary only"; continue ;;
                      esac
                      R=$$(curl -sf -X POST "$$URL/api/zones/options/set" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" \
                        --data-urlencode "update=UseSpecifiedNetworkACL" --data-urlencode "updateNetworkACL=$$KEA_SOURCES")
                    fi
                    if printf '%s' "$$R" | grep -q '"status":"ok"'; then echo "$$INST: $$ZONE update policy set"; else echo "$$INST: $$ZONE FAILED -- $$R"; RC=1; fi
                  done < /tmp/zones

                  # viktorbarzin.me needs enabled NS records at its apex:
                  # internal-view-sync reads the zone by AXFR, and dnspython
                  # rejects a transferred zone without them. They had been
                  # disabled by hand since 2024-12-14.
                  if [ "$$INST" = primary ]; then
                    NSREC=$$(curl -sf -G "$$URL/api/zones/records/get" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=viktorbarzin.me" --data-urlencode "domain=viktorbarzin.me" \
                      | grep -o '"type":"NS","ttl":[0-9]*,"ttlString":"[^"]*","disabled":[a-z]*')
                    if printf '%s' "$$NSREC" | grep -q '"disabled":false' && ! printf '%s' "$$NSREC" | grep -q '"disabled":true'; then
                      echo "primary: viktorbarzin.me apex NS ok"
                    else
                      for NS in $$APEX_NS; do
                        R=$$(curl -sf -G "$$URL/api/zones/records/update" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=viktorbarzin.me" --data-urlencode "domain=viktorbarzin.me" \
                          --data-urlencode "type=NS" --data-urlencode "nameServer=$$NS" --data-urlencode "newNameServer=$$NS" --data-urlencode "disable=false")
                        printf '%s' "$$R" | grep -q '"status":"ok"' || R=$$(curl -sf -G "$$URL/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=viktorbarzin.me" --data-urlencode "domain=viktorbarzin.me" \
                          --data-urlencode "type=NS" --data-urlencode "nameServer=$$NS" --data-urlencode "ttl=86400")
                        if printf '%s' "$$R" | grep -q '"status":"ok"'; then echo "primary: viktorbarzin.me apex NS $$NS enabled"; else echo "primary: apex NS $$NS FAILED -- $$R"; RC=1; fi
                      done
                    fi
                  fi

                  curl -sf -G "$$URL/api/user/logout" --data-urlencode "token=$$TOKEN" > /dev/null || true
                done

                printf 'technitium_dynamic_updates_status %s\ntechnitium_dynamic_updates_last_run %s\n' "$$RC" "$$(date +%s)" \
                  | curl -sf --data-binary @- "$$PUSHGW" > /dev/null || echo "WARN: pushgateway push failed"
                exit $$RC
              EOT
              ]
            }
          }
        }
      }
    }
  }
  # The internal-view-tsig Secret must exist before a run reads it.
  depends_on = [module.internal_view_tsig]
  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
    ]
  }
}
