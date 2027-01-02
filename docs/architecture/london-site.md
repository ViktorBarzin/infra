# London site

The London flat's network: one GL.iNet Flint 2 (GL-MT6000) router, one LAN for
every device (since 2026-11-22; roles per device decide what reaches Sofia,
see "Device roles"), and a WireGuard tunnel to OPNsense in Sofia. The router is
configured through its own web UIs (GL admin UI and LuCI, under
SYSTEM → Advanced Settings), not from this repo. This page lists the intended
settings and why, so the live router can be compared against it.

Design and decisions: `docs/plans/2026-09-27-london-flint-main-router.md`.
Cutover day: `docs/runbooks/london-cutover.md`.

## Topology

```mermaid
flowchart TD
  isp[Hyperoptic wall port] --> flint[Flint 2]
  flint --> lan["LAN 192.168.8.0/24<br/>5G-Tower, 2.4G-Tower"]
  flint -->|"WireGuard, 10.3.2.6"| pf[OPNsense, Sofia]
```

Since 2026-10-02 the Flint takes the Hyperoptic line directly; the Hyperoptic
router is gone. The WAN gets 100.67.94.6/18 by DHCP, a carrier-grade NAT range
(RFC 6598), and leaves the internet from a Hyperoptic address (AS56478) that changes (137.220.71.46 in
2026-10, 140.228.95.20 on 2026-12-29). That address is
most likely shared with other Hyperoptic customers, so it is not ours to
allowlist. IPv6 is native: Hyperoptic delegates 2a01:4b00:ab23:1200::/56 and the
LAN gets real addresses from it.

Firmware is GL 4.11.3 since 2026-12-05 (a one-click upgrade; 4.11.0 from 2026-10-02, 4.9.1 before).

**The Precision in a Maintenance window.** The Dell Precision on the LAN, Kubernetes node `dell-worker` at 192.168.8.20, is off by default. It is also wizard's T3 **Linked environment** "Precision", which `homelab precision on|off` switches for agent work (`docs/architecture/t3-precision.md`). For a **Maintenance window** an HA London smart plug wakes it, and it runs the **Island**: each **Moved app** keeps serving from London through the Cloudflare tunnels while the Sofia R730 is off. It uses Wi-Fi only, so a Wi-Fi drop takes the moved hosts down. See `docs/architecture/maintenance-window.md`.

## Access

| what | how |
|---|---|
| GL admin UI | `http://192.168.8.1` on the LAN, `http://10.3.2.6` from Sofia |
| LuCI | GL UI → SYSTEM → Advanced Settings → Go To LuCI, which opens `https://192.168.8.1:8443/cgi-bin/luci` (uhttpd). On the GL server, port 443, LuCI pages load but stay at "Loading view…": GL redirects `/ubus` |
| admin password | Vaultwarden item `london.viktorbarzin.me` (user `root`) |
| APIs | GL JSON-RPC `POST /rpc` (challenge, login, call); OpenWrt ubus at `http://10.3.2.6:8080/ubus` (session.login as root) |
| SSH | `ssh root@10.3.2.6`, read-only diagnostics only. With the tunnel down: `ssh -o HostKeyAlias=10.3.2.6 root@2a01:4b00:ab23:1200::1` from the devvm (IPv6), same host key. Keys only: the list is in LuCI → System → Administration → SSH-Keys, and a machine missing from it cannot log in. `provision.sh` (run as `homelab router apply london`) and the hourly pfSense check need the `devvm` and `pfsense` keys. CI holds no key to this router; its old `router-provision@ci` key and its Vault path were deleted on 2026-12-28 |

