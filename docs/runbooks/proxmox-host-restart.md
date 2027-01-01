# Planned restart of the Proxmox host (R730)

A planned restart stops every VM, so the whole estate is down for its
duration. This runbook makes the restart clean and short, and measures it.
For an unplanned problem, read "Rebooting the host" in
`docs/runbooks/proxmox-host.md` first: on 2026-10-23 the fault was the router,
not the host.

## How it works

```
devvm (agent)                       rpi-sofia (192.168.1.10)              iDRAC (192.168.1.4)
  pre-flight, baseline              power watchdog, timer every 5 min
  quiet mode on
  GracefulShutdown POST ───────────────────────────────────────────────> ACPI power button
  (devvm stops after the cluster)    sees PowerState Off: "power Off",
                                     the first post of the boot's thread
                                     powers it on (UPS gate) ───────────> Redfish "On"
                                     boot window: Proxmox up, VMs up,
                                     nodes Ready, apps released; heals
                                     what stays down, once each
  devvm boots after OPNsense;       cluster (k8s-master): the Cold-start
  the agent's thread resumes,       controller holds groups 2 and 3 when
  watches `homelab restart status`  the API server answers, then releases
  and runs the done checks          them in dependency order
```

- **Shutdown**: the iDRAC GracefulShutdown is the same Redfish call the
  power watchdog sends on a power cut. The host runs `pve-guests` stop:
  Proxmox stops one startup-order group at a time, in reverse order, and
  the guests in one group in parallel (up to 8). The worst case is
  120 + 60 + 180 + 180 + 120 + 60 s = 12 min. The devvm has its own group
  and stops after the cluster.
- **Power-on**: the power watchdog on rpi-sofia runs every 5 min. When the host is
  Off, its UPS gate passes on stable mains and charge, and it sends
  Redfish `On`, so the host is back on within one run interval of the
  10 min mains dwell.
- **Boot report and heals**: the same run is the **boot watchdog**
  (spec 008, "The power watchdog" below). It opens a boot window at power
  On and posts each milestone in one #alerts thread per boot. Inside the
  window it heals, once each: a host whose `:8006` stays silent 15 min,
  a boot VM still stopped 10 min after Proxmox came up, a hung VM, a node
  NotReady 30 min after its VM started. Each heal files a Forgejo issue.
  A planned restart arms nothing: the watchdog watches every boot.
