# Runbook: home resilience drill (Sofia router)

A drill that breaks the Sofia home router on purpose, one fault at a time, and
measures how the house copes. Run it again after a GL firmware upgrade, after a
change to kmwan, AdGuard Home, the watchdog or the perimeter rules, and after a
change to the break-glass path. Plan: `docs/plans/2026-12-26-home-resilience.md`.

The drill is driven from the break-glass VM (`docs/runbooks/breakglass-host.md`),
because the devvm loses the internet during the A1 cases and the router during
`homelab-gone`, and so does any Claude session on it. The VM keeps its own
internet and reaches the router over the tailnet, with about 3 s of loss at
each WAN switch.

```
devvm session ── probe-pve ──▶ Proxmox host 192.168.1.127: probe "household" (every 2 s)
   │                               dig @192.168.1.1 internet / .me / .lan, HTTPS to Cloudflare
   │                               detached, stops itself after PROBE_SECS
   └─ ssh, launch ──▶ break-glass VM, user breakglass, transient unit sofia-drill-<time>
                        resilience-drill-ctl.sh run-all --with-reboot
                        ├─ probe "breakglass" (every 5 s): ssh router true, ssh pve-selftest true
                        └─ ssh router (tailnet) ──▶ router 192.168.1.1: /tmp/sofia-drill.sh, detached
                              case timers + dead-man revert by themselves; log in /tmp/sofia-drill
                              and syslog tag sofia-drill (NAS Log Center, Loki)
```

The VM never uses its root key on the Proxmox host (that login posts the
critical alert `PVEsshLoginWithBreakglassHostKey`): the household probe is
started from the devvm before the run and fetched from the devvm after it.

## Files

| File | Runs on | What it does |
|---|---|---|
| `scripts/sofia-flint/resilience-drill.sh` | router, busybox ash, as `/tmp/sofia-drill.sh` | The cases, the reverts, the checks. Copied at run time, not installed by `provision.sh`: it lives in RAM and a reboot removes it |
| `scripts/sofia-flint/resilience-drill-probe.sh` | Proxmox host, break-glass VM, under `/tmp` | Client-side probes; one line per try, `<epoch_ms> <check> ok\|fail <ms> <detail>` |
| `scripts/sofia-flint/resilience-drill-ctl.sh` | break-glass VM (user `breakglass`) or devvm | `run-all`, `launch`, `dry-run`, `start`, `wait`, `status`, `collect`, `verify-boot`, `stop`; on the devvm also `probe-pve`, `collect-vm` |
| `scripts/sofia-flint/resilience_drill_collect.py` | either | One table per case from the three logs |
| `scripts/sofia-flint/sofia_resilience_drill_test.py`, `sofia_resilience_drill_ctl_test.py` | devvm, `pytest` | The router script under dash with stand-ins (reverts, timer, lock, quiet window); `run-all` reboots only after its own clean run |

The ctl script picks its mode from the user: `breakglass` drives from the VM
(router = ssh alias `router`, break-glass probe local, Proxmox host not
touched), anyone else is the devvm mode (router `root@192.168.1.1`, both
probes over ssh). `DRILL_HOST=devvm|breakglass` overrides it. The VM gets the
scripts from its clone of the public repo, `~/infra` (cloud-init clones it;
`git -C ~/infra pull` brings it up to date).

Run directory: `~/.local/state/sofia-resilience-drill/<UTC time>/` of the user
that ran it. A `run-all` directory holds `run-all.log`, `RESULT`, `main/`
(`start.txt`, `drill.log`, `breakglass.log`, `report.txt`) and, after a reboot,
`reboot/` (the same plus `verify-boot.txt`). `runs.log` next to the run
directories gets one line per `run-all`:
`<epoch> <time> rc=0 main=finished:rc=0 reboot=ok dir=...`.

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

Two devvm sessions: one starts the run and ends its turn, a later one reads
the result. The devvm can lose the internet in between; nothing depends on it.

