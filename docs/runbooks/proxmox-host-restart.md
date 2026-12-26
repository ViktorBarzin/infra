# Planned restart of the Proxmox host (R730)

A planned restart stops every VM, so the whole estate is down for its
duration. This runbook makes the restart clean and short, and measures it.
For an unplanned problem, read "Rebooting the host" in
`docs/runbooks/proxmox-host.md` first: on 2026-10-23 the fault was the router,
not the host.

## How it works

```
devvm (agent)                       Synology NAS (192.168.1.13)           iDRAC (192.168.1.4)
  pre-flight, baseline ─┐
  arm watcher ──────────┼──────────> restart_watch.sh (5 s loop)
  hold groups 2-4       │
  GracefulShutdown POST ┴──────────────────────────────────────────────> ACPI power button
  (devvm stops after the cluster)    sees PowerState Off
                                     runs powercheck-armv8 once ────────> Redfish "On"
                                     posts each comeback to Slack #alerts
  devvm boots after OPNsense;        "every watched target is back"
  its timer releases the apps,
  the agent's thread resumes for the done checks
```

- **Shutdown**: the iDRAC GracefulShutdown is the same Redfish call the
  power watchdog sends on a power cut. The host runs `pve-guests` stop:
  Proxmox stops one startup-order group at a time, in reverse order, and
  the guests in one group in parallel (up to 8). The worst case is
  120 + 180 + 180 + 60 + 120 + 60 s = 12 min. The devvm has its own group
  and stops after the cluster.
- **Power-on**: the watcher runs the watchdog binary once. Its UPS gate
  passes on stable mains and charge, and it sends Redfish `On`. The DSM
  task runs the same binary every 5 min, so it powers the host on even if
  the watcher dies.
- **Boot**: guests start in `playbooks/reboot-boot-order.yml` order:
  OPNsense, wait 30 s, the devvm, docker-registry, k8s-master, wait 30 s,
  the five workers, then Home Assistant and Windows10. The devvm comes
  first so its auto-release timer and the agent are back before the cluster.
- **Apps come back in waves**: `homelab restart hold` holds the apps of
  restart groups 2 to 4 at 0 before the shutdown, so they do not start
  with the host and group 1 gets the disk first. After the boot,
  `homelab restart release` waits for group 1, then brings back groups 2,
  3 and 4 in batches. Design: `docs/architecture/restart-waves.md`.
- BIOS `AcPwrRcvry` is `Last` on purpose: after a power cut the watchdog
  powers the host on only when the UPS battery is safe.

## Who does what

| Role | Does |
|---|---|
| Agent on the devvm | Pre-flight, baseline, quiet mode, arms the watcher, holds the apps with auto-release, sends the shutdown. When the devvm is back, runs the done checks |
| devvm timer `homelab-restart-auto` | Releases the apps once every node has booted again |
| NAS watcher | Timeline, power-on, Slack milestones, a warning if the host is still On 15 min after the shutdown |
| Viktor | Watches Slack #alerts and, on site, the iDRAC virtual console. Decides what to do if the warning fires. Nothing forces the power off |

## Hardware work: the host stays off

For cleaning or other work inside the box, nothing may power the host on
until the work is done. Both the watcher and the DSM task run the watchdog,
and it powers an Off host on within 5 min. So:

- Before the shutdown, hold power-on:
  `ssh Administrator@nas 'touch ~/server-power-cycle/powercheck.disable'`.
  The watchdog then logs its decisions as `[DRY-RUN]` and acts on nothing.
- Arm the watcher with a longer limit, for example
  `GIVE_UP_SECS=14400 setsid nohup ./restart_watch.sh ...`.
- Add the length of the work to the Alertmanager silence and to the hold.
  For 4 h of work, silence for 8 h and run `homelab restart hold --for 10h`.
  A hold lasts at most 24 h. A hold that ends while the host is off holds
  nothing at the boot, so every app starts with the host.
- Unplugging the power cords is safe: `AcPwrRcvry` is `Last`, and the last
  state is Off, so the host stays off when they go back in.
- When the work is done, press the front power button. The watcher posts
  each comeback as usual.
