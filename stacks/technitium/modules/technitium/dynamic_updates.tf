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
# Zone options and TSIG keys are per-instance settings that AXFR and the
# catalog do not carry, and a replica zone the catalog creates starts at
# update=Deny. Until 2026-10-14 they were set by hand, and by then every
# instance had drifted back to Deny. The technitium-config Job (config.tf)
# sets the keys and policies below on all three instances whenever they
# change or a config volume is rebuilt; the hourly technitium-dynamic-updates
# CronJob did it until 2026-12-28.
#
# The full TSIG key list is declared: settings/set replaces the whole list, so
# a read-modify-write that misparsed the live list could drop kea-ddns.

# 32 random bytes, base64: the shared secret external-dns signs with.
resource "random_id" "external_dns_tsig" {
  byte_length = 32
}

locals {
  # OPNsense addresses Kea's updates come from (ETP Local on the LB keeps them).
  kea_update_sources = ["10.0.20.1", "10.0.10.1"]
  # Pod network: external-dns, replicas forwarding Kea updates to the primary,
  # and the primary's NOTIFY, which leaves from its pod IP.
  pod_cidr = "10.10.0.0/16"
  # zone => [key, domain, record types]. The primary zone takes updates from
  # the Kea sources and the pod network under these key policies; Technitium
  # accepts policies on primary zones only. On the replicas a zone with a
  # kea-ddns policy takes updates from the Kea sources; the rest stay at Deny.
  dynamic_update_zones = {
    "viktorbarzin.lan" = [
      ["kea-ddns", "*.viktorbarzin.lan", "ANY"],
      ["external-dns", "*.viktorbarzin.lan", "A,AAAA,CNAME,TXT"],
    ]
    "10.0.10.in-addr.arpa"   = [["kea-ddns", "*.10.0.10.in-addr.arpa", "ANY"]]
    "20.0.10.in-addr.arpa"   = [["kea-ddns", "*.20.0.10.in-addr.arpa", "ANY"]]
    "1.168.192.in-addr.arpa" = [["kea-ddns", "*.1.168.192.in-addr.arpa", "ANY"]]
    "viktorbarzin.me" = [
      ["internal-view", "viktorbarzin.me", "ANY"],
      ["internal-view", "*.viktorbarzin.me", "ANY"],
    ]
  }
}

# The admin login and the Kea key, from Vault, for the technitium-config Job
# (config.tf). The Secret keeps the name of the CronJob that read it until
# 2026-12-28. The external-dns key is read from its own Secret
# (external_dns.tf), the internal-view key from the Secret its
# generated_secret module writes (internal_view.tf).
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
