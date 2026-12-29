# OPNsense edge firewall

OPNsense is the edge firewall since the cutover on 2026-11-10 (ADR-0038, plan `docs/plans/2026-11-03-opnsense-migration.md`), on pfSense's addresses and MACs (the **Production profile**). pfSense VM 101, the rollback, was destroyed on 2026-12-15 (ADR-0038 amendment); its last config is in `/mnt/backup/routers/pfsense-vm101/` on the Proxmox host.

| | |
|---|---|
| VM | 100 `opnsense` on the Proxmox host, 8 vCPU, 8 GB, 32 GB on `sas-lvm` (the SAS mirror, VG `sas`; moved off the `sdc` HDD mirror on 2026-12-27 so the router boots without the other guests' disk load), `stacks/opnsense` (Terraform, bpg/proxmox) |
| Version | OPNsense 26.7.8, plugins os-crowdsec, os-haproxy, os-tailscale, os-node_exporter, os-qemu-guest-agent (os-squid was removed on 2026-12-15; the playbook's `squid` area keeps it absent) |
| Addresses | WAN 172.31.255.2/30 on the transit link to the Sofia Flint (ADR-0049, since 2026-12-16; 192.168.1.2/24 before), fdfe:e989:d3ce:1::1 and the alias 2001:470:5a7f:1::2/128 (a `/64` here gets advertised to the household by radvd), IPv6 gateway `FLINT_GWv6` = the Flint's link-local fe80::2aee:52ff:fe56:8344, VLAN 10 10.0.10.1 and 2001:470:6f:43d::1, VLAN 20 10.0.20.1 and 2001:470:5a7f:20::1, VLAN 30 10.0.30.1, WireGuard 10.3.2.1, tailnet 100.64.0.17 (staging used .250/.2, kept in `addresses.yml`) |
| GUI | https://opnsense.viktorbarzin.me (Authentik, then OPNsense login as root); on the LAN `https://10.0.10.1:8443` |
| SSH | `root@10.0.10.1` with the Ansible key (Vault `secret/opnsense ssh_private_key`, `~/.ssh/opnsense/id_ed25519`) or any key in `authorized_keys.yml` (Ed25519 only since 2026-12-06); root's shell is csh, so pipe scripts to `/bin/sh -s` |
| Serial console | `qm terminal 100` on the Proxmox host (login prompt on serial since the second reboot after the console change) |
| Guest agent | `qm guest exec 100 -- sh -c '<cmd>'` on the Proxmox host, with OPNsense's network down too. Plugin and service: area `qemu_guest_agent`; VM flag: `stacks/opnsense`. Answers from the first cold start of VM 100 after 2026-12-26 (below) |
| Secrets | Vault `secret/opnsense`: `root_password`, `api_key`, `api_secret`, `ssh_*`, `pve_api_token`, `tailscale_preauth_key`, `wireguard_tun_wg0_private_key` and `outbound_ssh_private_key` (both pfSense's), `wg_psk_<peer>` (one WireGuard preshared key per peer, `docs/architecture/vpn.md`) |
| Config source | `playbooks/files/opnsense/*.yml` (converted from pfSense once, now edited by hand), applied by `playbooks/opnsense.yml` |

## Everyday

```sh
cd ~/code/infra
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true --check --diff   # changed=0 when nothing was edited
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true [--tags filter,nat]
scripts/opnsense-verify --host 10.0.10.1 --profile production
python3 -m pytest playbooks/filter_plugins/test_opnsense.py -q
```

Each area is tagged (aliases, gateways, routes, filter, nat, interfaces, unbound, ntp, kea, radvd, netflow, syslog, node_exporter, qemu_guest_agent, suricata, netsec_eve, squid, haproxy, users, crowdsec, tailscale). After every area the playbook checks that SSH and the API answer, that no DHCP/RA daemon runs and that there is no gif or wg device in staging. The production profile refuses to run without `-e opnsense_allow_production=true`.

Monitoring: Prometheus job `opnsense-node` (10.0.20.1:9100, `ScrapeTargetDown`; `EdgeFirewallVMDown` on qemu/100), Loki `{job="syslog", host="opnsense"}` (filter log, Suricata EVE, system), daily `config.xml` copy by `scripts/daily-backup.sh` to `/mnt/backup/opnsense/`.

Local logs: the box keeps 7 files per log, and rotates a file that grows past 1 GB (`syslog.yml` `local`, area `syslog`; the hourly `syslog archive` cron job prunes). The filter log holds block lines and the few user rules that log a pass: the automatic pass rules stopped logging on 2026-12-28 (`syslog.yml` `log_default_pass: false`, set by `tasks/opnsense/default_pass_log.php`), which cut it from about 1.56 million to about 0.27 million lines a day. Allowed connections are in NetFlow (`netsec.flows`, 365 days) instead. With the default 31 files the log once reached 15 GB and the disk 83% (2026-12-15). Loki holds the longer copy. Check: `ssh root@10.0.10.1 'df -h /; du -sh /var/log/filter'`.

## Transit link, routes and NAT (ADR-0049)

Since 2026-12-16 OPNsense is off the home LAN. Its WAN `vtnet0` holds `172.31.255.2/30`, a second subnet on the untagged home LAN segment, and the Sofia Flint holds `172.31.255.1/30` on `br-lan`. Where each piece lives:

| Piece | Value | Source |
|---|---|---|
| WAN address | `172.31.255.2/30`. OPNsense 26.7 has no API for it, so `tasks/opnsense/wan_address.php` edits `config.xml` and reconfigures the interface (tag `interfaces`, production only, runs after gateways, routes, filter and NAT) | `addresses.yml` (`wan`, `wan_subnet`) |
| Default gateway | `WANGW` 172.31.255.1, the Flint | `gateways.yml` |
| Proxmox host | `192.168.1.127/32` via gateway `pve_vlan20` (10.0.20.3), so the host's traffic takes its VLAN 20 leg both ways | `gateways.yml`, `routes.yml` |
| Home LAN and Vermont | no route of their own: they follow the default route to the Flint, which delivers 192.168.1.0/24 and routes 10.77.1.0/24 via rpi-sofia | `scripts/sofia-flint/provision.sh` |
| Outbound NAT | mode advanced. Nothing on WAN: the Flint is the only NAT for the homelab's internet traffic. Left: the opt1 DNS rule and tailnet to the WireGuard sites, to the opt2 tunnel address, because tailscaled forwards in user space. Nothing else toward the sites: the homelab VLANs and the Sites see each other's own addresses (ADR-0050, 2026-12-16) | `nat_outbound.yml` |
| WAN rules, IPv4 | the home LAN `192.168.1.0/24` to alias `homelab_nets` (10.0.10.0/24, 10.0.20.0/24, 10.3.2.0/24) and to `wg_site_lans`; the port-forward pass rules; tailscaled UDP 41641; ping from 172.31.255.1. No IPv4 pass-all | `filter.yml`, `aliases.yml` |
| WAN rules, IPv6 | the pass list from the Flint, then a pass-all for IPv6 | `filter.yml` |
| Port forwards | the `rdr` rules on the WAN address; the entries with `public:` are also the Flint's forwards | `nat_port_forwards.yml` |

Home hosts reach the VLANs with their own address, through the Flint both ways, so the WAN rules filter them by source. tailscaled forwards subnet-route and exit-node traffic in user space, so that traffic leaves from OPNsense's own address and needs no NAT rule.

OPNsense refuses to delete an item another item still uses, so the playbook deletes unlisted items only after it has rewritten the items that point at them. It imports `gateways.yml` twice (add and update before the static routes, delete after them), and `aliases.yml` and `vips.yml` twice (add and update before filter and NAT, delete after NAT). Kea deletes unlisted subnets after the reservations, HAProxy deletes its leftovers after the frontends (`docs/runbooks/mailserver-opnsense-haproxy.md`). WireGuard needs no second pass: deleting a peer removes it from its instance. Check mode never deletes, so `--check` cannot show such a refusal. `configctl` exits 0 when configd refuses an action ("Action not allowed or missing"); scripts that call it must read the output. `configctl interface reconfigure` with no interface name reconfigures WAN.

## Suricata tuning

Suricata runs in IDS mode on lan (VLAN 10, `vtnet1`) and opt1 (VLAN 20, `vtnet2`) only. WAN is not inspected (2026-11-10): every routed flow also crossed VLAN 10 or 20 and alerted twice, and on WAN it showed the firewall's address instead of the inside host. IPv6 from the internet is still seen as it enters VLAN 20.

Signatures that fire only on our own services are turned off in `playbooks/tasks/opnsense/suricata.yml` (`opn_ids_disabled_sids`, each with its reason): the `files.pythonhosted.org` lookup (pip) and BitTorrent (qBittorrent in servarr). The STUN, cloudflared, GitHub release, Tailscale control and `pages.dev` signatures that used to be listed lived in `emerging-info`, which is now off as a whole (below). The playbook asserts each listed SID is installed, so a renamed or retired rule fails the run. Add a SID only with its reason; never turn off a rule that names a threat (`ET COMPROMISED`, `ET DROP`, `ET CINS`, `ET SCAN`, abuse.ch).

Effect, measured 2026-11-10: about 400 alerts per 5 minutes before, 16 after (plus two tests). What stays, on purpose:

| Source | Signatures | Why it stays |
|---|---|---|
| qBittorrent tracker lookups (`*.pw`, `*.tk`, `*.to`) | `ET DNS ... Likely Hostile` | the rule is a real malware signal for other names (the `ET DYN_DNS` ones, Valchedrym's DDNS name included, went with `emerging-dyn_dns` on 2026-11-11) |
| tv app sources (`vavoo.to`, `*.top`) | `ET DNS Query for .to TLD`, `*.top` | same |
| outside scanners and listed hosts | `ET DROP Dshield`, `ET DROP Spamhaus`, `ET CINS`, `ET COMPROMISED`, `SSH-2.0-Go` | real attacks; what CrowdSec will ban |

Count by signature and interface:

```
homelab logs query 'sum by (sig, iface) (count_over_time({job="syslog", host="opnsense"} |= "event_type" |= "alert" | regexp `"in_iface":"(?P<iface>[^"]+)".*"signature":"(?P<sig>[^"]+)"` [1h]))' --since 1h
```

Test that detection works: `curl -s -A BlackSun http://example.com/ -o /dev/null` from the devvm raises `ET USER_AGENTS Suspicious User Agent (BlackSun)` (SID 2008983, `emerging-user_agents`) on `vtnet1` within a minute. The earlier `dig icanhazip.com` test used an `emerging-info` rule, off since 2026-11-11; `testmynids.org` no longer works either, the domain is parked.

### ET Open categories left off

Since 2026-11-11 (Viktor) the playbook enables every `ET open/*` ruleset except the 13 in `opn_ids_excluded`, each with its reason: `dyn_dns`, `info`, `phishing`, `exploit_kit`, `hunting`, `mobile_malware`, `adware_pup`, `web_client`, `retired`, `activex`, `scada`, `chat`, `games`. They target browsing people, phones and desktops, none of which sit behind this firewall, or they are informational. That took the active rules from 63,816 to 43,082. The client-side ones come back if the home LAN moves behind OPNsense (`docs/plans/2026-11-10-network-ids.md`, open question 1). The playbook asserts every listed category still exists.

`ids/service/update_rules` rewrites the rule files but the running Suricata keeps the rules it loaded: on 2026-11-11 the left-off categories kept firing until `ids/service/reload_rules`. The playbook now reloads after every update. A live reload builds the new detection engine beside the old one: RSS went from 4.1 GB to 5.1 GB for about 30 seconds and free memory fell to 180 MB with no swap. Since 2026-11-11 the VM has OPNsense's swap file (`tasks/opnsense/swap.yml`), 4 GB since 2026-12-08, so reloads and restarts need no quiet hour (Viktor: resilience over time-of-day rules): a live reload at 06:00 local dipped to 156 MB free, put 160 MB in swap for a moment, and DNS answered all 90 one-second probes. `OPNsenseMemoryLow` and `OPNsenseSwapHeavy` watch it.

The stock 2 GB file filled up between 2026-11-17 and 2026-12-05 with Suricata's idle pages (5.95 GB virtual, about 570 MB resident), so the playbook grows `/usr/swap0` to 4 GB. OPNsense's boot script creates the file at 2 GB only when it is missing, so the size survives reboots and upgrades. `swap.php` resizes without a moment of no swap: it adds a temporary file on `md97`, moves `md98` to the new file, then drops the temporary one. FreeBSD's `swapoff` needs free RAM or other swap for the pages it moves, and inactive memory does not count. Its speed follows the Proxmox disk: on 2026-12-08 the 2.5 GB temporary file took 13 minutes, moving 2 GB out of `md98` took over 15, and the 4 GB file took under 2 minutes an hour later. Run it in a shell with no time limit; an interrupted run leaves `/usr/swap0.tmp` and resumes on the next run. Swap in use only climbs, because FreeBSD keeps idle pages in swap until they are touched again. Since 2026-12-15 `OPNsenseSwapHeavy` fires on swap read back at over 1 MiB/s for 10 minutes, which is real pressure, and `OPNsenseSwapNearlyFull` fires at 75% of the file. Restarting Suricata empties its share of swap.

`tailscaled` forwards subnet-route and exit-node traffic in its userspace network stack on FreeBSD (`handleSubnetsInNetstack` in tailscale's source; `TS_DEBUG_NETSTACK_SUBNETS=false` selects the kernel path, which needs pf changes). Each forwarded UDP flow holds a 64 KB buffer per direction for 2 minutes, so a burst of flows grows the Go heap: 740 MB with 14 MB live on 2026-12-15. Go on FreeBSD returned freed memory with `MADV_FREE`, which leaves it in the resident size, so `ps` showed the peak and it looked like a leak. The playbook sets `GODEBUG=madvdontneed=1 GOMEMLIMIT=256MiB` in `/usr/local/etc/rc.conf.d/tailscaled`, which OPNsense does not regenerate. `madvdontneed` alone did not help: FreeBSD keeps `MADV_DONTNEED` pages resident too, and RSS was 753 MB again 20 hours after it was set, with 11 MB live. `GOMEMLIMIT` (since 2026-12-15) makes the collector run harder as the heap nears 256 MiB, so a burst grows it less. It is a soft limit: a burst whose live flows need more still gets it. Routing stays in the userspace stack. Check the environment with `procstat -e $(pgrep -f '^/usr/local/bin/tailscaled')`. To see live against freed memory: `curl -s --unix-socket /var/run/tailscale/tailscaled.sock 'http://local-tailscaled.sock/localapi/v0/pprof?name=heap&debug=1' | grep -E '^# (HeapAlloc|HeapSys|HeapReleased)'`.

### Capture: buffer and stream bypass

Suricata's capture missed 4.4% of the packets it should have inspected (blind spots; traffic itself is not affected in IDS mode), in bursts of up to 26% per 5 minutes. Two changes on 2026-11-11, in `files/opnsense/suricata-netsec-capture.yaml` and the tunable task:

- **Capture buffer**: `net.bpf.maxbufsize` 512 KB to 32 MB (System > Settings > Tunables, from the playbook) and `pcap: buffer-size: 33554432` for `vtnet1` and `vtnet2`. OPNsense's template has no `pcap:` section, so the conf.d list adds it. `netstat -B` shows the store buffer of Suricata's descriptors filling past 2.5 MB, which the old cap could not hold.
- **Stream bypass**: `stream.bypass: yes` with the stock 1 MB reassembly depth, so the tail of camera video, tv streams and NFS skips detection (`flow_bypassed.local_pkts` in `stats.log`; 28% of packets in the first 10 minutes). The file restates the template's whole `stream:` section; the playbook refuses to install it when the template's section fingerprint changes and asserts the loaded values with `suricata --dump-config`.

What limits it now: OPNsense's pcap mode runs one worker thread per interface (`W#01-vtnet2`), and VLAN 20 carries about 13,000 packets a second at night, most of it video (Frigate pulling RTSP on node1, tv app streams) and NFS. That thread reached 88% of a core in a 6-second sample during the warm-up after a restart.

Counters: `netsec_suricata_capture_kernel_packets_total`, `netsec_suricata_capture_kernel_drops_total` and `netsec_suricata_flow_bypassed_packets_total` from `netsec-suricata-metrics` (cron on OPNsense, area `suricata`, `stats.log` every 5 minutes). Alert `SuricataCaptureDrops`: more than 1% missed over an hour; `SuricataCaptureMetricsMissing` when the counters stop.

Measured after the change (5-minute `stats.log` intervals, local time, 2026-11-11; Suricata restarted 01:58, live rule reload 02:19:09 to 02:19:42):

| Interval ending | Packets | Missed | Bypassed |
|---|---|---|---|
| 02:04, 02:09 | 4.0M, 3.7M | 3.5%, 4.0% | 28%, 27% |
| 02:14, 02:19 | 4.1M, 3.1M | 0.04%, 0% | 37%, 34% |
| 02:24 | 6.5M | 15.9% | 18% |
| 02:29 | 3.1M | 0.17% | 32% |
| 02:34 to 03:19, ten intervals | 2.9M to 7.5M | 0% each | 27% to 72% |

Before: 82 of 1,982 intervals above 1%, peaks of 21% and 26%, a floor around 0.03%. The two misses left are Suricata itself: the first ten minutes after a start (warming flow and stream state) and the minutes around a live rule reload (the 02:24 interval held the reload and no bigger traffic than the rest; a 3.5 GB NFS write from node3 to the Proxmox host at 02:26, 55,000 packets a second, cost 0.17% in the next interval). Since the kernel capture filter (NFS and devvm-to-Proxmox SSH excluded) the misses outside those minutes are zero. Memory: Suricata's RSS went from 4,882 MiB to 3,801 MiB.


A second EVE file, `eve-meta.json` (alert, DNS responses, TLS, HTTP), feeds ClickHouse `netsec.eve`; it comes from a `conf.d` file that restates the stock outputs, area `netsec_eve` (`docs/architecture/network-security-monitoring.md`, phase 2). Suricata allows one `anomaly` logger only, so a second output with `anomaly` stops it from starting.

`kea/service/reconfigure` stops Kea and starts it again. On 2026-12-15 it stopped Kea and did not start it (DHCP down for about a minute, no lease lapsed at 4000 s leases); `kea-dhcp4 -t /usr/local/etc/kea/kea-dhcp4.conf` passed and `configctl kea start` brought it back. The `kea` area now checks `kea/service/status` after a reconfigure, starts Kea when it is stopped, and fails the run when it stays down. Check by hand: `configctl kea status`.

`ids/service/reconfigure` blocks while Suricata restarts with its rules (about 83,000 installed, 43,000 active), longer than the `uri` module's 30 second default, so that task has a 600 second timeout.

Two trusted bulk flows never reach Suricata (kernel `bpf-filter` in `playbooks/files/opnsense/suricata-netsec-capture.yaml`, Viktor 2026-11-11): NFS to the Proxmox host (192.168.1.127, port 2049) and SSH between the devvm and the Proxmox host. Local bypass still copies every packet into Suricata before skipping it, and their bursts overflowed even the 32 MB buffer (0.46% missed per hour, e.g. 1.4M NFS packets and a 1.6 GB devvm-to-Proxmox SSH copy at 03:20 local). SSH to the host from anywhere else stays inspected.

## QEMU guest agent

The Proxmox host runs commands inside OPNsense through `qm guest exec 100`, which needs no network; the break-glass host's `vmexec` uses it (`docs/runbooks/breakglass-host.md`). Two parts:

- **In the guest**: plugin os-qemu-guest-agent, area `qemu_guest_agent`. No RPC is blocked. Its boot hook loads `virtio_console`, and rc starts `qemu-ga` on `/dev/vtcon/org.qemu.guest_agent.0`. OPNsense's own installer (`firmware/install.sh`) refuses any plugin while the core lags the repository, so the area runs `pkg install` after a dry run that must show only new packages, then registers the plugin as `install.sh` does.
- **On the host**: `agent { enabled = true }` in `stacks/opnsense`, with `wait_for_ip` disabled so a refresh never waits on the agent, and `reboot_after_update = false` so no apply restarts the firewall.

QEMU adds the agent's virtio-serial port only when the VM process starts. A change to the agent flag on a running VM therefore sits in its pending config (`qm pending 100`) until the next cold start: a host restart (`docs/runbooks/proxmox-host-restart.md`), or `qm shutdown 100 && qm start 100`, which takes the homelab's routing down for about 2 minutes. Run that from a process on the host (`systemd-run`), because an SSH session from the devvm goes through OPNsense and drops with it. A reboot from inside OPNsense keeps the old QEMU process and does not apply the change. To check the agent:

```sh
ssh root@192.168.1.127 'qm agent 100 ping && qm guest exec 100 -- sh -c "configctl qemuguestagent status"'
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true --tags qemu_guest_agent --check   # asserts qemu-ga runs once the port exists
```

PVE uses the agent for `qm shutdown` only when it answers (`qga_check_running`), and falls back to ACPI otherwise, so a stopped agent does not block a shutdown.

## Squid (removed)

os-squid decrypted HTTP and HTTPS for the machines in alias `opted_in`, which stayed empty from 2026-11-10. On 2026-12-15 the plugin, its 8 redirects, the alias, the two QUIC reject rules, the interception CAs and the Squid log shipping were removed. The `squid` area now only keeps them absent: Squid off, plugin removed, files gone, CAs out of System > Trust.

## Rebuild from nothing

1. `cd stacks/opnsense && ../../scripts/tg apply`: uploads the nano image (signed checksum list, `scripts/opnsense-image-upload`) and creates VM 100 with every NIC disconnected (`local.nics`).
2. `scripts/opnsense-bootstrap-config.py --out /tmp/x/config.xml`, then write it over the serial console with `scripts/opnsense-bootstrap-serial` (usage in its docstring). The box reboots into the staging addresses.
3. Gate before any NIC connects: over serial or after connecting VLAN 10 only, check the staging addresses, `pgrep -l 'dnsmasq|kea|radvd'` prints nothing, `ifconfig -l` has no gif/wg, no global IPv6. Then flip `disconnected` to false in `local.nics` one NIC at a time: VLAN 10, VLAN 20 and 30, WAN last (after checking 192.168.1.250 is unused).
4. Update and plugins: `configctl firmware update` (reboots), then `configctl firmware install os-crowdsec` and os-haproxy, os-tailscale, os-node_exporter. The playbook's `qemu_guest_agent` area installs os-qemu-guest-agent itself.
5. The two console settings need two reboots to reach a serial login: OPNsense regenerates `loader.conf` during boot.
6. `ansible-playbook ... playbooks/opnsense.yml`, then `scripts/opnsense-verify`.
7. Tailscale: create a one-time key (`headscale preauthkeys create --user 1 --expiration 1h`), store it as `tailscale_preauth_key`, run `--tags tailscale`. The plugin passes the key only when a state file exists without a profile, so the first start shows a login URL; `configctl tailscale restart` then logs in.
8. CrowdSec: the agent signs in to the cluster LAPI as machine `opnsense-edge` with Vault `secret/opnsense` `crowdsec_agent_password` (`tasks/opnsense/crowdsec.yml`); run `--tags crowdsec`. The firewall bouncer stays off: the Sofia Flint enforces bans (ADR-0048).

## Production config and the dry run

The production config is the staging box's `config.xml` plus two layers, built and tested on an isolated clone before the swap:

1. `scripts/opnsense-production-config.py --in staging.xml --out production.xml` rewrites what the API cannot set: the .1 and static IPv6 addresses, the WireGuard (opt2 on `wg0`) and Tailscale (opt5 on `tailscale0`) assignments, IPv6 on, the DNS rebind check off (as on pfSense) and pfSense's resolvers. Tests: `python3 -m pytest scripts/opnsense_production_config_test.py -q`.
2. `ansible-playbook ... playbooks/opnsense.yml -e opnsense_profile=production -e opnsense_allow_production=true` added the HE gif device (gone since ADR-0048: the Flint ends the tunnel), the WireGuard instance with pfSense's key (Vault `wireguard_tun_wg0_private_key`) and four peers, the production gateways, routes, rules, NAT, Kea, radvd and Tailscale routes.

Dry run (2026-11-10): VM 100 was cloned to VM 199 with every NIC on `vmbr99`, a bridge with no physical port, reached only from the network namespace `opndry` on the Proxmox host (10.0.10.250 on VLAN 10). Ansible and `scripts/opnsense-verify --isolated --api-base ... --ssh-option ...` reached it through `ProxyCommand=ssh root@192.168.1.127 ip netns exec opndry nc %h %p` with `HostKeyAlias=10.0.10.2`, so nothing could land on pfSense's real .1 addresses. Result: Ansible idempotent, 30/30 production checks after a cold boot, Kea offered a lease, router advertisements gave a SLAAC address and default route, Unbound answered. The clone's `config.xml` is the swap's production config.

Kea leases were not copied: every lease pfSense held on 2026-11-10 belonged to a reserved host.

## Cutover (VM swap)

`scripts/opnsense-cutover` on the Proxmox host does the swap with a dead-man revert. It must run on the host, never from a VM behind the firewall: every VM loses the network for a few minutes. It runs as transient systemd units, so a dropped SSH session does not stop it. Break-glass from outside: `ssh -p 52222 -i ~/.ssh/breakglass_ed25519 root@viktorbarzin.ddns.net` (the TP-Link forwards it to the host directly).

1. Claim `host:pfsense`, `host:opnsense`, `host:pve`. Approve pfSense's routes on the OPNsense Headscale node in advance (`headscale nodes approve-routes -i <id> -r <routes>`); a route is served only once announced too, so this changes nothing before the swap.
2. Copy the script and the production `config.xml` to `/root/opnsense-cutover/` on the host, `sha256sum config.xml > config.xml.sha256`.
3. `opnsense-cutover prepare`: shuts VM 100 down, takes the offline snapshot `pre-cutover`, starts it again, pins its host key, records both VMs' MACs. pfSense serves throughout.
4. `opnsense-cutover swap 10`: arms the revert (rollback in 10 minutes unless confirmed), installs the config on VM 100, powers it off and shuts pfSense down, gives VM 100 pfSense's four MACs (TP-Link forwards, ARP and the EUI-64 link-local addresses stay valid), starts it and runs health checks. `/root/opnsense-cutover/log` has every step.
5. From a session that has come back: `opnsense-cutover extend 20` keeps the revert armed while the checks below run, then `opnsense-cutover confirm`. Confirm sets `link_down` on pfSense's NICs (it still has the same MACs) and deletes the copied `config.xml`.
6. Boot order (`playbooks/reboot-boot-order.yml`: 100 order 1, 101 disabled), the dependents below, Terraform plan of `stacks/opnsense` (the MACs are pinned there), `scripts/opnsense-verify --host 10.0.10.1 --profile production`.

Rollback (no longer possible: VM 101 was destroyed and the `pre-cutover` snapshot deleted on 2026-12-15): `opnsense-cutover rollback` (runs as its own unit). It stops VM 100 by any means, brings pfSense back first (links up, onboot, start), then restores VM 100's `pre-cutover` snapshot (staging config, own MACs) and leaves it stopped. If the snapshot restore fails it keeps VM 100 off the network (`link_down`, onboot 0). pfSense itself is never changed.

Tested on throwaway VMs (2026-11-10): automatic revert, confirm, extend, and rollback after confirm. Two blind reviews of the script and of the production config found the issues fixed before the real run (rollback ordering, a manual rollback dying with its session, pfSense's duplicate MACs, the CrowdSec bouncer blocking both directions, NAT for the WireGuard site LANs, the KMS rate limits, DNS rebind protection).

### Dependents (changed at the cutover)

Most kept working because OPNsense took pfSense's addresses and MACs: CoreDNS's forwarder, Traefik's PROXY trust of 10.0.20.1, backup-mx's relay, Headscale ACLs (by address and tag), the bastion, Technitium's zone transfers to 10.0.20.1, rpi-sofia's routes, the TP-Link forwards. Changed with the cutover commit:

| Dependent | Change |
|---|---|
| `scripts/daily-backup.sh` (hand-copied to `/usr/local/bin/daily-backup` on the host) | pfSense step removed; OPNsense step on 10.0.20.1 pushes `job="opnsense-backup"` (`OpnsenseBackupStale`). The host's `known_hosts` for 10.0.20.1 now holds OPNsense's key |
| Prometheus | `opnsense-node` on 10.0.20.1:9100; `PfSenseVMDown` became `EdgeFirewallVMDown` on qemu/100; Tailscale subnet-router alert names 100.64.0.17 |
| `stacks/reverse-proxy` | `opnsense` on 10.0.20.1 with the Homepage link; `pfsense.viktorbarzin.me` retired |
| `stacks/headscale` subnet-router probe | pings 100.64.0.17; node 399 tagged `tag:infra`, renamed `opnsense`, pfSense's routes approved |
| `stacks/phpipam` | `fetch_sources.sh` logs in as root@10.0.20.1 and reads OPNsense's Kea and `wg0`; device entry renamed |
| `stacks/crowdsec` `crowdsec-lapi-edge` | source range 10.0.20.1 only |
| `playbooks/reboot-boot-order.yml` | 100 order 1, 101 disabled |
| `stacks/opnsense` | pfSense's MACs pinned in `local.nics` |

## Gotchas found while building it

- The nano image's importer prompt waits only a few seconds at boot; the serial script writes `config.xml` from a root shell instead. FreeBSD's tty takes at most 255 bytes per input line, so the base64 goes over in 160-byte pieces.
- The release `config.xml.sample` has no serial console settings, and a console change needs two reboots to take effect.
- PVE requires `Sys.Modify` on `/` to set a VM's `startup`, so boot order lives in `reboot-boot-order.yml`, not Terraform.
- The user API stores `authorizedkeys` but does not rewrite `/root/.ssh/authorized_keys`; `tasks/opnsense/users.yml` calls `local_user_set()`.
- Syslog to Alloy over UDP never arrived from this box (one-off UDP packets did); it uses TCP.
- A placeholder in the YAML that the profile cannot fill now fails the run (`opn_render`), because an empty value reads as "any" in a rule.
- Staging box only: the Proxmox host reaches 10.0.20.2 through pfSense, while the box answers straight out of its WAN leg, so pfSense saw one direction and stalled bulk uploads from the host (small commands passed). The cutover staged `config.xml.production` from the devvm on VLAN 10 instead. Production has no such middlebox: the host talks to the firewall itself.
- On the first boot after the swap HAProxy did not start: the generated `haproxy.conf` on disk was most likely still the staging one, binding 10.0.20.2. `configctl haproxy start` fixed it, and `rc.syshook.d/start/99-haproxy-ensure` (`tasks/opnsense/haproxy.yml`) now starts it at the end of boot if the early start fails. A later reboot started it normally.
- mx2 (Oracle) cannot test inbound SMTP: Oracle blocks outbound port 25. Use mladost3-openwrt: `(sleep 4; echo QUIT) | nc 176.12.22.76 25`.
- The CrowdSec firewall bouncer is off since 2026-12-15: the Sofia Flint drops bans before traffic reaches OPNsense (ADR-0048). The agent still runs. The plugin's `crowdsec_blocklists` aliases stay on the box, unused, because the plugin owns them.
- Deleting an interface or an alias from the config leaves its pf table (`__optN_network`, the alias table) and any static host route in the running kernel until a reboot; a filter reload does not remove them. Clear them with `pfctl -t <table> -T kill` and `route -n delete -host <ip>`. Seen 2026-12-15 with the HE tunnel's `opt3` and route to 216.66.86.122, and with `opted_in`.
- HTTP/3 from outside: mx2's curl has no HTTP/3 and the box has no pip, so download the `aioquic` wheels on the devvm (`pip download --only-binary=:all: --platform manylinux2014_x86_64 --python-version 3.12 aioquic`), unzip them into `/tmp` on mx2 and run a small aioquic client with `PYTHONPATH`. Traefik's access log shows `RequestProtocol` HTTP/3.0.

## CrowdSec agent, Homepage, Tailscale node

- **CrowdSec agent** (since 2026-11-10): the box's agent reads the filter, GUI and audit logs (collections `firewallservices/pf`, `crowdsecurity/opnsense`, `opnsense-gui`, `sshd`) and pushes alerts to the cluster LAPI at 10.0.20.210:8080 as machine `opnsense-edge` (Vault `secret/opnsense crowdsec_agent_password`). Its local LAPI stays off. The LAPI's centralized allowlist `trusted-infra` (`stacks/crowdsec`, `lapi_allowlist`) keeps our own IPv4 and IPv6 space from being banned by any agent; the `crowdsec-reconciler` Deployment (every 5 minutes; a CronJob until 2026-12-27) keeps it and the machine in step. Only block lines feed the port-scan scenario; pass lines show as unparsed in `cscli metrics`, which is expected. Check: `ssh root@10.0.10.1 'cscli lapi status'`, and on the LAPI `cscli alerts list -m opnsense-edge`.
- **Homepage widget**: user `homepage` (privileges Diagnostics: System Activity and Reporting: Traffic only, scrambled password) with one API key in Vault `secret/opnsense homepage_api_key` / `homepage_api_secret`, created by `--tags users`; the key gets 403 on everything else. To rotate: delete the key in the GUI, remove the two Vault fields, rerun `--tags users`, then let CI apply `stacks/reverse-proxy`.
- **Tailscale node 399** has key expiry disabled (`headscale nodes expire -i 399 --disable`), like pfSense's node had. Without `--disable` that command expires the node at once.
