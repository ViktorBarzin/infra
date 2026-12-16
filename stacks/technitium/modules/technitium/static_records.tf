# Internal-only static records for viktorbarzin.lan and its reverse zones.
#
# viktorbarzin.me has no static records here: its Internal
# view is written by internal-view-sync from the Public view (ADR-0047,
# internal_view.tf), and names whose LAN address differs are Overrides there.
#
# Declarative and idempotent: adopt the correct value, replace a stale one,
# leave a matching record alone. Records are written to the PRIMARY only; the
# secondary and tertiary pull the zone by AXFR.

locals {
  # name (relative to the zone) => IPv4 address, for the internal-only
  # viktorbarzin.lan zone: devices that live behind
  # a remote site's own DHCP rather than Kea. London devices are not listed
  # here: phpipam-import names every London lease (stacks/phpipam,
  # docs/architecture/dns.md "London devices"), including the curated names
  # mbp-london, projector-london and iphone-london.
  #
  # health-test (the health app's LAN-only test host) used to be declared
  # here. It is an ordinary Ingress, so since 2026-10-14 external-dns owns its
  # record (external_dns.tf).
  #
  # mladost3: the Mladost 3 site router (OpenWrt WDR4300) by its WireGuard
  # tunnel address. The reverse-proxy ingress for mladost3.viktorbarzin.me
  # targets mladost3.viktorbarzin.lan. Its LAN name, mladost3-openwrt
  # (192.168.3.1), is a hand row in phpIPAM since 2026-10-13: phpipam-import
  # owns every A and PTR record pointing into the site subnets (ADR-0032), so
  # declaring it here as well would give that record two writers.
  static_lan_a_records = {
    "mladost3" = "10.3.2.7"
  }

  # IPv4 address => PTR target. The job creates the /24 reverse zone on the
  # primary if it is missing (technitium-zone-sync then replicates it) and
  # sets the PTR. Empty since 2026-10-13: the one entry, 192.168.3.1, moved to
  # phpipam-import with the rest of the Mladost 3 site. phpipam-import also
  # owns every PTR in 1.168.192.in-addr.arpa (ADR-0032, 2026-12-16): name a
  # Sofia home device in phpIPAM, not here.
  static_ptr_records = {}

  # Reverse zones the primary hosts EMPTY, so that it answers names under them
  # with an authoritative NXDOMAIN (RFC 6303 locally served zones). Technitium
  # already answers NXDOMAIN for 10.in-addr.arpa from a built-in zone, but only
  # to queries with recursion desired; a query with RD=0 gets REFUSED. The
  # Sofia Flint's dnsmasq forwards 10.in-addr.arpa here and re-sends each
  # query that comes back REFUSED: on 2026-12-16 an hourly non-recursive PTR
  # sweep of 10.0.2.0/24 behind it turned 254 lookups into ~280,000 rows an
  # hour in dns_logs (about 1,500 per name, bursts of ~150,000 in one minute),
  # which OOMKilled the primary once and left netsec-technitium hours behind
  # (NetsecTechnitiumStale). The more specific zones the primary already
  # hosts (10.0.10, 20.0.10, 2.3.10) still answer for their own subnets.
  empty_reverse_zones = ["10.in-addr.arpa"]
}

