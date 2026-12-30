# Implementation Plan: Host boot

**Branch**: `wizard/host-boot-spec` | **Date**: 2026-12-26 | **Spec**: [spec.md](./spec.md)

## Summary

Two tracks that share no code. Track A changes the Proxmox host through `playbooks/pve-host.yml` and the scripts the repo deploys there: `thin_check --skip-mappings` in the initramfs, a 600 s udev timeout, PVC snapshots without autoactivation, `nofail` mounts, a persistent journal, and snoopy moved to a RAM file that promtail ships with today's labels. Track B adds the boot watchdog to the power watchdog in `scripts/server_safe_poweroff/`, which runs on rpi-sofia since 2026-12-30 (on the NAS before): a boot window in its state file, one heal per run through a forced-command ssh wrapper on the host, a Slack thread per boot, and Forgejo issues that queue while the cluster is down.

## Technical Context

**Language/Version**: Track A: Ansible (ansible-core 2.21 in `/opt/ansible`), bash. Track B: Go, module `viktorbarzin/server-lifecycle` (`go 1.22.0`, toolchain 1.23.6), built `CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7` for rpi-sofia (Raspberry Pi 3, armv7l, Raspbian 12) as `powercheck-armv7`; bash for the host wrapper.

**Primary Dependencies**: Host: lvm2 2.03.31, initramfs-tools, GRUB (proxmox-boot-tool is not set up), snoopy 2.5.2, promtail, logrotate. Watchdog: iDRAC Redfish (`idrac_utils.go`), UPS SNMP (`ups_utils.go`), the Pi's `/usr/bin/ssh`, Slack Web API `chat.postMessage`, Forgejo REST API v1, and on the host `qm`, `kubectl` with `/root/.kube/config`, `journalctl`.

**Storage**: files on rpi-sofia in `/var/lib/powercheck/`: `powercheck-state.json` gains a `boot` object; `boot-issues.json` is the issue queue and the failure-to-issue map. Both keep a working copy in RAM (`/run/powercheck/`, `quiet_store.go`) and reach the SD card only when they change, apart from the lifecycle-log mark's refresh; a heal still reaches disk before it is sent. Credentials in `/etc/powercheck/`: `powercheck.env` (mode 640, group `powercheck`), `boot-watchdog.key` (mode 600, user `powercheck`) and `known_hosts`. Vault: `secret/boot-watchdog` (`ssh_private_key`, `ssh_public_key`, `forgejo_token`) and the existing `secret/viktor` keys `slack_bot_token` and `monitoring_idrac_password`.

**Testing**: Track B: `cd scripts/server_safe_poweroff && go test ./...`. The boot decision is a pure function of observations, state and time, in the style of `decision_test.go`. iDRAC, the host wrapper, Slack, Forgejo and the clock are fakes behind small interfaces. Each acceptance scenario's test names its ID. The wrapper gets `playbooks/files/pve/boot-watchdog-pve.test.sh` with fake `qm`, `kubectl` and `journalctl` on `PATH`, like `csi-leak-reconcile.test.sh`. Track A: `scripts/lvm-pvc-snapshot.test.sh` with fake LVM commands, like `nightly-chain.test.sh`. Live proof: the outcomes in spec.md.

**Constraints**:

