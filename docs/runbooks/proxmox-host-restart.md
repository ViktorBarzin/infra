# Planned restart of the Proxmox host (R730)

A planned restart stops every VM, so the whole estate is down for its
duration. This runbook makes the restart clean and short, and measures it.
For an unplanned problem, read "Rebooting the host" in
`docs/runbooks/proxmox-host.md` first: on 2026-10-23 the fault was the router,
not the host.

## How it works

```
devvm (agent)                       Synology NAS (192.168.1.13)           iDRAC (192.168.1.4)
  pre-flight, baseline              power watchdog, DSM task every 5 min
  hold groups 2-4
  GracefulShutdown POST ───────────────────────────────────────────────> ACPI power button
  (devvm stops after the cluster)    sees PowerState Off: "power Off",
                                     the first post of the boot's thread
                                     powers it on (UPS gate) ───────────> Redfish "On"
                                     boot window: Proxmox up, VMs up,
                                     nodes Ready, apps released; heals
                                     what stays down, once each
  devvm boots after OPNsense;
  its timer releases the apps,
  the agent's thread resumes for the done checks
```

- **Shutdown**: the iDRAC GracefulShutdown is the same Redfish call the
  power watchdog sends on a power cut. The host runs `pve-guests` stop:
  Proxmox stops one startup-order group at a time, in reverse order, and
  the guests in one group in parallel (up to 8). The worst case is
  120 + 60 + 180 + 180 + 120 + 60 s = 12 min. The devvm has its own group
  and stops after the cluster.
- **Power-on**: the NAS power watchdog runs every 5 min. When the host is
  Off, its UPS gate passes on stable mains and charge, and it sends
  Redfish `On`, so the host is back on within one run interval of the
  10 min mains dwell.
- **Boot report and heals**: the same run is the **boot watchdog**
  (spec 008, "The NAS watchdog" below). It opens a boot window at power
  On and posts each milestone in one #alerts thread per boot. Inside the
  window it heals, once each: a host whose `:8006` stays silent 15 min,
  a boot VM still stopped 10 min after Proxmox came up, a hung VM, a node
  NotReady 30 min after its VM started. Each heal files a Forgejo issue.
  A planned restart arms nothing: the watchdog watches every boot.