- In the done checks, remove `powercheck.disable`. Until then the watchdog
  cannot shut the host down on a power cut.
- If the NAS is powered off for the work too, the watcher stops with it:
  there is no Slack timeline and no power-on. Read the timings from the
  iDRAC lifecycle log instead
  (`SSHPASS="$P" sshpass -e ssh root@192.168.1.4 racadm lclog view -n 80`).
  After the cords go back in, the iDRAC clock runs on UTC until its NTP
  sync, then on EET, so the log mixes the two. Remove the NAS files from
  the done checks when the NAS is back.

## 1. Pre-flight (agent)

1. Pick the window. Do not start during the nightly chain (from 00:00 UTC,
   `ssh root@192.168.1.127 systemctl status nightly-chain`), on Sunday from
   21:00 UTC (k8s upgrade chain), or while the kured lock is held
   (`ssh root@192.168.1.127 kured-lock holder`).
2. `presence claim host:proxmox-1 --purpose "planned host restart"`.
3. Apply pending config, each with `--check --diff` first:
   - Boot order: `ansible-playbook -i playbooks/inventory.ini playbooks/reboot-boot-order.yml`.
   - Monthly Proxmox upgrade, when packages wait:
     `ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags pve-upgrade`.
     The previous kernel stays in the boot menu as a fallback.
