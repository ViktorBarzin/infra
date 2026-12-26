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
    sa["site-agent run<br/>observe"]
    sp["site-agent presence"] --> smq["Mosquitto 127.0.0.1:1883"]
  end
  la <-->|"GET state, PUT report"| app
  sa <-->|"GET state, PUT report"| app
  lmq --> hal["ha-london MQTT integration"]
  smq -->|"bridge, out only:<br/>tracker topics"| has["ha-sofia broker 192.168.1.8:1883"]
```

| site | router | `SA_MANAGE` | registry mode | what the agent changes on the router |
|---|---|---|---|---|
| London | `root@10.3.2.6`, GL 4.11.3 | `manage` | `enforce` | role sets and chain, reservations, conntrack of devices whose role changed |
| Sofia | `root@192.168.1.1`, GL 4.9.4 | `observe` | `log` | nothing (`site.observe-only`) |

Both routers run presence. Valchedrym and Mladost 3 have no agent yet
(phase 2). Router side in detail: `docs/architecture/london-site.md`, "Device
roles", and `docs/architecture/networking.md`, "Sofia home router".

**What it does.** The `run` instance long-polls
`GET /api/router/state?format=3`. The bearer token decides the site. The
server answers within 50 s, at once when the site's version has moved past the
agent's. The agent checks the body: an unknown role, or a device whose role
has no `role` line, refuses the whole body, and the agent keeps its last
state. It then writes the `mode`, `all`, `role`, `dev` and `own` lines to
`/etc/site-agent.state`. On a managed site it rebuilds the firewall from that
file, cuts the open homelab connections of each MAC whose role changed, and
applies the `host` lines to the dhcp sections behind `dnsmasq --test`. It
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
| `/etc/site-agent.conf` | `SA_SITE=london`, `SA_MANAGE=manage`, `SA_EGRESS=wgclient1`, `SA_LAN_CIDR=192.168.8.0/24`, `SA_HOMELAB_NETS="10.0.0.0/8 192.168.1.0/24"`, `SA_PRESENCE=1` | `SA_SITE=sofia`, `SA_MANAGE=observe`, `SA_LAN_CIDR=192.168.1.0/24`, `SA_PRESENCE=1` |
| `/etc/site-agent.token` (600) | `router_token_london` | `router_token_sofia` |
| `/etc/site-agent.state` | last applied state | last applied state |
| `/etc/site-agent.presence` | trackers published | trackers published |
| `/etc/site-agent.mqtt/mosquitto_pub` (600) | the agent's MQTT login | the agent's MQTT login |
| `/etc/firewall.site-agent`, uci `firewall.site_agent` | firewall include | none |
| uci `firewall.sa_guest_signin`, `firewall.sa_guest_tunnel` | guest network closed except the sign-in page | none |
| `/etc/mosquitto/mosquitto.conf`, `/etc/mosquitto/passwd` | listeners 127.0.0.1 and 192.168.8.1, users `site-agent`, `ha-london` | listener 127.0.0.1, user `site-agent`, bridge to 192.168.1.8 |
| `/var/run/site-agent.pid` | pid of `run`; the include adds the jump only while it is alive | pid of `run` |
| `/tmp/site-agent/` | runtime: `version`, `lastsync`, `lastreport`, the last body | same |

## Verbs

`/usr/bin/site-agent <verb>` on the router:

| verb | does |
|---|---|
| `run` | the long-poll loop (procd instance `run`) |
| `once` | one poll that answers at once, then applies it; `provision.sh` runs it for the first sync |
| `report` | send the report now (the DHCP hotplug calls it) |
| `presence` | the presence loop (procd instance `presence`) |
| `presence-once` | one presence pass |
| `firewall` | rebuild the sets and the chain from the state file, with the jump only while `run` is alive (the firewall include calls it; no-op when observing) |
| `report-body` | print the report without sending it |
| `set-hash` | print the hash of the router's host sections that the poll sends, or `unreadable` |
| `alive` | exit 0 while the `run` instance is alive |

## Checks

```sh
ssh root@10.3.2.6 'logread -e site-agent | tail -30; /etc/init.d/site-agent status; date +%s; cat /tmp/site-agent/lastsync'
ssh root@10.3.2.6 'cat /etc/site-agent.state; iptables -S site_agent; iptables -S forwarding_lan_rule | grep -c site_agent'
ssh root@192.168.1.1 'logread -e site-agent | tail -30; cat /tmp/site-agent/lastsync; /usr/bin/site-agent report-body | head'
```

- `sync ok: <site> state now at version N` is logged whenever the state
  changed. `lastsync` is the time of the last good poll.
- London must show exactly one jump to `site_agent` while the agent runs.
- Sofia must show no `site_agent` chain and no `sa_` set; `provision.sh` warns
  if it finds one.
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

## Changing things

- **A role's grants**: `ROLE_GRANTS` or `EVERYONE_GRANTS` in the wifi app
  (`src/lib/roles.ts`), deployed like any app change. The routers apply the
  new table on their next poll.
- **A site's mode** (`log` or `enforce`): the registry's sites admin page. An
  observed site stays without rules whatever its mode.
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
2. Sofia's agent may keep running: it writes nothing there, and the app keeps
   serving format 3. To take it off too, stop and disable `site-agent` and
   `mosquitto` and remove their files the same way.
3. Revert the infra change on master. CI's provision run puts the earlier
   agent back on London with `router_token`; or run the reverted
   `scripts/london-flint/provision.sh` from the devvm at once.
4. Check its log and its chain as the reverted `london-site.md` describes.
   The revert also swaps `SiteAgentSyncStale` back for the earlier alert,
   which reads `wifi_router_last_poll_timestamp_seconds`; the app still
   updates it on every format 2 poll.
