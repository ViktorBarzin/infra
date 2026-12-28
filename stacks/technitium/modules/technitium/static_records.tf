# Internal-only static records for viktorbarzin.lan and its reverse zones.
#
# viktorbarzin.me has no static records here: its Internal
# view is written by internal-view-sync from the Public view (ADR-0047,
# internal_view.tf), and names whose LAN address differs are Overrides there.
#
# The technitium-config Job (config.tf) writes them to the PRIMARY when this
# file changes: it adopts the correct value, replaces a stale one and leaves a
# matching record alone. The replicas follow by NOTIFY and AXFR. The hourly
# technitium-static-records CronJob wrote them until 2026-12-28, and
# technitium-lan-anchor-sync the ingress anchor.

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
  #
  # ingress: the anchor that hand-made .lan names CNAME to (ollama-api and
  # ollama-server on 2026-12-28), at the live Traefik LB IP. The Ingress hosts
  # themselves are A records external-dns keeps at that IP (ADR-0033). The
  # 2026-05-30 move of Traefik from .200 to .203 missed this record and broke
  # every name behind it. A Traefik address change reaches it on the next
  # apply of this stack.
  static_lan_a_records = {
    "mladost3" = "10.3.2.7"
    "ingress"  = data.kubernetes_service.traefik.status[0].load_balancer[0].ingress[0].ip
  }

  # IPv4 address => PTR target. The job creates the /24 reverse zone on the
  # primary if it is missing, in the catalog so the replicas get it, and sets
  # the PTR. Empty since 2026-10-13: the one entry, 192.168.3.1, moved to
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