Total: about 16 minutes of cases (worst case 27) after the wait for the quiet
window, then the reboot. Started at 02:20 UTC (or any time from 02:00), the
drill waits until 02:27, the first case begins about 02:27:30, the cases end about
02:43 (02:57 at the latest, when the dead-man fires), the router reboots about
02:44:30 and is back about 02:47, and `run-all` exits about 02:50. Worst case,
with the dead-man, a 15-minute reboot and a verify-boot retry: 03:20.

**Session 1, at T-5 min** (02:15 UTC for a 02:20 start), as `wizard` in
`~/code/infra` on an up-to-date `master`:

```sh
BG="ssh -i $HOME/.ssh/breakglass-vm breakglass@92.5.37.10"
presence claim router:sofia-flint --ttl 5400 --purpose "home resilience drill: breaks the Sofia router on purpose, reverts itself"
$BG 'git -C ~/infra pull -q --ff-only && git -C ~/infra log --oneline -1'      # same commit as master here
$BG '~/infra/scripts/sofia-flint/resilience-drill-ctl.sh run-all --dry-run --with-reboot'
#   prints both plans; must show "health now: ok" twice, ssh-router ok lines, and end "dry-run rc=0"
PROBE_SECS=4200 scripts/sofia-flint/resilience-drill-ctl.sh probe-pve        # household probe until 03:25
$BG '~/infra/scripts/sofia-flint/resilience-drill-ctl.sh launch --with-reboot'
#   "Running as unit: sofia-drill-<time>.service"; end the turn here
```

`launch --at '2026-12-27 02:20:00 UTC' --with-reboot` starts it at a fixed time
from a transient timer instead. Either way the unit runs under systemd on the
VM, so closing the SSH session does not stop it. `run-all` does: push the
drill, refuse early on lock or health, start the break-glass probe, start the
drill, wait for its end, collect `main/`; then, only if the drill log of this
run says `finished rc=0` (every revert verified) and `--with-reboot` was
given, start `router-reboot`, keep the router's apply line before `/tmp` goes,
wait up to 15 minutes for `ssh router` to answer again, wait 90 s, run
`verify-boot` (once more after 120 s if it fails) and collect `reboot/`. It
exits 0 only if all of that passed.

**Session 2, after the worst-case end plus a margin** (03:30 UTC):

```sh
BG="ssh -i $HOME/.ssh/breakglass-vm breakglass@92.5.37.10"
$BG 'systemctl list-units "sofia-drill-*" --no-legend; tail -n 2 ~/.local/state/sofia-resilience-drill/runs.log'
#   no unit left = finished; the last line has rc=, main= and reboot=
scripts/sofia-flint/resilience-drill-ctl.sh collect-vm     # copies the VM's last run, adds the household probe, prints the tables
scripts/sofia-flint/resilience-drill-ctl.sh verify-boot    # adds the cluster checks (netsec-agh rows) the VM cannot run
presence release router:sofia-flint
```

If a unit is still running, follow it with
`$BG 'sudo journalctl -fu sofia-drill-<time>'`. If `reboot=skipped`, the main
run did not verify every revert: read `main/report.txt` before rebooting by
hand (`PROBE_SECS=900 scripts/sofia-flint/resilience-drill-ctl.sh start --case router-reboot --with-reboot`
from the devvm, then `verify-boot` and `collect`).

`--case NAME` (repeatable) runs only those cases. The devvm mode still works
for a run by hand from the devvm (`dry-run`, `start`, `wait`, `collect`,
`verify-boot`); during `homelab-gone` and `both` the devvm cannot reach the
router, and during the A1 cases it has no internet, so `wait` keeps polling
through both.

**Stop now:** on the VM `~/infra/scripts/sofia-flint/resilience-drill-ctl.sh stop`
(or `ssh router sh /tmp/sofia-drill.sh stop`); from the devvm the same `stop`
when it reaches the router. It reverts every case and prints `verified:
router back to normal`. Stop a running `run-all` first with
`sudo systemctl stop sofia-drill-<time>` on the VM, or it goes on to the next
step.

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