4. Check the POST settings that cost boot time. The target values are
   `MemTest`, `PxeDev1EnDis` and `ErrPrompt` all `Disabled` (decided with
   Viktor 2026-12-18; `ErrPrompt` Enabled stops the boot at "F1 to
   continue" on any POST warning), and the iDRAC setting
   `CollectSystemInventoryOnRestart` `Disabled`:
   ```sh
   P=$(vault kv get -field=monitoring_idrac_password secret/viktor)
   curl -sk -u "root:$P" https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Bios \
     | jq '.Attributes | {MemTest, PxeDev1EnDis, ErrPrompt}'
   SSHPASS="$P" sshpass -e ssh root@192.168.1.4 racadm get LifecycleController.LCAttributes.CollectSystemInventoryOnRestart
   ```
   If a BIOS value differs, stage a job. It runs during the next POST and
   adds one extra POST to this restart:
   ```sh
   curl -sk -u "root:$P" -X PATCH -H 'Content-Type: application/json' \
     -d '{"Attributes":{"MemTest":"Disabled","PxeDev1EnDis":"Disabled","ErrPrompt":"Disabled"}}' \
     https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Bios/Settings
   curl -sk -u "root:$P" -X POST -H 'Content-Type: application/json' \
     -d '{"TargetSettingsURI":"/redfish/v1/Systems/System.Embedded.1/Bios/Settings"}' \
     https://192.168.1.4/redfish/v1/Managers/iDRAC.Embedded.1/Jobs
   ```
   The iDRAC setting applies at once:
   `SSHPASS="$P" sshpass -e ssh root@192.168.1.4 racadm set LifecycleController.LCAttributes.CollectSystemInventoryOnRestart Disabled`.
5. Baseline, saved under the scratchpad:
   - `scripts/cluster_healthcheck.sh --json > baseline-health.json`
   - `ssh root@192.168.1.127 qm list > baseline-qm.txt`
   - `kubectl get pods -A --no-headers | grep -v -E 'Running|Completed' > baseline-pods.txt`
   - A guest that is running but has `onboot: 0` (for example the
     ha-fleet test box, VM 310) does not come back by itself. Note it
     for the done checks.
6. Copy the watcher to the NAS and give it the Slack token for this run:
   ```sh
   rsync scripts/server_safe_poweroff/restart_watch.sh Administrator@nas:~/server-power-cycle/
   vault kv get -field=slack_bot_token secret/viktor | sed 's/^/SLACK_BOT_TOKEN=/' \
     | ssh Administrator@nas 'umask 077; cat > ~/server-power-cycle/restart-watch.env'
   ```
7. Check the restart groups. It changes nothing:
   ```sh
   homelab restart check
   ```
   It lists each group with its namespaces and workload counts, and must
   exit 0 outside a maintenance window. It names each namespace with no
   `restart-group` label or an unknown value: that namespace would start
   with the host. Add the label in the stack that creates the namespace
   and apply it. It also fails when the operator,
   `deploy/go-kube-downscaler` in `kube-downscaler`, is missing or not
   Ready. When it exits 0, save the baseline for the done checks:
   `homelab restart status > baseline-restart.txt`.

   During a maintenance window it also fails with "a maintenance window is
   open": each Twin is a Deployment labelled `island-twin=true`. That is
   expected. Go on with the restart, and skip `hold` in step 3.2 and
   `release` in section 5.

## 2. Quiet mode (agent)

1. Silence Alertmanager for 4 h, before `homelab restart hold`.
   Alertmanager is in `monitoring`, restart group 2, so the hold stops it
   and it cannot take a silence after that. 4 h covers the hold, the
   restart and the release. Alertmanager keeps silences on its PVC, so the
   silence survives the restart. Keep the ID it prints:
   ```sh
   kubectl -n monitoring exec prometheus-alertmanager-0 -- amtool silence add \
     --alertmanager.url=http://localhost:9093 --duration=4h \
     --comment="planned host restart" 'alertname=~".+"'
   ```
   Gatus on mx2 is outside Alertmanager. It posts "homelab unreachable"
   and its recovery to Slack. That is expected, and it is a second view
   from outside.
2. Stop the household uplink watcher on rpi-sofia, so emo gets no email:
   `ssh pi@192.168.1.10 sudo systemctl stop home-uplink-watch.timer`.

## 3. Arm and shut down (agent)

1. Arm the watcher, and wait for its "watcher armed" post in #alerts:
   ```sh
   ssh Administrator@nas 'cd ~/server-power-cycle && setsid nohup ./restart_watch.sh >/dev/null 2>&1 &'
   ```
   The post lists targets that were down before the restart. The watcher
   does not wait for them. Its public target is Authentik's health URL,
   `https://authentik.viktorbarzin.me/-/health/live/`. Authentik is in
   restart group 1, so it answers before `release` runs. The blog at
   `viktorbarzin.me` is in `website`, group 3, and stays down until its
   wave.
2. Hold the apps of restart groups 2 to 4 at 0. Run it right before the
   shutdown: the apps are down for their users from here.
   ```sh
   homelab restart hold --auto-release
   ```
   `--auto-release` then saves each node's boot ID and the hold's end time
   in `~/.local/state/homelab/restart-auto-release.json`. The devvm timer
   `homelab-restart-auto` starts `release` by itself once every node has
   booted again and is Ready, or 15 min after it first sees a node with a new
   boot ID, if one never returns (section 5). A hold without `--auto-release` removes
   the marker.
   It sets `downscaler/force-downtime: "until <now + 6 h>"` on each
   namespace in groups 2 to 4. Within 30 s the operator scales each
   Deployment and StatefulSet there to 0, suspends each CronJob, and
   records each count on the workload. `hold` waits up to 5 min for that.
   If it names workloads that are not at 0, those start with the host as
   before, and the shutdown can go on. The hold ends by itself after 6 h,
   so a missed `release` still brings every app back. For hardware work,
   set `--for` as "Hardware work: the host stays off" says.
   `hold` may end with `presence: warning: dolt unreachable (...); continuing`.
   That is expected: presence keeps its claims in `beads-server`, a
   group 2 namespace that the hold has just scaled to 0.

   `hold` refuses while a maintenance window is open. Each Twin is a
   Deployment in its app's namespace, so the operator would scale the
   Twins to 0 too. Skip `hold` and `release` for that restart.
3. Mark the time and send the shutdown. The devvm stops after the
   cluster, so this is about the last command it runs:
   ```sh
   ssh Administrator@nas 'date +%s > ~/server-power-cycle/restart-watch.t0'
   P=$(vault kv get -field=monitoring_idrac_password secret/viktor)
   curl -sk -u "root:$P" -H 'Content-Type: application/json' \
     -d '{"ResetType":"GracefulShutdown"}' \
     https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset
   ```

## 4. Watch (Viktor)

Slack #alerts shows, with the time since the shutdown: iDRAC `On -> Off`,
the power-on, iDRAC `Off -> On`, then each target as it comes back, and
"every watched target is back". The iDRAC virtual console
(`https://192.168.1.4`) shows POST and the boot.

- "still reports On 15 min after the shutdown": the host is stuck in the
  shutdown. Look at the console. A forced stop
  (`ResetType` `ForceOff`) can cut a VM mid-write, so it is your decision.
- "stopped watching after 60 min": the watcher has given up. The DSM
  task still powers the host on if it is Off.

## 5. Release the apps (agent, when the devvm is back)

With `hold --auto-release`, nobody starts it: the devvm timer
`homelab-restart-auto` runs `homelab restart auto` every minute, and that
starts `release` once every node has a new boot ID and is Ready. Follow it
with `journalctl -u homelab-restart-auto -f`. A release that fails runs
again on the next tick. One that failed only because workloads were not
Ready finds nothing held on that tick, exits 0 and removes the marker; one
that left a namespace held retries until the hold's end time removes it. A
release you start by hand while the timer's runs fails at once with
"another homelab restart hold or release is running"; the timer waits for
yours. Both take one lock in `~/.local/state/homelab/restart.lock`, and
the timer's holds it for its whole release. To take over by hand, stop it
first: `sudo systemctl stop homelab-restart-auto.timer
homelab-restart-auto.service` (SIGTERM ends the release cleanly), and start
the timer again afterwards. Start it by hand only after a hold without
`--auto-release`, when the watcher posts "every watched target is back", so
the group 1 checks read fresh status, not the status from before the
shutdown. It can run for over an hour: up to 30 min for group 1, then
about 10 batches of up to 5 min each. A rehearsal with the VMs up took
59 min, and groups 2 and 3 were back after 12 min. Start it so that a
closed shell does not stop it, and follow the log:

```sh
setsid nohup homelab restart release > ~/restart-release.log 2>&1 &
tail -f ~/restart-release.log
```

`homelab restart status` shows where it is at any time. Its
first line is `presence: warning: dolt unreachable (...); continuing`.
That is expected until the group 2 batch with `beads-server` is Ready,
because presence keeps its claims there.

1. It waits up to 30 min for group 1: the operator, a Vault pod with
   `vault-active=true`, the dbaas Postgres cluster and its primary, the
   dbaas MySQL StatefulSet, and the Technitium, Traefik and Authentik
   server Deployments, all Ready. It prints the checks that still fail.
   The 30 min starts when `release` starts, so it also covers the wait for
   the API server to answer.
2. Before the first check and on each retry, it looks on every node for
   the stuck `fstrim` described under "When the recovery stalls". It kills
   one that runs over 1 min on a path that is not a mount point, and
   prints the node, PID and path.
3. Then it releases group 2, then 3, then 4, in batches of at most 40
   workloads, `forgejo` first in its group and `uptime-kuma` last. Each
   batch waits up to 5 min until
   its Deployments and StatefulSets are Ready. It names the late ones and
   starts the next batch.
4. It ends with the workloads that are not Ready, and exits non-zero when
   there are any. When it cannot remove a hold, it tries again for 2 min,
   then goes on with the next batch. It ends by naming each namespace it
   could not release, and exits non-zero. Run it again to finish them.

If it does not finish:

- **Group 1 still fails at 30 min**: `release` stops, releases nothing and
  exits non-zero. Read the failing checks and "When the recovery stalls"
  below, then run `release` again. `homelab restart release --force` skips
  the wait. Use it only when you decide the failing check can wait.
- **It stopped part way**: run it again. It skips the namespaces that are
  no longer held.
- **Nobody runs it**: the hold ends at its end time, 6 h after `hold` by
  default, and the operator brings every held app back at once.

## 6. Done checks (agent)

The restart is done when nothing that was green in the baseline is red:

1. `qm list` shows every guest from `baseline-qm.txt` running. Start the
   `onboot: 0` guests noted in step 1.5 with `qm start <vmid>`.
2. All 6 nodes `Ready`.
3. `homelab restart status` shows no held namespace, and each group has at
   least as many Ready workloads as in `baseline-restart.txt`.
4. `scripts/cluster_healthcheck.sh --json` has no check that is green in
   `baseline-health.json` and red now.
5. No pod is Pending or CrashLoopBackOff for more than 10 min, except the
   ones in `baseline-pods.txt`.
6. Public URLs answer from outside: every Gatus endpoint on mx2 is green
   (`ssh ubuntu@92.5.132.215`, `docs/runbooks/backup-mx.md`).

### When the recovery stalls

All VM disks share one spinning RAID-1 (`sdc`, VG `pve`). For the first
hour after the boot it runs near 90% busy, so pods come back slowly. Three
faults turn that slow start into a stall. `homelab restart release` finds
and kills the stuck `fstrim` itself while it waits for group 1. Check for
the others:

- **The host boots, but Proxmox never starts.** On 2026-12-26 the OS came
  up 1.5 min after the watcher's power-on and answered ping, but the web UI
  on `:8006` never answered and no VM started for 5 h. The watcher only
  powers on a host that is Off, and it stops after 60 min. If
  `https://192.168.1.127:8006/` does not answer 15 min after iDRAC reports
  On, look at the iDRAC virtual console first: the host keeps no journal
  across boots, so the screen is the only record of where it hangs. Then
  power-cycle it once:
  ```sh
  curl -sk -u "root:$P" -H 'Content-Type: application/json' \
    -d '{"ResetType":"ForceRestart"}' \
    https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset
  ```
  The next boot on 2026-12-26 was normal. `homelab restart auto` waits
  through all of this, but the hold's end time does not: once it passes,
  the operator starts every app at once as soon as it runs. Move the end
  time before that, on the devvm:
  ```sh
  homelab restart hold --auto-release --for 2h
  ```
  While the operator is not Ready, `hold` moves the end time of each
  namespace that already carries a hold, ended or not, and holds no other.
  It does not wait for workloads to stop, and says so in one line. With
  `--auto-release` the marker keeps its boot IDs and takes the new end
  time. Without the flag, `hold` removes the marker, and you run `release`
  yourself. `hold` names each namespace in groups 2 to 4 that carries no
  hold, and then exits non-zero. If the timer is already running
  `release`, `hold` fails with "another homelab restart hold or release is
  running": stop the timer as section 5 says, run `hold`, then start the
  timer again. On 2026-12-26 the hold was moved from 07:58 to 09:58 at
  07:46, 12 min before the operator came up.

- **A stuck `fstrim` on a node.** The Proxmox CSI node plugin (v0.23.0)
  runs `fstrim` on the staging path in `NodeUnstageVolume` before it
  unmounts, and holds its single lock for the whole call. After a reboot
  the path from the old boot is no longer a mount, so `fstrim` trims the
  node's root disk instead, and every volume mount on that node waits
  behind it. On 2026-12-23 this held k8s-node2 for 60 min: vault-1, MySQL
  (and through it Forgejo and every pod that clones from Forgejo) and
  Loki. While `homelab restart release` waits for group 1, it looks for
  this on every node before each health check and kills the trim itself.
  Without `release`, find it by hand with
  `for n in 100 101 102 103 104 105; do ssh wizard@10.0.20.$n 'ps -eo pid,etime,args | grep [f]strim'; done`.
  A trim that runs for more than 1 min on a path that `mountpoint` says is
  not a mount is this fault. `sudo kill -9` it: trim only frees unused
  blocks, so nothing is lost. The plugin logs "failed to trim filesystem"
  and the queued mounts proceed within seconds. Once Loki is up, the
  `ProxmoxCsiUnstageStuck` alert fires for this fault, so it also catches
  it after a single node reboots. During a full host restart Loki may sit
  on the blocked node itself, so do not wait for the alert.
- **The registry cache stack did not start.** `docker-compose-registry` on
  the docker-registry VM is a oneshot `docker compose up` that waits for
  every backend to report healthy. In the boot storm that takes longer
  than its limit, so nginx and the UI stay `Created` and the unit is
  `failed`. Since 2026-12-23 a drop-in from `playbooks/registry-cache.yml`
  retries it every 30 s until it starts. If nginx is still not `Up`, look
  at `systemctl status docker-compose-registry` on 10.0.20.10.

Then undo quiet mode and clean up:

```sh
kubectl -n monitoring exec prometheus-alertmanager-0 -- amtool silence expire \
  --alertmanager.url=http://localhost:9093 <silence-id>
ssh pi@192.168.1.10 sudo systemctl start home-uplink-watch.timer
ssh Administrator@nas 'rm -f ~/server-power-cycle/restart-watch.env ~/server-power-cycle/restart-watch.t0 ~/server-power-cycle/powercheck.disable'
presence release host:proxmox-1
```

## 7. Record the timings

The watcher's timeline is `~/server-power-cycle/logs/restart-watch-<date>.log`
on the NAS. Add one row to the table below. The restart time runs from the
shutdown POST to the last done check.

- **Vault leader** is the time from the VMs starting to the moment Vault
  had an active node. Read it from `active_time` in
  `vault status -format=json` before anything restarts Vault.
- Since the waves, the watcher's public target is Authentik, so "all
  targets back" means group 1 is back. The apps of groups 2 to 4 are back
  at "Done checks green".

| Date | Shutdown (POST to Off) | Off to On | POST and kernel | VMs to all targets back | Vault leader | Done checks green | Total |
|---|---|---|---|---|---|---|---|
| 2026-12-23 | 8 min 40 s | 76 min (cleaning) | 7 min 22 s, with one extra POST for the BIOS job | 96 min: VMs started in 2 min, node2 held 60 min by the `fstrim` fault | 43 min after the VMs started | 15:36 UTC | 3 h 10 min |
| 2026-12-26 | 7 min 36 s | 16 s | 1 min 27 s, then the OS hung without Proxmox for 5 h 10 min until a power cycle from the iDRAC GUI; the second POST and kernel took 1 min 34 s | API server 17 min after the master VM started; group 1 healthy 34 min after the VMs started; auto-release brought every app back 47 min later, at 08:46 UTC | 32 min after the VMs started | 08:50 UTC, except langfuse-web (infra#327) and the postponed backups | 6 h 49 min, 5 h 10 min of it the hung boot |

## Rehearse without a restart

`hold` and `release` work the same with the host up, so a rehearsal tests
them and the start order of the apps. It does not test the VM boot, the
group 1 checks on cold nodes, or the stuck `fstrim`, which needs a node
reboot. The apps of groups 2 to 4 are down for about an hour, so run it at
night.

1. Run `homelab restart check`, and save `homelab restart status`.
2. Silence Alertmanager for 2 h, as in "Quiet mode".
3. Run `hold` and `release` from one detached shell, so the release runs
   even when the agent that started it stops. `release` runs even when
   `hold` exits non-zero, and prints `Nothing is held.` if it held nothing:
   ```sh
   setsid nohup sh -c 'homelab restart hold --for 2h; homelab restart release' \
     > ~/restart-rehearsal.log 2>&1 &
   ```
   Set `--for` longer than the release. With `--for 1h`, the hold ended
   during the last batches, and the operator brought those back at once.
4. When the log ends with `Every released workload is Ready.`, compare
   `homelab restart status` with the saved one and expire the silence.

### Guest restart

The closest test without restarting the host: Proxmox stops and starts
every VM with the calls `pve-guests` makes at a host shutdown and boot, so
the order, the timeouts, the VM boot, group 1 on cold nodes, the stuck
`fstrim` and auto-release all run for real. The host's own POST, kernel and
services do not, and that is where the 2026-12-26 restart hung. Every app
is down for about 80 min, so run it at night, with quiet mode as for a
restart:

```sh
homelab restart hold --auto-release
ssh root@192.168.1.127 "systemd-run --unit=guest-restart-test /bin/sh -c \
  'pvesh --nooutput create /nodes/localhost/stopall; pvesh --nooutput create /nodes/localhost/startall'"
```

The devvm stops too. Its timer releases the apps after the boot. On
2026-12-26 the stop took 7 min 46 s and the start 1.5 min; the API server
answered 5 min after the master started, auto-release began 16 min after
the start, group 1 was healthy after 29 min, and every app was back after
76 min.

A batch that waits the full 5 min names its late workloads. Read them:
an app that waits for an app in a later batch needs a change to the
release order, as Forgejo needed.