- **Boot**: guests start in `playbooks/reboot-boot-order.yml` order:
  OPNsense, wait 30 s, the devvm, k8s-master, wait 180 s, the five
  workers, wait 60 s, docker-registry, wait 120 s, then Home Assistant and
  Windows10, about 7 min in all. The devvm comes first so its auto-release
  timer and the agent are back before the cluster. Every VM disk is on the
  same HDD mirror, so the gaps give k8s-master, then the workers, the disk
  before the rest (infra#329). docker-registry can start late because each
  node's image mirror falls back to the upstream registry.
- **Apps come back in waves**: `homelab restart hold` holds the apps of
  restart groups 2 and 3 at 0 before the shutdown, so they do not start
  with the host and group 1 gets the disk first. After the boot,
  `homelab restart release` waits for group 1, then brings back groups 2,
  3 and 4 in batches. Design: `docs/architecture/restart-waves.md`.
- BIOS `AcPwrRcvry` is `Last` on purpose: after a power cut the watchdog
  powers the host on only when the UPS battery is safe.

## Who does what

| Role | Does |
|---|---|
| Agent on the devvm | Pre-flight, baseline, quiet mode, holds the apps with auto-release, sends the shutdown. When the devvm is back, runs the done checks |
| devvm timer `homelab-restart-auto` | Releases the apps once every node has booted again |
| NAS power watchdog (DSM task, every 5 min) | Power-on, the boot's #alerts thread, one heal per problem inside the boot window, a Forgejo issue for each heal and each "needs a human" |
| Viktor | Watches the thread and, on site, the iDRAC virtual console. Acts on "needs a human" and on a host still On 15 min after the shutdown. Nothing forces the power off |

## Hardware work: the host stays off

For cleaning or other work inside the box, nothing may power the host on
until the work is done. The DSM task runs the watchdog every 5 min, and it
powers an Off host on after the 10 min mains dwell. So:

- Before the shutdown, hold power-on:
  `ssh Administrator@nas 'touch ~/server-power-cycle/powercheck.disable'`.
  The watchdog then logs its decisions as `[DRY-RUN]` and acts on nothing.
  The boot watchdog pauses too: when the host comes back On, its window
  opens and posts only "would" lines, and it files no issue, until the
  file is gone (pause.file).
- Add the length of the work to the hold. Quiet mode ends with it. For
  4 h of work, run `homelab restart hold --auto-release --for 10h`.
  A hold lasts at most 24 h. A hold that ends while the host is off holds
  nothing at the boot, so every app starts with the host.
- Unplugging the power cords is safe: `AcPwrRcvry` is `Last`, and the last
  state is Off, so the host stays off when they go back in.
- When the work is done, press the front power button. The boot's thread
  posts each milestone as usual.
- In the done checks, remove `powercheck.disable`. Until then the watchdog
  cannot shut the host down on a power cut, and the boot watchdog heals
  nothing.
- If the NAS is powered off for the work too, there is no watchdog and no
  report: no Slack thread and no power-on. Read the timings from the
  iDRAC lifecycle log instead
  (`SSHPASS="$P" sshpass -e ssh root@192.168.1.4 racadm lclog view -n 80`).
  After the cords go back in, the iDRAC clock runs on UTC until its NTP
  sync, then on EET, so the log mixes the two. Remove `powercheck.disable`
  in the done checks when the NAS is back.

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
6. Check that the NAS watchdog runs and is not paused. The newest log
   line is under 5 min old and says `boot: watching`, and
   `powercheck.disable` is absent unless this is hardware work:
   ```sh
   ssh Administrator@nas 'cd ~/server-power-cycle; grep "boot:" logs/powercheck-armv8.INFO | tail -1; ls powercheck.disable 2>/dev/null'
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
   expected. Go on with the restart, and skip `hold` in step 3.1 and
   `release` in section 5.

## 2. Quiet mode (agent)

Quiet mode is automatic: `homelab restart hold --auto-release` in step 3.1
starts it before it holds anything, and the release lifts it (spec 007,
`quiet.*`; infra#330). It has three pieces, and each ends by itself at the
hold's end time on its own system, because in a hung boot the devvm is
down too:

| Piece | Set up | Ends by itself | Lifted early by |
|---|---|---|---|
| Alertmanager | a silence `alertname=~".+"`, made before the hold stops Alertmanager (group 2); it lives on the PVC through the restart | its endsAt | expire |
| HetrixTools | one scheduled maintenance window without notifications per uptime monitor (10), from the next minute | the window's end, rounded up to the minute | delete the window, then take the monitor out of maintenance |
| rpi-sofia uplink watcher | `homelab-quiet-resume.timer` on the Pi set to start `home-uplink-watch.timer` at the end time, then the watcher stopped | the resume timer fires | stop the resume timer, start the watcher |

- `hold` prints each piece. A piece that fails is named as `WARNING, not
  quiet: ...`, and the hold goes on. To try the failed pieces again before
  the shutdown, run `homelab restart quiet on --for <time left in the hold>`.
- What was set up is recorded in `~/.local/state/homelab/restart-quiet.json`,
  so the release lifts exactly those. A full release, by hand or by
  `homelab restart auto`, lifts quiet mode once no namespace is held. A
  release that leaves a namespace held keeps it and says so.
- `homelab restart quiet status` shows the record and each piece live, and
  `homelab restart quiet off` lifts it by hand.
- For hardware work, the hold's `--for` sets quiet mode's end too.
- Gatus on mx2 is outside quiet mode. It posts "homelab unreachable" and
  its recovery to #alerts. That is expected, and it is a second view from
  outside.

## 3. Hold and shut down (agent)

1. Hold the apps of restart groups 2 and 3 at 0. Run it right before the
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
   Before it annotates anything, it starts quiet mode until the hold's
   end time (section 2).
   It sets `downscaler/force-downtime: "until <now + 6 h>"` on each
   namespace in groups 2 and 3. Within 30 s the operator scales each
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
2. Send the shutdown. The devvm stops after the cluster, so this is about
   the last command it runs. Note the time for section 7:
   ```sh
   date -u
   P=$(vault kv get -field=monitoring_idrac_password secret/viktor)
   curl -sk -u "root:$P" -H 'Content-Type: application/json' \
     -d '{"ResetType":"GracefulShutdown"}' \
     https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset
   ```

## 4. Watch (Viktor)

The boot's thread in Slack #alerts starts with "power Off" and then has,
each with its time: "power On", "Proxmox up", "VMs up", "nodes Ready",
"apps released", the boot window closing, and 30 min after "apps
released" the app check. A heal, a heal it would make while paused, and
"needs a human" are replies in the same thread. The iDRAC virtual console
(`https://192.168.1.4`) shows POST and the boot.

- No "power Off" 15 min after the shutdown POST: the host is stuck in the
  shutdown. Look at the console. A forced stop (`ResetType` `ForceOff`)
  can cut a VM mid-write, so it is your decision. Nothing posts this case.
- "needs a human": the watchdog has stopped acting in this window. Its
  issue holds the timeline, the journal excerpt and the iDRAC log. See
  "The host boots, but Proxmox never starts" below.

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
`--auto-release`, when the boot's thread posts "nodes Ready", so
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
3. Then it releases group 2, then 3, in batches of at most 40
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
hour after the boot it runs near 90% busy, so pods come back slowly.
`docs/agents/nodes.md`, "Boot path", lists what each node does to start
its kubelet sooner on that disk. Before those changes, at the 2026-12-26
boot, each worker's containerd took 4 to 6 min. k8s-master, node1, node2
and node3 take their IPv4 address from OPNsense's DHCP: on 2026-12-26 Kea
started 9 min 43 s after OPNsense booted, so master had no address and
etcd could not start until +600 s. OPNsense booted from the same `sdc`
mirror as every other guest, and its boot reaches Kea last. Since
2026-12-27 its disk is on the SAS mirror (`sas-lvm`, `stacks/opnsense`),
which is idle while the host boots. Three faults turn that slow start into
a stall. `homelab restart release` finds
and kills the stuck `fstrim` itself while it waits for group 1. Check for
the others:

- **The host boots, but Proxmox never starts.** On 2026-12-26 the OS came
  up 1.5 min after the power-on and answered ping, but the web UI on
  `:8006` never answered and no VM started for 5 h, until a power cycle
  from the iDRAC GUI. Since spec 008 the boot watchdog does that power
  cycle itself: when `:8006` has not answered 15 min after the window
  opened and the UPS gate passes, it sends one Redfish `ForceRestart`,
  posts it and files an issue. When `:8006` is still silent 15 min after
  that, it posts "needs a human" and acts on nothing more in that window.
  Then look at the iDRAC virtual console first, and read the issue's
  journal excerpt, the previous boot's errors. Power-cycle again by hand
  only after that:
  ```sh
  curl -sk -u "root:$P" -H 'Content-Type: application/json' \
    -d '{"ResetType":"ForceRestart"}' \
    https://192.168.1.4/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset
  ```
  A "needs a human" that says "a network cut or a frozen host" means
  `:8006`, ssh and the VMs went silent with no reset in the iDRAC log and
  no TCP refusal from the host. Check the iDRAC lifecycle log for
  `NIC100 ... network link is down` on the host's ports, and the switch.
  If the links are up and the iDRAC virtual console shows a frozen host,
  power-cycle it by hand as below.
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
  yourself. `hold` names each namespace in groups 2 and 3 that carries no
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
  Since 2026-12-26 the node plugin runs the upstream `edge` build, which
  skips the trim when the staging path is not a mount (infra#332), so this
  should no longer happen. The kill in `release` and the alert stay until
  the v0.23.1 release replaces `edge`.
- **The registry cache stack did not start.** `docker-compose-registry` on
  the docker-registry VM is a oneshot `docker compose up` that waits for
  every backend to report healthy. In the boot storm that takes longer
  than its limit, so nginx and the UI stay `Created` and the unit is
  `failed`. Since 2026-12-23 a drop-in from `playbooks/registry-cache.yml`
  retries it every 30 s until it starts. If nginx is still not `Up`, look
  at `systemctl status docker-compose-registry` on 10.0.20.10.

Then check that quiet mode is off and clean up. The release lifts it;
`homelab restart quiet status` prints `Quiet mode is off` once it has, and
`homelab restart quiet off` lifts what is left:

```sh
homelab restart quiet status
ssh Administrator@nas 'rm -f ~/server-power-cycle/powercheck.disable'
presence release host:proxmox-1
```

## 7. Record the timings

The timeline is the boot's #alerts thread; each post carries its time.
The NAS keeps the runs' logs in `~/server-power-cycle/logs/` for 7 days.
Add one row to the table below. The restart time runs from the shutdown
POST to the last done check.

- **Vault leader** is the time from the VMs starting to the moment Vault
  had an active node. Read it from `active_time` in
  `vault status -format=json` before anything restarts Vault.
- Rows up to 2026-12-26 come from the retired restart watcher, whose
  "all targets back" meant group 1 was back. From then on, read "nodes
  Ready" and "apps released" from the thread. The apps of groups 2 and 3
  are back at "Done checks green".

| Date | Shutdown (POST to Off) | Off to On | POST and kernel | VMs to all targets back | Vault leader | Done checks green | Total |
|---|---|---|---|---|---|---|---|
| 2026-12-23 | 8 min 40 s | 76 min (cleaning) | 7 min 22 s, with one extra POST for the BIOS job | 96 min: VMs started in 2 min, node2 held 60 min by the `fstrim` fault | 43 min after the VMs started | 15:36 UTC | 3 h 10 min |
| 2026-12-26 | 7 min 36 s | 16 s | 1 min 27 s, then the OS hung without Proxmox for 5 h 10 min until a power cycle from the iDRAC GUI; the second POST and kernel took 1 min 34 s | API server 17 min after the master VM started; group 1 healthy 34 min after the VMs started; auto-release brought every app back 47 min later, at 08:46 UTC | 32 min after the VMs started | 08:50 UTC, except langfuse-web (infra#327) and the postponed backups | 6 h 49 min, 5 h 10 min of it the hung boot |

## Rehearse without a restart

`hold` and `release` work the same with the host up, so a rehearsal tests
them and the start order of the apps. It does not test the VM boot, the
group 1 checks on cold nodes, or the stuck `fstrim`, which needs a node
reboot. The apps of groups 2 and 3 are down for about an hour, so run it at
night.

1. Run `homelab restart check`, and save `homelab restart status`.
2. Start quiet mode for 2 h: `homelab restart quiet on --for 2h`. The
   rehearsal's hold has no `--auto-release`, so it starts none.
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
   `homelab restart status` with the saved one. The release has lifted
   quiet mode; `homelab restart quiet status` confirms it.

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

## The NAS watchdog

The power watchdog (`scripts/server_safe_poweroff`, spec 008) runs on the
Synology NAS from the DSM task "Check server power state", every 5 min.
Each run does the power logic first (UPS shutdown and power-on), then the
boot watchdog, and takes at most one action. Design:
`docs/architecture/backup-dr.md`, "Power watchdog".

| What | Where, in `~/server-power-cycle/` on the NAS unless named |
|---|---|
| Binary and the task's script | `powercheck-armv8`, `synology_main.sh` |
| State | `powercheck-state.json`; `boot` holds the window, the report and the Slack outbox |
| Issue queue | `boot-issues.json` |
| Credentials, mode 600 | `powercheck.env` (iDRAC), `boot-watchdog.env` (Slack, Forgejo), `boot-watchdog.key`, `known_hosts` |
| Logs | `logs/powercheck-armv8.INFO`, kept 7 days; each run logs one `boot:` line |
| Metrics and alerts | Pushgateway job `powercheck`: `powercheck_boot_wrapper_up`, `_boot_window_open`, `_boot_pending_posts`, `_boot_pending_issues`, `_boot_lc_mark_age_seconds`; alerts `PowercheckBootWatchdogBlind`, `PowercheckBootReportStuck` and `PowercheckBootLogBlind` beside the power ones |
| Host side | `/usr/local/bin/boot-watchdog-pve`, its log `/var/log/boot-watchdog-pve.log` |

- **Deploy**: `scripts/server_safe_poweroff/deploy_to_nas.sh` on the devvm
  with a Vault token. It runs the tests, builds, writes the credentials
  from Vault, pins the host's ed25519 key and checks the key with
  `boot-id`. The host side is
  `ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags boot-watchdog`.
- **Schedule**: DSM keeps it, not the repo. It is every 5 min since
  2026-12-26; before that it was every 10. On the NAS,
  `grep "repeat min" /usr/syno/etc/synoschedule.d/root/1.task` prints
  `repeat min=5`, and in Prometheus
  `changes(powercheck_last_run_timestamp_seconds[1h])` is 12. Change it in
  DSM, Control Panel, Task Scheduler, or with the DSM API
  `SYNO.Core.TaskScheduler` method `set`, signed in as Administrator with
  the one-time code from the Vaultwarden item `nas.viktorbarzin.me`.
- **Pauses**: `powercheck.disable` makes the whole run a dry run. An open
  maintenance window pauses only the boot watchdog. A planned restart
  pauses nothing.

### Drills

Run one at a time, by hand on the NAS, with the boot's thread open in
#alerts. Each heal files a `[drill]` issue with no `broken` label and
closes it. No drill power-cycles the host: the code skips the host heal in
a drill window, and only `-dryRun` reports it. A drill does not open while
a real boot window is open.

```sh
ssh Administrator@nas
cd ~/server-power-cycle && set -a && . ./powercheck.env && . ./boot-watchdog.env && set +a
```

| Drill | Steps | Pass |
|---|---|---|
| VM start | `qm shutdown 301` on the host, then `./powercheck-armv8 -drill -drillAge 11m -logtostderr` | VM 301 runs; the thread says "drill: heal: start VM 301 windows-server-eval" |
| Worker reset | `presence claim host:proxmox-1`, a heads-up in #alerts, then `qm suspend <vmid>` of a worker that runs none of agent-pool, the CNPG primary, `mysql-v26-0`, the active Vault pod, the Traefik or Technitium VIP; then `./powercheck-armv8 -drill -drillAge 16m -logtostderr` | the VM is reset and resumed by the next scheduled run (a VM must look hung on two runs in a row), and its node is Ready within 10 min |
| Host, dry | `cp powercheck-state.json drill-state.json`, then `PVE_URL=https://192.168.1.127:1/ ./powercheck-armv8 -drill -drillAge 16m -dryRun -stateFile drill-state.json -pushgateway= -logtostderr`, then `rm drill-state.json` | the log and the thread say "would ForceRestart"; the iDRAC lifecycle log has no new `RAC0701` or `RAC0702` |

`-drillAge` backdates the window, so a drill does not wait out the
spec's waits. The VM drills use the live state: their window stays open,
marked drill, until a later run sees everything healthy. The host drill
copies the live state because the copy keeps the mains dwell; a new state
file would hold the heal for the 10 min dwell. `-dryRun` makes the whole
run act on nothing, and `-pushgateway=` keeps it out of the metrics.
