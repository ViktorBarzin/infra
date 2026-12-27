# site-agent

`site-agent` is the **Device registry**'s agent on a site router. It keeps the
router in step with the registry (the wifi app, `stacks/wifi`) and reports
what the router sees. Decisions: ADR-0059. Terms: `GLOSSARY.md`, "Device
identity across sites". Spec and router contract: Forgejo `viktor/wifi`,
`specs/001-device-registry/` (`contracts/router-api.md`, format 3).

## How it fits together

```mermaid
flowchart TD
  app["Device registry<br/>devices.viktorbarzin.me (stacks/wifi)<br/>router API on wifi.viktorbarzin.me"]
  subgraph LF["London Flint 10.3.2.6"]
    la["site-agent run<br/>manage, enforce"] --> lst["/etc/site-agent.state"]
    lst --> lfw["firewall include:<br/>sets sa_*, chain site_agent, one jump"]
    la --> ldh["dhcp host sections<br/>(dnsmasq --test first)"]
    lp["site-agent presence"] --> lmq["Mosquitto 192.168.8.1:1883"]
  end
  subgraph SF["Sofia Flint 192.168.1.1"]
    sa["site-agent run<br/>manage, log"] --> sst["/etc/site-agent.state"]
    sst --> sfw["firewall include:<br/>sets sa_*, chain site_agent,<br/>one jump for LAN-started connections"]
    sa --> sdh["dhcp host sections<br/>(dnsmasq --test first)"]
    sp["site-agent presence"] --> smq["Mosquitto 127.0.0.1:1883"]
  end
  la <-->|"GET state, PUT report"| app
  sa <-->|"GET state, PUT report"| app
  lmq --> hal["ha-london MQTT integration"]
  smq -->|"bridge, out only:<br/>tracker topics"| has["ha-sofia broker 192.168.1.8:1883"]
```

| site | router | `SA_MANAGE` | registry | what the agent changes on the router |
|---|---|---|---|---|
| London | `root@10.3.2.6`, GL 4.11.3 | `manage` | manage, `enforce` | role sets and chain, reservations, conntrack of devices whose role changed |
| Sofia | `root@192.168.1.1`, GL 4.9.4 | `manage` | observe until an admin flips it to manage on `/admin/sites`; then `log` (phase 2 step 2) | at observe: nothing. At manage: role sets and chain in log mode (counts, blocks nothing), reservations. No conntrack cut in log mode |

Both routers run presence. Valchedrym and Mladost 3 have no agent yet
(phase 2). Router side in detail: `docs/architecture/london-site.md`, "Device
roles", and `docs/architecture/networking.md`, "Sofia home router".

**Effective mode.** One rule decides what the agent applies, and `site-agent
status` prints it:

| conf `SA_MANAGE` | state from the registry | `/etc/site-agent.force-log` | effective mode |
|---|---|---|---|
| `observe` | any | any | `observe`: the agent never writes uci, iptables, ipset or conntrack (`site.observe-only`) |
| `manage` | none yet, or no `all` line (the registry sends none while the site is manage=observe) | any | `observe`: the agent removes its jump, chain and `sa_` sets and forgets `/etc/site-agent.hosts`; reservations on the router stay as they are |
| `manage` | `mode log` | any | `log` |
| `manage` | `mode enforce` | absent | `enforce` |
| `manage` | `mode enforce` | present | `log` |

**What it does.** The `run` instance long-polls
`GET /api/router/state?format=3`. The bearer token decides the site. The
server answers within 50 s, at once when the site's version has moved past the
agent's. The agent checks the body: an unknown role, or a device whose role
has no `role` line, refuses the whole body, and the agent keeps its last
state. It then writes the `mode`, `all`, `role`, `dev` and `own` lines to
`/etc/site-agent.state`. In log or enforce it rebuilds the firewall from that
file, in enforce cuts the open homelab connections of each MAC whose role
changed, and applies the `host` lines to the dhcp sections behind `dnsmasq
--test`.

