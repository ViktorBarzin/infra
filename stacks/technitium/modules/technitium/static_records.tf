# Internal-only static A records for the viktorbarzin.me zone.
#
# The internal zone is AUTHORITATIVE for viktorbarzin.me (the superset rule in
# main.tf), so a name that exists only in public DNS NXDOMAINs for every client
# using Technitium. The ingress sync next door covers ingress hosts; names that
# are served by a LoadBalancer Service instead of an Ingress have nothing
# creating them, which is what this reconciles.
#
# Declarative and idempotent, matching the mx2/valia ensure-or-update idiom in
# main.tf: adopt the correct value, replace a stale one, leave a matching record
# alone. Lives in its own file so adding a record is a one-line change that
# doesn't touch the large sync heredocs.
#
# Records are written to the PRIMARY only; the secondary and tertiary pull the
# zone by AXFR.

locals {
  # name (relative to the zone) => IPv4 address.
  #
  # turn: coturn's DEDICATED MetalLB address (stacks/coturn local.lb_ip — keep in
  # step with it and with the pfSense `coturn_lb` alias). Public DNS resolves
  # turn.viktorbarzin.me to the WAN IP, but Technitium had no record at all, so a
  # client on LAN DNS received NXDOMAIN for the STUN/TURN hostname and a WebRTC
  # display (the neko views in stacks/chrome-service and stacks/proxy) got no
  # usable ICE candidates. Verified 2026-08-11:
  #   dig @10.0.20.201 turn.viktorbarzin.me  ->  NXDOMAIN (flags: qr aa)
  #   dig @1.1.1.1     turn.viktorbarzin.me  ->  176.12.22.76
  # Note this record only helps clients that USE Technitium; London resolves via
  # its own dnsmasq and gets the public answer, reaching coturn over the WAN.
  #
  # rustdesk: the RustDesk server's DEDICATED MetalLB address (stacks/rustdesk
  # local.lb_ip), same reasoning as turn: LAN clients and pods reach it directly
  # instead of hairpinning through the WAN.
  #
  # ssh: the Bastion (stacks/bastion), an IngressRouteTCP on Traefik rather
  # than an Ingress, so the ingress sync never sees it. Points at Traefik's LB
  # like every ingress host does. Without it, LAN clients got NXDOMAIN for
  # ssh.viktorbarzin.me (2026-09-28) while public DNS answered the WAN IP.
  #
  # terminal-api: Terminal Lobby's machine API (stacks/terminal/terminal_api.tf),
  # also IngressRoute-only, so the same reasoning applies.
  #
  # wifi: the London Wi-Fi sign-in proxy's DEDICATED MetalLB address
  # (stacks/wifi local.lb_ip). The app also has a Traefik ingress, so the
  # ingress sync would give it the usual CNAME to the apex; this record wins
  # because the sync skips names that exist. Public DNS answers the same IP.
  static_a_records = {
    turn           = "10.0.20.205"
    rustdesk       = "10.0.20.209"
    ssh            = "10.0.20.203"
    "terminal-api" = "10.0.20.203"
    wifi           = "10.0.20.215"
  }

  # Same, for the internal-only viktorbarzin.lan zone: devices that live behind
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
  # phpipam-import with the rest of the Mladost 3 site.
  static_ptr_records = {}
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
                name = "RECORDS"
                value = join("\n", concat(
                  [for name, ip in local.static_a_records : "viktorbarzin.me ${name} ${ip}"],
                  [for name, ip in local.static_lan_a_records : "viktorbarzin.lan ${name} ${ip}"],
                ))
              }
              # "<ip> <ptr target>" per line.
              env {
                name  = "PTRS"
                value = join("\n", [for ip, target in local.static_ptr_records : "${ip} ${target}"])
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                TECH_API="http://technitium-web:5380"

                TOKEN=$$(curl -sf "$$TECH_API/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                if [ -z "$$TOKEN" ]; then echo "ERROR: Technitium login failed"; exit 1; fi

                # Feed the loop by REDIRECTION, not a pipe: a piped `while` runs
                # in a subshell, so an RC set inside it would be lost and the job
                # would report success while failing to write a record.
                printf '%s\n' "$$RECORDS" > /tmp/records
                RC=0
                while read -r ZONE NAME IP; do
                  [ -z "$$NAME" ] && continue
                  FQDN="$$NAME.$$ZONE"
                  REC=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$FQDN" || true)
                  CUR_A=$$(printf '%s' "$$REC" | grep -o '"ipAddress":"[^"]*"' | head -1 | cut -d'"' -f4)

                  if [ "$$CUR_A" = "$$IP" ]; then
                    echo "static-records: $$FQDN ok ($$IP)"
                    continue
                  fi

                  # A CNAME from the ingress sync (or an older A) would shadow the
                  # record we want, so clear whatever is there first.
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
