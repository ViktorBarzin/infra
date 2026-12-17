# ADR-0048: The Sofia Flint is the perimeter firewall

- Status: accepted
- Date: 2026-12-15
- Related: `docs/plans/2026-12-15-sofia-perimeter-firewall.md`, `docs/architecture/networking.md` ("IPv6 on the perimeter firewall"), `GLOSSARY.md` (Perimeter firewall, Server firewall, Home router)

## Context

The Flint 4 replaced the AX6000 as the Sofia home router on 2026-12-15. OPNsense still ended the Hurricane Electric 6in4 tunnel and sent it through the Flint's NAT. With the Flint's hardware NAT on, IPv6 uploads stalled at about 327 KB, and long agent sessions on the devvm failed with ECONNRESET. The chip built its 6in4 entries with the private source `192.168.1.2`. With hardware NAT off, IPv4 downloads fell from 33 MB/s to 12 MB/s.

HE allows one tunnel per client IPv4 address and refused a second test tunnel. A five-minute test with the tunnel on the Flint and the chip on passed: 3 MB uploads in about 1 s, and the chip's entries carried the public address.

## Decision

- **Roles.** The Flint is the **perimeter firewall** for IPv4 and IPv6. OPNsense is the **server firewall**: VLAN routing, the IDS, and a second IPv6 pass list on its WAN.
- **Tunnel.** The Flint ends the HE tunnel and routes the HE prefixes to OPNsense over the public link `2001:470:5a7f:1::/64`. (Amended 2026-12-17: the link uses link-local next hops and two `/128` addresses, because OPNsense's radvd advertised the `/64` to the household; `docs/architecture/networking.md`, "IPv6 on the perimeter firewall".) A watcher on `ip monitor` repairs the tunnel, addresses and routes, because GL's sysctl restart flushes them.
- **Filtering.** The Flint drops CrowdSec bans from a second ban mirror in its raw table and rejects household connections to Feodo Tracker's C2 list. OPNsense keeps its CrowdSec agent and loses its bouncer.
- **Household.** The household stays IPv4 only. The ISP gives no native IPv6.
- **Configuration.** Shell scripts in `scripts/sofia-flint/`, installed by `provision.sh`, kept by `/etc/sysupgrade.conf`. Recovery is the weekly `sysupgrade -b` archive that `router-config-backup` pulls to the PVE host. There is no Ansible for the Flint.
- **Hardware NAT** is on.

## Considered options

- **Keep the tunnel on OPNsense, hardware NAT off.** We rejected it. It costs about 60% of IPv4 download speed for every household device.
- **Give the household IPv6 too.** We rejected it. The ISP gives no native IPv6, so every household device would depend on the HE tunnel.
- **Ansible for the Flint.** We rejected it in favour of the backup archive. The Flint's own state is small, and the scripts reinstall themselves.

## Consequences

- IPv6 for the cluster depends on the Flint. A Flint outage takes down IPv4 and IPv6 together, as before.
- A GL firmware upgrade removes opkg packages. `sofia-ipv6` reinstalls `kmod-sit` and `6in4`; the exporter collectors need `provision.sh` again.
- If the WAN address changes, the tunnel's client address must be updated at tunnelbroker.net, as before.
- A new ban stops new connections only: hardware NAT forwards an established flow without the firewall rules.