resource "kubernetes_cron_job_v1" "technitium_static_records" {
  metadata {
    name      = "technitium-static-records"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "35 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            container {
              name  = "sync"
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
              # "<zone> <name> <ip>" per line — the shell reads it without needing jq.
              env {
                name  = "RECORDS"
                value = join("\n", [for name, ip in local.static_lan_a_records : "viktorbarzin.lan ${name} ${ip}"])
              }
              # "<ip> <ptr target>" per line.
              env {
                name  = "PTRS"
                value = join("\n", [for ip, target in local.static_ptr_records : "${ip} ${target}"])
              }
              # One zone name per line, created empty if missing.
              env {
                name  = "EMPTY_ZONES"
                value = join("\n", local.empty_reverse_zones)
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                TECH_API="http://technitium-web:5380"

                TOKEN=$$(curl -sf "$$TECH_API/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                if [ -z "$$TOKEN" ]; then echo "ERROR: Technitium login failed"; exit 1; fi

                # Feed the loop by REDIRECTION, not a pipe: a piped `while` runs
                # in a subshell, so an RC set inside it would be lost and the job
                # would report success while failing to write a record.
                RC=0
                printf '%s\n' "$$EMPTY_ZONES" > /tmp/empty_zones
                while read -r Z; do
                  [ -z "$$Z" ] && continue
                  if curl -sf -G "$$TECH_API/api/zones/list" --data-urlencode "token=$$TOKEN" | grep -q "\"name\":\"$$Z\""; then
                    echo "static-records: zone $$Z ok"
                    continue
                  fi
                  R=$$(curl -sf -G "$$TECH_API/api/zones/create" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$Z" --data-urlencode "type=Primary") || true
                  if echo "$$R" | grep -q '"status":"ok"'; then
                    echo "static-records: created empty zone $$Z"
                  else
                    echo "static-records: FAILED zone $$Z -- $$R"
                    RC=1
                  fi
                done < /tmp/empty_zones

                printf '%s\n' "$$RECORDS" > /tmp/records
                while read -r ZONE NAME IP; do
                  [ -z "$$NAME" ] && continue
                  FQDN="$$NAME.$$ZONE"
                  REC=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$FQDN" || true)
                  CUR_A=$$(printf '%s' "$$REC" | grep -o '"ipAddress":"[^"]*"' | head -1 | cut -d'"' -f4)

                  if [ "$$CUR_A" = "$$IP" ]; then
                    echo "static-records: $$FQDN ok ($$IP)"
                    continue
                  fi

                  # A CNAME (or an older A) would shadow the record we want, so
                  # clear whatever is there first.
                  CUR_C=$$(printf '%s' "$$REC" | grep -o '"cname":"[^"]*"' | head -1 | cut -d'"' -f4)
                  if [ -n "$$CUR_C" ]; then
                    curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$FQDN" --data-urlencode "type=CNAME" --data-urlencode "cname=$$CUR_C" > /dev/null || true
                    echo "static-records: removed stale CNAME $$FQDN -> $$CUR_C"
                  fi
                  if [ -n "$$CUR_A" ]; then
                    curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$FQDN" --data-urlencode "type=A" --data-urlencode "ipAddress=$$CUR_A" > /dev/null || true
                    echo "static-records: removed stale A $$FQDN -> $$CUR_A"
                  fi

                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$FQDN" --data-urlencode "type=A" --data-urlencode "ipAddress=$$IP" --data-urlencode "ttl=3600") || true
                  if echo "$$R" | grep -q '"status":"ok"'; then
                    echo "static-records: set $$FQDN -> $$IP"
                  else
                    echo "static-records: FAILED $$FQDN -- $$R"
                    RC=1
                  fi
                done < /tmp/records

                printf '%s\n' "$$PTRS" > /tmp/ptrs
                while read -r IP TARGET; do
                  [ -z "$$IP" ] && continue
                  REVZONE=$$(echo "$$IP" | awk -F. '{print $$3"."$$2"."$$1".in-addr.arpa"}')
                  PTRNAME=$$(echo "$$IP" | awk -F. '{print $$4}').$$REVZONE
                  # Creating an existing zone fails harmlessly; the PTR add below
                  # is what decides success.
                  curl -sf -G "$$TECH_API/api/zones/create" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$REVZONE" --data-urlencode "type=Primary" > /dev/null || true
                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$REVZONE" --data-urlencode "domain=$$PTRNAME" --data-urlencode "type=PTR" --data-urlencode "ptrName=$$TARGET" --data-urlencode "overwrite=true" --data-urlencode "ttl=3600") || true
                  if echo "$$R" | grep -q '"status":"ok"'; then
                    echo "static-records: PTR $$PTRNAME -> $$TARGET"
                  else
                    echo "static-records: FAILED PTR $$PTRNAME -- $$R"
                    RC=1
                  fi
                done < /tmp/ptrs
                exit $$RC
              EOT
              ]
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
    ]
  }
}