A body that says `set needed` means the router's sections differ from the
set the registry last stored: someone edited them here, or the registry has
never seen them. At log or enforce the agent then reports first and holds the
body's `host` lines back, so the registry imports the edit before its own
lines could overwrite it. The registry's next answer carries the reservations
after the import. A new version brings its own `host` lines; `unchanged` means
nothing was imported, and the held lines are applied then (the registry wins
a tie). If the registry asks again for the set the agent already reported at
that version, it kept that set out (a mass delete waiting for an admin), and
the agent applies the registry's lines as they are. A failed report applies
nothing; the next poll tries again.

The firewall is one jump from `forwarding_lan_rule`,
`-s <SA_LAN_CIDR> -o <SA_EGRESS> [-m set --match-set sa_egress dst] -j site_agent`:
only connections a LAN device starts are checked, and connections the homelab
starts toward the LAN (Traefik to ha-sofia, Prometheus to the NAS and SNMP,
the registry's port checks) stay open. `SA_EGRESS_DST` fills the `hash:net`
set `sa_egress`; an entry `!net` is a hole (`nomatch`). Sofia needs it because
the OPNsense transit link is on `br-lan`. A rebuild deletes every jump to
`site_agent` it finds, whatever its spec, and adds one.

A `host` line is `host <mac>[,<mac>...] <ip> <name|->`, one reservation. It
takes the first main-LAN host section holding one of its MACs, whatever the
section's name, so a section with two MACs stays one section. Only `mac`, `ip`
and `name` are written; `-` keeps the section's name. After each good apply the
lines go to `/etc/site-agent.hosts`. A MAC in that file that the next body
drops leaves its section, and a section left with no MAC goes. A MAC the
registry never sent (a router-side edit not imported yet) is never touched.
With no file, as on the first managed sync, nothing goes. The registry imports
the router's sections on the first managed report after an admin flips the
site to manage (`migrate.router-reservations`). It
sends `PUT /api/router/report?format=3` (dynamic range, leases and neighbour
entries of MACs that are here now, associated or a live neighbour, every
main-LAN host section, would-block counts in log mode, rolled back DHCP
changes) when the server answers `set needed`, after a DHCP event
(hotplug), and at least every 5 minutes. A failed poll is retried after 5 s,
doubling to 60 s.

**Presence.** The `presence` instance runs every 30 s from the state file
alone, so it works with the registry or the tunnel down. For each `own` line
it publishes retained topics `homeassistant/device_tracker/kd/<device-id>/config`,
`devices/<device-id>/state` (`home` while one of the device's MACs was
associated or a live (`REACHABLE`, `DELAY`, `PROBE`) neighbour in the last 10
minutes, else `not_home`)
and `devices/<device-id>/attributes`. It republishes everything every 5
minutes and clears the topics of a device that left the list.

## Files on each router

`provision.sh` installs them and lists them in `/etc/sysupgrade.conf`
(London: `scripts/london-flint/provision.sh`; Sofia:
`scripts/sofia-flint/provision.sh`). CI runs both every hour and on each change
to `scripts/site-agent/` (`.woodpecker/router-provision.yml`).

| file | London | Sofia |
|---|---|---|
| `/usr/bin/site-agent` | yes | yes |
| `/etc/init.d/site-agent` (procd; instances `run`, `presence`) | yes | yes |
| `/etc/hotplug.d/dhcp/90-site-agent` | yes | yes |
| `/etc/site-agent.conf` | `SA_SITE=london`, `SA_MANAGE=manage`, `SA_EGRESS=wgclient1`, `SA_LAN_CIDR=192.168.8.0/24`, `SA_HOMELAB_NETS="10.0.0.0/8 192.168.1.0/24"`, `SA_PRESENCE=1` | `SA_SITE=sofia`, `SA_MANAGE=manage`, `SA_EGRESS=br-lan`, `SA_LAN_CIDR=192.168.1.0/24`, `SA_HOMELAB_NETS="10.0.0.0/8 172.31.255.2/32 192.168.0.0/24 192.168.3.0/24 192.168.8.0/24 192.168.9.0/24 192.168.10.0/24"`, `SA_EGRESS_DST="$SA_HOMELAB_NETS !10.77.1.0/24"` (10.77.1.0/24 goes via rpi-sofia), `SA_PRESENCE=1` |
| `/etc/site-agent.token` (600) | `router_token_london` | `router_token_sofia` |
| `/etc/site-agent.state` | last applied state | last applied state |
| `/etc/site-agent.hosts` | host lines of the last good reservation apply; deletes follow it | same; removed while the site is at observe |
| `/etc/site-agent.force-log` | absent; create it to hold log mode (Undo) | same |
| `/etc/site-agent.presence` | trackers published | trackers published |
| `/etc/site-agent.mqtt/mosquitto_pub` (600) | the agent's MQTT login | the agent's MQTT login |
| `/etc/firewall.site-agent`, uci `firewall.site_agent` | firewall include | firewall include |
| uci `firewall.sa_guest_signin`, `firewall.sa_guest_tunnel` | guest network closed except the sign-in page | none |
| `/etc/mosquitto/mosquitto.conf`, `/etc/mosquitto/passwd` | listeners 127.0.0.1 and 192.168.8.1, users `site-agent`, `ha-london` | listener 127.0.0.1, user `site-agent`, bridge to 192.168.1.8 |
| `/var/run/site-agent.pid` | pid of `run`; the include adds the jump only while it is alive | pid of `run` |
| `/tmp/site-agent/` | runtime: `version`, `lastsync`, `lastreport`, `applied-mode`, the last body, `dhcp.plan`, and `hosts.held` with `held-version` and `reported` while host lines wait for an import | same |

## Verbs

`/usr/bin/site-agent <verb>` on the router:

| verb | does |
|---|---|
| `run` | the long-poll loop (procd instance `run`) |
| `once` | one poll that answers at once, then applies it; `provision.sh` runs it for the first sync |
| `report` | send the report now (the DHCP hotplug calls it) |
| `presence` | the presence loop (procd instance `presence`) |
| `presence-once` | one presence pass |
| `firewall` | rebuild the sets and the chain from the state file, with the jump only while `run` is alive (the firewall include calls it). Effective observe under a manage conf removes them; an observe conf does nothing |
| `status` | print `site=<site> mode=<observe\|log\|enforce> forced=<0\|1> jumps=<n> version=<v> lastsync=<epoch>`, plus `rule-mismatch` when the jumps do not fit the mode (observe 0, log and enforce 1) |
| `report-body` | print the report without sending it |
| `set-hash` | print the hash of the router's host sections that the poll sends, or `unreadable` |
| `alive` | exit 0 while the `run` instance is alive |

## Checks

```sh
ssh root@10.3.2.6 '/usr/bin/site-agent status; logread -e site-agent | tail -30; iptables -S forwarding_lan_rule'
ssh root@10.3.2.6 'cat /etc/site-agent.state; iptables -S site_agent'
ssh root@192.168.1.1 '/usr/bin/site-agent status; logread -e site-agent | grep heartbeat | tail -2; iptables -S forwarding_lan_rule; ipset list -n | grep ^sa_ || echo no-sets'
ssh root@192.168.1.1 'iptables -S site_agent | tail -3; /usr/bin/site-agent report-body | grep ^block | sort -k5 -n | tail'
```

- `site-agent status` prints the effective mode and the number of jumps.
  Observe needs `jumps=0`, log and enforce `jumps=1`; anything else adds
  `rule-mismatch`, and both `provision.sh` scripts warn on it.
- The `run` instance logs `heartbeat <status>` at start and every 5 minutes
  (`SA_HEARTBEAT_SECONDS`). In Loki:
  `{job="syslog", host="flint-sofia", app="site-agent"} |= "heartbeat"`. A missing
  line means a stopped agent; `rule-mismatch` means a lost or extra jump.
- `sync ok: <site> state now at version N` is logged whenever the state
  changed. `lastsync` is the time of the last good poll.
- `reservations not applied at version N; asking for it again` means the
  reservations of that version did not reach dnsmasq (`refused by dnsmasq
  --test`, or a failed step: `the plan failed`, `staging them failed`). The
  agent keeps the old version, so its next poll fetches version N again and
  retries, backing off to once a minute. `version=` in the status stays at
  the last version that applied. A restarted agent asks for the whole state
  on its first poll, so it also redoes reservations an older agent failed to
  apply.
- London: `mode=enforce jumps=1`, the jump
  `-s 192.168.8.0/24 -o wgclient1 -j site_agent`.
- Sofia at observe: `mode=observe jumps=0`, no `site_agent` chain, no `sa_`
  set. At manage (log): `mode=log forced=0 jumps=1`, the jump
  `-s 192.168.1.0/24 -o br-lan -m set --match-set sa_egress dst -j site_agent`,
  the chain ending in `SET` and `RETURN` with no `REJECT`, and
  `reservations updated (N changes)` with no `refused by dnsmasq` after a
  reservation change. Would-block counts per device reach the registry's
  `would_block` table with each report.
- In the registry, the sites admin page shows each site's last sync, and
  Prometheus has `wifi_site_last_sync_timestamp_seconds{site}`.
- Presence on the router's broker, with the agent's login (the options file
  has to be named after the client):

  ```sh
  mkdir -p /tmp/mqsub && ln -sf /etc/site-agent.mqtt/mosquitto_pub /tmp/mqsub/mosquitto_sub
  XDG_CONFIG_HOME=/tmp/mqsub mosquitto_sub -h 127.0.0.1 -t 'devices/#' -v -W 5
  ```

- The agent's tests run on the devvm: `sh scripts/site-agent/test.sh` (busybox
  sh against a fake router root and a stub registry; each case names its spec
  ID).