- Never restart NFS on the host (repo hard rule). The fstab task writes the file and reloads systemd. It does not remount `/srv/nfs` or restart nfs-server.
- A run must finish well inside 5 min: ssh calls time out at 20 s, HTTP calls at 10 s, and `tryGetLock` (`powercheck.pid` in the RAM directory, so a hand-started drill and the timer's run share it) makes a second run exit (watchdog.one-action).
- Outside calls are budgeted: a boot posts about 15 Slack messages and files at most one issue per heal plus 11 app issues. Each run stops at the first 401, 403 or 429 from Slack or Forgejo (constitution V).
- The persistent journal writes to sdc again. Snoopy was 13,500 of the host's 19,200 journal lines an hour on 2026-12-26 (70%), so moving it out keeps the rest small. In September the whole journal wrote 4.5 GB a day.

## Design decisions

| Topic | Decision | Requirement |
|---|---|---|
| thin_check options | `global { thin_check_options = [ "-q", "--clear-needs-check-flag", "--skip-mappings" ] }` in a `blockinfile` of `/etc/lvm/lvmlocal.conf` with its own marker, beside the retention block. The initramfs-tools `lvm2` hook runs `cp -a /etc/lvm/ ${DESTDIR}/etc/lvm/`, and LVM merges `lvmlocal.conf` over `lvm.conf` (`lvmconfig backup/retain_days` prints the playbook's 7); both read on the host 2026-12-26. So `lvm.conf` stays as the package ships it, as the playbook's comment says, with the same effect in the initramfs. Handler: `update-initramfs -u -k all` | boot.skip-mappings |
| Kernel command line | `lineinfile` sets `GRUB_CMDLINE_LINUX="udev.event_timeout=600"` (today `""`) and keeps `GRUB_CMDLINE_LINUX_DEFAULT="quiet"`; handler `update-grub`. Built 2026-12-26: `_DEFAULT` reached the 6 normal entries and missed the 6 recovery entries, so the option moved to `GRUB_CMDLINE_LINUX`, which reaches all 13 kernel entries | boot.udev-timeout |
| New snapshots | `lvcreate -s -kn` as before, then `lvchange --setautoactivation n` on the new snapshot. Built 2026-12-26: LVM 2.03.31 refuses `--setautoactivation` in `lvcreate -s` ("Option --setautoactivation is unsupported with snapshots"), so the one-flag form would have failed every snapshot; the test's `lvcreate` stub refuses it the same way. A failed `lvchange` keeps the snapshot and counts as a failure | snapshot.no-autoactivate |
| Existing snapshots | A playbook task lists `lvs --noheadings -o vg_name,lv_name,autoactivation` rows whose name has `_snap_` and whose autoactivation is `enabled`, runs `lvchange --setautoactivation n` on each and reports the count as its change. In check mode it only reports | snapshot.existing-off |
| Restore | `cmd_restore` runs `lvchange -ay "${VG}/${snapshot_lv}"` before the two `lvrename` calls. The restored LV keeps autoactivation off, as the LVs Proxmox creates already do. Built 2026-12-26: before the swap it polls `lvs -o lv_device_open` for up to 180 s until the node's VM lets go of the LV, and a failed `lvchange -an` now stops the restore instead of "proceeding with caution". The host's kubeconfig (`pve-snapshot-admin`) cannot list VolumeAttachments, so the host's own open count is the signal | snapshot.restore-activates |
| fstab | `ansible.posix.mount` with `state: present`, which edits fstab and mounts nothing. Options: `/srv/nfs` and `/srv/nfs-ssd` `defaults,noatime,commit=30,nofail,x-systemd.device-timeout=10min`; `/mnt/backup` `defaults,noatime,nofail,x-systemd.device-timeout=10min`; sources and types as today. Handler `systemctl daemon-reload`. nfs-server keeps its `RequiresMountsFor=/srv/nfs /srv/nfs-ssd` | mount.nofail |
| Backup guard | `RequiresMountsFor=/mnt/backup` in `[Unit]` of `scripts/nightly-chain.service` and of the units that write there: `daily-backup`, `devvm-home-backup`, `offsite-sync-backup`, `nfs-mirror`, `t3-state-pull` and `router-config-backup` (weekly, outside the chain, same hazard). `nfs-mirror` adds `/srv/nfs` and `offsite-sync-backup` adds `/srv/nfs /srv/nfs-ssd`: both copy those trees with `--delete` and check only their destination. `nfs-change-tracker.service` (inotify on both trees, log on `/mnt/backup`) requires all three; nothing deployed its repo copy, so pve-host.yml now installs it, without a restart. `vzdump-vms`, `vm300-rest-server` and `vm300-restic-prune` already have it. `scripts/ci/pve-scripts-sync.sh` deploys the others on push | mount.backup-guard |
| Journal | New `playbooks/files/pve/90-journald-persistent.conf`: `Storage=persistent`, `SystemMaxUse=256M`. The task removes `90-journald-volatile.conf` from the host and the repo, and the task "Reclaim the on-disk journal" goes. Handler: restart journald, then `journalctl --flush`. promtail's journal `path` stays unset, so it follows the move | journal.persistent |
| Snoopy file | `scripts/pve-snoopy.ini`: `output = file:/run/snoopy/snoopy.log` and `message_format` with a `%{datetime}` prefix. pve-host.yml installs it as `/etc/snoopy.ini` (new), a tmpfiles.d line `d /run/snoopy 0700 root root -`, and a `snoopy-rotate.timer` every 5 min that runs logrotate with `size 64M`, `rotate 1`, `missingok`. RAM use stays under 128 MB. Root-only file: every snoopy line in Loki for an hour on 2026-12-26 was `uid=0`, so no line is lost | journal.snoopy-file |
| Snoopy shipping | New promtail job `snoopy` in `scripts/pve-promtail.yaml`: file `/run/snoopy/snoopy.log`, labels `host: pve`, `job: pve-journal`, `identifier: snoopy`, `level: info` (as the journal gave it). Stages: a regex and `timestamp` stage read the datetime prefix (`%FT%T%z`, second precision), an `output` stage drops it, so the Loki line is the same as today; `labeldrop` removes promtail's `filename`. The journal job's redaction list gets the anchor `&redact`, and the snoopy job runs it in a `match` stage, so the patterns exist once. Snoopy lines lose the `unit` label; no documented query uses it. `PveJournalSilent` in `loki.tf` watches `{job="pve-journal", identifier!="snoopy"}`, or snoopy's file would keep it quiet while the journal shipped nothing. The playbook restarts promtail after journald: promtail does not see a journal directory created after it started | journal.snoopy-shipped |
| Watchdog layout | `main.go` keeps the power logic, takes the `tryGetLock` lock, and calls the boot logic after it, telling it whether the power logic acted; a panic in the boot logic is recovered, so the power logic still saves its state and pushes its metrics. New files: `boot_decide.go` (pure: observations, state and time in, the due heals out), `boot_run.go` (one run: observe, decide, take at most one heal, report), `boot_observe.go` (`:8006`, the host wrapper, DNS, HTTP, the wrapper's output), `boot_report.go` (Slack thread and outbox), `boot_issues.go` (queue, Forgejo, the failure map), `redact.go`; the iDRAC `ForceRestart` and lifecycle log read are in `idrac_utils.go`. Tests: `boot_test.go` drives whole runs against the fake estate in `boot_world_test.go`. `restart_watch.sh` is deleted | watchdog.mode, watchdog.one-action |
| Window state | `boot` in `powercheck-state.json`: stored boot ID, last iDRAC state, and the open window (opened at, reason, drill and dry-run flags, Proxmox up at, thread `ts`, ForceRestart at, needs-human flag, used heals per VM and per node, start or reset time per VM), "apps released" at, app check done, and the Slack outbox. The window's 15 min host wait counts from its opening, so a heal lands 15 to 20 min after power On | watchdog.window, watchdog.window-own-restart, outcome.hung-boot-healed-20min |
| Host checks | `:8006`: any HTTP answer to `https://192.168.1.127:8006/` within 10 s, TLS not verified (self-signed). Boot ID: the wrapper's `boot-id`. OPNsense: any DNS answer from 10.0.20.1:53, NXDOMAIN included. Home Assistant: any HTTP answer from `http://192.168.1.8:8123/`. Agent: `qm guest cmd <vmid> ping`, never for VMs 100 and 103 | watchdog.window, watchdog.vm-hung, watchdog.service-vm-ignores-agent |
| Heals | ForceRestart: Redfish `ComputerSystem.Reset` with `ResetType: ForceRestart` beside the existing `On` and `GracefulShutdown`, gated by `decideWhenOff`'s conditions. Reset: `qm reset`, then `qm resume` when `qm status --verbose` shows `qmpstatus: paused` or `prelaunch`: Proxmox's `vm_reset` is only QEMU `system_reset` (read in `QemuServer.pm` on the host), and QEMU does not resume a paused guest on reset | watchdog.host-heal, watchdog.vm-reset |
| Boot VMs | From the wrapper's `vms` verb, which reads `onboot` and `agent` from `/etc/pve/qemu-server/*.conf`. On 2026-12-26: 100 opnsense (agent off), 102 devvm, 103 home-assistant (agent off), 200 k8s-master, 201 to 205 k8s-node1 to node5, 220 docker-registry, 300 Windows10. A node's VM is the boot VM with the same name | watchdog.vm-start, watchdog.node-reset |
| Wrapper | `/usr/local/bin/boot-watchdog-pve`, source `playbooks/files/pve/boot-watchdog-pve`, after `stacks/claude-breakglass/files/breakglass-pve`. It reads `SSH_ORIGINAL_COMMAND` and allows: `boot-id` (the boot ID and the uptime in seconds), `vms`, `status`, `start`, `reset`, `resume` and `agent-ping` with a boot VM's ID, `nodes`, `namespaces`, `workloads`, `pods <ns>`, `journal current|previous` (priority err and up, failed units, the emergency-mode cause, without snoopy's lines; each repeated message folded into its last line with a count, since the dead NUT driver logs one every 17 s; at most 64 KB). `vms` also prints each boot VM's status, QMP status and uptime from one `pvesh get /nodes/<node>/qemu --full 1`, and reads `onboot`, `agent` and the startup order from each config's main section only (snapshot sections repeat the keys). Names must match the DNS-1123 pattern. Each call goes to `/var/log/boot-watchdog-pve.log`; anything else exits 2 and is logged quoted with `%q`. No pod logs: the issues are public | access.wrapper |
| Key | `lineinfile` of root's `authorized_keys` with the line `command="/usr/local/bin/boot-watchdog-pve",restrict,from="192.168.1.10,192.168.1.16" <Vault secret/boot-watchdog ssh_public_key>` (rpi-sofia wired and Wi-Fi; `192.168.1.13`, the NAS, until 2026-12-30), found by the key's comment `boot-watchdog@nas`, which the key keeps from where it was made. Not `authorized_key`: that module rewrites the file and collapses lines that repeat a key, and on 2026-12-26 the file held 9 such lines, two of them with `from="192.168.1.2"`, which Viktor keeps. The file is again a symlink to `/etc/pve/priv/authorized_keys` (since 2026-12-23 15:58), so the line lives in pmxcfs. Both live in `playbooks/tasks/pve/boot-watchdog.yml`, imported from pve-host.yml with tag `boot-watchdog`, with a logrotate file for the wrapper's log. The host's kubeconfig is the `pve-snapshot-admin` service account, which could not list nodes or namespaces; the read-only ClusterRole `pve-boot-watchdog` in `stacks/proxmox-csi` adds those | access.key, access.declared |
| Slack | `chat.postMessage` to `alerts` with the bot token, as `restart_watch.sh` did. The first post's `ts` is the thread; later posts send it as `thread_ts`. Alertmanager's incoming webhook cannot do this: Slack's docs say a webhook post returns no `ts`, so a reply needs a token to find the parent | report.slack-thread, report.kept-until-posted |
| Forgejo | PAT `boot-watchdog` with scope `write:issue` only, minted with the in-pod `forgejo admin user generate-access-token` (`docs/architecture/multi-tenancy.md`) and stored in `secret/boot-watchdog`. Each failure has a key (`host-restart`, `vm-start:300`, `vm-reset:201`, `node-reset:k8s-node1`, `needs-human`, `app:<ns>/<kind>/<name>`) shown in the title as `[boot-watchdog: <key>]`. The map in `boot-issues.json` gives the issue number; an open issue gets a comment, a closed one a new issue | issue.on-heal, issue.repeat, issue.token |
| Redaction | `redact.go` holds the promtail patterns. A test reads `scripts/pve-promtail.yaml` and fails when its `replace` expressions differ from the Go list, so the two cannot drift | issue.redact |
| Pauses | `powercheck.disable` (existing `disableFile`) and a GET of the marker URL with a 10 s timeout: 200 pauses, 404 runs, anything else runs and is reported | pause.* |
| Drills | Flags `-drill` (open a window now, marked drill), `-drillAge <duration>` (backdate the opening and Proxmox-up times), `-dryRun` (the whole run reports "would", acts on nothing), and `-pveURL` or env `PVE_URL`. The host drill uses its own `-stateFile`, a copy of the live one: a new file has no mains dwell, so the UPS gate would hold the heal | watchdog.drill, watchdog.targets, issue.drill |
| Deploy | `playbooks/rpi-sofia-watchdog.yml` runs `go test`, builds `powercheck-armv7` with `-trimpath` (reproducible, so an unchanged source copies nothing), writes `powercheck.env` (`IDRAC_PASSWORD`, `SLACK_BOT_TOKEN`, `FORGEJO_TOKEN`, the paths) and `boot-watchdog.key` from Vault, and pins the host's ed25519 key in `known_hosts`, read over the infra ssh from `/etc/ssh/ssh_host_ed25519_key.pub`. The watchdog's ssh passes `HostKeyAlgorithms=ssh-ed25519`, because an older OpenSSH asks for ECDSA first and then fails strict checking. Until 2026-12-30 `deploy_to_nas.sh` did this for the NAS | access.secrets, access.idrac |
| Schedule | `powercheck.service` (oneshot, system user `powercheck`, `StateDirectory`, `RuntimeDirectory` with `RuntimeDirectoryPreserve=yes`, logs to the journal, which is volatile on the Pi) and `powercheck.timer` (`OnCalendar=*:0/5`). A oneshot unit that is still running is not started again. Until 2026-12-30 it was DSM Task Scheduler task 1 on the NAS; Task Scheduler wrote to the NAS disks on every run, so they never hibernated | watchdog.mode |
| Docs | Listed under "Docs" below | host.declared, report.retire-watcher |

## File ownership

The tracks can run in parallel. The two files they share are split by section.

| Track | Owns |
|---|---|
| A, host config | `playbooks/pve-host.yml` (all of it except the Track B stanza below); `playbooks/files/pve/90-journald-persistent.conf` (new); `playbooks/files/pve/90-journald-volatile.conf` (delete); `playbooks/files/pve/snoopy-rotate.service`, `snoopy-rotate.timer`, `snoopy-logrotate.conf`, `snoopy-tmpfiles.conf` (new); `scripts/lvm-pvc-snapshot.sh`; `scripts/lvm-pvc-snapshot.test.sh` (new); `scripts/pve-snoopy.ini`; `scripts/pve-promtail.yaml`; `scripts/nightly-chain.service`, `daily-backup.service`, `devvm-home-backup.service`, `offsite-sync-backup.service`, `nfs-mirror.service`, `t3-state-pull.service`, `router-config-backup.service`, `nfs-change-tracker.service`; `stacks/monitoring/modules/monitoring/loki.tf` (the pve-journal silence alert: its description, which still said the journal is volatile, and its selector) |
| B, boot watchdog | `scripts/server_safe_poweroff/` (all; `restart_watch.sh` deleted); `playbooks/tasks/pve/boot-watchdog.yml` (new); `playbooks/files/pve/boot-watchdog-pve` and `boot-watchdog-pve.test.sh` (new); one `import_tasks` stanza in `playbooks/pve-host.yml`, placed after the "root keys used from the VLANs" tasks; Vault `secret/boot-watchdog`; the DSM task schedule (until 2026-12-30), then `playbooks/rpi-sofia-watchdog.yml` and `playbooks/files/rpi-sofia/powercheck.{service,timer}`; `specs/007-restart-waves/spec.md` (**runbook.steps** loses the NAS watcher, in the commit that retires it) |
| Shared by section | `docs/architecture/backup-dr.md`: A edits the nightly chain text (backup guard), B adds a "Power watchdog" section, which the file lacks today. `docs/runbooks/proxmox-host.md`: A edits the table "Host configuration managed by Ansible", B edits "Rebooting the host" (it mentions the watcher) |

## Build order and checks

| Step | Track | Change | Check |
|---|---|---|---|
| A1 | A | thin_check options in `lvmlocal.conf`, `update-initramfs -u -k all` | `presence claim host:pve` first; playbook `--check --diff`, then apply; `lvmconfig global/thin_check_options` prints the three; the extracted initrd's `etc/lvm/lvmlocal.conf` holds them |
| A2 | A | GRUB command line, `update-grub` | `/boot/grub/grub.cfg` has `udev.event_timeout=600` on the Proxmox entries |
| A3 | A | Snapshot script with its test; existing snapshots; restore | test fails before, passes after; after the CI sync and the playbook, `lvs -o lv_name,autoactivation` shows no `_snap_` row with `enabled`; restore one test PVC from an inactive snapshot (snapshot.restore-from-inactive) |
| A4 | A | fstab options; backup guard units | fstab shows the options; `systemd-analyze verify` on the units; `systemctl show nightly-chain -p RequiresMountsFor`; nothing remounted, nfs-server untouched |
| A5 | A | Persistent journal, snoopy file, promtail job, loki.tf text | `journalctl --list-boots` grows; `journalctl --disk-usage` under 256 MB; a test command shows in `{job="pve-journal", identifier="snoopy"}` with the right time and redaction (outcome.snoopy-queries); no snoopy line in the journal; the monitoring stack plans only the text change |
| A6 | A | Docs | the playbook `--check --diff` is a no-op (outcome.check-noop) |
| A7 | A | Next natural reboot | `dmesg` "thin: Data device" under 30 s, `systemd-analyze` kernel under 40 s, `/proc/cmdline`, mounts (outcome.pool-check-under-30s, outcome.kernel-under-40s) |
| B1 | B | `boot_decide.go` and its tests | `go test ./...` green, one test per scenario ID in US4 to US6 |
| B2 | B | Wrapper, its test, the task file and the Vault key | wrapper test green; playbook `--check --diff` then apply; from the NAS, `boot-id` and `vms` answer, and `qm list` is refused |
| B3 | B | Slack report, issue queue, redaction, Forgejo | tests with fake Slack and Forgejo for US7 and US8; the redaction drift test green |
| B4 | B | Deploy script, `boot-watchdog.env`, DSM task at 5 min | `changes(powercheck_last_run_timestamp_seconds[1h])` = 12; the log shows the boot logic watching; power logic unchanged |
| B5 | B | Drills (below) | outcome.drills-pass |
| B6 | B | Docs, the 007 spec edit, `restart_watch.sh` removed | render the runbook |
| B7 | B | Move to rpi-sofia (2026-12-30): the playbook and units, `from=` on the host key, `deploy_to_nas.sh` and `synology_main.sh` deleted, DSM task 1 disabled | `go test`; the playbook `--check --diff`, then apply; `journalctl -u powercheck` shows a run every 5 min with `boot: watching`; `powercheck_boot_wrapper_up` is 1; the NAS disks hibernate (`NASDisksNeverSleep` quiet) |

Track B does not wait for Track A. Before A5 lands, an issue's journal excerpt says the previous boot's journal is gone.

## Drills

Run each by hand on the watchdog host (the NAS until 2026-12-30, rpi-sofia since; commands in `docs/runbooks/proxmox-host-restart.md`, "Drills"), one at a time, with the drill's Slack thread open. Each heal files a `[drill]` issue and closes it (issue.drill).

| Drill | Steps | Pass |
|---|---|---|
| VM start | `qm shutdown 300`; `powercheck-armv7 -drill -drillAge 11m` | VM 300 running; the thread says "drill: started VM 300" (drill.starts-windows-vm) |
| Worker reset | `qm suspend 205`; `powercheck-armv7 -drill -drillAge 16m` | VM 205 reset and resumed; `k8s-node5` Ready within 5 min (drill.resets-suspended-worker) |
| Host, dry | `PVE_URL=https://192.168.1.127:1 powercheck-armv7 -drill -drillAge 16m -dryRun -stateFile drill-state.json` | the log has "would ForceRestart"; the iDRAC lifecycle log has no reset (drill.host-would-restart) |

No drill power-cycles the host.

## Docs

| File | Track | Change |
|---|---|---|
| `docs/runbooks/synology-storage.md` | B | "Disk hibernation": the watchdog runs off the NAS; `NASDisksNeverSleep` |
| `docs/runbooks/proxmox-host-restart.md` | B | Drop "arm the watcher", the `restart-watch.env` step and its done-check cleanup; the NAS row in "Who does what" becomes the boot watchdog and its thread; the DSM task runs every 5 min |
| `docs/architecture/backup-dr.md` | A, B | A: the backup guard. B: a "Power watchdog" section, covering the UPS logic and the boot watchdog |
| `docs/architecture/monitoring.md` | A | Snoopy writes to `/run/snoopy/snoopy.log` and promtail's file job ships it; the journal is persistent; the queries are unchanged |
| `docs/architecture/security.md` | B | The watchdog key as a privileged foothold beside `breakglass-pve` |
| `docs/runbooks/proxmox-host.md` | A, B | A: the Ansible table rows. B: "Rebooting the host" |
| `docs/runbooks/restore-lvm-snapshot.md` | A | Snapshots are inactive; activate one before a manual restore |
| `docs/architecture/restart-waves.md` | none | Checked: it does not mention the watcher |
| `.claude/reference/proxmox-inventory.md` | none | Checked: it holds no host boot, journal or watchdog setting |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| Declared state only | Host changes are pve-host.yml or the CI-synced scripts. The watchdog on rpi-sofia is `playbooks/rpi-sofia-watchdog.yml`, schedule included. |
| Public repo | The ssh key, the Slack token and the Forgejo token live in Vault; the commit names the paths. Issues are public, so every log excerpt passes the redaction. |
| Docs move with the system | Each track updates its docs in the same commit as its change. |
| Test first | The Go decisions, the wrapper and the snapshot script get failing tests first. The playbook and config changes are exempt. |
| Budget outside calls | Slack and Forgejo calls are counted per boot, and each run stops at the first 401, 403 or 429. |
