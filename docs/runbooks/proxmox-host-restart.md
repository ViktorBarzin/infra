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
  GracefulShutdown POST ┴──────────────────────────────────────────────> ACPI power button
  (devvm goes dark)                  sees PowerState Off
                                     runs powercheck-armv8 once ────────> Redfish "On"
                                     posts each comeback to Slack #alerts
  devvm back: done checks <───────── "every watched target is back"
```

- **Shutdown**: the iDRAC GracefulShutdown is the same Redfish call the
  power watchdog sends on a power cut. The host runs `pve-guests` stop:
  Proxmox stops one startup-order group at a time, in reverse order, and
  the guests in one group in parallel (up to 8). The worst case is
  120 + 180 + 180 + 60 + 60 s = 10 min.
- **Power-on**: the watcher runs the watchdog binary once. Its UPS gate
  passes on stable mains and charge, and it sends Redfish `On`. The DSM
  task runs the same binary every 5 min, so it powers the host on even if
  the watcher dies.
- **Boot**: guests start in `playbooks/reboot-boot-order.yml` order:
  OPNsense, wait 30 s, docker-registry, k8s-master, wait 30 s, the five
  workers, then devvm, Home Assistant and Windows10.
- BIOS `AcPwrRcvry` is `Last` on purpose: after a power cut the watchdog
  powers the host on only when the UPS battery is safe.

## Who does what

| Role | Does |
|---|---|
| Agent on the devvm | Pre-flight, baseline, quiet mode, arms the watcher, sends the shutdown, runs the done checks when the devvm is back |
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
  `GIVE_UP_SECS=14400 setsid nohup ./restart_watch.sh ...`, and make the
  Alertmanager silence as long as the work.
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

## 2. Quiet mode (agent)

1. Silence Alertmanager for 90 min. Alertmanager keeps silences on its
   PVC, so the silence survives the restart. Keep the ID it prints:
   ```sh
   kubectl -n monitoring exec prometheus-alertmanager-0 -- amtool silence add \
     --alertmanager.url=http://localhost:9093 --duration=90m \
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
   does not wait for them.
2. Mark the time and send the shutdown. This is the last command before
   the devvm goes dark:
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

## 5. Done checks (agent, when the devvm is back)

The restart is done when nothing that was green in the baseline is red:

1. `qm list` shows every guest from `baseline-qm.txt` running. Start the
   `onboot: 0` guests noted in step 1.5 with `qm start <vmid>`.
2. All 6 nodes `Ready`.
3. `scripts/cluster_healthcheck.sh --json` has no check that is green in
   `baseline-health.json` and red now.
4. No pod is Pending or CrashLoopBackOff for more than 10 min, except the
   ones in `baseline-pods.txt`.
5. Public URLs answer from outside: every Gatus endpoint on mx2 is green
   (`ssh ubuntu@92.5.132.215`, `docs/runbooks/backup-mx.md`).

### When the recovery stalls

All VM disks share one spinning RAID-1 (`sdc`, VG `pve`). For the first
hour after the boot it runs near 90% busy, so pods come back slowly. Two
faults turn that slow start into a stall. Check for both about 20 min after
the VMs start:

- **A stuck `fstrim` on a node.** The Proxmox CSI node plugin (v0.23.0)
  runs `fstrim` on the staging path in `NodeUnstageVolume` before it
  unmounts, and holds its single lock for the whole call. After a reboot
  the path from the old boot is no longer a mount, so `fstrim` trims the
  node's root disk instead, and every volume mount on that node waits
  behind it. On 2026-12-23 this held k8s-node2 for 60 min: vault-1, MySQL
  (and through it Forgejo and every pod that clones from Forgejo) and
  Loki. Find it with
  `for n in 100 101 102 103 104 105; do ssh wizard@10.0.20.$n 'ps -eo pid,etime,args | grep [f]strim'; done`.
  A trim that runs for more than 5 min on a path that `mountpoint` says is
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

## 6. Record the timings

The watcher's timeline is `~/server-power-cycle/logs/restart-watch-<date>.log`
on the NAS. Add one row to the table below. The restart time runs from the
shutdown POST to the last done check.

| Date | Shutdown (POST to Off) | Off to On | POST and kernel | VMs to all targets back | Done checks green | Total |
|---|---|---|---|---|---|---|
| 2026-12-23 | 8 min 40 s | 76 min (cleaning) | 7 min 22 s, with one extra POST for the BIOS job | 96 min: VMs started in 2 min, Vault leader after 43 min, node2 held 60 min by the `fstrim` fault | 15:36 UTC | 3 h 10 min |