## Presence

`homelab ha who` shows who is home at each house: one row per Home Assistant
person, home or away, and whether Wi-Fi or the phone app decided it.

- The agent's `presence` instance publishes one MQTT `device_tracker` per
  **owned** Known device. A device with no owner publishes nothing.
- HA counts a person as home while any of their Wi-Fi trackers is home, and
  otherwise follows the phone app's location. A Wi-Fi tracker turns away up
  to 10 minutes after the device goes quiet.
- The registry does not link trackers to HA persons. After you give a device
  an owner on `/admin`, add its tracker (`device_tracker.<person>_device_N`,
  unique id `kd_<device id>`) to the person in each house's HA: Settings,
  People, or the websocket `person/update` call. Add phones only: a device
  that never leaves, such as a tablet or a Portal, keeps its person home.
- An iPhone uses one private MAC per network name, so a phone at the other
  house, or with **Private Wi-Fi Address** set to Rotating, arrives as a new
  device with no owner. Claim or merge it, or set the address to Fixed on the
  home networks.

## SiteAgentSyncStale

`time() - wifi_site_last_sync_timestamp_seconds > 600` for 5 minutes, per
`site`. A site that has never synced has no series and does not fire. For
`site="london"` it is held back while `LondonTunnelDown` fires. The router
keeps its last state, so nothing breaks: roles stay as they were, DHCP keeps
serving and presence keeps publishing. Only registry changes stop reaching
that router.