- **Boot**: guests start in `playbooks/reboot-boot-order.yml` order:
  OPNsense, wait 30 s, the devvm, k8s-master, wait 30 s, the five
  workers, wait 60 s, docker-registry, wait 120 s, then Home Assistant and
  the Windows machine, about 4 min in all. The devvm comes first so the agent is
  back before the cluster. Every VM disk is on the
  same HDD mirror, so the gaps give k8s-master, then the workers, the disk
  before the rest (infra#329). docker-registry can start late because each
  node's image mirror falls back to the upstream registry.
- **Apps come back in waves**: when the API server answers after the boot,
  the Cold-start controller in the cluster sees that every Kubernetes VM
  restarted and holds the apps of restart groups 2 and 3 at 0, so group 1
  gets the disk first. When group 1 is Ready, it releases group 2, then
  group 3, in dependency order at the pace the disk allows. Nothing runs
  before the shutdown, and a power cut gets the same treatment. Design:
  `docs/architecture/cold-start.md` and `docs/architecture/restart-waves.md`.
- BIOS `AcPwrRcvry` is `Last` on purpose: after a power cut the watchdog
  powers the host on only when the UPS battery is safe.

## Who does what

| Role | Does |
|---|---|
| Agent on the devvm | Pre-flight, baseline, quiet mode, sends the shutdown. When the devvm is back, watches `homelab restart status` and runs the done checks |
| Cold-start controller (in the cluster, on k8s-master) | Holds the apps of groups 2 and 3 after the boot and releases them |
| Power watchdog (rpi-sofia, systemd timer, every 5 min) | Power-on, the boot's #alerts thread, one heal per problem inside the boot window, a Forgejo issue for each heal and each "needs a human" |
| Viktor | Watches the thread and, on site, the iDRAC virtual console. Acts on "needs a human" and on a host still On 15 min after the shutdown. Nothing forces the power off |

## Hardware work: the host stays off

For cleaning or other work inside the box, nothing may power the host on
until the work is done. The watchdog runs every 5 min on rpi-sofia, and it
powers an Off host on after the 10 min mains dwell. So:

- Before the shutdown, hold power-on:
  `ssh pi@192.168.1.10 sudo touch /var/lib/powercheck/powercheck.disable`.
  The watchdog then logs its decisions as `[DRY-RUN]` and acts on nothing.
  The boot watchdog pauses too: when the host comes back On, its window
  opens and posts only "would" lines, and it files no issue, until the
  file is gone (pause.file).
- Add the length of the work to quiet mode. For 4 h of work, run
  `homelab restart quiet on --for 10h` in section 2. Quiet mode lasts at
  most 24 h. The apps need nothing: the controller holds them after the
  boot, however long the host was off.
- Unplugging the power cords is safe: `AcPwrRcvry` is `Last`, and the last
  state is Off, so the host stays off when they go back in.
- When the work is done, press the front power button. The boot's thread
  posts each milestone as usual.
- In the done checks, remove `powercheck.disable`. Until then the watchdog
  cannot shut the host down on a power cut, and the boot watchdog heals
  nothing.
- If rpi-sofia is powered off for the work too, there is no watchdog and no
  report: no Slack thread and no power-on. Read the timings from the
  iDRAC lifecycle log instead
  (`SSHPASS="$P" sshpass -e ssh root@192.168.1.4 racadm lclog view -n 80`).
  After the cords go back in, the iDRAC clock runs on UTC until its NTP
  sync, then on EET, so the log mixes the two. Remove `powercheck.disable`
  in the done checks when the Pi is back.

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
6. Check that the power watchdog runs and is not paused. The newest
   `boot:` line is under 5 min old and says `boot: watching`, and
   `powercheck.disable` is absent unless this is hardware work:
   ```sh
   ssh pi@192.168.1.10 'journalctl -u powercheck --since -10min | grep "boot:" | tail -1; ls /var/lib/powercheck/powercheck.disable 2>/dev/null'
   ```
7. Check the restart groups and the controller. They change nothing:
   ```sh
   homelab restart check
   homelab restart status
   ```
   `check` lists each group with its namespaces and workload counts, and
   must exit 0 outside a maintenance window. It names each namespace with
   no `restart-group` label or an unknown value: that namespace would start
   with the host. Add the label in the stack that creates the namespace
   and apply it. It also fails when the operator,
   `deploy/go-kube-downscaler` in `kube-downscaler`, is missing or not
   Ready. `status` must show the controller's phase `idle`. If it cannot
   read the controller's state, or `ColdStartControllerDown`,
   `ColdStartProxmoxUnreadable` or `ColdStartGraphStale` fires, fix that
   first: without the controller, every app starts with the host.

   During a maintenance window `check` also fails with "a maintenance
   window is open": each Twin is a Deployment labelled `island-twin=true`.
   The controller does not look for a window at a Cold start, so it would
   hold the Twins of groups 2 and 3 with the other apps
   (`docs/architecture/cold-start.md`, "Known limits"). Do not restart the
   host during a window until that is settled.

## 2. Quiet mode (agent)

Start quiet mode right before the shutdown (spec 014 runbook.steps, spec
007 `quiet.*`, infra#330). Nothing starts it for you:

```sh
homelab restart quiet on
```

It lasts 6 h by default; `--for` takes 1 min to 24 h. 6 h covers the
shutdown, the boot and the Release, which ends at most 90 min after the
API server starts, with room for a slow boot. Add the length of any
hardware work. The done checks lift it early.

Quiet mode has three pieces, and each ends by itself at the end time on
its own system, because in a hung boot the devvm is down too:

| Piece | Set up | Ends by itself | Lifted early by |
|---|---|---|---|
| Alertmanager | a silence `alertname=~".+"`; it lives on Alertmanager's PVC through the restart | its endsAt | expire |
| HetrixTools | one scheduled maintenance window without notifications per uptime monitor (3: the SMTP check and 2 pings), from the next minute | the window's end, rounded up to the minute | delete the window, then take the monitor out of maintenance |
| rpi-sofia uplink watcher | `homelab-quiet-resume.timer` on the Pi set to start `home-uplink-watch.timer` at the end time, then the watcher stopped | the resume timer fires | stop the resume timer, start the watcher |

- `quiet on` prints each piece. A piece that fails is named, and the
  command exits non-zero. Run it again to retry the failed pieces.
- What was set up is recorded in `~/.local/state/homelab/restart-quiet.json`,
  so `quiet off` lifts exactly those.
- `homelab restart quiet status` shows the record and each piece live, and
  `homelab restart quiet off` lifts it in the done checks.
- Gatus on mx2 is outside quiet mode. It posts "homelab unreachable" and
  its recovery to #alerts. That is expected, and it is a second view from
  outside.

## 3. Shut down (agent)

There is no hold to run: the controller holds the apps after the boot.
Pods of groups 2 and 3 that start before the hold lands are stopped by it.

1. Send the shutdown. The devvm stops after the cluster, so this is about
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

## 5. Follow the release (agent, when the devvm is back)

Nobody starts anything: the Cold-start controller holds and releases the
apps by itself (`docs/architecture/cold-start.md`). Follow it:

```sh
homelab restart status
```

It prints the phase, the Cold start time, the budget, each group's
released and Ready counts, and the next namespaces in the queue.

1. **Hold.** When the API server answers and every Kubernetes VM has
   restarted, the controller records the Cold start and holds groups 2
   and 3 within 60 s, until 90 min after the API server started. Phase
   `holding`.
2. **Infra gate.** It waits until every Deployment and StatefulSet of
   group 1 is Ready, or 30 min after the hold.
3. **Release.** Phase `releasing`. It releases group 2, then group 3,
   each namespace after the namespaces it depends on are Ready, or after
   30 min. The budget caps namespaces in flight: it grows by one at most every
   30 s while namespaces become Ready and the disk is calm, up to 10, and
   halves when etcd or the host disk is busy. A namespace released on the 30 min deadline
   fires `ColdStartDeadlineRelease` once monitoring is back.
4. **Idle.** Every held namespace is released.

If it does not go that way:

- **Phase stays `idle` after the boot**: the controller saw no Cold start.
  Read its log, `kubectl logs -n cold-start-controller deploy/cold-start-controller`.
  It names a Node with no running Proxmox VM, a VM up for 20 min or more,
  or a Proxmox read that failed. With no hold, the apps started with the
  host, as before spec 007.
- **The controller is not running**: the hold ends by itself 90 min after
  the Cold start, and GoKubeDownscaler brings every held app back at once.
- **One app must come back now**: removing a namespace's hold releases
  it, and the operator restores it within 30 s:
  `kubectl annotate namespace <ns> downscaler/force-downtime-`. The
  controller applies the hold once per Cold start, so it does not put it
  back.

## 6. Done checks (agent)

The restart is done when nothing that was green in the baseline is red:

1. `qm list` shows every guest from `baseline-qm.txt` running. Start the
   `onboot: 0` guests noted in step 1.5 with `qm start <vmid>`.
2. All 6 nodes `Ready`.
3. `homelab restart status` shows phase `idle`, and no namespace is still
   held. This prints nothing:
   `kubectl get ns -o json | jq -r '.items[] | select(.metadata.annotations["downscaler/force-downtime"]) | .metadata.name'`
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
a stall. Check for each:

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
  The next boot on 2026-12-26 was normal. A hung boot needs nothing for
  the apps: the controller holds them only once the API server answers,
  and the hold's 90 min count starts then. If quiet mode ends during a
  long hung boot, run `homelab restart quiet on --for <time>` again.

- **A stuck `fstrim` on a node.** Fixed upstream (proxmox-csi #728, PR
  #729): since 2026-12-26 the node plugin skips the trim when the staging
  path is not a mount. Before that, v0.23.0 trimmed the node's root disk
  for a staging path left from the old boot while it held its single lock,
  so every volume mount on that node waited; on 2026-12-23 this held
  k8s-node2 for 60 min. A trim of a real mount still runs under that lock,
  so a slow unstage can still block mounts on a node, and the
  `ProxmoxCsiUnstageStuck` alert fires for it. Find the trim with
  `for n in 100 101 102 103 104 105; do ssh wizard@10.0.20.$n 'ps -eo pid,etime,args | grep [f]strim'; done`.
  `sudo kill -9` is safe: a trim only frees unused blocks. The plugin logs
  "failed to trim filesystem" and the queued mounts proceed within seconds.
  During a full host restart Loki may sit on the blocked node itself, so do
  not wait for the alert.
- **The registry cache stack did not start.** `docker-compose-registry` on
  the docker-registry VM is a oneshot `docker compose up` that waits for
  every backend to report healthy. In the boot storm that takes longer
  than its limit, so nginx and the UI stay `Created` and the unit is
  `failed`. Since 2026-12-23 a drop-in from `playbooks/registry-cache.yml`
  retries it every 30 s until it starts. If nginx is still not `Up`, look
  at `systemctl status docker-compose-registry` on 10.0.20.10.

Then lift quiet mode and clean up. `homelab restart quiet status` prints
`Quiet mode is off` once it is lifted:

```sh
homelab restart quiet off
homelab restart quiet status
ssh pi@192.168.1.10 sudo rm -f /var/lib/powercheck/powercheck.disable
presence release host:proxmox-1
```

## 7. Record the timings

The timeline is the boot's #alerts thread; each post carries its time.
The watchdog's run logs are in Loki, `{job="systemd-journal", host="rpi-sofia", unit="powercheck.service"}`, for 26 weeks.
Add one row to the table below. The restart time runs from the shutdown
POST to the last done check.

- **Vault leader** is the time from the VMs starting to the moment Vault
  had an active node. Read it from `active_time` in
  `vault status -format=json` before anything restarts Vault.
- Rows up to 2026-12-26 come from the retired restart watcher, whose
  "all targets back" meant group 1 was back. From then on, read "nodes
  Ready" and "apps released" from the thread. The apps of groups 2 and 3
  are back at "Done checks green". `kubectl get configmap -n
  cold-start-controller cold-start-state -o yaml` holds the controller's
  times: the Cold start, the hold, group 1 Ready, the start of the
  release, and each namespace's release and Ready time.

| Date | Shutdown (POST to Off) | Off to On | POST and kernel | VMs to all targets back | Vault leader | Done checks green | Total |
|---|---|---|---|---|---|---|---|
| 2026-12-23 | 8 min 40 s | 76 min (cleaning) | 7 min 22 s, with one extra POST for the BIOS job | 96 min: VMs started in 2 min, node2 held 60 min by the `fstrim` fault | 43 min after the VMs started | 15:36 UTC | 3 h 10 min |
| 2026-12-26 | 7 min 36 s | 16 s | 1 min 27 s, then the OS hung without Proxmox for 5 h 10 min until a power cycle from the iDRAC GUI; the second POST and kernel took 1 min 34 s | API server 17 min after the master VM started; group 1 healthy 34 min after the VMs started; auto-release brought every app back 47 min later, at 08:46 UTC | 32 min after the VMs started | 08:50 UTC, except langfuse-web (infra#327) and the postponed backups | 6 h 49 min, 5 h 10 min of it the hung boot |

## Rehearse without a restart

A **Rehearsal** runs the controller's hold and release with every VM up
(spec 014 rehearsal.trigger). It tests the hold, the release order and the
pace. It does not test detection, the VM boot, group 1 on cold nodes or
the stuck `fstrim`.

Start with one namespace:

```sh
homelab restart rehearse --namespace echo
```

`rehearse` creates ConfigMap `rehearsal` in `cold-start-controller`,
follows `cold-start-state` until the Rehearsal ends, and prints the
result. The controller does the work, so the Rehearsal goes on if the
command stops; `homelab restart status` shows where it is.
`--namespace` is repeatable.

A full Rehearsal, with no `--namespace`, holds every app of groups 2 and
3, so run it at night:

1. Run `homelab restart check`, and save `homelab restart status`.
2. Start quiet mode for 2 h: `homelab restart quiet on --for 2h`.
3. Run `homelab restart rehearse`.
4. When it prints the result, compare `homelab restart status` with the
   saved one, read the deadline releases, and lift quiet mode with
   `homelab restart quiet off`.

The controller refuses a Rehearsal while a maintenance window is open (any
Deployment labelled `island-twin=true`), deletes the trigger and records
why (rehearsal.window).

### Guest restart

The closest test without restarting the host: Proxmox stops and starts
every VM with the calls `pve-guests` makes at a host shutdown and boot, so
the order, the timeouts, the VM boot, detection, group 1 on cold nodes and
the controller's hold and release all run for real
(outcome.guest-restart). The host's own POST, kernel and services do not,
and that is where the 2026-12-26 restart hung. Every app is down for over
an hour, so run it at night, planned with Viktor, with quiet mode as for a
restart:

```sh
homelab restart quiet on
ssh root@192.168.1.127 "systemd-run --unit=guest-restart-test /bin/sh -c \
  'pvesh --nooutput create /nodes/localhost/stopall; pvesh --nooutput create /nodes/localhost/startall'"
```

The devvm stops too. Nothing on it needs to run: when the devvm is back,
follow section 5. On 2026-12-26, with spec 007's devvm release, the stop
took 7 min 46 s and the start 1.5 min; the API server answered 5 min after
the master started, group 1 was healthy after 29 min, and every app was
back after 76 min.

## The power watchdog

The power watchdog (`scripts/server_safe_poweroff`, spec 008) runs on
rpi-sofia, which is on the same UPS, from `powercheck.timer` every 5 min.
Each run does the power logic first (UPS shutdown and power-on), then the
boot watchdog, and takes at most one action. Design:
`docs/architecture/backup-dr.md`, "Power watchdog".

| What | Where, on rpi-sofia |
|---|---|
| Program and units | `/usr/local/bin/powercheck-armv7`; `powercheck.service` (oneshot, user `powercheck`) and `powercheck.timer` |
| State | `/var/lib/powercheck/powercheck-state.json`; `boot` holds the window, the report and the Slack outbox. Each run reads and writes the RAM copy in `/run/powercheck/`; the SD card copy changes only when something beyond the lifecycle-log mark's refresh changes. A hand edit of the disk copy wins, because it is newer |
| Issue queue | `/var/lib/powercheck/boot-issues.json`, kept the same way |
| Pause file | `/var/lib/powercheck/powercheck.disable` |
| Credentials | `/etc/powercheck/powercheck.env` (iDRAC, Slack, Forgejo, paths; mode 640), `boot-watchdog.key` (mode 600), `known_hosts` |
| Logs | the journal, `journalctl -u powercheck` (RAM on this Pi), also in Loki as `{job="systemd-journal", host="rpi-sofia", unit="powercheck.service"}`; each run logs one `boot:` line |
| Metrics and alerts | Pushgateway job `powercheck`: `powercheck_boot_wrapper_up`, `_boot_window_open`, `_boot_pending_posts`, `_boot_pending_issues`, `_boot_lc_mark_age_seconds`; alerts `PowercheckBootWatchdogBlind`, `PowercheckBootReportStuck` and `PowercheckBootLogBlind` beside the power ones |
| Host side | `/usr/local/bin/boot-watchdog-pve`, its log `/var/log/boot-watchdog-pve.log` |

- **Deploy**: `playbooks/rpi-sofia-watchdog.yml` from the devvm with a
  Vault token, `--check --diff` first. It runs the tests, builds the
  program for linux/arm v7, writes the credentials from Vault, pins the
  host's ed25519 key and enables the timer. The host side, which accepts
  the key only from the Pi's two addresses, is
  `ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags boot-watchdog`.
  The UPS's SNMP card (ups.viktorbarzin.lan, 192.168.1.5) must answer the
  Pi: a run that cannot read the UPS logs `read UPS SNMP: ... request
  timeout` and `PowercheckUnhealthy` fires.
- **Schedule**: `OnCalendar=*:0/5` in `powercheck.timer`. A run that is
  still going when the timer fires is not started twice. In Prometheus
  `changes(powercheck_last_run_timestamp_seconds[1h])` is 12.
- **Why the Pi**: until 2026-12-30 it ran as DSM Task Scheduler task 1 on
  the NAS. Task Scheduler writes run logs and its status database to the
  NAS disks on every run, so the disks never reached their 30 min
  hibernation timer (`docs/runbooks/synology-storage.md`, "Disk
  hibernation").
- **Pauses**: `powercheck.disable` makes the whole run a dry run. An open
  maintenance window pauses only the boot watchdog. A planned restart
  pauses nothing.

### Drills

Run one at a time, by hand on the Pi, with the boot's thread open in
#alerts. Each heal files a `[drill]` issue with no `broken` label and
closes it. No drill power-cycles the host: the code skips the host heal in
a drill window, and only `-dryRun` reports it. A drill does not open while
a real boot window is open. A drill and the timer's run share the lock in
`/run/powercheck`, so they never act at the same time.

```sh
ssh pi@192.168.1.10
sudo -u powercheck bash
set -a && . /etc/powercheck/powercheck.env && set +a && cd /var/lib/powercheck
```

| Drill | Steps | Pass |
|---|---|---|
| VM start | `qm shutdown 301` on the host, then `powercheck-armv7 -drill -drillAge 11m -logtostderr` | VM 301 runs; the thread says "drill: heal: start VM 301 winsrv" |
| Worker reset | `presence claim host:proxmox-1`, a heads-up in #alerts, then `qm suspend <vmid>` of a worker that runs none of agent-pool, the CNPG primary, `mysql-v26-0`, the active Vault pod, the Traefik or Technitium VIP; then `powercheck-armv7 -drill -drillAge 16m -logtostderr` | the VM is reset and resumed by the next scheduled run (a VM must look hung on two runs in a row), and its node is Ready within 10 min |
| Host, dry | `cp /run/powercheck/powercheck-state.json drill-state.json`, then `PVE_URL=https://192.168.1.127:1/ powercheck-armv7 -drill -drillAge 16m -dryRun -stateFile drill-state.json -pushgateway= -logtostderr`, then `rm drill-state.json /run/powercheck/drill-state.json*` | the log and the thread say "would ForceRestart"; the iDRAC lifecycle log has no new `RAC0701` or `RAC0702` |

`-drillAge` backdates the window, so a drill does not wait out the
spec's waits. The VM drills use the live state: their window stays open,
marked drill, until a later run sees everything healthy. The host drill
copies the live state because the copy keeps the mains dwell; a new state
file would hold the heal for the 10 min dwell. `-dryRun` makes the whole
run act on nothing, and `-pushgateway=` keeps it out of the metrics.
