# Runbook: home resilience drill (Sofia router)

A drill that breaks the Sofia home router on purpose, one fault at a time, and
measures how the house copes. Run it again after a GL firmware upgrade, after a
change to kmwan, AdGuard Home, the watchdog or the perimeter rules, and after a
change to the break-glass path. Plan: `docs/plans/2026-12-26-home-resilience.md`.

```
devvm: resilience-drill-ctl.sh ──copies, starts, then may lose the router──┐
   │                                                                        │
   ├─▶ Proxmox host 192.168.1.127: probe "household" (every 2 s)            │
   │     dig @192.168.1.1 internet / .me / .lan, HTTPS to Cloudflare        │
   ├─▶ break-glass VM (user breakglass): probe "breakglass" (every 5 s)     │
   │     ssh router true, ssh pve-selftest true                             │
   └─▶ router 192.168.1.1: /tmp/sofia-drill.sh, detached ◀──────────────────┘
         case timers + dead-man revert by themselves; log in /tmp/sofia-drill
         and syslog tag sofia-drill (NAS Log Center, Loki)
```

## Files

| File | Runs on | What it does |
|---|---|---|
| `scripts/sofia-flint/resilience-drill.sh` | router, busybox ash, as `/tmp/sofia-drill.sh` | The cases, the reverts, the checks. Copied at run time, not installed by `provision.sh`: it lives in RAM and a reboot removes it |
| `scripts/sofia-flint/resilience-drill-probe.sh` | Proxmox host, break-glass VM, as `/tmp/sofia-drill-probe.sh` | Client-side probes; one line per try, `<epoch_ms> <check> ok\|fail <ms> <detail>` |
| `scripts/sofia-flint/resilience-drill-ctl.sh` | devvm | `dry-run`, `start`, `wait`, `status`, `collect`, `verify-boot`, `stop` |
| `scripts/sofia-flint/resilience_drill_collect.py` | devvm | One table per case from the three logs |
| `scripts/sofia-flint/sofia_resilience_drill_test.py` | devvm, `pytest` | The router script under dash with stand-ins: reverts, timer, lock, quiet window |

Run directory on the devvm: `~/.local/state/sofia-resilience-drill/<UTC time>/`
(`start.txt`, `drill.log`, `household.log`, `breakglass.log`, `report.txt`).

## Cases

| Case | Change (runtime only) | Revert | Expected |
|---|---|---|---|
| `a1-cut` | `. /lib/functions/kmwan.sh; force_dead wan` for 120 s, as the 2026-12-26 tests did | `restore_detect wan` | Household HTTPS leaves from `2.56.52.209` within seconds; kmwan returns to A1 after the revert |
| `homelab-gone` | Chain `sofia_drill_hl`, jumped to first from FORWARD and INPUT, drops `172.31.255.2` and `10.0.0.0/8` both ways, for 180 s; conntrack entries for them deleted | delete the jumps and the chain | Internet lookups stay fast; `.me` answers from the public resolvers (public address instead of `10.0.20.203`) after AdGuard Home's ~2 s fallback; `.lan` DHCP names resolve; break-glass reaches the router and PVE |
| `both` | the two above together for 120 s | both reverts | As both rows above |
| `agh-crashloop` | `kill -9` AdGuard Home's procd instance each time procd respawns it (respawn 3600/5/5, so it gives up after 5 respawns) | GL `set_config enabled true` if AGH is off, else `/etc/init.d/adguardhome restart` | `sofia-agh-watchdog` writes `/tmp/sofia-agh-failover` about 30 s after AGH stops answering and GL hands DNS to dnsmasq; the watchdog's trial copy turns AGH back on about 120 s later |
| `router-reboot` | `reboot`; only with `--with-reboot` | none needed | `verify-boot` passes |

The chain drops replies on INPUT for the router's own traffic and does not
touch OUTPUT: a DROP in OUTPUT fails at once with EPERM, so AdGuard Home would
fall back faster than when the R730 is really off. The Proxmox host stays up in
`homelab-gone`, which is what the break-glass path needs.

## How it puts things back

- **Runtime only.** No `uci commit`, no flash writes: a reboot undoes every case.
- **Per-case timer.** Before each change the drill starts a detached timer
  (`start-stop-daemon -b`) that reverts the case 60 s after its planned end.
  The drill cancels it when it reverts by itself.