1. Is the registry up? `kubectl -n wifi get pods` and
   `kubectl -n wifi logs deploy/wifi --tail=50`. If every site is stale, it is
   the app.
2. On the router, read `logread -e site-agent | tail -50`:
   - `poll failed: HTTP 401`: the token on the router does not match the app's.
     Compare Vault `secret/wifi` `router_token_<site>` with the app's env
     (ExternalSecret in `stacks/wifi`), then run that site's `provision.sh`,
     which rewrites `/etc/site-agent.token`.
   - `poll failed: HTTP 000` with a curl error: the router cannot reach
     `wifi.viktorbarzin.me` (tunnel, DNS, or the proxy at 10.0.20.215).
   - `refused the registry's state`: the app sent a body the agent will not
     apply (an unknown role, or a device whose role has no `role` line). Fix the
     role table in the app (`src/lib/roles.ts`); the router keeps its last
     state meanwhile.
   - nothing at all: the service is not running. `/etc/init.d/site-agent
     status`; after a GL firmware upgrade run `provision.sh`. At London the
     firewall include also starts the agent on the next firewall reload.
3. Force one poll with `/usr/bin/site-agent once` and read the log again.

At London a stopped agent means no jump: the main LAN is unenforced, not cut
off (`role.agent-down-fails-open`), and the guest network stays closed by its
own rules.

## Undo at Sofia

Each of these keeps every lease and fails open:

- **Stop the rules and counts**: flip Sofia back to observe on
  `/admin/sites`. On its next poll the agent removes its jump, chain and sets
  and forgets `/etc/site-agent.hosts`. Reservations stay on the router and in
  the registry.
- **Hold log mode whatever the registry says**:
  `ssh root@192.168.1.1 'touch /etc/site-agent.force-log && /usr/bin/site-agent firewall'`.
  Without the second command the next heartbeat applies it within 5 minutes.
  The file is in `/etc/sysupgrade.conf`, so it outlives a firmware upgrade;
  `provision.sh` never creates or removes it. Remove it the same way
  (`rm` then `site-agent firewall`).
- **Agent off for a while**: `ssh root@192.168.1.1 '/etc/init.d/site-agent stop'`.
  Its stop removes the jump, so the LAN is unchecked. This does not last:
  the firewall include enables and starts the agent again on the next
  firewall reload (GL reloads it on every WAN lease renewal), and the hourly
  CI `provision.sh` run does too. `/etc/init.d/site-agent disable` does not
  change that. To keep the agent from writing anything, flip Sofia to
  observe (above); to keep it from blocking, use force-log (above). To take
  it off London for good, follow "Rollback to format 2", step 2, together
  with the code revert, or the next provision run puts it back. At Sofia the
  reverted `provision.sh` installs the phase-1 observe agent again, which
  writes nothing.
- **Code**: revert the infra change. First flip Sofia to observe on
  `/admin/sites` and wait for `mode=observe jumps=0` in `site-agent status`:
  the reverted agent runs with an observe conf, so it cannot remove a chain
  left behind, and its `provision.sh` only warns about one.

## Sofia log rollout (phase 2 step 2)

Plan: `docs/plans/2026-12-26-device-registry-phase-2.md`, step 2. Each state
below keeps every lease and blocks nothing; enforce is not reachable in this
step. Run each check before the next step.

0. **Snapshot** (read-only, from the devvm):

   ```sh
   mkdir -p /tmp/sofia-research
   ssh root@192.168.1.1 'uci -q -X show dhcp' >/tmp/sofia-research/dhcp.before
   ssh root@192.168.1.1 'iptables-save -t filter' >/tmp/sofia-research/filter.before
   ssh root@10.3.2.6 'uci -q -X show dhcp' >/tmp/sofia-research/london-dhcp.before
   ```

1. **A: the agent lands on master.** CI's router-provision run installs the
   new agent at both sites. Sofia gets `SA_MANAGE=manage`, the firewall
   include and the `sysupgrade.conf` entries. The registry still has Sofia at
   observe, so the body has no `all` line: effective observe, no chain, no
   jump, no uci write.
   - The Woodpecker router-provision pipeline holding the commit is green,
     with no `WARNING` or `FAILED` line.
   - `ssh root@192.168.1.1 '/usr/bin/site-agent status; logread -e site-agent | grep heartbeat | tail -2; iptables -S forwarding_lan_rule; ipset list -n | grep ^sa_ || echo no-sets'`
     prints `mode=observe jumps=0` and `no-sets`.
   - `ssh root@192.168.1.1 'uci -q -X show dhcp' | diff /tmp/sofia-research/dhcp.before -`
     is empty.
   - `ssh root@10.3.2.6 '/usr/bin/site-agent status; iptables -S forwarding_lan_rule'`
     prints `mode=enforce jumps=1` and the rule
     `-s 192.168.8.0/24 -o wgclient1 -j site_agent`.
   - `homelab k8s db wifi -- "select id, last_sync_at from sites"` shows both
     sites fresh.
2. **B: the wifi app deploys** (GHA, then Woodpecker, then the rollout,
   watched to the end). Migration 0009 runs, and Sofia can be set to manage
   on `/admin/sites`.
   - `homelab k8s db wifi -- "select conname from pg_constraint where conrelid = 'site_reservations'::regclass"`
     lists `site_reservations_site_ip_device_excl`.
   - London's `last_sync_at` stays fresh and `SiteAgentSyncStale` is quiet.
   - `ssh root@10.3.2.6 'uci -q -X show dhcp' | diff /tmp/sofia-research/london-dhcp.before -`
     is empty.