Settings are made in the GL UI or LuCI, and the "UI" column of [Intended
settings](#intended-settings) names the page for each. `scripts/london-flint/provision.sh`
does not set them (since 2026-12-05, Viktor): it installs our own code over SSH
(monitoring, site-agent with its Mosquitto, BitTorrent block, DPI shipper, egress proxy; see [After a firmware
upgrade](#after-a-firmware-upgrade)) and sets only the two settings with no page
in either UI, marked "`provision.sh`" below. For the UI settings it prints a
`WARNING` line when one differs from this table, and carries on.
Nothing runs it on a schedule (Router apply, GLOSSARY.md): an admin runs
`homelab router apply london` from the devvm after landing a change to its
files and after a firmware upgrade. The verb runs it from a fresh clone of
infra master and ends with every repair (`changed:`) and `WARNING` line; a
run that stops part-way raises `RouterProvisionFailing` after an hour.

Firmware 4.11 answers 403 on the admin page to any request whose Host header is
not `localhost` or one of the router's own addresses (DNS-rebinding protection,
hardcoded in `/usr/share/gl-ngx/oui-access.lua`). A browser on the LAN using
`192.168.8.1` is unaffected; a reverse proxy that forwards another hostname gets
403.

## Intended settings

| setting | value | UI | why |
|---|---|---|---|
| Country | GB on both radios | LuCI → Network → Wireless | Location. GL applies a per-rate power table only for DE; GB was chosen anyway (2026-09-27). Changing the country needs one reboot to reach the radio. |
| 2.4 GHz | channel 11, 20 MHz (HE20) | GL → Wireless | Channel 1 at 40 MHz logged 2.85M receive errors against 2.89M packets. 11 had the weakest neighbours in the 2026-09-27 scan once the Hyperoptic router (channel 7) is gone. |
| 5 GHz | channel 44, 80 MHz (HE80) | GL → Wireless | Pinned off DFS channels: auto selection with radar detection on could land on a DFS channel after any radio restart, which silences 5 GHz for 1–10 minutes. |
| 5 GHz security | WPA2-PSK on both 5 GHz SSIDs | GL → Wireless | The closed MediaTek driver's WPA3-SAE PMKID cache fails (fixed 2026-09-13). |
| Scheduled reboot | off | GL → System → Scheduled Tasks | Memory and conntrack were healthy after 6.7 days; the reboot wiped the kernel log used for diagnosis. |
| DNS cache | 10000 entries, "All servers" on | LuCI → Network → DHCP and DNS | The 150-entry default evicted 3,038 live entries in 6.8 days. |
| DNS upstream | AdGuard public DNS over TLS, `tls://dns.adguard-dns.com`, through GL's dnsproxy on port 5453; dnsmasq's server list holds only `127.0.0.1#5453` | GL → Network → DNS → Manual DNS: Encrypted DNS, DNS over TLS, "Apply Manual DNS to Router Itself" on; uci `gl-dns-v2`; `provision.sh` warns if anything but `127.0.0.1#5453` is in dnsmasq's server list, or if `doubleclick.net` is not blocked | Since 2026-12-05, so the ISP cannot read the flat's lookups; AdGuard's default list still blocks ads . dnsproxy looks up `dns.adguard-dns.com` itself in plain DNS at 8.8.8.8 or 1.1.1.1 (bootstrap); every other lookup goes over TLS on port 853. GL re-applies these settings on every boot (`/etc/init.d/gl_dns`) and every save of the page, and each time it replaces dnsmasq's server list, so other forwarding lives in a servers file (next row). Before that, dnsmasq asked AdGuard in plain UDP over IPv4 (94.140.14.14, 94.140.15.15) and, from 2026-10-06, IPv6 (2a10:50c0::ad1:ff, ::ad2:ff). Over IPv4 the flat leaves through the ISP's CGNAT (WAN 100.67.94.6), and AdGuard stopped answering UDP from it for 52 to 283 s at a time (six `LondonDnsFailure` drops 2026-10-02 to 10-06): UDP to 94.140.14.14 timed out on 7 of 15 lookups, while TCP answered 15 of 15 and DNS over HTTPS 20 of 20. The likely cause is AdGuard limiting UDP per source address on the shared CGNAT address (137.220.71.46), not confirmed. DNS over TLS runs over TCP, so it avoids that loss as well. |
| Device names and fixed addresses | dhcp host sections keyed by MAC (the older `lr_<mac hex>`, GL's anonymous ones, new `dr_<mac hex>`), written by site-agent from the Device registry ("Device names and Site reservations" below) | `devices.viktorbarzin.me/admin` | Every leased device is named in `viktorbarzin.lan` from the registry, a host section or the hostname it announces (`docs/architecture/dns.md`, "London devices"). Until 2026-11-22 `provision.sh` kept the names (`ensure_host`); it now removes those sections. The three reservations made in the GL.iNet UI before that (.103 for the retired rpi-london, .184, .105) were removed on 2026-11-22. Previous config backed up on the router at `/etc/config/dhcp.bak.20261013-london-dns`. |
| `viktorbarzin.lan` forwarding | `server=/viktorbarzin.lan/10.0.20.201`, `/1.168.192.in-addr.arpa/`, `/10.in-addr.arpa/` (same address) in `/etc/dnsmasq.servers`, loaded through uci `dhcp.@dnsmasq[0].serversfile` | written by `provision.sh`, which checks afterwards that `openwrt-london.viktorbarzin.lan` resolves; the file is in `sysupgrade.conf` | London clients get Technitium's answers for internal names, the same as Sofia. These lived in dnsmasq's server list until 2026-12-05; GL's DNS page and its boot script replace that list, so they moved to the servers file, which GL leaves alone (tested by re-applying GL's DNS settings). The Tailscale toggle also rewrites dnsmasq settings; re-run `provision.sh` after using it. |
| DNS query log | on: `logqueries '1'` (`--log-queries=extra`) | LuCI → Network → DHCP and DNS → first instance (`cfg01411c`) → Advanced Settings → Log queries | Every lookup (serial, client, name, answer) goes to Loki for the daily DNS digest (`docs/plans/2026-10-02-london-dns-block-monitoring.md`). About 575k lookups a day. Sent over the TCP syslog; nothing is written to flash. |
| DNS concurrent queries | `dnsforwardmax '1000'` (default 150) | LuCI → Network → DHCP and DNS → first instance → Advanced Settings → Max. concurrent queries | `Maximum number of concurrent DNS queries reached (max: 150)` appeared four times on 2026-10-02 next to a 283 s DNS drop; "All servers" sends each miss to both upstreams, which doubles the in-flight count. |
| Wi-Fi driver debug | level 0 on `ra0` and `rax0`, hook `/etc/hotplug.d/net/60-mtk-debug-off` (kept across upgrades via `/etc/sysupgrade.conf`) | set by `provision.sh` | Firmware 4.11.0 runs the MediaTek driver at debug level 1, which logged `MlmeEnqueueForRecv` about 47 times a second: the ring held about 80 s and Loki received about 90k Flint lines an hour. The level resets when an interface comes up, so the hook sets it again. |
| Router's own 10.x traffic | IPv4 rule `router_to_sofia_via_tunnel`: from loopback, to 10.0.0.0/8, table 1001, priority 5990 (was 9950 until 2026-10-13) | `provision.sh`: LuCI 21.02 on this firmware has no page for IP rules | GL installs the tunnel routes in table 1001, which only forwarded LAN traffic consults. Without the rule the router's own traffic to Sofia (syslog, the probe) left through the WAN. With the tunnel down, table 1001 holds only a blackhole, so the traffic is dropped rather than leaked. It sits before GL's fwmark rules (6000) because dnsmasq copies each client query's mark (0x8000, "use main") onto the query it forwards: at 9950, `viktorbarzin.lan` lookups forwarded for London clients left through the WAN and were never answered, while the router's own unmarked lookups worked. |
| System log | 8 MB ring in RAM (`log_size '8192'`), not written to flash | LuCI → System → System → Logging → System log buffer size; `provision.sh` warns if the running ring differs | The 64 KB ring held about 5 hours; once the DNS query log was on, the 512 KB ring held 3 to 14 minutes (99% of it lookups). 8 MB is about one to four hours and costs 8 MB of the router's 1 GB RAM. A flash copy (`/root/system.log`) was on from 2026-09-27 to 2026-09-28 and removed to keep eMMC writes down (Viktor). The ring is what the drop probe backfills tunnel outages from, so its size is how long an outage can be and still reach Loki whole. A crash loses the ring: there is no flash or pstore copy. |
| Remote syslog | `10.0.20.208`, TCP 514 | LuCI → System → System → Logging | Kernel Wi-Fi lines and firmware resets land in Loki as `{job="syslog", host="flint-london"}`. TCP, not UDP: over UDP only the first line after a quiet spell arrived (195 of about 3,000 lines on 2026-09-27/28); logread sends everything on one UDP flow and the rest of each burst was lost between the tunnel and the cluster. Over TCP a 5-minute window matched 20 of 20 lines. The receiver (`alloy-syslog`) keeps each line's program as the `app` label and its severity as `level` (since 2026-10-03). The forwarder (`logread -f -r`) sends over TCP, so through a short tunnel outage TCP holds the lines and retransmits them (a 46 s simulated outage on 2026-10-03 lost nothing). Lines are lost only when the connection dies, after about 15 minutes of retransmits (`tcp_retries2` 15): logread reconnects and does not replay what it missed. The drop probe backfills that gap (`source="backfill"`, see the drop probe row). |
| kmwan (multi-WAN watchdog) | unchanged: failover, pings 8.8.8.8 / 9.9.9.9 / 208.67.222.222 | GL → Network → Multi-WAN | Kept pending data; the probe records its state during each drop. Switch its tracking off if drops line up with it. |
| DPI / per-app stats | on | GL → Network | Viktor uses them. |
| Wi-Fi networks | `5G-Tower` (rax0, 5 GHz) and `2.4G-Tower` (ra0), both on br-lan; the guest SSIDs (`guest5g`, `guest2g`) are off and `5G-Tower Admin` is gone | GL → Wireless | Since 2026-11-22 (Viktor): one network, so casting works between any two devices. The main 5 GHz SSID took the guest SSID's name and password, so the guest devices stayed connected; devices on `5G-Tower Admin` joined `5G-Tower` once. The guest interface (br-guest, 192.168.9.0/24) still exists with no SSID on it. Backup of the earlier config: `/etc/config/wireless.bak.20261122-roles`. Roles, not SSIDs, decide what reaches Sofia ("Device roles" below). |
| No masquerade on the tunnel | `firewall.wgclient1.masq '0'`, `masq6 '0'` and `wireguard.peer_855.masq '0'` | `provision.sh` sets the zone's `masq` and `masq6` to 0 and warns if the NAT table still masquerades; LuCI → Network → Firewall → zone `wgclient1` shows them. GL's "IP Masquerading" option of the WireGuard VPN client is the peer setting only: the 4.11.3 upgrade (2026-12-05) turned the zone's masquerade back on while that toggle still read off, and London traffic reached Sofia as 10.3.2.6 until 2026-12-16 | Since 2026-11-22 (Viktor), and again since 2026-12-16: London traffic reaches Sofia under each device's own address, which also covers the Kubernetes node's need (ADR-0045). Sofia routes 192.168.8.0/24 and 192.168.9.0/24 back through the tunnel. Since ADR-0049 (2026-12-16) traffic to the Sofia home LAN (192.168.1.0/24) keeps its address too: OPNsense routes it to the Sofia Flint over the transit link, and the Flint routes 192.168.8.0/24 and 192.168.9.0/24 back via OPNsense's `172.31.255.2`, so both directions cross the Flint. The Proxmox host is reached over its VLAN 20 leg. Until then OPNsense source-NATed it to 192.168.1.2, because the home router dropped the home hosts' replies it routed back without having seen the opening packet (tested 2026-11-22). Since ADR-0050 (2026-12-16) traffic the homelab VLANs start toward London keeps its own address too; until then OPNsense source-NATed it to its tunnel address `10.3.2.1`. ha-london trusts `10.0.0.0/8` as a proxy, so Traefik's requests from the node addresses pass. |
| Kitchen camera off the internet | traffic rule `kitchen_cam_no_wan` ("Kitchen camera: no internet"): from `lan` to `wan`, MAC 28:ad:40:0a:b9:e1, REJECT, IPv4 and IPv6 | LuCI → Network → Firewall → Traffic Rules; `provision.sh` warns if the rule is missing | The VStarcam C7835WIP (Frigate camera `london_kitchen`, "Day timeline" below) calls its maker's P2P cloud (47.254.27.19 TCP 2999, 119.23.133.106 UDP 32100). Since 2026-12-05 (Viktor) it reaches nothing outside the flat. Frigate in Sofia still opens RTSP to it over the tunnel. Its admin password is in Vault `secret/viktor`, key `london_kitchen_camera_password`. |
| Dell worker lease | `dell-worker` 48:89:e7:18:0e:66 → 192.168.8.20 | the Device registry (Site reservation) | The Ubuntu worker on the Dell Precision registers this address as its node IP (ADR-0045). Fedora and Windows on the same laptop use private Wi-Fi addresses and get ordinary leases. |
| SSH and admin page on WAN | open to every source; SSH takes keys only (`PasswordAuth` and `RootPasswordAuth` off) | LuCI → System → Administration → SSH Access (password logins off) and SSH-Keys; `provision.sh` warns if SSH offers anything but `publickey` | Open by Viktor's call (2026-09-27) so the router stays reachable over IPv6 when the tunnel is down. Over IPv4 the WAN is behind the ISP's CGNAT, but over IPv6 the whole internet reaches both ports: in the 30 days to 2026-11-22 scanners from DigitalOcean, IONOS and China Telecom connected to SSH, and none got past authentication. Password login went off on 2026-11-22 (Viktor). Until 2026-12-05 `provision.sh` replaced the key list from the repo on every run; the list now lives on the router only. |
| WAN brute-force bans | A source that opens 5 new SSH connections within 60 s is dropped on SSH for 24 h; 20 new admin-page connections within 10 s drop it on 443 for 1 h. Each new attempt during a ban restarts the timer. Sofia's IPv6 ranges (`2001:470:5a7f::/48`, `2001:470:6f:43d::/64`) are exempt | firewall include `/etc/firewall.bruteforce` from `scripts/london-flint/wan-bruteforce.sh`, kept across upgrades via `/etc/sysupgrade.conf`; set by `provision.sh` | Kernel `recent` lists, IPv4 and IPv6, WAN (`eth1`) only, so the tunnel and the LAN are never counted. The exemption keeps `provision.sh` working over IPv6, which opens about ten connections in a row. Chosen over fail2ban and CrowdSec, which would need Python or a Go agent on a router with about 480 MB free, and which a firmware upgrade removes. A ban logs `wan-bruteforce ban ssh` or `ban admin` (kernel, `{job="syslog", host="flint-london"} |= "wan-bruteforce"`). Lift one with `echo -<address> > /proc/net/xt_recent/bf_ssh_ban` (or `bf_admin_ban`). Tested 2026-11-22 with the exemption removed: the 5th SSH connection and the 20th admin request from the devvm timed out. |
| IPv6 | Native with the delegated /56 (set 2026-10-02) | GL → Network → IPv6 | Real addresses skip NAT and the ISP's IPv4 CGNAT. |
| Tunnel MTU | `wireguard.peer_855.mtu '1350'`, as on OPNsense's `wg0` | GL's VPN client page shows it; `provision.sh` sets it | 1280 bytes of IPv6 pod packet plus 70 bytes of IPv6 VXLAN, so Calico's IPv6 traffic to dell-worker is never fragmented (`vpn.md`, "MTU"). Below 1280 Linux keeps no IPv6 on `wgclient1`; at the old 1200 the tunnel carried none. |
| Router's own traffic to ha-sofia | IPv4 rule `router_to_ha_sofia_via_tunnel`: from loopback, to 192.168.1.8/32, table 1001, priority 5991 | `provision.sh` | The Mosquitto bridge that brings in `frigate/reviews` connects to 192.168.1.8:1883, which only the tunnel reaches from London (Sofia admits 10.3.2.6). mosquitto 2.0.15 ignores `bridge_bind_address`, so the rule picks the path and the source. |
| IPv6 for dell-worker | London's `2001:470:5a7f:8::/64`, carved from Sofia's HE /48. `wireguard.peer_855.allowed_ips` adds `2001:470:5a7f::/48`; rule6 `london_v6_from_dell` (from the /64, table 1001, priority 5989) and `london_v6_to_dell` (to the /64, table main, 5988); route6 `sofia_v6_via_tunnel` (the /48 on `wgclient1`, table 1001) and `dell_worker_v6` (`::20/128` via the Precision's static link-local `fe80::8:20` on `lan`) | `provision.sh` sets all of them, so GL restarts and reboots keep them (netifd owns rule6 and route6 sections) | Only dell-worker's Calico IPv6 address, `2001:470:5a7f:8::20`, lives in the /64; it sits on the Precision's dummy `k8s-v6`, and its Wi-Fi routes the /48 to the Flint's link-local address (`playbooks/host_vars/dell-worker.yml`). The rules match by source and destination, not GL's `dst_net10_6` set, which stays empty: that set would send every household device's IPv6 to Sofia into the tunnel, where OPNsense admits only the /64, and break their IPv6 to Traefik. The 5988 rule sits ahead of GL's mark rules at 6000, which would send replies from Sofia to table 1001. No RA announces the /64 and `br-lan` holds no address in it, so no household device gets one. GL's IPv6 switch for the VPN client (`ipv6_enable`) stays off for the same reason. |

## Device roles

Every London device is a guest unless the **Device registry** (the wifi app,
`stacks/wifi`) gives its **Known device** a role. The role decides which
connections a device may open to Sofia. Sofia can still open connections to
every device, because replies are ESTABLISHED and never reach the role check.
Roles belong to the Known device, not to one MAC, and are the same at every
site (`GLOSSARY.md`, "Device identity across sites"). London is the one site
that enforces them: it is a managed site in enforce mode. Sofia's agent runs
with a manage conf and follows the registry: no rules while the site is at
observe, log mode (counted, nothing blocked) once an admin flips it to manage
(`docs/architecture/networking.md`, "Sofia home router").
Decisions: ADR-0059; the London roles themselves came from
`docs/plans/2026-11-22-london-network-roles-design.md`. Spec: Forgejo
`viktor/wifi`, `specs/001-device-registry/`. Operations:
`docs/runbooks/site-agent.md`.

People open the registry on `devices.viktorbarzin.me`. The old name
`wifi.viktorbarzin.me` redirects pages to the same path and query on the new
name, and keeps serving `/api/` without a redirect, because site-agent's curl
calls `/api/router/` there and does not follow redirects.

```mermaid
flowchart TD
  person[Person or Viktor] -->|"sign in, claim, rename, move a device"| app["Device registry<br/>devices.viktorbarzin.me, stacks/wifi<br/>(router API on wifi.viktorbarzin.me)<br/>(10.0.20.215)"]
  agent["site-agent on the Flint"] -->|"GET format=3, long poll up to 50 s"| app
  agent -->|"PUT report: leases, host sections,<br/>would-block counts"| app
  agent --> state["/etc/site-agent.state"]
  state --> inc["firewall include<br/>/etc/firewall.site-agent"]
  inc --> sets["ipsets sa_admin, sa_storage, sa_iot,<br/>sa_infra_ha, sa_infra_k8s, sa_media"]
  sets --> chain["chain site_agent<br/>(one jump: 192.168.8.0/24 to wgclient1)"]
  agent --> hosts["dhcp host sections by MAC<br/>(names, Site reservations)"]
  hosts --> dns["phpipam-import:<br/>name.viktorbarzin.lan"]
  agent -->|"presence, retained"| mq["Mosquitto on the Flint<br/>192.168.8.1:1883"]
  mq --> ha["ha-london MQTT integration"]
  sofia["ha-sofia's Mosquitto<br/>192.168.1.8:1883"] -->|"bridge in: frigate/reviews only"| mq
```

The role table is one list in the wifi app (`src/lib/roles.ts`,
`ROLE_GRANTS` and `EVERYONE_GRANTS`). The registry sends it to the router as
`all` and `role` lines, so the agent holds no address of its own.

| role | reaches in Sofia | given by |
|---|---|---|
| admin | everything | sign-in by a member of `london-admin`, or Viktor on `/admin` |
| storage | 192.168.1.13 TCP 445 | sign-in by a member of `london-storage`, or Viktor |
| infra-ha | 192.168.1.127 TCP 2049 (backups), 10.0.20.200 TCP 19532 (journal upload), 8554 and 8080 (vacuum camera), 5432 (history database), 10.0.20.100 TCP 6443 (k8s API, to switch the vacuum camera on and off), 10.0.20.203 TCP 443 (Frigate camera events, "Day timeline" below) | Viktor (ha-london) |
| infra-k8s | 10.0.20.0/24 | Viktor (dell-worker) |
| media | 10.0.20.203 TCP 443, Traefik's web services | Viktor (the projector, portal-london for ImmichFrame, the tablet) |
| iot | nothing beyond what every device reaches | Viktor (plugs, air sensor) |
| guest | what every device reaches (below) | default |

Every main-LAN device, whatever its role, reaches the sign-in page
(10.0.20.215 TCP 443), `alloy-syslog` (10.0.20.208 TCP 514, since 2026-12-14,
for Anca's laptop probe below) and Traefik (10.0.20.203 TCP 443, since the
registry, because Sofia's split-horizon DNS points web services there;
Viktor, 2026-12-26). So media adds nothing over guest in London today. Every
role still has at least one `role` line (iot's repeats the sign-in page),
because the agent refuses a body in which a device's role has none.

**Role requests and temporary roles.** Besides their own group's role, a
signed-in person can ask for any role on the device they are on or on a
device they own (a **Role request**, `GLOSSARY.md`), with an optional reason
and end date, on `/request`. A device has at most one open request; a new one
replaces it. A person the registry does not know yet may ask too, for the
device they are on only, and approving that first request also adds them to
the app's users group in Authentik. Viktor decides on `/admin/requests`:
approve as asked, approve with another role or end date, or refuse with a
note. An approved request changes the device's role exactly like a role set
by hand, so the router picks it up on its next poll. A role approved with an
end date is temporary: the registry stores the role the device had at
approval, and its end-date loop (every minute, env `ROLE_EXPIRY`) puts that
role back once the date passes, also after a restart. Any later role change by
hand clears the end date (`role.hand-change-cancels-end`). Each new request
mails the admins (`ADMIN_EMAILS`, from the Authentik users behind
`admin_user_pks`), and each decision mails the person when the registry knows
their email address; mail goes from `noreply@viktorbarzin.me` through the
in-cluster mailserver, and a failed send never blocks the request. The
`/access` page shows what each role reaches on every house's networks, read
from phpIPAM's subnets and their `custom_registry_kind` field every 30
minutes through the read-only API app `wifi` (env `NETWORK_READ`;
`docs/architecture/networking.md`, phpIPAM). Spec: user stories 9 and 10 of
`specs/001-device-registry/`.

**The guest network.** br-guest (192.168.9.0/24) has no SSID today, but its
zone forwards to `wgclient1`. Two static firewall rules that `provision.sh`
writes, independent of the agent, keep it closed: `sa_guest_signin` accepts
TCP 443 to 10.0.20.215, then `sa_guest_tunnel` rejects everything else into
the tunnel (`role.guest-network-closed`). Guests do not get the syslog or
Traefik exceptions.

**Mode.** London's mode is a site setting in the registry (`sites.mode`,
changed on its sites admin page), `enforce` since 2026-11-22 18:10 UTC after
three hours of `log` (Viktor cut the planned week short). In enforce mode the
chain rejects each blocked connection and logs it with prefix
`site-agent-blocked` (kernel, rate-limited to 20 a minute). Read them with
`homelab logs query '{job="syslog", host="flint-london"} |= "site-agent-blocked"'`.
In log mode nothing is blocked: the chain adds each connection enforce would
cut to the counting ipset `sa_wb` (source, port and destination, with
counters, no rate limit), and the agent reports the counts to the registry
every 5 minutes as `block` lines (`role.log-would-block`). To let a role reach
one more service, change its grants in `src/lib/roles.ts` in the wifi app and
deploy the app; the router applies the new table on its next poll, with no
`provision.sh` run.

**Open connections.** The roles decide which connections a London device may
open. The chain's first rule lets every TCP packet other than a SYN through,
so a connection that is already open survives a firewall reload. GL reloads
the firewall on every WAN lease renewal, which loses conntrack state, and the
next packet of an open connection then arrives as NEW. Before 2026-12-05
(infra#231) the chain rejected those packets: Sofia-initiated sessions to
devices with no role were cut several times a day, e.g. the devvm's session to
the iOS rig phone. A device whose role changes is the exception. The agent
compares each new state with the last one, deletes the connections to
`SA_HOMELAB_NETS` of every MAC whose role changed and puts the MAC in the
ipset `sa_changed` for an hour, which the first rule skips, so those
connections meet the role rules again and stay closed
(`role.change-cuts-connections`). UDP is not covered. Tested 2026-12-05 from
the devvm to the projector (role media) by deleting the conntrack entry and
letting the projector send first: delivered with the rule, 7 rejects and
nothing delivered without it.

**One jump, only while the agent runs.** The firewall include rebuilds the
sets and the chain from `/etc/site-agent.state` on every reload, then adds
exactly one jump from `forwarding_lan_rule`,
`-s 192.168.8.0/24 -o wgclient1 -j site_agent`, for connections a main-LAN
device starts into the tunnel, and only while the pid in
`/var/run/site-agent.pid` is alive. It first deletes every jump to
`site_agent` it finds, whatever its spec. The agent removes the jump when it
stops. With no live agent the main LAN is unenforced rather than every device
a guest (`role.agent-down-fails-open`); the guest network stays closed by its
own rules. `provision.sh` reports the agent as missing unless
`site-agent status` shows log or enforce with `jumps=1`. While
`/etc/site-agent.force-log` exists, enforce is applied as log
(`docs/runbooks/site-agent.md`, "Effective mode").

**iot is only a label.** The closed MediaTek driver drops client-to-client
frames inside the radio when isolation is on (`iwpriv ra0 set NoForwarding=1`),
and they never reach `br-lan`, although the bridge port has hairpin mode on
(tested 2026-11-22, ha-london to plug-livia). So the Flint cannot keep iot
devices away from laptops on one SSID (`role.leaves-lan-only`).

**Pieces on the router.** All are installed by `provision.sh` and listed in
`/etc/sysupgrade.conf`:

| file | role |
|---|---|
| `/usr/bin/site-agent` | the agent (`scripts/site-agent/site-agent.sh`, tests in `scripts/site-agent/test.sh`) |
| `/etc/init.d/site-agent` | procd service with two instances: `run` (the registry sync) and `presence` |
| `/etc/hotplug.d/dhcp/90-site-agent` | sends the report when a lease starts, changes or ends |
| `/etc/firewall.site-agent` | firewall include (uci `firewall.site_agent`) that runs `site-agent firewall` on every reload, and enables and starts the agent if it is not running |
| `/etc/site-agent.conf` | `SA_SITE=london`, `SA_URL`, `SA_MANAGE=manage`, `SA_EGRESS=wgclient1`, `SA_LAN_CIDR=192.168.8.0/24`, `SA_HOMELAB_NETS`, `SA_PRESENCE=1`, `SA_MQTT_HOST` |
| `/etc/site-agent.token` | bearer token (mode 600), from Vault `secret/wifi` `router_token_london` |
| `/etc/site-agent.state` | the last applied `mode`, `all`, `role`, `dev` and `own` lines; the include rebuilds the rules from it at boot, before the first poll |
| `/etc/site-agent.hosts` | the host lines of the last good reservation apply; a MAC the registry later drops leaves its section |
| `/etc/site-agent.force-log` | absent; present, it holds log mode whatever the registry says |
| `/etc/site-agent.presence` | the trackers published, so a reboot does not leave a stale one |
| `/etc/site-agent.mqtt/mosquitto_pub` | the agent's MQTT login as a `mosquitto_pub` options file, so the password is never on a command line |
| `/etc/rc.d/S99site-agent` | boot link of the service; listed in `sysupgrade.conf` too, because sysupgrade keeps the init script but not its link |
| `/etc/mosquitto/mosquitto.conf`, `/etc/mosquitto/passwd` | the broker for presence and the Frigate bridge (below); both mode 600, because the conf holds the bridge password |
| uci `firewall.sa_guest_signin`, `firewall.sa_guest_tunnel` | the guest network's static rules |

The report the agent sends holds the dynamic range, the DHCP leases and
neighbour entries for MACs without a lease (ha-london has a fixed address),
every main-LAN dhcp host section whatever its name, and in log mode the
would-block counts. A lease or neighbour entry is reported only while its MAC
is here, associated or a live (`REACHABLE`, `DELAY`, `PROBE`) neighbour, so a
lease left by a device that has gone is not a sighting (`device.sightings`). It goes when the registry answers `set needed`, after a
DHCP event, and at least every 5 minutes. The poll carries a hash of the
router's host sections, so the registry sees a reservation made in GL's UI.
On `set needed` the agent reports before it applies the body's host lines,
so the registry imports that edit before its own lines could overwrite it
(`docs/runbooks/site-agent.md`, "What it does").
When the app or the tunnel is down, the agent keeps its last state and
retries every 5 to 60 seconds. `SiteAgentSyncStale{site="london"}` fires after
10 minutes without a sync, held back while `LondonTunnelDown` fires.

**Device names and Site reservations.** A Known device gets one name at
every site, and a named device a fixed address at London (a **Site
reservation**, one per MAC). Viktor sets them on the registry's admin pages;
an owner renames their own devices, and a signed-in person claims an
unowned device from the page for the device they are on
(`edit.claim-unowned`). Each `host` line
the registry sends (`host <mac>[,<mac>...] <ip> <name|->`) is applied to the
section that already holds one of its MACs, whatever its name: the old
`lr_<mac hex>` sections and GL's anonymous ones stay and are edited. A line
with no section gets `dr_<first mac hex>`. A MAC that the last applied set
(`/etc/site-agent.hosts`) held and the registry dropped leaves its section;
a MAC the registry never sent stays. The agent
stages the change, renders it into a copy of each dnsmasq config and runs
`dnsmasq --test`; a failure rolls the change back and is reported, because
dnsmasq 2.85 does not start with two reservations of one address
(`sync.never-breaks-dhcp`). The agent records a version only once its
reservations applied, so a refused or failed apply is fetched and tried
again on the next poll. phpipam-import then publishes
`<name>.viktorbarzin.lan` as the registry holds it within minutes (the
registry starts it when a name or an address changes;
`docs/architecture/dns.md`, "London devices"). A new fixed address
takes effect when the device next renews its lease. Fixed addresses are for
devices that something else reaches by address: the plugs (Home Assistant),
the projector, dell-worker (its Kubernetes node address) and the iOS rig
phone (`iphone-london`, 192.168.8.205) and the Mac the rig drives
(`mbp-london`, 192.168.8.199). The registry refuses a name another device
has, a name on its reserved list, and an address another MAC holds.

The registry took over the wifi app's London tables: each device became a
Known device with one MAC, and every name moved unchanged. The registry
never adds a site suffix, and a name a person chose may name a site:
`projector-london`, `iphone-london` and the other London-only devices keep
their names, so nothing that uses them changes.

**MACs.** Apple devices use one private MAC per SSID, and a new MAC starts a
new unnamed Known device. The registry suggests a **Device merge** (same
announced hostname, ignoring generic ones) and a person confirms it; the
merged device keeps both MACs and their history (`merge.keeps-history`). Set
"Private Wi-Fi Address" to Fixed for `5G-Tower` on iPhones and Macs all the
same: Rotating changes the MAC too.

**Presence.** The `presence` instance reads the Wi-Fi association lists
(`iwinfo <iface> assoclist`) and the neighbour table every 30 seconds and
publishes one retained MQTT discovery `device_tracker` per owned Known device
to the Mosquitto on the Flint: `home` while any of its MACs was seen in the
last 10 minutes, else `not_home`. Topics: `homeassistant/device_tracker/kd/<device-id>/config`
(unique_id `kd_<device-id>`), `devices/<device-id>/state` and
`devices/<device-id>/attributes` (`macs`, `owner`, `last_seen`). It works from
the `own` lines in the state file, so it keeps working with the registry or
the tunnel down (`presence.local`), and it clears the tracker of a device
merged away or no longer owned (`presence.follows-merge`). Mosquitto
(`mosquitto-nossl`) listens on 127.0.0.1 and 192.168.8.1 port 1883, with no
anonymous login and two users: `site-agent` and `ha-london`, which
ha-london's MQTT integration uses. The WAN and guest zones drop 1883.
`/etc/mosquitto/passwd` (mode 600) holds the passwords in plain text:
`mosquitto-nossl` is built without OpenSSL and compares the file as written,
so a hashed line from `mosquitto_passwd` never matches.

**Frigate bridge.** The same broker bridges in one topic, `frigate/reviews`,
from ha-sofia's broker (the HAOS Mosquitto add-on at 192.168.1.8:1883, where
Frigate in the Sofia cluster publishes). ha-london's kitchen alert triggers
on it instead of polling Frigate's API. The bridge logs in as
`frigate-london-bridge` (password Vault `secret/wifi` `mqtt_london_bridge`, a
login in the add-on's `logins` list). The router's own traffic to
192.168.1.8 takes the tunnel table by the uci rule
`router_to_ha_sofia_via_tunnel` (priority 5991), so it leaves as 10.3.2.6;
`bridge_bind_address` has no effect in mosquitto 2.0.15. Nothing goes out. The add-on has no ACL file, so
the login itself could read other topics; the direction `in` and the single
topic are set on the London side. Check: `netstat -tn | grep 192.168.1.8:1883`
on the router, or `mosquitto_sub -h 192.168.8.1 -u ha-london -P ... -t frigate/reviews -v`.

**Checks.** On the router: `logread -e site-agent | tail`,
`/usr/bin/site-agent status` (`mode=enforce jumps=1` while the agent runs),
`cat /etc/site-agent.state`, `ipset list sa_admin`, `iptables -S site_agent`,
`iptables -S forwarding_lan_rule`, `uci show dhcp | grep -e lr_ -e dr_`. `provision.sh` checks the agent,
its single jump, the guest rules and Mosquitto at the end of every run. In
the app: `/` shows the device you are on, and `/admin` lists every device.
More in `docs/runbooks/site-agent.md`.

## BitTorrent

The flat's ISP objects to BitTorrent, and no London device should torrent.
Stremio's shared account shows torrent rows on every device (Viktor), but
they play from the Sofia streaming server: the "P2P via Sofia" addon
(`stacks/servarr/aiostreams`, `files/p2p_row.py`, host
`aiostreams-p2p.viktorbarzin.me`) turns each torrent row into an HTTPS row
whose video it relays from the `stremio` server in the cluster, which
torrents on the Sofia line. Viktor's main AIOStreams config returns no torrent
rows, and the hourly `stremio-torrent-guard` task (a Loop in the aiostreams
pod) alerts
`StremioTorrentRowsOnAccount` if any addon on the account returns one again.

As a net under that, GL's DPI agent netifyd has a flow action of ours,
`london-bittorrent` (target `ctmark_london_bittorrent`, in
`/etc/netifyd/netify-proc-flow-actions.json`), with criteria in
`/etc/netifyd/nfa-block.d/20-london-bittorrent.conf`:
`protocol == 'bittorrent'`, `application == 'netify.bittorrent'` and
`'netify.utorrent'`. It marks such a flow with connmark 0x1000000. The chain
`london_bittorrent` (`scripts/london-flint/london-bittorrent.sh`, tests in
`london_bittorrent_test.py`, firewall include `/etc/firewall.london-bittorrent`),
first in `FORWARD` for IPv4 and IPv6, lets a marked flow into `wgclient1` or
the LANs and rejects it on the WAN, logging `london-bittorrent-blocked`.
netifyd recognises a flow from its first payload, so the first handshake
packet of each connection still leaves, and torrents it cannot recognise are
not blocked. Tested 2026-11-23 from ha-london: three connections sending a
BitTorrent handshake to portquiz.net:6881 were all marked, and their later
packets were rejected.

The criteria grammar is netifyd's: an unknown name such as
`detected_protocol` is a parse error that stops netifyd (traffic still flows,
its queue has `--queue-bypass`), so check `logread -e proc-nfa` after a
change. GL stops netifyd when QoS, flow statistics and content protection are
all off in its UI, and a firmware upgrade reinstalls it: `provision.sh`
restores the action, and its last check fails while netifyd is not running.

History: on 2026-11-23 media players briefly sent all their traffic through a
NordVPN tunnel on the Flint (`london-nordvpn`, with a kill switch, an
IPv4-only DNS forwarder and a watchdog). Two reviews found it fragile (MAC
membership empty at boot, kill switch after the ESTABLISHED accept, IPv6
refused, a shared NordLynx key), and P2P via Sofia replaced it the same night.

## DPI

Since 2026-12-04 (Viktor asked) the Flint sends what its DPI agent sees to
netsec, the ClickHouse database that holds Sofia's network records, so
London traffic is visible per device the way Sofia's is.

```mermaid
flowchart LR
  ND["netifyd 5.2.9<br/>GL's DPI agent"] -->|core plugin, stream-flows<br/>127.0.0.1:1781| F["london-netify flows"]
  ND -->|GL aggregator, every 15 s<br/>127.0.0.1:1780| A["london-netify apps"]
  DM["dnsmasq<br/>--log-queries=extra"] -->|logread -f -t| D["london-netify dns"]
  F & A & D -->|POST line batches, tunnel<br/>10.0.20.211:5141| V["netsec Vector<br/>source london"]
  V --> CH[("netsec.london_flows, london_flow_ends,<br/>london_apps, london_dns + *_hourly")]
```

- **What netifyd records.** The core plugin (`proc-core`, GPL; GL's licence
  covers only the aggregator and flow actions, and the core plugin needs
  none) streams one record per connection. `london_flows` keeps the one sent
  when classification completes: device MAC and address, the remote end, the
  protocol and app (`netify.facebook`), the TLS SNI, the HTTP host, the name
  dnsmasq resolved for the address, JA4 and nDPI's risk score.
  `london_flow_ends` holds each connection's byte and packet totals when it
  ends, joined on `digest`. `london_apps` is GL's own per-app byte count per
  device for each 15 s interval, the numbers behind GL's per-app stats page.
- **Why MACs matter.** netifyd records the device's real MAC, so one device
  stays one row key across its rotating IPv6 addresses. It also sees devices
  that never ask dnsmasq: on the first day, anca-mba-london (DNS over HTTPS and
  WARP), the Mac's plain DNS to 1.1.1.1 and the Portal's DNS over TLS.
  `london_dns` has client addresses only; match them to a MAC through
  `london_flows` or `london_apps` (query in `docs/runbooks/network-ids.md`,
  "London DPI").
- **What it cannot see.** An encrypted ClientHello (ECH) hides the SNI, and
  iCloud Private Relay and VPNs hide everything past the relay; such
  connections show only the relay's app and address. Encrypted DNS is not
  decoded, only seen as a connection.
- **What it leaves out.** Connections that come in from Sofia over the tunnel
  (`wgclient1`, MAC `00:00:00:00:00:00`) are dropped on the router. On
  2026-12-05 they were 80% of all flows (32,924 of 41,217 in an hour), nearly
  all the devvm's iOS rig polling iphone-london on a new port each time. They
  say nothing about London's devices. Their purge record names no interface, so the filter keeps
  their digests until it arrives.
- **Config.** `provision.sh` adds a second sink-socket channel `flows`
  (`tcp://127.0.0.1:1781`) to `/etc/netifyd/netify-sink-socket.json`, writes
  `/etc/netifyd/netify-proc-core.json` with that channel as its only sink,
  and sets `enable = yes` in `plugins.d/10-netify-proc-core.conf`. The stock
  core config also sent to `sink.netify.ai`; this one does not. All three
  files are in `sysupgrade.conf`, and `provision.sh` restores them after a
  firmware upgrade either way.
- **Shipper.** `scripts/london-flint/london-netify.sh` (tests in
  `london_netify_test.py`), installed as `/usr/bin/london-netify`, procd
  service `london-netify` with one instance per kind. jq trims each netifyd
  record; busybox awk batches the lines and posts them with curl every 5 s or
  500 lines, whichever comes first, counted when a line arrives. A batch that
  fails (tunnel down, Vector down) is dropped, and the log says
  `london-netify: <kind>: posts ... fail` once and
  `posts work again, N lines dropped` when they return. Nothing is buffered
  on the router. procd keeps its services in its own process group, so the
  script builds its pipeline from FIFOs and stops every stage itself.
- **Cost.** Measured on 2026-12-04: netifyd at 2% CPU and 40-48 MB RSS with
  the core plugin on; about 7 connection records and 10 DNS lines a second in
  the evening; the router had 560 MB available afterwards. In ClickHouse a
  flow row takes about 17 bytes and a flow-end row about 14.
- **Alert.** `NetsecLondonStale`: no row written for flows, apps or DNS in
  30 minutes, unless the tunnel is down.

## Egress proxy

tinyproxy on the router, port 8888, lets a cluster workload send a request
from the flat's address (Hyperoptic, AS56478, a residential network whose address changes)
instead of Sofia's. Its one user is Basket: the worker and its fetch sidecar
get `LONDON_PROXY_URL=http://10.3.2.6:8888` (`stacks/basket/worker.tf`) and
use it only for Sources whose `egress` is `london`, for sites that refuse
Sofia's address. No Source is set to `london`: Sainsbury's, the case it was
built for, refused the London address too and is read through chrome-service
instead (`docs/architecture/basket.md`).

| Setting | Value | Why |
|---|---|---|
| Allow | `10.0.20.0/24` only | Pod traffic reaches the router over the tunnel from its node's address (Calico masquerades it). LAN and Tailscale clients reach the port and get tinyproxy's 403 |
| ConnectPort | `443` | HTTPS tunnels only |
| Headers | `XTinyproxy 0` | HTTPS goes through CONNECT, so the site sees the client's own TLS and headers; tinyproxy 1.10 adds `Via` only to plain HTTP requests |
| Logs | syslog, level `Connect` | One line per connection in `{job="syslog", host="flint-london", app="tinyproxy"}` |

The WAN zone drops 8888. The proxy's own requests leave by the WAN, so it
works whenever the tunnel is up; with the tunnel down Basket's London Runs end
`failed` and `BasketSourceStopped` fires. The flat's address is shared with
the household, so a site that blocks the proxy blocks the flat too: Basket
sends one attempt per Run and stops at the first 401, 403 or 429.
`provision.sh` installs the package and writes `/etc/config/tinyproxy`.

## Monitoring

| piece | where | what |
|---|---|---|
| node exporter | package `prometheus-node-exporter-lua` (+ `-wifi_stations`, `-netstat`, `-openwrt`), `listen_interface '*'`; collector `scripts/london-flint/thermal.lua` copied to `/usr/lib/lua/prometheus-collectors/` | Prometheus job `flint-london` scrapes `10.3.2.6:9100`. The WAN zone drops 9100; the tunnel zone accepts it. The `wifi` collector is left out because the MediaTek iwinfo backend lacks noise/quality/bitrate. `wifi_stations` packet counters read 0 on this driver; signal and rates are real. The opkg feed (exporter 2022.04.18) has no thermal or hwmon collector, so `thermal.lua` exports `node_thermal_zone_temp{zone,type}` in °C, the Go node_exporter's name (one zone, `cpu-thermal`, since 2026-11-22). Load, memory and CPU temperature are kept here, not in ha-london's history. |
| tunnel ping | blackbox job `london-flint-icmp`, 30 s | `LondonTunnelDown` after 10 minutes |
| drop probe | package `london-drop-probe` 0.6.3, built by `scripts/london-flint/build-ipk.py`, installed by `scripts/london-flint/provision.sh`, a procd service shown in LuCI → System → Startup | HTTP checks to http://1.1.1.1 and https://8.8.8.8, and over IPv6 to Cloudflare and Google, every 10 s (every 2 s after a failure); a fresh name (`probe-<time>.viktorbarzin.me`) resolved through dnsmasq every 30 s. A drop is 30 s or more: `layer=internet`/`gateway` (IPv4), `ipv6` (IPv6 failing while IPv4 works, since 0.5.0), `dns` (lookups through dnsmasq failing while HTTP works). Snapshots routing/kmwan/DPI-queue state and pushes one event per drop to Loki (`{job="london-drops", source="flint"}`) after the path returns; the queue survives reboots in `/root/drop-probe.queue` (written only when a drop ends). Every 5 minutes it also pushes the IPv4/IPv6 neighbour tables and DHCP leases as `{job="london-neigh"}`, which the DNS digest uses to name devices. Since 0.6.0 each check also asks Loki's `/ready` over the tunnel. When it answers again after failing, the probe waits 20 s and looks in the ring for a forwarder reconnect (`Logread connected to`) since the outage began. If there was one, it pushes the ring's lines from the start of the outage to the reconnect with their original timestamps as `{job="syslog", host="flint-london", source="backfill"}`; if not, TCP delivered everything and nothing is pushed. Either way one summary line (`drop-probe backfill:`) records the outage, what was done, and whether the ring still reached back to the start of it. Tested 2026-10-03 with a simulated outage both ways (connection surviving, and killed by lowering `tcp_retries2` for the test). History: ping-based 0.1.x produced false drops; the cron-driven 0.1–0.3 missed every other minute; 0.4.x queried AdGuard directly for DNS, skipping dnsmasq. |
| alerts | Loki rules `LondonInternetDrop`, `LondonDnsFailure` (probe `layer=dns`, split out 2026-10-02), `LondonFirmwareReset`; Prometheus rules `LondonTunnelDown` and `SiteAgentSyncStale{site="london"}`, Loki rule `SiteAgentReservationsNotApplied` ("Device roles", `docs/runbooks/site-agent.md`) | Event alerts go to the `slack-event` receiver: one post per drop, no RESOLVED. |
| DNS digest | CronJob `dns-digest` (monitoring namespace, `stacks/monitoring/modules/monitoring/dns_digest.py`), 08:00 Europe/London; covers Sofia too | Posts to #alerts only when there is something to report: lookups of names on HaGeZi's Threat Intelligence Feeds list (blocked or not, per device), London DNS errors when they point at a real problem (a `config error`, meaning no upstream answered; dnsmasq's concurrent-query limit; or three or more different failing names), names added to `GL_DPI_BLOCK`, and hours in which the query log recorded nothing. Lookups DNS fingerprinting tools send on purpose (`version.bind`, `version.maradns` and similar, from Avast's daily network check on `MGhe`) are left out. Replaced `london-dns-digest` on 2026-11-04, whose "newly blocked by AdGuard" section listed 300 to 760 ad and tracker names a day. It asks Loki for every name London looked up in 24 h (about 2.8k, without the probe's own `probe-<time>` names) and halves the window if Loki's `max_query_series: 5000` is ever exceeded. Details, metrics and alerts: `docs/architecture/dns.md`, "Daily DNS digest". |

The probe pushes to `https://loki.viktorbarzin.lan/loki/api/v1/push`
pinned to Traefik's `10.0.20.203`. It runs on the router itself, so it
leaves as 10.3.2.6. A Mac-side probe (`source="mac"`) ran from 2026-09-28 to
2026-12-05 to catch the Mac's own Wi-Fi and DNS failures; it was removed once
the DNS outages it watched for had stopped.

Since 2026-12-14 the same probe, reworked, runs on Anca's MacBook
(`anca-mba-london`), because she reported internet problems on it that the
Flint's own probe did not see. It is a launchd agent from `dot_files`
(`mac/london-probe`), and it runs only while the laptop's default gateway is
the Flint. Each minute it sends one sample: Wi-Fi channel, signal, noise and
rate, TCP connect time to the Flint and to 1.1.1.1, DNS lookup time through
the Flint, and the VPN interfaces that are up (her work Citrix). It also sends
one event for each drop of 30 s or more, with the layer `wifi`, `internet` or
`client-dns`. Lines go over TCP syslog to `alloy-syslog`, which labels them by
hostname. While the path is down the laptop queues them, and Loki stamps them
when they arrive; each line carries its own time `t`. Nothing alerts on them.

```logql
{job="syslog", host="anca-mba-london", app="london-probe"} | json
```

### Useful queries

```
{job="london-drops"} | json                       # every drop the Flint probe saw
{job="syslog", host="flint-london"} |= "mt7986_dump_ser_stat"   # firmware resets
wifi_station_signal_dbm{instance="flint-london"}  # per-client signal
{job="syslog", host="flint-london", app!="dnsmasq"}               # everything except DNS lookups (since 2026-10-03)
{job="syslog", host="flint-london", app="kernel"}                 # kernel and Wi-Fi driver lines
{job="syslog", host="flint-london", level=~"error|critical|alert|emergency"}  # errors and worse
{job="syslog", host="flint-london", source="backfill"}            # lines recovered after a tunnel outage
```

Backfilled lines carry the router's own `facility.level program[pid]:` prefix
in the line, because they come from the ring rather than through the receiver,
so `app` and `level` filters do not match them; filter them by text instead.

DNS, on demand (dnsmasq `--log-queries=extra` lines: `<serial> <client>/<port> <verb> ...`):

```
{job="syslog", host="flint-london"} |~ " (reply|cached) [^ ]+ is (0\\.0\\.0\\.0|::)$"   # blocked answers
{job="syslog", host="flint-london"} |~ " (reply|config) error is (SERVFAIL|REFUSED)"   # errors; the name is on the query[ line with the same serial. "config error is REFUSED (EDE: network error)" = no upstream answered
{job="syslog", host="flint-london"} |= " ipset add GL_DPI_BLOCK "                     # GL content protection
{job="syslog", host="flint-london"} |= "query[" |= " from 192.168.8.198"             # everything one device asked
{job="london-neigh"}                                                                 # address -> MAC -> hostname snapshots
```

To unblock one name that AdGuard blocks,
add `/<domain>/94.140.14.140` (AdGuard's unfiltered resolver) to the
`server=` list in `scripts/london-flint/provision.sh` and re-run it. Lookups of
that name then go to AdGuard in plain UDP, not over TLS. Do not add it to
dnsmasq's server list in LuCI: GL replaces that list on every boot.

Devices may keep the cached block for up to an hour (AdGuard answers blocks with a 3,600 s TTL).

Client disconnects, on demand (MediaTek driver lines, one per event):

```
{job="syslog", host="flint-london"} |= "Del Sta:"                       # a client left (station removed)
{job="syslog", host="flint-london"} |= "New Sta:"                       # a client joined
{job="syslog", host="flint-london"} |~ "ReasonCode|4Way-MSG1 timeout"   # AP-side deauths, failed handshakes
sum by (mac) (count_over_time({job="syslog", host="flint-london"} |= "Del Sta:" | regexp "Del Sta:(?P<mac>[0-9a-f:]+)" [24h]))  # leaves per client
```

Remote syslog has been complete only since 2026-09-28 10:43 BST (the switch to
TCP); earlier router lines in Loki are a sample.

## After a firmware upgrade

A GL firmware upgrade keeps most UCI settings (everything in the Intended
settings table survived 4.9.1 → 4.11.0; 4.11.3 turned the tunnel masquerade
back on) but removes every package installed with opkg.
On 2026-10-02 that took out the node exporter and the drop probe. Nothing
puts them back until someone runs, from the devvm:

```sh
homelab router apply london
```

It builds the probe package, installs whatever is missing, sets the exporter to
listen on every interface, installs the WAN brute-force bans, the guest
network's rules, Mosquitto, site-agent, the BitTorrent block and the DPI
shipper, and checks from Sofia that the exporter answers, the probe runs, the
bans are loaded, site-agent runs with one jump, the guest network is closed
and Mosquitto listens. It also reports the
UI settings (log ring, SSH login methods, DNS) and prints a `WARNING` line for
any that differ. It sets the tunnel zone's masquerade to off. It is
idempotent, so a second run changes nothing. After an upgrade, also check that the tunnel came up (`ifstatus wgclient1` shows
`"up": true`): on 2026-10-02 a network restart left it `pending` with no
address until `ifup wgclient1`.

An upgrade also drops the `/etc/rc.d` links of services whose files it keeps.
On 2026-12-05 (4.11.3, infra#253) that left the role agent and `london-netify`
off after the 16:17 reboot: the firewall include built the chain with empty
role sets, and in enforce mode every London device was cut off from Sofia
(the Portal frame, ha-london's database and NFS, the admin laptops) until
`provision.sh` ran at 18:26. The role-sync alert and `NetsecLondonStale`
fired. site-agent is built so that this cannot repeat: the include rebuilds
the sets from `/etc/site-agent.state`, which is kept across upgrades, adds the
jump only while the agent runs (so a stopped agent leaves the main LAN
unenforced, not cut off), and starts the agent itself; `provision.sh` keeps
the `site-agent` and `london-netify` links in `sysupgrade.conf`. The upgrade
removes the `mosquitto-nossl` packages, so presence stops until `provision.sh`
reinstalls them. Run `provision.sh` after an upgrade all the same: the opkg
packages need it, and it turns the tunnel masquerade off again. The same upgrade had turned it back on, and it stayed on
until 2026-12-16.

## Rebuilding the probe package

Edit `scripts/london-flint/drop-probe.sh`, bump `PROBE_VERSION` in
`provision.sh`, and run `provision.sh`. To build the package alone:

```sh
python3 scripts/london-flint/build-ipk.py <version> <out-dir>
```

## Home Assistant Pi (ha-london)

ha-london is Home Assistant OS on a Raspberry Pi 3 B (1 GB RAM, 953 MB visible to
Linux with `gpu_mem=16`; 32 GB SD card) at 192.168.8.103, on Wi-Fi. It runs Core 2026.11.0 since 2026-11-05. Its
add-ons include NGINX proxy (`core_nginx_proxy`, "Home Assistant on the London LAN" below), Advanced SSH, which is the access path when Core is down
(`ssh hassio@192.168.8.103`, then `sudo -n`), LED strip (`local_led_strip`,
below) and Journal upload (`local_journal_upload`, below). Whisper, Piper, VS Code and
the ESPHome builder were uninstalled on 2026-11-05 to free memory and disk;
the ESPHome device YAMLs stay in `/homeassistant/esphome`.

| Item | State | Notes |
|---|---|---|
| Power | Tapo P100 "pi living room Tapo P100", `plug-tapo` (192.168.8.108) | Third-Party Compatibility is on (Tapo app, Tapo Lab), so it speaks KLAP and python-kasa can switch it from the devvm: `kasa --host 192.168.8.108 --username <u> --password <p> off`, then `on`. The working login is the Vaultwarden item `www.tplinkcloud.com`. |
| Wi-Fi | USB adapter TP-Link TL-WN722N v1 (Atheros AR9271, `ath9k_htc`), interface `wlu1u3`, MAC `c4:e9:84:10:52:c8`, static 192.168.8.103/24 on `2.4G-Tower`, set with `ha network update wlu1u3` | The onboard chip is off (`dtoverlay=disable-wifi` in `/mnt/boot/config.txt`). Plug the adapter in before power-on: HAOS detects it only at boot. Without it the Pi has no network until the overlay line is removed from the SD card's boot partition. Since 2026-11-21 the card runs on the board that was rpi-london (onboard MAC `b8:27:eb:de:b2:36`); the first board (`b8:27:eb:e9:18:92`) is a spare. Onboard Wi-Fi failed on both boards. On the first board the chip stopped under load while the Pi kept running (kernel line `mmc1: Timeout waiting for hardware interrupt`, mmc1 is the SDIO Wi-Fi chip), so the hardware watchdog never fired; it stayed off the network until a power-cycle. On the second board, tested 2026-11-21, there were no driver errors, but from 7 minutes after boot it lost 80 to 100% of packets for stretches of 1 to 3 minutes. The onboard profile `Supervisor wlan0` holds static .103 too, so if onboard Wi-Fi is switched on again, unplug the adapter first: NetworkManager refuses an address another interface already holds. The Flint lease for 192.168.8.103 still names `b8:27:eb:e9:18:92`, which keeps the address reserved. An Ethernet cable is still the most reliable option. |
| Zigbee | USB stick SONOFF Dongle Plus MG24 (EFR32MG24, EmberZNet 7.4.5.0, `cp210x`), `/dev/serial/by-id/usb-SONOFF_SONOFF_Dongle_Plus_MG24_56b4ac163475f011992ca32f1045c30f-if00-port0`, on ZHA (radio `ezsp`) since 2026-12-02 | ZHA formed a new network with the recommended settings: channel 11, PAN ID 0x616F, coordinator IEEE `70:d0:7e:ff:fe:c8:7d:34`. The network key is in ZHA's own storage, so restore the Pi from a backup rather than re-forming the network, or every device must pair again. Pair devices in Settings, Devices, Zigbee, Add device. Plugging the stick in knocked the Wi-Fi adapter next to it: the adapter reconnected three times within 8 seconds each. Pull or push either stick carefully. Memory available stayed about 300 MB after ZHA loaded. No Zigbee device is paired yet, so the ZHA config entry is disabled since 2027-01-01 to save memory (Memory row): enable it in Settings, Devices & services before pairing. |
| Self-recovery | HA automation `wifi_watchdog_reboot` | Every 2 minutes: if `binary_sensor.192_168_8_1` (ping of the Flint) has been off for 6 minutes and the automation has not run in the last 30 minutes, it calls `hassio.host_reboot`. It cannot help while Core is stopped; power-cycle through the plug then. |
| LED strip "Livia" | Local add-on `local_led_strip`, source `ha-addons/led_strip/` in this repo | 150 WS2812 LEDs. Data on GPIO10 (pin 19, SPI MOSI), ground on pin 20; the strip's own 5 V supply is on the Kasa plug `switch.livia_lights_plug`. Boot config has `dtparam=spi=on` and `core_freq=250` (the Pi 3 SPI clock follows the core clock). HA entity `light.livia`, exposed to Alexa as "Livia", dashboard `livia-strip`. Never drive the strip while `switch.livia_lights_plug` is off: an unpowered strip draws power through the data pin. The Pi froze three times on 2026-11-18 while the strip was driven unpowered; the last freeze also followed an out-of-memory kill, so the cause is not proven. The automation `livia_stop_when_unpowered` enforces it; HA side in `packages/livia.yaml` of the ha-london-config repo. Details: `ha-addons/led_strip/README.md`. |
| AirPlay receiver | Local add-on `local_airplay_spotify`, source `ha-addons/airplay_spotify/` in this repo | Shows as "pi-london" in the AirPlay menu (shairport-sync). Spotify Connect was tried and removed on 2026-11-28: Spotify refuses third-party Connect speakers for this account. Plays into the Pi's sound system like the radio, so the Z537 and Follow music work the same (Radio below). About 14 MB of RAM. Details: `ha-addons/airplay_spotify/README.md`. |
| Logs | Local add-on `local_journal_upload`, source `ha-addons/journal_upload/` in this repo | The whole journal (kernel, Core, Supervisor, every add-on) streams to Loki as `{job="systemd-journal", host="ha-london"}`; `container` names the Docker container (`homeassistant`, `hassio_supervisor`, `app_<slug>`), `app` the syslog identifier (`kernel`). The add-on starts the host's own `systemd-journal-upload` with a `/run` drop-in pointing at `10.0.20.200:19532` (receiver `alloy-journal` in `stacks/monitoring`). The upload cursor is kept in RAM (`/run/journal-upload/state`, rewritten every few seconds) and copied hourly and at stop to `/var/lib/systemd/journal-upload/state`, which HAOS keeps across reboots, so a tunnel outage or reboot sends the backlog instead of losing it. After a freeze the saved cursor can be ahead of the new boot's journal (same seqnum ID, lower numbers), which stalled the upload for days (infra#242); since add-on 1.3.0 a start that finds no entry at the saved cursor drops it and uploads from the start of the boot. Since 2026-11-28 (add-on 1.1.0) the Pi's journal lives in RAM, not on the SD card, like the cluster nodes and the Proxmox host: the add-on runs `journalctl --relinquish-var` and a `/run/systemd/journald.conf.d` drop-in caps it at `RuntimeMaxUse=48M` (the journal grows about 11 MB a day, so about 4 days of receiver outage). The on-card journal wrote 0.51 GB a day, 64% of the card's writes after the history move, for about 1.9 MB of log text. When the add-on stops, which a clean reboot does first, it runs `journalctl --flush`, so the logs of a Wi-Fi outage survive the Wi-Fi watchdog's reboot and upload afterwards. A freeze or power cut while the tunnel is down loses the logs not yet uploaded. The first minute or two of each boot, before the add-on starts, still goes to the card. Since add-on 1.4.0 it also writes 0 to `/sys/kernel/mm/lru_gen/min_ttl_ms` at every start: the HAOS default of 4 ms, with swappiness 1, made kswapd call the out-of-memory killer while most swap was free (README "Memory"). Alerts: `HostOutOfMemoryKill` (pages), `HostJournalSilent`. Since 2026-11-19; earlier history is only on the Pi (`/host/logs/boots/-N` through the Supervisor API). |
| Memory | Core uses about 430 to 560 MB, Supervisor about 95 MB, so the Pi depends on swap | Out-of-memory kills hit add-ons first (`oom_score_adj` 200): 91 from 2026-11-05 to 11-11, 4 on 2026-11-19. A profiler run on 2026-11-19 found no leak (object counts flat; Core grew about 25 MB in 6 days); Core is simply large for 1 GB. Fixes on 2026-11-19: `gpu_mem=16` in `/mnt/boot/config.txt` (the Pi is headless; +50 MB for Linux) and the built-in Marketplace (HACS) integration disabled, because it keeps its 6,729-repository catalog in memory. Enable it again to update a custom integration, then disable it. `vm.swappiness` stays at the HAOS default 1. Swap goes first to zswap (compressed RAM, 20% pool); the SD swapfile is written only when that pool is full: check `pswpout` and `zswpwb` in `/proc/vmstat`. `local_led_strip` has the Supervisor watchdog on, so it restarts after a kill. `sensor.home_assistant_core_memory_percent` shows memory live; since 2026-11-22 the recorder keeps no history for it (History row below), so look at past memory and OOM kills in Loki (`{job="systemd-journal", host="ha-london"}`). Never start a second Python in the Core container (`docker exec homeassistant python3 ...`, `ha core check`): the extra few hundred MB froze the Pi until the watchdog rebooted it. Read Core's source from GitHub instead. For the same reason periodic work that does not need the Pi runs in Sofia and talks to Home Assistant over its API: the ha-london-jobs Loop (`stacks/health/ha_london_jobs.tf`) took over the radio's now playing (every minute), the recorder watchdog (every 5 minutes) and the sleep stage cleanup (hourly) on 2027-01-01, about 2,200 Python starts a day on the Pi before. The day timeline sensor (`packages/day_timeline.yaml`, every 15 minutes) still runs on the Pi. Also on 2027-01-01, integrations nobody used were switched off: `configuration.yaml` lists the `default_config` integrations of Core 2026.12 one by one without `cloud` (Nabu Casa was never signed in; Alexa uses our own Lambda), and the ZHA and OpenRouter config entries are disabled (OpenRouter backed only the unused "Gemma 3 27b" voice assistant; the preferred one is Ollama). App memory, in RAM plus compressed swap, fell from about 794 to 712 MB and MemAvailable rose from 304 to 341 MB, one snapshot each. An integration that a later Core adds to `default_config` does not load here until it is added to that list. |
| History (recorder) | Postgres database `ha_london` on the shared CNPG cluster in Sofia since 2026-11-28 (`stacks/dbaas/modules/dbaas/ha_london_db.tf`), reached as `postgresql-lb` 10.0.20.200:5432 through the tunnel; the Flint's infra-ha role allows that port. Static role `ha_london`, password in Vault `secret/viktor` `pg_ha_london_password` (read by the ha-london-jobs Loop) and in the Pi's `secrets.yaml` (`recorder_db_url`); it does not rotate, because the Pi cannot follow the Tuesday rotation. 10 days kept. `packages/recorder.yaml` in ha-london-config sets `db_url`, `commit_interval: 30` and excludes history nobody needs: every `device_tracker` except the four phone GPS trackers the person entities use (`person.*` keeps who was home), plug voltage and current, Livia's power, every Flint sensor (`sensor.gl_inet_mt6000_*`; Prometheus keeps load, memory and CPU temperature, see Monitoring), some Apollo tiles (PM4, pressure, uptime), the HA memory sensors, phone status sensors and three frequent automations. Kept: the Apollo air readings, makeup fridge and water cooler power, every kWh counter, people and Health sensors. `packages/plug_polling.yaml` reads the makeup fridge, water cooler, Jinx and bike charger plugs once a minute: their config entries have "Enable polling for updates" off and the automation `plug_poll_every_minute` refreshes them. Livia stays on the tplink default of 5 s, because its LED add-on must stop as soon as its plug goes off | Moved off the SD card to cut its writes (Viktor). A 10-minute sample on 2026-11-28 with SQLite: card 33.4 KB/s (2.9 GB a day), of which HA Core 16.5 KB/s (56%, mostly the recorder) and journald 9.6 KB/s. The trims of 2026-11-22 came first: before them every entity was recorded and committed every 5 s, 152,482 state rows in 24 h and 53.4 KB/s on the card. **Tunnel outages.** While Core runs, a failed commit drops that batch and the recorder reconnects by itself, so an outage costs only its own history. At startup Core waits for the recorder with no timeout, and the recorder gives up after 10 tries 3 s apart; history then stays off until a restart. Raising the retries would hold all of HA until the tunnel returns, so a watchdog restarts Core instead: the `recorder-watchdog` task of the ha-london-jobs Loop in Sofia (`stacks/health/ha_london_jobs.tf`, `scripts/ha-london/recorder_watchdog.py`, every 5 minutes) reads `max(last_updated_ts)` and, when it is over 15 minutes old and Core has been up over an hour (`sensor.uptime`), calls `homeassistant.restart` over the API. The hour covers Core's own start and allows at most one restart an hour. Until 2027-01-01 the Pi ran this itself (`packages/recorder_watchdog.yaml`, a command-line sensor that started Python every 2 minutes); it moved to cut the Pi's load (Memory row). A SQL-integration sensor does not work for this: when its first connection fails at start it stays unavailable until a restart. Normal running never left 5 minutes without a state row in the 10 days before the move. Tested 2026-11-28 by rejecting the Pi's port 5432 in the Flint's `FORWARD` chain during a Core restart (a rule in the role agent's chain would be flushed within a minute): the recorder gave up, and with history, logbook, energy and `hildebrandglow_dcc`, which depend on it; the rest of HA started normally. `HomeAssistantLondonHistoryStale` (Prometheus, from the CNPG query `ha_london_recorder`) warns after an hour without a row. The nightly `postgresql-backup` dumps the database like every other (`docs/architecture/backup-dr.md`), and the Pi's own backups no longer carry history. **Move or roll back.** The move loaded the SQLite file into tables made by `Base.metadata.create_all` of the same Core version, with one `COPY` per table as `postgres` with `session_replication_role = replica`, then reset each identity sequence to its max + 1; 2.9 million rows took about 60 s. The SQLite file as of the cutover is `pre-postgres-2026-11-28.db.gz` in `/srv/nfs/ha-london-backup` on the Proxmox host. To go back, remove `db_url` from `packages/recorder.yaml` and restart Core: HA starts a new SQLite file (history from Postgres stays behind unless copied back). A recorder change needs a Core restart, done as in `docs/runbooks/london-alexa.md` step 4; confirm the restart by the age of Core's `python3 -m homeassistant` process, because a busy Pi can drop the API call. Validate config with `POST /api/config/core/check_config` on the running Core, not `ha core check`, which starts a second HA and froze the Pi on 2026-11-27 |
| Upgrades | Core image needs about 3.1 GB free at peak | Procedure that worked four times (last 2026-12-31, 2026.11.2 to 2026.12.4, with the add-ons `local_led_strip`, `local_airplay_spotify`, `core_vlc` and `local_journal_upload` stopped during the pull, which left about 550 MB free): stop Core, `nohup docker pull` the image over SSH, `ha core update --version <v> --backup=false`, `ha core start`. Since 2026-12-31 `tplink` is a custom override (`custom_components/tplink`, `TPAP-OVERRIDE.md`) for the Precision's dock plug: update or remove it before a Core upgrade. A UI update with a backup starved the Pi on 2026-11-04. Over SSH, run `ha` inside `bash -lc "..."`: a plain non-interactive command has no Supervisor token and gets `unauthorized`. Add-ons without a published image, such as Version Control (`4ab554b2_home-assistant-version-control`), are built on the Pi: on 2026-11-21 that build with Core running froze the Pi for 14 minutes until the hardware watchdog reset it. Stop Core and `local_led_strip` first; with about 600 MB free the build took 80 seconds. For the OS: stop Core, `ha os update --version <v>`; on 2026-11-21 (18.4 to 18.5) it installed to the other slot but did not reboot by itself, so run `ha host reboot`. The previous OS stays in the other slot as the fallback. |

### Home Assistant on the London LAN

London devices reach `https://ha-london.viktorbarzin.me` on the Pi itself, not
through Sofia. Elsewhere the name goes to Sofia's Traefik, which proxies back
over the tunnel to `192.168.8.103:8123` ("Home Assistant Pi" above).

| Part | Where | Notes |
|---|---|---|
| Split DNS | London Flint dnsmasq: host record `dhcp.ha_london_lan` (A 192.168.8.103) and `server=/ha-london.viktorbarzin.me/` in `/etc/dnsmasq.servers`, both from `scripts/london-flint/provision.sh` | The empty server line keeps the name local, so an AAAA query gets an empty answer and clients use IPv4. A host record or `address=` line alone still forwards AAAA, and clients would prefer Sofia's IPv6 address. `provision.sh` warns when the name does not answer the Pi alone. Devices with their own DNS (DNS over HTTPS, iCloud Private Relay) still go through Sofia, which works, only slower. |
| Guest Wi-Fi | firewall rule `ha_london_guest`: guest to 192.168.8.103 TCP 443 only | The wall panel is on guest Wi-Fi, and the rule lets it use the local path too. |
| TLS | HAOS add-on NGINX proxy (`core_nginx_proxy`) on 443, certificate `/ssl/ha-london/fullchain.pem` and `privkey.pem`, proxying to Core on 8123 | Home Assistant trusts the add-on network `172.30.33.0/24` as a proxy. Since 2026.12 Core keeps its `http` settings in `.storage/http` and ignores the YAML block, so this list changes only through the admin websocket: `http/config/configure` stages a config and restarts Core, and `http/config/promote` keeps it; an unpromoted config reverts after about 5 minutes. Only TCP, so HTTP/3 is not offered on the LAN. |
| Certificate | Its own Let's Encrypt certificate for `ha-london.viktorbarzin.me` alone, issued weekly by the renew-tls pipeline (step `renew-tls-ha-london`) and copied to the Pi by `scripts/ha-london-tls/deploy.sh` (step `deploy-ha-london-tls`) | Not the wildcard, so the Pi never holds the key for every `viktorbarzin.me` name. The pipeline logs in as `hassio` with the key in Vault `secret/ci/ha-london` (`ssh_private_key`, `known_hosts`), authorized in the SSH add-on's options. The script installs and configures the add-on when needed, restarts it only when the certificate or options changed, and fails unless the Pi then serves the new certificate. Its ssh calls have a connect timeout and keepalives, so a Pi reboot during a deploy fails the step within about a minute instead of hanging it. Run it by hand with a certificate and key to repair the Pi. |
| Monitoring | blackbox job `ha-london-local` (module `http_ha_london_local`): `https://192.168.8.103/manifest.json` with SNI `ha-london.viktorbarzin.me`, every 2 minutes | Alerts `HaLondonLocalHttpsDown` (15 minutes), `HaLondonLocalCertExpiring` (under 21 days, so three missed weekly runs), `HaLondonLocalProbeMissing`. |

Through Sofia a request took 0.3 s to the first byte; on the LAN it takes
about 0.01 s. The local path also keeps Home Assistant working in the flat
while the tunnel to Sofia is down.

### Backups

Since 2026-11-11 ha-london's weekly automatic backup (Sunday 05:00 London time,
encrypted, key in Vault `secret/viktor` `ha_london_backup_encryption_password`)
goes to two places: the SD card (`hassio.local`) and the Proxmox host, through
Supervisor network storage (Settings > System > Storage, mount `proxmox`,
backup agent `hassio.proxmox`).

| piece | value |
|---|---|
| mount | NFS `192.168.1.127:/srv/nfs/ha-london-backup`, usage backup. Supervisor mounts it with `softerr,timeo=100,retrans=2` (NFS 4.2), so a stalled tunnel fails a write after about 30 s instead of blocking |
| default backup location | still local (`default_backup_mount` null). Adding the mount made it the default; that was undone so add-on and update backups stay on the card as before |
| retention | 4 copies, per location |
| contents | Core config with `include_database` true (it carries no history since the recorder moved to Postgres), plus an explicit add-on list (`include_all_addons` false): `a0d7b954_ssh`, `5c53de3b_esphome`, `cb646a50_get`, `27a7e4aa_increase_swap_addon`, `a0d7b954_vscode`. Folders: none. An add-on installed later is left out until it is added to the list (Settings > System > Backups > automatic backup settings, or WS `backup/config/update` with `create_backup.include_addons`) |
| left out | `core_whisper` and `core_piper` since 2026-11-04 (about 520 MB of writes). Version Control (`4ab554b2_home-assistant-version-control`) since 2026-12-08 (Viktor): it has no published image, so each backup exported its locally built image, 93 s of the 2.9-minute run on 2026-12-07. The Pi froze at 05:01:30 on 2026-12-06 straight after that export finished, and the watchdog reset it at about 05:11. The config it tracks is in git (ha-london-config). To restore it, install it again from its repository and enter its options again, with the GitHub token from Vault `secret/viktor` `github_pat` |
| missed run | A failed Sunday run is retried at 05:00 the next day (HA's catch-up backup): the 2026-12-06 freeze was followed by a good run on 2026-12-07 |
| export | `scripts/pve-nfs-exports`, clients `10.3.2.6`, the Flint's tunnel address while it masquerades into the tunnel, and `192.168.8.103`, the Pi's own address when it does not, since ADR-0049 (2026-12-16). Until then the export named `192.168.1.2`, because OPNsense source-NATed London traffic to the Sofia home LAN to that address. An export limited to the Pi's own address would refuse it, which is how the Synology mount hung the Pi for 4 minutes on 2026-09-18 |
| config in git | `/config` is a clone of GitHub `ViktorBarzin/ha-london-config`, committed by hand. It pushes over SSH with a per-repo deploy key with write access (`/config/.ssh/ha_london_config_deploy`, mode 600, set in the clone's `core.sshCommand` with `/config/.ssh/known_hosts`; a copy in Vault `secret/ha-london` `config_repo_deploy_key`). No token sits in the remote URL. |
| copies | nfs-mirror carries the directory to sda nightly and offsite-sync (a legacy name for the On-site copy job) to the Synology (`docs/architecture/backup-dr.md`) |
| alert | `HomeAssistantLondonBackupStale` pages when the newest `*.tar` there is over 8 days old or the metric is missing, from `ha-london-backup-status` on the host (hourly, `playbooks/pve-host.yml` tag `ha-london-backup`) |

First run, 2026-11-11 12:56 UTC (`backup/generate_with_automatic_settings`):
256,727,040 bytes, 4.5 minutes in all, of which about 75 s was the copy over
the tunnel. The host copy and the card copy had the same sha256. The Pi kept
answering ping and the API throughout.

The file on the host only started growing in the backup's `finishing_file`
stage, so Supervisor appears to build the archive on the card and then copy
it. The network location therefore does not reduce SD writes; it removes the
card as the only copy.

### Sleep stage cleanup

Since 2026-11-12 a job repairs Viktor's sleep stage history on ha-london every
hour. It ran on the Pi until 2027-01-01 and now runs in Sofia. The iOS companion app (2026.10.3) merges each stage's samples across all
sources. When the Apple Watch and Sleep Cycle both stage a night, a minute that
one calls core and the other deep counts in both sensors. On 2026-11-12 the
stages were 662 min against 488 min of sleep. Sleep Duration is correct, because
the app merges all asleep stages together. Viktor keeps both apps writing to
Apple Health, so the job repairs the data in HA. A fix for the app is written
but not submitted: the project's AI policy needs a person to submit it.

| piece | value |
|---|---|
| code | `scripts/ha-london/sleep_stage_cleanup.py`, tests in `sleep_stage_cleanup_test.py` next to it (`python3 scripts/ha-london/sleep_stage_cleanup_test.py`; set `SLEEP_CLEANUP_PG_URL` to a scratch Postgres to run them on Postgres too, as the test file explains). Standard library plus psycopg2, from the job-runtime image |
| runs | the `sleep-stage-cleanup` task of the ha-london-jobs Loop in namespace `health` (`stacks/health/ha_london_jobs.tf`), hourly at :07, with `--db-env HA_LONDON_DB_URL`. It prints one JSON status line: `ok`, `dry_run`, `self_check_failed`, `schema_changed` or `error`, and exits 1 unless `ok` or `dry_run`. Read it with `kubectl -n health logs deploy/ha-london-jobs -c loop \| grep sleep-stage-cleanup`. To run it now: `kubectl -n health exec deploy/ha-london-jobs -c loop -- python3 -u /scripts/sleep_stage_cleanup.py --db-env HA_LONDON_DB_URL --prefix sensor.viktor_barzins_iphone_17 --undo-dir /undo` |
| sensors it repairs | `sensor.viktor_barzins_iphone_17_{core_sleep,deep_sleep,rem_sleep,awake}`, checked against `_sleep_duration`. Window: the last 72 h |
| alert | `LoopTaskFailing` (Slack) when the newest run failed for 2 hours; `LoopDown` when the pod stops. Until 2027-01-01 an HA automation pushed to Viktor's iPhone instead |
| undo | each run that writes saves the original rows to `/undo/undo-<UTC time>.sql` on the PVC `ha-london-jobs-undo`, kept 30 days. The file holds upserts (`INSERT ... ON CONFLICT DO UPDATE`). To undo a run: `kubectl -n health exec deploy/ha-london-jobs -c loop -- sh -c 'psql "$HA_LONDON_DB_URL" -f /undo/<file>'`. Files from the Pi (until 2027-01-01) stay in `/homeassistant/sleep_stage_cleanup/` there |
| cost | about 1-2 s a run; 3,736 statistics rows are checked on each run |

How it decides, per phone update:

- **Clean:** core + deep + REM is at most 2 min above Sleep Duration, since each sensor is rounded. Stages below the total are clean too: a later sync can add asleep time with no stage, as on 2026-12-15 and 12-18.
- **Inflated:** the stages of the last clean update of the same night are used. The same night means at most 12 h earlier, with Sleep Duration grown by 0-90 min.
- **Inflated with no clean update that night:** the stages become `unknown`, because HA never held the right values.
- **The same inflated values again,** such as after an HA restart: the same answer as before.

It then recomputes the hourly and 5-minute statistics of the changed hours from
the corrected states.

Before it writes, the job recomputes the statistics rows it does not change.
It compares them with HA's own. Any difference stops the run with
`self_check_failed`, because the job's model of HA's statistics compiler no
longer holds, for example after an HA upgrade. The model follows HA's compiler:
a number carries across an `unknown` inside a period, but an `unknown` in effect
at the start of a period hides any older number. Until 2026-12-19 the model
carried the older number, so every morning after a blanked night failed the
check for 72 hours and the job repaired nothing. A missing database column stops
it with `schema_changed`. Before it went live, a replay of the 2026-11-06 to
11-12 data gave the same 12 state rows and 2,376 statistics changes as the
manual repair of 2026-11-12.

Limits:

- **Sleep Cycle data arrives before the Watch's:** the night keeps Sleep Cycle's split, because HA only receives totals.
- **The live tile:** it shows the inflated value until the next night, because the phone sends it again on every update. The history and the graphs are correct.
- **ha-sofia:** it gets the same sensors but has no job. No dashboard uses them there, and they have no `state_class`, so Sofia keeps no statistics for them.

Remove the job when a companion app release counts each stage from one source:
delete its task from `stacks/health/ha_london_jobs.tf`, then the script.

### Day timeline

Since 2026-12-05 ha-london records the steps of Viktor's day (`GLOSSARY.md`,
"Viktor's London day") and shows them on the Day tab of the Location dashboard
(`/location-map/day`): today's list and a 7-day table. It only records. It
switches nothing and sends no push; the kitchen pushes are a separate package
("Kitchen people" below). A day runs from 04:00 to 04:00 London
time, so falling asleep after midnight counts for the evening before.

| Step | Source | Rule |
|---|---|---|
| Wake | Sleep Focus turns off | 04:00 to 14:00, once a day |
| Morning kitchen visit | Frigate camera `london_kitchen` recognises face `Viktor` | first sighting after Wake, once a day |
| Left home, Arrived home | `device_tracker.viktor_barzins_iphone_17` leaves or enters `home` | every time |
| Ride start, Ride end | Cowboy `sensor.classic_performance_last_trip_ended` | English workdays; start is end minus the trip duration |
| Arrived at office, Left office | zone `zone.office` (51.5256, -0.1402, 150 m), made in the UI | English workdays |
| Bedtime | phone battery state turns Charging or Full | 21:30 to 04:00, at home, once a day |
| Asleep | Sleep Focus turns on | 19:00 to 05:00, at home, once a day |

- **Code**: `scripts/ha-london/day_timeline/` in this repo. Copy changes to
  the Pi by hand: `day_timeline.yaml` to `/homeassistant/packages/`, the two
  Python files to `/homeassistant/day_timeline/`. Then check the config and
  reload or restart Core.
- **Package** `/homeassistant/packages/day_timeline.yaml`: the automations,
  `script.day_step_record`, `input_datetime.day_*` for the once-a-day steps and
  `sensor.day_timeline` (the 7-day table, every 15 minutes).
- **Store**: `/homeassistant/day_timeline/day_step.py` writes table `day_step`
  (day, step, at, source; unique on step and time) in the `ha_london`
  database, with the recorder's URL from `secrets.yaml`. Rows are kept with no
  end date. The table holds a backfill of the week before 2026-12-05 from HA
  history. Tests: `test_day_step.py` next to it (pytest).
- **Kitchen camera**: a VStarcam C7835WIP, `kitchen-camera-london`
  (192.168.8.208, a Site reservation in the Device registry). Frigate's go2rtc in Sofia pulls RTSP
  `rtsp://admin:<password>@192.168.8.208:10554/tcp/av0_0` (H.264 1280x720, AAC)
  over the tunnel as stream `london_kitchen`, the one connection to the
  camera. Detection reads the restream `rtsp://127.0.0.1:8554/london_kitchen`
  (`preset-rtsp-restream`). It detects people at 5 fps and keeps no video.
  The camera sends a keyframe every 60 frames, 10 s at night (about 6 fps),
  and ignores ONVIF `GovLength`. Frigate's live player gives up after about
  6 s, so the live view plays `london_kitchen_live` instead: go2rtc
  re-encodes the stream on the T4 (`h264_nvenc`, a keyframe every 6 frames,
  template `h264_live`) and `preload` keeps it running, so video starts in
  under 1 s. It costs about 4% of a CPU core and 1% of the encoder. Frigate's
  config API refuses new go2rtc ffmpeg templates, so `h264_live` was written
  to `config.yml` directly; later saves that keep it unchanged pass. Recording is on only
  because Frigate creates alerts only for cameras that record: every
  retention is 0 days, so alert video and previews sit on `/media` (NFS
  `/srv/nfs/frigate/media`, never backed up) while the alert is open and
  until the next cleanup pass (`record.expire_interval: 10`, global, minutes)
  after it ends. Review detections are off. Snapshots are on and kept 7 days, because Frigate deletes
  every 5 minutes each event that has neither a clip nor a snapshot. With
  both off, the kitchen poll found no event on 2026-12-05 while faces
  matched `Viktor` at 0.94 to 0.98. Face recognition is on globally and off on every
  Sofia camera. Face `Viktor` started from 11 Immich crops; two more people
  Viktor named were added from Immich crops for "Kitchen people". Their names
  and photos stay in Frigate. In the dim room the camera runs in infrared, and
  Immich colour crops do not match its grey faces, so face `Viktor` also holds
  infrared crops from this camera. `face_recognition.save_attempts` is 2000, not
  the default 200, so unlabelled face crops in `/media/frigate/clips/faces/train`
  stay until someone labels them in the Face Library. The camera's admin
  password is in Vault `secret/viktor` (`london_kitchen_camera_password`) and
  in Viktor's Vaultwarden (`kitchen-camera-london.viktorbarzin.lan`), and
  the Flint keeps it off the internet ("Intended settings").
  The camera shows the living room, so Frigate keeps it out of shared views.
  go2rtc's RTSP restream on 10.0.20.204:8554 needs a login from outside the
  pod (user `frigate`, Vault `secret/viktor#frigate_go2rtc_rtsp_password`;
  go2rtc never asks localhost), so nobody on the network pulls the kitchen
  stream. ha-sofia's Frigate integration has the login in its
  `rtsp_url_template`. Birdseye is off for it, and Birdseye's RTSP restream
  is off since 2026-12-06, so ha-sofia's `camera.birdseye` has no stream. Its MQTT images are off.
  Frigate's roles show it only to Viktor (`authentik Admins`) and to
  ha-london; Emil, the home networks and ha-sofia see only the Sofia cameras.
  Only those two can watch it live: Frigate maps both kitchen streams to the
  camera and refuses them to other roles, and Traefik refuses the jsmpeg path,
  which Frigate does not check. ha-sofia's
  `london_kitchen` entities are disabled. Details:
  `docs/agents/service-notes.md`, Frigate row.
  The camera's control page moves to a random port on each boot (59258, 720,
  then 36673). `/set_users.cgi` there changes the password, and the camera
  applies it only after `/reboot.cgi`. ONVIF answers on 10080.
- **Frigate poll**: the REST sensor `sensor.day_kitchen_first_sighting` asks
  `/api/events` for the first `Viktor` sighting since Wake every 5 minutes;
  the step records the event's own start time,
  so the interval only delays it. It reads
  `none` when there is none and `error` when Frigate does not answer. It calls
  `https://10.0.20.203` with `Host: frigate-london.viktorbarzin.lan` and basic
  auth as `ha-london` (password in Vault `secret/frigate` and in the Pi's
  `secrets.yaml` as `frigate_ha_london_password`). By name, HA resolved the
  public AAAA record, left over IPv6, and got 403. London traffic reaches
  Traefik as 10.3.2.6, shared by the router, the projector and the Pi, so the
  password is the gate and the address allowlist only a second fence.
- **Alert**: automation `day_timeline_broken` creates an HA notification (not
  a phone push) when `sensor.day_timeline` or the Frigate poll reads `error`
  for 30 minutes, or when `sensor.day_kitchen_camera_fps` (Frigate
  `/api/stats`, every 5 minutes) stays below 1 fps for 30 minutes.
- **Fallback**: if fewer than 8 of 10 morning visits are recognised in the
  first week, the step becomes "a person in the kitchen after Wake while the
  other people at home are away or asleep".
- **Known risk**: Frigate's person classifier `Мичка` (Sofia family names,
  threshold 0.95) runs on every camera. A person has one sub-label, so on a
  close score it can take the place of `Viktor`.

### Kitchen people

Since 2026-12-05, at Viktor's request, ha-london pushes to his iPhone when a
person comes into the kitchen. Package `/homeassistant/packages/kitchen_people.yaml`
(source `scripts/ha-london/day_timeline/kitchen_people.yaml`).

| Name on the Frigate alert | Push |
|---|---|
| `Viktor` | "Recognised you entering the kitchen." |
| another name from the face library | "<name> is in the kitchen." |
| none 45 s after the alert started, or when it ended | "I saw another person in the kitchen." |

- **Alerts need recording.** Frigate 0.18 skips review items for a camera
  with `record.enabled: false` (`review/maintainer.py`), so the first real
  visit on 2026-12-05 opened no alert and sent no push. The kitchen camera
  now records with 0-day retention ("Kitchen camera" above).
- **One alert is one visit.** Frigate's review alert stays open while a person
  is active and closes 40 s (`review.alerts.cutoff_time`, default) after the
  last one leaves. A person who sits still stops being active, so the camera
  has zone `kitchen` over the whole frame with `loitering_time: 1`; Frigate
  keeps a person in a loitering zone active until they leave it. The zone
  covers the whole frame, so moving or panning the camera needs no change.
- **Each name pushes once per alert.** Face recognition adds names to the
  alert's `sub_labels` as it matches them, so a person who joins an open
  alert gets their own push. Frigate's own web push is not used: it sends
  when the alert opens, before a face is matched, and not again when the name
  arrives, and its only repeat filter is a cooldown per camera.
- `sensor.kitchen_people` is a trigger-based template sensor fed by MQTT
  topic `frigate/reviews` (messages `new`, `update`, `end`, one per change of
  a review item), filtered to camera `london_kitchen`, severity `alert` and
  zone `kitchen`. Frigate publishes to ha-sofia's broker; the London router's
  Mosquitto bridges in that one topic ("Frigate bridge" above), so nothing
  polls Frigate. A 5-second local re-render turns a nameless alert into
  `other` 45 s after it started. Attribute `reviews` holds the alerts of the
  last 10 minutes. Its state lists `<alert id>=<name>`. Automation `kitchen_people_push` pushes;
  `input_text.kitchen_push_last` holds the start of the alert each name last
  pushed for.
- Add a person: `POST /api/faces/<name>/create`, then
  `POST /api/faces/<name>/register` with each face crop as `file`, through
  `kubectl -n frigate exec` to `localhost:5000`. Front-facing crops work best.
- The `Мичка` risk above applies here too: a Sofia family name on a London
  person reads as that name.

#### Pan and tilt

The camera pans and tilts. Viktor allows agents to use it to look around the
living room when they need to see something, and to reframe it when Frigate
sees people badly. Use `homelab camera` (infra `cli/cmd_camera.go`):

```sh
homelab camera snapshot [--height 360]     # private JPEG under $TMPDIR/homelab-camera
homelab camera move left --seconds 1.5     # left|right|up|down; 1.5 s is about a quarter of the frame
homelab camera home                        # back to Viktor's view of the counter
homelab camera save-home                   # only when a better view should stay
homelab camera status
```

Finish with `homelab camera home` and a snapshot. Keep snapshots out of git.

- Frigate controls the camera over ONVIF (`onvif` on camera `london_kitchen`:
  192.168.8.208 port 10080, the RTSP login), and its live view shows the
  arrows to admins. `move` sends `MOVE_<dir>` then `STOP` to Frigate's
  websocket on `localhost:5000` through `kubectl -n frigate exec`.
- ONVIF presets do not work: the camera accepts `SetPreset` and `GotoPreset`
  but does not move, and its position always reads 0,0. Do not add ONVIF
  presets; Frigate would show them and they would do nothing. ONVIF
  `SetVideoEncoderConfiguration` is the same: a new `GovLength` reads back,
  changes nothing, and is gone after a reboot.
- `home` and `save-home` use the camera's own CGI preset 0
  (`/decoder_control.cgi`, command 31 and 30) on its control port. The port
  changes at every boot, so the verb tries the last one it knew and otherwise
  searches every port. The password comes from
  Vault on stdin. A recall lands within about 5% of the frame width.

## Alexa voice control

The Echo Dot ("Milea's Echo Dot", `cc:9e:a2:24:11:e0`, a guest by role)
controls ha-london devices through a private Alexa Smart Home skill and an AWS
Lambda, with no Home Assistant Cloud subscription. Today it exposes one device,
the air sensor's LED switch ("Air light"). The guest role is fine for this:
the Echo only talks to Amazon, and Amazon reaches ha-london through
`ha-london.viktorbarzin.me`. How it fits together, how to add a device, and what
to watch for: `docs/runbooks/london-alexa.md`.

## Projector

The Anker Nebula projector (Google TV, MAC `f4:9d:8a:26:0b:18`) is reachable
from the devvm as `projector-london.viktorbarzin.lan` (its Device registry
name), with adb on port 5555.
Its address has moved between 192.168.8.0/24 and 192.168.9.0/24, so use the
name; on 2026-11-04 it held 192.168.8.100 on `br-lan`. Its energy mode is
"Increased (Always connected)", which keeps Wi-Fi up in standby, so it answers
ping and adb with the lamp off.

`scripts/london-projector/wake-projector.sh --status` reports whether it is
free (asleep or on the launcher), in use, or off the network, and changes
nothing on the set. Without `--status` it wakes the screen over adb, falling
back to wake-on-LAN and a layer-2 probe on the Flint 2 when the set does not
answer. Put it back to standby with
`adb -s <address>:5555 shell input keyevent KEYCODE_SLEEP`. The tests are
`scripts/london-projector/wake_projector_test.py` (pytest, no network). The
device's measured quirks live in the tv repo, `docs/design/device-facts.md`.

### Logs in Loki

The projector keeps about 256 KiB per log buffer and nothing across a reboot,
so a freeze leaves no record on the set. Stack `projector-logcat` runs one pod
that holds an adb connection open and prints logcat to stdout, which Alloy
ships to Loki:

```sh
homelab logs query '{namespace="projector-logcat"}' --since 1h
homelab logs query '{namespace="projector-logcat"} |= "adjust_fan_speed"' --since 24h
```

It reads the main, system, crash and kernel buffers at debug level and above,
so every app's log lines are included and only verbose lines are left out. One
tag is silenced: `mali_winsys` logs the same `get_private_data_from_egl_image`
error once per video frame, about 60 lines a second and 80% of the stream on
2026-12-06. `LOGCAT_SILENCE=""` on the pod ships it again.
Measured on 2026-12-06: about 1,200 lines a minute on the home screen and about
37,000 a minute while a video plays, mostly per-frame `Gralloc4` and
`a2dp_sbc_encoder` errors. Each line carries the device's own time; Loki's
timestamp is when the pod printed it. On every connect the pod first dumps the
whole buffer, so after a reboot the boot log arrives at once, and after a
network blip up to about 8 MB of lines repeats.

The set's default 256 KiB log buffers last about 3 s during playback, and logd
then drops lines before a reader gets them (`Skipping entries from slow
reader`). The pod runs `logcat -G 2M` on every connect, which costs about
8 MB of the set's RAM. The shell user cannot set `persist.logd.size`, so the
size resets on reboot and the next connect sets it again. A watchdog runs
`adb shell true` every 60 s and drops the connection when it fails, because a
frozen set does not close the TCP connection. The pod logs
`projector-logcat: cannot reach ...` while the set is off.

The pod signs in with its own adb key (Vault `secret/projector-logcat`),
approved on the set with "Always allow". After a factory reset the pod logs
`unauthorized` until someone approves the key on the screen again.

When the set's address changes, its Cast receiver keeps advertising the old
one and phones and laptops stop listing it. Force-stopping
`com.google.android.apps.mediashell` does not fix this; `adb reboot` does,
and the set answers `_googlecast._tcp` about 3 minutes later. The reboot can
reset adb authorization, so someone at the set must accept the devvm's key
with "Always allow from this computer".

### Radio

The radio plays on the Logitech Z537 speaker in the living room, or, since
2026-12-01, in the browser that has the Radio dashboard open (Browser row
below). ha-london (the Pi 3) sends it over Bluetooth, so the projector can stay
off. The VLC add-on (`core_vlc`, about 12 MB of RAM, HA entity
`media_player.vlc_telnet`) plays the stream into the Pi's sound system, whose
default output is the Z537. The Z537 keeps two Bluetooth sources connected at
once, so it stays paired with the projector for films. It plays only one of
them: the source that streams holds it, and the other is silent until that
stream stops. So the Pi holds the speaker only while the radio plays (Bluetooth
link row below), and a film playing on the projector keeps the radio silent
until it is paused.

| Piece | Where | Notes |
|---|---|---|
| Stations | `packages/radio.yaml` in the ha-london-config repo | `script.radio_play` (field `station`) connects the speaker, stores the name in `input_text.radio_station`, and plays the stream on VLC. `script.radio_stop` stops it. 20 stations, each a public stream checked on 2026-11-22. Every stream URL is plain `http://`: VLC 3 reads the song title (ICY metadata) only over plain http, and over https it reports only the file name, such as "mp3" (tested 2026-11-23). BBC Radio 1 (HLS) and Europa FM send no song title. |
| Radio dashboard | `london-radio`, in every user's sidebar | Two columns on a wide screen, so a desktop sees every station without scrolling. A Settings section holds one row of chips: play/pause with the playing station's name, Stop, volume -10, the volume (tap for the slider), +10 (`script.radio_volume_down`, `script.radio_volume_up`), Speaker Bluetooth, Browse, Follow music, the Music pattern and Music colours (tap for the next one, hold to pick) and Livia (tap for brightness and the colour wheel). Then one section per station group: Sofia favourites, UK, Jazz, Bulgarian, Romanian, Christmas (shown 15 November to 6 January by `binary_sensor.christmas_season`). Each station is a half-width card with the song it plays now on one line; a tap plays the station. The playing station's card shows a play icon in its group colour. The Overview Home tab has one Radio & lights button (`script.radio_and_lights`); holding it opens this dashboard. |
| Songs on the cards | `sensor.radio_now_playing`, written every minute over the API by the `radio-now-playing` task of the ha-london-jobs Loop in Sofia (`stacks/health/ha_london_jobs.tf`, `scripts/ha-london/radio_nowplaying.py`); until 2027-01-01 a command_line sensor on the Pi ran the script | Attribute `stations` maps each station name to the song it plays now, or null. The script reads the stations from `script.radio_play`, so a new station needs no change here. For most stations it reads one ICY metadata block from the stream, about 16 KB. BBC Radio 1 (BBC RMS API, its stream is HLS) and BG Radio (Triton now-playing feed; its stream sends a slogan) come from the station's own list. Europa FM sends no song. Adverts, jingles and titles with the station's own name or a web address are dropped. The script reads the stations over the websocket API (`script/config` for `script.radio_play`). A station that cannot be read keeps its last song for 10 minutes (state in the pod's `/tmp`). A Core restart drops the sensor until the next run, at most a minute. One run: about 1.2 s, about 270 KB a minute from Sofia. On the Pi it cost 3 s, 2.2 s of CPU and 28 MB every minute, which is why it moved. Excluded from the recorder. |
| Browser | `www/radio/radio-browser.js` in the ha-london-config repo (Lovelace resource `/local/radio/radio-browser.js?v=4`; bump `v` on every change) and the card `custom:radio-output-card` under the Settings chips | A "Play on" row picks Pi speaker or This browser; each browser keeps its own choice (localStorage `radio-output`, default Pi). The station cards tap with `fire-dom-event` (`radio_play: {station}`), and the module calls `script.radio_play` or plays the station in an audio element in the page, with its own Stop and volume. The page is https, so the browser plays the https streams listed in `STREAMS` in that file; the Pi keeps plain http for VLC's song titles. A new station needs a line there and a card tapping the same way. Hot Hitz 80s and Hi On Line Jazz have no https stream (checked 2026-12-01) and play in a browser only from `http://192.168.8.103:8123`. A live stream can go silent with no error, and Chrome may reuse its cached data for the dead connection when the same address loads again (2026-12-01: silent until a browser restart). So every start uses a new audio element and a new address (an ignored `_` query), and a watchdog reconnects with backoff when the playhead has not moved for 6 s (checked every second) or the stream ends or fails; the row shows "Reconnecting", and after 5 failed tries in a row it stops with a message. A change of audio output devices also starts a new element. Each playing browser of an admin fires the HA event `radio_browser` (start, every minute, and on stalls, errors, reconnects, device changes and tab hide/show) with the playhead, buffer, volume and tab state; read them from the recorder (`events` joined to `event_types` and `event_data` in `ha_london`). Added on 2026-12-01 to find why a stream went quiet while the playhead still moved. BBC Radio 1 is HLS: native in Safari and current Chrome, hls.js 1.7.4 (`www/radio/hls.light.min.mjs`) elsewhere. Browser playback does not drive Follow music, which hears only the Pi. Radio Paradise answers 403 "Too many clients connected" when one address opens many streams at once. `www/` is ignored in that repo except `www/radio/` (the Pi's own `.gitignore`, which is not tracked). |
| Station directory | Radio Browser integration | Browse opens `/media-browser/media_player.vlc_telnet/app%2Cmedia-source%3A%2F%2Fradio_browser`, which selects VLC as the player. A new browser tab takes up to a minute to load this page on the Pi. |
| Volume | `input_number.radio_volume` (0-100%) and the Z537 knob | The slider only turns VLC down: 100% is VLC's own 100% (`volume_level` 0.512), the stream as sent. The VLC integration maps 0..1 to VLC 0..500, so a raw `volume_level` above 0.512 is a digital boost of up to 195% that clipped above 50% on the old slider (2026-11-23). Automation `radio_volume_cap` pulls VLC back to 0.512 whatever sets it; `radio_volume_to_vlc` applies the slider. A new station keeps the slider's volume: `script.radio_play` sets VLC to it before it plays. The Z537 offers no AVRCP, so the Pi cannot set the speaker's own volume; its knob sets how loud. The PulseAudio Bluetooth output stays at 100%. |
| One tap | `script.radio_and_lights` | A toggle: while VLC plays, it runs `radio_stop`. Otherwise it sets Follow music on with Beat pulse in Rainbow, sets the volume to 30%, plays the station played last (`input_text.radio_last_station`, written by `radio_play` and kept by Radio stop; NRJ when empty), then sets Livia to brightness 117 of 255. Viktor runs it from the companion app's Scripts widget on the iPhone and from the Apple Watch app (companion app settings, Apple Watch, Configuration). It runs `radio_lights_follow` itself, because VLC stays "playing" when NRJ was already on. `script.radio_stop` undoes it as usual. It takes an optional `station`: it plays that station, switches to it, or stops the radio when that station already plays. For the iPhone widget buttons, which run a script without options, each station has a script `radio_lights_<station>` ("Radio and lights: NRJ") that calls it; a new station needs one too. |
| Phones | Add-on `local_airplay_spotify` ("pi-london" in AirPlay) | Since 2026-11-28. Any app on an iPhone or Mac plays through AirPlay, YouTube Music and Spotify included. The add-on sets `input_boolean.airplay_playing`. `binary_sensor.pi_music_playing` is on when VLC or AirPlay plays, and Follow music and the Bluetooth link below watch it. A phone that starts playing stops the radio (`radio_stops_for_phone`), so the two never mix. The phone sets the volume, not the radio slider. The phone volume scales the sound the strip hears, so keep it high and set loudness with the Z537 knob: the strip ignores sound below -70 dBFS, counts a kick or snare only above -60 dBFS, and after a turn-down it re-adapts at 4.5 dB a second (`ha-addons/led_strip/music.py`). |
| Bluetooth link | `switch.radio_speaker_bluetooth` (command_line, state read every 60 s) | On means the Pi is connected to the Z537 (`40:EF:4C:C3:B2:1E`). Since 2026-11-28 the Pi stays connected. The audio plugin does not load `module-suspend-on-idle` by itself, so a connected Pi streamed silence even with the radio paused or stopped, and the projector stayed silent (2026-11-24, 21:03 to 21:19). `/data/custom.pa` in the audio plugin (`hassio_audio`, on the data partition, so it survives reboots and plugin updates; not in a repo) holds `load-module module-suspend-on-idle timeout=2`. The Pi then releases the stream 2 s after the last sound and stays connected, which leaves the Z537 free for the projector. To restore it: `sudo docker exec hassio_audio sh -c 'echo "load-module module-suspend-on-idle timeout=2" > /data/custom.pa'`, then `pactl load-module module-suspend-on-idle timeout=2` in the same container. Check: `pactl list short sinks` shows the bluez sink SUSPENDED when nothing plays. Automation `radio_speaker_follows_vlc` connects the Pi when music plays while it is disconnected, every 5 minutes while disconnected, and at HA start. It disconnects in one case: Livia on a music pattern with no music for 30 s, because the strip's recording keeps the stream awake. Until 2026-11-28 it also disconnected 30 s after the music stopped; AirPlay then stayed silent on resume, because a stream moved to the Z537 when it connects does not recover, and Viktor had to pick another output and the Pi again. |

**Follow music** couples the radio with the Livia LED strip. With
`input_boolean.radio_follow_music` on, music starting on the Pi (a station on
VLC or AirPlay, `binary_sensor.pi_music_playing`) switches the
strip to the Music pattern picked in `input_select.radio_music_pattern`
(spectrum bars, level meter, beat pulse, or kick and snare), in the colours picked in
`input_select.radio_music_colours` (rainbow, Livia's own colour in shades, warm
or cool). The Radio dashboard's Livia chip opens its brightness and colour wheel.
It turns the strip and its plug on if they were off. When the music has stopped for 10 seconds the strip goes
back to its earlier Pattern, or off again. A Pattern picked by hand while the
radio plays stays until the next station starts. Both switches are on the
Radio dashboard; the automations are `radio_lights_follow` and
`radio_lights_release` in `packages/radio.yaml`. The LED strip add-on records
the Pi's sound output and draws it. Its option `music_delay_ms` can hold the
lights back to match the Bluetooth speaker; tuned by ear on 2026-11-22, 0 ms is
in sync (`ha-addons/led_strip/README.md`, "Music patterns"). It hears only what the Pi plays, not a film or a phone
playing to the speaker over its own Bluetooth: a phone plays to the Pi through
AirPlay instead.

HAOS has no screen for pairing a Bluetooth speaker. The Pi was paired on
2026-11-22 with `bluetoothctl` from the SSH add-on: hold the Z537 Bluetooth
button until it blinks fast, set the scan transport to `bredr` (`menu scan`,
`transport bredr`), `scan on`, then `pair`, `trust` and `connect`. A plain scan
finds only Bluetooth LE devices. The pairing is kept in
`/mnt/overlay/var/lib/bluetooth`, so it survives reboots. After the first
pairing, the Z537 became a sound output only after a restart of the audio
plugin (Supervisor `/audio/restart`).

The Echo and the projector are not radio speakers. UK Jazz FM and Magic
Christmas play only through Alexa or their own apps, so they are not in the
list. Music Assistant does not fit on the Pi 3: on 2026-11-22 it had 216 MB of
RAM free and 664 MB in swap. The Google Cast integration that cast the first
version of the radio to the projector is still installed
(`media_player.nebula_mars_3_air`).

### Home screen

The home screen is Projectivy Launcher (`com.spocky.projengmenu`, free tier,
from Google Play), not Google TV. Google TV puts a sponsored banner of
streaming apps above "Your apps" and has no setting to remove it. Google TV
(`launcherx`) is still installed and still the system HOME activity.
Projectivy takes the Home button through its accessibility service, which is
on in `settings get secure enabled_accessibility_services`, and through
Projectivy settings, General, "Override current launcher".

The top row is the stock TV Apps category, set as the default category. It
holds every installed app, so a newly installed app appears at its end. The
order is custom: TV, ImmichFrame, Stremio, Netflix, YouTube, then the rest. To
move an app, hold OK on it, choose "Reorder", press left or right, then OK.
Three Stremio rows with show and film posters follow, in this order: Continue
Watching, Library - Series, Library - Movies. Inputs comes after them. The Favourites
category exists but is hidden. The poster rows need Projectivy settings,
General, "Enable channels"; each app's rows are switched on under the gear,
"Edit channels". Show or hide whole rows under the gear, "Edit categories". To
move a row, press left to the side menu, select the arrows icon next to the
row, press up or down, then OK.

The background is Projectivy's Wikimedia Commons source. Projectivy has no
Immich source: a wallpaper plugin that reads the ImmichFrame server works, but
Projectivy enables third-party plugins only with its Premium unlock (GBP 5.99),
which Viktor declined on 2026-11-22. The plugin's code is on the unmerged branch
`wizard/projectivy-wallpaper` of `viktor/portal-immich-frame`.

Each `uiautomator dump` over adb stops the accessibility service, and the set
shows an "Accessibility service" toast. It comes back by itself, but check
`dumpsys accessibility` for `Bound services` after screen reads. A force-stop
of Projectivy (`am start -S`, `am force-stop`) clears the setting for good. If
Home opens Google TV, set the secure setting above again and open Projectivy
once. To go back to Google TV, uninstall Projectivy.

### Screensaver

The screensaver is ImmichFrame (`com.immichframe.immichframe/.ScreenSaverService`
in `settings get secure screensaver_components`). It starts after 10 idle
minutes (`settings get system screen_off_timeout`, 600000) and the set goes to
standby 30 minutes later (`settings get secure sleep_timeout`, 1800000). For
that, `settings get global stay_on_while_plugged_in` is 0: with its old value
15 the screen never went idle, so no screensaver ever started. ImmichFrame
loads its photos from `highlights-immich.viktorbarzin.me` (10.0.20.203), so
the projector needs to reach that address on TCP 443, which every main-LAN
device does ("Device roles" above). Without it the frame shows "Connecting to
server".

The frame shows only photos with Viktor, with Anca, or with no faces. It
skips the album "Frame: hidden (other people only)", and the daily
`frame-sync-viktor` CronJob keeps that album current
(`stacks/immich/frame-viktor-sync.tf`).

## Robot vacuum camera

The robot vacuum Yiko (Ecovacs DEEBOT X8 PRO OMNI, 192.168.8.175) is
controlled by ha-london's core Ecovacs integration through the Ecovacs cloud.
Its camera is shown on demand: a "Camera" toggle on the `vacuum-yiko`
dashboard scales the `ecovacs-video-proxy` bridge in the Sofia cluster from 0
to 1 replica over the WireGuard tunnel, and the bridge serves the robot's
video as RTSP on `10.0.20.200:8554`. The video itself travels robot → bridge
over the tunnel after a WebRTC handshake through the Ecovacs cloud and AWS
Kinesis. It switches off after 5 minutes. Details and re-verification steps:
`docs/runbooks/london-yiko.md`.