- **Dead-man.** Before the first case a detached dead-man is armed for the
  worst-case length of the plan plus 3 minutes; it reverts whatever is still
  applied and releases the locks.
- **Check after each case.** A1 online in kmwan, default route on `eth2` and
  not dead, no `sofia_drill_hl` rules, AdGuard Home on in uci, running under
  procd, answering on 3053, its `adg_redirect` chain present, the watchdog
  running, no `/tmp/sofia-agh-failover`. If this fails within 120 s, the drill
  stops and runs no further case.
- **Firewall reloads.** GL reloads the firewall on WAN and AdGuard Home events,
  which removes the drill's jumps; during `homelab-gone` and `both` the drill
  puts them back each second (`reasserted` in the log).
- **CI's provision run.** It runs at :17 UTC and after every push to
  `scripts/sofia-flint/`. No case starts if it could overlap :12 to :25; the
  drill waits instead. While cases run, the drill holds `provision.sh`'s own
  lock `/tmp/provision.lock`, so a run after a push skips.
- **One at a time.** `/tmp/sofia-drill.lock`; a new drill is refused while one
  runs or while a timer of an earlier one is pending.
- **Start check.** The drill refuses to start unless the router passes the
  check above, and skips an A1 case unless kmwan has `secondwan` online.

## Run it

From the devvm, as `wizard`, in `~/code/infra` on an up-to-date `master`.
Total: about 16 minutes of cases (worst case 27), plus the wait for the
quiet window. Started at 02:20 UTC, the first case begins at 02:27:30 and the
run ends about 02:43 (02:57 at the latest, when the dead-man fires).

```sh
presence claim router:sofia-flint --ttl 5400 --purpose "home resilience drill: breaks the Sofia router on purpose, reverts itself"
scripts/sofia-flint/resilience-drill-ctl.sh dry-run      # prints every step; must end with the agh-crashloop lines
scripts/sofia-flint/resilience-drill-ctl.sh start        # probes + drill, detached; returns at once
scripts/sofia-flint/resilience-drill-ctl.sh wait         # blocks until the router logs the end (polls every 30 s)
scripts/sofia-flint/resilience-drill-ctl.sh collect      # stops the probes, prints the tables
```

Then the reboot, separately, so the router's log is collected first:

```sh
PROBE_SECS=900 scripts/sofia-flint/resilience-drill-ctl.sh start --case router-reboot --with-reboot
# wait until ssh root@192.168.1.1 answers again (about 2 minutes), then:
scripts/sofia-flint/resilience-drill-ctl.sh verify-boot
scripts/sofia-flint/resilience-drill-ctl.sh collect      # no router log after a reboot: one whole-run table
presence release router:sofia-flint
```

`--case NAME` (repeatable) runs only those cases. During `homelab-gone` and
`both` the devvm cannot reach the router, and during the A1 cases it has no
internet; `wait` keeps polling through both.

**Stop now:** `scripts/sofia-flint/resilience-drill-ctl.sh stop` (or on the
router `sh /tmp/sofia-drill.sh stop`, which also works over break-glass:
`ssh router sh /tmp/sofia-drill.sh stop` on the VM). It reverts every case and
prints `verified: router back to normal`.

## Read the result

`collect` prints one table per case:

| Row | Source |
|---|---|
| failover, router | `failover secs=` in the drill log: kmwan reports A1 offline (A1 cases), or the watchdog's marker appears (`agh-crashloop`) |
| failover, client | first HTTPS from the Proxmox host whose Cloudflare trace says `ip=2.56.52.209` |
| recovery, router / client | kmwan reports A1 online / first HTTPS from the A1 address after the revert |
| `<check>: failed / tries, longest outage` | the probes inside the case window (to 15 s after it ends); longest outage = first failed try to the next good one |
| `dns-me answers seen` | `10.0.20.203` from Technitium, a public address from the fallback |
| revert verified | the drill's check after the case |

Gaps to expect: one DNS timeout and about 3 s of break-glass loss at each WAN
switch (`docs/architecture/networking.md`, "Backup WAN through rpi-sofia").
Alerts that fire on purpose during a run: `FlintSofiaOnBackupWan` (A1 cases,
delivered after A1 returns) and `FlintDnsFailover` (`agh-crashloop`).