3. **C: Viktor flips Sofia from observe to manage** on `/admin/sites`; its
   mode stays `log`. The registry sets Sofia's last router set to the
   reservations it holds there (none at the first flip) and bumps its
   version. The agent's next poll gets a managed body with `set needed`: it
   adds the sets, the chain in log mode and one jump, reports, and holds the
   `host` lines back. The report imports every main-LAN section (54 MAC rows
   on 51 addresses). The next body then carries them, and the agent changes
   only section names, behind `dnsmasq --test`, then reloads dnsmasq.
   - `ssh root@192.168.1.1 '/usr/bin/site-agent status; iptables -S forwarding_lan_rule; iptables -S site_agent | tail -3'`
     prints `mode=log forced=0 jumps=1`, the jump
     `-s 192.168.1.0/24 -o br-lan -m set --match-set sa_egress dst -j site_agent`,
     and a chain that ends in `SET` and `RETURN` with no `REJECT`.
   - `ssh root@192.168.1.1 'uci -q -X show dhcp' | diff /tmp/sofia-research/dhcp.before -`
     shows only `.name=` lines; all 53 sections remain, the two guest
     `192.168.11.x` ones included.
   - `ssh root@192.168.1.1 'logread | grep -E "DHCPACK|site-agent" | tail -20'`:
     ACKs continue after the reload, and `reservations updated (N changes)`
     appears with no `refused by dnsmasq`.
   - `homelab k8s db wifi -- "select count(*), count(distinct ip) from site_reservations where site = 'sofia'"`
     gives 54 and 51.
   - `homelab k8s db wifi -- "select kind, count(*) from sync_conflicts where site = 'sofia' and dismissed_at is null group by 1"`
     gives no rows.
   - After 10 minutes,
     `homelab k8s db wifi -- "select mac, host(dst), port, count from would_block where site = 'sofia' order by count desc limit 20"`
     shows rows per device, including ha-sofia to 10.0.20.201 `udp/53`,
     10.0.20.100 `tcp/30091` and 192.168.0.10 `tcp/10000`.
   - Connections the homelab starts still work:
     `curl -sk -o /dev/null -w '%{http_code}' https://ha-sofia.viktorbarzin.me`
     (Traefik to .8), the Prometheus targets for flint-sofia, the NAS and
     SNMP are up, and the registry keeps updating `port_checks` for sofia.
   - Loki: `{job="syslog", host="flint-sofia", app="site-agent"} |= "heartbeat"`
     shows a line about every 5 minutes with `mode=log jumps=1`.
4. **D: names, owners and merges** in `/admin`, from the table below. The
   router section of each renamed device takes the new name on the next
   poll. 24 hours later, check that `dig -x` gives the new names
   (phpipam-import).
5. **E: seven days in log**, then the step 3 review (not part of this step).

### Sofia names to apply in step D

Approved by Viktor on 2026-12-26: Sofia's DNS names before the import
(`1.168.192.in-addr.arpa`), with `ipad` as `emo-ipad`, `iphone` as
`valia-iphone`, `home-assistant` as `ha-sofia` and `pfsense-wan` as
`opnsense-wan`; `proxmox` and `rpi-sofia` stay. The import names an unnamed
device from its router section when that name is usable, so most of these
start under another name, such as `pve` for `proxmox`. Find each device on
`/admin` by its address at Sofia and set the name. A device the registry
already knows can be named before step C; the import keeps an existing name.
None of these names is on the reserved list (checked 2026-12-27).

| address | name | note |
|---|---|---|
| 192.168.1.2 | opnsense-wan | |
| 192.168.1.4 | idrac-r730 | the router's `idrac` is a reserved name, so the import leaves it unnamed |
| 192.168.1.5 | huawei-ups | |
| 192.168.1.6 | switch-garaj | |
| 192.168.1.7 | wifi-router-garaj | |
| 192.168.1.8 | ha-sofia | |
| 192.168.1.10, .16 | rpi-sofia | one device: Ethernet .10 and Wi-Fi .16 |
| 192.168.1.11 | alarm-ip150 | |
| 192.168.1.12 | marantz-player | one section, two MACs |
| 192.168.1.13 | synology-nas | |
| 192.168.1.14 | boiler-ems-esp | |
| 192.168.1.15 | alarm-ch9121-ha | |
| 192.168.1.17 | home-400 | |
| 192.168.1.18 | re605x-extender | the LAN sees it under a second MAC, a separate device in the registry; merge that one into it |
| 192.168.1.19 | sony-tv-hol | one section, two MACs |
| 192.168.1.50 | breaker-apartment | |
| 192.168.1.51 | breaker-garage | |
| 192.168.1.52 | zigbee-gateway | |
| 192.168.1.53 | gas-detector | |
| 192.168.1.55 | neff-dishwasher | |
| 192.168.1.56 | irobot-s9 | |
| 192.168.1.57 | bosch-washer | |
| 192.168.1.58 | bosch-dryer | |
| 192.168.1.59 | hp-printer | |
| 192.168.1.60 | temp-hum-garage | |
| 192.168.1.61 | yale-front-door | |
| 192.168.1.62 | led-corridor | |
| 192.168.1.64 | led-living-room | |
| 192.168.1.65 | led-kitchen-upper | |
| 192.168.1.66 | led-kitchen-lower | |
| 192.168.1.67 | led-kids-room | |
| 192.168.1.68 | dehumidifier | |
| 192.168.1.69 | ac-living-room | |
| 192.168.1.70 | irrigation-pots | |
| 192.168.1.71 | bt-gateway-garage | |
| 192.168.1.72 | vent-garage | |
| 192.168.1.95 | none | no DNS name; leave it unnamed |
| 192.168.1.100 | emo-work-laptop | |
| 192.168.1.101 | emo-iphone | |
| 192.168.1.102 | emo-laptop2 | |
| 192.168.1.103 | emo-ipad | |
| 192.168.1.104 | portal | |
| 192.168.1.110 | bambu-p2s | |
| 192.168.1.111 | shelly-plug-p2s | |
| 192.168.1.127 | proxmox | the router's section says `pve` |
| 192.168.1.134 | esp-home | |
| 192.168.1.200 | hydrawise | no DNS name before |
| 192.168.1.205 | anca-mba | London's `anca-mba` holds the name, so the import leaves this one unnamed with a merge suggestion; accept it when it is the same laptop |
| 192.168.1.207 | mbp-london | already named in the registry; the import keeps it |
| 192.168.1.230 | win10-ds32 | |
| no reservation | valia-iphone | the device Sofia DNS called `iphone` |

## Changing things

- **A role's grants**: `ROLE_GRANTS` or `EVERYONE_GRANTS` in the wifi app
  (`src/lib/roles.ts`), deployed like any app change. The routers apply the
  new table on their next poll.
- **A site's mode** (`log` or `enforce`) and its manage switch: the
  registry's sites admin page. An observed site stays without rules whatever
  its mode. `/etc/site-agent.force-log` on the router turns enforce into log.
- **The agent itself**: edit `scripts/site-agent/site-agent.sh`, run
  `sh scripts/site-agent/test.sh`, and merge; CI runs both `provision.sh`
  scripts on the change.
- **A Mosquitto password**: change the key in Vault and run the site's
  `provision.sh`; for `mqtt_london_ha` also update ha-london's MQTT
  integration, for `mqtt_sofia_bridge` the `site-agent-sofia` login in
  ha-sofia's Mosquitto add-on (Emil's system: tell him first). The add-on
  takes logins from its options and applies them only at start, so set the
  login in its `logins` list (Supervisor `POST /addons/core_mosquitto/options`
  over `ssh vbarzin@192.168.1.8`, login shell for `$SUPERVISOR_TOKEN`), then
  restart it. The restart drops ha-sofia's own MQTT clients, the Paradox alarm
  included, for a few seconds; they reconnect on their own.

## Vault keys

All in `secret/wifi`, seeded by hand before the first apply that reads them
(ESO fails the whole ExternalSecret on a missing property):

| key | used by |
|---|---|
| `router_token` | the app's legacy London token, accepted for `format=2` and `format=3` |
| `router_token_london` | London's `/etc/site-agent.token` and the app |
| `router_token_sofia` | Sofia's `/etc/site-agent.token` and the app |
| `registry_token_phpipam` | phpipam-import, for `/api/registry/names` |
| `registry_token_clickhouse` | ClickHouse, for `/api/registry/macs.tsv` |
| `mqtt_london_agent` | London broker user `site-agent` |
| `mqtt_london_ha` | London broker user `ha-london` (ha-london's MQTT integration) |
| `mqtt_sofia_agent` | Sofia broker user `site-agent` |
| `mqtt_sofia_bridge` | the Sofia bridge's login `site-agent-sofia` on ha-sofia's broker |

## ClickHouse dictionary

`netsec.devices_by_mac` (`stacks/claude-sessions/files/schema.sql`) labels
MAC-keyed netsec rows with the device's name and owner
(`docs/architecture/network-security-monitoring.md`, "Phase 8: London").
Like every later schema change there, its DDL is applied by hand as the
default user. First apply `stacks/claude-sessions` (the named collection
`wifi_registry`, the default user's `named_collection_control`, the env var
from the `wifi-registry` Secret) and deploy the registry with
`/api/registry/macs.tsv`. Then:

```sh
sed -n '/^CREATE DICTIONARY IF NOT EXISTS netsec.devices_by_mac/,/^LAYOUT/p' stacks/claude-sessions/files/schema.sql |
  kubectl -n claude-sessions exec -i deploy/clickhouse -- bash -c 'clickhouse-client --password "$CLICKHOUSE_PASSWORD"'
kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
  'clickhouse-client --password "$CLICKHOUSE_PASSWORD" -q "SYSTEM RELOAD DICTIONARY netsec.devices_by_mac"'
kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
  'clickhouse-client --password "$CLICKHOUSE_PASSWORD" -q "SELECT status, element_count, last_exception FROM system.dictionaries WHERE database = '"'"'netsec'"'"' AND name = '"'"'devices_by_mac'"'"'"'
```

`status` must read `LOADED` with a non-zero `element_count`. A `401` in
`last_exception` means the env var is empty or the token differs from the
app's.

## Rollback to format 2

The app keeps serving `format=2` from the new tables to the legacy
`router_token`, so London can go back to the agent that ran before
site-agent. Rollback is a revert of the infra change that brought in
`scripts/site-agent/`. The earlier `provision.sh` does not know site-agent, so
take it off the router first, or the two agents would both edit the dhcp
sections:

1. On London: stop and disable the service (its stop removes the jump), then
   remove the include, the chain and the sets, and the `dr_` sections it made
   (the earlier agent writes its own sections again on its first poll):

   ```sh
   ssh root@10.3.2.6 '
     /etc/init.d/site-agent stop; /etc/init.d/site-agent disable
     uci -q delete firewall.site_agent; uci commit firewall
     iptables -F site_agent; iptables -X site_agent
     for s in $(ipset list -n | grep "^sa_"); do ipset destroy "$s"; done
     for s in $(uci show dhcp | sed -n "s/^dhcp\.\(dr_[0-9a-f]*\)=host$/\1/p"); do uci delete "dhcp.$s"; done
     uci commit dhcp; /etc/init.d/dnsmasq reload
     rm -f /usr/bin/site-agent /etc/init.d/site-agent /etc/rc.d/S99site-agent /etc/hotplug.d/dhcp/90-site-agent /etc/firewall.site-agent
     sed -i "/site-agent/d" /etc/sysupgrade.conf'
   ```

   The guest rules `sa_guest_signin` and `sa_guest_tunnel` and Mosquitto can
   stay: they do not depend on the agent.
2. Sofia's agent may keep running once Sofia is at observe on `/admin/sites`:
   it then writes nothing there, and the app keeps serving format 3. To take
   it off too, stop and disable `site-agent` and `mosquitto`, delete uci
   `firewall.site_agent`, and remove their files the same way.
3. Revert the infra change on master. CI's provision run puts the earlier
   agent back on London with `router_token`; or run the reverted
   `scripts/london-flint/provision.sh` from the devvm at once.
4. Check its log and its chain as the reverted `london-site.md` describes.
   The revert also swaps `SiteAgentSyncStale` back for the earlier alert,
   which reads `wifi_router_last_poll_timestamp_seconds`; the app still
   updates it on every format 2 poll.
